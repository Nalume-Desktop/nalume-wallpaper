//! Owner-thread wallpaper playback; all catalog and image IO runs in workers.
const std = @import("std");
const D = @import("../model/desktop_components.zig");
const Wallpaper = @import("desktop_wallpaper.zig");
const Catalog = @import("wallpaper_playlist.zig");
const Timeline = @import("wallpaper_transition_state.zig");
const Waker = @import("waker.zig").Waker;
const Self = @This();
const rescan_interval_ms: u64 = 30_000;

pub const ScreenSize = struct { w: f32 = 1920, h: f32 = 1080 };

gpa: std.mem.Allocator,
worker: *Wallpaper.Worker,
scan_worker: ?*Catalog.Worker = null,
playlist: ?Catalog.Playlist = null,
config: D.Wallpaper = .{},
image: ?Wallpaper.Image = null,
retired_image: ?Wallpaper.Image = null,
discarded_image: ?Wallpaper.Image = null,
image_exposed: bool = false,
seed_dirty: bool = false,
visible_config: D.Wallpaper = .{},
retired_config: D.Wallpaper = .{},
animation: Timeline = .{},
transition_pending: bool = false,
capture_pending: bool = false,
backwards: bool = false,
demo_transition: bool = false,
demo_from_zoom: f32 = 1,
demo_to_zoom: f32 = 1.08,
effect_override: ?D.Effects.Config = null,
reduced_motion: bool = false,
/// Last successfully displayed image, independent of the configured folder.
path: D.Path = .{},
requested: D.Path = .{},
effective_path: D.Path = .{},
error_message: ?[]const u8 = null,
screen_size: ScreenSize = .{},
source_valid: bool = true,
source_generation: u64 = 1,
decode_identity: u64 = 1,
submitted_identity: u64 = 0,
scan_generation: ?u64 = null,
scan_source_generation: u64 = 0,
scan_needed: bool = false,
rescan_deadline_ms: ?u64 = null,
slide_deadline_ms: ?u64 = null,
remaining_ms: ?u64 = null,
last_now_ms: u64 = 0,
failed: [Catalog.max_images]bool = @splat(false),
catalog_failed: bool = false,

pub fn create(gpa: std.mem.Allocator, io: std.Io, config: D.Wallpaper) !*Self {
    try config.validate();
    var initial = config;
    try seedConfig(io, &initial);
    // Login resume policy belongs to the settings owner, not preview creation.
    const self = try gpa.create(Self);
    errdefer gpa.destroy(self);
    const worker = try Wallpaper.Worker.create(gpa, io);
    errdefer worker.destroy();
    const scan_worker = try Catalog.Worker.create(gpa, io);
    self.* = .{ .gpa = gpa, .worker = worker, .scan_worker = scan_worker, .config = initial };
    const startup_stamp = std.Io.Clock.boot.now(io);
    self.animation = Timeline.init(std.hash.Wyhash.hash(initial.seed, std.mem.asBytes(&startup_stamp.nanoseconds)));
    self.configureSource();
    self.request();
    return self;
}

pub fn destroy(self: *Self) void {
    if (self.scan_worker) |worker| worker.destroy();
    self.worker.destroy();
    if (self.playlist) |*playlist| playlist.deinit();
    if (self.image) |*image| image.deinit();
    if (self.retired_image) |*image| image.deinit();
    if (self.discarded_image) |*image| image.deinit();
    self.gpa.destroy(self);
}

pub fn setWaker(self: *Self, waker: Waker) void {
    self.worker.setWaker(waker);
    if (self.scan_worker) |worker| worker.setWaker(waker);
}

/// Worker activity and Busy retries only. Waiting timers belong to nextDeadlineMs.
pub fn hasWork(self: *Self) bool {
    return self.scan_needed or self.decodeNeeded() or self.worker.busy() or
        (if (self.scan_worker) |worker| worker.hasWork() else false);
}

/// Returns the extracted seed color once whenever a newly decoded wallpaper becomes active.
pub fn takeSeedColor(self: *Self) ?u24 {
    if (!self.seed_dirty) return null;
    self.seed_dirty = false;
    const img = self.image orelse return null;
    return img.seed_color;
}

pub fn update(self: *Self, config: D.Wallpaper) bool {
    return self.changeConfig(config, false);
}

/// A successful settings receipt restores the image shown by its preview.
pub fn apply(self: *Self, config: D.Wallpaper) bool {
    return self.changeConfig(config, true);
}

fn changeConfig(self: *Self, config: D.Wallpaper, restore_selection: bool) bool {
    const old = self.config;
    const source_changed = old.kind != config.kind or old.recursive != config.recursive or
        old.order != config.order or !samePath(old.path, config.path) or
        (config.seed != 0 and old.seed != config.seed) or
        (restore_selection and config.current.len != 0 and !samePath(old.current, config.current));
    var fresh = config;
    if (!source_changed) {
        fresh.current = old.current;
        if (fresh.seed == 0) fresh.seed = old.seed;
    }
    const changed = !configEqual(old, fresh);
    self.config = fresh;
    fresh.validate() catch {
        self.invalidateSource();
        self.source_valid = false;
        self.error_message = "壁纸路径或轮播间隔无效。";
        return changed;
    };
    if (source_changed or !self.source_valid) {
        self.invalidateSource();
        self.source_valid = true;
        seedConfig(self.worker.io, &self.config) catch {
            self.source_valid = false;
            self.error_message = "无法初始化壁纸随机顺序。";
            return true;
        };
        self.configureSource();
    } else if (old.interval_seconds != fresh.interval_seconds) {
        self.restartTimer(self.last_now_ms);
    } else if (old.paused != fresh.paused or old.rotate != fresh.rotate) {
        self.syncTimer(self.last_now_ms);
    }
    if (fresh.path.len == 0 and old.path.len != 0) {
        if (self.stashCurrent()) {
            self.path = .{};
            self.demo_transition = false;
            self.requestTransition();
        }
    }
    if (fresh.effects.mode == .none) {
        self.animation.stop();
        self.transition_pending = false;
        self.effect_override = null;
    }
    self.request();
    return changed;
}

fn seedConfig(io: std.Io, config: *D.Wallpaper) !void {
    if (config.kind != .folder or config.path.len == 0 or config.seed != 0) return;
    var bytes: [8]u8 = undefined;
    try std.Io.randomSecure(io, &bytes);
    config.seed = std.mem.readInt(u64, &bytes, .little);
    if (config.seed == 0) config.seed = 1;
}

fn samePath(a: D.Path, b: D.Path) bool {
    return std.mem.eql(u8, a.slice(), b.slice());
}

fn configEqual(a: D.Wallpaper, b: D.Wallpaper) bool {
    return a.kind == b.kind and a.fitting == b.fitting and a.recursive == b.recursive and
        a.rotate == b.rotate and a.interval_seconds == b.interval_seconds and a.order == b.order and
        a.@"resume" == b.@"resume" and a.paused == b.paused and a.seed == b.seed and
        samePath(a.path, b.path) and samePath(a.current, b.current) and a.effects.eql(b.effects);
}

fn invalidateSource(self: *Self) void {
    self.source_generation +%= 1;
    self.decode_identity +%= 1;
    self.effective_path = .{};
    self.scan_generation = null;
    self.scan_needed = false;
    self.rescan_deadline_ms = null;
    self.slide_deadline_ms = null;
    self.remaining_ms = null;
    if (self.playlist) |*playlist| playlist.deinit();
    self.playlist = null;
    self.failed = @splat(false);
}

fn configureSource(self: *Self) void {
    self.error_message = null;
    self.catalog_failed = false;
    if (self.config.path.len == 0) return;
    switch (self.config.kind) {
        .image => self.select(self.config.path),
        .folder => self.scan_needed = true,
    }
}

fn select(self: *Self, path: D.Path) void {
    if (!samePath(self.effective_path, path)) {
        self.decode_identity +%= 1;
        self.effective_path = path;
    }
    self.config.current = path;
    self.error_message = null;
}

fn decodeNeeded(self: *Self) bool {
    return self.source_valid and self.config.path.len != 0 and self.effective_path.len != 0 and
        (self.submitted_identity != self.decode_identity or !samePath(self.requested, self.effective_path));
}

fn request(self: *Self) void {
    if (!self.decodeNeeded()) return;
    // An already displayed image is reusable without another decode, including
    // a one-image catalog and stepping back after a failed decode.
    if (self.image != null and samePath(self.path, self.effective_path)) {
        // Do not relabel an outstanding old request; its completion must be drained.
        if (self.worker.busy()) return;
        self.requested = self.effective_path;
        self.submitted_identity = self.decode_identity;
        return;
    }
    self.worker.submit(self.effective_path) catch return;
    self.requested = self.effective_path;
    self.submitted_identity = self.decode_identity;
}

fn requestScan(self: *Self, now_ms: u64) void {
    if (!self.scan_needed) return;
    const worker = self.scan_worker orelse return;
    const generation = worker.submit(self.config.path, self.config.recursive) catch |err| {
        if (err != error.Busy) {
            self.scan_needed = false;
            self.rescan_deadline_ms = now_ms +| rescan_interval_ms;
            self.error_message = "无法扫描壁纸文件夹。";
            self.catalog_failed = true;
        }
        return;
    };
    self.scan_generation = generation;
    self.scan_source_generation = self.source_generation;
    self.scan_needed = false;
    self.rescan_deadline_ms = now_ms +| rescan_interval_ms;
}

fn acceptScan(self: *Self, completion: *const Catalog.Completion, now_ms: u64) bool {
    if (!self.source_valid or self.config.kind != .folder or self.scan_generation != completion.generation or
        self.scan_source_generation != self.source_generation or completion.recursive != self.config.recursive or
        !samePath(completion.path, self.config.path)) return false;
    self.scan_generation = null;
    self.rescan_deadline_ms = now_ms +| rescan_interval_ms;
    if (completion.err != null) {
        self.error_message = "壁纸文件夹无法读取；保留当前壁纸。";
        self.catalog_failed = true;
        return true;
    }
    if (self.playlist) |*playlist| {
        var unchanged = playlist.len() == completion.paths.len;
        if (unchanged) for (playlist.paths, completion.paths) |a, b| {
            if (!samePath(a, b)) {
                unchanged = false;
                break;
            }
        };
        if (unchanged) {
            if (!self.catalog_failed) return false;
            self.catalog_failed = false;
            self.error_message = if (completion.paths.len == 0) "文件夹中没有可用图片；保留当前壁纸。" else null;
            return true;
        }
    }
    if (self.playlist == null) self.playlist = Catalog.Playlist.init(self.gpa);
    self.playlist.?.reset(completion.paths, self.config.order, self.config.seed, self.config.current) catch {
        self.error_message = "无法更新壁纸列表；保留当前壁纸。";
        self.catalog_failed = true;
        return true;
    };
    self.failed = @splat(false);
    self.catalog_failed = false;
    self.error_message = if (completion.paths.len == 0) "文件夹中没有可用图片；保留当前壁纸。" else null;
    if (self.playlist.?.current()) |path| self.select(path) else {
        // Keep displayed pixels, but reject any decode no longer in the catalog.
        self.effective_path = .{};
        self.decode_identity +%= 1;
    }
    self.restartTimer(now_ms);
    return true;
}

fn accept(self: *Self, completion: *Wallpaper.Completion) bool {
    if (!self.source_valid or self.config.path.len == 0 or self.submitted_identity != self.decode_identity or
        !samePath(self.effective_path, completion.path)) return false;
    self.catalog_failed = false;
    if (completion.error_code != null) {
        self.effect_override = null;
        self.error_message = "图片壁纸无法读取或格式无效，请选择其它图片。";
        if (self.config.kind == .folder) {
            if (self.index()) |i| self.failed[i] = true;
            // Recovery replaces an unreadable selection even when rotation is off
            // or paused. Each failed catalog entry is tried at most once; poll
            // submits the replacement after draining this completion.
            _ = self.step(self.last_now_ms, self.backwards);
        }
    } else if (completion.image) |image| {
        if (!self.stashCurrent()) {
            self.error_message = "正在等待上一帧绘制，请稍后重试。";
            self.effect_override = null;
            return true;
        }
        self.image = image;
        self.seed_dirty = true;
        self.path = completion.path;
        self.config.current = completion.path;
        completion.image = null;
        self.capture_pending = self.capture_pending or self.demo_transition;
        self.demo_transition = false;
        self.requestTransition();
        self.error_message = null;
    }
    return true;
}

pub fn poll(self: *Self, now_ms: u64) bool {
    self.last_now_ms = now_ms;
    var changed = false;
    if (self.scan_worker) |worker| if (worker.takeCompletion()) |value| {
        var completion = value;
        defer completion.deinit(self.gpa);
        changed = self.acceptScan(&completion, now_ms) or changed;
    };
    if (self.worker.takeCompletion()) |value| {
        var completion = value;
        defer completion.deinit();
        changed = self.accept(&completion) or changed;
    }
    if (self.source_valid and self.config.kind == .folder and self.config.path.len != 0) {
        if (self.rescan_deadline_ms) |deadline| if (now_ms >= deadline and self.scan_generation == null) {
            self.scan_needed = true;
        };
        self.requestScan(now_ms);
        self.syncTimer(now_ms);
        if (self.slide_deadline_ms) |deadline| if (now_ms >= deadline) {
            changed = self.step(now_ms, false) or changed;
        };
    }
    self.request();
    changed = self.animation.pulse(now_ms) or changed;
    return changed;
}

pub fn nextDeadlineMs(self: *const Self) ?u64 {
    const scan = if (self.scan_generation == null and !self.scan_needed) self.rescan_deadline_ms else null;
    const slide = self.slide_deadline_ms;
    const playback = if (scan) |a| (if (slide) |b| @min(a, b) else a) else slide;
    const animation = self.animation.nextDeadlineMs();
    return if (animation) |a| (if (playback) |b| @min(a, b) else a) else playback;
}

pub fn count(self: *const Self) usize {
    return if (self.playlist) |*playlist| playlist.len() else 0;
}

pub fn index(self: *const Self) ?usize {
    return if (self.playlist) |*playlist| if (playlist.len() != 0) playlist.index() else null else null;
}

pub fn scanning(self: *const Self) bool {
    return self.scan_needed or self.scan_generation != null;
}

fn playableCount(self: *const Self) usize {
    var result: usize = 0;
    for (self.failed[0..self.count()]) |failed| if (!failed) {
        result += 1;
    };
    return result;
}

fn intervalMs(self: *const Self) u64 {
    return @as(u64, @max(1, self.config.interval_seconds)) * 1000;
}

fn syncTimer(self: *Self, now_ms: u64) void {
    if (self.config.kind != .folder or self.playableCount() <= 1) {
        self.slide_deadline_ms = null;
        self.remaining_ms = null;
    } else if (self.config.paused or !self.config.rotate) {
        if (self.slide_deadline_ms) |deadline| self.remaining_ms = deadline -| now_ms;
        self.slide_deadline_ms = null;
    } else if (self.slide_deadline_ms == null) {
        self.slide_deadline_ms = now_ms +| (self.remaining_ms orelse self.intervalMs());
        self.remaining_ms = null;
    }
}

fn restartTimer(self: *Self, now_ms: u64) void {
    self.slide_deadline_ms = null;
    self.remaining_ms = self.intervalMs();
    self.syncTimer(now_ms);
}

pub fn remainingSeconds(self: *const Self, now_ms: u64) ?u32 {
    const remaining = if (self.slide_deadline_ms) |deadline| deadline -| now_ms else self.remaining_ms orelse return null;
    return @intCast(@min(std.math.maxInt(u32), remaining / 1000 + @intFromBool(remaining % 1000 != 0)));
}

pub fn previous(self: *Self, now_ms: u64) bool {
    const changed = self.step(now_ms, true);
    self.request();
    return changed;
}

pub fn next(self: *Self, now_ms: u64) bool {
    const changed = self.step(now_ms, false);
    self.request();
    return changed;
}

fn step(self: *Self, now_ms: u64, backwards: bool) bool {
    self.backwards = backwards;
    self.last_now_ms = now_ms;
    if (self.config.kind != .folder or !self.source_valid) return false;
    const playlist = if (self.playlist) |*value| value else return false;
    const before = self.effective_path;
    // A shuffled cycle boundary can revisit entries before covering the catalog.
    // Search at most two cycles, so even the last playable image is reachable.
    // Failure recovery selects here; poll submits later without recursive decoding.
    for (0..playlist.len() * 2) |_| {
        const candidate = if (backwards) blk: {
            if (playlist.order == .sequential and playlist.cycle == 0 and playlist.position == 0) {
                for (1..playlist.len()) |_| _ = playlist.next();
                break :blk playlist.current();
            }
            break :blk playlist.previous();
        } else playlist.next();
        const path = candidate orelse break;
        if (self.failed[playlist.index()]) continue;
        self.select(path);
        break;
    }
    self.restartTimer(now_ms);
    return !samePath(before, self.effective_path);
}

pub fn togglePause(self: *Self, now_ms: u64) bool {
    self.last_now_ms = now_ms;
    if (self.config.kind != .folder) return false;
    self.config.paused = !self.config.paused;
    self.syncTimer(now_ms);
    return true;
}

/// At most one image exposed since the last frame needs a second retirement slot.
/// Superseded images which never reached a frame can be freed immediately.
fn stashCurrent(self: *Self) bool {
    if (self.image) |old| {
        if (self.retired_image == null) {
            self.retired_image = old;
            self.retired_config = self.visible_config;
        } else if (!self.image_exposed) {
            var unseen = old;
            unseen.deinit();
        } else if (self.discarded_image == null) {
            self.discarded_image = old;
        } else return false;
        self.image = null;
        self.image_exposed = false;
    }
    return true;
}

fn requestTransition(self: *Self) void {
    self.capture_pending = self.capture_pending or self.animation.active != null;
    self.transition_pending = true;
}

pub fn setReducedMotion(self: *Self, enabled: bool) bool {
    self.reduced_motion = enabled;
    if (!enabled) return false;
    const changed = self.animation.active != null or self.transition_pending;
    self.animation.stop();
    self.transition_pending = false;
    self.capture_pending = false;
    self.effect_override = null;
    self.demo_transition = false;
    return changed;
}

pub fn effectPreviewing(self: *const Self) bool {
    return self.effect_override != null or self.transition_pending or self.animation.active != null;
}

pub fn cancelEffectPreview(self: *Self) void {
    self.animation.stop();
    self.effect_override = null;
    self.transition_pending = false;
    self.capture_pending = false;
    self.demo_transition = false;
}

/// This runtime belongs to the settings surface, so its private step cannot
/// advance the real desktop playlist. A singleton uses a local crop demonstration.
pub fn previewEffect(self: *Self, kind: D.Effects.Kind, duration_ms: u32, now_ms: u64) bool {
    if (self.reduced_motion or self.displayedImage() == null) return false;
    self.last_now_ms = now_ms;
    self.effect_override = .{ .mode = .fixed, .pool = @as(u16, 1) << @backingInt(kind), .fixed = kind, .duration_ms = duration_ms };
    if (self.config.kind == .folder and self.count() > 1 and self.next(now_ms)) return true;
    self.capture_pending = self.capture_pending or self.demo_transition;
    self.demo_from_zoom = if (self.demo_transition) self.demo_to_zoom else 1;
    self.demo_to_zoom = if (self.demo_from_zoom > 1.01) 1 else 1.08;
    self.demo_transition = true;
    self.requestTransition();
    return true;
}

pub fn startPendingTransition(self: *Self) void {
    const effects = self.effect_override orelse self.config.effects;
    const started = self.animation.start(effects, self.last_now_ms, self.backwards, self.reduced_motion);
    std.log.debug("wallpaper transition start: mode={s}, duration={d}ms, active={any}, reduced_motion={any}", .{ @tagName(effects.mode), effects.duration_ms, started, self.reduced_motion });
    self.effect_override = null;
    self.transition_pending = false;
    self.capture_pending = false;
}

pub fn paintingConfig(self: *const Self) D.Wallpaper {
    if (self.image != null and !samePath(self.path, self.effective_path)) return self.visible_config;
    return self.config;
}

pub fn displayedImage(self: *const Self) ?*const Wallpaper.Image {
    if (!self.source_valid or self.config.path.len == 0) return null;
    return if (self.image) |*image| image else null;
}

const FrameHarness = struct {
    const dvui = @import("dvui");
    const View = @import("../ui/wallpaper_view.zig");
    var active: *Self = undefined;
    var view: View = .{};
    fn frame() !dvui.App.Result {
        view.render(active, 400, 300);
        return .ok;
    }
};

fn imageCompletion(path: []const u8, color: u8) !Wallpaper.Completion {
    const rgba = try std.heap.smp_allocator.alloc(u8, 4);
    @memset(rgba, color);
    rgba[3] = 255;
    return .{ .path = try D.Path.init(path), .image = .{ .rgba = rgba, .width = 1, .height = 1 } };
}

test "UI wallpaper owns displayed image bytes until its own surface retires their textures" {
    var controller: Self = .{ .gpa = std.testing.allocator, .worker = undefined, .config = .{ .kind = .image, .path = try D.Path.init("/a.png"), .effects = .{ .mode = .none } }, .effective_path = try D.Path.init("/a.png"), .submitted_identity = 1 };
    defer {
        if (controller.image) |*image| image.deinit();
        if (controller.retired_image) |*image| image.deinit();
    }
    FrameHarness.active = &controller;
    const dvui = @import("dvui");
    var window = try dvui.testing.init(.{});
    defer window.deinit();
    var first = try imageCompletion("/a.png", 10);
    defer first.deinit();
    const first_bytes = first.image.?.rgba.ptr;
    try std.testing.expect(controller.accept(&first));
    try std.testing.expect(first.image == null);
    try dvui.testing.settle(FrameHarness.frame);
    controller.config.path = try D.Path.init("/b.png");
    controller.select(controller.config.path);
    controller.submitted_identity = controller.decode_identity;
    var stale = try imageCompletion("/a.png", 20);
    defer stale.deinit();
    try std.testing.expect(!controller.accept(&stale));
    try std.testing.expect(stale.image != null);
    try std.testing.expectEqual(first_bytes, controller.image.?.rgba.ptr);
    var second = try imageCompletion("/b.png", 30);
    defer second.deinit();
    try std.testing.expect(controller.accept(&second));
    try std.testing.expectEqual(first_bytes, controller.retired_image.?.rgba.ptr);
    controller.config.path = try D.Path.init("/c.png");
    controller.select(controller.config.path);
    controller.submitted_identity = controller.decode_identity;
    var third = try imageCompletion("/c.png", 40);
    defer third.deinit();
    try std.testing.expect(controller.accept(&third));
    try std.testing.expectEqual(first_bytes, controller.retired_image.?.rgba.ptr);
    try std.testing.expectEqual(@as(u8, 40), controller.image.?.rgba[0]);
    try dvui.testing.settle(FrameHarness.frame);
    try std.testing.expect(controller.retired_image == null);
    try std.testing.expectEqual(@as(u8, 40), controller.image.?.rgba[0]);
    controller.config.path = .{};
    var late = try imageCompletion("/c.png", 50);
    defer late.deinit();
    try std.testing.expect(!controller.accept(&late));
    try std.testing.expect(late.image != null);
    try dvui.testing.settle(FrameHarness.frame);
}

test "UI wallpaper without a source does not request decoding" {
    var worker: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    var scanner: Catalog.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    var controller: Self = .{ .gpa = std.testing.allocator, .worker = &worker, .scan_worker = &scanner };
    const transparent: D.Wallpaper = .{ .fitting = .fit };
    try std.testing.expect(controller.update(transparent));
    try std.testing.expect(!controller.update(transparent));
    _ = controller.poll(0);
    try std.testing.expectEqual(@as(usize, 0), controller.requested.len);
    try std.testing.expect(controller.error_message == null);
    try std.testing.expect(!controller.hasWork());
}

fn testFolder(worker: *Wallpaper.Worker) !Self {
    return .{
        .gpa = std.testing.allocator,
        .worker = worker,
        .config = .{ .kind = .folder, .path = try D.Path.init("/photos"), .order = .sequential, .interval_seconds = 10, .seed = 42 },
    };
}

fn testScan(self: *Self, paths: []D.Path, now_ms: u64) bool {
    self.scan_generation = 7;
    self.scan_source_generation = self.source_generation;
    const completion: Catalog.Completion = .{ .generation = 7, .path = self.config.path, .recursive = self.config.recursive, .paths = paths };
    return self.acceptScan(&completion, now_ms);
}

fn deinitTest(self: *Self) void {
    if (self.playlist) |*playlist| playlist.deinit();
    if (self.image) |*image| image.deinit();
    if (self.retired_image) |*image| image.deinit();
}

test "UI wallpaper pause retains remainder resume continues and manual steps restart interval" {
    var worker: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    var controller = try testFolder(&worker);
    defer deinitTest(&controller);
    var paths = [_]D.Path{ try D.Path.init("/photos/a.png"), try D.Path.init("/photos/b.png"), try D.Path.init("/photos/c.png") };
    try std.testing.expect(testScan(&controller, &paths, 1000));
    try std.testing.expectEqual(@as(?u64, 11_000), controller.nextDeadlineMs());
    try std.testing.expectEqual(@as(?u32, 7), controller.remainingSeconds(4500));
    try std.testing.expect(controller.togglePause(4500));
    try std.testing.expectEqual(@as(?u64, 31_000), controller.nextDeadlineMs());
    try std.testing.expectEqual(@as(?u32, 7), controller.remainingSeconds(20_000));
    try std.testing.expect(controller.togglePause(20_000));
    try std.testing.expectEqual(@as(?u64, 26_500), controller.nextDeadlineMs());
    try std.testing.expect(controller.next(21_000));
    try std.testing.expectEqual(@as(?u32, 10), controller.remainingSeconds(21_000));
    try std.testing.expectEqual(@as(?u64, 31_000), controller.slide_deadline_ms);
    try std.testing.expect(controller.togglePause(22_000));
    try std.testing.expect(controller.previous(23_000));
    try std.testing.expectEqual(@as(?u32, 10), controller.remainingSeconds(30_000));
    try std.testing.expectEqualStrings("/photos/a.png", controller.config.current.slice());
}

test "UI wallpaper unchanged catalogs preserve slide deadlines and waiting timers are not work" {
    var worker: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    var controller = try testFolder(&worker);
    defer deinitTest(&controller);
    var paths = [_]D.Path{ try D.Path.init("/photos/a.png"), try D.Path.init("/photos/b.png") };
    try std.testing.expect(testScan(&controller, &paths, 1000));
    // Treat the initial decode as completed; no threads or wall-clock sleeps.
    controller.submitted_identity = controller.decode_identity;
    controller.requested = controller.effective_path;
    try std.testing.expect(!controller.hasWork());
    try std.testing.expect(!testScan(&controller, &paths, 8000));
    try std.testing.expectEqual(@as(?u64, 11_000), controller.slide_deadline_ms);
    try std.testing.expectEqual(@as(?u64, 38_000), controller.rescan_deadline_ms);
    try std.testing.expect(!controller.poll(10_999));
    try std.testing.expect(controller.poll(11_000));
    try std.testing.expectEqualStrings("/photos/b.png", controller.config.current.slice());
    try std.testing.expectEqual(@as(?u64, 21_000), controller.nextDeadlineMs());
    try std.testing.expectEqual(@as(usize, 2), controller.count());
    try std.testing.expectEqual(@as(?usize, 1), controller.index());
}

test "UI wallpaper auto off still allows manual sequential next and previous wrap" {
    var worker: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    var controller = try testFolder(&worker);
    defer deinitTest(&controller);
    controller.config.rotate = false;
    var paths = [_]D.Path{ try D.Path.init("/photos/a.png"), try D.Path.init("/photos/b.png"), try D.Path.init("/photos/c.png") };
    try std.testing.expect(testScan(&controller, &paths, 0));
    try std.testing.expectEqual(@as(?u64, null), controller.slide_deadline_ms);
    try std.testing.expect(controller.previous(100));
    try std.testing.expectEqualStrings("/photos/c.png", controller.config.current.slice());
    try std.testing.expect(controller.next(200));
    try std.testing.expectEqualStrings("/photos/a.png", controller.config.current.slice());
    try std.testing.expect(controller.next(300));
    try std.testing.expectEqualStrings("/photos/b.png", controller.config.current.slice());
    try std.testing.expectEqual(@as(?u64, null), controller.slide_deadline_ms);
    try std.testing.expectEqual(@as(?u64, 30_000), controller.nextDeadlineMs());
}

test "UI wallpaper single image has no slide deadline or repeated decode" {
    var worker: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    var controller = try testFolder(&worker);
    defer deinitTest(&controller);
    var paths = [_]D.Path{try D.Path.init("/photos/a.png")};
    try std.testing.expect(testScan(&controller, &paths, 0));
    controller.request();
    worker.pending = null;
    worker.outstanding = false;
    var first = try imageCompletion("/photos/a.png", 20);
    defer first.deinit();
    try std.testing.expect(controller.accept(&first));
    try std.testing.expect(!controller.next(1000));
    try std.testing.expect(!controller.previous(2000));
    try std.testing.expect(!controller.poll(20_000));
    try std.testing.expect(!worker.busy());
    try std.testing.expect(!controller.hasWork());
    try std.testing.expect(controller.remainingSeconds(20_000) == null);
    try std.testing.expectEqual(@as(?u64, 30_000), controller.nextDeadlineMs());
    try std.testing.expectEqualStrings("/photos", controller.config.path.slice());
    try std.testing.expectEqualStrings("/photos/a.png", controller.path.slice());
}

test "UI wallpaper stale scans reject generation path recursive and source identity" {
    var worker: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    var controller = try testFolder(&worker);
    defer deinitTest(&controller);
    var paths = [_]D.Path{try D.Path.init("/photos/a.png")};
    controller.scan_generation = 9;
    controller.scan_source_generation = controller.source_generation;
    var completion: Catalog.Completion = .{ .generation = 8, .path = controller.config.path, .recursive = false, .paths = &paths };
    try std.testing.expect(!controller.acceptScan(&completion, 0));
    completion.generation = 9;
    completion.path = try D.Path.init("/other");
    try std.testing.expect(!controller.acceptScan(&completion, 0));
    completion.path = controller.config.path;
    completion.recursive = true;
    try std.testing.expect(!controller.acceptScan(&completion, 0));
    completion.recursive = false;
    controller.source_generation += 1;
    try std.testing.expect(!controller.acceptScan(&completion, 0));
    controller.scan_source_generation = controller.source_generation;
    try std.testing.expect(controller.acceptScan(&completion, 100));
    try std.testing.expectEqual(@as(usize, 1), controller.count());
    var fresh = controller.config;
    fresh.order = .random;
    try std.testing.expect(controller.update(fresh));
    try std.testing.expect(!controller.acceptScan(&completion, 200));
    try std.testing.expect(controller.scanning());
}

test "UI wallpaper stale same-path decode rejects A to B to A and retries Busy" {
    var worker: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    var controller = try testFolder(&worker);
    defer deinitTest(&controller);
    controller.select(try D.Path.init("/photos/a.png"));
    controller.request();
    const submitted = controller.submitted_identity;
    controller.select(try D.Path.init("/photos/b.png"));
    controller.select(try D.Path.init("/photos/a.png"));
    controller.request();
    try std.testing.expectEqual(submitted, controller.submitted_identity);
    var stale = try imageCompletion("/photos/a.png", 50);
    defer stale.deinit();
    try std.testing.expect(!controller.accept(&stale));
    try std.testing.expect(stale.image != null);
    worker.pending = null;
    worker.outstanding = false;
    controller.request();
    try std.testing.expectEqual(controller.decode_identity, controller.submitted_identity);
    var fresh = try imageCompletion("/photos/a.png", 60);
    defer fresh.deinit();
    try std.testing.expect(controller.accept(&fresh));
    try std.testing.expectEqual(@as(u8, 60), controller.image.?.rgba[0]);
}

test "UI wallpaper failed or empty scans retain displayed pixels and failures select a replacement" {
    var worker: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    var controller = try testFolder(&worker);
    defer deinitTest(&controller);
    var paths = [_]D.Path{ try D.Path.init("/photos/a.png"), try D.Path.init("/photos/b.png"), try D.Path.init("/photos/c.png") };
    try std.testing.expect(testScan(&controller, &paths, 0));
    controller.submitted_identity = controller.decode_identity;
    var first = try imageCompletion("/photos/a.png", 70);
    defer first.deinit();
    try std.testing.expect(controller.accept(&first));
    try std.testing.expect(controller.next(1000));
    worker.pending = null;
    worker.outstanding = false;
    var failure: Wallpaper.Completion = .{ .path = try D.Path.init("/photos/b.png"), .error_code = error.FileNotFound };
    try std.testing.expect(controller.accept(&failure));
    try std.testing.expect(controller.hasWork());
    try std.testing.expectEqualStrings("/photos/a.png", controller.path.slice());
    try std.testing.expectEqualStrings("/photos/c.png", controller.config.current.slice());
    try std.testing.expect(controller.previous(3000));
    try std.testing.expectEqualStrings("/photos/a.png", controller.config.current.slice());
    controller.scan_generation = 10;
    controller.scan_source_generation = controller.source_generation;
    const scan_error: Catalog.Completion = .{ .generation = 10, .path = controller.config.path, .recursive = false, .err = error.FileNotFound };
    const deadline = controller.slide_deadline_ms;
    try std.testing.expect(controller.acceptScan(&scan_error, 4000));
    try std.testing.expectEqual(deadline, controller.slide_deadline_ms);
    try std.testing.expectEqual(@as(usize, 3), controller.count());
    try std.testing.expect(testScan(&controller, &paths, 4500));
    try std.testing.expect(controller.error_message == null);
    try std.testing.expectEqual(deadline, controller.slide_deadline_ms);
    try std.testing.expect(testScan(&controller, &.{}, 5000));
    try std.testing.expectEqual(@as(usize, 0), controller.count());
    try std.testing.expectEqualStrings("/photos/a.png", controller.path.slice());
    try std.testing.expect(controller.displayedImage() != null);
    try std.testing.expect(controller.slide_deadline_ms == null);
}

test "UI wallpaper settings updates retain live snapshot and empty drafts never submit" {
    var worker: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    var controller = try testFolder(&worker);
    defer deinitTest(&controller);
    var paths = [_]D.Path{ try D.Path.init("/photos/a.png"), try D.Path.init("/photos/b.png") };
    try std.testing.expect(testScan(&controller, &paths, 1000));
    try std.testing.expect(controller.next(2000));
    var draft = controller.config;
    draft.current = .{};
    draft.seed = 0;
    draft.fitting = .center;
    const deadline = controller.slide_deadline_ms;
    try std.testing.expect(controller.update(draft));
    try std.testing.expectEqual(@as(u64, 42), controller.config.seed);
    try std.testing.expectEqualStrings("/photos/b.png", controller.config.current.slice());
    try std.testing.expectEqual(deadline, controller.slide_deadline_ms);
    try std.testing.expect(controller.update(.{ .kind = .folder }));
    worker.pending = null;
    worker.outstanding = false;
    _ = controller.poll(5000);
    try std.testing.expect(!controller.hasWork());
    try std.testing.expect(controller.nextDeadlineMs() == null);
    try std.testing.expect(controller.displayedImage() == null);
    try (D.Wallpaper{ .kind = .image }).validate();
    try std.testing.expectError(error.InvalidWallpaperPath, (D.Wallpaper{ .kind = .folder, .path = try D.Path.init("relative") }).validate());
    try std.testing.expectError(error.InvalidWallpaperInterval, (D.Wallpaper{ .kind = .image, .interval_seconds = 0 }).validate());
}

const PreviewHarness = struct {
    const dvui = @import("dvui");
    const View = @import("../ui/wallpaper_view.zig");
    var active: *Self = undefined;
    var view: View = .{};
    fn frame() !dvui.App.Result {
        view.renderInto(active, .{ .r = .{ .x = 10, .y = 20, .w = 200, .h = 100 }, .s = 1 }, .{ .w = 1920, .h = 1080 });
        return .ok;
    }
};

test "UI wallpaper preview retires only its own surface image cache" {
    var desktop: Self = .{ .gpa = std.testing.allocator, .worker = undefined, .config = .{ .kind = .image, .path = try D.Path.init("/a.png"), .effects = .{ .mode = .none } } };
    defer deinitTest(&desktop);
    var preview: Self = .{ .gpa = std.testing.allocator, .worker = undefined, .config = desktop.config };
    defer deinitTest(&preview);
    desktop.select(desktop.config.path);
    preview.select(preview.config.path);
    desktop.submitted_identity = desktop.decode_identity;
    preview.submitted_identity = preview.decode_identity;
    var desktop_first = try imageCompletion("/a.png", 10);
    defer desktop_first.deinit();
    var preview_first = try imageCompletion("/a.png", 20);
    defer preview_first.deinit();
    try std.testing.expect(desktop.accept(&desktop_first));
    try std.testing.expect(preview.accept(&preview_first));
    FrameHarness.active = &desktop;
    PreviewHarness.active = &preview;
    const dvui = @import("dvui");
    var window = try dvui.testing.init(.{});
    defer window.deinit();
    try dvui.testing.settle(FrameHarness.frame);
    try dvui.testing.settle(PreviewHarness.frame);
    desktop.select(try D.Path.init("/b.png"));
    preview.select(try D.Path.init("/b.png"));
    desktop.submitted_identity = desktop.decode_identity;
    preview.submitted_identity = preview.decode_identity;
    var desktop_second = try imageCompletion("/b.png", 30);
    defer desktop_second.deinit();
    var preview_second = try imageCompletion("/b.png", 40);
    defer preview_second.deinit();
    try std.testing.expect(desktop.accept(&desktop_second));
    try std.testing.expect(preview.accept(&preview_second));
    try dvui.testing.settle(PreviewHarness.frame);
    try std.testing.expect(preview.retired_image == null);
    try std.testing.expect(desktop.retired_image != null);
    try std.testing.expectEqual(@as(u8, 10), desktop.retired_image.?.rgba[0]);
    try dvui.testing.settle(FrameHarness.frame);
    try std.testing.expect(desktop.retired_image == null);
    try std.testing.expectEqual(@as(u8, 30), desktop.image.?.rgba[0]);
    try std.testing.expectEqual(@as(u8, 40), preview.image.?.rgba[0]);
}

test "UI wallpaper scan Busy retains pending work then records accepted generation" {
    var decoder: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    var scanner: Catalog.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    var controller = try testFolder(&decoder);
    defer deinitTest(&controller);
    controller.scan_worker = &scanner;
    controller.scan_needed = true;
    try std.testing.expect(scanner.mutex.tryLock());
    controller.requestScan(1000);
    scanner.mutex.unlock(std.testing.io);
    try std.testing.expect(controller.scan_needed);
    try std.testing.expect(controller.scanning());
    try std.testing.expect(controller.hasWork());
    controller.requestScan(2000);
    try std.testing.expect(!controller.scan_needed);
    try std.testing.expectEqual(@as(?u64, 1), controller.scan_generation);
    try std.testing.expectEqual(controller.source_generation, controller.scan_source_generation);
    try std.testing.expect(controller.scanning());
    try std.testing.expectEqual(@as(?u64, 32_000), controller.rescan_deadline_ms);
    try std.testing.expect(controller.nextDeadlineMs() == null);
    try std.testing.expectEqualStrings("/photos", scanner.pending.?.path.slice());
}

test "UI wallpaper random playback visits each cycle without adjacent repeats" {
    var worker: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    var controller = try testFolder(&worker);
    defer deinitTest(&controller);
    controller.config.order = .random;
    var paths = [_]D.Path{ try D.Path.init("/photos/a.png"), try D.Path.init("/photos/b.png"), try D.Path.init("/photos/c.png"), try D.Path.init("/photos/d.png") };
    try std.testing.expect(testScan(&controller, &paths, 0));
    var previous_path: D.Path = .{};
    for (0..4) |cycle| {
        var seen: [4]bool = @splat(false);
        for (0..4) |position| {
            const current = controller.config.current;
            try std.testing.expect(!samePath(current, previous_path));
            const i = controller.index().?;
            try std.testing.expect(!seen[i]);
            seen[i] = true;
            previous_path = current;
            try std.testing.expect(controller.step((cycle * 4 + position + 1) * 1000, false));
        }
    }
}

test "wallpaper preview retains explicit selection when login resume is disabled" {
    const config: D.Wallpaper = .{ .kind = .folder, .path = try D.Path.init("/wallpapers"), .current = try D.Path.init("/wallpapers/second.png"), .seed = 13, .@"resume" = false };
    const controller = try create(std.testing.allocator, std.testing.io, config);
    defer controller.destroy();
    try std.testing.expectEqualStrings(config.current.slice(), controller.config.current.slice());
}

test "wallpaper Apply restores preview selection while live fitting edits retain playback" {
    const config: D.Wallpaper = .{ .kind = .folder, .path = try D.Path.init("/wallpapers"), .current = try D.Path.init("/wallpapers/first.png"), .seed = 13 };
    const controller = try create(std.testing.allocator, std.testing.io, config);
    defer controller.destroy();
    var draft = config;
    draft.fitting = .fit;
    draft.current = try D.Path.init("/wallpapers/second.png");
    try std.testing.expect(controller.update(draft));
    try std.testing.expectEqualStrings(config.current.slice(), controller.config.current.slice());
    try std.testing.expect(controller.apply(draft));
    try std.testing.expectEqualStrings(draft.current.slice(), controller.config.current.slice());
    try std.testing.expectEqual(D.Fitting.fit, controller.config.fitting);
}

test "UI wallpaper animation retains outgoing image until its final frame and then becomes idle" {
    var controller: Self = .{ .gpa = std.testing.allocator, .worker = undefined, .config = .{ .kind = .image, .path = try D.Path.init("/a.png"), .effects = .{ .mode = .none } }, .effective_path = try D.Path.init("/a.png"), .submitted_identity = 1 };
    defer deinitTest(&controller);
    FrameHarness.active = &controller;
    const dvui = @import("dvui");
    var window = try dvui.testing.init(.{});
    defer window.deinit();
    var first = try imageCompletion("/a.png", 10);
    defer first.deinit();
    try std.testing.expect(controller.accept(&first));
    try dvui.testing.settle(FrameHarness.frame);
    const outgoing = controller.image.?.rgba.ptr;
    controller.config.effects = .{};
    controller.config.path = try D.Path.init("/b.png");
    controller.select(controller.config.path);
    controller.submitted_identity = controller.decode_identity;
    var second = try imageCompletion("/b.png", 30);
    defer second.deinit();
    try std.testing.expect(controller.accept(&second));
    const Retirement = struct {
        const View = @import("../ui/wallpaper_view.zig");
        var owner: *Self = undefined;
        var view: View = .{};
        fn frame() !dvui.App.Result {
            view.prepareTransition(owner);
            view.retireTextures(owner);
            return .ok;
        }
    };
    Retirement.owner = &controller;
    controller.last_now_ms = 1000;
    try dvui.testing.settle(Retirement.frame);
    try std.testing.expect(controller.animation.active != null);
    try std.testing.expectEqual(outgoing, controller.retired_image.?.rgba.ptr);
    controller.last_now_ms = 1349;
    _ = controller.animation.pulse(1349);
    try dvui.testing.settle(Retirement.frame);
    try std.testing.expectEqual(outgoing, controller.retired_image.?.rgba.ptr);
    controller.last_now_ms = 1350;
    try std.testing.expect(controller.animation.pulse(1350));
    try dvui.testing.settle(Retirement.frame);
    try std.testing.expect(controller.retired_image == null);
    try std.testing.expect(controller.nextDeadlineMs() == null);
    try std.testing.expectEqual(@as(u8, 30), controller.image.?.rgba[0]);
}

test "UI wallpaper first decode failure recovers the last playable image without changing playback policy" {
    for ([_]bool{ false, true }) |paused| {
        for ([_]bool{ false, true }) |rotate| {
            var worker: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
            var controller = try testFolder(&worker);
            defer deinitTest(&controller);
            controller.config.paused = paused;
            controller.config.rotate = rotate;
            var paths = [_]D.Path{ try D.Path.init("/photos/a.png"), try D.Path.init("/photos/b.png") };
            try std.testing.expect(testScan(&controller, &paths, 0));
            controller.request();
            worker.pending = null;
            worker.completion = .{ .path = paths[0], .error_code = error.InvalidImage };
            try std.testing.expect(controller.poll(100));
            try std.testing.expectEqualStrings(paths[1].slice(), controller.requested.slice());
            try std.testing.expect(worker.busy());
            try std.testing.expect(controller.image == null);
            try std.testing.expectEqual(paused, controller.config.paused);
            try std.testing.expectEqual(rotate, controller.config.rotate);
            try std.testing.expect(controller.slide_deadline_ms == null);
            worker.pending = null;
            worker.completion = try imageCompletion(paths[1].slice(), 90);
            try std.testing.expect(controller.poll(101));
            try std.testing.expectEqualStrings(paths[1].slice(), controller.path.slice());
            try std.testing.expect(controller.image != null);
            try std.testing.expect(controller.error_message == null);
            try std.testing.expect(!controller.hasWork());
            try std.testing.expect(controller.remainingSeconds(101) == null);
        }
    }
}

test "UI wallpaper all failed images stop decoding and retain only the rescan deadline" {
    var worker: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    var controller = try testFolder(&worker);
    defer deinitTest(&controller);
    var paths = [_]D.Path{ try D.Path.init("/photos/a.png"), try D.Path.init("/photos/b.png"), try D.Path.init("/photos/c.png") };
    try std.testing.expect(testScan(&controller, &paths, 0));
    controller.request();
    for (paths, 0..) |path, i| {
        try std.testing.expectEqualStrings(path.slice(), controller.requested.slice());
        worker.pending = null;
        worker.completion = .{ .path = path, .error_code = error.InvalidImage };
        try std.testing.expect(controller.poll(@intCast(i + 1)));
    }
    try std.testing.expectEqual(@as(usize, 0), controller.playableCount());
    try std.testing.expect(controller.error_message != null);
    try std.testing.expect(controller.image == null);
    try std.testing.expect(!controller.hasWork());
    try std.testing.expectEqual(@as(?u64, 30_000), controller.nextDeadlineMs());
    for (10..100) |now| try std.testing.expect(!controller.poll(now));
    try std.testing.expect(!controller.next(100));
    try std.testing.expect(!controller.previous(101));
    try std.testing.expect(!worker.busy());
    try std.testing.expect(worker.pending == null);
}

test "UI wallpaper failure recovery finds the last playable entry across shuffled cycle boundaries" {
    for (0..32) |seed| {
        var worker: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
        var controller = try testFolder(&worker);
        defer deinitTest(&controller);
        controller.config.order = .random;
        controller.config.seed = seed + 1;
        var paths = [_]D.Path{ try D.Path.init("/photos/a.png"), try D.Path.init("/photos/b.png"), try D.Path.init("/photos/c.png"), try D.Path.init("/photos/d.png") };
        try std.testing.expect(testScan(&controller, &paths, 0));
        // The only playable entry is already behind the current position.
        const playable = controller.playlist.?.cycle_indices[0];
        controller.playlist.?.position = 2;
        controller.select(controller.playlist.?.current().?);
        controller.failed = @splat(true);
        controller.failed[playable] = false;
        controller.submitted_identity = controller.decode_identity;
        var failure: Wallpaper.Completion = .{ .path = controller.effective_path, .error_code = error.InvalidImage };
        try std.testing.expect(controller.accept(&failure));
        try std.testing.expectEqualStrings(paths[playable].slice(), controller.effective_path.slice());
        try std.testing.expectEqual(@as(usize, 1), controller.playableCount());
        try std.testing.expect(controller.slide_deadline_ms == null);
    }
}
