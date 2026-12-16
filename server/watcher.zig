//! Follows the directories of open files for changes other programs make, on kqueue (macOS)
//! or inotify (Linux). The Rust server uses the `notify` crate for this; the server only
//! needs to know which paths may have changed, and reads them to find out.
//!
//! kqueue reports changes to a directory's entries (a file created, removed or renamed into
//! place) but not writes to a file already there, so the macOS backend also follows the open
//! files themselves. Whenever a directory changes, its files are opened again: a file
//! replaced by a rename is a new file.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;

const log = std.log.scoped(.watcher);

/// Something changed at `path`: a file, or with `whole_dir`, any of a directory's files.
pub const Change = struct {
    /// Owned by the caller of `drain`.
    path: []u8,
    whole_dir: bool,
};

pub const Backend = switch (builtin.os.tag) {
    .macos, .ios, .tvos, .watchos, .visionos => Kqueue,
    .linux => Inotify,
    else => Unsupported,
};

/// Changes are never reported; outside writes are merged only when the buffer is saved.
const Unsupported = struct {
    pub fn init() !Unsupported {
        return error.Unsupported;
    }
    pub fn deinit(_: *Unsupported, _: Allocator) void {}
    pub fn fd(_: *const Unsupported) posix.fd_t {
        return -1;
    }
    pub fn addDir(_: *Unsupported, _: Allocator, _: []const u8) !void {}
    pub fn removeDir(_: *Unsupported, _: Allocator, _: []const u8) void {}
    pub fn removeFiles(_: *Unsupported, _: Allocator, _: []const u8) void {}
    pub fn setFiles(_: *Unsupported, _: Allocator, _: []const u8, _: []const []const u8) void {}
    pub fn drain(_: *Unsupported, _: Allocator, _: *std.ArrayList(Change)) void {}
};

const Kqueue = struct {
    const c = std.c;
    kq: posix.fd_t,
    /// What each open descriptor follows, by descriptor.
    watches: std.AutoHashMapUnmanaged(posix.fd_t, Watch) = .empty,
    /// Directory watches by path, so adding one does not scan every watch.
    dir_paths: std.StringHashMapUnmanaged(posix.fd_t) = .empty,

    const Watch = struct {
        /// Owned.
        path: []u8,
        /// The directory a file watch belongs to (borrowed from its directory's watch); null
        /// for a directory.
        dir: ?[]const u8,
    };

    const vnode_events = c.NOTE.WRITE | c.NOTE.EXTEND | c.NOTE.DELETE | c.NOTE.RENAME | c.NOTE.ATTRIB;

    pub fn init() !Kqueue {
        const kq = c.kqueue();
        if (kq < 0) return error.SystemResources;
        return .{ .kq = kq };
    }

    pub fn deinit(k: *Kqueue, gpa: Allocator) void {
        k.dir_paths.deinit(gpa);
        var it = k.watches.iterator();
        while (it.next()) |e| {
            _ = c.close(e.key_ptr.*);
            gpa.free(e.value_ptr.path);
        }
        k.watches.deinit(gpa);
        _ = c.close(k.kq);
    }

    pub fn fd(k: *const Kqueue) posix.fd_t {
        return k.kq;
    }

    fn follow(k: *Kqueue, gpa: Allocator, path: []const u8, dir: ?[]const u8) !void {
        const z = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(z);
        const f = c.open(z, .{ .EVTONLY = true, .CLOEXEC = true });
        if (f < 0) return error.CannotOpen;
        errdefer _ = c.close(f);
        const change: c.Kevent = .{
            .ident = @intCast(f),
            .filter = c.EVFILT.VNODE,
            .flags = c.EV.ADD | c.EV.CLEAR,
            .fflags = vnode_events,
            .data = 0,
            .udata = 0,
        };
        var none: [0]c.Kevent = undefined;
        if (c.kevent(k.kq, @ptrCast(&change), 1, &none, 0, null) < 0) return error.CannotWatch;
        const stored = try gpa.dupe(u8, path);
        errdefer gpa.free(stored);
        try k.watches.put(gpa, f, .{ .path = stored, .dir = dir });
        if (dir == null) {
            k.dir_paths.put(gpa, stored, f) catch |e| {
                _ = k.watches.remove(f);
                return e;
            };
        }
    }

    pub fn addDir(k: *Kqueue, gpa: Allocator, dir: []const u8) !void {
        if (k.dir_paths.contains(dir)) return;
        try k.follow(gpa, dir, null);
    }

    fn dirWatch(k: *const Kqueue, dir: []const u8) ?[]const u8 {
        const fd_ = k.dir_paths.get(dir) orelse return null;
        const w = k.watches.get(fd_) orelse return null;
        return w.path;
    }

    /// Stops following `dir` and, when `files_too`, its files.
    fn unfollow(k: *Kqueue, gpa: Allocator, dir: []const u8, what: enum { files, all }) void {
        var doomed: std.ArrayList(posix.fd_t) = .empty;
        defer doomed.deinit(gpa);
        var it = k.watches.iterator();
        while (it.next()) |e| {
            const w = e.value_ptr.*;
            const is_file = w.dir != null and std.mem.eql(u8, w.dir.?, dir);
            const is_dir = w.dir == null and std.mem.eql(u8, w.path, dir);
            if (is_file or (what == .all and is_dir)) doomed.append(gpa, e.key_ptr.*) catch @panic("out of memory");
        }
        // Files first: they borrow the directory's path.
        std.mem.sort(posix.fd_t, doomed.items, k, struct {
            fn lessThan(kk: *Kqueue, a: posix.fd_t, b: posix.fd_t) bool {
                return kk.watches.get(a).?.dir != null and kk.watches.get(b).?.dir == null;
            }
        }.lessThan);
        for (doomed.items) |f| {
            const w = k.watches.fetchRemove(f).?.value;
            _ = c.close(f);
            if (w.dir == null) _ = k.dir_paths.remove(w.path);
            gpa.free(w.path);
        }
    }

    pub fn removeDir(k: *Kqueue, gpa: Allocator, dir: []const u8) void {
        k.unfollow(gpa, dir, .all);
    }

    /// Stops following `dir`'s files but keeps watching the directory itself (the index
    /// follows it).
    pub fn removeFiles(k: *Kqueue, gpa: Allocator, dir: []const u8) void {
        k.unfollow(gpa, dir, .files);
    }

    /// Follows exactly `files` in `dir` (a watched directory) from now on.
    pub fn setFiles(k: *Kqueue, gpa: Allocator, dir: []const u8, files: []const []const u8) void {
        k.unfollow(gpa, dir, .files);
        const owned_dir = k.dirWatch(dir) orelse return;
        // A file not created yet is found once the directory changes.
        for (files) |f| k.follow(gpa, f, owned_dir) catch {};
    }

    pub fn drain(k: *Kqueue, gpa: Allocator, out: *std.ArrayList(Change)) void {
        var events: [64]c.Kevent = undefined;
        const zero: c.timespec = .{ .sec = 0, .nsec = 0 };
        while (true) {
            const n = c.kevent(k.kq, &events, 0, &events, events.len, &zero);
            if (n <= 0) return;
            for (events[0..@intCast(n)]) |ev| {
                const w = k.watches.get(@intCast(ev.ident)) orelse continue;
                // A file deleted or renamed away needs its directory looked at again.
                const gone = ev.fflags & (c.NOTE.DELETE | c.NOTE.RENAME) != 0;
                const whole_dir = w.dir == null or gone;
                const path = if (w.dir != null and gone) w.dir.? else w.path;
                out.append(gpa, .{ .path = gpa.dupe(u8, path) catch @panic("out of memory"), .whole_dir = whole_dir }) catch @panic("out of memory");
            }
            if (n < events.len) return;
        }
    }
};

const Inotify = struct {
    const linux = std.os.linux;
    fd_: posix.fd_t,
    /// The directory each watch descriptor follows (owned).
    dirs: std.AutoHashMapUnmanaged(i32, []u8) = .empty,

    const mask = linux.IN.CLOSE_WRITE | linux.IN.MODIFY | linux.IN.ATTRIB | linux.IN.CREATE |
        linux.IN.DELETE | linux.IN.MOVED_TO | linux.IN.MOVED_FROM | linux.IN.ONLYDIR;

    pub fn init() !Inotify {
        const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
        return .{ .fd_ = @intCast(rc) };
    }

    pub fn deinit(n: *Inotify, gpa: Allocator) void {
        var it = n.dirs.valueIterator();
        while (it.next()) |d| gpa.free(d.*);
        n.dirs.deinit(gpa);
        _ = linux.close(n.fd_);
    }

    pub fn fd(n: *const Inotify) posix.fd_t {
        return n.fd_;
    }

    pub fn addDir(n: *Inotify, gpa: Allocator, dir: []const u8) !void {
        const z = try gpa.dupeSentinel(u8, dir, 0);
        defer gpa.free(z);
        const rc = linux.inotify_add_watch(n.fd_, z, mask);
        if (linux.errno(rc) != .SUCCESS) return error.CannotWatch;
        const wd: i32 = @intCast(rc);
        const entry = try n.dirs.getOrPut(gpa, wd);
        if (!entry.found_existing) entry.value_ptr.* = try gpa.dupe(u8, dir);
    }

    pub fn removeDir(n: *Inotify, gpa: Allocator, dir: []const u8) void {
        var it = n.dirs.iterator();
        while (it.next()) |e| {
            if (!std.mem.eql(u8, e.value_ptr.*, dir)) continue;
            const wd = e.key_ptr.*;
            _ = linux.inotify_rm_watch(n.fd_, wd);
            gpa.free(e.value_ptr.*);
            n.dirs.removeByPtr(e.key_ptr);
            return;
        }
    }

    /// Inotify watches directories only, and one watch serves both kinds of follower.
    pub fn removeFiles(_: *Inotify, _: Allocator, _: []const u8) void {}

    pub fn setFiles(_: *Inotify, _: Allocator, _: []const u8, _: []const []const u8) void {}

    pub fn drain(n: *Inotify, gpa: Allocator, out: *std.ArrayList(Change)) void {
        var buf: [16 * 1024]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const rc = linux.read(n.fd_, &buf, buf.len);
            if (linux.errno(rc) != .SUCCESS or rc == 0) return;
            var off: usize = 0;
            while (off < rc) {
                const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buf[off]));
                off += @sizeOf(linux.inotify_event) + ev.len;
                if (ev.mask & linux.IN.Q_OVERFLOW != 0) {
                    // Events were lost: look at every directory again.
                    var it = n.dirs.valueIterator();
                    while (it.next()) |d| out.append(gpa, .{ .path = gpa.dupe(u8, d.*) catch @panic("out of memory"), .whole_dir = true }) catch @panic("out of memory");
                    continue;
                }
                const dir = n.dirs.get(ev.wd) orelse continue;
                const name = ev.getName() orelse continue;
                const path = std.fs.path.join(gpa, &.{ dir, name }) catch @panic("out of memory");
                out.append(gpa, .{ .path = path, .whole_dir = false }) catch @panic("out of memory");
            }
        }
    }
};

/// What the server asks of the watcher thread.
pub const Command = union(enum) {
    /// Owned paths.
    watch: []u8,
    unwatch: []u8,
    /// The open files changed: follow the current ones.
    rescan,
    stop,
};

/// Commands for the watcher thread, which a pipe wakes from `poll`.
pub const Inbox = struct {
    mutex: Io.Mutex = .init,
    commands: std.ArrayList(Command) = .empty,
    pipe: [2]posix.fd_t,

    pub fn init() !Inbox {
        var fds: [2]posix.fd_t = undefined;
        if (std.c.pipe(&fds) != 0) return error.SystemResources;
        return .{ .pipe = fds };
    }

    pub fn deinit(ib: *Inbox, gpa: Allocator) void {
        for (ib.commands.items) |cmd| freeCommand(gpa, cmd);
        ib.commands.deinit(gpa);
        _ = std.c.close(ib.pipe[0]);
        _ = std.c.close(ib.pipe[1]);
    }

    pub fn send(ib: *Inbox, gpa: Allocator, io: Io, cmd: Command) void {
        {
            ib.mutex.lockUncancelable(io);
            defer ib.mutex.unlock(io);
            ib.commands.append(gpa, cmd) catch @panic("out of memory");
        }
        _ = std.c.write(ib.pipe[1], "x", 1);
    }

    /// Everything sent so far (the caller owns it and the paths in it).
    pub fn take(ib: *Inbox, gpa: Allocator, io: Io) []Command {
        var sink: [64]u8 = undefined;
        _ = std.c.read(ib.pipe[0], &sink, sink.len);
        ib.mutex.lockUncancelable(io);
        defer ib.mutex.unlock(io);
        return ib.commands.toOwnedSlice(gpa) catch @panic("out of memory");
    }
};

pub fn freeCommand(gpa: Allocator, cmd: Command) void {
    switch (cmd) {
        .watch, .unwatch => |p| gpa.free(p),
        .rescan, .stop => {},
    }
}

test "the backend reports writes in place, new files and renames into place" {
    if (Backend == Unsupported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    const a = try std.fs.path.join(gpa, &.{ dir, "a.txt" });
    defer gpa.free(a);

    var b: Backend = try .init();
    defer b.deinit(gpa);
    try b.addDir(gpa, dir);
    b.setFiles(gpa, dir, &.{a});

    var changes: std.ArrayList(Change) = .empty;
    defer {
        for (changes.items) |ch| gpa.free(ch.path);
        changes.deinit(gpa);
    }
    const Expect = struct {
        /// Waits for a change naming `path` (or its directory, wholesale).
        fn seen(bk: *Backend, list: *std.ArrayList(Change), path: []const u8, d: []const u8) !void {
            var tries: usize = 0;
            while (tries < 200) : (tries += 1) {
                bk.drain(gpa, list);
                for (list.items) |ch| {
                    if (std.mem.eql(u8, ch.path, path)) return;
                    if (ch.whole_dir and std.mem.eql(u8, ch.path, d)) return;
                }
                try io.sleep(.fromMilliseconds(10), .awake);
            }
            return error.NoChange;
        }
        fn clear(list: *std.ArrayList(Change)) void {
            for (list.items) |ch| gpa.free(ch.path);
            list.clearRetainingCapacity();
        }
    };

    // Rewritten in place: only the file's own watch sees it on kqueue.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "two\n" });
    try Expect.seen(&b, &changes, a, dir);
    Expect.clear(&changes);

    // Replaced by a rename, as editors and agents often save.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.tmp", .data = "three\n" });
    try tmp.dir.rename("a.tmp", tmp.dir, "a.txt", io);
    try Expect.seen(&b, &changes, a, dir);
    Expect.clear(&changes);

    // Following the new file again, its next in-place write is seen too.
    b.setFiles(gpa, dir, &.{a});
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "four\n" });
    try Expect.seen(&b, &changes, a, dir);
    Expect.clear(&changes);

    // Not followed any more.
    b.removeDir(gpa, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "five\n" });
    try io.sleep(.fromMilliseconds(50), .awake);
    b.drain(gpa, &changes);
    try std.testing.expectEqual(0, changes.items.len);

    // Following the files again, then only the files: the directory stays watched for the
    // index, so new entries are still reported.
    try b.addDir(gpa, dir);
    b.setFiles(gpa, dir, &.{a});
    b.removeFiles(gpa, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "bee\n" });
    const b_path = try std.fs.path.join(gpa, &.{ dir, "b.txt" });
    defer gpa.free(b_path);
    try Expect.seen(&b, &changes, b_path, dir);
    Expect.clear(&changes);
}
