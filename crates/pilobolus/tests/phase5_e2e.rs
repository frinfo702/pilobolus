//! Phase 5: WebAssembly plugins register `:<plugin>.<command>` commands, edit buffers and
//! selections through the permissions `init.lua` grants them, and hear about buffer events.

use editor_protocol::{ClientMessage, MessageSender, ViewportSize};
use editor_server::{
    ConfigPaths, UnixSocketServer, WorkspaceServer, connect_unix, load_config_with_cache,
};
use editor_tui::{TuiClient, VirtualTerminal};
use std::fs;
use std::path::Path;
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
        c.recv_until_rendered(vt).unwrap_or_else(|e| {
            panic!(
                "{what} never arrived: {e:#}\n{:#?}",
                vt.grid().plain_lines()
            )
        });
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
        r#"pb.setup({ plugins = {
            example = { allow = { "buffer.read", "buffer.edit" } },
            surround = { allow = { "buffer.read", "buffer.edit" } },
            missing = {},
        }, keymap = { helix = { normal = { ["<space>s"] = "surround.add (" } } } })"#,
    )
    .unwrap();
    // The sample plugins as a user installs them: each one's manifest and built component.
    for name in ["example", "surround"] {
        let built = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../plugin-example")
            .join(name);
        let installed = dir.path().join("plugins").join(name);
        fs::create_dir_all(&installed).unwrap();
        for file in ["plugin.toml".to_owned(), format!("{name}.wasm")] {
            fs::copy(built.join(&file), installed.join(&file)).unwrap();
        }
    }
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
    let mut vt = VirtualTerminal::new(48, 6);
    c.start_session(
        "c",
        Some(path.to_string_lossy().into_owned()),
        ViewportSize::new(48, 6),
    )
    .unwrap();
    render_until(&mut c, &mut vt, "the file", |vt| {
        vt.grid().plain_lines()[0].contains("hello")
    });

    // Plugins load in the background; until then the command says it is still loading.
    // A deadline, not a count: a debug build compiles the component slowly on a busy machine.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(60);
    loop {
        assert!(
            std::time::Instant::now() < deadline,
            "the plugin never loaded"
        );
        c.on_stdin(b":example.upper\r").unwrap();
        // Read at least the prompt's echo, so the last attempt's status does not count.
        c.recv_until_rendered(&mut vt).unwrap();
        render_until(&mut c, &mut vt, "the command's answer", |vt| {
            let lines = vt.grid().plain_lines();
            lines[0].contains("HELLO") || lines[5].contains("plugin example")
        });
        if vt.grid().plain_lines()[0].contains("HELLO") {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    render_until(&mut c, &mut vt, "the plugin's edit", |vt| {
        let lines = vt.grid().plain_lines();
        lines[0].contains("HELLO") && lines[1].contains("WORLD")
    });
    render_until(&mut c, &mut vt, "the plugin's message", |vt| {
        vt.grid().plain_lines()[5].contains("uppercased 2 line(s)")
    });

    c.on_stdin(b":ext undo\r").unwrap();
    render_until(&mut c, &mut vt, "the undo", |vt| {
        let lines = vt.grid().plain_lines();
        lines[0].contains("hello") && lines[1].contains("world")
    });

    // `e` selects `hello`; `<space>s`, bound in init.lua, has surround wrap the selection and
    // keep it on the pair.
    c.on_stdin(b"e").unwrap();
    c.recv_until_rendered(&mut vt).unwrap();
    loop {
        assert!(
            std::time::Instant::now() < deadline,
            "surround never loaded"
        );
        c.on_stdin(b" s").unwrap();
        c.recv_until_rendered(&mut vt).unwrap();
        render_until(&mut c, &mut vt, "surround's answer", |vt| {
            let lines = vt.grid().plain_lines();
            lines[0].contains("(hello)") || lines[5].contains("plugin surround")
        });
        if vt.grid().plain_lines()[0].contains("(hello)") {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    c.on_stdin(b":surround.delete\r").unwrap();
    render_until(&mut c, &mut vt, "the pair's removal", |vt| {
        vt.grid().plain_lines()[0].starts_with("1 hello")
    });

    // The example plugin heard the buffer open and change.
    c.on_stdin(b":example.events\r").unwrap();
    render_until(&mut c, &mut vt, "the events", |vt| {
        vt.grid().plain_lines()[5].contains("opened")
    });

    // A plugin init.lua lists but that is not installed says so when its commands run.
    loop {
        assert!(
            std::time::Instant::now() < deadline,
            "the failed load never showed"
        );
        c.on_stdin(b":missing.x\r").unwrap();
        c.recv_until_rendered(&mut vt).unwrap();
        render_until(&mut c, &mut vt, "the command's answer", |vt| {
            vt.grid().plain_lines()[5].contains("plugin missing")
        });
        if vt.grid().plain_lines()[5].contains("was not loaded") {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }

    c.endpoint_mut().send(&ClientMessage::Shutdown).unwrap();
    drop(c);
    handle.shutdown().unwrap();
}
