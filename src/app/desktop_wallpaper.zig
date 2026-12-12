//! CPU-only wallpaper loading. No DVUI window, textures, or GPU calls.
//! Returned images own straight RGBA8 bytes allocated with smp_allocator.
const std = @import("std");
const dvui = @import("dvui");
const DynamicTheme = @import("nalume_ui").dynamic_theme;
const D = @import("../model/desktop_components.zig");
const Waker = @import("waker.zig").Waker;
const Allocator = std.mem.Allocator;

pub const max_file_size: usize = 32 * 1024 * 1024;
pub const max_pixels: usize = 32_000_000;

pub const Image = struct {
    rgba: []u8,
    width: u32,
    height: u32,
    seed_color: u24 = DynamicTheme.default_seed,
    tile: ?struct { rgba: []u8, width: u32, height: u32 } = null,

    pub fn deinit(self: *Image) void {
        std.heap.smp_allocator.free(self.rgba);
        if (self.tile) |tile| std.heap.smp_allocator.free(tile.rgba);
        self.* = .{ .rgba = &.{}, .width = 0, .height = 0 };
    }
};

pub const Completion = struct {
    path: D.Path,
    image: ?Image = null,
    error_code: ?anyerror = null,

    pub fn deinit(self: *Completion) void {
        if (self.image) |*image| image.deinit();
        self.image = null;
    }
};

/// One owner thread; never race destroy(). io must support multiple threads and
/// outlive destroy(). gpa is used only by create/destroy on the owner thread.
/// submit/busy/takeCompletion never wait for storage, decoding, or a held mutex.
pub const Worker = struct {
    gpa: Allocator,
    io: std.Io,
    waker: Waker = .noop,
    task: ?std.Io.Future(void) = null,
    mutex: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
    stopping: bool = false,
    outstanding: bool = false,
    pending: ?D.Path = null,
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

    /// Copies the complete owned path value. Validation errors arrive in the
    /// completion; an accepted request keeps the slot until takeCompletion().
    pub fn submit(self: *Worker, path: D.Path) error{Busy}!void {
        if (!self.mutex.tryLock()) return error.Busy;
        defer self.mutex.unlock(self.io);
        if (self.outstanding or self.stopping) return error.Busy;
        self.pending = path;
        self.outstanding = true;
        self.wake.signal(self.io);
    }

    pub fn busy(self: *Worker) bool {
        if (!self.mutex.tryLock()) return true;
        defer self.mutex.unlock(self.io);
        return self.outstanding;
    }

    /// Transfers image ownership to the caller exactly once. The returned value
    /// is independent of the worker and must be deinit'ed, including on failure.
    pub fn takeCompletion(self: *Worker) ?Completion {
        if (!self.mutex.tryLock()) return null;
        defer self.mutex.unlock(self.io);
        const result = self.completion orelse return null;
        self.completion = null;
        self.outstanding = false;
        return result;
    }

    /// Only blocking owner operation. Finish accepted work, join the thread,
    /// and free any unconsumed image before destroying the worker.
    pub fn destroy(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.wake.signal(self.io);
        self.mutex.unlock(self.io);
        if (self.task) |*task| task.await(self.io);
        if (self.completion) |*completion| completion.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn workerMain(self: *Worker) void {
        const old_protect = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(old_protect);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            while (self.pending == null and !self.stopping)
                self.wake.waitUncancelable(self.io, &self.mutex);
            // Accepted work wins over immediate shutdown.
            const path = self.pending orelse return;
            self.pending = null;
            self.mutex.unlock(self.io);
            var result: Completion = .{ .path = path };
            if (loadImage(self.io, &path)) |image| result.image = image else |err| result.error_code = err;
            self.mutex.lockUncancelable(self.io);
            std.debug.assert(self.completion == null);
            self.completion = result;
            const active_waker = self.waker;
            self.mutex.unlock(self.io);
            active_waker.wake();
            self.mutex.lockUncancelable(self.io);
        }
    }
};

fn loadImage(io: std.Io, path: *const D.Path) !Image {
    try path.validate();
    if (path.len == 0 or !std.fs.path.isAbsolute(path.slice())) return error.InvalidWallpaperPath;
    const file = try std.Io.Dir.openFileAbsolute(io, path.slice(), .{ .allow_directory = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.UnsupportedWallpaperFile;
    if (stat.size > max_file_size) return error.WallpaperFileTooLarge;
    var reader = file.reader(io, &.{});
    // Also enforce the limit while reading, in case the file grows after stat.
    const bytes = reader.interface.allocRemaining(std.heap.smp_allocator, .limited(max_file_size)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.StreamTooLong => return error.WallpaperFileTooLarge,
        else => return err,
    };
    defer std.heap.smp_allocator.free(bytes);
    return decodeImage(bytes);
}

fn rgbaLength(width: c_int, height: c_int, pixel_limit: usize) !usize {
    if (width <= 0 or height <= 0) return error.InvalidWallpaperDimensions;
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    const pixels = std.math.mul(usize, w, h) catch return error.WallpaperImageTooLarge;
    if (pixels > pixel_limit) return error.WallpaperImageTooLarge;
    return std.math.mul(usize, pixels, 4) catch error.WallpaperImageTooLarge;
}

pub fn decodeRgba(bytes: []const u8, byte_limit: usize, pixel_limit: usize) !Image {
    if (bytes.len > byte_limit or bytes.len > std.math.maxInt(c_int)) return error.WallpaperFileTooLarge;
    if (bytes.len == 0) return error.InvalidWallpaperImage;
    const length: c_int = @intCast(bytes.len);
    var width: c_int = 0;
    var height: c_int = 0;
    var channels: c_int = 0;
    if (dvui.c.stbi_info_from_memory(bytes.ptr, length, &width, &height, &channels) == 0)
        return error.InvalidWallpaperImage;
    const size = try rgbaLength(width, height, pixel_limit);
    if (channels < 1 or channels > 4) return error.InvalidWallpaperImage;
    const expected_width = width;
    const expected_height = height;
    const data = dvui.c.stbi_load_from_memory(bytes.ptr, length, &width, &height, &channels, 4);
    if (data == null) return error.InvalidWallpaperImage;
    defer dvui.c.stbi_image_free(data);
    // Never trust different decode dimensions when constructing the output slice.
    const decoded_size = try rgbaLength(width, height, pixel_limit);
    if (width != expected_width or height != expected_height or decoded_size != size)
        return error.InvalidWallpaperDimensions;
    const rgba = try std.heap.smp_allocator.dupe(u8, data[0..size]);
    return .{ .rgba = rgba, .width = @intCast(width), .height = @intCast(height) };
}

fn decodeImage(bytes: []const u8) !Image {
    var image = try decodeRgba(bytes, max_file_size, max_pixels);
    errdefer image.deinit();
    const rgba = image.rgba;
    image.seed_color = DynamicTheme.extractSeedFromRgba(std.heap.smp_allocator, rgba, image.width, image.height) catch DynamicTheme.default_seed;
    // Repeat tiny source images into a bounded texture cell off the UI thread.
    // The cell contains whole copies, so 1px and small-pattern tiling retain
    // their exact pixel size without millions of native drawing commands.
    const w: usize = image.width;
    const h: usize = image.height;
    const tw = if (w < 128) ((127 / w) + 1) * w else w;
    const th = if (h < 128) ((127 / h) + 1) * h else h;
    if ((tw != w or th != h) and tw * th <= 4_000_000) {
        const tile = try std.heap.smp_allocator.alloc(u8, tw * th * 4);
        for (0..th) |y| for (0..tw) |x| {
            const offset = (y * tw + x) * 4;
            const src = ((y % h) * w + x % w) * 4;
            @memcpy(tile[offset..][0..4], rgba[src..][0..4]);
        };
        image.tile = .{ .rgba = tile, .width = @intCast(tw), .height = @intCast(th) };
    }
    return image;
}

// An embedded 1x1 RGBA PNG with pixel 31 62 93 ff; tests open only tmpDir fixtures.
const test_png = [_]u8{ 0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4, 0x89, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0x30, 0x4c, 0x9a, 0xfc, 0x1f, 0x00, 0x04, 0x14, 0x02, 0x26, 0xc9, 0xde, 0x9f, 0xc2, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82 };

fn fixturePath(tmp: *std.testing.TmpDir, name: []const u8) !D.Path {
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buffer);
    const joined = try std.fs.path.join(std.testing.allocator, &.{ buffer[0..n], name });
    defer std.testing.allocator.free(joined);
    return D.Path.init(joined);
}

fn submitEventually(worker: *Worker, path: D.Path) !void {
    for (0..100_000) |_| {
        worker.submit(path) catch {
            try std.Thread.yield();
            continue;
        };
        return;
    }
    return error.TestSubmitTimeout;
}

fn completionEventually(worker: *Worker) !Completion {
    for (0..100_000) |_| {
        if (worker.takeCompletion()) |completion| return completion;
        try std.Thread.yield();
    }
    return error.TestCompletionTimeout;
}

fn waitUntilCompleted(worker: *Worker) !void {
    for (0..100_000) |_| {
        if (worker.mutex.tryLock()) {
            const ready = worker.completion != null;
            worker.mutex.unlock(worker.io);
            if (ready) return;
        }
        try std.Thread.yield();
    }
    return error.TestCompletionTimeout;
}

test "desktop wallpaper PNG decode owns straight RGBA bytes" {
    var image = try decodeImage(&test_png);
    defer image.deinit();
    try std.testing.expectEqual(@as(u32, 1), image.width);
    try std.testing.expectEqual(@as(u32, 1), image.height);
    try std.testing.expectEqualSlices(u8, &.{ 0x31, 0x62, 0x93, 0xff }, image.rgba);
    try std.testing.expectEqual(@as(u32, 128), image.tile.?.width);
    try std.testing.expectEqual(@as(u32, 128), image.tile.?.height);
    try std.testing.expectEqual(@as(usize, 128 * 128 * 4), image.tile.?.rgba.len);
    try std.testing.expectEqualSlices(u8, image.rgba, image.tile.?.rgba[image.tile.?.rgba.len - 4 ..]);
    image.deinit();
    try std.testing.expectEqual(@as(usize, 0), image.rgba.len);
}

test "desktop wallpaper rejects invalid truncated and oversized image dimensions" {
    try std.testing.expectError(error.InvalidWallpaperImage, decodeImage("not an image"));
    try std.testing.expectError(error.InvalidWallpaperImage, decodeImage(""));
    try std.testing.expectError(error.InvalidWallpaperImage, decodeImage(test_png[0..33]));
    try std.testing.expectError(error.InvalidWallpaperDimensions, rgbaLength(0, 1, max_pixels));
    try std.testing.expectError(error.InvalidWallpaperDimensions, rgbaLength(1, -1, max_pixels));
    try std.testing.expectError(error.WallpaperImageTooLarge, rgbaLength(std.math.maxInt(c_int), std.math.maxInt(c_int), max_pixels));
    try std.testing.expectEqual(max_pixels * 4, try rgbaLength(8000, 4000, max_pixels));
    try std.testing.expectError(error.WallpaperImageTooLarge, rgbaLength(8000, 4001, max_pixels));
    var oversized = test_png;
    std.mem.writeInt(u32, oversized[16..20], 8192, .big);
    std.mem.writeInt(u32, oversized[20..24], 8192, .big);
    // STB reads IHDR without its CRC: the pixel cap must reject before decode.
    try std.testing.expectError(error.WallpaperImageTooLarge, decodeImage(&oversized));
}

test "desktop wallpaper file byte cap is inclusive and checked before decode" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "boundary.png", .data = &test_png });
    const file = try tmp.dir.openFile(io, "boundary.png", .{ .mode = .read_write });
    defer file.close(io);
    try file.setLength(io, max_file_size);
    const path = try fixturePath(&tmp, "boundary.png");
    var image = try loadImage(io, &path);
    defer image.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0x31, 0x62, 0x93, 0xff }, image.rgba);
    try file.setLength(io, max_file_size + 1);
    try std.testing.expectError(error.WallpaperFileTooLarge, loadImage(io, &path));
}

test "desktop wallpaper worker owns path retains slot and transfers image lifetime" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "wallpaper.png", .data = &test_png });
    var path = try fixturePath(&tmp, "wallpaper.png");
    const original = path;
    const worker = try Worker.create(std.testing.allocator, io);
    var alive = true;
    defer if (alive) worker.destroy();
    try submitEventually(worker, path);
    try path.set("changed after submit");
    try waitUntilCompleted(worker);
    try std.testing.expect(worker.busy());
    try std.testing.expectError(error.Busy, worker.submit(path));
    var completion = try completionEventually(worker);
    defer completion.deinit();
    try std.testing.expectEqualStrings(original.slice(), completion.path.slice());
    try std.testing.expect(completion.error_code == null);
    try std.testing.expect(completion.image != null);
    try std.testing.expect(worker.takeCompletion() == null);
    {
        worker.mutex.lockUncancelable(io);
        defer worker.mutex.unlock(io);
        try std.testing.expect(!worker.outstanding);
    }
    worker.destroy();
    alive = false;
    try std.testing.expectEqualSlices(u8, &.{ 0x31, 0x62, 0x93, 0xff }, completion.image.?.rgba);
    completion.deinit();
    try std.testing.expect(completion.image == null);
}

test "desktop wallpaper polling never waits for a contended mutex" {
    const worker = try Worker.create(std.testing.allocator, std.testing.io);
    defer worker.destroy();
    worker.mutex.lockUncancelable(std.testing.io);
    defer worker.mutex.unlock(std.testing.io);
    try std.testing.expect(worker.busy());
    try std.testing.expect(worker.takeCompletion() == null);
    try std.testing.expectError(error.Busy, worker.submit(.{}));
}

test "desktop wallpaper failed completion retains original path and permits reuse" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bad.png", .data = "bad image" });
    const worker = try Worker.create(std.testing.allocator, std.testing.io);
    defer worker.destroy();
    const path = try fixturePath(&tmp, "bad.png");
    try submitEventually(worker, path);
    var failed = try completionEventually(worker);
    defer failed.deinit();
    try std.testing.expectEqual(error.InvalidWallpaperImage, failed.error_code.?);
    try std.testing.expect(failed.image == null);
    try std.testing.expectEqualStrings(path.slice(), failed.path.slice());
    try submitEventually(worker, try D.Path.init("relative.png"));
    var invalid_path = try completionEventually(worker);
    defer invalid_path.deinit();
    try std.testing.expectEqual(error.InvalidWallpaperPath, invalid_path.error_code.?);
    var invalid_utf8: D.Path = .{ .len = 1 };
    invalid_utf8.bytes[0] = 0xff;
    try submitEventually(worker, invalid_utf8);
    var invalid = try completionEventually(worker);
    defer invalid.deinit();
    try std.testing.expectEqual(error.InvalidUtf8, invalid.error_code.?);
}

test "desktop wallpaper shutdown joins accepted work and frees unconsumed results" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "shutdown.png", .data = &test_png });
    const path = try fixturePath(&tmp, "shutdown.png");
    const idle = try Worker.create(std.testing.allocator, std.testing.io);
    idle.destroy();
    for (0..4) |_| {
        const worker = try Worker.create(std.testing.allocator, std.testing.io);
        var alive = true;
        defer if (alive) worker.destroy();
        try submitEventually(worker, path);
        worker.destroy();
        alive = false;
    }
    const completed = try Worker.create(std.testing.allocator, std.testing.io);
    errdefer completed.destroy();
    try submitEventually(completed, path);
    try waitUntilCompleted(completed);
    completed.destroy();
}
