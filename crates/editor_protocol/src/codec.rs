//! Length-prefixed wire codec and abstract transports (in-memory and byte streams).

use anyhow::{Context, Result, bail};
use serde::{Serialize, de::DeserializeOwned};
use std::collections::VecDeque;
use std::io::{self, BufReader, BufWriter, Read, Write};
use std::sync::{Arc, Mutex};

/// Maximum single protocol frame payload size (16 MiB) to guard against malformed lengths.
pub const MAX_FRAME_BYTES: usize = 16 * 1024 * 1024;

/// Writes a length-prefixed JSON frame (`u32` little-endian length + JSON bytes) to `writer`.
pub fn write_frame<W: Write, T: Serialize>(writer: &mut W, msg: &T) -> Result<()> {
    let payload = serde_json::to_vec(msg).context("failed to serialize protocol message")?;
    if payload.len() > MAX_FRAME_BYTES {
        bail!(
            "outgoing frame size {} exceeds MAX_FRAME_BYTES ({})",
            payload.len(),
            MAX_FRAME_BYTES
        );
    }
    let len = u32::try_from(payload.len()).context("frame length overflows u32")?;
    writer
        .write_all(&len.to_le_bytes())
        .context("failed to write frame length header")?;
    writer
        .write_all(&payload)
        .context("failed to write frame payload")?;
    writer.flush().context("failed to flush frame writer")?;
    Ok(())
}

/// Reads a length-prefixed JSON frame from `reader`, returning `Ok(None)` on clean EOF at a
/// frame boundary.
pub fn read_frame<R: Read, T: DeserializeOwned>(reader: &mut R) -> Result<Option<T>> {
    let mut len_buf = [0u8; 4];
    let mut read_so_far = 0usize;
    while read_so_far < 4 {
        match reader.read(&mut len_buf[read_so_far..]) {
            Ok(0) if read_so_far == 0 => return Ok(None),
            Ok(0) => bail!("unexpected EOF while reading frame length header"),
            Ok(n) => read_so_far += n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e).context("failed to read frame length header"),
        }
    }

    let len = u32::from_le_bytes(len_buf) as usize;
    if len > MAX_FRAME_BYTES {
        bail!("incoming frame size {len} exceeds MAX_FRAME_BYTES ({MAX_FRAME_BYTES})");
    }

    let mut payload = vec![0u8; len];
    reader
        .read_exact(&mut payload)
        .context("failed to read frame payload")?;
    let msg = serde_json::from_slice(&payload).context("failed to deserialize protocol message")?;
    Ok(Some(msg))
}

/// Sends framed protocol messages of type `Msg`.
pub trait MessageSender<Msg> {
    fn send(&mut self, msg: &Msg) -> Result<()>;
}

/// Receives framed protocol messages of type `Msg`.
pub trait MessageReceiver<Msg> {
    fn recv(&mut self) -> Result<Option<Msg>>;
}

/// Framed write-half endpoint over any [`Write`] stream (e.g. a cloned `UnixStream`).
pub struct WriterEndpoint<W: Write> {
    writer: BufWriter<W>,
}

impl<W: Write> WriterEndpoint<W> {
    pub fn new(writer: W) -> Self {
        Self {
            writer: BufWriter::new(writer),
        }
    }
}

impl<W: Write, SendMsg: Serialize> MessageSender<SendMsg> for WriterEndpoint<W> {
    fn send(&mut self, msg: &SendMsg) -> Result<()> {
        write_frame(&mut self.writer, msg)
    }
}

/// Framed endpoint over any `(Read, Write)` byte stream (e.g. a cloned `UnixStream`).
pub struct StreamEndpoint<R: Read, W: Write> {
    reader: BufReader<R>,
    writer: BufWriter<W>,
}

impl<R: Read, W: Write> StreamEndpoint<R, W> {
    pub fn new(reader: R, writer: W) -> Self {
        Self {
            reader: BufReader::new(reader),
            writer: BufWriter::new(writer),
        }
    }
}

impl<R: Read, W: Write, SendMsg: Serialize> MessageSender<SendMsg> for StreamEndpoint<R, W> {
    fn send(&mut self, msg: &SendMsg) -> Result<()> {
        write_frame(&mut self.writer, msg)
    }
}

impl<R: Read, W: Write, RecvMsg: DeserializeOwned> MessageReceiver<RecvMsg>
    for StreamEndpoint<R, W>
{
    fn recv(&mut self) -> Result<Option<RecvMsg>> {
        read_frame(&mut self.reader)
    }
}

/// Shared non-blocking framed byte-queue pair used for deterministic headless E2E tests.
///
/// Every sent message goes through the exact [`write_frame`] / [`read_frame`] wire codec,
/// without touching OS sockets, PTYs, or timers.
#[derive(Debug)]
pub struct MemoryEndpoint {
    tx: Arc<Mutex<VecDeque<Vec<u8>>>>,
    rx: Arc<Mutex<VecDeque<Vec<u8>>>>,
}

impl MemoryEndpoint {
    /// Returns `true` if there is at least one queued frame waiting to be received.
    pub fn has_pending(&self) -> bool {
        self.rx.lock().map(|q| !q.is_empty()).unwrap_or(false)
    }

    /// Attempts to receive a queued frame without blocking, returning `Ok(None)` when empty.
    pub fn try_recv<RecvMsg: DeserializeOwned>(&mut self) -> Result<Option<RecvMsg>> {
        let frame = {
            let mut q = self
                .rx
                .lock()
                .map_err(|_| anyhow::anyhow!("memory transport mutex poisoned"))?;
            q.pop_front()
        };
        let Some(bytes) = frame else {
            return Ok(None);
        };
        let mut slice = bytes.as_slice();
        read_frame(&mut slice)
    }
}

impl<SendMsg: Serialize> MessageSender<SendMsg> for MemoryEndpoint {
    fn send(&mut self, msg: &SendMsg) -> Result<()> {
        let mut buf = Vec::new();
        write_frame(&mut buf, msg)?;
        let mut q = self
            .tx
            .lock()
            .map_err(|_| anyhow::anyhow!("memory transport mutex poisoned"))?;
        q.push_back(buf);
        Ok(())
    }
}

impl<RecvMsg: DeserializeOwned> MessageReceiver<RecvMsg> for MemoryEndpoint {
    fn recv(&mut self) -> Result<Option<RecvMsg>> {
        self.try_recv()
    }
}

/// Creates a connected pair of deterministic in-memory endpoints `(client_end, server_end)`.
pub fn memory_transport_pair() -> (MemoryEndpoint, MemoryEndpoint) {
    let c2s = Arc::new(Mutex::new(VecDeque::new()));
    let s2c = Arc::new(Mutex::new(VecDeque::new()));
    let client = MemoryEndpoint {
        tx: Arc::clone(&c2s),
        rx: Arc::clone(&s2c),
    };
    let server = MemoryEndpoint { tx: s2c, rx: c2s };
    (client, server)
}
