//! What goes over a language server's pipes: `Content-Length` framed JSON-RPC, file URIs and
//! position encodings.

use anyhow::{Context, Result, bail};
use rope::{Point, PointUtf16, Rope, Unclipped};
use serde_json::Value;
use std::io::{BufRead, Write};
use std::path::{Path, PathBuf};

/// Largest message accepted from a server (a whole-workspace symbol list can be big).
const MAX_MESSAGE: usize = 256 << 20;

/// Reads one message; `None` at a clean end of stream.
pub fn read_message(reader: &mut impl BufRead) -> Result<Option<Value>> {
    let mut length = None;
    let mut line = String::new();
    loop {
        line.clear();
        if reader.read_line(&mut line)? == 0 {
            if length.is_none() {
                return Ok(None);
            }
            bail!("end of stream inside a header");
        }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() {
            if length.is_some() {
                break;
            }
            continue;
        }
        let (name, value) = trimmed.split_once(':').context("malformed header")?;
        if name.eq_ignore_ascii_case("content-length") {
            let n: usize = value.trim().parse().context("bad Content-Length")?;
            if n > MAX_MESSAGE {
                bail!("message of {n} bytes is too large");
            }
            length = Some(n);
        }
    }
    let mut body = vec![0; length.unwrap_or(0)];
    reader.read_exact(&mut body)?;
    Ok(Some(
        serde_json::from_slice(&body).context("message is not JSON")?,
    ))
}

/// Writes one message and flushes.
pub fn write_message(writer: &mut impl Write, msg: &Value) -> Result<()> {
    let body = serde_json::to_vec(msg)?;
    write!(writer, "Content-Length: {}\r\n\r\n", body.len())?;
    writer.write_all(&body)?;
    writer.flush()?;
    Ok(())
}

/// `file://` URI of an absolute path.
pub fn path_to_uri(path: &Path) -> String {
    let mut out = String::from("file://");
    for &b in path.as_os_str().as_encoded_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'/' | b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

/// The path of a `file://` URI.
pub fn uri_to_path(uri: &str) -> Option<PathBuf> {
    let rest = uri.strip_prefix("file://")?;
    // `file://localhost/x` and `file:///x` both name `/x`.
    let rest = rest.strip_prefix("localhost").unwrap_or(rest);
    let bytes = rest.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let hex = std::str::from_utf8(&bytes[i + 1..i + 3]).ok()?;
            out.push(u8::from_str_radix(hex, 16).ok()?);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    let s = String::from_utf8(out).ok()?;
    Some(PathBuf::from(s))
}

/// How a server counts columns (LSP 3.17 `positionEncoding`).
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub enum Encoding {
    Utf8,
    #[default]
    Utf16,
}

impl Encoding {
    pub fn from_name(name: Option<&str>) -> Self {
        match name {
            Some("utf-8") => Self::Utf8,
            _ => Self::Utf16,
        }
    }

    /// An LSP position for byte point `p` of `rope`.
    pub fn to_lsp(self, rope: &Rope, p: Point) -> Value {
        let p = clamp_point(rope, p);
        let character = match self {
            Self::Utf8 => p.column,
            Self::Utf16 => rope.point_to_point_utf16(p).column,
        };
        serde_json::json!({ "line": p.row, "character": character })
    }

    /// The byte point of LSP position `pos` in `rope`, clamped to the text.
    pub fn from_lsp(self, rope: &Rope, pos: &Value) -> Option<Point> {
        let line = u32::try_from(pos.get("line")?.as_u64()?).ok()?;
        let character = u32::try_from(pos.get("character")?.as_u64()?).unwrap_or(u32::MAX);
        let max = rope.max_point();
        if line > max.row {
            return Some(max);
        }
        Some(match self {
            Self::Utf8 => clamp_point(rope, Point::new(line, character)),
            Self::Utf16 => {
                rope.unclipped_point_utf16_to_point(Unclipped(PointUtf16::new(line, character)))
            }
        })
    }
}

/// `p` moved into the text and back onto a char boundary. (`Rope::clip_point` would move it
/// to a grapheme boundary, but LSP positions may fall inside a grapheme.)
fn clamp_point(rope: &Rope, p: Point) -> Point {
    let max = rope.max_point();
    if p.row > max.row {
        return max;
    }
    let len = rope.line_len(p.row);
    if p.column >= len {
        return Point::new(p.row, len);
    }
    let start = rope.point_to_offset(Point::new(p.row, 0));
    let line: String = rope.chunks_in_range(start..start + len as usize).collect();
    Point::new(p.row, line.floor_char_boundary(p.column as usize) as u32)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frames_round_trip() {
        let mut buf = Vec::new();
        let msg = serde_json::json!({"jsonrpc": "2.0", "id": 1, "result": "é"});
        write_message(&mut buf, &msg).unwrap();
        write_message(&mut buf, &msg).unwrap();
        let mut r = std::io::BufReader::new(&buf[..]);
        assert_eq!(read_message(&mut r).unwrap(), Some(msg.clone()));
        assert_eq!(read_message(&mut r).unwrap(), Some(msg));
        assert_eq!(read_message(&mut r).unwrap(), None);
        let mut extra =
            std::io::BufReader::new(&b"Content-Type: x\r\ncontent-length: 2\r\n\r\n{}"[..]);
        assert_eq!(
            read_message(&mut extra).unwrap(),
            Some(serde_json::json!({}))
        );
    }

    #[test]
    fn uris_round_trip() {
        let p = Path::new("/tmp/a b/ü#.rs");
        let uri = path_to_uri(p);
        assert_eq!(uri, "file:///tmp/a%20b/%C3%BC%23.rs");
        assert_eq!(uri_to_path(&uri).unwrap(), p);
        assert_eq!(uri_to_path("file:///x%2").unwrap(), Path::new("/x%2"));
        assert_eq!(uri_to_path("http://x"), None);
    }

    #[test]
    fn positions_convert_between_encodings() {
        let rope = Rope::from("aé😀b\nx");
        // `b` is at byte 7, UTF-16 unit 4.
        let p = Point::new(0, 7);
        assert_eq!(
            Encoding::Utf16.to_lsp(&rope, p),
            serde_json::json!({"line":0,"character":4})
        );
        assert_eq!(
            Encoding::Utf8.to_lsp(&rope, p),
            serde_json::json!({"line":0,"character":7})
        );
        assert_eq!(
            Encoding::Utf16.from_lsp(&rope, &serde_json::json!({"line":0,"character":4})),
            Some(p)
        );
        assert_eq!(
            Encoding::Utf8.from_lsp(&rope, &serde_json::json!({"line":0,"character":7})),
            Some(p)
        );
        // Out of range clips.
        assert_eq!(
            Encoding::Utf16.from_lsp(&rope, &serde_json::json!({"line":0,"character":99})),
            Some(Point::new(0, 8))
        );
        assert_eq!(
            Encoding::Utf8.from_lsp(&rope, &serde_json::json!({"line":7,"character":0})),
            Some(Point::new(1, 1))
        );
        // Inside a char: back to its start. Inside a grapheme (before a combining mark): kept.
        assert_eq!(
            Encoding::Utf8.from_lsp(&rope, &serde_json::json!({"line":0,"character":2})),
            Some(Point::new(0, 1))
        );
        let combining = Rope::from("ẞ\u{301}x");
        assert_eq!(
            Encoding::Utf8.to_lsp(&combining, Point::new(0, 3)),
            serde_json::json!({"line":0,"character":3})
        );
        assert_eq!(
            Encoding::Utf16.to_lsp(&combining, Point::new(0, 3)),
            serde_json::json!({"line":0,"character":1})
        );
    }
}
