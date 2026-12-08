//! WebAssembly plugins: WASI 0.3 components run by Wasmtime against the host API in
//! `wit/plugin.wit`.
//!
//! The embedder implements [`Host`] (reading and editing buffers, queries, language servers,
//! messages) and owns a [`Runtime`], a Tokio runtime of its own that the editor's threads hand
//! commands and buffer events to. Each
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
        exports: { "register": async | exact },
        // For the server to compare positions and events, and tests to compare results.
        additional_derives: [PartialEq, Eq],
    });
}

pub use bindings::pilobolus::plugin::types::{
    BufferChanged, BufferEvent, BufferFocused, BufferInfo, Change, CommandContext, EditError,
    EventKind, Position, Range, Registration, Selection, TextEdit,
};
pub use bindings::pilobolus::plugin::ui::Level;

use bindings::Plugin as PluginWorld;
use bindings::pilobolus::plugin::{buffer_edit, buffer_read, lsp, query, types, ui};

/// How often a running plugin yields its worker to other plugins' calls.
const EPOCH_TICK: Duration = Duration::from_millis(10);

/// The longest message a plugin can post; longer ones are cut.
const MAX_MESSAGE_BYTES: usize = 4096;
/// Messages one call can post; later ones are dropped.
const MAX_MESSAGES_PER_CALL: u32 = 100;
/// What a call that ran past its time limit returns.
const TIMED_OUT: &str = "stopped: the call ran past its time limit";
/// Queries and language server requests a plugin may have running at once.
const MAX_BLOCKING_CALLS: usize = 2;
/// How often a plugin's failing event handler may post its error.
const EVENT_ERROR_EVERY: Duration = Duration::from_secs(10);

/// What the editor gives plugins. The buffer methods run on a plugin worker and should return
/// quickly: take a lock, copy or change what is asked, release it. `query` and `lsp` may wait
/// (on the index, on a language server); they run on a blocking thread.
pub trait Host: Send + Sync + 'static {
    fn info(&self, buffer: u64) -> Result<BufferInfo, String>;
    fn lines(&self, buffer: u64, start: u32, end: u32) -> Result<Vec<String>, String>;
    fn apply(&self, buffer: u64, version: u64, edits: Vec<TextEdit>) -> Result<u64, EditError>;
    fn select(
        &self,
        view: u64,
        buffer: u64,
        version: u64,
        selections: Vec<Selection>,
        primary: u32,
    ) -> Result<(), EditError>;
    /// A query as JSON in, its reply as JSON out.
    fn query(&self, request: &str) -> Result<String, String>;
    fn lsp(&self, path: &str, method: &str, params: &str) -> Result<String, String>;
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
    /// Fails if the component imports anything it was not granted (an ungranted host
    /// interface, WASI filesystem or sockets, another host API version), if it does not
    /// instantiate, if it lists an invalid command name, or if it asks for buffer events
    /// without `buffer.read`.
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
        if granted.contains(&Permission::Query) {
            query::add_to_linker::<_, HasSelf<State>>(&mut linker, |s| s).map_err(wt)?;
        }
        if granted.contains(&Permission::Lsp) {
            lsp::add_to_linker::<_, HasSelf<State>>(&mut linker, |s| s).map_err(wt)?;
        }

        let inner = Arc::new(Inner {
            name: manifest.name.clone(),
            engine: self.engine.clone(),
            component,
            linker,
            host: Arc::clone(&self.host),
            limits: self.limits,
            live: tokio::sync::Mutex::new(None),
            blocking_slots: Arc::new(tokio::sync::Semaphore::new(MAX_BLOCKING_CALLS)),
        });
        let Registration { commands, events } = self.block_on(inner.register())?;
        if let Some(bad) = commands.iter().find(|c| !is_valid_name(c)) {
            bail!("command name {bad:?} must match [a-z0-9_-]+");
        }
        if !events.is_empty() && !granted.contains(&Permission::BufferRead) {
            bail!("asks for buffer events, which need buffer.read: declare and allow it");
        }
        Ok(Plugin {
            inner,
            granted,
            commands,
            events,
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
    events: Vec<EventKind>,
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

    /// The buffer events it asked for.
    pub fn events(&self) -> &[EventKind] {
        &self.events
    }

    /// Runs `command`. A trap, an exhausted time budget or an out-of-memory error comes back
    /// as `Err` and drops the instance; the next call starts a fresh one.
    pub async fn run(&self, command: &str, ctx: CommandContext) -> Result<Option<String>, String> {
        self.inner.call(Call::Run(command.to_owned(), ctx)).await
    }

    /// Hands it a buffer event, as a call like [`Plugin::run`] is.
    pub async fn on_event(&self, event: BufferEvent) -> Result<(), String> {
        self.inner.call(Call::Event(event)).await.map(|_| ())
    }
}

/// Buffer events queued per plugin; past this many waiting, new ones are dropped.
const EVENT_QUEUE: usize = 1024;

/// Where a plugin's buffer events go: queued, and handed to it in order, one call at a time.
/// Cheap to clone; the plugin stops getting events when the last clone is dropped.
// ponytail: an event dropped on a full queue is only logged, so a plugin that mirrors a
// buffer can drift; send a resync (`lagged`, then Opened/Focused again) if one ever does.
#[derive(Clone)]
pub struct EventQueue {
    kinds: Vec<EventKind>,
    tx: tokio::sync::mpsc::Sender<BufferEvent>,
}

impl EventQueue {
    /// Queues `event` if the plugin asked for its kind. False if the plugin is so far
    /// behind that the event was dropped.
    pub fn send(&self, event: &BufferEvent) -> bool {
        let kind = match event {
            BufferEvent::Opened(_) => EventKind::Opened,
            BufferEvent::Closed(_) => EventKind::Closed,
            BufferEvent::Changed(_) => EventKind::Changed,
            BufferEvent::Saved(_) => EventKind::Saved,
            BufferEvent::Focused(_) => EventKind::Focused,
        };
        !self.kinds.contains(&kind) || self.tx.try_send(event.clone()).is_ok()
    }
}

impl Runtime {
    /// Starts handing `plugin` the events it asked for, or `None` if it asked for none. An
    /// event it fails on is recorded under `plugin:<name>`.
    pub fn event_queue(&self, plugin: &Plugin) -> Option<EventQueue> {
        if plugin.events.is_empty() {
            return None;
        }
        let (tx, mut rx) = tokio::sync::mpsc::channel(EVENT_QUEUE);
        let host = Arc::clone(&self.host);
        let target = plugin.clone();
        self.spawn(async move {
            let mut last_posted: Option<std::time::Instant> = None;
            while let Some(event) = rx.recv().await {
                let Err(e) = target.on_event(event).await else {
                    continue;
                };
                // A handler that ran out of time would likely do so again for each event
                // waiting: drop them rather than hold its commands up for minutes.
                let mut dropped = 0;
                if e == TIMED_OUT {
                    while rx.try_recv().is_ok() {
                        dropped += 1;
                    }
                }
                let text = match dropped {
                    0 => format!("on-event: {e}"),
                    n => format!("on-event: {e}; dropped the {n} event(s) waiting"),
                };
                if last_posted.is_none_or(|t| t.elapsed() >= EVENT_ERROR_EVERY) {
                    last_posted = Some(std::time::Instant::now());
                    host.message(target.name(), Level::Error, &text);
                } else {
                    log::warn!("plugin {}: {text}", target.name());
                }
            }
        });
        Some(EventQueue {
            kinds: plugin.events.clone(),
            tx,
        })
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
    blocking_slots: Arc<tokio::sync::Semaphore>,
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
                blocking_slots: Arc::clone(&self.blocking_slots),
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
            Err(_) => Err(TIMED_OUT.to_owned()),
        }
    }

    async fn register(&self) -> Result<Registration> {
        let mut slot = self.live.lock().await;
        let (live, registration) = self
            .timed(async {
                let mut live = self.instantiate().await?;
                let registration = live.bindings.call_register(&mut live.store).await?;
                Ok((live, registration))
            })
            .await
            .map_err(|e| anyhow!(e))?;
        *slot = Some(live);
        Ok(registration)
    }

    async fn call(&self, call: Call) -> Result<Option<String>, String> {
        let mut slot = self.live.lock().await;
        // Out of the slot for the call: if the call fails, times out or panics, the instance
        // is gone and the next call starts a fresh one.
        let live = slot.take();
        let (live, result) = self
            .timed(async {
                let mut live = match live {
                    Some(live) => live,
                    None => self.instantiate().await?,
                };
                live.store.data_mut().messages = 0;
                let Live { store, bindings } = &mut live;
                let result = store
                    .run_concurrent(async |acc| match call {
                        Call::Run(command, ctx) => bindings.call_run(acc, command, ctx).await,
                        Call::Event(event) => bindings
                            .call_on_event(acc, event)
                            .await
                            .map(|r| r.map(|()| None)),
                    })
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

/// What a call asks the guest to do.
enum Call {
    Run(String, CommandContext),
    Event(BufferEvent),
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
            "pilobolus:plugin/query" => Some(Permission::Query),
            "pilobolus:plugin/lsp" => Some(Permission::Lsp),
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
    /// Shared by the plugin's instances: see [`blocking`].
    blocking_slots: Arc<tokio::sync::Semaphore>,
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

    async fn select(
        acc: &Accessor<State, Self>,
        view: u64,
        buffer: u64,
        version: u64,
        selections: Vec<Selection>,
        primary: u32,
    ) -> Result<(), EditError> {
        host_of(acc).select(view, buffer, version, selections, primary)
    }
}

/// Runs `f` on a blocking thread: queries and language servers may take a while. At most
/// [`MAX_BLOCKING_CALLS`] run per plugin; a call left running after its plugin's time limit
/// still holds its slot until it ends.
async fn blocking<T: Send + 'static, D>(
    acc: &Accessor<State, D>,
    f: impl FnOnce(&dyn Host) -> Result<T, String> + Send + 'static,
) -> Result<T, String>
where
    D: wasmtime::component::HasData,
{
    let (host, slots) = acc.with(|mut a| {
        let state = a.data_mut();
        (Arc::clone(&state.host), Arc::clone(&state.blocking_slots))
    });
    let slot = slots
        .acquire_owned()
        .await
        .map_err(|_| "the host stopped".to_owned())?;
    tokio::task::spawn_blocking(move || {
        let _slot = slot;
        f(&*host)
    })
    .await
    .unwrap_or_else(|e| Err(format!("the host failed: {e}")))
}

impl query::Host for State {}

impl query::HostWithStore<State> for HasSelf<State> {
    async fn run(acc: &Accessor<State, Self>, request: String) -> Result<String, String> {
        blocking(acc, move |h| h.query(&request)).await
    }
}

impl lsp::Host for State {}

impl lsp::HostWithStore<State> for HasSelf<State> {
    async fn request(
        acc: &Accessor<State, Self>,
        path: String,
        method: String,
        params: String,
    ) -> Result<String, String> {
        blocking(acc, move |h| h.lsp(&path, &method, &params)).await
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
            blocking_slots: Arc::new(tokio::sync::Semaphore::new(1)),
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
