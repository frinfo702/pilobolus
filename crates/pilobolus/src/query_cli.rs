//! `pb query`: asks the workspace's running server (never starting one), or, with no server
//! running, reads the index on disk read-only. The output format is documented in
//! `docs/pb-query.md` and pinned by `tests/phase4_query.rs`.

use anyhow::{Context, Result, bail};
use editor_protocol::{
    ClientMessage, DepRecord, DepsDirection, EditorMessage, MessageLevel, NameMatch,
    PROTOCOL_VERSION, Query, QueryHit, QueryReply, QueryTarget, ServerMessage, StatusReport,
    read_frame, write_frame,
};
use serde::Serialize;
use std::io::{BufReader, BufWriter, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::Duration;

pub const QUERY_USAGE: &str = "\
pb query — ask the workspace's server (or its index) about the code

USAGE:
    pb query [--json] [--socket <path>] <command> [args]

COMMANDS:
    symbol <name> [--exact|--prefix|--fuzzy] [--kind <k>]... [--limit <n>]
    def <name | path:line[:col]> [--kind <k>]...
    refs <name | path:line[:col]> [--limit <n>]
    typedef <path:line[:col]>
    impl <name | path:line[:col]>
    outline <path>
    grep <pattern> [-e|--regex] [-i] [--limit <n>]
    deps <path> [--importers]
    status
    messages [--after <seq>] [--level error|warning|info|log] [--limit <n>]

OUTPUT:
    path:line:col: text, one result per line (1-based; columns count UTF-8 bytes).
    --json prints JSON Lines instead (see docs/pb-query.md).
    Exit status: 0 with results, 1 with none, 2 on errors.

pb query never starts a server. With none running it reads the index left by the
last one, read-only (live language-server answers and unsaved buffers need the server).";

/// A parsed `pb query` command line.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct QueryArgs {
    pub query: Query,
    pub json: bool,
    pub socket_path: Option<PathBuf>,
}

/// Parses the arguments after `pb query`. Relative paths resolve against `cwd`. Returns
/// `None` for `--help`.
pub fn parse_query_args(
    mut args: impl Iterator<Item = String>,
    cwd: &Path,
) -> Result<Option<QueryArgs>> {
    let mut json = false;
    let mut socket_path = None;
    let mut positional: Vec<String> = Vec::new();
    let mut mode = None;
    let mut kinds = Vec::new();
    let mut limit = None;
    let mut regex = false;
    let mut case_insensitive = false;
    let mut importers = false;
    let mut after = None;
    let mut level = None;
    while let Some(arg) = args.next() {
        let mut value = |name: &str| {
            args.next()
                .with_context(|| format!("{name} requires a value"))
        };
        match arg.as_str() {
            "-h" | "--help" => return Ok(None),
            "--json" => json = true,
            "--socket" => socket_path = Some(PathBuf::from(value("--socket")?)),
            "--exact" => mode = Some(NameMatch::Exact),
            "--prefix" => mode = Some(NameMatch::Prefix),
            "--fuzzy" => mode = Some(NameMatch::Fuzzy),
            "--kind" => kinds.push(value("--kind")?),
            "--limit" => {
                let v = value("--limit")?;
                limit = Some(
                    v.parse::<u32>()
                        .with_context(|| format!("bad --limit {v:?}"))?,
                );
            }
            "-e" | "--regex" => regex = true,
            "-i" | "--ignore-case" => case_insensitive = true,
            "--importers" => importers = true,
            "--after" => {
                let v = value("--after")?;
                after = Some(
                    v.parse::<u64>()
                        .with_context(|| format!("bad --after {v:?}"))?,
                );
            }
            "--level" => {
                level = Some(match value("--level")?.as_str() {
                    "error" => MessageLevel::Error,
                    "warning" | "warn" => MessageLevel::Warning,
                    "info" => MessageLevel::Info,
                    "log" => MessageLevel::Log,
                    other => bail!("unknown level {other:?}"),
                });
            }
            "--" => positional.extend(args.by_ref()),
            flag if flag.starts_with('-') && flag.len() > 1 && positional.len() < 2 => {
                bail!("unknown option: {flag}")
            }
            _ => positional.push(arg),
        }
    }
    let mut pos = positional.into_iter();
    let command = pos
        .next()
        .context("missing command (see pb query --help)")?;
    let mut operand = |what: &str| {
        pos.next()
            .with_context(|| format!("{command} needs {what}"))
    };
    let abs = |p: String| absolute(cwd, Path::new(&p)).to_string_lossy().into_owned();
    let query = match command.as_str() {
        "symbol" | "sym" => Query::Symbol {
            query: operand("a name")?,
            mode: mode.unwrap_or(NameMatch::Fuzzy),
            kinds,
            limit: limit.unwrap_or(50),
        },
        "def" | "definition" => Query::Definition {
            target: parse_target(&operand("a name or path:line:col")?, cwd),
            kinds,
        },
        "refs" | "references" => Query::References {
            target: parse_target(&operand("a name or path:line:col")?, cwd),
            limit: limit.unwrap_or(1000),
        },
        "typedef" => Query::TypeDefinition {
            target: parse_target(&operand("path:line:col")?, cwd),
        },
        "impl" | "implementation" => Query::Implementation {
            target: parse_target(&operand("a name or path:line:col")?, cwd),
        },
        "outline" | "symbols" => Query::DocumentSymbols {
            path: abs(operand("a path")?),
        },
        "grep" => Query::Grep {
            pattern: operand("a pattern")?,
            regex,
            case_insensitive,
            limit: limit.unwrap_or(1000),
        },
        "deps" => Query::Deps {
            path: abs(operand("a path")?),
            direction: if importers {
                DepsDirection::Importers
            } else {
                DepsDirection::Imports
            },
        },
        "status" => Query::Status,
        "messages" => Query::Messages {
            after_seq: after,
            min_level: level,
            limit: limit.unwrap_or(200),
        },
        other => bail!("unknown query {other:?} (see pb query --help)"),
    };
    if let Some(extra) = pos.next() {
        bail!("unexpected argument {extra:?}");
    }
    Ok(Some(QueryArgs {
        query,
        json,
        socket_path,
    }))
}

fn absolute(cwd: &Path, p: &Path) -> PathBuf {
    if p.is_absolute() {
        p.to_path_buf()
    } else {
        cwd.join(p)
    }
}

/// `path:line[:col]` (1-based) naming an existing file is a position; anything else a name.
pub fn parse_target(arg: &str, cwd: &Path) -> QueryTarget {
    let mut parts = arg.rsplitn(3, ':').collect::<Vec<_>>();
    parts.reverse();
    let numbers: Vec<Option<u32>> = parts[1..].iter().map(|p| p.parse().ok()).collect();
    let as_position = |path: &str, line: u32, col: u32| {
        let p = absolute(cwd, Path::new(path));
        p.is_file().then(|| QueryTarget::Position {
            path: p.to_string_lossy().into_owned(),
            line: line.saturating_sub(1),
            col: col.saturating_sub(1),
        })
    };
    let found = match (parts.as_slice(), numbers.as_slice()) {
        ([path, _, _], [Some(l), Some(c)]) => as_position(path, *l, *c),
        ([head, _, _], [_, Some(l)]) => as_position(&format!("{head}:{}", parts[1]), *l, 1),
        ([path, _], [Some(l)]) => as_position(path, *l, 1),
        _ => None,
    };
    found.unwrap_or_else(|| QueryTarget::Name(arg.to_owned()))
}

/// Where an answer came from.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Answerer {
    Server,
    /// The index on disk, read-only (no server running).
    Index,
}

/// Asks the server at `socket_path`; with none listening, the index of `root` (under
/// `cache_base`) read-only.
pub fn run_query(
    socket_path: &Path,
    root: &Path,
    cache_base: &Path,
    query: &Query,
) -> Result<(QueryReply, Answerer)> {
    match UnixStream::connect(socket_path) {
        Ok(stream) => ask_server(stream, query).map(|r| (r, Answerer::Server)),
        Err(e)
            if matches!(
                e.kind(),
                std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused
            ) =>
        {
            ask_index(root, cache_base, query).map(|r| (r, Answerer::Index))
        }
        Err(e) => Err(e).with_context(|| format!("connect to {}", socket_path.display())),
    }
}

fn ask_server(stream: UnixStream, query: &Query) -> Result<QueryReply> {
    let timeout = Some(Duration::from_secs(30));
    stream.set_read_timeout(timeout)?;
    stream.set_write_timeout(timeout)?;
    let mut writer = BufWriter::new(stream.try_clone()?);
    write_frame(
        &mut writer,
        &ClientMessage::Hello {
            protocol_version: PROTOCOL_VERSION,
            client_name: "pb-query".to_owned(),
        },
    )?;
    write_frame(
        &mut writer,
        &ClientMessage::Query {
            id: 1,
            query: query.clone(),
        },
    )?;
    writer.flush()?;
    let mut reader = BufReader::new(stream);
    loop {
        let msg: ServerMessage =
            read_frame(&mut reader)?.context("the server closed the connection")?;
        match msg {
            ServerMessage::QueryResult { id: 1, reply } => return Ok(reply),
            ServerMessage::QueryError { id: 1, message } => bail!("{message}"),
            ServerMessage::Error { message, .. } => bail!("{message}"),
            _ => {}
        }
    }
}

fn ask_index(root: &Path, cache_base: &Path, query: &Query) -> Result<QueryReply> {
    if matches!(query, Query::Messages { .. }) {
        bail!("no server is running, and messages live only in a running server");
    }
    let dir = editor_index::paths::index_dir(cache_base, root);
    let handle =
        editor_index::IndexHandle::open_read_only(root.to_path_buf(), &dir).with_context(|| {
            format!(
                "no server is running for {}, and it has no index yet (run pb there once)",
                root.display()
            )
        })?;
    let services = editor_server::Services::new(Some(root.to_path_buf()));
    services.set_index(handle);
    services.run_query(query, &editor_server::QueryContext::default())
}

/// One result in `--json` output.
#[derive(Serialize)]
struct HitLine<'a> {
    path: String,
    line: u32,
    col: u32,
    end_line: u32,
    end_col: u32,
    text: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    name: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    kind: Option<&'a str>,
    source: editor_protocol::ResultSource,
    stale: bool,
    generation: u64,
}

#[derive(Serialize)]
struct DepLine<'a> {
    path: String,
    line: u32,
    module: &'a str,
    targets: Vec<String>,
    generation: u64,
}

#[derive(Serialize)]
struct MessageLine<'a> {
    seq: u64,
    level: MessageLevel,
    source: &'a str,
    text: &'a str,
    timestamp_ms: u64,
}

/// A path for output: relative to `cwd` when under it.
pub fn display_path(path: &str, cwd: &Path) -> String {
    Path::new(path)
        .strip_prefix(cwd)
        .map_or_else(|_| path.to_owned(), |p| p.to_string_lossy().into_owned())
}

/// Writes `reply` as text or JSON Lines; returns how many results it had.
pub fn write_reply(
    out: &mut impl Write,
    reply: &QueryReply,
    json: bool,
    cwd: &Path,
) -> Result<usize> {
    match reply {
        QueryReply::Hits(hits) => {
            for h in hits {
                write_hit(out, h, json, cwd)?;
            }
            Ok(hits.len())
        }
        QueryReply::Deps(deps) => {
            for d in deps {
                write_dep(out, d, json, cwd)?;
            }
            Ok(deps.len())
        }
        QueryReply::Status(status) => {
            write_status(out, status, json)?;
            Ok(1)
        }
        QueryReply::Messages(msgs) => {
            for m in msgs {
                write_message(out, m, json)?;
            }
            Ok(msgs.len())
        }
    }
}

fn write_hit(out: &mut impl Write, h: &QueryHit, json: bool, cwd: &Path) -> Result<()> {
    let path = display_path(&h.path, cwd);
    if json {
        let line = HitLine {
            path,
            line: h.line + 1,
            col: h.col + 1,
            end_line: h.end_line + 1,
            end_col: h.end_col + 1,
            text: &h.text,
            name: h.name.as_deref(),
            kind: h.symbol_kind.as_deref(),
            source: h.source,
            stale: h.stale,
            generation: h.generation,
        };
        serde_json::to_writer(&mut *out, &line)?;
        writeln!(out)?;
    } else {
        writeln!(out, "{path}:{}:{}: {}", h.line + 1, h.col + 1, h.text)?;
    }
    Ok(())
}

fn write_dep(out: &mut impl Write, d: &DepRecord, json: bool, cwd: &Path) -> Result<()> {
    let path = display_path(&d.path, cwd);
    let targets: Vec<String> = d.targets.iter().map(|t| display_path(t, cwd)).collect();
    if json {
        serde_json::to_writer(
            &mut *out,
            &DepLine {
                path,
                line: d.line + 1,
                module: &d.module,
                targets,
                generation: d.generation,
            },
        )?;
        writeln!(out)?;
    } else if targets.is_empty() {
        writeln!(out, "{path}:{}:1: {}", d.line + 1, d.module)?;
    } else {
        writeln!(
            out,
            "{path}:{}:1: {} -> {}",
            d.line + 1,
            d.module,
            targets.join(", ")
        )?;
    }
    Ok(())
}

fn write_status(out: &mut impl Write, s: &StatusReport, json: bool) -> Result<()> {
    if json {
        serde_json::to_writer(&mut *out, s)?;
        writeln!(out)?;
        return Ok(());
    }
    if let Some(root) = &s.root {
        writeln!(out, "root: {root}")?;
    }
    match &s.index {
        Some(i) => {
            write!(out, "index: {}", i.state)?;
            if i.total > 0 && i.state != "idle" {
                write!(out, " {}/{}", i.done, i.total)?;
            }
            writeln!(
                out,
                ", {} files, {} definitions, {} edges, generation {}, {} on disk",
                i.files,
                i.definitions,
                i.edges,
                i.generation,
                human_bytes(i.disk_bytes)
            )?;
            if let Some(e) = &i.last_error {
                writeln!(out, "index error: {e}")?;
            }
        }
        None => writeln!(out, "index: off")?,
    }
    if s.lsp.is_empty() {
        writeln!(out, "lsp: none running")?;
    }
    for l in &s.lsp {
        write!(out, "lsp {}: {} ({})", l.language, l.state, l.command)?;
        if l.restarts > 0 {
            write!(out, ", {} restarts", l.restarts)?;
        }
        if l.pending_requests > 0 {
            write!(out, ", {} pending", l.pending_requests)?;
        }
        writeln!(out)?;
        if let Some(e) = &l.last_error {
            writeln!(out, "lsp {} error: {e}", l.language)?;
        }
    }
    match &s.capture {
        Some(c) => writeln!(
            out,
            "capture: {} records, {}",
            c.records,
            human_bytes(c.bytes)
        )?,
        None => writeln!(out, "capture: off")?,
    }
    Ok(())
}

fn write_message(out: &mut impl Write, m: &EditorMessage, json: bool) -> Result<()> {
    if json {
        serde_json::to_writer(
            &mut *out,
            &MessageLine {
                seq: m.seq,
                level: m.level,
                source: &m.source,
                text: &m.text,
                timestamp_ms: m.timestamp_ms,
            },
        )?;
        writeln!(out)?;
    } else {
        let level = serde_json::to_value(m.level)?;
        writeln!(
            out,
            "{} {} {}: {}",
            m.seq,
            level.as_str().unwrap_or("?"),
            m.source,
            m.text
        )?;
    }
    Ok(())
}

fn human_bytes(n: u64) -> String {
    const UNITS: [&str; 4] = ["B", "KiB", "MiB", "GiB"];
    let mut v = n as f64;
    let mut unit = 0;
    while v >= 1024.0 && unit + 1 < UNITS.len() {
        v /= 1024.0;
        unit += 1;
    }
    if unit == 0 {
        format!("{n} B")
    } else {
        format!("{v:.1} {}", UNITS[unit])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(args: &[&str], cwd: &Path) -> QueryArgs {
        parse_query_args(args.iter().map(|s| (*s).to_owned()), cwd)
            .unwrap()
            .unwrap()
    }

    #[test]
    fn targets_are_positions_only_for_existing_files() {
        let tmp = tempfile::tempdir().unwrap();
        std::fs::write(tmp.path().join("a.rs"), "fn a() {}\n").unwrap();
        let abs = tmp.path().join("a.rs").to_string_lossy().into_owned();
        assert_eq!(
            parse_target("a.rs:1:4", tmp.path()),
            QueryTarget::Position {
                path: abs.clone(),
                line: 0,
                col: 3
            }
        );
        assert_eq!(
            parse_target("a.rs:2", tmp.path()),
            QueryTarget::Position {
                path: abs,
                line: 1,
                col: 0
            }
        );
        assert_eq!(
            parse_target("b.rs:1:1", tmp.path()),
            QueryTarget::Name("b.rs:1:1".into())
        );
        assert_eq!(
            parse_target("Vec::new", tmp.path()),
            QueryTarget::Name("Vec::new".into())
        );
    }

    #[test]
    fn arguments_build_queries() {
        let cwd = Path::new("/w");
        let a = parse(
            &["--json", "symbol", "Circ", "--prefix", "--kind", "class"],
            cwd,
        );
        assert!(a.json);
        assert_eq!(
            a.query,
            Query::Symbol {
                query: "Circ".into(),
                mode: NameMatch::Prefix,
                kinds: vec!["class".into()],
                limit: 50
            }
        );
        assert_eq!(
            parse(&["grep", "-i", "-e", "a.c", "--limit", "3"], cwd).query,
            Query::Grep {
                pattern: "a.c".into(),
                regex: true,
                case_insensitive: true,
                limit: 3
            }
        );
        assert_eq!(
            parse(&["deps", "src/lib.rs", "--importers"], cwd).query,
            Query::Deps {
                path: "/w/src/lib.rs".into(),
                direction: DepsDirection::Importers
            }
        );
        assert_eq!(
            parse(&["grep", "--", "-x"], cwd).query,
            Query::Grep {
                pattern: "-x".into(),
                regex: false,
                case_insensitive: false,
                limit: 1000
            }
        );
        assert!(parse_query_args(["frobnicate".to_owned()].into_iter(), cwd).is_err());
        assert!(parse_query_args(["def".to_owned()].into_iter(), cwd).is_err());
        assert!(
            parse_query_args(["--help".to_owned()].into_iter(), cwd)
                .unwrap()
                .is_none()
        );
    }
}
