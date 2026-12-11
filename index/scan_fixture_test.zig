//! Checks gitignore matching and the workspace walk against the `ignore` crate, as
//! `crates/editor_index/tests/zig_fixtures.rs` recorded them (`testdata/index/gitignore.jsonl`,
//! `testdata/index/walk.jsonl`).

const std = @import("std");
const t = std.testing;
const Value = std.json.Value;
const testdata = @import("../testdata.zig");
const ignore = @import("ignore.zig");
const scan = @import("scan.zig");

fn matchName(m: ignore.Match) []const u8 {
    return @tagName(m);
}

test "gitignore rules match as the ignore crate's" {
    const gpa = t.allocator;
    var lines = testdata.lines(testdata.index_gitignore);
    var n: usize = 0;
    var queries: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
        defer parsed.deinit();
        const rules = parsed.value.object.get("lines").?.array.items;

        var b: ignore.Builder = .init(gpa, "/r");
        var globs: std.ArrayList([]const u8) = .empty;
        defer globs.deinit(gpa);
        for (rules) |r| {
            b.addLine(r.string) catch {};
            try globs.append(gpa, r.string);
        }
        var gi = b.build();
        defer gi.deinit();
        var ov: ?ignore.Override = ignore.Override.init(gpa, "/r", globs.items) catch null;
        defer if (ov) |*o| o.deinit();

        for (parsed.value.object.get("queries").?.array.items) |q| {
            queries += 1;
            const rel = q.object.get("rel").?.string;
            const is_dir = q.object.get("is_dir").?.bool;
            const path = if (rel.len == 0) try gpa.dupe(u8, "/r") else try std.fs.path.join(gpa, &.{ "/r", rel });
            defer gpa.free(path);
            const got_override: ?[]const u8 = if (ov) |*o| matchName(o.matched(path, is_dir)) else null;
            const want_override = q.object.get("override").?;
            const ok = std.mem.eql(u8, q.object.get("matched").?.string, matchName(gi.matched(path, is_dir))) and
                std.mem.eql(u8, q.object.get("any_parents").?.string, matchName(gi.matchedPathOrAnyParents(path, is_dir))) and
                (if (got_override) |g| want_override == .string and std.mem.eql(u8, g, want_override.string) else want_override == .null);
            if (!ok) {
                std.debug.print("case {d}: lines {f}\n  {s} (dir {}) want {f}\n  got matched {s}, any {s}, override {?s}\n", .{
                    n,                                                   std.json.fmt(parsed.value.object.get("lines").?, .{}),
                    path,                                                is_dir,
                    std.json.fmt(q, .{}),                                matchName(gi.matched(path, is_dir)),
                    matchName(gi.matchedPathOrAnyParents(path, is_dir)), got_override,
                });
                return error.Mismatch;
            }
        }
    }
    try t.expect(n >= 300 and queries >= 3000);
}

test "the walk and single-path rules agree with the Rust index" {
    const gpa = t.allocator;
    var lines = testdata.lines(testdata.index_walk);
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
        defer parsed.deinit();
        const o = parsed.value.object;

        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(t.io, ".", gpa);
        defer gpa.free(root);
        for (o.get("entries").?.array.items) |e| {
            const kind = e.array.items[0].string;
            const rel = e.array.items[1].string;
            const content = e.array.items[2].string;
            if (std.mem.eql(u8, kind, "dir")) {
                try tmp.dir.createDirPath(t.io, rel);
            } else if (std.mem.eql(u8, kind, "file")) {
                if (std.fs.path.dirname(rel)) |parent| try tmp.dir.createDirPath(t.io, parent);
                try tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = content });
            } else {
                const target = try std.fs.path.join(gpa, &.{ root, content });
                defer gpa.free(target);
                tmp.dir.symLink(t.io, target, rel, .{}) catch {};
            }
        }
        var exclude: std.ArrayList([]const u8) = .empty;
        defer exclude.deinit(gpa);
        for (o.get("exclude").?.array.items) |x| try exclude.append(gpa, x.string);

        const found = try scan.walk(gpa, t.io, root, exclude.items, null);
        defer scan.freeFound(gpa, found);
        const want_found = o.get("found").?.array.items;
        var same = found.len == want_found.len;
        if (same) for (found, want_found) |f, w| {
            if (!std.mem.eql(u8, f.rel, w.string)) same = false;
        };
        if (!same) {
            std.debug.print("case {d}: walk found", .{n});
            for (found) |f| std.debug.print(" {s}", .{f.rel});
            std.debug.print("\n  want {f}\n  entries {f}\n", .{ std.json.fmt(o.get("found").?, .{}), std.json.fmt(o.get("entries").?, .{}) });
            return error.Mismatch;
        }

        var rules = try scan.IgnoreRules.init(gpa, t.io, root, exclude.items, null);
        defer rules.deinit();
        for (o.get("ignored").?.array.items) |q| {
            const rel = q.array.items[0].string;
            const is_dir = q.array.items[1].bool;
            const path = try std.fs.path.join(gpa, &.{ root, rel });
            defer gpa.free(path);
            if (rules.isIgnored(path, is_dir) != q.array.items[2].bool) {
                std.debug.print("case {d}: {s} (dir {}) ignored should be {}\n  entries {f}\n", .{ n, rel, is_dir, q.array.items[2].bool, std.json.fmt(o.get("entries").?, .{}) });
                return error.Mismatch;
            }
        }
    }
    try t.expect(n >= 40);
}
