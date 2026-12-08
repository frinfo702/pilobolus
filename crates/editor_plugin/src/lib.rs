//! WebAssembly plugins: WASI 0.3 components run by Wasmtime against the host API in
//! `wit/plugin.wit`.
//!
//! The embedder implements [`Host`] (reading and editing buffers, recording messages) and owns
//! a [`Runtime`], a Tokio runtime of its own that the editor's threads hand calls to. Each
//! [`Plugin`] gets only the interfaces it was granted, its own memory cap, and a time budget
//! per call; a plugin that traps or overruns is torn down and instantiated again on its next
//! call.

pub mod manifest;
pub mod testing;

pub use manifest::{API_VERSION, Manifest, Permission, is_valid_name};

use anyhow::{Context, Result, anyhow, bail};
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;
use wasmtime::component::{Accessor, Component, HasSelf, Linker, ResourceTable};
use wasmtime::{Config, Engine, Store, StoreLimits, StoreLimitsBuilder, UpdateDeadline};

mod bindings {
    wasmtime::component::bindgen!({
        path: "wit",
        world: "plugin",
        // The engine runs async, so even the synchronous export is called with `call_async`.
        exports: { "commands": async | exact },
    });
}

pub use bindings::pilobolus::plugin::types::{BufferInfo, CommandContext, EditError, TextEdit};
pub use bindings::pilobolus::plugin::ui::Level;

use bindings::Plugin as PluginWorld;
use bindings::pilobolus::plugin::{buffer_edit, buffer_read, types, ui};

/// How often a running plugin yields its worker to other plugins' calls.
const EPOCH_TICK: Duration = Duration::from_millis(10);

/// The longest message a plugin can post; longer ones are cut.
const MAX_MESSAGE_BYTES: usize = 4096;
/// Messages one call can post; later ones are dropped.
const MAX_MESSAGES_PER_CALL: u32 = 100;

/// What the editor gives plugins. Every method runs on a plugin worker thread and should
/// return quickly: take a lock, copy or change what is asked, release it.
pub trait Host: Send + Sync + 'static {
    fn info(&self, buffer: u64) -> Result<BufferInfo, String>;
    fn lines(&self, buffer: u64, start: u32, end: u32) -> Result<Vec<String>, String>;
    fn apply(&self, buffer: u64, version: u64, edits: Vec<TextEdit>) -> Result<u64, EditError>;
    fn message(&self, plugin: &str, level: Level, text: &str);
}

/// Per-plugin resource limits.
#[derive(Clone, Copy, Debug)]
pub struct Limits {
    /// Linear memory, per instance (a plugin gets one memory).
    pub memory_bytes: usize,
    /// Wall-clock time a call may take, waiting on the host and starting a fresh instance
    /// included.
    pub time: Duration,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            memory_bytes: 64 << 20,
            time: Duration::from_secs(5),
        }
    }
}

/// The Wasmtime engine and the Tokio runtime plugins run on.
pub struct Runtime {
    engine: Engine,
    /// Always `Some` until dropped.
    tokio: Option<tokio::runtime::Runtime>,
    host: Arc<dyn Host>,
    limits: Limits,
}

impl Drop for Runtime {
    fn drop(&mut self) {
        // The embedder's last reference may go on a plugin worker; a plain drop there panics.
        if let Some(tokio) = self.tokio.take() {
            tokio.shutdown_background();
        }
    }
}

impl Runtime {
    /// A runtime with `workers` threads of its own; `0` runs calls on the thread that calls
    /// [`Runtime::block_on`], in the order they come (tests).
    pub fn new(host: Arc<dyn Host>, workers: usize, limits: Limits) -> Result<Self> {
        let mut config = Config::new();
        config.wasm_component_model_async(true);
        config.epoch_interruption(true);
        let engine = Engine::new(&config).map_err(wt)?;
        let tokio = if workers == 0 {
            tokio::runtime::Builder::new_current_thread()
                .enable_time()
                .build()?
        } else {
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(workers)
                .thread_name("plugin")
                .enable_time()
                .build()?
        };
        let weak = engine.weak();
        std::thread::Builder::new()
            .name("plugin-epoch".to_owned())
            .spawn(move || {
                while let Some(engine) = weak.upgrade() {
                    engine.increment_epoch();
                    drop(engine);
                    std::thread::sleep(EPOCH_TICK);
                }
            })?;
        Ok(Self {
            engine,
            tokio: Some(tokio),
            host,
            limits,
        })
    }

    /// Loads the plugin in `dir` (its `plugin.toml` and component), granting it the
    /// permissions it declares that `allowed` holds.
    ///
    /// Fails if the component imports anything it was not granted (an ungranted buffer
    /// interface, WASI filesystem or sockets, another host API version), if it does not
    /// instantiate, or if it lists an invalid command name.
    pub fn load(&self, dir: &Path, allowed: &[Permission]) -> Result<Plugin> {
        let manifest = Manifest::load(dir)?;
        let granted: Vec<Permission> = manifest
            .permissions
            .iter()
            .copied()
            .filter(|p| allowed.contains(p))
            .collect();
        let component = Component::from_file(&self.engine, &manifest.wasm)
            .map_err(wt)
            .with_context(|| format!("cannot load {}", manifest.wasm.display()))?;
        check_imports(&self.engine, &component, &manifest, &granted)?;

        let mut linker = Linker::<State>::new(&self.engine);
        wasmtime_wasi::p3::cli::add_to_linker(&mut linker).map_err(wt)?;
        wasmtime_wasi::p3::clocks::add_to_linker(&mut linker).map_err(wt)?;
        wasmtime_wasi::p3::random::add_to_linker(&mut linker).map_err(wt)?;
        types::add_to_linker::<_, HasSelf<State>>(&mut linker, |s| s).map_err(wt)?;
        ui::add_to_linker::<_, HasSelf<State>>(&mut linker, |s| s).map_err(wt)?;
        if granted.contains(&Permission::BufferRead) {
            buffer_read::add_to_linker::<_, HasSelf<State>>(&mut linker, |s| s).map_err(wt)?;
        }
        if granted.contains(&Permission::BufferEdit) {
            buffer_edit::add_to_linker::<_, HasSelf<State>>(&mut linker, |s| s).map_err(wt)?;
        }

        let inner = Arc::new(Inner {
            name: manifest.name.clone(),
            engine: self.engine.clone(),
            component,
            linker,
            host: Arc::clone(&self.host),
            limits: self.limits,
            live: tokio::sync::Mutex::new(None),
        });
        let commands = self.block_on(inner.commands())?;
        if let Some(bad) = commands.iter().find(|c| !is_valid_name(c)) {
            bail!("command name {bad:?} must match [a-z0-9_-]+");
        }
        Ok(Plugin {
            inner,
            granted,
            commands,
        })
    }

    /// Runs `future` on the plugin runtime and calls nothing back: the future reports its own
    /// result.
    pub fn spawn(&self, future: impl Future<Output = ()> + Send + 'static) {
        self.tokio().spawn(future);
    }

    /// Runs `future` to completion on the calling thread.
    pub fn block_on<F: Future>(&self, future: F) -> F::Output {
        self.tokio().block_on(future)
    }

    fn tokio(&self) -> &tokio::runtime::Runtime {
        self.tokio.as_ref().expect("taken only on drop")
    }
}

/// A loaded plugin. Cheap to clone; calls run one at a time.
#[derive(Clone)]
pub struct Plugin {
    inner: Arc<Inner>,
    granted: Vec<Permission>,
    commands: Vec<String>,
}

impl Plugin {
    pub fn name(&self) -> &str {
        &self.inner.name
    }

    /// The permissions it both declared and was allowed.
    pub fn granted(&self) -> &[Permission] {
        &self.granted
    }

    /// Its commands, without the `<plugin>.` prefix.
    pub fn commands(&self) -> &[String] {
        &self.commands
    }

    /// Runs `command`. A trap, an exhausted time budget or an out-of-memory error comes back
    /// as `Err` and drops the instance; the next call starts a fresh one.
    pub async fn run(&self, command: &str, ctx: CommandContext) -> Result<Option<String>, String> {
        self.inner.run(command, ctx).await
    }
}

struct Inner {
    name: String,
    engine: Engine,
    component: Component,
    linker: Linker<State>,
    host: Arc<dyn Host>,
    limits: Limits,
    /// The running instance, if any. Held across a call, so calls run one at a time.
    live: tokio::sync::Mutex<Option<Live>>,
}

struct Live {
    store: Store<State>,
    bindings: PluginWorld,
}

impl Inner {
    async fn instantiate(&self) -> wasmtime::Result<Live> {
        let mut store = Store::new(
            &self.engine,
            State {
                plugin: self.name.clone(),
                host: Arc::clone(&self.host),
                wasi: wasmtime_wasi::WasiCtx::builder().build(),
                table: ResourceTable::new(),
                // `memory_size` caps each memory, so allow one: the cap is then per plugin.
                limits: StoreLimitsBuilder::new()
                    .memory_size(self.limits.memory_bytes)
                    .memories(1)
                    .instances(32)
                    .tables(32)
                    .table_elements(100_000)
                    .build(),
                messages: 0,
            },
        );
        store.limiter(|s| &mut s.limits);
        // Yielding lets other calls run on this worker, and lets the call's timeout fire.
        store.set_epoch_deadline(1);
        store.epoch_deadline_callback(|_| Ok(UpdateDeadline::Yield(1)));
        let bindings =
            PluginWorld::instantiate_async(&mut store, &self.component, &self.linker).await?;
        Ok(Live { store, bindings })
    }

    /// Runs `f` with the time limit; `Err` carries the line to show.
    async fn timed<T>(&self, f: impl Future<Output = wasmtime::Result<T>>) -> Result<T, String> {
        match tokio::time::timeout(self.limits.time, f).await {
            Ok(result) => result.map_err(|e| describe(&e)),
            Err(_) => Err("stopped: the call ran past its time limit".to_owned()),
        }
    }

    async fn commands(&self) -> Result<Vec<String>> {
        let mut slot = self.live.lock().await;
        let (live, commands) = self
            .timed(async {
                let mut live = self.instantiate().await?;
                let commands = live.bindings.call_commands(&mut live.store).await?;
                Ok((live, commands))
            })
            .await
            .map_err(|e| anyhow!(e))?;
        *slot = Some(live);
        Ok(commands)
    }

    async fn run(&self, command: &str, ctx: CommandContext) -> Result<Option<String>, String> {
        let mut slot = self.live.lock().await;
        // Out of the slot for the call: if the call fails, times out or panics, the instance
        // is gone and the next call starts a fresh one.
        let live = slot.take();
        let command = command.to_owned();
        let (live, result) = self
            .timed(async {
                let mut live = match live {
                    Some(live) => live,
                    None => self.instantiate().await?,
                };
                live.store.data_mut().messages = 0;
                let Live { store, bindings } = &mut live;
                let result = store
                    .run_concurrent(async |acc| bindings.call_run(acc, command, ctx).await)
                    .await??;
                Ok((live, result))
            })
            .await?;
        // ponytail: work the guest keeps doing after returning (subtasks past `task.return`)
        // runs during its next call, on that call's budget; give it a deadline of its own
        // (wait on the call's task exit) if a plugin needs background work.
        *slot = Some(live);
        result
    }
}

/// One line for the status line, from a trap or a host error.
fn describe(e: &wasmtime::Error) -> String {
    if let Some(trap) = e.downcast_ref::<wasmtime::Trap>() {
        return format!("crashed: {trap}");
    }
    // The outer layers are wasm backtraces; the cause says what went wrong.
    let text = e.root_cause().to_string();
    text.lines().next().unwrap_or("failed").to_owned()
}

/// Checks the component imports only what it was granted, with a message that says what to do.
fn check_imports(
    engine: &Engine,
    component: &Component,
    manifest: &Manifest,
    granted: &[Permission],
) -> Result<()> {
    let wanted_api = format!("@{API_VERSION}.");
    for (name, _) in component.component_type().imports(engine) {
        let interface = name.split('@').next().unwrap_or(name);
        let needs = match interface {
            "pilobolus:plugin/buffer-read" => Some(Permission::BufferRead),
            "pilobolus:plugin/buffer-edit" => Some(Permission::BufferEdit),
            "pilobolus:plugin/types" | "pilobolus:plugin/ui" => None,
            i if i.starts_with("wasi:cli/")
                || i.starts_with("wasi:clocks/")
                || i.starts_with("wasi:random/") =>
            {
                continue;
            }
            _ => bail!("imports {name}, which plugins cannot use"),
        };
        if !name.contains(&wanted_api) {
            bail!("imports {name}; this editor provides host API {API_VERSION}");
        }
        if let Some(p) = needs
            && !granted.contains(&p)
        {
            let fix = if manifest.permissions.contains(&p) {
                "allow it in init.lua"
            } else {
                "declare it in plugin.toml and allow it in init.lua"
            };
            bail!("uses {} without the permission: {fix}", p.name());
        }
    }
    Ok(())
}

/// Wasmtime's error type is not `std::error::Error`; carry its full chain over as text.
fn wt(e: wasmtime::Error) -> anyhow::Error {
    anyhow!("{e:#}")
}

/// A plugin instance's store data.
struct State {
    plugin: String,
    host: Arc<dyn Host>,
    wasi: wasmtime_wasi::WasiCtx,
    table: ResourceTable,
    limits: StoreLimits,
    /// Messages posted in the current call.
    messages: u32,
}

impl wasmtime_wasi::WasiView for State {
    fn ctx(&mut self) -> wasmtime_wasi::WasiCtxView<'_> {
        wasmtime_wasi::WasiCtxView {
            ctx: &mut self.wasi,
            table: &mut self.table,
        }
    }
}

fn host_of<D>(acc: &Accessor<State, D>) -> Arc<dyn Host>
where
    D: wasmtime::component::HasData,
{
    acc.with(|mut a| Arc::clone(&a.data_mut().host))
}

impl types::Host for State {}

impl ui::Host for State {
    fn message(&mut self, level: Level, mut text: String) {
        self.messages += 1;
        if self.messages > MAX_MESSAGES_PER_CALL {
            return;
        }
        if text.len() > MAX_MESSAGE_BYTES {
            text.truncate(text.floor_char_boundary(MAX_MESSAGE_BYTES));
            text.push('…');
        }
        self.host.message(&self.plugin, level, &text);
    }
}

impl buffer_read::Host for State {}

impl buffer_read::HostWithStore<State> for HasSelf<State> {
    async fn info(acc: &Accessor<State, Self>, buffer: u64) -> Result<BufferInfo, String> {
        host_of(acc).info(buffer)
    }

    async fn lines(
        acc: &Accessor<State, Self>,
        buffer: u64,
        start: u32,
        end: u32,
    ) -> Result<Vec<String>, String> {
        host_of(acc).lines(buffer, start, end)
    }
}

impl buffer_edit::Host for State {}

impl buffer_edit::HostWithStore<State> for HasSelf<State> {
    async fn apply(
        acc: &Accessor<State, Self>,
        buffer: u64,
        version: u64,
        edits: Vec<TextEdit>,
    ) -> Result<u64, EditError> {
        host_of(acc).apply(buffer, version, edits)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::MockHost;
    use ui::Host as _;

    #[test]
    fn messages_are_cut_and_capped_per_call() {
        let host = Arc::new(MockHost::default());
        let mut state = State {
            plugin: "p".to_owned(),
            host: host.clone(),
            wasi: wasmtime_wasi::WasiCtx::builder().build(),
            table: ResourceTable::new(),
            limits: StoreLimitsBuilder::new().build(),
            messages: 0,
        };
        state.message(Level::Info, "é".repeat(MAX_MESSAGE_BYTES));
        let first = &host.messages()[0].2;
        assert!(first.len() <= MAX_MESSAGE_BYTES + '…'.len_utf8() && first.ends_with('…'));
        for _ in 0..2 * MAX_MESSAGES_PER_CALL {
            state.message(Level::Info, "x".to_owned());
        }
        assert_eq!(host.messages().len(), MAX_MESSAGES_PER_CALL as usize);
    }
}
