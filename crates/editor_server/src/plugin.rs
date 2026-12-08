//! Lua plugins: each runs in its own sandboxed VM on its own thread and sees only the host
//! functions the user granted it.
//!
//! A plugin file returns `{ name, capabilities, setup }`. The user allows capabilities per
//! plugin in `init.lua`; the plugin gets those it both declares and is allowed, and a function
//! it was not granted is absent from its VM. `setup(pb)` registers `:commands` with
//! `pb.command`. Running one queues a [`PluginCall`] that the plugin's thread runs off the
//! server lock; the [`PluginReply`] goes back to the server, which merges any new text as an
//! outside write.

use crate::config::{Capability, is_valid_name, sandboxed_lua};
use crate::server::BUILTIN_COMMANDS;
use anyhow::{Context, Result, anyhow, bail};
use editor_protocol::{DocumentId, ViewId};
use mlua::{Function, Lua, LuaSerdeExt, Table, Value};
use rope::Rope;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use text::BufferSnapshot;

const PLUGIN_MEMORY_LIMIT_BYTES: usize = 64 * 1024 * 1024;
const PLUGIN_INSTRUCTION_LIMIT: u64 = 50_000_000;

/// One run of a plugin command, queued by the server and run on the plugin's thread.
pub(crate) struct PluginCall {
    pub plugin: String,
    pub command: String,
    pub view_id: ViewId,
    pub document_id: DocumentId,
    pub args: String,
    pub path: Option<String>,
    /// 1-based row and byte column of the primary cursor.
    pub cursor: (u32, u32),
    /// The document's text when the command ran; only with `buffer.read`.
    pub text: Option<Rope>,
    /// The document when the command ran, which `set_text`'s result is diffed against.
    pub base: BufferSnapshot,
}

/// What a plugin command returned.
#[derive(Debug, Default)]
pub(crate) struct PluginReply {
    pub message: Option<String>,
    pub new_text: Option<String>,
}

#[derive(Default)]
struct CallState {
    text: Option<Rope>,
    new_text: Option<String>,
}

/// A loaded plugin: its VM and the commands its setup registered. Not `Send`, since `Lua` is
/// not; build it on the thread that runs it.
pub(crate) struct PluginVm {
    lua: Lua,
    steps: Arc<AtomicU64>,
    granted: Vec<Capability>,
    commands: Vec<(String, Function)>,
    state: Rc<RefCell<CallState>>,
}

impl PluginVm {
    /// Evaluates the plugin `source` named `name`, grants it the capabilities it declares that
    /// `allow` holds, and runs its setup.
    pub fn load(name: &str, source: &str, allow: &[Capability]) -> Result<Self> {
        let lua_err = |e: mlua::Error| anyhow!("{}", first_line(&e.to_string()));
        let (lua, steps) = sandboxed_lua(PLUGIN_MEMORY_LIMIT_BYTES, PLUGIN_INSTRUCTION_LIMIT)?;

        let spec: Table = lua
            .load(source)
            .set_name(format!("plugins/{name}.lua"))
            .eval()
            .map_err(lua_err)
            .context("the plugin must return a table")?;
        let declared_name: String = spec.get("name").map_err(lua_err)?;
        if declared_name != name {
            bail!("the plugin calls itself {declared_name:?}");
        }
        let declared: Vec<Capability> = match spec.get::<Value>("capabilities").map_err(lua_err)? {
            Value::Nil => Vec::new(),
            v => lua
                .from_value(v)
                .map_err(lua_err)
                .context("invalid capabilities")?,
        };
        let granted: Vec<Capability> = declared.into_iter().filter(|c| allow.contains(c)).collect();
        let setup: Function = spec
            .get("setup")
            .map_err(lua_err)
            .context("setup must be a function")?;

        let state = Rc::new(RefCell::new(CallState::default()));
        let registered = Rc::new(RefCell::new(Vec::<(String, Function)>::new()));
        let in_setup = Rc::new(Cell::new(true));

        let pb = lua.create_table().map_err(lua_err)?;
        let command = {
            let registered = Rc::clone(&registered);
            let in_setup = Rc::clone(&in_setup);
            lua.create_function(move |_, (cmd, run): (String, Function)| {
                let refuse = |why: String| Err(mlua::Error::RuntimeError(why));
                if !in_setup.get() {
                    return refuse("pb.command is only available during setup".to_owned());
                }
                if !is_valid_name(&cmd) {
                    return refuse(format!("command name {cmd:?} must match [a-z0-9_-]+"));
                }
                if BUILTIN_COMMANDS.contains(&cmd.as_str()) {
                    return refuse(format!(":{cmd} is a built-in command"));
                }
                let mut registered = registered.borrow_mut();
                if registered.iter().any(|(c, _)| *c == cmd) {
                    return refuse(format!(":{cmd} is already registered"));
                }
                registered.push((cmd, run));
                Ok(())
            })
            .map_err(lua_err)?
        };
        pb.set("command", command).map_err(lua_err)?;

        let buffer = lua.create_table().map_err(lua_err)?;
        if granted.contains(&Capability::BufferRead) {
            let state = Rc::clone(&state);
            // ponytail: stringifies the whole rope on every call; cache it per call, or add
            // ranged reads, if plugins on large files call text() often.
            let text = lua
                .create_function(move |_, ()| {
                    Ok(state
                        .borrow()
                        .text
                        .as_ref()
                        .map(ToString::to_string)
                        .unwrap_or_default())
                })
                .map_err(lua_err)?;
            buffer.set("text", text).map_err(lua_err)?;
        }
        if granted.contains(&Capability::BufferWrite) {
            let state = Rc::clone(&state);
            let set_text = lua
                .create_function(move |_, new: String| {
                    state.borrow_mut().new_text = Some(new);
                    Ok(())
                })
                .map_err(lua_err)?;
            buffer.set("set_text", set_text).map_err(lua_err)?;
        }
        pb.set("buffer", buffer).map_err(lua_err)?;

        steps.store(0, Ordering::Relaxed);
        setup
            .call::<()>(pb)
            .map_err(lua_err)
            .context("setup failed")?;
        in_setup.set(false);

        let commands = registered.take();
        Ok(Self {
            lua,
            steps,
            granted,
            commands,
            state,
        })
    }

    /// The commands the plugin's setup registered, in order.
    pub fn commands(&self) -> Vec<String> {
        self.commands.iter().map(|(c, _)| c.clone()).collect()
    }

    /// The capabilities the plugin both declared and was allowed.
    pub fn granted(&self) -> &[Capability] {
        &self.granted
    }

    /// Runs `call`'s command with a fresh instruction budget. An error comes back as one line
    /// for the status line.
    pub fn call(&self, call: &PluginCall) -> Result<PluginReply, String> {
        let Some((_, run)) = self.commands.iter().find(|(c, _)| *c == call.command) else {
            return Err(format!("no command :{}", call.command));
        };
        *self.state.borrow_mut() = CallState {
            text: call.text.clone(),
            new_text: None,
        };
        self.steps.store(0, Ordering::Relaxed);
        let result = self.run(run, call);
        let new_text = self.state.borrow_mut().new_text.take();
        self.state.borrow_mut().text = None;
        let message = result.map_err(|e| first_line(&e.to_string()))?;
        Ok(PluginReply {
            message: message.map(|m| first_line(&m)),
            new_text,
        })
    }

    fn run(&self, run: &Function, call: &PluginCall) -> mlua::Result<Option<String>> {
        let ctx = self.lua.create_table()?;
        ctx.set("args", call.args.as_str())?;
        ctx.set("path", call.path.as_deref())?;
        let cursor = self.lua.create_table()?;
        cursor.set("row", call.cursor.0)?;
        cursor.set("col", call.cursor.1)?;
        ctx.set("cursor", cursor)?;
        run.call(ctx)
    }
}

fn first_line(s: &str) -> String {
    s.lines().next().unwrap_or_default().to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::Document;

    const BOTH: &[Capability] = &[Capability::BufferRead, Capability::BufferWrite];

    fn plugin(capabilities: &str, setup: &str) -> String {
        format!(
            "return {{ name = 'p', capabilities = {capabilities}, setup = function(pb) {setup} end }}"
        )
    }

    fn call(command: &str, doc: &Document) -> PluginCall {
        PluginCall {
            plugin: "p".to_owned(),
            command: command.to_owned(),
            view_id: ViewId(1),
            document_id: DocumentId(1),
            args: String::new(),
            path: None,
            cursor: (1, 1),
            text: Some(doc.rope().clone()),
            base: doc.snapshot().clone(),
        }
    }

    /// A plugin whose `:probe` reports which of `pb.buffer.text` and `pb.buffer.set_text` exist.
    const PROBE: &str = "pb.command('probe', function() \
        return tostring(pb.buffer.text ~= nil) .. ' ' .. tostring(pb.buffer.set_text ~= nil) end)";

    #[test]
    fn granted_functions_exist_and_ungranted_ones_do_not() {
        let doc = Document::new("abc");
        let both = PluginVm::load(
            "p",
            &plugin("{ 'buffer.read', 'buffer.write' }", PROBE),
            BOTH,
        )
        .unwrap();
        assert_eq!(both.granted(), BOTH);
        assert_eq!(
            both.call(&call("probe", &doc)).unwrap().message.as_deref(),
            Some("true true")
        );

        let read_only = PluginVm::load("p", &plugin("{ 'buffer.read' }", PROBE), BOTH).unwrap();
        assert_eq!(read_only.granted(), &[Capability::BufferRead]);
        assert_eq!(
            read_only
                .call(&call("probe", &doc))
                .unwrap()
                .message
                .as_deref(),
            Some("true false")
        );
    }

    #[test]
    fn a_capability_declared_but_not_allowed_is_not_granted() {
        let doc = Document::new("abc");
        let vm = PluginVm::load(
            "p",
            &plugin("{ 'buffer.read', 'buffer.write' }", PROBE),
            &[Capability::BufferRead],
        )
        .unwrap();
        assert_eq!(vm.granted(), &[Capability::BufferRead]);
        assert_eq!(
            vm.call(&call("probe", &doc)).unwrap().message.as_deref(),
            Some("true false")
        );
        // Calling the missing function is an ordinary Lua error.
        let vm = PluginVm::load(
            "p",
            &plugin(
                "{ 'buffer.write' }",
                "pb.command('w2', function() pb.buffer.set_text('x') end)",
            ),
            &[],
        )
        .unwrap();
        assert!(vm.call(&call("w2", &doc)).is_err());
    }

    #[test]
    fn reads_and_writes_go_through_the_call() {
        let doc = Document::new("abc");
        let vm = PluginVm::load(
            "p",
            &plugin(
                "{ 'buffer.read', 'buffer.write' }",
                "pb.command('up', function(ctx) \
                    pb.buffer.set_text(pb.buffer.text():upper()) \
                    return ctx.args .. '@' .. ctx.cursor.row .. ':' .. ctx.cursor.col end)",
            ),
            BOTH,
        )
        .unwrap();
        let mut c = call("up", &doc);
        c.args = "x y".to_owned();
        let reply = vm.call(&c).unwrap();
        assert_eq!(reply.new_text.as_deref(), Some("ABC"));
        assert_eq!(reply.message.as_deref(), Some("x y@1:1"));
    }

    #[test]
    fn an_infinite_loop_hits_the_limit_and_the_vm_still_works() {
        let doc = Document::new("");
        let vm = PluginVm::load(
            "p",
            &plugin(
                "{}",
                "pb.command('spin', function() while true do end end) \
                 pb.command('ok', function() return 'fine' end)",
            ),
            &[],
        )
        .unwrap();
        let err = vm.call(&call("spin", &doc)).unwrap_err();
        assert!(err.contains("instruction limit"), "{err}");
        assert_eq!(
            vm.call(&call("ok", &doc)).unwrap().message.as_deref(),
            Some("fine")
        );
        // The budget is per call, not used up by the loop above.
        assert!(vm.call(&call("spin", &doc)).is_err());
        assert!(vm.call(&call("ok", &doc)).is_ok());
    }

    #[test]
    fn io_os_and_require_are_absent() {
        let doc = Document::new("");
        let vm = PluginVm::load(
            "p",
            &plugin(
                "{}",
                "pb.command('env', function() \
                    return tostring(io) .. tostring(os) .. tostring(require) \
                        .. tostring(load) .. tostring(dofile) end)",
            ),
            &[],
        )
        .unwrap();
        assert_eq!(
            vm.call(&call("env", &doc)).unwrap().message.as_deref(),
            Some("nilnilnilnilnil")
        );
        assert!(PluginVm::load("p", "io.open('/etc/passwd') return {}", &[]).is_err());
    }

    #[test]
    fn commands_cannot_shadow_built_ins_or_repeat() {
        let err = PluginVm::load("p", &plugin("{}", "pb.command('w', function() end)"), &[])
            .err()
            .unwrap();
        assert!(
            format!("{err:#}").contains(":w is a built-in command"),
            "{err:#}"
        );
        assert!(
            PluginVm::load(
                "p",
                &plugin(
                    "{}",
                    "pb.command('a', function() end) pb.command('a', function() end)"
                ),
                &[],
            )
            .is_err()
        );
        assert!(
            PluginVm::load(
                "p",
                &plugin("{}", "pb.command('Bad!', function() end)"),
                &[]
            )
            .is_err()
        );
        // pb.command after setup would register a command the server never hears about.
        let doc = Document::new("");
        let vm = PluginVm::load(
            "p",
            &plugin(
                "{}",
                "pb.command('late', function() pb.command('later', function() end) end)",
            ),
            &[],
        )
        .unwrap();
        assert!(vm.call(&call("late", &doc)).is_err());
    }

    #[test]
    fn load_checks_the_name_and_the_capabilities() {
        assert!(PluginVm::load("q", &plugin("{}", ""), &[]).is_err());
        assert!(PluginVm::load("p", &plugin("{ 'fs.read' }", ""), &[]).is_err());
        assert!(PluginVm::load("p", "return 1", &[]).is_err());
    }
}
