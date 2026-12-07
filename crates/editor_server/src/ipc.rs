//! Unix domain socket listener hosting a [`WorkspaceServer`].

use crate::server::{HandleOutcome, WorkspaceServer};
use anyhow::{Context, Result};
use editor_protocol::{
    ClientMessage, ServerMessage, StreamEndpoint, ViewId, read_frame, write_frame,
};
use std::io::BufWriter;
use std::net::Shutdown;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread;
use std::time::{Duration, Instant};

/// Numbers connections for the log, so lines from two clients can be told apart.
static NEXT_CONNECTION: AtomicU64 = AtomicU64::new(1);

/// Applies one client message to the server and sends its replies on `tx`, keeping
/// `owned_views` in step so the connection's views are released when it closes.
///
/// It also logs one line per message in each direction: `conn=N <- ...` for what the client
/// sent, with the time the server took, and `conn=N -> ...` for each reply. `debug` gives the
/// one-line summaries, `trace` adds the full messages. Only the server call holds the server
/// lock, so a log sink that blocks (a paused terminal) stalls this connection alone.
fn process_message(
    server: &Mutex<WorkspaceServer>,
    conn: u64,
    msg: ClientMessage,
    tx: &mpsc::Sender<ServerMessage>,
    owned_views: &mut Vec<ViewId>,
) -> Result<HandleOutcome> {
    let summary = log::log_enabled!(log::Level::Debug).then(|| msg.to_string());
    log::trace!("conn={conn} <- {msg:?}");
    let (outcome, took) = {
        let mut srv = server
            .lock()
            .map_err(|_| anyhow::anyhow!("server mutex poisoned"))?;
        let started = Instant::now();
        let outcome = srv.handle_client_message(msg);
        (outcome, started.elapsed())
    };
    if let Some(summary) = summary {
        log::debug!("conn={conn} <- {summary} ({took:?})");
    }

    if let Some(vid) = outcome.attached_view
        && !owned_views.contains(&vid)
    {
        owned_views.push(vid);
    }
    if let Some(vid) = outcome.detached_view {
        owned_views.retain(|&v| v != vid);
    }
    for reply in &outcome.direct_replies {
        match reply {
            ServerMessage::Error { .. } => log::warn!("conn={conn} -> {reply}"),
            _ => log::debug!("conn={conn} -> {reply}"),
        }
        log::trace!("conn={conn} -> {reply:?}");
        if tx.send(reply.clone()).is_err() {
            break;
        }
    }
    Ok(outcome)
}

fn cleanup_connection(server: &mut WorkspaceServer, owned_views: Vec<ViewId>) {
    for vid in owned_views {
        server.detach_view(vid);
    }
}

/// Headless workspace daemon accepting view client connections over a Unix domain socket.
pub struct UnixSocketServer {
    socket_path: PathBuf,
    listener: UnixListener,
    server: Arc<Mutex<WorkspaceServer>>,
    active_streams: Arc<Mutex<Vec<UnixStream>>>,
    shutdown: Arc<AtomicBool>,
}

impl UnixSocketServer {
    /// Binds a Unix socket at `socket_path`, removing an orphaned stale socket if nothing listens on it.
    pub fn bind(socket_path: impl AsRef<Path>, server: WorkspaceServer) -> Result<Self> {
        let socket_path = socket_path.as_ref().to_path_buf();
        if let Some(parent) = socket_path.parent()
            && !parent.as_os_str().is_empty()
        {
            std::fs::create_dir_all(parent).with_context(|| {
                format!("failed to create socket directory {}", parent.display())
            })?;
        }

        if socket_path.exists() {
            match UnixStream::connect(&socket_path) {
                Ok(_) => {
                    anyhow::bail!(
                        "an active editor server is already listening on {}",
                        socket_path.display()
                    );
                }
                Err(_) => {
                    let _ = std::fs::remove_file(&socket_path);
                }
            }
        }

        let listener = UnixListener::bind(&socket_path)
            .with_context(|| format!("failed to bind Unix socket {}", socket_path.display()))?;

        Ok(Self {
            socket_path,
            listener,
            server: Arc::new(Mutex::new(server)),
            active_streams: Arc::new(Mutex::new(Vec::new())),
            shutdown: Arc::new(AtomicBool::new(false)),
        })
    }

    pub fn socket_path(&self) -> &Path {
        &self.socket_path
    }

    /// Runs the accept loop until a client sends [`ClientMessage::Shutdown`].
    pub fn run(self) -> Result<()> {
        log::info!(
            "listening on {} (pid {})",
            self.socket_path.display(),
            std::process::id()
        );
        let mut handles = Vec::new();
        for stream_res in self.listener.incoming() {
            if self.shutdown.load(Ordering::Acquire) {
                break;
            }
            let stream = match stream_res {
                Ok(s) => s,
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e).context("UnixListener::accept failed"),
            };
            if self.shutdown.load(Ordering::Acquire) {
                let _ = stream.shutdown(Shutdown::Both);
                break;
            }
            if let Ok(cloned) = stream.try_clone()
                && let Ok(mut list) = self.active_streams.lock()
            {
                list.push(cloned);
            }
            let server = Arc::clone(&self.server);
            let active_streams = Arc::clone(&self.active_streams);
            let shutdown = Arc::clone(&self.shutdown);
            let socket_path = self.socket_path.clone();
            let conn = NEXT_CONNECTION.fetch_add(1, Ordering::Relaxed);
            log::info!("conn={conn} connected");
            handles.push(thread::spawn(move || {
                if let Err(err) = handle_client_stream(
                    conn,
                    stream,
                    server,
                    active_streams,
                    shutdown,
                    socket_path,
                ) {
                    log::warn!("conn={conn} ended with error: {err:#}");
                }
            }));
        }

        if let Ok(list) = self.active_streams.lock() {
            for s in list.iter() {
                let _ = s.shutdown(Shutdown::Both);
            }
        }
        for h in handles {
            let _ = h.join();
        }
        log::info!("shut down");
        Ok(())
    }

    /// Spawns the server on a background thread and returns a handle that cleans up on drop.
    pub fn spawn(self) -> UnixSocketServerHandle {
        let socket_path = self.socket_path.clone();
        let active_streams = Arc::clone(&self.active_streams);
        let shutdown = Arc::clone(&self.shutdown);
        let join = thread::spawn(move || self.run());
        UnixSocketServerHandle {
            socket_path,
            active_streams,
            shutdown,
            join: Some(join),
        }
    }
}

impl Drop for UnixSocketServer {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.socket_path);
    }
}

/// Handle to a background [`UnixSocketServer`] thread; signals shutdown on drop if still running.
pub struct UnixSocketServerHandle {
    socket_path: PathBuf,
    active_streams: Arc<Mutex<Vec<UnixStream>>>,
    shutdown: Arc<AtomicBool>,
    join: Option<thread::JoinHandle<Result<()>>>,
}

impl UnixSocketServerHandle {
    pub fn socket_path(&self) -> &Path {
        &self.socket_path
    }

    /// Requests server shutdown cleanly and waits for the background thread to finish.
    pub fn shutdown(mut self) -> Result<()> {
        self.trigger_shutdown();
        if let Some(j) = self.join.take() {
            j.join()
                .map_err(|_| anyhow::anyhow!("server thread panicked"))??;
        }
        Ok(())
    }

    fn trigger_shutdown(&self) {
        if !self.shutdown.swap(true, Ordering::AcqRel) {
            if let Ok(list) = self.active_streams.lock() {
                for s in list.iter() {
                    let _ = s.shutdown(Shutdown::Both);
                }
            }
            let _ = UnixStream::connect(&self.socket_path);
        }
    }
}

impl Drop for UnixSocketServerHandle {
    fn drop(&mut self) {
        self.trigger_shutdown();
        if let Some(j) = self.join.take() {
            let _ = j.join();
        }
        let _ = std::fs::remove_file(&self.socket_path);
    }
}

/// Connects to an existing Unix socket server as a [`StreamEndpoint`].
pub fn connect_unix(
    socket_path: impl AsRef<Path>,
) -> Result<StreamEndpoint<UnixStream, UnixStream>> {
    let stream = UnixStream::connect(socket_path.as_ref()).with_context(|| {
        format!(
            "failed to connect to editor server at {}",
            socket_path.as_ref().display()
        )
    })?;
    let timeout = Some(Duration::from_secs(5));
    stream
        .set_read_timeout(timeout)
        .context("failed to set read timeout on UnixStream")?;
    stream
        .set_write_timeout(timeout)
        .context("failed to set write timeout on UnixStream")?;
    let writer = stream
        .try_clone()
        .context("failed to clone UnixStream for writer")?;
    Ok(StreamEndpoint::new(stream, writer))
}

fn handle_client_stream(
    conn: u64,
    stream: UnixStream,
    server: Arc<Mutex<WorkspaceServer>>,
    active_streams: Arc<Mutex<Vec<UnixStream>>>,
    shutdown: Arc<AtomicBool>,
    socket_path: PathBuf,
) -> Result<()> {
    let mut reader = std::io::BufReader::new(stream.try_clone()?);
    let writer_stream = stream;
    let (tx, rx) = mpsc::channel::<ServerMessage>();

    let writer_handle = thread::spawn(move || -> Result<()> {
        let mut writer = BufWriter::new(writer_stream);
        while let Ok(msg) = rx.recv() {
            write_frame(&mut writer, &msg)?;
            if matches!(msg, ServerMessage::ShutdownAck) {
                break;
            }
        }
        Ok(())
    });

    let mut owned_views: Vec<ViewId> = Vec::new();
    let loop_res: Result<()> = (|| {
        while let Some(msg) = read_frame::<_, ClientMessage>(&mut reader)? {
            let should_shutdown =
                process_message(&server, conn, msg, &tx, &mut owned_views)?.should_shutdown;

            if should_shutdown {
                shutdown.store(true, Ordering::Release);
                if let Ok(list) = active_streams.lock() {
                    for s in list.iter() {
                        let _ = s.shutdown(Shutdown::Both);
                    }
                }
                let _ = UnixStream::connect(&socket_path);
                break;
            }
        }
        Ok(())
    })();

    let released: Vec<String> = owned_views.iter().map(ToString::to_string).collect();
    log::info!("conn={conn} closed, releasing [{}]", released.join(", "));
    if let Ok(mut srv) = server.lock() {
        cleanup_connection(&mut srv, owned_views);
    }
    drop(tx);
    let _ = writer_handle.join();
    loop_res
}
