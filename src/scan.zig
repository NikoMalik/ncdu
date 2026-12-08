// SPDX-FileCopyrightText: Yorhel <projects@yorhel.nl>
// SPDX-License-Identifier: MIT

const std = @import("std");
const main = @import("main.zig");
const util = @import("util.zig");
const model = @import("model.zig");
const sink = @import("sink.zig");
const ui = @import("ui.zig");
const exclude = @import("exclude.zig");
const c = @import("c.zig").c;
const fastmem = @import("fastmem.zig");

// This function only works on Linux
fn isKernfs(dir: std.Io.Dir) bool {
    var buf: c.struct_statfs = undefined;
    if (c.fstatfs(dir.handle, &buf) != 0) return false; // silently ignoring errors isn't too nice.
    const iskern = switch (util.castTruncate(u32, buf.f_type)) {
        // These numbers are documented in the Linux 'statfs(2)' man page, so I assume they're stable.
        0x42494e4d, // BINFMTFS_MAGIC
        0xcafe4a11, // BPF_FS_MAGIC
        0x27e0eb, // CGROUP_SUPER_MAGIC
        0x63677270, // CGROUP2_SUPER_MAGIC
        0x64626720, // DEBUGFS_MAGIC
        0x1cd1, // DEVPTS_SUPER_MAGIC
        0x9fa0, // PROC_SUPER_MAGIC
        0x6165676c, // PSTOREFS_MAGIC
        0x73636673, // SECURITYFS_MAGIC
        0xf97cff8c, // SELINUX_MAGIC
        0x62656572, // SYSFS_MAGIC
        0x74726163, // TRACEFS_MAGIC
        => true,
        else => false,
    };
    return iskern;
}

fn clamp(comptime T: type, comptime field: anytype, x: anytype) std.meta.fieldInfo(T, field).type {
    return util.castClamp(std.meta.fieldInfo(T, field).type, x);
}

fn truncate(comptime T: type, comptime field: anytype, x: anytype) std.meta.fieldInfo(T, field).type {
    return util.castTruncate(std.meta.fieldInfo(T, field).type, x);
}

pub fn statAt(parent: std.Io.Dir, name: [:0]const u8, follow: bool, symlink: ?*bool) !sink.Stat {
    var stat: c.struct_stat = undefined;
    if (c.fstatat(parent.handle, name, &stat, if (follow) 0 else c.AT_SYMLINK_NOFOLLOW) != 0) {
        return switch (std.c._errno().*) {
            @intFromEnum(std.c.E.NOENT) => error.FileNotFound,
            @intFromEnum(std.c.E.NAMETOOLONG) => error.NameTooLong,
            @intFromEnum(std.c.E.NOMEM) => error.OutOfMemory,
            @intFromEnum(std.c.E.ACCES) => error.AccessDenied,
            else => error.Unexpected,
        };
    }
    const mode: u32 = @intCast(stat.st_mode);
    if (symlink) |s| s.* = std.posix.S.ISLNK(mode);
    return sink.Stat{
        .etype = if (std.posix.S.ISDIR(mode)) .dir else if (stat.st_nlink > 1) .link else if (!std.posix.S.ISREG(mode)) .nonreg else .reg,
        .blocks = clamp(sink.Stat, .blocks, stat.st_blocks),
        .size = clamp(sink.Stat, .size, stat.st_size),
        .dev = truncate(sink.Stat, .dev, stat.st_dev),
        .ino = truncate(sink.Stat, .ino, stat.st_ino),
        .nlink = clamp(sink.Stat, .nlink, stat.st_nlink),
        .ext = .{
            .pack = .{
                .hasmtime = true,
                .hasuid = true,
                .hasgid = true,
                .hasmode = true,
            },
            .mtime = clamp(model.Ext, .mtime, if (@hasField(c.struct_stat, "st_mtim")) stat.st_mtim.tv_sec else stat.st_mtimespec.tv_sec),
            .uid = truncate(model.Ext, .uid, stat.st_uid),
            .gid = truncate(model.Ext, .gid, stat.st_gid),
            .mode = truncate(model.Ext, .mode, mode),
        },
    };
}

fn isCacheDir(dir: std.Io.Dir) bool {
    const sig = "Signature: 8a477f597d28d172789f06886806bc55";
    const f = dir.openFile(main.io, "CACHEDIR.TAG", .{}) catch return false;
    defer f.close(main.io);
    var buf: [sig.len]u8 = undefined;
    const len = f.readPositionalAll(main.io, &buf, 0) catch return false;
    return len == sig.len and std.mem.eql(u8, &buf, sig);
}

const State = struct {
    // Simple LIFO queue. Threads attempt to fully scan their assigned
    // directory before consulting this queue for their next task, so there
    // shouldn't be too much contention here.
    // TODO: unless threads keep juggling around leaf nodes, need to measure
    // actual use.
    // There's no real reason for this to be LIFO other than that that was the
    // easiest to implement. Queue order has an effect on scheduling, but it's
    // impossible for me to predict how that ends up affecting performance.
    queue: [QUEUE_SIZE]*Dir = undefined,
    queue_len: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    queue_lock: std.Io.Mutex = .init,
    queue_cond: std.Io.Condition = .init,

    threads: []Thread,
    finished: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    waiting: usize = 0,

    // No clue what this should be set to. Dir structs aren't small so we don't
    // want too have too many of them.
    const QUEUE_SIZE = 16;

    // Returns true if the given Dir has been queued, false if the queue is full.
    fn tryPush(self: *State, d: *Dir) bool {
        if (self.queue_len.load(.acquire) == QUEUE_SIZE) return false;
        {
            self.queue_lock.lockUncancelable(main.io);
            defer self.queue_lock.unlock(main.io);
            if (self.queue_len.load(.monotonic) == QUEUE_SIZE) return false;
            const slot = self.queue_len.fetchAdd(1, .monotonic);
            self.queue[slot] = d;
        }
        self.queue_cond.signal(main.io);
        return true;
    }

    // Blocks while the queue is empty, returns null when all threads are blocking.
    fn waitPop(self: *State) ?*Dir {
        self.queue_lock.lockUncancelable(main.io);
        defer self.queue_lock.unlock(main.io);

        self.waiting += 1;
        while (self.queue_len.load(.monotonic) == 0) {
            if (self.waiting == self.threads.len) {
                self.queue_cond.broadcast(main.io);
                return null;
            }
            self.queue_cond.waitUncancelable(main.io, &self.queue_lock);
        }
        self.waiting -= 1;

        const slot = self.queue_len.fetchSub(1, .monotonic) - 1;
        defer self.queue[slot] = undefined;
        return self.queue[slot];
    }
};

const DirIter = if (@import("builtin").os.tag == .linux) struct {
    fd: std.posix.fd_t,
    buf: [8 * 1024]u8 align(@alignOf(std.os.linux.dirent64)) = undefined,
    index: usize = 0,
    end: usize = 0,

    fn init(fd: std.Io.Dir) @This() {
        return .{ .fd = fd.handle };
    }

    fn next(self: *@This()) !?[]const u8 {
        const linux = std.os.linux;
        while (true) {
            if (self.index >= self.end) {
                const rc = linux.getdents64(self.fd, &self.buf, self.buf.len);
                switch (linux.errno(rc)) {
                    .SUCCESS => {},
                    .NOENT => return null,
                    else => return error.ReadError,
                }
                if (rc == 0) return null;
                self.index = 0;
                self.end = rc;
            }
            const ent: *align(1) linux.dirent64 = @ptrCast(&self.buf[self.index]);
            self.index += ent.reclen;
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&ent.name)), 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            return name;
        }
    }
} else struct {
    it: std.Io.Dir.Iterator,

    fn init(fd: std.Io.Dir) @This() {
        return .{ .it = fd.iterate() };
    }

    fn next(self: *@This()) !?[]const u8 {
        return if (try self.it.next(main.io)) |e| e.name else null;
    }
};

const Dir = struct {
    fd: std.Io.Dir,
    dev: u64,
    pat: exclude.Patterns,
    it: DirIter,
    sink: *sink.Dir,

    fn create(fd: std.Io.Dir, dev: u64, pat: exclude.Patterns, s: *sink.Dir) *Dir {
        const d = main.allocator.create(Dir) catch unreachable;
        d.* = .{
            .fd = fd,
            .dev = dev,
            .pat = pat,
            .sink = s,
            .it = DirIter.init(fd),
        };
        return d;
    }

    fn destroy(d: *Dir, t: *Thread) void {
        d.pat.deinit();
        d.fd.close(main.io);
        d.sink.unref(t.sink);
        main.allocator.destroy(d);
    }
};

const Thread = struct {
    sink: *sink.Thread,
    state: *State,
    stack: std.ArrayListUnmanaged(*Dir) = .empty,
    thread: std.Thread = undefined,
    namebuf: [4096]u8 = undefined,

    fn scanOne(t: *Thread, dir: *Dir, name_: []const u8) void {
        if (name_.len > t.namebuf.len - 1) {
            dir.sink.addSpecial(t.sink, name_, .err);
            return;
        }

        fastmem.copy(u8, t.namebuf[0..name_.len], name_);
        t.namebuf[name_.len] = 0;
        const name = t.namebuf[0..name_.len :0];

        const excluded = dir.pat.match(name);
        if (excluded == false) { // matched either a file or directory, so we can exclude this before stat()ing.
            dir.sink.addSpecial(t.sink, name, .pattern);
            return;
        }

        var symlink: bool = undefined;
        var stat = statAt(dir.fd, name, false, &symlink) catch {
            dir.sink.addSpecial(t.sink, name, .err);
            return;
        };

        if (main.config.follow_symlinks and symlink) {
            if (statAt(dir.fd, name, true, &symlink)) |nstat| {
                if (nstat.etype != .dir) {
                    stat = nstat;
                    // Symlink targets may reside on different filesystems,
                    // this will break hardlink detection and counting so let's disable it.
                    if (stat.etype == .link and stat.dev != dir.dev) {
                        stat.etype = .reg;
                        stat.nlink = 1;
                    }
                }
            } else |_| {}
        }

        if (main.config.same_fs and stat.dev != dir.dev) {
            dir.sink.addSpecial(t.sink, name, .otherfs);
            return;
        }

        if (stat.etype != .dir) {
            dir.sink.addStat(t.sink, name, &stat);
            return;
        }

        if (excluded == true) {
            dir.sink.addSpecial(t.sink, name, .pattern);
            return;
        }

        var edir = dir.fd.openDir(main.io, name, .{ .follow_symlinks = false, .iterate = true }) catch {
            const s = dir.sink.addDir(t.sink, name, &stat);
            s.setReadError(t.sink);
            s.unref(t.sink);
            return;
        };

        if (@import("builtin").os.tag == .linux and main.config.exclude_kernfs and stat.dev != dir.dev and isKernfs(edir)) {
            edir.close(main.io);
            dir.sink.addSpecial(t.sink, name, .kernfs);
            return;
        }

        if (main.config.exclude_caches and isCacheDir(edir)) {
            dir.sink.addSpecial(t.sink, name, .pattern);
            edir.close(main.io);
            return;
        }

        const s = dir.sink.addDir(t.sink, name, &stat);
        const ndir = Dir.create(edir, stat.dev, dir.pat.enter(name), s);
        if (main.config.threads == 1 or !t.state.tryPush(ndir))
            t.stack.append(main.allocator, ndir) catch unreachable;
    }

    fn run(t: *Thread) void {
        defer t.stack.deinit(main.allocator);
        defer _ = t.state.finished.fetchAdd(1, .release);
        while (t.state.waitPop()) |dir| {
            t.stack.append(main.allocator, dir) catch unreachable;

            var cur: ?*Dir = null;
            while (t.stack.items.len > 0) {
                const d = t.stack.items[t.stack.items.len - 1];

                if (cur != d) {
                    t.sink.setDir(d.sink);
                    cur = d;
                }

                const entry = d.it.next() catch blk: {
                    d.sink.setReadError(t.sink);
                    break :blk null;
                };
                if (entry) |name| t.scanOne(d, name) else {
                    t.sink.setDir(null);
                    cur = null;
                    t.stack.pop().?.destroy(t);
                }
            }
        }
    }
};

pub fn scan(path: [:0]const u8) !void {
    const sink_threads = sink.createThreads(main.config.threads);
    defer sink.done();

    var symlink: bool = undefined;
    const stat = try statAt(std.Io.Dir.cwd(), path, true, &symlink);
    const fd = try std.Io.Dir.cwd().openDir(main.io, path, .{ .iterate = true });

    const thread_storage = main.allocator.alloc(Thread, main.config.threads) catch unreachable;
    var state = State{ .threads = thread_storage };
    defer main.allocator.free(thread_storage);

    const root = sink.createRoot(path, &stat);
    const dir = Dir.create(fd, stat.dev, exclude.getPatterns(path), root);
    _ = state.tryPush(dir);

    for (sink_threads, state.threads) |*s, *t|
        t.* = .{ .sink = s, .state = &state };

    // Draw the scan screen before workers start. Otherwise a fast scan, or a
    // main worker waiting for work, can leave the first visible frame to the
    // hardlink-counting phase.
    main.handleEvent(false, true);

    if (main.config.scan_ui == .none) {
        var active_threads: usize = 1;
        while (active_threads < state.threads.len) : (active_threads += 1) {
            const t = &state.threads[active_threads];
            t.thread = std.Thread.spawn(.{ .stack_size = 128 * 1024, .allocator = main.allocator }, Thread.run, .{t}) catch {
                // Keep scanning with the threads that were created successfully.
                state.threads = state.threads[0..active_threads];
                break;
            };
        }
        state.threads[0].run();
        for (state.threads[1..]) |*t| t.thread.join();
    } else {
        var active_threads: usize = 0;
        while (active_threads < state.threads.len) : (active_threads += 1) {
            const t = &state.threads[active_threads];
            t.thread = std.Thread.spawn(.{ .stack_size = 128 * 1024, .allocator = main.allocator }, Thread.run, .{t}) catch {
                // Keep scanning with the threads that were created successfully.
                state.threads = state.threads[0..active_threads];
                state.queue_lock.lockUncancelable(main.io);
                state.queue_cond.broadcast(main.io);
                state.queue_lock.unlock(main.io);
                break;
            };
        }

        if (active_threads == 0) {
            // If no worker can be created, fall back to scanning on the UI thread.
            state.threads = state.threads[0..1];
            state.threads[0].run();
        } else {
            while (state.finished.load(.acquire) < active_threads) {
                main.handleEvent(false, false);
                main.io.sleep(.fromMilliseconds(10), .awake) catch {};
            }
            for (state.threads[0..active_threads]) |*t| t.thread.join();
        }
    }
}
