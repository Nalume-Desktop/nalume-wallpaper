//! Asynchronous image catalog and deterministic, reversible wallpaper playback.
//! No timing, UI effects, persistence, image decoding, or process-global RNG.
const std = @import("std");
const D = @import("../model/desktop_components.zig");
const Waker = @import("waker.zig").Waker;
const Allocator = std.mem.Allocator;

pub const max_images = 4096;
pub const max_scan_entries = 100_000;
pub const max_scan_depth = 64;

pub const Completion = struct {
    generation: u64,
    path: D.Path,
    recursive: bool,
    paths: []D.Path = &.{},
    err: ?anyerror = null,

    pub fn deinit(self: *Completion, gpa: Allocator) void {
        gpa.free(self.paths);
        self.paths = &.{};
    }
};

const Request = struct { generation: u64, path: D.Path, recursive: bool };

/// One owner; public calls must not race destroy. gpa must be thread-safe and
/// both gpa and io must outlive destroy and any transferred Completion. io must
/// support concurrent tasks. Only destroy waits; other calls reject contention.
/// Accepted requests supersede older requests and unread completions.
pub const Worker = struct {
    gpa: Allocator,
    io: std.Io,
    waker: Waker = .noop,
    task: ?std.Io.Future(void) = null,
    mutex: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    newest: std.atomic.Value(u64) = .init(0),
    pending: ?Request = null,
    active: bool = false,
    completion: ?Completion = null,

    pub fn create(gpa: Allocator, io: std.Io) !*Worker {
        const self = try gpa.create(Worker);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io };
        self.task = try io.concurrent(workerMain, .{self});
        return self;
    }

    pub fn setWaker(self: *Worker, waker: Waker) void {
        self.mutex.lockUncancelable(self.io);
        self.waker = waker;
        self.mutex.unlock(self.io);
    }

    pub fn submit(self: *Worker, path: D.Path, recursive: bool) !u64 {
        if (!self.mutex.tryLock()) return error.Busy;
        defer self.mutex.unlock(self.io);
        if (self.stopping.load(.acquire)) return error.Stopped;
        const previous_generation = self.newest.load(.monotonic);
        if (previous_generation == std.math.maxInt(u64)) return error.GenerationExhausted;
        const generation = previous_generation + 1;
        self.newest.store(generation, .release);
        self.pending = .{ .generation = generation, .path = path, .recursive = recursive };
        if (self.completion) |*completion| completion.deinit(self.gpa);
        self.completion = null;
        self.wake.signal(self.io);
        return generation;
    }

    /// Transfers ownership, including an empty list on error. Superseded requests
    /// produce no completion. Free returned paths with Completion.deinit(gpa).
    pub fn takeCompletion(self: *Worker) ?Completion {
        if (!self.mutex.tryLock()) return null;
        defer self.mutex.unlock(self.io);
        const result = self.completion orelse return null;
        self.completion = null;
        return result;
    }

    /// Includes an unread completion, so callers continue polling until consumed.
    pub fn hasWork(self: *Worker) bool {
        if (!self.mutex.tryLock()) return true;
        defer self.mutex.unlock(self.io);
        return self.pending != null or self.active or self.completion != null;
    }

    /// Cancels in-flight IO, joins, then frees pending and unread results.
    /// Traversal, open handles, memory, and CPU work are bounded. Cancellation
    /// is cooperative with the Io backend; no hard wall-clock deadline can be
    /// promised for kernel IO on an unresponsive filesystem.
    pub fn destroy(self: *Worker) void {
        self.stopping.store(true, .release);
        if (self.task) |*task| task.cancel(self.io);
        if (self.completion) |*completion| completion.deinit(self.gpa);
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn checkRequest(self: *Worker, generation: u64) !void {
        try self.io.checkCancel();
        if (self.stopping.load(.acquire)) return error.Canceled;
        if (self.newest.load(.acquire) != generation) return error.Superseded;
    }

    fn workerMain(self: *Worker) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.pending == null and !self.stopping.load(.acquire)) {
                self.wake.wait(self.io, &self.mutex) catch {
                    self.mutex.unlock(self.io);
                    return;
                };
            }
            if (self.stopping.load(.acquire)) {
                self.mutex.unlock(self.io);
                return;
            }
            const request = self.pending.?;
            self.pending = null;
            self.active = true;
            self.mutex.unlock(self.io);

            var result: Completion = .{ .generation = request.generation, .path = request.path, .recursive = request.recursive };
            var scanner: Scanner = .{ .gpa = self.gpa, .io = self.io, .worker = self, .generation = request.generation };
            result.paths = scanner.scan(request.path, request.recursive) catch |err| blk: {
                if (err == error.Canceled) return;
                result.err = err;
                break :blk &.{};
            };
            self.mutex.lockUncancelable(self.io);
            self.active = false;
            var notify_waker: Waker = .noop;
            if (!self.stopping.load(.acquire) and self.newest.load(.acquire) == request.generation) {
                std.debug.assert(self.completion == null);
                self.completion = result;
                notify_waker = self.waker;
            } else result.deinit(self.gpa);
            self.mutex.unlock(self.io);
            notify_waker.wake();
        }
    }
};

const Scanner = struct {
    gpa: Allocator,
    io: std.Io,
    worker: ?*Worker = null,
    generation: u64 = 0,
    entries: usize = 0,
    paths: std.ArrayList(D.Path) = .empty,

    fn check(self: *Scanner) !void {
        if (self.worker) |worker| return worker.checkRequest(self.generation);
        try self.io.checkCancel();
    }

    fn scan(self: *Scanner, path: D.Path, recursive: bool) ![]D.Path {
        defer self.paths.deinit(self.gpa);
        try path.validate();
        if (path.len == 0 or !std.fs.path.isAbsolute(path.slice())) return error.InvalidWallpaperPath;
        try self.check();
        const root = try std.Io.Dir.openDirAbsolute(self.io, path.slice(), .{ .iterate = true, .follow_symlinks = false });
        defer root.close(self.io);
        try self.visit(root, path, recursive, 0);
        try self.check();
        std.mem.sort(D.Path, self.paths.items, {}, pathLess);
        try self.check();
        return self.paths.toOwnedSlice(self.gpa);
    }

    fn visit(self: *Scanner, dir: std.Io.Dir, path: D.Path, recursive: bool, depth: usize) anyerror!void {
        var iterator = dir.iterate();
        while (true) {
            try self.check();
            const entry = (try iterator.next(self.io)) orelse break;
            if (self.entries == max_scan_entries) return error.WallpaperCatalogLimit;
            self.entries += 1;
            // Re-stat without following links: handles DT_UNKNOWN and races.
            const stat = dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch |err| {
                try propagateScanError(err);
                continue;
            };
            if (stat.kind == .directory) {
                if (!recursive) continue;
                if (depth == max_scan_depth) return error.WallpaperCatalogDepthLimit;
                const child_path = joinedPath(path, entry.name) catch |err| switch (err) {
                    error.InvalidUtf8 => continue,
                    else => return err,
                };
                const child = dir.openDir(self.io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
                    try propagateScanError(err);
                    continue;
                };
                defer child.close(self.io);
                self.visit(child, child_path, true, depth + 1) catch |err| try propagateScanError(err);
            } else if (stat.kind == .file or stat.kind == .sym_link) {
                if (!supportedImage(entry.name)) continue;
                if (stat.kind == .sym_link) {
                    const target = dir.statFile(self.io, entry.name, .{}) catch |err| {
                        try propagateScanError(err);
                        continue;
                    };
                    if (target.kind != .file) continue;
                }
                // File links are allowed, but links to directories are never traversed.
                const file = dir.openFile(self.io, entry.name, .{ .allow_directory = false }) catch |err| {
                    try propagateScanError(err);
                    continue;
                };
                defer file.close(self.io);
                const actual = file.stat(self.io) catch |err| {
                    try propagateScanError(err);
                    continue;
                };
                if (actual.kind != .file) continue;
                const image_path = joinedPath(path, entry.name) catch |err| switch (err) {
                    error.InvalidUtf8 => continue,
                    else => return err,
                };
                if (self.paths.items.len == max_images) return error.WallpaperCatalogLimit;
                try self.paths.append(self.gpa, image_path);
            }
        }
    }
};

fn propagateScanError(err: anyerror) !void {
    switch (err) {
        error.Canceled, error.Superseded, error.OutOfMemory, error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.WallpaperCatalogLimit, error.WallpaperCatalogDepthLimit, error.TextTooLong => return err,
        else => {}, // Unreadable/disappeared individual entries or child directories.
    }
}

fn joinedPath(parent: D.Path, name: []const u8) !D.Path {
    var buffer: [4096]u8 = undefined;
    const separator: []const u8 = if (std.mem.endsWith(u8, parent.slice(), "/")) "" else "/";
    const joined = std.fmt.bufPrint(&buffer, "{s}{s}{s}", .{ parent.slice(), separator, name }) catch return error.TextTooLong;
    return D.Path.init(joined);
}

/// Matches formats decoded by desktop_wallpaper's stb_image. This is a filename
/// catalog, not a content validator; corrupt images fail later in the decoder.
fn supportedImage(name: []const u8) bool {
    const extension = std.fs.path.extension(name);
    for ([_][]const u8{ ".jpg", ".jpeg", ".jpe", ".jfif", ".png", ".tga", ".bmp", ".psd", ".gif", ".hdr", ".pic", ".pnm", ".ppm", ".pgm" }) |candidate| {
        if (std.ascii.eqlIgnoreCase(extension, candidate)) return true;
    }
    return false;
}

fn pathLess(_: void, left: D.Path, right: D.Path) bool {
    const names = naturalOrder(std.fs.path.basename(left.slice()), std.fs.path.basename(right.slice()));
    if (names != .eq) return names == .lt;
    return naturalOrder(left.slice(), right.slice()) == .lt;
}

/// Compare arbitrarily long digit runs by significant length, without parsing
/// into an integer. Raw bytes provide a deterministic tie-break for case/zeros.
fn naturalOrder(left: []const u8, right: []const u8) std.math.Order {
    var a: usize = 0;
    var b: usize = 0;
    while (a < left.len and b < right.len) {
        if (std.ascii.isDigit(left[a]) and std.ascii.isDigit(right[b])) {
            const start_a = a;
            const start_b = b;
            while (a < left.len and std.ascii.isDigit(left[a])) : (a += 1) {}
            while (b < right.len and std.ascii.isDigit(right[b])) : (b += 1) {}
            var significant_a = start_a;
            var significant_b = start_b;
            while (significant_a < a and left[significant_a] == '0') : (significant_a += 1) {}
            while (significant_b < b and right[significant_b] == '0') : (significant_b += 1) {}
            const length_order = std.math.order(a - significant_a, b - significant_b);
            if (length_order != .eq) return length_order;
            const digit_order = std.mem.order(u8, left[significant_a..a], right[significant_b..b]);
            if (digit_order != .eq) return digit_order;
        } else {
            const order = std.math.order(std.ascii.toLower(left[a]), std.ascii.toLower(right[b]));
            if (order != .eq) return order;
            a += 1;
            b += 1;
        }
    }
    const length_order = std.math.order(left.len - a, right.len - b);
    if (length_order != .eq) return length_order;
    return std.mem.order(u8, left, right);
}

/// Owns its paths; reset is failure-atomic and preserves current if present.
/// index is the zero-based catalog index, not the position within a shuffle.
/// Random cycles are reproducible from seed + cycle number, so previous/next
/// replay actual history with constant memory, even across cycle boundaries.
/// At the beginning, previous leaves current unchanged. next returns null only
/// for an empty list or after exhausting the u64 cycle-number space.
pub const Playlist = struct {
    gpa: Allocator,
    paths: []D.Path = &.{},
    cycle_indices: []usize = &.{},
    scratch: []usize = &.{},
    order: D.WallpaperOrder = .sequential,
    seed: u64 = 0,
    cycle: u64 = 0,
    position: usize = 0,
    initial_index: ?usize = null,

    pub fn init(gpa: Allocator) Playlist {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Playlist) void {
        self.gpa.free(self.paths);
        self.gpa.free(self.cycle_indices);
        self.gpa.free(self.scratch);
        self.* = init(self.gpa);
    }

    pub fn reset(self: *Playlist, paths: []const D.Path, order: D.WallpaperOrder, seed: u64, current_path: D.Path) !void {
        if (paths.len > max_images) return error.WallpaperCatalogLimit;
        var fresh = init(self.gpa);
        errdefer fresh.deinit();
        fresh.paths = try self.gpa.dupe(D.Path, paths);
        fresh.cycle_indices = try self.gpa.alloc(usize, paths.len);
        fresh.scratch = try self.gpa.alloc(usize, paths.len);
        fresh.order = order;
        fresh.seed = seed;
        for (fresh.paths, 0..) |*path, i| {
            try path.validate();
            if (fresh.initial_index == null and std.mem.eql(u8, path.slice(), current_path.slice())) fresh.initial_index = i;
        }
        fresh.buildCycle();
        self.deinit();
        self.* = fresh;
    }

    pub fn current(self: *const Playlist) ?D.Path {
        if (self.paths.len == 0) return null;
        return self.paths[self.index()];
    }

    pub fn next(self: *Playlist) ?D.Path {
        if (self.paths.len == 0) return null;
        if (self.position + 1 < self.paths.len) {
            self.position += 1;
        } else {
            if (self.cycle == std.math.maxInt(u64)) return null;
            self.cycle += 1;
            self.position = 0;
            self.buildCycle();
        }
        return self.current();
    }

    pub fn previous(self: *Playlist) ?D.Path {
        if (self.paths.len == 0) return null;
        if (self.position > 0) {
            self.position -= 1;
        } else if (self.cycle > 0) {
            self.cycle -= 1;
            self.position = self.paths.len - 1;
            self.buildCycle();
        }
        return self.current();
    }

    pub fn index(self: *const Playlist) usize {
        return if (self.paths.len == 0) 0 else self.cycle_indices[self.position];
    }

    pub fn len(self: *const Playlist) usize {
        return self.paths.len;
    }

    fn rawCycle(self: *const Playlist, indices: []usize, cycle: u64) void {
        for (indices, 0..) |*value, i| value.* = i;
        var rng = std.Random.DefaultPrng.init(self.seed ^ (cycle *% 0x9e3779b97f4a7c15));
        rng.random().shuffle(usize, indices);
    }

    fn anchorInitial(self: *const Playlist, indices: []usize) void {
        if (self.initial_index) |initial| {
            for (indices, 0..) |value, i| {
                if (value == initial) {
                    std.mem.swap(usize, &indices[0], &indices[i]);
                    return;
                }
            }
        }
    }

    fn buildCycle(self: *Playlist) void {
        const count = self.paths.len;
        if (count == 0) return;
        if (self.order == .sequential) {
            const start = self.initial_index orelse 0;
            for (self.cycle_indices, 0..) |*value, i| value.* = (start + i) % count;
            return;
        }
        // With two images the only boundary-safe cycles have identical order.
        const cycle = if (count <= 2) 0 else self.cycle;
        self.rawCycle(self.cycle_indices, cycle);
        if (cycle == 0) {
            self.anchorInitial(self.cycle_indices);
        } else {
            self.rawCycle(self.scratch, cycle - 1);
            if (cycle == 1) self.anchorInitial(self.scratch);
            // Only swap first/second: for count > 2 the last item of every cycle
            // remains its raw shuffled last, making history reconstruction exact.
            if (self.cycle_indices[0] == self.scratch[count - 1])
                std.mem.swap(usize, &self.cycle_indices[0], &self.cycle_indices[1]);
        }
    }
};

fn fixturePath(tmp: *std.testing.TmpDir, name: []const u8) !D.Path {
    var buffer: [4096]u8 = undefined;
    const count = try tmp.dir.realPath(std.testing.io, &buffer);
    return joinedPath(try D.Path.init(buffer[0..count]), name);
}

fn scanFixture(path: D.Path, recursive: bool) ![]D.Path {
    var scanner: Scanner = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    return scanner.scan(path, recursive);
}

test "catalog empty root and unreadable root errors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const empty = try scanFixture(try fixturePath(&tmp, "."), false);
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expectError(error.FileNotFound, scanFixture(try fixturePath(&tmp, "missing"), false));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "file", .data = "" });
    try std.testing.expectError(error.NotDir, scanFixture(try fixturePath(&tmp, "file"), false));
    const locked = try tmp.dir.createDirPathOpen(std.testing.io, "locked", .{ .open_options = .{ .iterate = true } });
    defer locked.close(std.testing.io);
    try locked.setPermissions(std.testing.io, .fromMode(0));
    defer locked.setPermissions(std.testing.io, .fromMode(0o700)) catch {};
    // Root can bypass Unix permissions; ordinary Linux users must get an error.
    if (@import("builtin").os.tag == .linux and std.os.linux.geteuid() != 0) {
        try std.testing.expectError(error.AccessDenied, scanFixture(try fixturePath(&tmp, "locked"), false));
    } else {
        const paths = try scanFixture(try fixturePath(&tmp, "locked"), false);
        std.testing.allocator.free(paths);
    }
}

test "catalog natural filenames recursive scan and symlink cycles" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "nested");
    for ([_][]const u8{ "image10.png", "image2.JPG", "image1.png", "ignored.webp", "notes.txt", "nested/image3.gif" }) |name|
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "catalog does not decode" });
    try tmp.dir.symLink(io, "..", "nested/cycle", .{});
    try tmp.dir.symLink(io, "nested", "alias", .{});
    try tmp.dir.symLink(io, "missing", "broken.png", .{});
    const root = try fixturePath(&tmp, ".");
    const flat = try scanFixture(root, false);
    defer std.testing.allocator.free(flat);
    try std.testing.expectEqual(@as(usize, 3), flat.len);
    try std.testing.expectEqualStrings("image1.png", std.fs.path.basename(flat[0].slice()));
    try std.testing.expectEqualStrings("image2.JPG", std.fs.path.basename(flat[1].slice()));
    try std.testing.expectEqualStrings("image10.png", std.fs.path.basename(flat[2].slice()));
    const recursive = try scanFixture(root, true);
    defer std.testing.allocator.free(recursive);
    try std.testing.expectEqual(@as(usize, 4), recursive.len);
    try std.testing.expectEqualStrings("image3.gif", std.fs.path.basename(recursive[2].slice()));
    try std.testing.expect(!supportedImage("image.webp"));
    try std.testing.expect(!supportedImage("image.svg"));
}

test "catalog caps fail explicitly instead of returning partial results" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "image.png", .data = "" });
    var scanner: Scanner = .{ .gpa = std.testing.allocator, .io = std.testing.io, .entries = max_scan_entries };
    try std.testing.expectError(error.WallpaperCatalogLimit, scanner.scan(try fixturePath(&tmp, "."), false));
}

const test_paths = [_]D.Path{
    D.Path.init("/images/1.png") catch unreachable,
    D.Path.init("/images/2.png") catch unreachable,
    D.Path.init("/images/3.png") catch unreachable,
    D.Path.init("/images/4.png") catch unreachable,
    D.Path.init("/images/5.png") catch unreachable,
};

test "sequential preserves current wraps and previous replays history" {
    var playlist = Playlist.init(std.testing.allocator);
    defer playlist.deinit();
    try playlist.reset(&test_paths, .sequential, 1, test_paths[2]);
    try std.testing.expectEqual(@as(usize, 2), playlist.index());
    _ = playlist.previous();
    try std.testing.expectEqual(@as(usize, 2), playlist.index());
    for ([_]usize{ 3, 4, 0, 1, 2, 3 }) |expected| {
        _ = playlist.next();
        try std.testing.expectEqual(expected, playlist.index());
    }
    for ([_]usize{ 2, 1, 0, 4, 3, 2 }) |expected| {
        _ = playlist.previous();
        try std.testing.expectEqual(expected, playlist.index());
    }
    try playlist.reset(&.{}, .sequential, 1, .{});
    try std.testing.expectEqual(@as(usize, 0), playlist.len());
    try std.testing.expect(playlist.current() == null and playlist.next() == null and playlist.previous() == null);
}

test "random visits every image per cycle avoids boundary repeats and restores history" {
    var playlist = Playlist.init(std.testing.allocator);
    defer playlist.deinit();
    var duplicate = Playlist.init(std.testing.allocator);
    defer duplicate.deinit();
    try playlist.reset(&test_paths, .random, 42, test_paths[3]);
    try duplicate.reset(&test_paths, .random, 42, test_paths[3]);
    try std.testing.expectEqual(@as(usize, 3), playlist.index());
    var history: [100]usize = undefined;
    var seen: [test_paths.len]bool = @splat(false);
    for (&history, 0..) |*entry, i| {
        const index = playlist.index();
        try std.testing.expectEqual(duplicate.index(), index);
        if (i % test_paths.len == 0) {
            seen = @splat(false);
            if (i > 0) try std.testing.expect(history[i - 1] != index);
        }
        try std.testing.expect(!seen[index]);
        seen[index] = true;
        entry.* = index;
        if (i + 1 < history.len) {
            _ = playlist.next();
            _ = duplicate.next();
        }
    }
    var position = history.len - 1;
    while (position > 0) {
        position -= 1;
        _ = playlist.previous();
        try std.testing.expectEqual(history[position], playlist.index());
    }
    for (history[1..]) |expected| {
        _ = playlist.next();
        try std.testing.expectEqual(expected, playlist.index());
    }
}

test "single image and two-image random boundaries" {
    var playlist = Playlist.init(std.testing.allocator);
    defer playlist.deinit();
    try playlist.reset(test_paths[0..1], .random, 10, .{});
    for (0..20) |_| {
        _ = playlist.next();
        try std.testing.expectEqual(@as(usize, 0), playlist.index());
        _ = playlist.previous();
        try std.testing.expectEqual(@as(usize, 0), playlist.index());
    }
    try playlist.reset(test_paths[0..2], .random, 11, test_paths[1]);
    for (0..20) |_| {
        const previous_index = playlist.index();
        _ = playlist.next();
        try std.testing.expect(previous_index != playlist.index());
        const forward_index = playlist.index();
        _ = playlist.previous();
        try std.testing.expectEqual(previous_index, playlist.index());
        _ = playlist.next();
        try std.testing.expectEqual(forward_index, playlist.index());
    }
}

fn submitForTest(worker: *Worker, path: D.Path, recursive: bool) !u64 {
    for (0..100_000) |_| {
        return worker.submit(path, recursive) catch |err| switch (err) {
            error.Busy => {
                try std.Thread.yield();
                continue;
            },
            else => return err,
        };
    }
    return error.TestSubmitTimeout;
}

fn completionForTest(worker: *Worker) !Completion {
    for (0..100_000) |_| {
        if (worker.takeCompletion()) |completion| return completion;
        try std.Thread.yield();
    }
    return error.TestCompletionTimeout;
}

test "worker coalesces generations transfers ownership and cancels idle work" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "image.png", .data = "" });
    const worker = try Worker.create(std.testing.allocator, std.testing.io);
    defer worker.destroy();
    const root = try fixturePath(&tmp, ".");
    const first = try submitForTest(worker, root, false);
    const latest = try submitForTest(worker, root, true);
    try std.testing.expect(latest > first);
    var completion = try completionForTest(worker);
    defer completion.deinit(std.testing.allocator);
    try std.testing.expectEqual(latest, completion.generation);
    try std.testing.expect(completion.recursive and completion.err == null);
    try std.testing.expectEqual(@as(usize, 1), completion.paths.len);
    // A transferred result remains valid through subsequent requests/shutdown.
    _ = try submitForTest(worker, try fixturePath(&tmp, "missing"), false);
    var failed = try completionForTest(worker);
    defer failed.deinit(std.testing.allocator);
    try std.testing.expectEqual(error.FileNotFound, failed.err.?);
    try std.testing.expectEqual(@as(usize, 0), failed.paths.len);
    try std.testing.expectEqualStrings("image.png", std.fs.path.basename(completion.paths[0].slice()));
}

test "stale and stopping scans exit before filesystem access" {
    var worker: Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    worker.newest.store(2, .release);
    var stale: Scanner = .{ .gpa = std.testing.allocator, .io = std.testing.io, .worker = &worker, .generation = 1 };
    const absent = try D.Path.init("/wallpaper-catalog-does-not-exist");
    try std.testing.expectError(error.Superseded, stale.scan(absent, true));
    worker.stopping.store(true, .release);
    var stopping: Scanner = .{ .gpa = std.testing.allocator, .io = std.testing.io, .worker = &worker, .generation = 2 };
    try std.testing.expectError(error.Canceled, stopping.scan(absent, true));
}

test "recursive catalog reports depth cap and skips unreadable child directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const locked = try tmp.dir.createDirPathOpen(io, "child", .{ .open_options = .{ .iterate = true } });
    defer locked.close(io);
    try locked.writeFile(io, .{ .sub_path = "unreadable.png", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "visible.png", .data = "" });
    const path = try fixturePath(&tmp, ".");
    const root = try std.Io.Dir.openDirAbsolute(io, path.slice(), .{ .iterate = true });
    defer root.close(io);
    var scanner: Scanner = .{ .gpa = std.testing.allocator, .io = io };
    defer scanner.paths.deinit(std.testing.allocator);
    try std.testing.expectError(error.WallpaperCatalogDepthLimit, scanner.visit(root, path, true, max_scan_depth));
    try locked.setPermissions(io, .fromMode(0));
    defer locked.setPermissions(io, .fromMode(0o700)) catch {};
    const paths = try scanFixture(path, true);
    defer std.testing.allocator.free(paths);
    if (@import("builtin").os.tag == .linux and std.os.linux.geteuid() != 0) {
        try std.testing.expectEqual(@as(usize, 1), paths.len);
        try std.testing.expectEqualStrings("visible.png", std.fs.path.basename(paths[0].slice()));
    }
}

test "playlist reset failure preserves previous playback" {
    var playlist = Playlist.init(std.testing.allocator);
    defer playlist.deinit();
    try playlist.reset(&test_paths, .random, 42, test_paths[3]);
    const before = playlist.index();
    const invalid: D.Path = .{ .len = 4097 };
    try std.testing.expectError(error.TextTooLong, playlist.reset(&.{invalid}, .sequential, 0, .{}));
    try std.testing.expectEqual(before, playlist.index());
    try std.testing.expectEqual(test_paths.len, playlist.len());
}

test "worker owner calls reject contention and pending shutdown joins safely" {
    const worker = try Worker.create(std.testing.allocator, std.testing.io);
    worker.mutex.lockUncancelable(std.testing.io);
    const rejected = worker.submit(test_paths[0], false);
    const has_work = worker.hasWork();
    const completion = worker.takeCompletion();
    worker.mutex.unlock(std.testing.io);
    errdefer worker.destroy();
    try std.testing.expectError(error.Busy, rejected);
    try std.testing.expect(has_work and completion == null);
    _ = try submitForTest(worker, test_paths[0], true);
    worker.destroy();
}
