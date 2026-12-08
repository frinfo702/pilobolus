//! A tiny language server for tests. It keeps the documents it is sent (applying incremental
//! changes in the negotiated encoding) and answers from them:
//!
//! - diagnostics: every `ERR` is an error, every `WARN` a warning;
//! - definition: `fn <word>` in any open document; references: every other `<word>`;
//! - hover, document and workspace symbols from `fn` items;
//! - `fake/text` returns its copy of a document (to check sync), `fake/config` the answer it
//!   got to `workspace/configuration`.
//!
//! `initializationOptions`: `encoding` (`utf-8`/`utf-16`), `crash_on` / `hang_on` (a word
//! whose definition request exits / never answers). Arguments: `--exit-at-start`,
//! `--show-message`, `--reject-init` (answer `initialize` with an error and keep running),
//! `--pid-file <path>` (append this process's id to `path`).

use editor_lsp::wire::{read_message, uri_to_path, write_message};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::io::{BufReader, BufWriter, Write};

struct Fake {
    docs: BTreeMap<String, String>,
    utf8: bool,
    crash_on: Option<String>,
    hang_on: Option<String>,
    config: Value,
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if let Some(i) = args.iter().position(|a| a == "--pid-file")
        && let Some(path) = args.get(i + 1)
        && let Ok(mut f) = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
    {
        let _ = writeln!(f, "{}", std::process::id());
    }
    if args.iter().any(|a| a == "--exit-at-start") {
        std::process::exit(1);
    }
    let reject_init = args.iter().any(|a| a == "--reject-init");
    let show = args.iter().any(|a| a == "--show-message");
    let mut input = BufReader::new(std::io::stdin().lock());
    let mut out = BufWriter::new(std::io::stdout().lock());
    let mut fake = Fake {
        docs: BTreeMap::new(),
        utf8: false,
        crash_on: None,
        hang_on: None,
        config: Value::Null,
    };
    while let Ok(Some(msg)) = read_message(&mut input) {
        let method = msg
            .get("method")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_owned();
        let params = msg.get("params").cloned().unwrap_or(Value::Null);
        let id = msg.get("id").cloned();
        if method.is_empty() {
            // A response to our workspace/configuration request.
            if let Some(r) = msg.get("result") {
                fake.config = r.clone();
            }
            continue;
        }
        if method == "initialize" && reject_init {
            let _ = write_message(
                &mut out,
                &json!({ "jsonrpc": "2.0", "id": id, "error": { "code": -32603, "message": "bad root" } }),
            );
            let _ = out.flush();
            continue;
        }
        let result = match method.as_str() {
            "initialize" => {
                let opts = params
                    .get("initializationOptions")
                    .cloned()
                    .unwrap_or(Value::Null);
                let supported = params["capabilities"]["general"]["positionEncodings"]
                    .as_array()
                    .is_some_and(|a| a.iter().any(|e| e == "utf-8"));
                fake.utf8 =
                    opts.get("encoding").and_then(Value::as_str) == Some("utf-8") && supported;
                fake.crash_on = opts
                    .get("crash_on")
                    .and_then(Value::as_str)
                    .map(str::to_owned);
                fake.hang_on = opts
                    .get("hang_on")
                    .and_then(Value::as_str)
                    .map(str::to_owned);
                Some(json!({
                    "capabilities": {
                        "positionEncoding": if fake.utf8 { "utf-8" } else { "utf-16" },
                        "textDocumentSync": { "openClose": true, "change": 2, "save": { "includeText": false } },
                        "definitionProvider": true,
                        "referencesProvider": true,
                        "hoverProvider": true,
                        "documentSymbolProvider": true,
                        "workspaceSymbolProvider": true,
                    },
                    "serverInfo": { "name": "pb-fake-lsp" },
                }))
            }
            "initialized" => {
                send(
                    &mut out,
                    json!({"jsonrpc":"2.0","method":"window/logMessage","params":{"type":3,"message":"fake ready"}}),
                );
                if show {
                    send(
                        &mut out,
                        json!({"jsonrpc":"2.0","method":"window/showMessage","params":{"type":2,"message":"fake says hi"}}),
                    );
                }
                send(
                    &mut out,
                    json!({"jsonrpc":"2.0","id":"c1","method":"workspace/configuration","params":{"items":[{"section":"fake.inner"}]}}),
                );
                None
            }
            "textDocument/didOpen" => {
                let td = &params["textDocument"];
                let uri = td["uri"].as_str().unwrap_or_default().to_owned();
                fake.docs.insert(
                    uri.clone(),
                    td["text"].as_str().unwrap_or_default().to_owned(),
                );
                fake.publish(&mut out, &uri, td["version"].as_i64());
                None
            }
            "textDocument/didChange" => {
                let uri = params["textDocument"]["uri"]
                    .as_str()
                    .unwrap_or_default()
                    .to_owned();
                for change in params["contentChanges"].as_array().into_iter().flatten() {
                    let text = change["text"].as_str().unwrap_or_default();
                    let utf8 = fake.utf8;
                    let doc = fake.docs.entry(uri.clone()).or_default();
                    match change.get("range") {
                        Some(r) => {
                            let s = offset(doc, &r["start"], utf8);
                            let e = offset(doc, &r["end"], utf8);
                            doc.replace_range(s..e, text);
                        }
                        None => *doc = text.to_owned(),
                    }
                }
                fake.publish(&mut out, &uri, params["textDocument"]["version"].as_i64());
                None
            }
            "textDocument/didClose" => {
                if let Some(uri) = params["textDocument"]["uri"].as_str() {
                    fake.docs.remove(uri);
                }
                None
            }
            "textDocument/didSave" | "exit" | "$/cancelRequest" => {
                if method == "exit" {
                    std::process::exit(0);
                }
                None
            }
            "shutdown" => Some(Value::Null),
            "fake/text" => Some(json!(
                fake.docs.get(params["uri"].as_str().unwrap_or_default())
            )),
            "fake/config" => Some(fake.config.clone()),
            "textDocument/definition" | "textDocument/references" | "textDocument/hover" => {
                let uri = params["textDocument"]["uri"].as_str().unwrap_or_default();
                let word = fake.word_at(uri, &params["position"]);
                if word.is_some() && word == fake.crash_on {
                    std::process::exit(3);
                }
                if word.is_some() && word == fake.hang_on {
                    continue;
                }
                let word = word.unwrap_or_default();
                Some(match method.as_str() {
                    "textDocument/definition" => json!(fake.find(&word, true)),
                    "textDocument/references" => json!(fake.find(&word, false)),
                    _ => {
                        json!({"contents": {"kind": "markdown", "value": format!("```\nfn {word}\n```")}})
                    }
                })
            }
            "textDocument/documentSymbol" => {
                let uri = params["textDocument"]["uri"].as_str().unwrap_or_default();
                Some(json!(
                    fake.fns(uri)
                        .into_iter()
                        .map(|(name, range)| json!({
                            "name": name, "kind": 12, "range": range, "selectionRange": range,
                        }))
                        .collect::<Vec<_>>()
                ))
            }
            "workspace/symbol" => {
                let q = params["query"].as_str().unwrap_or_default();
                let uris: Vec<String> = fake.docs.keys().cloned().collect();
                Some(json!(uris.iter().flat_map(|u| fake.fns(u).into_iter().filter(|(n, _)| n.contains(q)).map(move |(name, range)| json!({
                    "name": name, "kind": 12, "location": {"uri": u, "range": range},
                }))).collect::<Vec<_>>()))
            }
            _ => id.as_ref().map(|_| Value::Null),
        };
        if let (Some(id), Some(result)) = (id, result) {
            send(&mut out, json!({"jsonrpc":"2.0","id":id,"result":result}));
        }
    }
}

fn send(out: &mut impl Write, msg: Value) {
    write_message(out, &msg).expect("write");
}

/// Byte offset of an LSP position in `text`.
fn offset(text: &str, pos: &Value, utf8: bool) -> usize {
    let line = pos["line"].as_u64().unwrap_or(0) as usize;
    let character = pos["character"].as_u64().unwrap_or(0) as usize;
    let start = text
        .split_inclusive('\n')
        .take(line)
        .map(str::len)
        .sum::<usize>();
    let line_text = text[start..].split('\n').next().unwrap_or_default();
    if utf8 {
        return start + character.min(line_text.len());
    }
    let mut units = 0;
    for (i, c) in line_text.char_indices() {
        if units >= character {
            return start + i;
        }
        units += c.len_utf16();
    }
    start + line_text.len()
}

/// LSP position of byte offset `off` in `text`.
fn position(text: &str, off: usize, utf8: bool) -> Value {
    let before = &text[..off];
    let line = before.matches('\n').count();
    let line_start = before.rfind('\n').map_or(0, |i| i + 1);
    let character = if utf8 {
        off - line_start
    } else {
        text[line_start..off].encode_utf16().count()
    };
    json!({"line": line, "character": character})
}

fn is_word(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

impl Fake {
    fn range(&self, text: &str, s: usize, e: usize) -> Value {
        json!({"start": position(text, s, self.utf8), "end": position(text, e, self.utf8)})
    }

    fn publish(&self, out: &mut impl Write, uri: &str, version: Option<i64>) {
        let text = &self.docs[uri];
        let mut diags = Vec::new();
        for (needle, severity) in [("ERR", 1), ("WARN", 2)] {
            for (i, _) in text.match_indices(needle) {
                diags.push(json!({
                    "range": self.range(text, i, i + needle.len()),
                    "severity": severity,
                    "source": "fake",
                    "message": format!("found {needle}"),
                }));
            }
        }
        send(
            out,
            json!({"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":uri,"version":version,"diagnostics":diags}}),
        );
    }

    fn word_at(&self, uri: &str, pos: &Value) -> Option<String> {
        let text = self
            .docs
            .get(uri)
            .cloned()
            .or_else(|| uri_to_path(uri).and_then(|p| std::fs::read_to_string(p).ok()))?;
        let off = offset(&text, pos, self.utf8);
        let start = text[..off]
            .char_indices()
            .rev()
            .take_while(|(_, c)| is_word(*c))
            .last()
            .map_or(off, |(i, _)| i);
        let end = text[off..]
            .char_indices()
            .find(|(_, c)| !is_word(*c))
            .map_or(text.len(), |(i, _)| off + i);
        (start < end).then(|| text[start..end].to_owned())
    }

    /// Definitions (`fn word`) or the other occurrences of `word`.
    fn find(&self, word: &str, definitions: bool) -> Vec<Value> {
        let mut out = Vec::new();
        for (uri, text) in &self.docs {
            for (i, _) in text.match_indices(word) {
                let e = i + word.len();
                let whole = !text[..i].ends_with(is_word) && !text[e..].starts_with(is_word);
                if whole && text[..i].ends_with("fn ") == definitions {
                    out.push(json!({"uri": uri, "range": self.range(text, i, e)}));
                }
            }
        }
        out
    }

    fn fns(&self, uri: &str) -> Vec<(String, Value)> {
        let Some(text) = self.docs.get(uri) else {
            return Vec::new();
        };
        text.match_indices("fn ")
            .filter_map(|(i, _)| {
                let s = i + 3;
                let len = text[s..]
                    .find(|c: char| !is_word(c))
                    .unwrap_or(text.len() - s);
                (len > 0).then(|| (text[s..s + len].to_owned(), self.range(text, s, s + len)))
            })
            .collect()
    }
}
