//! The self-contained server benches from `crates/pilobolus/benches`: evaluating `init.lua`
//! in a fresh Lua VM and streaming 4 KB of command output into the capture buffer. The socket,
//! index and e2e benches in the baseline are not ported yet.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const pb = @import("pilobolus");
const Server = pb.server.Server;
const Outcome = pb.server.Outcome;
const harness = @import("harness.zig");

const lua_src =
    \\return {
    \\    dialect = "vim",
    \\    editor = { tab_width = 2, insert_spaces = true },
    \\    syntax = { enabled = true, highlight = true, selection = true },
    \\    ui = { line_numbers = true, relative_line_numbers = true, statusline = true },
    \\    theme = { keyword = { fg = "#ff55aa", bold = true }, comment = "bright_black" },
    \\}
;

const ConfigCtx = struct { gpa: Allocator, source: []const u8 };

fn configEval(c: *const ConfigCtx) void {
    var why: []const u8 = "";
    var config = pb.server.config.eval(c.gpa, c.source, &why) catch {
        if (why.len > 0) c.gpa.free(why);
        return;
    };
    config.deinit();
}

const CaptureCtx = struct { gpa: Allocator, server: *Server, chunk: []const u8 };

fn capture(c: *const CaptureCtx) void {
    var outcome = Outcome.init(c.gpa);
    defer outcome.deinit();
    c.server.handleCapture(&outcome, .{ .output = .{ .id = 1, .text = c.chunk } });
}

pub fn run(gpa: Allocator, io: Io, results: *harness.Results) !void {
    var config_ctx = ConfigCtx{ .gpa = gpa, .source = lua_src };
    try results.add("config_cold_lua_vm_eval", try harness.time(gpa, io, &config_ctx, configEval, 10, 5));

    var chunk: std.ArrayList(u8) = .empty;
    defer chunk.deinit(gpa);
    for (0..200) |i| {
        const line = try std.fmt.allocPrint(gpa, "test module::case_{d:0>3} ... ok\n", .{i});
        defer gpa.free(line);
        try chunk.appendSlice(gpa, line);
    }
    const chunk_text = try gpa.dupe(u8, chunk.items[0..4096]);
    defer gpa.free(chunk_text);

    var server = Server.init(gpa, io);
    defer server.deinit();
    var outcome = server.handle(.{ .attach_view = .{
        .document = null,
        .size = .{ .width = 100, .height = 36 },
    } });
    outcome.deinit();
    outcome = Outcome.init(gpa);
    server.handleCapture(&outcome, .{ .start = .{ .id = 1, .command = "cargo test" } });
    outcome.deinit();
    for (0..64) |_| {
        outcome = Outcome.init(gpa);
        server.handleCapture(&outcome, .{ .output = .{ .id = 1, .text = chunk_text } });
        outcome.deinit();
    }
    var capture_ctx = CaptureCtx{ .gpa = gpa, .server = &server, .chunk = chunk_text };
    try results.add("capture_output_append_4kb", try harness.time(gpa, io, &capture_ctx, capture, 10, 5));
}
