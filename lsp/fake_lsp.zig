//! A tiny language server for tests. Port of `crates/editor_lsp/src/bin/pb_fake_lsp.rs`. It
//! keeps the documents it is sent (applying incremental changes in the negotiated encoding)
//! and answers from them:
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

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const wire = @import("wire.zig");
const chars = @import("../unicode/chars.zig");

const Range = struct { start: Pos, end: Pos };
const Pos = struct { line: usize, character: usize };

const Fake = struct {
    gpa: Allocator,
    io: Io,
    out: *Io.Writer,
    /// By URI, in order (as Rust's `BTreeMap`); keys and texts are owned.
    docs: std.StringArrayHashMapUnmanaged(std.ArrayList(u8)) = .empty,
    utf8: bool = false,
    crash_on: ?[]const u8 = null,
    hang_on: ?[]const u8 = null,
    /// The answer to `workspace/configuration`, as JSON text.
    config: ?[]u8 = null,

    fn send(f: *Fake, msg: anytype) void {
        wire.writeMessage(f.out, f.gpa, msg) catch std.process.exit(4);
    }

    fn doc(f: *Fake, uri: []const u8) *std.ArrayList(u8) {
        const slot = f.docs.getOrPut(f.gpa, uri) catch oom();
        if (!slot.found_existing) {
            slot.key_ptr.* = f.gpa.dupe(u8, uri) catch oom();
            slot.value_ptr.* = .empty;
        }
        return slot.value_ptr;
    }

    fn sortDocs(f: *Fake) void {
        const C = struct {
            keys: [][]const u8,
            pub fn lessThan(c: @This(), a: usize, b: usize) bool {
                return std.mem.lessThan(u8, c.keys[a], c.keys[b]);
            }
        };
        f.docs.sort(C{ .keys = f.docs.keys() });
    }

    fn range(f: *const Fake, text: []const u8, s: usize, e: usize) Range {
        return .{ .start = position(text, s, f.utf8), .end = position(text, e, f.utf8) };
    }

    fn publish(f: *Fake, arena: Allocator, uri: []const u8, version: ?i64) void {
        const text = f.docs.get(uri).?.items;
        const Diag = struct { range: Range, severity: u8, source: []const u8, message: []const u8 };
        var diags: std.ArrayList(Diag) = .empty;
        for ([_]struct { []const u8, u8 }{ .{ "ERR", 1 }, .{ "WARN", 2 } }) |n| {
            var i: usize = 0;
            while (std.mem.indexOfPos(u8, text, i, n[0])) |at| : (i = at + n[0].len) {
                diags.append(arena, .{
                    .range = f.range(text, at, at + n[0].len),
                    .severity = n[1],
                    .source = "fake",
                    .message = std.fmt.allocPrint(arena, "found {s}", .{n[0]}) catch oom(),
                }) catch oom();
            }
        }
        f.send(.{ .jsonrpc = "2.0", .method = "textDocument/publishDiagnostics", .params = .{ .uri = uri, .version = version, .diagnostics = diags.items } });
    }

    fn wordAt(f: *Fake, arena: Allocator, uri: []const u8, pos: ?Value) ?[]const u8 {
        const text = if (f.docs.get(uri)) |d| d.items else blk: {
            const path = (wire.uriToPath(arena, uri) catch oom()) orelse return null;
            break :blk Io.Dir.cwd().readFileAlloc(f.io, path, arena, .unlimited) catch return null;
        };
        const off = offset(text, pos, f.utf8);
        var start = off;
        while (start > 0) {
            const c = charBefore(text, start);
            if (!isWord(c.cp)) break;
            start -= c.len;
        }
        var end = off;
        while (end < text.len) {
            const len = std.unicode.utf8ByteSequenceLength(text[end]) catch 1;
            const cp = std.unicode.utf8Decode(text[end..][0..len]) catch 0;
            if (!isWord(cp)) break;
            end += len;
        }
        return if (start < end) text[start..end] else null;
    }

    const Loc = struct { uri: []const u8, range: Range };

    /// Definitions (`fn word`) or the other occurrences of `word`.
    fn find(f: *Fake, arena: Allocator, word: []const u8, definitions: bool) []Loc {
        var out: std.ArrayList(Loc) = .empty;
        if (word.len == 0) return out.items;
        for (f.docs.keys(), f.docs.values()) |uri, d| {
            const text = d.items;
            var i: usize = 0;
            while (std.mem.indexOfPos(u8, text, i, word)) |at| : (i = at + word.len) {
                const e = at + word.len;
                const whole = (at == 0 or !isWord(charBefore(text, at).cp)) and (e == text.len or !isWord(charAt(text, e)));
                if (whole and std.mem.endsWith(u8, text[0..at], "fn ") == definitions)
                    out.append(arena, .{ .uri = uri, .range = f.range(text, at, e) }) catch oom();
            }
        }
        return out.items;
    }

    const Fn = struct { name: []const u8, range: Range };

    fn fns(f: *Fake, arena: Allocator, uri: []const u8) []Fn {
        var out: std.ArrayList(Fn) = .empty;
        const text = (f.docs.get(uri) orelse return out.items).items;
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, text, i, "fn ")) |at| : (i = at + 3) {
            const s = at + 3;
            var e = s;
            while (e < text.len) {
                const len = std.unicode.utf8ByteSequenceLength(text[e]) catch 1;
                if (!isWord(charAt(text, e))) break;
                e += len;
            }
            if (e > s) out.append(arena, .{ .name = text[s..e], .range = f.range(text, s, e) }) catch oom();
        }
        return out.items;
    }
};

fn oom() noreturn {
    std.process.exit(5);
}

fn str(v: ?Value) []const u8 {
    const x = v orelse return "";
    return if (x == .string) x.string else "";
}

fn get(v: ?Value, name: []const u8) ?Value {
    const x = v orelse return null;
    return if (x == .object) x.object.get(name) else null;
}

fn int(v: ?Value) ?i64 {
    const x = v orelse return null;
    return if (x == .integer) x.integer else null;
}

const Char = struct { cp: u21, len: usize };

fn charBefore(text: []const u8, end: usize) Char {
    var s = end - 1;
    while (s > 0 and text[s] & 0xC0 == 0x80) s -= 1;
    return .{ .cp = std.unicode.utf8Decode(text[s..end]) catch 0, .len = end - s };
}

fn charAt(text: []const u8, i: usize) u21 {
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return 0;
    return std.unicode.utf8Decode(text[i..][0..len]) catch 0;
}

fn isWord(c: u21) bool {
    return chars.isAlphanumeric(c) or c == '_';
}

/// The byte offset of LSP position `pos` in `text`.
fn offset(text: []const u8, pos: ?Value, utf8: bool) usize {
    const line: usize = @intCast(@max(int(get(pos, "line")) orelse 0, 0));
    const character: usize = @intCast(@max(int(get(pos, "character")) orelse 0, 0));
    var start: usize = 0;
    for (0..line) |_| {
        const nl = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse {
            start = text.len;
            break;
        };
        start = nl + 1;
    }
    const line_end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
    const line_text = text[start..line_end];
    if (utf8) return start + @min(character, line_text.len);
    var units: usize = 0;
    var i: usize = 0;
    while (i < line_text.len) {
        if (units >= character) return start + i;
        const len = std.unicode.utf8ByteSequenceLength(line_text[i]) catch 1;
        units += if (len == 4) 2 else 1;
        i += len;
    }
    return start + line_text.len;
}

/// The LSP position of byte offset `off` in `text`.
fn position(text: []const u8, off: usize, utf8: bool) Pos {
    const before = text[0..off];
    const line = std.mem.count(u8, before, "\n");
    const line_start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |i| i + 1 else 0;
    if (utf8) return .{ .line = line, .character = off - line_start };
    const units = std.unicode.calcUtf16LeLen(text[line_start..off]) catch off - line_start;
    return .{ .line = line, .character = units };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var reject_init = false;
    var show = false;
    for (args[1..], 1..) |a, i| {
        if (std.mem.eql(u8, a, "--pid-file") and i + 1 < args.len) {
            // One `write` in append mode, as tests start several fakes on one file.
            const path = args[i + 1];
            const fd = std.c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, @as(std.c.mode_t, 0o644));
            if (fd >= 0) {
                var buf: [24]u8 = undefined;
                const line = std.fmt.bufPrint(&buf, "{d}\n", .{std.c.getpid()}) catch unreachable;
                _ = std.c.write(fd, line.ptr, line.len);
                _ = std.c.close(fd);
            }
        }
        if (std.mem.eql(u8, a, "--exit-at-start")) std.process.exit(1);
        if (std.mem.eql(u8, a, "--reject-init")) reject_init = true;
        if (std.mem.eql(u8, a, "--show-message")) show = true;
    }
    var in_buf: [64 << 10]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &in_buf);
    var out_buf: [64 << 10]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buf);
    var fake: Fake = .{ .gpa = gpa, .io = io, .out = &stdout.interface };
    while (true) {
        var parsed = (wire.readMessage(&stdin.interface, gpa) catch return) orelse return;
        defer parsed.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const msg = parsed.value;
        const method = str(get(msg, "method"));
        const params = get(msg, "params");
        const id = get(msg, "id");
        if (method.len == 0) {
            // A response to our workspace/configuration request.
            if (get(msg, "result")) |r| {
                if (fake.config) |old| gpa.free(old);
                fake.config = std.json.Stringify.valueAlloc(gpa, r, .{}) catch oom();
            }
            continue;
        }
        if (std.mem.eql(u8, method, "initialize") and reject_init) {
            fake.send(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32603, .message = "bad root" } });
            continue;
        }
        const Result = union(enum) {
            none,
            value: ?Value,
            json: []const u8,
        };
        var result: Result = .none;
        if (std.mem.eql(u8, method, "initialize")) {
            const opts = get(params, "initializationOptions");
            const supported = blk: {
                const encs = get(get(get(params, "capabilities"), "general"), "positionEncodings") orelse break :blk false;
                if (encs != .array) break :blk false;
                for (encs.array.items) |e| if (std.mem.eql(u8, str(e), "utf-8")) break :blk true;
                break :blk false;
            };
            fake.utf8 = std.mem.eql(u8, str(get(opts, "encoding")), "utf-8") and supported;
            if (get(opts, "crash_on")) |w| if (w == .string) {
                fake.crash_on = gpa.dupe(u8, w.string) catch oom();
            };
            if (get(opts, "hang_on")) |w| if (w == .string) {
                fake.hang_on = gpa.dupe(u8, w.string) catch oom();
            };
            result = .{ .json = std.fmt.allocPrint(arena,
                \\{{"capabilities":{{"positionEncoding":"{s}","textDocumentSync":{{"openClose":true,"change":2,"save":{{"includeText":false}}}},"definitionProvider":true,"referencesProvider":true,"hoverProvider":true,"completionProvider":{{}},"documentSymbolProvider":true,"workspaceSymbolProvider":true,"documentFormattingProvider":true}},"serverInfo":{{"name":"pb-fake-lsp"}}}}
            , .{if (fake.utf8) "utf-8" else "utf-16"}) catch oom() };
        } else if (std.mem.eql(u8, method, "initialized")) {
            fake.send(.{ .jsonrpc = "2.0", .method = "window/logMessage", .params = .{ .type = 3, .message = "fake ready" } });
            if (show) fake.send(.{ .jsonrpc = "2.0", .method = "window/showMessage", .params = .{ .type = 2, .message = "fake says hi" } });
            fake.send(.{ .jsonrpc = "2.0", .id = "c1", .method = "workspace/configuration", .params = .{ .items = .{.{ .section = "fake.inner" }} } });
        } else if (std.mem.eql(u8, method, "textDocument/didOpen")) {
            const td = get(params, "textDocument");
            const uri = str(get(td, "uri"));
            const d = fake.doc(uri);
            d.clearRetainingCapacity();
            d.appendSlice(gpa, str(get(td, "text"))) catch oom();
            fake.sortDocs();
            fake.publish(arena, uri, int(get(td, "version")));
        } else if (std.mem.eql(u8, method, "textDocument/didChange")) {
            const uri = str(get(get(params, "textDocument"), "uri"));
            const d = fake.doc(uri);
            fake.sortDocs();
            if (get(params, "contentChanges")) |changes| if (changes == .array) for (changes.array.items) |change| {
                const new = str(get(change, "text"));
                if (get(change, "range")) |r| {
                    const s = offset(d.items, get(r, "start"), fake.utf8);
                    const e = offset(d.items, get(r, "end"), fake.utf8);
                    d.replaceRange(gpa, s, e - s, new) catch oom();
                } else {
                    d.clearRetainingCapacity();
                    d.appendSlice(gpa, new) catch oom();
                }
            };
            fake.publish(arena, uri, int(get(get(params, "textDocument"), "version")));
        } else if (std.mem.eql(u8, method, "textDocument/didClose")) {
            if (fake.docs.fetchOrderedRemove(str(get(get(params, "textDocument"), "uri")))) |kv| {
                gpa.free(kv.key);
                var v = kv.value;
                v.deinit(gpa);
            }
        } else if (std.mem.eql(u8, method, "exit")) {
            std.process.exit(0);
        } else if (std.mem.eql(u8, method, "textDocument/didSave") or std.mem.eql(u8, method, "$/cancelRequest")) {
            // Nothing to do.
        } else if (std.mem.eql(u8, method, "shutdown")) {
            result = .{ .value = null };
        } else if (std.mem.eql(u8, method, "fake/text")) {
            result = .{ .value = if (fake.docs.get(str(get(params, "uri")))) |d| .{ .string = d.items } else null };
        } else if (std.mem.eql(u8, method, "fake/config")) {
            result = .{ .json = fake.config orelse "null" };
        } else if (std.mem.eql(u8, method, "textDocument/completion")) {
            // The same five entries as the Zed completion reference, so the TUI tests and
            // manual checks have a stable answer.
            result = .{ .json =
                \\[{"label":"seek","detail":"fn(&mut self, &D, Bias) → bool","documentation":"Moves the cursor to the first item at or past target. Returns whether an item matched it exactly.","insertText":"seek"},
                \\{"label":"seek_forward","detail":"fn(&mut self, &D, Bias) → bool","documentation":"Moves the cursor forward to the first item at or past target.","insertText":"seek_forward"},
                \\{"label":"search_forward","detail":"fn(&mut self, F) → bool","documentation":"Moves the cursor to the next match of the search.","insertText":"search_forward"},
                \\{"label":"search_backward","detail":"fn(&mut self, F) → bool","documentation":"Moves the cursor to the previous match of the search.","insertText":"search_backward"},
                \\{"label":"slice","detail":"fn(&mut self, &D, Bias) → SumTree","documentation":"Returns the items in the given range.","insertText":"slice"}]
            };
        } else if (std.mem.eql(u8, method, "textDocument/definition") or std.mem.eql(u8, method, "textDocument/references") or std.mem.eql(u8, method, "textDocument/hover")) {
            const uri = str(get(get(params, "textDocument"), "uri"));
            const word = fake.wordAt(arena, uri, get(params, "position"));
            if (word) |w| {
                if (fake.crash_on) |c| if (std.mem.eql(u8, w, c)) std.process.exit(3);
                if (fake.hang_on) |h| if (std.mem.eql(u8, w, h)) continue;
            }
            const wd = word orelse "";
            const json = if (std.mem.eql(u8, method, "textDocument/definition"))
                std.json.Stringify.valueAlloc(arena, fake.find(arena, wd, true), .{}) catch oom()
            else if (std.mem.eql(u8, method, "textDocument/references"))
                std.json.Stringify.valueAlloc(arena, fake.find(arena, wd, false), .{}) catch oom()
            else
                std.json.Stringify.valueAlloc(arena, .{ .contents = .{ .kind = "markdown", .value = std.fmt.allocPrint(arena, "```\nfn {s}\n```", .{wd}) catch oom() } }, .{}) catch oom();
            result = .{ .json = json };
        } else if (std.mem.eql(u8, method, "textDocument/documentSymbol")) {
            const Sym = struct { name: []const u8, kind: u8 = 12, range: Range, selectionRange: Range };
            var syms: std.ArrayList(Sym) = .empty;
            for (fake.fns(arena, str(get(get(params, "textDocument"), "uri")))) |f| syms.append(arena, .{ .name = f.name, .range = f.range, .selectionRange = f.range }) catch oom();
            result = .{ .json = std.json.Stringify.valueAlloc(arena, syms.items, .{}) catch oom() };
        } else if (std.mem.eql(u8, method, "textDocument/formatting")) {
            const uri = str(get(get(params, "textDocument"), "uri"));
            const Edit = struct { range: Range, newText: []const u8 };
            var edits: std.ArrayList(Edit) = .empty;
            if (fake.docs.get(uri)) |d| {
                // Trim trailing spaces on each line as a deterministic test formatter.
                const text = d.items;
                var line_start: usize = 0;
                while (line_start <= text.len) {
                    const nl = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse text.len;
                    var trimmed = nl;
                    while (trimmed > line_start and text[trimmed - 1] == ' ') trimmed -= 1;
                    if (trimmed < nl) {
                        edits.append(arena, .{
                            .range = fake.range(text, trimmed, nl),
                            .newText = "",
                        }) catch oom();
                    }
                    if (nl == text.len) break;
                    line_start = nl + 1;
                }
            }
            result = .{ .json = std.json.Stringify.valueAlloc(arena, edits.items, .{}) catch oom() };
        } else if (std.mem.eql(u8, method, "workspace/symbol")) {
            const q = str(get(params, "query"));
            const Sym = struct { name: []const u8, kind: u8 = 12, location: Fake.Loc };
            var syms: std.ArrayList(Sym) = .empty;
            for (fake.docs.keys()) |uri| for (fake.fns(arena, uri)) |f| {
                if (std.mem.indexOf(u8, f.name, q) != null) syms.append(arena, .{ .name = f.name, .location = .{ .uri = uri, .range = f.range } }) catch oom();
            };
            result = .{ .json = std.json.Stringify.valueAlloc(arena, syms.items, .{}) catch oom() };
        } else if (id != null) {
            result = .{ .value = null };
        }
        const the_id = id orelse continue;
        switch (result) {
            .none => {},
            .value => |v| fake.send(.{ .jsonrpc = "2.0", .id = the_id, .result = v }),
            .json => |j| {
                const v = std.json.parseFromSliceLeaky(Value, arena, j, .{}) catch oom();
                fake.send(.{ .jsonrpc = "2.0", .id = the_id, .result = v });
            },
        }
    }
}
