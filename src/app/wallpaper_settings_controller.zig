//! Independent wallpaper editor. Only writer receipts publish applied changes.
//! Destroy the editor View before close/destroy: preview pixels belong to that View.
const std = @import("std");
const D = @import("../model/desktop_components.zig");
const UI = @import("../ui/wallpaper_ui.zig");
const Theme = @import("nalume_ui").theme;
const Preferences = @import("wallpaper_preferences.zig");
const Writer = @import("wallpaper_writer.zig");
const Chooser = @import("file_chooser.zig");
const Runtime = @import("wallpaper_controller.zig");
const Waker = @import("waker.zig").Waker;
const Self = @This();
const SaveKind = enum { apply, playback, reload };
const Apply = struct { config: D.Wallpaper, generation: u64 };
const Choice = struct { id: u64, generation: u64, purpose: Chooser.Kind, source: D.Path };

gpa: std.mem.Allocator,
io: std.Io,
waker: Waker = .noop,
path: ?[]u8,
writer: *Writer.Worker,
chooser: *Chooser.Worker,
saved: Preferences.Snapshot = .{},
live: D.Wallpaper = .{},
state: UI.State = UI.State.init(.{}),
preview: ?*Runtime = null,
playback_runtime: ?*Runtime = null,
preview_follows_live: bool = true,
visible: bool = false,
generation: u64 = 1,
choice: ?Choice = null,
pending_apply: ?Apply = null,
pending_playback: ?D.Wallpaper = null,
active: ?SaveKind = null,
submitted_apply: ?Apply = null,
applied: ?D.Wallpaper = null,
close_requested: bool = false,
confirm_discard: bool = false,
load_failed: bool = false,
write_failed: bool = false,
error_message: ?[]const u8 = null,
countdown_deadline_ms: ?u64 = null,
pending_effect: ?D.Effects.Kind = null,
effect_origin: ?struct { path: D.Path, seed: u64 } = null,
preview_reduced_motion: bool = false,

pub fn create(gpa: std.mem.Allocator, io: std.Io, settings_path: ?[]const u8, chooser: *Chooser.Worker) !*Self {
    const path = try Preferences.configPath(gpa, settings_path);
    errdefer if (path) |p| gpa.free(p);
    var failed = false;
    const saved = Preferences.load(gpa, io, path) catch |err| blk: {
        std.log.warn("wallpaper configuration: {s}", .{@errorName(err)});
        failed = true;
        break :blk Preferences.Snapshot{};
    };
    const writer = try Writer.Worker.create(gpa, io, path);
    errdefer _ = writer.destroy();
    const self = try gpa.create(Self);
    self.* = .{ .gpa = gpa, .io = io, .path = path, .writer = writer, .chooser = chooser, .saved = saved, .live = startup(saved.wallpaper), .load_failed = failed };
    self.state = UI.State.init(self.live);
    if (failed) self.error_message = "壁纸配置无法读取，原文件已保留。请修复配置后重新加载。";
    return self;
}

fn startup(config: D.Wallpaper) D.Wallpaper {
    var result = config;
    if (!result.@"resume") {
        result.current = .{};
        result.seed = 0;
        result.paused = false;
    }
    return result;
}

pub fn startupConfig(self: *const Self) D.Wallpaper {
    return self.live;
}

/// io and gpa must outlive destroy. Accepted saves drain even at application exit.
pub fn destroy(self: *Self) void {
    self.close();
    // close normally follows a drained Apply. A process shutdown may arrive sooner.
    while (self.pending_apply != null or self.pending_playback != null) {
        if (self.writer.takeCompletion()) |completion| self.acceptSave(completion);
        self.pump();
        std.Io.sleep(self.io, .fromMilliseconds(1), .awake) catch {};
    }
    if (self.writer.destroy()) |completion| if (completion.save_error) |err| std.log.err("wallpaper shutdown save: {s}", .{@errorName(err)});
    if (self.path) |path| self.gpa.free(path);
    self.gpa.destroy(self);
}

pub fn open(self: *Self, applied_playback: D.Wallpaper) !void {
    if (self.visible) return;
    // Each surface owns its own decoder and pixel storage; no image transfer.
    var preview_config = applied_playback;
    preview_config.rotate = false;
    const preview = try Runtime.create(self.gpa, self.io, preview_config);
    preview.setWaker(self.waker);
    self.preview_follows_live = true;
    self.preview = preview;
    self.live = applied_playback;
    self.state = UI.State.init(applied_playback);
    self.visible = true;
    self.generation +%= 1;
    self.close_requested = false;
    self.confirm_discard = false;
    self.countdown_deadline_ms = null;
}

/// Caller must destroy the wallpaper View first, including its texture cache.
pub fn close(self: *Self) void {
    self.invalidateChoice();
    self.visible = false;
    self.confirm_discard = false;
    self.close_requested = false;
    self.countdown_deadline_ms = null;
    if (self.preview) |preview| preview.destroy();
    self.preview = null;
}

pub fn requestClose(self: *Self) bool {
    if (self.isSaving()) return false;
    self.invalidateChoice();
    if (self.state.dirty()) {
        self.confirm_discard = true;
        return false;
    }
    return true;
}

pub fn takeCloseRequest(self: *Self) bool {
    const requested = self.close_requested;
    self.close_requested = false;
    return requested;
}

pub fn takeApplied(self: *Self) ?D.Wallpaper {
    const result = self.applied;
    self.applied = null;
    return result;
}

fn isSaving(self: *const Self) bool {
    return self.pending_apply != null or (self.active != null and self.active.? != .playback);
}

/// The application owns this runtime; the settings window never destroys it.
pub fn bindPlayback(self: *Self, runtime: *Runtime) void {
    self.playback_runtime = runtime;
}

pub fn setWaker(self: *Self, waker: Waker) void {
    self.waker = waker;
    self.writer.setWaker(waker);
    self.chooser.setWaker(waker);
    if (self.preview) |preview| preview.setWaker(waker);
}

fn followPlayback(self: *Self) void {
    if (!self.preview_follows_live or !UI.sameSource(self.state.draft, self.live)) return;
    const preview = self.preview orelse return;
    var config = self.live;
    config.rotate = false;
    self.pending_effect = null;
    self.effect_origin = null;
    // Synchronizing playback must preserve the active transition and effect queue.
    _ = preview.apply(config);
}

fn controlPlayback(self: *Self, result: UI.Result, now_ms: u64) bool {
    const runtime = self.playback_runtime orelse return false;
    if (!result.previous and !result.next and !result.toggle_pause) return false;
    if (!self.preview_follows_live) {
        if (self.preview) |preview| preview.cancelEffectPreview();
    }
    if (result.previous) _ = runtime.previous(now_ms);
    if (result.next) _ = runtime.next(now_ms);
    if (result.toggle_pause) _ = runtime.togglePause(now_ms);
    // Live controls never replace a different draft's validation preview.
    self.preview_follows_live = UI.sameSource(self.state.draft, runtime.config);
    self.recordPlayback(runtime.config);
    self.followPlayback();
    return true;
}

pub fn hasWork(self: *Self) bool {
    return self.active != null or self.pending_apply != null or self.pending_playback != null or self.chooser.pending() or
        (if (self.preview) |preview| preview.hasWork() else false);
}

pub fn nextDeadlineMs(self: *const Self) ?u64 {
    const runtime_deadline = if (self.preview) |preview| preview.nextDeadlineMs() else null;
    if (self.countdown_deadline_ms) |countdown| return if (runtime_deadline) |deadline| @min(countdown, deadline) else countdown;
    return runtime_deadline;
}

pub fn poll(self: *Self, now_ms: u64) bool {
    var changed = false;
    if (self.writer.takeCompletion()) |completion| {
        self.acceptSave(completion);
        changed = true;
    }
    if (self.choice) |choice| if (self.chooser.takeResultFor(choice.id)) |result| {
        self.acceptChoice(result);
        changed = true;
    };
    if (self.preview) |preview| changed = preview.poll(now_ms) or changed;
    changed = self.playPendingEffect(now_ms) or changed;
    self.pump();
    const clock_runtime = self.playback_runtime orelse self.preview;
    if (self.visible and clock_runtime != null and clock_runtime.?.config.kind == .folder and
        clock_runtime.?.config.rotate and !clock_runtime.?.config.paused and clock_runtime.?.remainingSeconds(now_ms) != null)
    {
        if (self.countdown_deadline_ms == null or now_ms >= self.countdown_deadline_ms.?) {
            self.countdown_deadline_ms = now_ms +| 1000;
            changed = true;
        }
    } else self.countdown_deadline_ms = null;
    return changed;
}

/// Playback is a value snapshot, never a countdown update. Keep only its latest value.
/// Ignore old-background notifications after a different Apply receipt is published.
pub fn recordPlayback(self: *Self, config: D.Wallpaper) void {
    if (!sameSettings(self.live, config) or self.live.eql(config)) return;
    self.live = config;
    if (self.load_failed or self.write_failed) return;
    self.pending_playback = config;
    // A clean editor can follow its baseline, but its private preview keeps playing.
    self.state.sync(config);
    self.followPlayback();
    self.pump();
}

fn sameSettings(a: D.Wallpaper, b: D.Wallpaper) bool {
    var left = a;
    var right = b;
    left.current = .{};
    right.current = .{};
    left.seed = 0;
    right.seed = 0;
    left.paused = false;
    right.paused = false;
    return left.eql(right);
}

fn pump(self: *Self) void {
    if (self.active != null) return;
    if (self.pending_apply) |apply| {
        self.writer.submit(.{ .wallpaper = apply.config, .source_hash = self.saved.source_hash }) catch return;
        self.active = .apply;
        self.submitted_apply = apply;
        self.pending_apply = null;
        return;
    }
    if (self.pending_playback) |config| {
        if (self.load_failed or self.write_failed) {
            self.pending_playback = null;
            return;
        }
        if (config.eql(self.saved.wallpaper)) {
            self.pending_playback = null;
            return;
        }
        self.writer.submit(.{ .wallpaper = config, .source_hash = self.saved.source_hash }) catch return;
        self.active = .playback;
        self.pending_playback = null;
    }
}

fn acceptSave(self: *Self, completion: Writer.Completion) void {
    const kind = self.active orelse return;
    self.active = null;
    const submitted = self.submitted_apply;
    self.submitted_apply = null;
    if (completion.save_error) |err| {
        self.write_failed = true;
        self.pending_playback = null;
        // A queued Apply must never write with the failed operation's old receipt.
        self.pending_apply = null;
        self.reportError(err);
        return;
    }
    self.saved = completion.settings;
    self.write_failed = false;
    self.error_message = null;
    switch (kind) {
        .apply => {
            self.live = completion.settings.wallpaper;
            self.applied = self.live;
            self.pending_playback = null;
            // Rebase the saved baseline even if a newer draft must survive.
            self.state.initial = self.live;
            if (submitted) |apply| {
                if (apply.generation == self.generation) {
                    // Keep per-source path caches while rebasing this exact draft.
                    self.state.draft = self.live;
                    self.state.observed = self.live;
                }
            }
        },
        .playback => {},
        .reload => {
            self.load_failed = false;
            // Reload refreshes the persistence baseline, never applies a wallpaper.
            // A newer draft remains intact and can be explicitly applied afterwards.
        },
    }
}

/// Optional recovery hook for the host: refresh the receipt after fixing a malformed
/// file or external-save conflict. A reload does not discard or apply the draft.
pub fn reload(self: *Self) !void {
    if (self.active != null or self.pending_apply != null) return error.Busy;
    self.pending_playback = null;
    try self.writer.submitReload();
    self.active = .reload;
}

fn invalidateChoice(self: *Self) void {
    if (self.choice) |choice| self.chooser.cancel(choice.id);
    self.choice = null;
    self.generation +%= 1;
}

fn choose(self: *Self, purpose: Chooser.Kind) !void {
    if (self.choice != null or self.isSaving()) return error.Busy;
    const source = if (purpose == .image) self.state.image_path else self.state.folder_path;
    const folder = if (source.len == 0) null else if (purpose == .folder) source.slice() else std.fs.path.dirname(source.slice());
    const id = try self.chooser.submit(.{ .kind = purpose, .title = if (purpose == .image) "选择壁纸图片" else "选择壁纸文件夹", .current_folder = folder });
    self.choice = .{ .id = id, .purpose = purpose, .generation = self.generation, .source = self.state.draft.path };
}

fn acceptChoice(self: *Self, result: Chooser.Result) void {
    const choice = self.choice orelse return;
    if (choice.id != result.id) return;
    self.choice = null;
    const expected: D.WallpaperKind = if (choice.purpose == .image) .image else .folder;
    if (!self.visible or choice.generation != self.generation or self.state.draft.kind != expected or
        !std.mem.eql(u8, choice.source.slice(), self.state.draft.path.slice())) return;
    if (result.err) |err| {
        self.reportError(err);
        return;
    }
    const path = result.path orelse return;
    const next_path = D.Path.init(path.slice()) catch |err| {
        self.reportError(err);
        return;
    };
    if (std.mem.eql(u8, next_path.slice(), self.state.draft.path.slice())) return;
    self.state.draft.path = next_path;
    self.state.draft.current = .{};
    self.state.draft.seed = 0;
    if (choice.purpose == .image) self.state.image_path = next_path else self.state.folder_path = next_path;
    self.generation +%= 1;
    self.preview_follows_live = false;
    self.updatePreview();
}

fn updatePreview(self: *Self) void {
    const preview = self.preview orelse return;
    var config = self.state.draft;
    const old = preview.config;
    if (UI.sameSource(old, config)) {
        config.current = old.current;
        config.seed = old.seed;
    } else {
        self.effect_origin = null;
        config.current = .{};
        config.seed = 0;
    }
    config.rotate = false;
    config.effects.validate() catch {
        config.effects = .{};
    };
    _ = preview.update(config);
}

fn imageAvailable(self: *const Self) bool {
    const preview = self.preview orelse return false;
    if (preview.image == null or preview.error_message != null) return false;
    const expected = if (preview.config.kind == .image) preview.config.path else preview.config.current;
    return expected.len != 0 and std.mem.eql(u8, preview.path.slice(), expected.slice());
}

fn draftSourceValidated(self: *const Self) bool {
    const preview = self.preview orelse return false;
    return UI.sameSource(self.state.draft, preview.config) and preview.source_valid and
        !preview.scanning() and self.imageAvailable();
}

fn requestApply(self: *Self) void {
    if (!self.visible or self.isSaving() or self.choice != null or !self.state.dirty() or self.state.effect_duration_invalid) return;
    if (self.load_failed) {
        self.error_message = "壁纸配置无法读取，原文件已保留。请修复配置后重新加载。";
        return;
    }
    var config = self.state.draft;
    if (config.path.len != 0) {
        const preview = self.preview orelse return;
        if (!self.draftSourceValidated()) return;
        if (config.kind == .folder and (preview.count() == 0 or self.state.interval_invalid)) return;
        const same_source = UI.sameSource(config, self.live);
        config.current = if (config.kind == .folder) (if (same_source) self.live.current else if (self.effect_origin) |origin| origin.path else preview.path) else .{};
        config.seed = if (same_source) self.live.seed else if (self.effect_origin) |origin| origin.seed else preview.config.seed;
        config.paused = self.live.paused;
    }
    config.validate() catch |err| {
        self.reportError(err);
        return;
    };
    self.pending_apply = .{ .config = config, .generation = self.generation };
    self.pending_playback = null;
    self.error_message = null;
    self.pump();
}

pub fn viewModel(self: *Self, theme: Theme.Config, reduced_motion: bool, width: f32, height: f32, now_ms: u64, preview_surface: ?UI.Preview) UI.Model {
    self.preview_reduced_motion = reduced_motion;
    if (reduced_motion) self.pending_effect = null;
    if (self.preview) |runtime| _ = runtime.setReducedMotion(reduced_motion);
    const preview = self.preview;
    const path = if (preview) |p| p.path.slice() else "";
    return .{
        .width = width,
        .height = height,
        .theme = theme,
        .reduced_motion = reduced_motion,
        .effect_previewing = self.pending_effect != null or (if (preview) |runtime| runtime.effectPreviewing() else false),
        .saving = self.isSaving() or self.confirm_discard,
        .discard_confirmation = self.confirm_discard,
        .picking = self.choice != null,
        .scanning = if (preview) |p| p.scanning() else false,
        .error_message = self.error_message,
        .can_reload = self.load_failed or self.write_failed,
        .source_error = if (preview) |p| p.error_message else null,
        .image_path = path,
        .image_filename = std.fs.path.basename(path),
        .image_available = self.imageAvailable(),
        .validated_source = if (self.draftSourceValidated()) preview.?.config else null,
        .playlist_count = if (preview) |p| p.count() else 0,
        .playlist_index = if (preview) |p| p.index() else null,
        .remaining_seconds = if (preview) |p| p.remainingSeconds(now_ms) else null,
        .playback = if (self.playback_runtime) |runtime| .{
            .kind = runtime.config.kind,
            .count = runtime.count(),
            .paused = runtime.config.paused,
            .rotate = runtime.config.rotate,
            .available = runtime.image != null,
            .busy = runtime.scanning(),
            .source_differs = self.preview_follows_live and (self.state.draft.kind != self.live.kind or !std.mem.eql(u8, self.state.draft.path.slice(), self.live.path.slice())),
            .remaining_seconds = runtime.remainingSeconds(now_ms),
        } else null,
        .preview = if (preview != null) preview_surface else null,
    };
}

pub fn acceptDiscardDecision(self: *Self, decision: UI.DiscardDecision) void {
    self.confirm_discard = false;
    if (decision == .discard) {
        self.invalidateChoice();
        self.state = UI.State.init(self.live);
        self.close_requested = true;
    }
}

fn playPendingEffect(self: *Self, now_ms: u64) bool {
    const kind = self.pending_effect orelse return false;
    const preview = self.preview orelse {
        self.pending_effect = null;
        return true;
    };
    if (preview.error_message != null or self.state.draft.path.len == 0) {
        self.pending_effect = null;
        return true;
    }
    if (!self.imageAvailable()) return false;
    self.pending_effect = null;
    if (self.effect_origin == null) self.effect_origin = .{ .path = preview.path, .seed = preview.config.seed };
    _ = preview.previewEffect(kind, self.state.draft.effects.duration_ms, now_ms);
    return true;
}

pub fn consume(self: *Self, result: UI.Result, now_ms: u64) void {
    if (!self.visible or self.confirm_discard or self.isSaving()) return;
    if (result.reload) self.reload() catch |err| self.reportError(err);
    if (result.config_changed) {
        self.invalidateChoice();
        self.pending_effect = null;
        if (self.preview) |runtime| runtime.cancelEffectPreview();
        self.preview_follows_live = false;
        self.updatePreview();
    }
    if (result.choose_image) self.choose(.image) catch |err| self.reportError(err);
    if (result.choose_folder) self.choose(.folder) catch |err| self.reportError(err);
    _ = self.controlPlayback(result, now_ms);
    if (result.preview_effect) |kind| {
        if (!self.preview_reduced_motion and !self.state.effect_duration_invalid and self.state.draft.effects.mode != .none) {
            self.pending_effect = kind;
            self.preview_follows_live = false;
            self.updatePreview();
            _ = self.playPendingEffect(now_ms);
        }
    }
    if (result.apply) self.requestApply();
    if (result.cancel and self.requestClose()) self.close_requested = true;
}

pub fn reportError(self: *Self, err: anyerror) void {
    std.log.warn("wallpaper settings: {s}", .{@errorName(err)});
    self.error_message = switch (err) {
        error.FileChooserUnavailable => "系统门户未提供文件选择器，请为当前桌面配置 FileChooser 后端。",
        error.Unavailable => "系统文件选择服务不可用，请检查桌面门户是否正在运行。",
        error.TimedOut => "系统文件选择器响应超时，请重试。",
        error.PortalFailed => "系统文件选择器未能完成请求，请检查桌面门户服务后重试。",
        error.WallpaperFileConflict => "壁纸配置已被其它进程修改。草稿已保留，请重新加载后重试。",
        error.WallpaperPathUnavailable => "壁纸配置路径不可用，草稿已保留。",
        error.TextTooLong, error.InvalidUtf8, error.InvalidPath, error.InvalidWallpaperPath => "壁纸路径无效或过长，请重新选择。",
        error.Busy => "上一项操作尚未完成，请稍后重试。",
        else => "壁纸操作失败，草稿已保留。请检查文件或系统选择器后重试。",
    };
}

fn testController() Self {
    return .{ .gpa = std.testing.allocator, .io = std.testing.io, .path = null, .writer = undefined, .chooser = undefined };
}

test "wallpaper chooser unavailable error identifies missing backend and preserves draft" {
    var self = testController();
    self.state.draft.path = try D.Path.init("/kept/image.png");
    const before = self.state.draft;
    self.reportError(error.FileChooserUnavailable);
    try std.testing.expect(std.mem.indexOf(u8, self.error_message.?, "FileChooser") != null);
    try std.testing.expect(self.state.draft.eql(before));
}

test "wallpaper Apply publishes only its successful receipt and preserves newer edits" {
    var self = testController();
    var submitted: D.Wallpaper = .{ .fitting = .fit };
    self.state.draft = submitted;
    self.submitted_apply = .{ .config = submitted, .generation = self.generation };
    self.active = .apply;
    try std.testing.expect(self.takeApplied() == null);
    self.acceptSave(.{ .settings = .{ .wallpaper = submitted, .source_hash = 99 } });
    try std.testing.expect(self.takeApplied().?.eql(submitted));
    try std.testing.expect(self.takeApplied() == null);
    try std.testing.expect(!self.state.dirty());
    try std.testing.expectEqual(@as(?u64, 99), self.saved.source_hash);
    submitted.fitting = .center;
    self.active = .apply;
    self.submitted_apply = .{ .config = submitted, .generation = self.generation };
    self.generation +%= 1;
    self.state.draft.fitting = .tile;
    self.acceptSave(.{ .settings = .{ .wallpaper = submitted, .source_hash = 100 } });
    try std.testing.expect(self.takeApplied().?.eql(submitted));
    try std.testing.expectEqual(D.Fitting.tile, self.state.draft.fitting);
    try std.testing.expect(self.state.dirty());
    self.active = .apply;
    self.acceptSave(.{ .settings = .{ .wallpaper = .{} }, .save_error = error.WallpaperFileConflict });
    try std.testing.expect(self.takeApplied() == null);
    try std.testing.expectEqual(D.Fitting.tile, self.state.draft.fitting);
    try std.testing.expectEqual(@as(?u64, 100), self.saved.source_hash);
    try std.testing.expect(self.error_message != null);
}

test "wallpaper chooser rejects wrong ids generations sources and cancelled results" {
    var self = testController();
    self.visible = true;
    self.state = UI.State.init(.{ .kind = .image, .path = try D.Path.init("/old.png") });
    const intent: Choice = .{ .id = 7, .generation = self.generation, .purpose = .image, .source = self.state.draft.path };
    self.choice = intent;
    self.acceptChoice(.{ .id = 6, .path = try @import("file_operations").Text.init("/wrong.png") });
    try std.testing.expect(self.choice != null);
    try std.testing.expectEqualStrings("/old.png", self.state.draft.path.slice());
    self.acceptChoice(.{ .id = 7 });
    try std.testing.expect(self.choice == null);
    try std.testing.expect(!self.state.dirty());
    self.choice = intent;
    self.generation +%= 1;
    self.acceptChoice(.{ .id = 7, .path = try @import("file_operations").Text.init("/late.png") });
    try std.testing.expectEqualStrings("/old.png", self.state.draft.path.slice());
    var current_intent = intent;
    current_intent.generation = self.generation;
    self.choice = current_intent;
    self.state.draft.path = try D.Path.init("/new-source.png");
    self.acceptChoice(.{ .id = 7, .path = try @import("file_operations").Text.init("/stale-source.png") });
    try std.testing.expectEqualStrings("/new-source.png", self.state.draft.path.slice());
    current_intent.source = self.state.draft.path;
    self.choice = current_intent;
    self.acceptChoice(.{ .id = 7, .path = try @import("file_operations").Text.init("/accepted.png") });
    try std.testing.expectEqualStrings("/accepted.png", self.state.image_path.slice());
    try std.testing.expectEqualStrings("/accepted.png", self.state.draft.path.slice());
    try std.testing.expectEqualStrings("/old.png", self.state.initial.path.slice());
}

test "wallpaper playback receipt advances hash without applying or overwriting a dirty draft" {
    var self = testController();
    self.saved.source_hash = 5;
    self.live = .{ .kind = .folder, .path = try D.Path.init("/pictures"), .seed = 3 };
    self.state = UI.State.init(self.live);
    self.state.draft.fitting = .tile;
    self.active = .playback;
    var moved = self.live;
    moved.current = try D.Path.init("/pictures/b.png");
    self.recordPlayback(moved);
    try std.testing.expect(self.pending_playback.?.eql(moved));
    try std.testing.expectEqual(D.Fitting.tile, self.state.draft.fitting);
    self.acceptSave(.{ .settings = .{ .wallpaper = self.live, .source_hash = 6 } });
    try std.testing.expectEqual(@as(?u64, 6), self.saved.source_hash);
    try std.testing.expect(self.takeApplied() == null);
    try std.testing.expectEqual(D.Fitting.tile, self.state.draft.fitting);
    // Identical countdown-only observations cannot create additional work.
    self.pending_playback = null;
    self.recordPlayback(moved);
    try std.testing.expect(self.pending_playback == null);
}

test "wallpaper startup resets playback only when resume is disabled" {
    const config: D.Wallpaper = .{ .kind = .folder, .path = try D.Path.init("/pictures"), .current = try D.Path.init("/pictures/b.png"), .seed = 42, .paused = true };
    try std.testing.expect(startup(config).eql(config));
    var disabled = config;
    disabled.@"resume" = false;
    const reset = startup(disabled);
    try std.testing.expectEqual(@as(usize, 0), reset.current.len);
    try std.testing.expectEqual(@as(u64, 0), reset.seed);
    try std.testing.expect(!reset.paused);
    try std.testing.expectEqualStrings("/pictures/b.png", disabled.current.slice());
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    settings_path: []u8,
    chooser: *Chooser.Worker,
    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [4096]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const settings_path = try std.fs.path.join(std.testing.allocator, &.{ buffer[0..len], "settings.json" });
        errdefer std.testing.allocator.free(settings_path);
        const chooser = try Chooser.create(std.testing.allocator, std.testing.io);
        return .{ .tmp = tmp, .settings_path = settings_path, .chooser = chooser };
    }
    fn deinit(self: *Fixture) void {
        self.chooser.destroy();
        std.testing.allocator.free(self.settings_path);
        self.tmp.cleanup();
    }
};

fn waitSaveForTest(self: *Self) !void {
    for (0..100_000) |_| {
        _ = self.poll(10);
        if (!self.hasWork()) return;
        try std.Thread.yield();
    }
    return error.TestCompletionTimeout;
}

test "wallpaper controller async save lifecycle keeps preview isolated and gates close" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const self = try create(std.testing.allocator, std.testing.io, fixture.settings_path, fixture.chooser);
    defer self.destroy();
    try self.open(.{});
    try std.testing.expect(self.preview != null);
    self.state.draft.fitting = .tile;
    self.consume(.{ .config_changed = true, .apply = true }, 10);
    try std.testing.expect(self.takeApplied() == null);
    try std.testing.expectEqual(D.Fitting.fill, self.live.fitting);
    try std.testing.expect(!self.requestClose());
    try waitSaveForTest(self);
    try std.testing.expectEqual(D.Fitting.tile, self.takeApplied().?.fitting);
    try std.testing.expect(!self.state.dirty());
    const saved = try Preferences.load(std.testing.allocator, std.testing.io, self.path);
    try std.testing.expectEqual(D.Fitting.tile, saved.wallpaper.fitting);
    self.state.draft.fitting = .fit;
    try std.testing.expect(!self.requestClose());
    try std.testing.expect(self.confirm_discard);
    self.confirm_discard = false;
    self.state = UI.State.init(self.live);
    try std.testing.expect(self.requestClose());
    self.close();
    try std.testing.expect(self.preview == null);
    try std.testing.expect(self.nextDeadlineMs() == null);
    try self.open(self.live);
    try std.testing.expect(!self.state.dirty());
}

test "malformed wallpaper config blocks Apply and playback until explicit successful reload" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "wallpaper.json", .data = "broken-json" });
    const self = try create(std.testing.allocator, std.testing.io, fixture.settings_path, fixture.chooser);
    defer self.destroy();
    try self.open(.{});
    self.state.draft.fitting = .fit;
    self.consume(.{ .config_changed = true, .apply = true }, 10);
    try std.testing.expect(self.load_failed);
    try std.testing.expect(!self.isSaving());
    try std.testing.expect(self.takeApplied() == null);
    const bytes = try fixture.tmp.dir.readFileAlloc(std.testing.io, "wallpaper.json", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("broken-json", bytes);
    try fixture.tmp.dir.deleteFile(std.testing.io, "wallpaper.json");
    try self.reload();
    try waitSaveForTest(self);
    try std.testing.expect(!self.load_failed);
    try std.testing.expectEqual(D.Fitting.fit, self.state.draft.fitting);
    try std.testing.expect(self.takeApplied() == null);
    self.consume(.{ .apply = true }, 10);
    try waitSaveForTest(self);
    try std.testing.expectEqual(D.Fitting.fit, self.takeApplied().?.fitting);
}

const DiscardHarness = struct {
    const dvui = @import("dvui");
    var decision: ?UI.DiscardDecision = null;
    fn frame() !dvui.App.Result {
        if (UI.discardConfirmation()) |value| decision = value;
        return .ok;
    }
};

test "wallpaper discard confirmation uses native keyboard and pointer controls" {
    const dvui = @import("dvui");
    var window = try dvui.testing.init(.{ .window_size = .{ .w = 600, .h = 400 } });
    defer window.deinit();
    DiscardHarness.decision = null;
    try dvui.testing.settle(DiscardHarness.frame);
    try dvui.testing.pressKey(.escape, .none);
    try dvui.testing.settle(DiscardHarness.frame);
    try std.testing.expectEqual(UI.DiscardDecision.keep, DiscardHarness.decision.?);
    DiscardHarness.decision = null;
    try dvui.testing.moveTo("wallpaper-discard");
    try dvui.testing.click(.left);
    try dvui.testing.settle(DiscardHarness.frame);
    try std.testing.expectEqual(UI.DiscardDecision.discard, DiscardHarness.decision.?);
}

test "wallpaper immediate pause targets applied playback and preserves an unapplied draft" {
    const baseline: D.Wallpaper = .{ .kind = .folder, .path = try D.Path.init("/applied"), .rotate = true };
    var runtime: Runtime = .{ .gpa = std.testing.allocator, .worker = undefined, .config = baseline };
    var controller: Self = .{
        .gpa = std.testing.allocator,
        .io = std.testing.io,
        .path = null,
        .writer = undefined,
        .chooser = undefined,
        .live = baseline,
        .state = UI.State.init(baseline),
        .visible = true,
        .load_failed = true,
        .playback_runtime = &runtime,
    };
    controller.state.page = .effects;
    controller.state.draft.path = try D.Path.init("/unapplied");
    const draft = controller.state.draft;
    const generation = controller.generation;
    controller.consume(.{ .toggle_pause = true }, 1000);
    try std.testing.expect(runtime.config.paused);
    try std.testing.expect(controller.live.paused);
    try std.testing.expectEqualStrings("/applied", runtime.config.path.slice());
    try std.testing.expect(controller.state.draft.eql(draft));
    try std.testing.expect(controller.state.dirty());
    try std.testing.expectEqual(generation, controller.generation);
    try std.testing.expect(controller.pending_apply == null);
    try std.testing.expect(controller.pending_playback == null);
    try std.testing.expectEqual(UI.Page.effects, controller.state.page);
    controller.state = UI.State.init(baseline);
    controller.consume(.{ .toggle_pause = true }, 2000);
    try std.testing.expect(!runtime.config.paused);
    try std.testing.expect(!controller.state.dirty());
    try std.testing.expectEqual(generation, controller.generation);
}

test "wallpaper Apply preserves a new source's original selection after an effect preview" {
    const baseline: D.Wallpaper = .{ .kind = .folder, .path = try D.Path.init("/applied"), .paused = true, .seed = 11 };
    var draft = baseline;
    draft.path = try D.Path.init("/draft");
    draft.current = .{};
    draft.seed = 0;
    var paths = [_]D.Path{ try D.Path.init("/draft/a.png"), try D.Path.init("/draft/b.png") };
    var rgba = [_]u8{ 0, 0, 0, 255 };
    var runtime: Runtime = .{
        .gpa = std.testing.allocator,
        .worker = undefined,
        .config = draft,
        .path = paths[1],
        .image = .{ .rgba = &rgba, .width = 1, .height = 1 },
        .playlist = .{ .gpa = std.testing.allocator, .paths = &paths },
    };
    runtime.config.current = paths[1];
    runtime.config.seed = 99;
    var controller: Self = .{
        .gpa = std.testing.allocator,
        .io = std.testing.io,
        .path = null,
        .writer = undefined,
        .chooser = undefined,
        .live = baseline,
        .state = UI.State.init(baseline),
        .visible = true,
        .preview = &runtime,
        .effect_origin = .{ .path = paths[0], .seed = 22 },
        // Queue behind metadata persistence without starting any worker or file I/O.
        .active = .playback,
    };
    controller.state.draft = draft;
    controller.requestApply();
    const applied = controller.pending_apply.?.config;
    try std.testing.expectEqualStrings(paths[0].slice(), applied.current.slice());
    try std.testing.expectEqual(@as(u64, 22), applied.seed);
    try std.testing.expect(applied.paused);
    try std.testing.expectEqualStrings(paths[1].slice(), runtime.path.slice());
    try std.testing.expectEqual(@as(usize, 0), controller.state.draft.current.len);
}

test "wallpaper playback synchronization retains transition frames and effect rotation" {
    const config: D.Wallpaper = .{ .kind = .folder, .path = try D.Path.init("/applied"), .seed = 17, .effects = .{ .mode = .sequential, .pool = (1 << @backingInt(D.Effects.Kind.fade)) | (1 << @backingInt(D.Effects.Kind.circle)), .duration_ms = 1000 } };
    var preview: Runtime = .{ .gpa = std.testing.allocator, .worker = undefined, .config = config };
    preview.config.rotate = false;
    var controller: Self = .{ .gpa = std.testing.allocator, .io = std.testing.io, .path = null, .writer = undefined, .chooser = undefined, .live = config, .state = UI.State.init(config), .preview = &preview };
    try std.testing.expect(preview.animation.start(config.effects, 1000, false, false));
    controller.followPlayback();
    controller.followPlayback();
    try std.testing.expectEqual(D.Effects.Kind.fade, preview.animation.active.?.kind);
    try std.testing.expectEqual(@as(?u64, 1016), preview.nextDeadlineMs());
    try std.testing.expect(preview.animation.start(config.effects, 2000, false, false));
    preview.transition_pending = true;
    preview.capture_pending = true;
    controller.followPlayback();
    try std.testing.expectEqual(D.Effects.Kind.circle, preview.animation.active.?.kind);
    try std.testing.expectEqual(@as(u64, 2), preview.animation.serial);
    try std.testing.expect(preview.transition_pending);
    try std.testing.expect(preview.capture_pending);
}

test "wallpaper immediate pause lets the current preview transition finish" {
    const config: D.Wallpaper = .{ .kind = .folder, .path = try D.Path.init("/applied"), .seed = 17 };
    var runtime: Runtime = .{ .gpa = std.testing.allocator, .worker = undefined, .config = config };
    var preview: Runtime = .{ .gpa = std.testing.allocator, .worker = undefined, .config = config };
    preview.config.rotate = false;
    var controller: Self = .{ .gpa = std.testing.allocator, .io = std.testing.io, .path = null, .writer = undefined, .chooser = undefined, .live = config, .state = UI.State.init(config), .preview = &preview, .playback_runtime = &runtime, .active = .playback };
    try std.testing.expect(preview.animation.start(config.effects, 1000, false, false));
    try std.testing.expect(controller.controlPlayback(.{ .toggle_pause = true }, 1100));
    try std.testing.expect(runtime.config.paused);
    try std.testing.expect(preview.config.paused);
    try std.testing.expectEqual(@as(u64, 1), preview.animation.serial);
    try std.testing.expectEqual(@as(?u64, 1016), preview.nextDeadlineMs());
    try std.testing.expect(preview.animation.pulse(1350));
    try std.testing.expect(preview.animation.active == null);
    try std.testing.expect(preview.nextDeadlineMs() == null);
}

test "wallpaper live controls preserve and validate a different draft before Apply" {
    const Wallpaper = @import("desktop_wallpaper.zig");
    const Catalog = @import("wallpaper_playlist.zig");
    const DraftStatus = enum { scanning, empty, corrupt, ready };
    const commands = [_]UI.Result{ .{ .previous = true }, .{ .next = true }, .{ .toggle_pause = true } };
    for ([_]DraftStatus{ .scanning, .empty, .corrupt, .ready }) |status| {
        for (commands) |command| {
            var live_worker: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
            var preview_worker: Wallpaper.Worker = .{ .gpa = std.testing.allocator, .io = std.testing.io };
            const baseline: D.Wallpaper = .{ .kind = .folder, .path = try D.Path.init("/applied"), .current = try D.Path.init("/applied/a.png"), .order = .sequential, .seed = 17 };
            var live_paths = [_]D.Path{ baseline.current, try D.Path.init("/applied/b.png") };
            var live_playlist = Catalog.Playlist.init(std.testing.allocator);
            try live_playlist.reset(&live_paths, baseline.order, baseline.seed, baseline.current);
            var rgba = [_]u8{ 0, 0, 0, 255 };
            var live_runtime: Runtime = .{ .gpa = std.testing.allocator, .worker = &live_worker, .config = baseline, .playlist = live_playlist, .image = .{ .rgba = &rgba, .width = 1, .height = 1 }, .path = baseline.current, .effective_path = baseline.current };
            defer live_runtime.playlist.?.deinit();
            var draft = baseline;
            draft.path = try D.Path.init("/draft");
            draft.current = .{};
            draft.seed = 0;
            const draft_image = try D.Path.init("/draft/b.png");
            var draft_paths = [_]D.Path{draft_image};
            var preview_playlist = Catalog.Playlist.init(std.testing.allocator);
            try preview_playlist.reset(if (status == .empty) &.{} else &draft_paths, draft.order, 99, .{});
            var preview: Runtime = .{ .gpa = std.testing.allocator, .worker = &preview_worker, .config = draft, .playlist = preview_playlist, .image = .{ .rgba = &rgba, .width = 1, .height = 1 }, .path = baseline.current };
            defer preview.playlist.?.deinit();
            preview.scan_needed = status == .scanning;
            preview.config.seed = 99;
            if (status == .ready or status == .corrupt) {
                preview.config.current = draft_image;
                preview.path = draft_image;
            }
            if (status == .corrupt) preview.error_message = "invalid image";
            var controller = testController();
            controller.visible = true;
            controller.live = baseline;
            controller.state = UI.State.init(baseline);
            controller.state.draft = draft;
            controller.preview = &preview;
            controller.playback_runtime = &live_runtime;
            controller.preview_follows_live = false;
            // Queue behind an existing metadata save; no writer or real files are used.
            controller.active = .playback;
            controller.consume(command, 100);
            try std.testing.expectEqual(command.toggle_pause, live_runtime.config.paused);
            if (command.previous or command.next) try std.testing.expectEqualStrings(live_paths[1].slice(), live_runtime.config.current.slice());
            try std.testing.expect(controller.state.draft.eql(draft));
            try std.testing.expect(controller.state.dirty());
            try std.testing.expect(!controller.preview_follows_live);
            try std.testing.expectEqualStrings(draft.path.slice(), preview.config.path.slice());
            try std.testing.expectEqual(status == .ready, controller.draftSourceValidated());
            controller.requestApply();
            if (status == .ready) {
                const applied = controller.pending_apply.?.config;
                try std.testing.expectEqualStrings(draft.path.slice(), applied.path.slice());
                try std.testing.expectEqualStrings(draft_image.slice(), applied.current.slice());
                try std.testing.expectEqual(@as(u64, 99), applied.seed);
                try std.testing.expectEqual(live_runtime.config.paused, applied.paused);
                controller.pending_apply = null;
            } else try std.testing.expect(controller.pending_apply == null);
            // Even a successful live A preview cannot validate draft B.
            preview.config = baseline;
            preview.path = baseline.current;
            preview.error_message = null;
            preview.scan_needed = false;
            try std.testing.expect(controller.imageAvailable());
            try std.testing.expect(!controller.draftSourceValidated());
            controller.requestApply();
            try std.testing.expect(controller.pending_apply == null);
            try std.testing.expect(controller.state.draft.eql(draft));
        }
    }
}
