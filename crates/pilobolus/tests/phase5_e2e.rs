//! Phase 5: Lua plugins register `:commands` and edit buffers through the grants `init.lua` gives them.

use editor_protocol::{ClientMessage, MessageSender, ViewportSize};
use editor_server::{
    ConfigPaths, UnixSocketServer, WorkspaceServer, connect_unix, load_config_with_cache,
};
use editor_tui::{TuiClient, VirtualTerminal};
use std::fs;
use tempfile::TempDir;

/// Waits for the client to render until `done` holds; each receive fails after 5 s.
fn render_until(
    c: &mut TuiClient<
        editor_protocol::StreamEndpoint<
            std::os::unix::net::UnixStream,
            std::os::unix::net::UnixStream,
        >,
    >,
    vt: &mut VirtualTerminal,
    what: &str,
    done: impl Fn(&VirtualTerminal) -> bool,
) {
    let mut renders = 0;
    while !done(vt) {
        c.recv_until_rendered(vt)
            .unwrap_or_else(|e| panic!("{what} never arrived: {e:#}"));
        renders += 1;
        assert!(renders < 50, "{what} never arrived");
    }
}

#[test]
fn test_e2e_unix_socket_plugin_command_edits_and_ext_undo_reverts() {
    let dir = TempDir::new().unwrap();
    let init = dir.path().join("init.lua");
    fs::write(
        &init,
        r#"pb.setup({ plugins = { upper = { allow = { "buffer.read", "buffer.write" } } } })"#,
    )
    .unwrap();
    fs::create_dir(dir.path().join("plugins")).unwrap();
    fs::write(
        dir.path().join("plugins").join("upper.lua"),
        r#"
return {
  name = "upper",
  capabilities = { "buffer.read", "buffer.write" },
  setup = function(pb)
    pb.command("upper", function(ctx)
      pb.buffer.set_text(pb.buffer.text():upper())
      return "uppercased"
    end)
  end,
}
"#,
    )
    .unwrap();
    let path = dir.path().join("a.txt");
    fs::write(&path, "hello\nworld\n").unwrap();

    let paths = ConfigPaths::from_explicit(init, dir.path().join("cache"));
    let (config, _) = load_config_with_cache(&paths).unwrap();
    let sock_path = dir.path().join("pb.sock");
    let handle = UnixSocketServer::bind(
        &sock_path,
        WorkspaceServer::with_config(config, Some(paths)),
    )
    .unwrap()
    .spawn();

    let mut c = TuiClient::new(connect_unix(&sock_path).unwrap());
    let mut vt = VirtualTerminal::new(32, 6);
    c.start_session(
        "c",
        Some(path.to_string_lossy().into_owned()),
        ViewportSize::new(32, 6),
    )
    .unwrap();
    render_until(&mut c, &mut vt, "the file", |vt| {
        vt.grid().plain_lines()[0].contains("hello")
    });

    c.on_stdin(b":upper\r").unwrap();
    render_until(&mut c, &mut vt, "the plugin's edit", |vt| {
        let lines = vt.grid().plain_lines();
        lines[0].contains("HELLO") && lines[1].contains("WORLD")
    });
    render_until(&mut c, &mut vt, "the plugin's message", |vt| {
        vt.grid().plain_lines()[5].contains("uppercased")
    });

    c.on_stdin(b":ext undo\r").unwrap();
    render_until(&mut c, &mut vt, "the undo", |vt| {
        let lines = vt.grid().plain_lines();
        lines[0].contains("hello") && lines[1].contains("world")
    });

    c.endpoint_mut().send(&ClientMessage::Shutdown).unwrap();
    drop(c);
    handle.shutdown().unwrap();
}
