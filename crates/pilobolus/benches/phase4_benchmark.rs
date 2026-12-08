//! Phase 4 benchmarks: the index, `pb query`, and the hot path with indexing, language
//! servers and capture on and off.
//!
//! Two parts. The *report* measures the Phase 4 targets on a generated corpus (p50/p99 over
//! `PB_BENCH_QUERIES` samples per query kind) and prints a table, also written to
//! `<PB_BENCH_DIR>/report-<corpus>.md`. The *criterion benches* after it track small fixed
//! workloads for regressions.
//!
//! | Variable | Default | |
//! | --- | --- | --- |
//! | `PB_BENCH_FILES` | 4000 | corpus files (the Phase 4 target scale is 100000) |
//! | `PB_BENCH_FILE_KB` | 20 | average file size in KiB |
//! | `PB_BENCH_DEFS` | 50 | definitions per file |
//! | `PB_BENCH_QUERIES` | 10000 | samples per query kind |
//! | `PB_BENCH_DIR` | `$TMPDIR/pilobolus-bench` | corpus, index caches and report (never the repo) |
//! | `PB_BENCH_REPORT` | `1` | `0` runs only the criterion benches |
//!
//! The corpus comes from a fixed seed, so a size is the same corpus on every machine: half
//! Rust, a quarter Python, a quarter Lua, files that import each other, and functions that
//! call each other. It is generated once per size and kept.
//!
//! *Cold* numbers here are a freshly opened index in a process that has not queried it; the
//! OS page cache stays warm (dropping it needs root).

use anyhow::{Context, Result, bail};
use criterion::{BatchSize, Criterion};
use editor_index::{
    EdgeKind, GrepQuery, Index, IndexHandle, IndexOptions, IndexState, MatchMode, Overlay, Site,
    SymbolKind,
};
use editor_protocol::{
    CaptureEvent, ClientMessage, InputEvent, KeyCode, KeyEvent, NameMatch, PROTOCOL_VERSION, Query,
    QueryReply, ServerMessage, ViewId, ViewportSize,
};
use editor_server::{
    CaptureSectionConfig, EditorConfig, IndexSectionConfig, LspSectionConfig, LspServerConfig,
    Services, UnixSocketServer, UnixSocketServerHandle, WorkspaceServer, connect_unix,
};
use std::fmt::Write as _;
use std::hint::black_box;
use std::io::Write;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

// ---------------------------------------------------------------------------------------
// Corpus

#[derive(Clone, Copy, Debug)]
struct Spec {
    files: usize,
    file_bytes: usize,
    defs_per_file: usize,
    seed: u64,
}

impl Spec {
    fn from_env() -> Self {
        Self {
            files: env_usize("PB_BENCH_FILES", 4000),
            file_bytes: env_usize("PB_BENCH_FILE_KB", 20) * 1024,
            defs_per_file: env_usize("PB_BENCH_DEFS", 50),
            seed: 4,
        }
    }

    fn label(&self) -> String {
        format!(
            "{}f-{}k-{}d-s{}-g3",
            self.files,
            self.file_bytes / 1024,
            self.defs_per_file,
            self.seed
        )
    }

    fn name_pool(&self) -> usize {
        (self.files * self.defs_per_file / 2).max(16)
    }
}

fn env_usize(name: &str, default: usize) -> usize {
    std::env::var(name)
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(default)
}

/// splitmix64: small, seedable, the same everywhere.
struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed)
    }

    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    fn below(&mut self, n: usize) -> usize {
        (self.next() % n.max(1) as u64) as usize
    }
}

/// Word `i` of 6400: four to seven letters drawn with English letter frequencies, so words
/// share common trigrams ("the", "ent") but not all of them, as identifiers in real code do.
fn word(i: usize) -> String {
    const LETTERS: &[u8] = b"eeeeeeeeeeeettttttttaaaaaaaaooooooooiiiiiiinnnnnnnsssssshhhhhrrrrrrdddllllcccuuummwwffggyyppbbvk";
    let mut rng = Rng::new(0x5EED_0000 + (i % 6400) as u64);
    let len = 4 + rng.below(4);
    (0..len)
        .map(|_| LETTERS[rng.below(LETTERS.len())] as char)
        .collect()
}

/// Name `k`: two words, so names share words (and trigrams) the way real identifiers do,
/// without every file holding every name's trigrams.
fn name_words(k: usize) -> (String, String) {
    let a = k.wrapping_mul(7919) % 6400;
    let b = (k / 6400 + k.wrapping_mul(31)) % 6400;
    (word(a), word(b))
}

fn fn_name(k: usize) -> String {
    let (a, b) = name_words(k);
    format!("{a}_{b}")
}

fn capitalized(s: &str) -> String {
    let mut c = s.chars();
    c.next()
        .map(|f| f.to_ascii_uppercase().to_string() + c.as_str())
        .unwrap_or_default()
}

fn type_name(k: usize) -> String {
    let (a, b) = name_words(k);
    format!("{}{}", capitalized(&a), capitalized(&b))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Lang {
    Rust,
    Python,
    Lua,
}

fn file_lang(f: usize) -> Lang {
    match f % 4 {
        0 | 1 => Lang::Rust,
        2 => Lang::Python,
        _ => Lang::Lua,
    }
}

fn file_rel(f: usize) -> String {
    match file_lang(f) {
        Lang::Rust => format!("rs/c{}/m{f}.rs", f / 400),
        Lang::Python => format!("py/p{}/m{f}.py", f / 400),
        Lang::Lua => format!("lua/l{}/m{f}.lua", f / 400),
    }
}

/// A file of the corpus, and the definition names it holds.
fn gen_file(spec: &Spec, f: usize) -> (String, Vec<String>) {
    let mut rng = Rng::new(spec.seed.wrapping_mul(1_000_003).wrapping_add(f as u64));
    let pool = spec.name_pool();
    let lang = file_lang(f);
    let mut out = String::with_capacity(spec.file_bytes + 256);
    let mut defs = Vec::with_capacity(spec.defs_per_file);
    // Imports of other files of the same language.
    for _ in 0..3 {
        let mut g = rng.below(spec.files);
        while file_lang(g) != lang {
            g = (g + 1) % spec.files;
        }
        let k = rng.below(pool);
        match lang {
            Lang::Rust => {
                let _ = writeln!(out, "use crate::c{}::m{g}::{};", g / 400, fn_name(k));
            }
            Lang::Python => {
                let _ = writeln!(out, "from p{}.m{g} import {}", g / 400, fn_name(k));
            }
            Lang::Lua => {
                let _ = writeln!(out, "local m{g} = require(\"l{}.m{g}\")", g / 400);
            }
        }
    }
    if lang == Lang::Lua {
        out.push_str("local M = {}\n");
    }
    out.push('\n');
    let per_def = spec.file_bytes / spec.defs_per_file.max(1);
    for j in 0..spec.defs_per_file {
        let k = rng.below(pool);
        let start = out.len();
        let body_lines = |out: &mut String, rng: &mut Rng, indent: &str, local: &str, end: &str| {
            let mut i = 1;
            while out.len() - start + 24 < per_def {
                let callee = fn_name(rng.below(pool));
                let _ = writeln!(
                    out,
                    "{indent}{local}v{i} = {callee}(v{}, {}){end}",
                    i - 1,
                    rng.below(100)
                );
                i += 1;
            }
            i - 1
        };
        match lang {
            Lang::Rust => match j % 10 {
                0 => {
                    let name = type_name(k);
                    let _ = writeln!(out, "pub struct {name} {{\n    pub field: usize,\n}}\n");
                    defs.push(name);
                }
                5 => {
                    let name = type_name(k);
                    let _ = writeln!(out, "pub trait {name} {{\n    fn run(&self);\n}}\n");
                    defs.push(name);
                }
                _ => {
                    let name = fn_name(k);
                    let _ = writeln!(out, "pub fn {name}(v0: usize) -> usize {{");
                    let last = body_lines(&mut out, &mut rng, "    ", "let ", ";");
                    let _ = writeln!(out, "    v{last}\n}}\n");
                    defs.push(name);
                }
            },
            Lang::Python => {
                if j % 8 == 0 {
                    let name = type_name(k);
                    let _ = writeln!(out, "class {name}:\n    def run(self, v0):");
                    let last = body_lines(&mut out, &mut rng, "        ", "", "");
                    let _ = writeln!(out, "        return v{last}\n");
                    defs.push(name);
                } else {
                    let name = fn_name(k);
                    let _ = writeln!(out, "def {name}(v0):");
                    let last = body_lines(&mut out, &mut rng, "    ", "", "");
                    let _ = writeln!(out, "    return v{last}\n");
                    defs.push(name);
                }
            }
            Lang::Lua => {
                let name = fn_name(k);
                if j % 2 == 0 {
                    let _ = writeln!(out, "local function {name}(v0)");
                } else {
                    let _ = writeln!(out, "function M.{name}(v0)");
                }
                let last = body_lines(&mut out, &mut rng, "  ", "local ", "");
                let _ = writeln!(out, "  return v{last}\nend\n");
                defs.push(name);
            }
        }
    }
    if lang == Lang::Lua {
        out.push_str("return M\n");
    }
    (out, defs)
}

/// Bytes written and the sampled (name, file) pairs, per generator thread.
type Generated = Result<(u64, Vec<(String, String)>)>;

struct Corpus {
    root: PathBuf,
    bytes: u64,
    /// (definition name, file) for a sample of the definitions.
    sample: Vec<(String, String)>,
}

/// The corpus for `spec`, generated on first use under `dir`.
fn corpus(spec: Spec, dir: &Path) -> Result<Corpus> {
    let root = dir.join(format!("corpus-{}", spec.label()));
    let manifest = dir.join(format!("corpus-{}.manifest", spec.label()));
    if !manifest.exists() {
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join(".git"))?;
        let t = Instant::now();
        let threads = std::thread::available_parallelism().map_or(4, |n| n.get());
        let results: Vec<Generated> = std::thread::scope(|s| {
            let handles: Vec<_> = (0..threads)
                .map(|t| {
                    let root = &root;
                    s.spawn(move || -> Generated {
                        let mut bytes = 0u64;
                        let mut sample = Vec::new();
                        for f in (t..spec.files).step_by(threads) {
                            let (text, defs) = gen_file(&spec, f);
                            let rel = file_rel(f);
                            let path = root.join(&rel);
                            std::fs::create_dir_all(path.parent().context("parent")?)?;
                            std::fs::write(&path, &text)?;
                            bytes += text.len() as u64;
                            for (j, d) in defs.into_iter().enumerate() {
                                if (f * 31 + j) % 23 == 0 {
                                    sample.push((d, rel.clone()));
                                }
                            }
                        }
                        Ok((bytes, sample))
                    })
                })
                .collect();
            handles
                .into_iter()
                .map(|h| h.join().unwrap_or_else(|_| bail!("generator panicked")))
                .collect()
        });
        let mut bytes = 0;
        let mut sample = Vec::new();
        for r in results {
            let (b, s) = r?;
            bytes += b;
            sample.extend(s);
        }
        sample.sort();
        let mut m = format!("{bytes}\n");
        for (name, rel) in &sample {
            let _ = writeln!(m, "{name}\t{rel}");
        }
        std::fs::write(&manifest, m)?;
        eprintln!(
            "phase4: generated {} ({} files, {:.0} MB) in {:.1}s",
            root.display(),
            spec.files,
            bytes as f64 / 1e6,
            t.elapsed().as_secs_f64()
        );
    }
    let text = std::fs::read_to_string(&manifest)?;
    let mut lines = text.lines();
    let bytes: u64 = lines.next().context("manifest")?.parse()?;
    let sample = lines
        .filter_map(|l| {
            l.split_once('\t')
                .map(|(a, b)| (a.to_owned(), b.to_owned()))
        })
        .collect();
    Ok(Corpus {
        root: std::fs::canonicalize(root)?,
        bytes,
        sample,
    })
}

// ---------------------------------------------------------------------------------------
// Measuring

#[derive(Default)]
struct Samples(Vec<f64>);

impl Samples {
    fn time<R>(&mut self, f: impl FnOnce() -> R) -> R {
        let t = Instant::now();
        let r = f();
        self.0.push(t.elapsed().as_secs_f64() * 1e3);
        r
    }

    fn pct(&self, p: f64) -> f64 {
        let mut v = self.0.clone();
        v.sort_by(f64::total_cmp);
        if v.is_empty() {
            return f64::NAN;
        }
        v[((v.len() - 1) as f64 * p / 100.0).round() as usize]
    }
}

struct Report {
    rows: Vec<String>,
}

impl Report {
    fn row(&mut self, what: &str, measured: String, target: &str, ok: Option<bool>) {
        let verdict = match ok {
            Some(true) => "met",
            Some(false) => "**missed**",
            None => "",
        };
        let line = format!("| {what} | {measured} | {target} | {verdict} |");
        println!("{line}");
        self.rows.push(line);
    }

    fn latency(&mut self, what: &str, s: &Samples, target: &str, check: impl Fn(f64, f64) -> bool) {
        let (p50, p99) = (s.pct(50.0), s.pct(99.0));
        self.row(
            what,
            format!("p50 {p50:.3} ms, p99 {p99:.3} ms (n={})", s.0.len()),
            target,
            Some(check(p50, p99)),
        );
    }
}

fn wait_idle(h: &IndexHandle, limit: Duration) -> Result<()> {
    let t = Instant::now();
    loop {
        let st = h.status();
        if st.state == IndexState::Idle && st.generation > 0 {
            return Ok(());
        }
        if st.state == IndexState::Failed {
            bail!("index failed: {:?}", st.last_error);
        }
        if t.elapsed() > limit {
            bail!("index not idle after {limit:?}: {st:?}");
        }
        std::thread::sleep(Duration::from_millis(5));
    }
}

fn dir_bytes(dir: &Path) -> u64 {
    let Ok(rd) = std::fs::read_dir(dir) else {
        return 0;
    };
    rd.filter_map(Result::ok)
        .map(|e| match e.file_type() {
            Ok(t) if t.is_dir() => dir_bytes(&e.path()),
            _ => e.metadata().map_or(0, |m| m.len()),
        })
        .sum()
}

fn max_rss_bytes(usage: &nix::sys::resource::Usage) -> u64 {
    let v = u64::try_from(usage.max_rss()).unwrap_or(0);
    if cfg!(target_os = "macos") {
        v
    } else {
        v * 1024
    }
}

/// Runs this binary in a child `mode` (see [`child_main`]); returns its output lines and its
/// peak memory: the physical footprint on macOS, RSS elsewhere.
fn child(mode: &str, envs: &[(&str, String)]) -> Result<(Vec<String>, u64)> {
    let exe = std::env::current_exe()?;
    let mut cmd = Command::new(exe);
    cmd.env("PB_BENCH_CHILD", mode)
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit());
    for (k, v) in envs {
        cmd.env(k, v);
    }
    let out = cmd.output()?;
    if !out.status.success() {
        bail!("child {mode} failed: {:?}", out.status);
    }
    let lines: Vec<String> = String::from_utf8_lossy(&out.stdout)
        .lines()
        .map(str::to_owned)
        .collect();
    let value = |key: &str| {
        lines
            .iter()
            .find_map(|l| l.strip_prefix(key).and_then(|v| v.parse::<u64>().ok()))
    };
    // The footprint where there is one (it leaves out the database's clean mmap pages).
    let mem = value("footprint ")
        .or_else(|| value("rss "))
        .context("child printed no memory figure")?;
    Ok((lines, mem))
}

/// The child half of [`child`]: prints its results and its own peak RSS.
fn child_main(mode: &str) -> Result<()> {
    let root = PathBuf::from(std::env::var("PB_BENCH_ROOT").unwrap_or_default());
    let cache = PathBuf::from(std::env::var("PB_BENCH_CACHE").unwrap_or_default());
    match mode {
        "baseline" => {}
        "build" => {
            let _ = std::fs::remove_dir_all(&cache);
            let opts =
                IndexOptions::new(root.clone(), editor_index::paths::index_dir(&cache, &root));
            let threads = opts.threads;
            let t = Instant::now();
            let index = Index::open(opts)?;
            wait_idle(&index.handle(), Duration::from_secs(3600))?;
            let secs = t.elapsed().as_secs_f64();
            let st = index.handle().status();
            println!(
                "{secs} {threads} {} {} {}",
                st.files, st.definitions, st.db_bytes
            );
            drop(index);
        }
        "server-off" | "server-on" => {
            let on = mode == "server-on";
            let sock = cache.join(format!("rss-{}.sock", std::process::id()));
            let (handle, _) = start_server(&root, &cache, &sock, features(on))?;
            let mut c = Client::connect(&sock)?;
            c.attach(&root.join(file_rel(0)))?;
            if on {
                c.wait_index_idle(Duration::from_secs(600))?;
            }
            for i in 0..200 {
                c.key(KeyEvent::char(if i % 2 == 0 { 'j' } else { 'k' }))?;
            }
            drop(c);
            let _ = handle.shutdown();
        }
        other => bail!("unknown child mode {other}"),
    }
    let me = nix::sys::resource::getrusage(nix::sys::resource::UsageWho::RUSAGE_SELF)?;
    println!("rss {}", max_rss_bytes(&me));
    if let Some(peak) = footprint_peak() {
        println!("footprint {peak}");
    }
    Ok(())
}

/// macOS's peak physical footprint of this process: dirty and compressed memory, without the
/// clean pages of files read through mmap (the index database), which RSS counts.
fn footprint_peak() -> Option<u64> {
    if !cfg!(target_os = "macos") {
        return None;
    }
    let out = Command::new("footprint")
        .args(["--noCategories", "-f", "bytes"])
        .arg(std::process::id().to_string())
        .output()
        .ok()?;
    String::from_utf8_lossy(&out.stdout).lines().find_map(|l| {
        let v = l.trim().strip_prefix("phys_footprint_peak:")?;
        v.trim().trim_end_matches(" B").trim().parse().ok()
    })
}

// ---------------------------------------------------------------------------------------
// A socket client and servers with features on or off

fn features(on: bool) -> EditorConfig {
    if on {
        // A language server that never answers: the editor must not notice.
        let mut lsp = LspSectionConfig::default();
        for lang in ["rust", "python", "lua"] {
            lsp.servers.insert(
                lang.to_owned(),
                LspServerConfig {
                    command: Some("sleep".into()),
                    args: Some(vec!["3600".into()]),
                    ..LspServerConfig::default()
                },
            );
        }
        EditorConfig {
            lsp,
            ..EditorConfig::default()
        }
    } else {
        EditorConfig {
            index: IndexSectionConfig {
                enabled: false,
                ..IndexSectionConfig::default()
            },
            lsp: LspSectionConfig {
                enabled: false,
                ..LspSectionConfig::default()
            },
            capture: CaptureSectionConfig {
                enabled: false,
                ..CaptureSectionConfig::default()
            },
            ..EditorConfig::default()
        }
    }
}

fn start_server(
    root: &Path,
    cache: &Path,
    sock: &Path,
    config: EditorConfig,
) -> Result<(UnixSocketServerHandle, Instant)> {
    let t = Instant::now();
    let mut services = Services::new(Some(root.to_path_buf()));
    services.set_cache_base(cache.to_path_buf());
    let _ = std::fs::remove_file(sock);
    let server = UnixSocketServer::bind_with_services(
        sock,
        WorkspaceServer::with_config(config, None),
        services,
    )?;
    Ok((server.spawn(), t))
}

struct Client {
    conn: editor_protocol::StreamEndpoint<UnixStream, UnixStream>,
    view: ViewId,
    seq: u64,
    next_id: u64,
}

impl Client {
    fn connect(sock: &Path) -> Result<Self> {
        use editor_protocol::MessageSender as _;
        let mut conn = connect_unix(sock)?;
        conn.send(&ClientMessage::Hello {
            protocol_version: PROTOCOL_VERSION,
            client_name: "bench".into(),
        })?;
        Ok(Self {
            conn,
            view: ViewId(0),
            seq: 0,
            next_id: 0,
        })
    }

    fn recv(&mut self) -> Result<ServerMessage> {
        use editor_protocol::MessageReceiver as _;
        self.conn.recv()?.context("server closed the connection")
    }

    /// Attaches a view to `path`; returns when its first frame arrived.
    fn attach(&mut self, path: &Path) -> Result<()> {
        use editor_protocol::MessageSender as _;
        self.conn.send(&ClientMessage::AttachView {
            document: Some(path.to_string_lossy().into_owned()),
            size: ViewportSize::new(120, 40),
        })?;
        loop {
            match self.recv()? {
                ServerMessage::ViewAttached { view_id, .. } => self.view = view_id,
                ServerMessage::ViewUpdate(_) if self.view != ViewId(0) => return Ok(()),
                ServerMessage::Error { message, .. } => bail!("{message}"),
                _ => {}
            }
        }
    }

    /// Sends a key and waits for the frame that answers it.
    fn key(&mut self, key: KeyEvent) -> Result<()> {
        use editor_protocol::MessageSender as _;
        self.seq += 1;
        let seq = self.seq;
        self.conn.send(&ClientMessage::Input {
            view_id: self.view,
            seq,
            event: InputEvent::Key(key),
        })?;
        loop {
            if let ServerMessage::ViewUpdate(d) = self.recv()?
                && d.ack_seq >= seq
            {
                return Ok(());
            }
        }
    }

    fn query(&mut self, query: Query) -> Result<QueryReply> {
        use editor_protocol::MessageSender as _;
        self.next_id += 1;
        let id = self.next_id;
        self.conn.send(&ClientMessage::Query { id, query })?;
        loop {
            match self.recv()? {
                ServerMessage::QueryResult { id: got, reply } if got == id => return Ok(reply),
                ServerMessage::QueryError { id: got, message } if got == id => bail!("{message}"),
                _ => {}
            }
        }
    }

    /// `idle`, `indexing`, …; `None` with the index off.
    fn index_state(&mut self) -> Result<Option<String>> {
        match self.query(Query::Status)? {
            QueryReply::Status(s) => Ok(s.index.map(|i| i.state)),
            _ => bail!("unexpected reply"),
        }
    }

    fn wait_index_idle(&mut self, limit: Duration) -> Result<()> {
        let t = Instant::now();
        while self.index_state()?.as_deref() != Some("idle") {
            if t.elapsed() > limit {
                bail!("index not idle after {limit:?}");
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        Ok(())
    }
}

// ---------------------------------------------------------------------------------------
// The report

fn report() -> Result<()> {
    let spec = Spec::from_env();
    let samples = env_usize("PB_BENCH_QUERIES", 10_000);
    let dir = std::env::var_os("PB_BENCH_DIR").map_or_else(
        || std::env::temp_dir().join("pilobolus-bench"),
        PathBuf::from,
    );
    std::fs::create_dir_all(&dir)?;
    let c = corpus(spec, &dir)?;
    let mb = c.bytes as f64 / 1e6;
    let mut r = Report { rows: Vec::new() };
    println!(
        "\n## Phase 4 report: {} files, {:.0} MB, {} definitions/file ({}, {})\n",
        spec.files,
        mb,
        spec.defs_per_file,
        std::env::consts::OS,
        std::env::consts::ARCH
    );
    println!("| Measure | Result | Target | |\n| --- | --- | --- | --- |");
    r.rows
        .push("| Measure | Result | Target | |\n| --- | --- | --- | --- |".into());

    // Build, in a child process so its peak memory is its own.
    let cache = dir.join(format!("cache-{}", spec.label()));
    let env = [
        ("PB_BENCH_ROOT", c.root.to_string_lossy().into_owned()),
        ("PB_BENCH_CACHE", cache.to_string_lossy().into_owned()),
    ];
    let (base_lines, base_rss) = child("baseline", &env)?;
    drop(base_lines);
    let (lines, build_rss) = child("build", &env)?;
    let f: Vec<f64> = lines
        .first()
        .context("build output")?
        .split(' ')
        .filter_map(|x| x.parse().ok())
        .collect();
    let (secs, threads, files, defs) = (f[0], f[1], f[2], f[3]);
    let per_core = mb / secs / threads;
    r.row(
        "Initial build",
        format!("{secs:.1} s for {files} files / {defs} definitions; {:.0} MB/s on {threads} threads = {per_core:.1} MB/s per thread", mb / secs),
        "≥ 20 MB/s per core",
        Some(per_core >= 20.0),
    );
    let index_dir = editor_index::paths::index_dir(&cache, &c.root);
    let db = dir_bytes(&index_dir);
    r.row(
        "Index on disk",
        format!(
            "{:.0} MB = {:.2}× source",
            db as f64 / 1e6,
            db as f64 / c.bytes as f64
        ),
        "≤ 1× source",
        Some(db <= c.bytes),
    );
    let growth = build_rss.saturating_sub(base_rss);
    r.row(
        "Peak memory while building (growth; macOS: physical footprint, else RSS)",
        format!("{:.0} MB", growth as f64 / 1e6),
        "heap growth ≤ 300 MB",
        Some(growth <= 300_000_000),
    );

    // Second launch: open, then the first correct answer.
    let mut launch = Samples::default();
    let mut cold_symbol = Samples::default();
    let mut cold_grep = Samples::default();
    let mut rng = Rng::new(99);
    let ov = Overlay::default();
    for _ in 0..20 {
        let (name, rel) = &c.sample[rng.below(c.sample.len())];
        let t = Instant::now();
        let index = Index::open(IndexOptions::new(c.root.clone(), index_dir.clone()))?;
        let h = index.handle();
        let hits = h.definitions(name, &[], &ov)?;
        launch.0.push(t.elapsed().as_secs_f64() * 1e3);
        if !hits.iter().any(|h| &h.path == rel) {
            bail!("second launch: {name} not found in {rel}");
        }
        let (name2, _) = &c.sample[rng.below(c.sample.len())];
        cold_symbol.time(|| h.symbols(name2, MatchMode::Exact, &[], 50, &ov))?;
        let (name3, _) = &c.sample[rng.below(c.sample.len())];
        cold_grep.time(|| {
            h.grep(
                &GrepQuery {
                    pattern: name3.clone(),
                    regex: false,
                    case_insensitive: false,
                    limit: 200,
                },
                &ov,
            )
        })?;
        drop(index);
    }
    r.row(
        "Second launch → previous index answers",
        format!(
            "p50 {:.1} ms, max {:.1} ms (n=20)",
            launch.pct(50.0),
            launch.pct(100.0)
        ),
        "≤ 200 ms",
        Some(launch.pct(100.0) <= 200.0),
    );
    r.row(
        "Cold: first symbol query after opening",
        format!(
            "p50 {:.2} ms, max {:.2} ms",
            cold_symbol.pct(50.0),
            cold_symbol.pct(100.0)
        ),
        "(no target)",
        None,
    );
    r.row(
        "Cold: first literal grep after opening",
        format!(
            "p50 {:.2} ms, max {:.2} ms",
            cold_grep.pct(50.0),
            cold_grep.pct(100.0)
        ),
        "(no target)",
        None,
    );

    // Warm queries on an open index.
    let index = Index::open(IndexOptions::new(c.root.clone(), index_dir.clone()))?;
    let h = index.handle();
    wait_idle(&h, Duration::from_secs(600))?;
    let _ = h.symbols("warm", MatchMode::Fuzzy, &[], 50, &ov)?;
    let pick = |rng: &mut Rng| &c.sample[rng.below(c.sample.len())];
    let mut s = Samples::default();
    for _ in 0..samples {
        let (name, _) = pick(&mut rng);
        black_box(s.time(|| h.symbols(name, MatchMode::Exact, &[], 50, &ov))?);
    }
    r.latency(
        "Symbol search, exact (warm)",
        &s,
        "p99 ≤ 5 ms",
        |_, p99| p99 <= 5.0,
    );
    let mut s = Samples::default();
    for _ in 0..samples {
        let (name, _) = pick(&mut rng);
        let prefix = &name[..name.len().min(8)];
        black_box(s.time(|| h.symbols(prefix, MatchMode::Prefix, &[], 50, &ov))?);
    }
    r.latency(
        "Symbol search, prefix (warm)",
        &s,
        "p99 ≤ 5 ms",
        |_, p99| p99 <= 5.0,
    );
    let mut s = Samples::default();
    for _ in 0..samples {
        let (name, _) = pick(&mut rng);
        // What a person types for `tenor_sail`: "tensai".
        let q: String = name.split('_').map(|p| &p[..p.len().min(3)]).collect();
        black_box(s.time(|| h.symbols(&q, MatchMode::Fuzzy, &[], 50, &ov))?);
    }
    r.latency(
        "Symbol search, fuzzy (warm)",
        &s,
        "p99 ≤ 5 ms",
        |_, p99| p99 <= 5.0,
    );
    let mut s = Samples::default();
    for _ in 0..samples {
        let (name, _) = pick(&mut rng);
        let prefix = &name[..name.len().min(6)];
        black_box(
            s.time(|| h.symbols(prefix, MatchMode::Prefix, &[SymbolKind::Function], 50, &ov))?,
        );
    }
    r.latency(
        "Symbol search, prefix + kind filter (warm)",
        &s,
        "p99 ≤ 5 ms",
        |_, p99| p99 <= 5.0,
    );
    let mut s = Samples::default();
    for _ in 0..samples {
        let (name, _) = pick(&mut rng);
        black_box(s.time(|| h.definitions(name, &[], &ov))?);
    }
    r.latency(
        "Definition candidates (warm)",
        &s,
        "p99 ≤ 5 ms",
        |_, p99| p99 <= 5.0,
    );

    // References from stored edges: 10 per definition for a sample of definitions.
    let with_edges = c.sample.len().min(20_000);
    let mut defs = Vec::with_capacity(with_edges);
    let mut edges = Vec::new();
    for (name, rel) in c.sample.iter().take(with_edges) {
        let Some(d) = h
            .definitions(name, &[], &ov)?
            .into_iter()
            .find(|x| &x.path == rel)
        else {
            continue;
        };
        let def = Site {
            path: d.path.clone(),
            span: d.span,
            hash: h.hash_of(&d.path, &ov).unwrap_or(0),
        };
        for _ in 0..10 {
            let other = file_rel(rng.below(spec.files));
            let mut span = d.span;
            span.line = rng.below(200) as u32;
            edges.push(editor_index::Edge {
                kind: EdgeKind::Reference,
                name: name.clone(),
                def: def.clone(),
                site: Site {
                    hash: h.hash_of(&other, &ov).unwrap_or(0),
                    path: other,
                    span,
                },
            });
        }
        defs.push(def);
    }
    let n_edges = edges.len();
    for chunk in edges.chunks(50_000) {
        h.record_edges(chunk.to_vec(), Vec::new());
    }
    h.sync();
    let mut s = Samples::default();
    for _ in 0..samples {
        let d = &defs[rng.below(defs.len())];
        let hits = s.time(|| {
            h.edges_from_def(&d.path, d.span.line, d.span.col, EdgeKind::Reference, &ov)
        })?;
        if hits.len() < 10 {
            bail!(
                "expected 10 stored references for {}:{}, got {}",
                d.path,
                d.span.line,
                hits.len()
            );
        }
    }
    r.latency(
        &format!("References from stored edges ({n_edges} edges stored)"),
        &s,
        "p99 ≤ 10 ms",
        |_, p99| p99 <= 10.0,
    );

    // Literal search: one definition's name (a few files), a name fragment (many), a keyword.
    let mut rare = Samples::default();
    let mut common = Samples::default();
    let mut regex = Samples::default();
    let grep = |pattern: String, regex: bool| GrepQuery {
        pattern,
        regex,
        case_insensitive: false,
        limit: 200,
    };
    for i in 0..samples {
        let (name, _) = pick(&mut rng);
        if i % 2 == 0 {
            black_box(rare.time(|| h.grep(&grep(name.clone(), false), &ov))?);
        } else {
            // One word and the underscore: in a good share of the files.
            let frag = format!("{}_", word(rng.below(6400)));
            black_box(common.time(|| h.grep(&grep(frag, false), &ov))?);
        }
    }
    for _ in 0..samples / 10 {
        let pat = format!(
            r"\b{}_\w+{}\b",
            word(rng.below(6400)),
            &word(rng.below(6400))[3..]
        );
        black_box(regex.time(|| h.grep(&grep(pat, true), &ov))?);
    }
    let mut all = Samples(rare.0.iter().chain(&common.0).copied().collect());
    all.0.sort_by(f64::total_cmp);
    r.latency(
        "Literal grep, all (warm, limit 200)",
        &all,
        "p50 ≤ 20 ms, p99 ≤ 100 ms",
        |p50, p99| p50 <= 20.0 && p99 <= 100.0,
    );
    r.latency(
        "  of which a full name (few files)",
        &rare,
        "",
        |p50, p99| p50 <= 20.0 && p99 <= 100.0,
    );
    r.latency(
        "  of which a name fragment (many files)",
        &common,
        "",
        |p50, p99| p50 <= 20.0 && p99 <= 100.0,
    );
    r.latency(
        "Regex grep `\\bword_\\w+xy\\b` (warm)",
        &regex,
        "(no target)",
        |_, _| true,
    );
    drop(index);

    // Through the server: pb query, save → visible, the hot path.
    let sock = dir.join("bench.sock");
    let (server, _) = start_server(&c.root, &cache, &sock, features(true))?;
    let mut client = Client::connect(&sock)?;
    client.wait_index_idle(Duration::from_secs(600))?;
    let mut s = Samples::default();
    for _ in 0..1000 {
        let (name, _) = pick(&mut rng);
        black_box(s.time(|| {
            client.query(Query::Definition {
                target: editor_protocol::QueryTarget::Name(name.clone()),
                kinds: Vec::new(),
            })
        })?);
    }
    r.latency(
        "Definition query over an open socket (server side of `pb query def`)",
        &s,
        "(no target)",
        |_, _| true,
    );
    let pb = env!("CARGO_BIN_EXE_pb");
    let mut s = Samples::default();
    for _ in 0..300 {
        let (name, _) = pick(&mut rng);
        let out = s.time(|| {
            // Without cargo's DYLD_* library paths, as from a shell: with them, dyld alone
            // takes ~20 ms on macOS.
            Command::new(pb)
                .env_remove("DYLD_FALLBACK_LIBRARY_PATH")
                .env_remove("DYLD_LIBRARY_PATH")
                .args(["query", "--socket"])
                .arg(&sock)
                .args(["def", name])
                .current_dir(&c.root)
                .output()
        })?;
        if !out.status.success() || out.stdout.is_empty() {
            bail!(
                "pb query def {name}: {}",
                String::from_utf8_lossy(&out.stderr)
            );
        }
    }
    r.row(
        "`pb query def`, process start → output (server running)",
        format!(
            "p50 {:.1} ms, p99 {:.1} ms (n=300)",
            s.pct(50.0),
            s.pct(99.0)
        ),
        "≤ 20 ms",
        Some(s.pct(50.0) <= 20.0),
    );

    let mut s = Samples::default();
    for i in 0..100 {
        let rel = file_rel(4 * rng.below(spec.files / 4));
        let path = c.root.join(&rel);
        let mut text = std::fs::read_to_string(&path)?;
        let name = format!("fresh_symbol_{}_{i}", std::process::id());
        let _ = writeln!(text, "pub fn {name}() {{}}");
        let t = Instant::now();
        std::fs::write(&path, &text)?;
        loop {
            let reply = client.query(Query::Symbol {
                query: name.clone(),
                mode: NameMatch::Exact,
                kinds: Vec::new(),
                limit: 5,
            })?;
            if matches!(&reply, QueryReply::Hits(h) if !h.is_empty()) {
                break;
            }
            if t.elapsed() > Duration::from_secs(10) {
                bail!("{name} never became visible");
            }
            std::thread::sleep(Duration::from_millis(1));
        }
        s.0.push(t.elapsed().as_secs_f64() * 1e3);
        // Put the file back for the next run of the benchmark.
        let restored = text
            .trim_end_matches(&format!("pub fn {name}() {{}}\n"))
            .to_owned();
        std::fs::write(&path, restored)?;
    }
    r.row(
        "Outside write → visible in query results (watcher debounce included)",
        format!(
            "p50 {:.1} ms, p95 {:.1} ms (n=100)",
            s.pct(50.0),
            s.pct(95.0)
        ),
        "p95 ≤ 100 ms",
        Some(s.pct(95.0) <= 100.0),
    );
    drop(client);
    let _ = server.shutdown();

    // The hot path: first frame and keystrokes, features off vs on.
    let file = c.root.join(file_rel(0));
    let mut first = [Samples::default(), Samples::default()];
    for i in 0..200 {
        let on = i % 2 == 1;
        let sock = dir.join(format!("first-{i}.sock"));
        let (srv, t) = start_server(&c.root, &cache, &sock, features(on))?;
        let mut cl = Client::connect(&sock)?;
        cl.attach(&file)?;
        first[usize::from(on)]
            .0
            .push(t.elapsed().as_secs_f64() * 1e3);
        drop(cl);
        let _ = srv.shutdown();
        let _ = std::fs::remove_file(&sock);
    }
    r.latency(
        "Server start → first frame, features off",
        &first[0],
        "≤ 10 ms",
        |_, p99| p99 <= 10.0,
    );
    // "Off is never slower than on", checked within run-to-run noise here (10% + 0.1 ms):
    // the budget column says so, so a report never claims a strict bound it did not test.
    let not_slower = |off: f64, on: f64| off <= on * 1.1 + 0.1;
    const OFF_NOT_SLOWER: &str = "off ≤ on × 1.1 + 0.1 ms";
    let off_p50 = first[0].pct(50.0);
    r.latency(
        "Server start → first frame, index + LSP (hung server) + capture on",
        &first[1],
        &format!("≤ 10 ms, and {OFF_NOT_SLOWER}"),
        |p50, p99| p99 <= 10.0 && not_slower(off_p50, p50),
    );
    let keystrokes = |config: EditorConfig, fresh_cache: bool| -> Result<(Samples, bool)> {
        let cache = if fresh_cache {
            let fresh = dir.join("cache-fresh");
            let _ = std::fs::remove_dir_all(&fresh);
            fresh
        } else {
            cache.clone()
        };
        let sock = dir.join("keys.sock");
        let (srv, _) = start_server(&c.root, &cache, &sock, config)?;
        let mut cl = Client::connect(&sock)?;
        cl.attach(&file)?;
        let mut st = Client::connect(&sock)?;
        if !fresh_cache && st.index_state()?.is_some() {
            st.wait_index_idle(Duration::from_secs(600))?;
        }
        cl.key(KeyEvent::char('i'))?;
        let mut s = Samples::default();
        for i in 0..samples {
            let key = if i % 2 == 0 {
                KeyEvent::char('x')
            } else {
                KeyEvent::key(KeyCode::Backspace)
            };
            s.time(|| cl.key(key))?;
        }
        let still_building = fresh_cache && st.index_state()?.as_deref() != Some("idle");
        drop(cl);
        drop(st);
        let _ = srv.shutdown();
        if fresh_cache {
            let _ = std::fs::remove_dir_all(dir.join("cache-fresh"));
        }
        Ok((s, still_building))
    };
    let (off, _) = keystrokes(features(false), false)?;
    r.latency(
        "Keystroke round trip over the socket, features off",
        &off,
        "≤ 1 ms",
        |_, p99| p99 <= 1.0,
    );
    let (on, _) = keystrokes(features(true), false)?;
    r.latency(
        "Keystroke round trip, features on (idle index, hung LSP)",
        &on,
        "≤ 1 ms",
        |_, p99| p99 <= 1.0,
    );
    r.row(
        "Keystroke p50, off vs on",
        format!("{:.3} ms vs {:.3} ms", off.pct(50.0), on.pct(50.0)),
        OFF_NOT_SLOWER,
        Some(not_slower(off.pct(50.0), on.pct(50.0))),
    );
    let (building, still) = keystrokes(features(true), true)?;
    r.latency(
        &format!(
            "Keystroke round trip while the index builds from scratch{}",
            if still {
                ""
            } else {
                " (build ended during sampling)"
            }
        ),
        &building,
        "≤ 1 ms",
        |_, p99| p99 <= 1.0,
    );

    // Memory with everything off vs on (index open, a document attached).
    let (_, off_rss) = child("server-off", &env)?;
    let (_, on_rss) = child("server-on", &env)?;
    r.row(
        "Server peak memory, features off / on (index open)",
        format!(
            "{:.0} MB / {:.0} MB",
            off_rss.saturating_sub(base_rss) as f64 / 1e6,
            on_rss.saturating_sub(base_rss) as f64 / 1e6
        ),
        "off ≤ on; on: heap growth ≤ 300 MB",
        Some(off_rss <= on_rss && on_rss.saturating_sub(base_rss) <= 300_000_000),
    );

    let out = dir.join(format!("report-{}.md", spec.label()));
    let mut f = std::fs::File::create(&out)?;
    writeln!(
        f,
        "Phase 4 report: {} files, {mb:.0} MB, {} definitions/file\n",
        spec.files, spec.defs_per_file
    )?;
    for row in &r.rows {
        writeln!(f, "{row}")?;
    }
    eprintln!("phase4: report written to {}", out.display());
    Ok(())
}

// ---------------------------------------------------------------------------------------
// Criterion benches: small fixed workloads, for regressions

fn small_index() -> (tempfile::TempDir, Corpus, Index) {
    let tmp = tempfile::tempdir().expect("tempdir");
    let spec = Spec {
        files: 400,
        file_bytes: 8 * 1024,
        defs_per_file: 20,
        seed: 7,
    };
    let c = corpus(spec, tmp.path()).expect("corpus");
    let opts = IndexOptions::new(c.root.clone(), tmp.path().join("index"));
    let index = Index::open(opts).expect("index");
    wait_idle(&index.handle(), Duration::from_secs(120)).expect("idle");
    (tmp, c, index)
}

fn bench_index_queries(cr: &mut Criterion) {
    let (_tmp, c, index) = small_index();
    let h = index.handle();
    let ov = Overlay::default();
    let mut i = 0usize;
    let mut next = || {
        i = (i + 7919) % c.sample.len();
        c.sample[i].0.clone()
    };
    cr.bench_function("index_symbol_exact_400_files", |b| {
        b.iter(|| {
            black_box(
                h.symbols(&next(), MatchMode::Exact, &[], 50, &ov)
                    .expect("symbols"),
            )
        });
    });
    cr.bench_function("index_symbol_fuzzy_400_files", |b| {
        b.iter(|| {
            let q: String = next()
                .split('_')
                .map(|p| p[..p.len().min(3)].to_owned())
                .collect();
            black_box(
                h.symbols(&q, MatchMode::Fuzzy, &[], 50, &ov)
                    .expect("symbols"),
            )
        });
    });
    cr.bench_function("index_grep_literal_400_files", |b| {
        b.iter(|| {
            let q = GrepQuery {
                pattern: next(),
                regex: false,
                case_insensitive: false,
                limit: 200,
            };
            black_box(h.grep(&q, &ov).expect("grep"))
        });
    });
}

fn make_rust_source(approx_bytes: usize) -> String {
    let block = "/// Computes a weighted score.\nfn score_item(idx: usize, label: &str) -> usize {\n    let base = idx * 2;\n    base + label.len()\n}\n\n";
    block.repeat((approx_bytes / block.len()).max(1))
}

/// The input path with language-server tracking on: each keystroke also computes the change
/// to send. Compare with `keystroke_input_path_100kb_rs_tracking_off`.
fn bench_keystroke_tracking(cr: &mut Criterion) {
    for on in [false, true] {
        let mut server = WorkspaceServer::new();
        let tmp = tempfile::tempdir().expect("tempdir");
        let path = tmp.path().join("lib.rs");
        std::fs::write(&path, make_rust_source(100 * 1024)).expect("write");
        let view = server
            .handle_client_message(ClientMessage::AttachView {
                document: Some(path.to_string_lossy().into_owned()),
                size: ViewportSize::new(100, 36),
            })
            .attached_view
            .expect("view");
        server.set_lsp_tracking(on);
        let _ = server.take_lsp_sync();
        let mut seq = 0u64;
        let mut key = |server: &mut WorkspaceServer, k: KeyEvent| {
            seq += 1;
            server.handle_client_message(ClientMessage::Input {
                view_id: view,
                seq,
                event: InputEvent::Key(k),
            })
        };
        key(&mut server, KeyEvent::char('i'));
        let mut toggle = false;
        let name = format!(
            "keystroke_input_path_100kb_rs_tracking_{}",
            if on { "on" } else { "off" }
        );
        cr.bench_function(&name, |b| {
            b.iter(|| {
                toggle = !toggle;
                let k = if toggle {
                    KeyEvent::char('x')
                } else {
                    KeyEvent::key(KeyCode::Backspace)
                };
                black_box(key(&mut server, k));
                black_box(server.take_lsp_sync());
            });
        });
    }
}

/// Streaming 4 KB of command output into the capture buffer with a view on it.
fn bench_capture_append(cr: &mut Criterion) {
    let chunk: String = (0..200)
        .map(|i| format!("test module::case_{i:03} ... ok\n"))
        .collect::<String>()[..4096]
        .to_owned();
    cr.bench_function("capture_output_append_4kb", |b| {
        b.iter_batched(
            || {
                let mut server = WorkspaceServer::new();
                let view = server
                    .handle_client_message(ClientMessage::AttachView {
                        document: None,
                        size: ViewportSize::new(100, 36),
                    })
                    .attached_view
                    .expect("view");
                let doc = server.capture_document();
                let _ = view;
                let _ = doc;
                server.handle_capture(CaptureEvent::Start {
                    id: 1,
                    command: "cargo test".into(),
                    cwd: None,
                });
                for _ in 0..64 {
                    server.handle_capture(CaptureEvent::Output {
                        id: 1,
                        text: chunk.clone(),
                    });
                }
                server
            },
            |mut server| {
                black_box(server.handle_capture(CaptureEvent::Output {
                    id: 1,
                    text: chunk.clone(),
                }))
            },
            BatchSize::SmallInput,
        );
    });
}

fn main() {
    if let Ok(mode) = std::env::var("PB_BENCH_CHILD") {
        if let Err(e) = child_main(&mode) {
            eprintln!("phase4 child {mode}: {e:#}");
            std::process::exit(1);
        }
        return;
    }
    let listing = std::env::args().any(|a| a == "--list");
    if !listing
        && std::env::var("PB_BENCH_REPORT").map_or(true, |v| v != "0")
        && let Err(e) = report()
    {
        eprintln!("phase4 report failed: {e:#}");
        std::process::exit(1);
    }
    let mut c = Criterion::default().configure_from_args();
    bench_index_queries(&mut c);
    bench_keystroke_tracking(&mut c);
    bench_capture_append(&mut c);
    c.final_summary();
}
