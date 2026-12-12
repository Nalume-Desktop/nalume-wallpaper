//! Standalone wallpaper settings. The controller owns choosing, scanning, decoding,
//! playback and persistence; this module owns only a value draft and UI input.
const std = @import("std");
const dvui = @import("dvui");
const D = @import("../model/desktop_components.zig");
const Settings = @import("nalume_ui").settings;
const Controls = @import("nalume_ui").components;
const Design = @import("nalume_ui").design;
const Theme = @import("nalume_ui").theme;
const Layout = @import("layout.zig");
const C = &Theme.colors;
const Effects = D.Effects;
pub const Page = enum { wallpaper, effects };

pub const Preview = struct {
    ctx: *anyopaque,
    paint: *const fn (ctx: *anyopaque, rect: dvui.RectScale) void,
};

/// Applied desktop playback, independent of the editable source and preview.
pub const Playback = struct {
    kind: D.WallpaperKind = .image,
    count: usize = 0,
    paused: bool = false,
    rotate: bool = true,
    available: bool = false,
    busy: bool = false,
    source_differs: bool = false,
    remaining_seconds: ?u32 = null,
};

/// Borrowed strings and callback are valid for the duration of render only.
/// playlist_index is zero based; null means no current image. Source counts/status
/// describe the current draft; playback describes the independently applied source.
pub const Model = struct {
    width: f32,
    height: f32,
    saving: bool = false,
    discard_confirmation: bool = false,
    picking: bool = false,
    scanning: bool = false,
    error_message: ?[]const u8 = null,
    can_reload: bool = false,
    source_error: ?[]const u8 = null,
    image_filename: []const u8 = "",
    image_path: []const u8 = "",
    image_available: bool = false,
    /// Successfully decoded source identity, independent of any live preview.
    validated_source: ?D.Wallpaper = null,
    playlist_count: usize = 0,
    playlist_index: ?usize = null,
    remaining_seconds: ?u32 = null,
    preview: ?Preview = null,
    effect_previewing: bool = false,
    playback: ?Playback = null,
    theme: Theme.Config = .{},
    reduced_motion: bool = false,
};

/// Setting edits concern state.draft. Playback commands act immediately on the
/// applied playlist; cancel does not undo them. The controller owns dirty discard.
/// config_changed reports setting changes, excluding playback current/seed/paused.
pub const Result = struct {
    choose_image: bool = false,
    choose_folder: bool = false,
    previous: bool = false,
    next: bool = false,
    toggle_pause: bool = false,
    preview_effect: ?Effects.Kind = null,
    apply: bool = false,
    reload: bool = false,
    cancel: bool = false,
    config_changed: bool = false,
};

const preset_seconds = [_]u32{ 60, 300, 900, 1800, 3600 };
const preset_names = [_][]const u8{ "1 分钟", "5 分钟", "15 分钟", "30 分钟", "1 小时", "自定义…" };
const unit_names = [_][]const u8{ "秒", "分钟", "小时" };
const unit_seconds = [_]u32{ 1, 60, 3600 };

pub const State = struct {
    page: Page = .wallpaper,
    error_notice: @import("error_dialog.zig").State = .{},
    effect_preview_kind: Effects.Kind = .fade,
    effect_duration_text: [32]u8 = @splat(0),
    effect_duration_invalid: bool = false,
    effect_fixed_adjusted: bool = false,
    initial: D.Wallpaper = .{},
    draft: D.Wallpaper = .{},
    observed: D.Wallpaper = .{},
    image_path: D.Path = .{},
    folder_path: D.Path = .{},
    interval_preset: usize = 2,
    interval_unit: usize = 1,
    interval_text: [32]u8 = @splat(0),
    interval_invalid: bool = false,
    picker_trigger: ?dvui.Id = null,
    was_picking: bool = false,

    pub fn init(config: D.Wallpaper) State {
        var state: State = .{ .initial = config, .draft = config, .observed = config };
        state.rememberPath();
        state.syncInterval();
        state.syncEffectDuration();
        return state;
    }

    /// Adopt a save receipt (draft == config) or update a clean editor. Unapplied
    /// edits survive unrelated external updates. For an explicit discard/reload,
    /// replace the state with State.init(config) after controller confirmation.
    pub fn sync(self: *State, config: D.Wallpaper) void {
        if (equal(self.initial, config)) return;
        if (self.dirty() and !equal(self.draft, config)) return;
        self.initial = config;
        self.draft = config;
        self.observed = config;
        self.rememberPath();
        self.syncInterval();
        self.syncEffectDuration();
    }

    pub fn dirty(self: *const State) bool {
        return self.effect_duration_invalid or !equal(self.initial, self.draft);
    }

    pub fn restoreDefaults(self: *State) void {
        self.rememberPath();
        self.draft = .{};
        self.syncInterval();
        self.syncEffectDuration();
        self.effect_fixed_adjusted = false;
    }

    fn rememberPath(self: *State) void {
        switch (self.draft.kind) {
            .image => self.image_path = self.draft.path,
            .folder => self.folder_path = self.draft.path,
        }
    }

    fn chooseSource(self: *State, kind: D.WallpaperKind) void {
        if (self.draft.kind == kind) return;
        self.rememberPath();
        self.draft.kind = kind;
        self.draft.path = switch (kind) {
            .image => self.image_path,
            .folder => self.folder_path,
        };
        self.draft.current = .{};
    }

    fn syncInterval(self: *State) void {
        self.interval_preset = preset_seconds.len;
        for (preset_seconds, 0..) |seconds, index| {
            if (seconds == self.draft.interval_seconds) self.interval_preset = index;
        }
        const seconds = self.draft.interval_seconds;
        self.interval_unit = if (seconds != 0 and seconds % 3600 == 0) 2 else if (seconds != 0 and seconds % 60 == 0) 1 else 0;
        @memset(&self.interval_text, 0);
        _ = std.fmt.bufPrint(&self.interval_text, "{d}", .{seconds / unit_seconds[self.interval_unit]}) catch unreachable;
        self.interval_invalid = seconds == 0;
    }

    fn updateInterval(self: *State) void {
        const text = std.mem.sliceTo(&self.interval_text, 0);
        const value = std.fmt.parseFloat(f64, text) catch {
            self.interval_invalid = true;
            return;
        };
        const seconds = value * @as(f64, @floatFromInt(unit_seconds[self.interval_unit]));
        self.interval_invalid = !std.math.isFinite(seconds) or seconds < 1 or seconds > std.math.maxInt(u32);
        if (!self.interval_invalid) self.draft.interval_seconds = @intFromFloat(@ceil(seconds));
    }
    fn syncEffectDuration(self: *State) void {
        @memset(&self.effect_duration_text, 0);
        _ = std.fmt.bufPrint(&self.effect_duration_text, "{d}", .{self.draft.effects.duration_ms}) catch unreachable;
        self.effect_duration_invalid = self.draft.effects.duration_ms < 100 or self.draft.effects.duration_ms > 2000;
    }

    fn updateEffectDuration(self: *State) void {
        const value = std.fmt.parseInt(u32, std.mem.sliceTo(&self.effect_duration_text, 0), 10) catch {
            self.effect_duration_invalid = true;
            return;
        };
        self.effect_duration_invalid = value < 100 or value > 2000;
        if (!self.effect_duration_invalid) self.draft.effects.duration_ms = value;
    }

    fn repairFixedEffect(self: *State) void {
        if (effectContains(self.draft.effects, self.draft.effects.fixed)) return;
        for (effect_kinds) |kind| {
            if (effectContains(self.draft.effects, kind)) {
                self.draft.effects.fixed = kind;
                self.effect_fixed_adjusted = true;
                return;
            }
        }
    }
};

fn equal(a: D.Wallpaper, b: D.Wallpaper) bool {
    return a.kind == b.kind and a.fitting == b.fitting and
        std.mem.eql(u8, a.path.slice(), b.path.slice()) and
        a.recursive == b.recursive and a.rotate == b.rotate and
        a.interval_seconds == b.interval_seconds and a.order == b.order and
        a.@"resume" == b.@"resume" and
        a.effects.eql(b.effects);
}

const font = Theme.font;

fn tag(comptime value: []const u8) ?[]const u8 {
    return if (@import("builtin").is_test) value else null;
}

fn label(src: std.builtin.SourceLocation, value: []const u8, rect: dvui.Rect, color: dvui.Color, role: Theme.Role, bold: bool) void {
    Controls.text(src, value, color, .{ .rect = rect, .font = font(role).withWeight(if (bold) .bold else .normal), .padding = .{}, .margin = .{} });
}

fn paragraph(src: std.builtin.SourceLocation, value: []const u8, rect: dvui.Rect, color: dvui.Color) void {
    var text = dvui.textLayout(src, .{ .process_events_in_deinit = false }, .{ .rect = rect, .font = font(.caption), .padding = .{}, .margin = .{}, .color_text = .{ .color = color }, .background = false });
    text.addText(value, .{});
    text.deinit();
}

fn action(src: std.builtin.SourceLocation, name: []const u8, rect: dvui.Rect, enabled: bool, tone: Controls.Tone, opts: dvui.Options) bool {
    return Controls.button(src, name, .{ .enabled = enabled, .tone = tone }, @as(dvui.Options, .{ .rect = rect, .font = font(.body), .min_size_content = .{}, .padding = .{ .x = 12, .w = 12 }, .margin = .{} }).override(opts));
}

fn surface(src: std.builtin.SourceLocation, rect: dvui.Rect, test_tag: ?[]const u8) *dvui.BoxWidget {
    return Settings.card(src, .{ .rect = rect, .tag = test_tag });
}

/// Arrow keys move selection and focus together. Buttons retain native pointer,
/// Enter/Space and accessibility handling; the group has one keyboard tab stop.
fn option(src: std.builtin.SourceLocation, name: []const u8, rect: dvui.Rect, selected: bool, enabled: bool, index: usize, count: usize, tab_index: u16, test_tag: ?[]const u8, fitting: ?D.Fitting) ?usize {
    var button: dvui.ButtonWidget = undefined;
    button.init(src, .{}, .{ .id_extra = index, .rect = rect, .role = .radio_button, .label = .{ .text = name }, .tab_index = if (!enabled or !selected) 0 else tab_index, .padding = .{}, .margin = .{}, .border = .{}, .corners = .all(Theme.radii.control), .background = true, .color_fill = .{ .color = if (selected) C.selected else C.input }, .color_fill_hover = .{ .color = if (enabled) C.raised else C.input }, .color_fill_press = .{ .color = C.selected }, .tag = test_tag });
    defer button.deinit();
    var chosen: ?usize = null;
    if (enabled) {
        for (dvui.events()) |*event| {
            if (!dvui.eventMatchSimple(event, button.data()) or event.evt != .key or event.evt.key.action == .up) continue;
            const next: usize = switch (event.evt.key.code) {
                .left, .up => (index + count - 1) % count,
                .right, .down => (index + 1) % count,
                .home => 0,
                .end => count - 1,
                else => continue,
            };
            chosen = next;
            event.handle(@src(), button.data());
        }
        button.processEvents();
    }
    if (button.data().accesskit_node()) |node| {
        dvui.AccessKit.nodeSetToggled(node, if (selected) .ak_true else .ak_false);
        if (!enabled) dvui.AccessKit.nodeSetDisabled(node);
    }
    button.drawBackground();
    const color = if (enabled and selected) C.accent else C.muted;
    if (fitting) |value| {
        fittingDiagram(value, rect.w, color);
        dvui.labelNoFmt(@src(), name, .{ .align_x = 0.5, .align_y = 0.5 }, .{ .rect = .{ .y = 32, .w = rect.w, .h = 26 }, .font = font(.caption).withWeight(if (selected) .bold else .normal), .padding = .{}, .margin = .{}, .color_text = .{ .color = color }, .role = .none });
    } else {
        dvui.labelNoFmt(@src(), name, .{ .align_x = 0.5, .align_y = 0.5 }, .{ .rect = .{ .w = rect.w, .h = rect.h }, .font = font(.body).withWeight(if (selected) .bold else .normal), .padding = .{}, .margin = .{}, .color_text = .{ .color = color }, .role = .none });
    }
    button.drawFocus();
    if (chosen) |value| return value;
    return if (enabled and button.clicked()) index else null;
}

fn fittingDiagram(value: D.Fitting, width: f32, color: dvui.Color) void {
    var screen = dvui.box(@src(), .{}, .{ .rect = .{ .x = (width - 32) / 2, .y = 8, .w = 32, .h = 20 }, .padding = .all(2), .margin = .{}, .background = true, .corners = .all(2), .color_fill = .{ .color = C.input }, .role = .none });
    defer screen.deinit();
    switch (value) {
        .fill, .stretch => {
            var image = dvui.box(@src(), .{}, .{ .rect = .{ .w = 28, .h = 16 }, .padding = .{}, .margin = .{}, .background = true, .color_fill = .{ .color = color }, .role = .none });
            image.deinit();
        },
        .fit, .center => {
            var image = dvui.box(@src(), .{}, .{ .rect = if (value == .fit) .{ .y = 3, .w = 28, .h = 10 } else .{ .x = 8, .y = 4, .w = 12, .h = 8 }, .padding = .{}, .margin = .{}, .background = true, .color_fill = .{ .color = color }, .role = .none });
            image.deinit();
        },
        .tile => for (0..6) |i| {
            var image = dvui.box(@src(), .{}, .{ .id_extra = i, .rect = .{ .x = @as(f32, @floatFromInt(i % 3)) * 10, .y = @as(f32, @floatFromInt(i / 3)) * 9, .w = 8, .h = 7 }, .padding = .{}, .margin = .{}, .background = true, .color_fill = .{ .color = color }, .role = .none });
            image.deinit();
        },
    }
}

fn focusChoice(src: std.builtin.SourceLocation, ids: []const dvui.Id, choice: ?usize) void {
    _ = src;
    if (choice) |index| dvui.focusWidget(ids[index], null, null);
}

fn sources(state: *State, rect: dvui.Rect, enabled: bool) void {
    var row = dvui.box(@src(), .{}, .{ .rect = rect, .padding = .all(4), .margin = .{}, .role = .radio_group, .label = .{ .text = "壁纸来源" }, .background = true, .color_fill = .{ .color = C.input }, .corners = .all(Theme.radii.control) });
    defer row.deinit();
    const names = [_][]const u8{ "图片", "文件夹" };
    const kinds = [_]D.WallpaperKind{ .image, .folder };
    const tags = [_]?[]const u8{ tag("wallpaper-source-image"), tag("wallpaper-source-folder") };
    const width = @max(0, rect.w - 8) / 2;
    var next: ?usize = null;
    var ids: [2]dvui.Id = undefined;
    for (names, kinds, 0..) |name, kind, i| {
        const location = @src();
        ids[i] = dvui.parentGet().extendId(location, i);
        if (option(location, name, .{ .x = width * @as(f32, @floatFromInt(i)), .w = width, .h = rect.h - 8 }, state.draft.kind == kind, enabled, i, names.len, 10, tags[i], null)) |choice| next = choice;
    }
    if (next) |choice| state.chooseSource(kinds[choice]);
    focusChoice(@src(), &ids, next);
}

fn fittingPanel(state: *State, rect: dvui.Rect, enabled: bool) void {
    var card = surface(@src(), rect, tag("wallpaper-fitting"));
    defer card.deinit();
    const width = @max(0, rect.w - 32);
    var group = dvui.box(@src(), .{}, .{ .rect = .{ .w = width, .h = 64 }, .padding = .{}, .margin = .{}, .role = .radio_group, .label = .{ .text = "屏幕适配" } });
    const values = [_]D.Fitting{ .fill, .fit, .stretch, .center, .tile };
    const names = [_][]const u8{ "填充", "适应", "拉伸", "居中", "平铺" };
    const tags = [_]?[]const u8{ tag("wallpaper-fit-fill"), tag("wallpaper-fit-fit"), tag("wallpaper-fit-stretch"), tag("wallpaper-fit-center"), tag("wallpaper-fit-tile") };
    var next: ?usize = null;
    var ids: [5]dvui.Id = undefined;
    const step = width / 5;
    for (values, names, 0..) |value, name, i| {
        const location = @src();
        ids[i] = dvui.parentGet().extendId(location, i);
        if (option(location, name, .{ .x = step * @as(f32, @floatFromInt(i)), .w = @max(0, step - 4), .h = 64 }, state.draft.fitting == value, enabled, i, values.len, 50, tags[i], value)) |choice| next = choice;
    }
    if (next) |choice| state.draft.fitting = values[choice];
    focusChoice(@src(), &ids, next);
    group.deinit();
}

fn previewPanel(state: *State, model: Model, result: *Result, rect: dvui.Rect) void {
    var card = surface(@src(), rect, tag("wallpaper-preview-card"));
    defer card.deinit();
    const width = @max(0, rect.w - 32);
    const image_h = width * 9 / 16;
    const showing_applied = if (model.playback) |playback| playback.source_differs else false;
    var image = dvui.box(@src(), .{}, .{ .rect = .{ .w = width, .h = image_h }, .padding = .{}, .margin = .{}, .corners = .all(Theme.radii.control), .background = true, .color_fill = .{ .color = C.input }, .role = .image, .label = .{ .text = if ((state.draft.path.len > 0 or showing_applied) and model.image_filename.len > 0) model.image_filename else "壁纸预览" }, .tag = tag("wallpaper-preview") });
    const rs = image.data().contentRectScale();
    const previous_clip = dvui.clip(rs.r);
    if ((state.draft.path.len != 0 or showing_applied) and model.image_available and model.preview != null) {
        const preview = model.preview.?;
        preview.paint(preview.ctx, rs);
    } else {
        const message = if (model.scanning) "正在扫描图片…" else if (model.source_error != null) "图片暂不可用" else if (state.draft.path.len == 0) "选择图片或文件夹后可预览" else if (state.draft.kind == .folder and model.playlist_count == 0) "此文件夹没有可用图片" else "正在载入预览…";
        dvui.labelNoFmt(@src(), message, .{ .align_x = 0.5, .align_y = 0.5 }, .{ .rect = .{ .w = width, .h = image_h }, .font = font(.body), .padding = .all(8), .color_text = .{ .color = C.muted } });
    }
    dvui.clipSet(previous_clip);
    image.deinit();
    const filename = if (state.draft.path.len == 0 and !showing_applied) "尚无可预览图片" else if (model.image_filename.len > 0) model.image_filename else if (model.image_path.len > 0) basename(model.image_path) else if (state.draft.kind == .image and state.draft.path.len > 0) basename(state.draft.path.slice()) else "尚无可预览图片";
    label(@src(), filename, .{ .y = image_h + 16, .w = width, .h = 24 }, C.text, .section, true);
    var buffer: [128]u8 = undefined;
    const position = if (state.draft.kind == .folder and model.playlist_index != null and model.playlist_index.? < model.playlist_count)
        std.fmt.bufPrint(&buffer, "第 {d} 张 / 共 {d} 张", .{ model.playlist_index.? + 1, model.playlist_count }) catch unreachable
    else if (state.draft.kind == .folder and model.scanning) "正在更新图片集合…" else if (state.draft.kind == .folder) "尚未开始播放" else if (state.draft.path.len != 0) "单张图片" else "尚未选择图片";
    const playback: Playback = model.playback orelse .{ .kind = state.draft.kind, .count = model.playlist_count, .paused = state.draft.paused, .rotate = state.draft.rotate, .available = model.image_available and model.source_error == null, .busy = model.scanning, .remaining_seconds = model.remaining_seconds };
    label(@src(), if (playback.source_differs) "正在播放已应用的来源" else position, .{ .y = image_h + 48, .w = width, .h = 20 }, C.muted, .caption, false);
    const can_play = playback.kind == .folder and !model.saving and !model.picking and !playback.busy;
    const step = (width - 24) / 3;
    if (action(@src(), "上一张", .{ .y = image_h + 84, .w = step, .h = 40 }, can_play and playback.count > 1, .neutral, .{ .tab_index = 60, .tag = tag("wallpaper-previous") })) result.previous = true;
    if (action(@src(), if (playback.paused) "继续" else "暂停", .{ .x = step + 12, .y = image_h + 84, .w = step, .h = 40 }, can_play and playback.rotate and playback.count > 1, .neutral, .{ .tab_index = 61, .tag = tag("wallpaper-pause") })) result.toggle_pause = true;
    if (action(@src(), "下一张", .{ .x = 2 * (step + 12), .y = image_h + 84, .w = step, .h = 40 }, can_play and playback.count > 1, .neutral, .{ .tab_index = 62, .tag = tag("wallpaper-next") })) result.next = true;
    const timing = if (playback.kind != .folder) "" else if (playback.busy) "正在更新播放列表…" else if (playback.count <= 1) "至少需要两张图片" else if (!playback.rotate) "自动轮换已关闭" else if (playback.paused) "已暂停" else if (playback.remaining_seconds) |seconds|
        std.fmt.bufPrint(&buffer, "下一次切换：{d} 分 {d:0>2} 秒后", .{ seconds / 60, seconds % 60 }) catch unreachable
    else
        "等待播放状态…";
    if (playback.kind == .folder) paragraph(@src(), timing, .{ .y = image_h + 140, .w = width, .h = 24 }, C.muted);
}

fn basename(path: []const u8) []const u8 {
    const index = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return if (index + 1 < path.len) path[index + 1 ..] else path;
}

/// Fit both ends without splitting UTF-8. The accessible label and clipboard
/// payload retain the full system-returned path.
fn middlePath(path: []const u8, width: f32, buffer: *[4096]u8) []const u8 {
    const face = font(.body);
    if (face.textSize(path).w <= width or path.len < 8) return path;
    var left: usize = 0;
    var right = path.len;
    var take_left = true;
    while (left < right) {
        var next_left = left;
        var next_right = right;
        if (take_left) {
            next_left += 1;
            while (next_left < right and path[next_left] & 0xc0 == 0x80) next_left += 1;
        } else {
            next_right -= 1;
            while (next_right > left and path[next_right] & 0xc0 == 0x80) next_right -= 1;
        }
        const candidate = std.fmt.bufPrint(buffer, "{s}…{s}", .{ path[0..next_left], path[next_right..] }) catch break;
        if (face.textSize(candidate).w > width) break;
        left = next_left;
        right = next_right;
        take_left = !take_left;
    }
    return std.fmt.bufPrint(buffer, "{s}…{s}", .{ path[0..left], path[right..] }) catch "…";
}

fn readonlyPath(path: []const u8, rect: dvui.Rect) void {
    var buffer: [4096]u8 = undefined;
    const value = if (path.len == 0) "尚未选择" else middlePath(path, @max(0, rect.w - 24), &buffer);
    var widget: dvui.ButtonWidget = undefined;
    widget.init(@src(), .{}, .{ .rect = rect, .label = .{ .text = if (path.len == 0) "尚未选择路径" else path }, .role = .text_input, .tab_index = 23, .padding = .all(12), .margin = .{}, .border = .{}, .corners = .all(Theme.radii.control), .background = true, .color_fill = .{ .color = C.input }, .tag = tag("wallpaper-path") });
    defer widget.deinit();
    widget.processEvents();
    widget.drawBackground();
    if (widget.data().accesskit_node()) |node| {
        dvui.AccessKit.nodeSetReadOnly(node);
        dvui.AccessKit.nodeSetValueWithLength(node, path.ptr, path.len);
    }
    Controls.text(@src(), value, if (path.len == 0) C.muted else C.text, .{ .rect = .{ .w = @max(0, rect.w - 24), .h = 20 }, .font = font(.body), .padding = .{}, .margin = .{}, .role = .none });
    widget.drawFocus();
    // Use DVUI's standard clipboard operation, just like native text selection.
    if (widget.clicked() and path.len > 0) dvui.clipboardTextSet(path);
    if (path.len > 0) dvui.tooltip(@src(), .{ .active_rect = widget.data().rectScale().r, .position = .vertical }, "{s}\n点击复制完整路径", .{path}, .{ .font = font(.caption), .max_size_content = .width(520) });
}

fn sourcePanel(state: *State, model: Model, result: *Result, rect: dvui.Rect) void {
    var card = surface(@src(), rect, tag("wallpaper-source-card"));
    defer card.deinit();
    const width = @max(0, rect.w - 32);
    const folder = state.draft.kind == .folder;
    const choose_label = if (folder) "选择文件夹…" else "选择图片…";
    {
        var trigger: dvui.WidgetData = undefined;
        if (action(@src(), choose_label, .{ .w = width, .h = 40 }, !model.saving and !model.picking, .neutral, .{ .tab_index = 20, .tag = tag("wallpaper-choose"), .data_out = &trigger })) {
            if (folder) result.choose_folder = true else result.choose_image = true;
            state.picker_trigger = trigger.id;
        }
    }
    readonlyPath(state.draft.path.slice(), .{ .y = 56, .w = width, .h = 44 });
    if (folder) {
        if (Controls.switchRow(@src(), "包含子文件夹", state.draft.recursive, !model.saving and !model.picking, .{ .rect = .{ .y = 112, .w = width, .h = 36 }, .tab_index = 24, .tag = tag("wallpaper-recursive") })) |value| state.draft.recursive = value;
    }
    var buffer: [80]u8 = undefined;
    const status = if (model.picking) "等待系统选择器…" else if (model.scanning and folder) "正在扫描图片…" else if (state.draft.path.len == 0) (if (folder) "尚未选择文件夹" else "尚未选择图片") else if (folder) (if (model.playlist_count == 0) "文件夹中没有可用图片" else std.fmt.bufPrint(&buffer, "{d} 张可用图片", .{model.playlist_count}) catch unreachable) else if (model.image_available) "图片已就绪" else "正在载入图片…";
    const status_y: f32 = if (folder) 160 else 112;
    label(@src(), status, .{ .y = status_y, .w = width, .h = 24 }, C.muted, .caption, false);
}

fn select(src: std.builtin.SourceLocation, names: []const []const u8, choice: *usize, rect: dvui.Rect, enabled: bool, name: []const u8, tab_index: u16, test_tag: ?[]const u8) bool {
    const opts: dvui.Options = .{ .rect = rect, .font = font(.body), .min_size_content = .{}, .padding = .all(10), .margin = .{}, .border = .{}, .label = .{ .text = name }, .tab_index = if (enabled) tab_index else 0, .tag = test_tag };
    if (enabled) return Controls.select(src, names, choice, opts);
    Controls.text(src, names[@min(choice.*, names.len - 1)], C.muted, Controls.inputOptions(opts));
    return false;
}

fn rotationPanel(state: *State, model: Model, rect: dvui.Rect) void {
    var card = surface(@src(), rect, tag("wallpaper-rotation"));
    defer card.deinit();
    const width = @max(0, rect.w - 32);
    const compact = width < 400;
    const enabled = state.draft.kind == .folder and !model.saving and !model.picking;
    if (Controls.switchRow(@src(), "自动轮换", state.draft.rotate, enabled, .{ .rect = .{ .w = width, .h = 36 }, .tab_index = 30, .font = font(.section).withWeight(.bold), .tag = tag("wallpaper-rotate") })) |value| state.draft.rotate = value;
    var divider = dvui.box(@src(), .{}, .{ .rect = .{ .y = 48, .w = width, .h = 1 }, .padding = .{}, .margin = .{}, .background = true, .color_fill = .{ .color = C.divider }, .role = .none });
    divider.deinit();
    label(@src(), "切换间隔", .{ .y = 64, .w = if (compact) width else @max(0, width - 240), .h = 40 }, if (enabled) C.text else C.muted, .body, true);
    if (select(@src(), &preset_names, &state.interval_preset, .{ .x = if (compact) 0 else @max(0, width - 224), .y = if (compact) 104 else 64, .w = if (compact) width else 224, .h = 40 }, enabled and state.draft.rotate, "切换间隔", 31, tag("wallpaper-interval"))) {
        if (state.interval_preset < preset_seconds.len) {
            state.draft.interval_seconds = preset_seconds[state.interval_preset];
            state.syncInterval();
        }
    }
    const compact_offset: f32 = if (compact) 48 else 0;
    const custom = state.interval_preset == preset_seconds.len;
    const custom_offset: f32 = if (custom) 80 else 0;
    if (custom) {
        const input_rect: dvui.Rect = .{ .y = 116 + compact_offset, .w = @max(0, width - 120), .h = 40 };
        if (enabled and state.draft.rotate) {
            const entry = Controls.textEntry(@src(), .{ .buffer = &state.interval_text, .placeholder = "正数" }, .{ .rect = input_rect, .font = font(.body), .padding = .all(10), .margin = .{}, .border = .all(1), .color_border = .{ .color = if (state.interval_invalid) C.warning else C.border }, .tab_index = 32, .label = .{ .text = "自定义切换间隔，正数" }, .tag = tag("wallpaper-interval-custom") });
            if (entry.changed) state.updateInterval();
        } else Controls.text(@src(), std.mem.sliceTo(&state.interval_text, 0), C.muted, Controls.inputOptions(.{ .rect = input_rect, .font = font(.body), .padding = .all(10), .margin = .{} }));
        if (select(@src(), &unit_names, &state.interval_unit, .{ .x = @max(0, width - 108), .y = 116 + compact_offset, .w = 108, .h = 40 }, enabled and state.draft.rotate, "间隔单位", 33, tag("wallpaper-interval-unit"))) state.updateInterval();
        if (state.interval_invalid) label(@src(), "请输入至少 1 秒且不溢出的正数间隔。", .{ .y = 160 + compact_offset, .w = width, .h = 24 }, C.warning, .caption, false);
    }
    const order_y = 128 + compact_offset + custom_offset;
    label(@src(), "轮换顺序", .{ .y = order_y, .w = if (compact) width else @max(0, width - 348), .h = 40 }, if (enabled) C.text else C.muted, .body, true);
    const group_width = if (compact) width else @min(width, 332);
    var group = dvui.box(@src(), .{}, .{ .rect = .{ .x = if (compact) 0 else width - group_width, .y = order_y + (if (compact) @as(f32, 40) else 0), .w = group_width, .h = 40 }, .padding = .all(4), .margin = .{}, .background = true, .color_fill = .{ .color = C.input }, .corners = .all(Theme.radii.control), .role = .radio_group, .label = .{ .text = "轮换顺序" } });
    const orders = [_]D.WallpaperOrder{ .sequential, .random };
    const names = [_][]const u8{ "顺序", "随机" };
    const tags = [_]?[]const u8{ tag("wallpaper-order-sequential"), tag("wallpaper-order-random") };
    var next: ?usize = null;
    var ids: [2]dvui.Id = undefined;
    for (orders, names, 0..) |order, name, i| {
        const location = @src();
        ids[i] = dvui.parentGet().extendId(location, i);
        const w = (group_width - 8) / 2;
        if (option(location, name, .{ .x = w * @as(f32, @floatFromInt(i)), .w = w, .h = 32 }, state.draft.order == order, enabled, i, 2, 34, tags[i], null)) |choice| next = choice;
    }
    if (next) |choice| state.draft.order = orders[choice];
    focusChoice(@src(), &ids, next);
    group.deinit();
    const order_extra: f32 = if (compact) 40 else 0;
    const resume_y = 180 + compact_offset + custom_offset + order_extra;
    if (Controls.switchRow(@src(), "登录后继续上次播放", state.draft.@"resume", enabled, .{ .rect = .{ .y = resume_y, .w = width, .h = 36 }, .tab_index = 35, .tag = tag("wallpaper-resume") })) |value| state.draft.@"resume" = value;
}

const effect_kinds = [_]Effects.Kind{ .fade, .wipe, .slide, .zoom, .focus, .circle, .pixelate, .dissolve, .ripple, .refraction };
const effect_modes = [_]Effects.Mode{ .none, .fixed, .sequential, .random };
const effect_mode_names = [_][]const u8{ "无动画", "固定", "顺序", "随机" };

fn effectContains(config: Effects.Config, kind: Effects.Kind) bool {
    return config.contains(kind);
}

fn effectTag(comptime prefix: []const u8, kind: Effects.Kind) ?[]const u8 {
    if (!@import("builtin").is_test) return null;
    return std.fmt.allocPrint(dvui.currentWindow().arena(), "wallpaper-effects-" ++ prefix ++ "-{s}", .{@tagName(kind)}) catch unreachable;
}

fn effectModeName(mode: Effects.Mode) []const u8 {
    return switch (mode) {
        .none => "无动画",
        .fixed => "固定",
        .sequential => "顺序",
        .random => "随机",
    };
}

fn effectsEntry(state: *State, model: Model, rect: dvui.Rect) void {
    var buffer: [160]u8 = undefined;
    const summary = std.fmt.bufPrint(&buffer, "切换效果    {s} · {d} 种效果 · {d} ms", .{ effectModeName(state.draft.effects.mode), @popCount(state.draft.effects.pool & Effects.all_mask), state.draft.effects.duration_ms }) catch unreachable;
    if (action(@src(), summary, rect, !model.saving and !model.picking, .neutral, .{ .tab_index = 11, .tag = tag("wallpaper-effects-entry") })) state.page = .effects;
}

fn effectDuration(state: *State, rect: dvui.Rect, enabled: bool) void {
    if (!enabled) {
        var field = dvui.box(@src(), .{}, Controls.inputOptions(.{ .rect = rect, .font = font(.body), .padding = .all(10), .margin = .{}, .tag = tag("wallpaper-effects-duration"), .role = .text_input, .label = .{ .text = "过渡时长（毫秒），当前禁用" } }));
        defer field.deinit();
        const value = std.mem.sliceTo(&state.effect_duration_text, 0);
        if (field.data().accesskit_node()) |node| {
            dvui.AccessKit.nodeSetDisabled(node);
            dvui.AccessKit.nodeSetReadOnly(node);
            dvui.AccessKit.nodeSetValueWithLength(node, value.ptr, value.len);
        }
        Controls.text(@src(), value, C.muted, .{ .rect = .{ .w = @max(0, rect.w - 20), .h = @max(0, rect.h - 20) }, .font = font(.body), .padding = .{}, .margin = .{}, .role = .none });
        return;
    }
    const entry = Controls.textEntry(@src(), .{ .buffer = &state.effect_duration_text, .placeholder = "100–2000", .step = stepEffectDuration }, .{ .rect = rect, .font = font(.body), .padding = .all(10), .margin = .{}, .color_border = .{ .color = if (state.effect_duration_invalid) C.warning else C.border }, .tab_index = 13, .tag = tag("wallpaper-effects-duration"), .label = .{ .text = "过渡时长，100 至 2000 毫秒，上下键步进 50 毫秒" } });
    if (entry.changed) state.updateEffectDuration();
}

fn stepEffectDuration(text: []const u8, direction: i32, scratch: []u8) ?[]const u8 {
    const current = std.fmt.parseInt(u32, text, 10) catch return null;
    if (current < 100 or current > 2000) return null;
    const next = @as(i64, current) + 50 * direction;
    if (next < 100 or next > 2000) return null;
    return std.fmt.bufPrint(scratch, "{d}", .{next}) catch null;
}

fn effectsPlaybackPanel(state: *State, model: Model, rect: dvui.Rect) void {
    var card = surface(@src(), rect, tag("wallpaper-effects-playback"));
    defer card.deinit();
    const width = @max(0, rect.w - 32);
    const compact = width < 864;
    const enabled = !model.saving and !model.picking;
    label(@src(), "效果播放", .{ .w = 80, .h = 40 }, C.text, .body, true);
    const group_w = if (compact) width else @min(400, width - 360);
    const group_y: f32 = if (compact) 40 else 0;
    var group = dvui.box(@src(), .{}, .{ .rect = .{ .x = if (compact) 0 else 80, .y = group_y, .w = group_w, .h = 40 }, .padding = .all(4), .margin = .{}, .background = true, .color_fill = .{ .color = C.input }, .corners = .all(Theme.radii.control), .role = .radio_group, .label = .{ .text = "效果播放方式" } });
    const tags = [_]?[]const u8{ tag("wallpaper-effects-mode-none"), tag("wallpaper-effects-mode-fixed"), tag("wallpaper-effects-mode-sequential"), tag("wallpaper-effects-mode-random") };
    var ids: [4]dvui.Id = undefined;
    var next: ?usize = null;
    for (effect_modes, effect_mode_names, 0..) |mode, name, i| {
        const location = @src();
        ids[i] = dvui.parentGet().extendId(location, i);
        const step = @max(0, group_w - 8) / 4;
        if (option(location, name, .{ .x = step * @as(f32, @floatFromInt(i)), .w = step, .h = 32 }, state.draft.effects.mode == mode, enabled, i, 4, 10, tags[i], null)) |choice| next = choice;
    }
    if (next) |choice| state.draft.effects.mode = effect_modes[choice];
    focusChoice(@src(), &ids, next);
    group.deinit();
    const duration_y: f32 = if (compact) 92 else 0;
    const duration_x: f32 = if (compact) 0 else width - 368;
    label(@src(), "过渡时长", .{ .x = duration_x, .y = duration_y, .w = 88, .h = 40 }, C.text, .body, true);
    effectDuration(state, .{ .x = duration_x + 96, .y = duration_y, .w = @min(120, @max(0, width - 156)), .h = 40 }, enabled and state.draft.effects.mode != .none);
    label(@src(), "毫秒", .{ .x = duration_x + @min(120, @max(0, width - 156)) + 108, .y = duration_y, .w = 48, .h = 40 }, C.muted, .caption, false);
    const help_y: f32 = if (compact) 144 else 56;
    if (state.draft.effects.mode == .fixed and state.draft.effects.pool & Effects.all_mask != 0) {
        var names: [10][]const u8 = undefined;
        var kinds: [10]Effects.Kind = undefined;
        var count: usize = 0;
        var choice: usize = 0;
        for (effect_kinds) |kind| {
            if (!effectContains(state.draft.effects, kind)) continue;
            if (state.draft.effects.fixed == kind) choice = count;
            names[count] = kind.label();
            kinds[count] = kind;
            count += 1;
        }
        label(@src(), "固定效果", .{ .y = help_y, .w = 80, .h = 36 }, C.muted, .caption, false);
        if (select(@src(), names[0..count], &choice, .{ .x = 88, .y = help_y, .w = @min(220, @max(0, width - 88)), .h = 36 }, enabled, "固定效果，选项来自效果池", 12, tag("wallpaper-effects-fixed"))) {
            state.draft.effects.fixed = kinds[choice];
            state.effect_fixed_adjusted = false;
        }
    }
    if (state.effect_duration_invalid) label(@src(), "请输入 100–2000 的整数毫秒。", .{ .y = help_y + (if (state.draft.effects.mode == .fixed) @as(f32, 44) else 0), .w = width, .h = 28 }, C.warning, .caption, false);
}

/// Small geometric diagrams use the existing semantic palette, with no font glyphs.
fn effectDiagram(kind: Effects.Kind) void {
    var tile = dvui.box(@src(), .{}, .{ .rect = .{ .x = 8, .y = 20, .w = 32, .h = 36 }, .padding = .{}, .margin = .{}, .background = true, .color_fill = .{ .color = C.raised }, .corners = .all(4), .role = .none });
    defer tile.deinit();
    const round = kind == .focus or kind == .circle or kind == .ripple;
    if (kind == .pixelate or kind == .dissolve) {
        for (0..6) |i| {
            var square = dvui.box(@src(), .{}, .{ .id_extra = i, .rect = .{ .x = 5 + @as(f32, @floatFromInt(i % 2)) * 12, .y = 5 + @as(f32, @floatFromInt(i / 2)) * 9, .w = if (kind == .dissolve) 3 else 8, .h = if (kind == .dissolve) 3 else 6 }, .padding = .{}, .margin = .{}, .background = true, .color_fill = .{ .color = if (i % 2 == 0) C.accent else C.muted }, .role = .none });
            square.deinit();
        }
    } else {
        var first = dvui.box(@src(), .{}, .{ .rect = .{ .x = if (round) 5 else 4, .y = if (round) 7 else 5, .w = if (round) 22 else 14, .h = if (round) 22 else 26 }, .padding = .{}, .margin = .{}, .background = true, .color_fill = .{ .color = if (round and kind != .circle) C.raised else C.muted }, .border = .all(if (kind == .ripple) 3 else 0), .color_border = .{ .color = C.accent }, .corners = .all(if (round) 12 else 2), .role = .none });
        first.deinit();
        if (!round or kind == .focus) {
            var second = dvui.box(@src(), .{}, .{ .rect = .{ .x = if (kind == .wipe) 15 else if (kind == .focus) 10 else 12, .y = if (kind == .focus) 12 else 8, .w = if (kind == .wipe) 3 else if (kind == .focus) 12 else 16, .h = if (kind == .focus) 12 else 24 }, .padding = .{}, .margin = .{}, .background = true, .color_fill = .{ .color = C.accent }, .corners = .all(if (kind == .focus) 8 else if (kind == .zoom) 4 else 2), .role = .none });
            second.deinit();
        }
    }
}

fn effectPoolItem(state: *State, kind: Effects.Kind, index: usize, rect: dvui.Rect, enabled: bool) void {
    const checked = effectContains(state.draft.effects, kind);
    const previewing = state.effect_preview_kind == kind;
    var row = dvui.box(@src(), .{}, .{ .id_extra = index, .rect = rect, .padding = .{}, .margin = .{}, .background = true, .color_fill = .{ .color = if (checked) C.selected else C.input }, .border = .all(1), .color_border = .{ .color = if (previewing) C.accent else if (checked) C.selected else C.input }, .corners = .all(Theme.radii.control), .role = .group, .label = .{ .text = kind.label() } });
    defer row.deinit();
    var check: dvui.ButtonWidget = undefined;
    check.init(@src(), .{}, .{ .rect = .{ .w = 36, .h = 70 }, .padding = .{}, .margin = .{}, .border = .{}, .background = false, .role = .check_box, .label = .{ .text = kind.label() }, .tab_index = if (enabled) @intCast(20 + index * 2) else 0, .tag = effectTag("select", kind) });
    if (enabled) check.processEvents();
    if (check.data().accesskit_node()) |node| {
        dvui.AccessKit.nodeSetToggled(node, if (checked) .ak_true else .ak_false);
        if (!enabled) dvui.AccessKit.nodeSetDisabled(node);
    }
    const rs = check.screenRectScale(.{ .x = 11, .y = 26, .w = 18, .h = 18 });
    dvui.checkmark(checked, false, rs, false, 0, .{ .corners = .all(3), .color_border = .{ .color = C.muted }, .color_fill = .{ .color = C.input }, .color_text = .{ .color = C.accent } });
    check.drawFocus();
    const changed = enabled and check.clicked();
    check.deinit();
    if (changed) {
        const previous_fixed = state.draft.effects.fixed;
        state.draft.effects.set(kind, !checked);
        if (state.draft.effects.fixed != previous_fixed) state.effect_fixed_adjusted = true;
    }
    var target: dvui.ButtonWidget = undefined;
    target.init(@src(), .{}, .{ .rect = .{ .x = 36, .w = @max(0, rect.w - 38), .h = 70 }, .padding = .{}, .margin = .{}, .background = false, .border = .{}, .role = .button, .label = .{ .text = if (previewing) std.fmt.allocPrint(dvui.currentWindow().arena(), "{s}，当前预览", .{kind.label()}) catch unreachable else kind.label() }, .tab_index = if (enabled) @intCast(21 + index * 2) else 0, .tag = effectTag("preview", kind) });
    if (enabled) target.processEvents() else if (target.data().accesskit_node()) |node| dvui.AccessKit.nodeSetDisabled(node);
    effectDiagram(kind);
    label(@src(), kind.label(), .{ .x = 48, .y = 10, .w = @max(0, rect.w - 96), .h = 24 }, C.text, .body, true);
    label(@src(), kind.description(), .{ .x = 48, .y = 38, .w = @max(0, rect.w - 96), .h = 22 }, C.muted, .caption, false);
    target.drawFocus();
    if (enabled and target.clicked()) state.effect_preview_kind = kind;
    target.deinit();
}

fn effectsPoolPanel(state: *State, model: Model, rect: dvui.Rect) void {
    var card = dvui.box(@src(), .{}, .{ .rect = rect, .padding = .all(Design.Space.card), .margin = .{}, .border = .{}, .background = true, .color_fill = .{ .color = C.surface }, .corners = .all(Theme.radii.surface), .role = .group, .label = .{ .text = "效果池，勾选加入效果，预览目标单独选择" }, .tag = tag("wallpaper-effects-pool") });
    defer card.deinit();
    const width = @max(0, rect.w - 32);
    const count = @popCount(state.draft.effects.pool & Effects.all_mask);
    const enabled = !model.saving and !model.picking;
    var buffer: [64]u8 = undefined;
    label(@src(), std.fmt.bufPrint(&buffer, "已选 {d} / 10", .{count}) catch unreachable, .{ .w = if (width < 440) width else @max(0, width - 180), .h = 32 }, C.muted, .caption, false);
    const compact = width < 440;
    const controls_y: f32 = if (compact) 36 else 0;
    if (action(@src(), "全选", .{ .x = if (compact) 0 else width - 164, .y = controls_y, .w = 72, .h = 32 }, enabled, .neutral, .{ .tab_index = 14, .tag = tag("wallpaper-effects-select-all") })) {
        state.draft.effects.pool = Effects.all_mask;
        state.repairFixedEffect();
    }
    if (action(@src(), "清空", .{ .x = if (compact) 84 else width - 80, .y = controls_y, .w = 80, .h = 32 }, enabled, .neutral, .{ .tab_index = 15, .tag = tag("wallpaper-effects-clear") })) state.draft.effects.pool = 0;
    const start_y: f32 = if (compact) 84 else 48;
    const columns: usize = if (width >= 620) 2 else 1;
    const cell_w = (width - @as(f32, @floatFromInt(columns - 1)) * 12) / @as(f32, @floatFromInt(columns));
    for (effect_kinds, 0..) |kind, i| effectPoolItem(state, kind, i, .{ .x = @as(f32, @floatFromInt(i % columns)) * (cell_w + 12), .y = start_y + @as(f32, @floatFromInt(i / columns)) * 80, .w = cell_w, .h = 72 }, enabled);
    const help_y = start_y + @as(f32, @floatFromInt((10 + columns - 1) / columns)) * 80 + 4;
    const updated_count = @popCount(state.draft.effects.pool & Effects.all_mask);
    const message: ?[]const u8 = if (updated_count == 0 and state.draft.effects.mode != .none) "至少选择一种效果，或选择无动画" else if (state.effect_fixed_adjusted and state.draft.effects.mode == .fixed and updated_count > 0) std.fmt.bufPrint(&buffer, "固定效果已改为：{s}", .{state.draft.effects.fixed.label()}) catch unreachable else null;
    if (message) |value| paragraph(@src(), value, .{ .y = help_y, .w = width, .h = 40 }, if (updated_count == 0) C.warning else C.muted);
}

fn effectsPreviewPanel(state: *State, model: Model, result: *Result, rect: dvui.Rect) void {
    var card = surface(@src(), rect, tag("wallpaper-effects-preview-card"));
    defer card.deinit();
    const width = @max(0, rect.w - 32);
    const image_h = width * 9 / 16;
    var image = dvui.box(@src(), .{}, .{ .rect = .{ .w = width, .h = image_h }, .padding = .{}, .margin = .{}, .background = true, .color_fill = .{ .color = C.input }, .corners = .all(Theme.radii.control), .role = .image, .label = .{ .text = "效果预览，仅在此窗口播放" }, .tag = tag("wallpaper-effects-preview") });
    const rs = image.data().contentRectScale();
    const previous_clip = dvui.clip(rs.r);
    if (state.draft.path.len != 0 and model.image_available and model.preview != null) {
        const preview = model.preview.?;
        preview.paint(preview.ctx, rs);
    } else dvui.labelNoFmt(@src(), if (state.draft.path.len == 0) "选择图片后可预览效果" else if (model.source_error != null) "图片暂不可用" else "正在载入预览…", .{ .align_x = 0.5, .align_y = 0.5 }, .{ .rect = .{ .w = width, .h = image_h }, .font = font(.body), .padding = .all(8), .color_text = .{ .color = C.muted } });
    dvui.clipSet(previous_clip);
    image.deinit();
    label(@src(), state.effect_preview_kind.label(), .{ .y = image_h + 16, .w = width, .h = 28 }, C.text, .section, true);
    const enabled = !model.saving and !model.picking and !model.scanning and !model.effect_previewing and !model.reduced_motion and state.draft.effects.mode != .none and !state.effect_duration_invalid and state.draft.path.len != 0 and model.image_available and model.source_error == null;
    if (action(@src(), if (model.effect_previewing) "正在预览…" else "预览效果", .{ .y = image_h + 56, .w = width, .h = 40 }, enabled, .neutral, .{ .tab_index = 60, .tag = tag("wallpaper-effects-play") })) result.preview_effect = state.effect_preview_kind;
    const status: ?[]const u8 = if (model.reduced_motion) "已启用减少动态效果" else if (state.draft.effects.mode == .none) "无动画模式" else null;
    if (status) |message| paragraph(@src(), message, .{ .y = image_h + 112, .w = width, .h = 40 }, C.muted);
}

fn effectsPage(state: *State, model: Model, result: *Result, margin: f32, inner_w: f32, footer_y: f32) void {
    const small = inner_w < 400;
    Settings.pageTitle(@src(), "切换效果", .{ .x = margin, .y = 24, .w = @max(0, inner_w - (if (small) @as(f32, 0) else 144)), .h = 36 });
    if (action(@src(), "返回壁纸", .{ .x = if (small) margin else model.width - margin - 120, .y = if (small) 72 else 24, .w = 120, .h = 36 }, !model.saving and !model.picking, .neutral, .{ .tab_index = 1, .tag = tag("wallpaper-effects-back") })) state.page = .wallpaper;
    const body_y: f32 = if (small) 128 else 80;
    var scroll = Layout.scroll(@src(), .{ .horizontal = .none, .vertical = .auto, .vertical_bar = .auto_overlay }, .{ .rect = .{ .x = margin, .y = body_y, .w = inner_w, .h = @max(0, footer_y - body_y - 20) }, .tag = tag("wallpaper-effects-scroll") });
    defer scroll.deinit();
    const wide = model.width >= 960;
    const left_w = if (wide) @min(328, (inner_w - 16) * 328 / 1016) else inner_w;
    const right_w = if (wide) inner_w - left_w - 16 else inner_w;
    const playback_h: f32 = (if (inner_w - 32 < 864) @as(f32, 176) else 88) + (if (state.draft.effects.mode == .fixed) @as(f32, 44) else 0) + (if (state.effect_duration_invalid) @as(f32, 36) else 0);
    const preview_h = @max(0, left_w - 32) * 9 / 16 + 184;
    const pool_width = @max(0, right_w - 32);
    const pool_h: f32 = 32 + (if (pool_width < 440) @as(f32, 84) else 48) + (if (pool_width >= 620) @as(f32, 400) else 800) + 48;
    const panels_y = playback_h + 16;
    const content_h = panels_y + (if (wide) @max(preview_h, pool_h) else preview_h + 16 + pool_h);
    var body = dvui.box(@src(), .{}, .{ .expand = .horizontal, .min_size_content = .{ .h = content_h }, .padding = .{}, .margin = .{} });
    defer body.deinit();
    effectsPlaybackPanel(state, model, .{ .w = inner_w, .h = playback_h });
    effectsPoolPanel(state, model, .{ .x = if (wide) left_w + 16 else 0, .y = if (wide) panels_y else panels_y + preview_h + 16, .w = right_w, .h = pool_h });
    effectsPreviewPanel(state, model, result, .{ .y = panels_y, .w = left_w, .h = preview_h });
}

/// Catalog/decode identity excludes presentation and transient playback metadata.
pub fn sameSource(a: D.Wallpaper, b: D.Wallpaper) bool {
    return a.kind == b.kind and a.recursive == b.recursive and a.order == b.order and
        std.mem.eql(u8, a.path.slice(), b.path.slice());
}

fn canApply(state: *const State, model: Model) bool {
    if (model.saving or model.picking or model.scanning or !state.dirty()) return false;
    if (state.effect_duration_invalid) return false;
    state.draft.effects.validate() catch return false;
    if (state.draft.path.len == 0) return true;
    const validated = model.validated_source orelse return false;
    if (!sameSource(state.draft, validated) or model.source_error != null or !model.image_available) return false;
    state.draft.validate() catch return false;
    if (state.draft.kind == .folder) {
        if (model.playlist_count == 0) return false;
        if (state.draft.rotate and (state.interval_invalid or state.draft.interval_seconds == 0)) return false;
    }
    return true;
}

pub fn render(state: *State, model: Model) Result {
    var result: Result = .{};
    Theme.install(model.theme, model.reduced_motion);
    var active_theme = dvui.themeGet();
    active_theme.font_body = font(.body);
    dvui.themeSet(active_theme);
    state.rememberPath();
    if (state.was_picking and !model.picking) {
        if (state.picker_trigger) |id| dvui.focusWidget(id, null, null);
        state.picker_trigger = null;
    }
    state.was_picking = model.picking;
    const width = @max(0, model.width);
    const height = @max(0, model.height);
    const margin: f32 = if (width < 480) 16 else 24;
    const inner_w = @max(0, width - 2 * margin);
    const wide = inner_w >= 752;
    const left_w = if (wide) @min(432, (inner_w - 16) * 432 / 1016) else inner_w;
    const right_w = if (wide) inner_w - left_w - 16 else inner_w;
    var root = dvui.box(@src(), .{}, .{ .rect = .{ .w = width, .h = height }, .padding = .{}, .margin = .{}, .background = true, .color_fill = .{ .color = C.background }, .corners = .all(0), .tag = tag("wallpaper-root") });
    defer root.deinit();
    const small = inner_w < 400;
    const footer_h = Settings.footerHeight(inner_w);
    const footer_y = @max(0, height - footer_h);
    if (state.page == .effects) {
        effectsPage(state, model, &result, margin, inner_w, footer_y);
    } else {
        const heading_h: f32 = if (small) 88 else 40;
        Settings.pageTitle(@src(), "壁纸", .{ .x = margin, .y = 24, .w = @max(0, inner_w - (if (small) @as(f32, 0) else 144)), .h = 36 });
        if (action(@src(), "恢复默认", .{ .x = if (small) margin else width - margin - 120, .y = if (small) 72 else 24, .w = 120, .h = 36 }, !model.saving and !model.picking, .neutral, .{ .tab_index = 70, .tag = tag("wallpaper-defaults") })) state.restoreDefaults();
        const tabs_y = 40 + heading_h;
        sources(state, .{ .x = margin, .y = tabs_y, .w = left_w, .h = 36 }, !model.saving and !model.picking);
        effectsEntry(state, model, .{ .x = if (wide) margin + left_w + 16 else margin, .y = if (wide) tabs_y else tabs_y + 48, .w = right_w, .h = 36 });
        const body_y = tabs_y + 52 + (if (wide) @as(f32, 0) else 48);
        var scroll = Layout.scroll(@src(), .{ .horizontal = .none, .vertical = .auto, .vertical_bar = .auto_overlay }, .{ .rect = .{ .x = margin, .y = body_y, .w = inner_w, .h = @max(0, footer_y - body_y - 20) }, .tag = tag("wallpaper-scroll") });
        const preview_h = @max(0, left_w - 32) * 9 / 16 + 196;
        const fitting_h: f32 = 96;
        const compact_source = right_w - 32 < 400;
        const source_h: f32 = if (state.draft.kind == .folder) 216 else 168;
        const rotation_h: f32 = 256 + (if (compact_source) @as(f32, 88) else 0) + (if (state.interval_preset == preset_seconds.len) @as(f32, 80) else 0);
        const left_h = preview_h + 16 + fitting_h;
        const right_h = source_h + 16 + rotation_h;
        const content_h = if (wide) @max(left_h, right_h) else left_h + 16 + right_h;
        var body = dvui.box(@src(), .{}, .{ .expand = .horizontal, .min_size_content = .{ .h = content_h }, .padding = .{}, .margin = .{}, .tag = tag("wallpaper-columns") });
        const right_x = if (wide) left_w + 16 else 0;
        const right_y = if (wide) 0 else left_h + 16;
        // Processing order follows the specified keyboard flow. Explicit tab indices
        // preserve that order even though preview and fitting paint in the left column.
        sourcePanel(state, model, &result, .{ .x = right_x, .y = right_y, .w = right_w, .h = source_h });
        rotationPanel(state, model, .{ .x = right_x, .y = right_y + source_h + 16, .w = right_w, .h = rotation_h });
        fittingPanel(state, .{ .y = preview_h + 16, .w = left_w, .h = fitting_h }, !model.saving and !model.picking);
        previewPanel(state, model, &result, .{ .w = left_w, .h = preview_h });
        body.deinit();
        scroll.deinit();
    }
    const note: ?[]const u8 = if (model.saving and !model.discard_confirmation) "正在保存…" else null;
    const actions = Settings.footer(@src(), .{ .x = margin, .y = footer_y, .w = inner_w, .h = @max(0, height - footer_y) }, .{ .cancel_enabled = !model.saving and !model.picking, .apply_enabled = canApply(state, model), .show_reload = model.can_reload, .reload_enabled = !model.saving and !model.picking, .note = note, .tag = tag("wallpaper-footer"), .cancel_tag = tag("wallpaper-cancel"), .apply_tag = tag("wallpaper-apply"), .reload_tag = tag("wallpaper-reload") });
    result.cancel = actions.cancel;
    result.apply = actions.apply;
    result.reload = actions.reload;
    const error_open = !model.discard_confirmation and !model.scanning and state.error_notice.render(@src(), "壁纸设置错误", model.error_message orelse model.source_error, tag("wallpaper-error"));
    if (!error_open) for (dvui.events()) |*event| {
        if (!dvui.eventMatch(event, .{ .id = root.data().id, .focus_id = dvui.focusedWidgetId(), .r = root.data().rectScale().r }) or event.evt != .key or event.evt.key.action != .down) continue;
        if (event.evt.key.code == .escape and !model.saving and !model.picking) {
            result.cancel = true;
            event.handle(@src(), root.data());
        }
    };
    result.config_changed = !equal(state.observed, state.draft);
    state.observed = state.draft;
    return result;
}

/// Native modal confirmation used by the settings controller. Escape keeps edits.
pub const DiscardDecision = enum { keep, discard };
pub fn discardConfirmation() ?DiscardDecision {
    return switch (Controls.messageDialog(@src(), .{
        .title = "放弃未应用的更改？",
        .message = "当前预览尚未应用。你可以保留草稿继续编辑，或放弃更改并关闭壁纸设置。",
        .kind = .warning,
        .tag = tag("wallpaper-discard-dialog"),
        .actions = &.{
            .{ .label = "继续编辑", .tag = tag("wallpaper-keep-editing") },
            .{ .label = "放弃更改", .tone = .danger, .tag = tag("wallpaper-discard") },
        },
    })) {
        .pending => null,
        .dismissed => .keep,
        .action => |index| if (index == 1) .discard else .keep,
    };
}

const FrameHarness = struct {
    state: State = State.init(.{}),
    model: Model = .{ .width = 1080, .height = 848 },
    seen: Result = .{},
    preview_calls: usize = 0,
    preview_rect: dvui.RectScale = .{},
    var active: ?*FrameHarness = null;

    fn frame() !dvui.App.Result {
        const self = active.?;
        const result = render(&self.state, self.model);
        inline for (@typeInfo(Result).@"struct".field_names) |name| {
            if (comptime std.mem.eql(u8, name, "preview_effect")) {
                if (result.preview_effect) |kind| self.seen.preview_effect = kind;
            } else @field(self.seen, name) = @field(self.seen, name) or @field(result, name);
        }
        return .ok;
    }

    fn paint(ctx: *anyopaque, rect: dvui.RectScale) void {
        const self: *FrameHarness = @ptrCast(@alignCast(ctx));
        self.preview_calls += 1;
        self.preview_rect = rect;
    }

    fn click(self: *FrameHarness, name: []const u8) !void {
        self.seen = .{};
        try dvui.testing.moveTo(name);
        try dvui.testing.click(.left);
        try dvui.testing.settle(frame);
    }
};

fn folderFixture() !D.Wallpaper {
    return .{ .kind = .folder, .path = try D.Path.init("/fixture/wallpapers"), .current = try D.Path.init("/fixture/wallpapers/海岸 04.png") };
}

test "wallpaper empty source restores transparency without a separate source or enable control" {
    const t = std.testing;
    var selected = State.init(try folderFixture());
    selected.restoreDefaults();
    try t.expectEqual(D.WallpaperKind.image, selected.draft.kind);
    try t.expectEqual(@as(usize, 0), selected.draft.path.len);
    try t.expect(canApply(&selected, .{ .width = 1080, .height = 848 }));
}

test "wallpaper frame stages source changes and emits system chooser requests" {
    const t = std.testing;
    var harness: FrameHarness = .{};
    FrameHarness.active = &harness;
    defer FrameHarness.active = null;
    var window = try dvui.testing.init(.{ .window_size = .{ .w = 1080, .h = 848 } });
    defer window.deinit();
    try dvui.testing.settle(FrameHarness.frame);
    try harness.click("wallpaper-source-image");
    try t.expectEqual(D.WallpaperKind.image, harness.state.draft.kind);
    try t.expect(!harness.seen.config_changed and !harness.state.dirty());
    try t.expectEqual(D.WallpaperKind.image, harness.state.initial.kind);
    try harness.click("wallpaper-choose");
    try t.expect(harness.seen.choose_image and !harness.seen.choose_folder);
    harness.state.draft.path = try D.Path.init("/fixture/image.png");
    try dvui.testing.settle(FrameHarness.frame);
    try harness.click("wallpaper-source-folder");
    try t.expectEqual(@as(usize, 0), harness.state.draft.path.len);
    try harness.click("wallpaper-choose");
    try t.expect(harness.seen.choose_folder and !harness.seen.choose_image);
    harness.state.draft.path = try D.Path.init("/fixture/folder");
    try dvui.testing.settle(FrameHarness.frame);
    try harness.click("wallpaper-source-image");
    try t.expectEqualStrings("/fixture/image.png", harness.state.draft.path.slice());
    try harness.click("wallpaper-source-folder");
    try t.expectEqualStrings("/fixture/folder", harness.state.draft.path.slice());
    try harness.click("wallpaper-apply");
    try t.expect(!harness.seen.apply); // An empty/unscanned playlist cannot be applied.
}

test "wallpaper frame edits folder options fitting and callback preview without image ownership" {
    const t = std.testing;
    var harness: FrameHarness = .{ .state = State.init(try folderFixture()) };
    harness.model.image_available = true;
    harness.model.image_filename = "海岸 04.png";
    harness.model.playlist_count = 3;
    harness.model.playlist_index = 1;
    harness.model.remaining_seconds = 872;
    harness.model.preview = .{ .ctx = &harness, .paint = FrameHarness.paint };
    FrameHarness.active = &harness;
    defer FrameHarness.active = null;
    var window = try dvui.testing.init(.{ .window_size = .{ .w = 1080, .h = 848 } });
    defer window.deinit();
    try dvui.testing.settle(FrameHarness.frame);
    try t.expect(harness.preview_calls > 0);
    try t.expectApproxEqAbs(@as(f32, 16.0 / 9.0), harness.preview_rect.r.w / harness.preview_rect.r.h, 0.01);
    try harness.click("wallpaper-recursive");
    try t.expect(harness.state.draft.recursive and harness.seen.config_changed);
    try t.expect(!harness.state.initial.recursive);
    try harness.click("wallpaper-fit-center");
    try t.expectEqual(D.Fitting.center, harness.state.draft.fitting);
    try t.expect(harness.seen.config_changed);
    try harness.click("wallpaper-previous");
    try t.expect(harness.seen.previous and !harness.seen.config_changed);
    try harness.click("wallpaper-next");
    try t.expect(harness.seen.next);
    try harness.click("wallpaper-pause");
    try t.expect(harness.seen.toggle_pause and !harness.state.draft.paused);
    // The controller publishes a fresh validation identity after the recursive rescan.
    harness.model.validated_source = harness.state.draft;
    try harness.click("wallpaper-apply");
    try t.expect(harness.seen.apply);
    try t.expect(harness.state.dirty()); // No save receipt was supplied.
    harness.state.sync(harness.state.draft);
    try t.expect(!harness.state.dirty());
}

test "wallpaper frame disables pending actions and preserves cancel discard boundary" {
    const t = std.testing;
    var harness: FrameHarness = .{ .state = State.init(try folderFixture()) };
    harness.model.image_available = true;
    harness.model.playlist_count = 2;
    harness.state.draft.recursive = true;
    FrameHarness.active = &harness;
    defer FrameHarness.active = null;
    var window = try dvui.testing.init(.{ .window_size = .{ .w = 1080, .h = 848 } });
    defer window.deinit();
    try dvui.testing.settle(FrameHarness.frame);
    harness.model.saving = true;
    try dvui.testing.settle(FrameHarness.frame);
    try harness.click("wallpaper-apply");
    try t.expect(!harness.seen.apply);
    try harness.click("wallpaper-choose");
    try t.expect(!harness.seen.choose_folder);
    try harness.click("wallpaper-source-image");
    try t.expectEqual(D.WallpaperKind.folder, harness.state.draft.kind);
    try harness.click("wallpaper-cancel");
    try t.expect(!harness.seen.cancel);
    harness.model.saving = false;
    harness.model.scanning = true;
    try dvui.testing.settle(FrameHarness.frame);
    try harness.click("wallpaper-next");
    try t.expect(!harness.seen.next);
    try harness.click("wallpaper-apply");
    try t.expect(!harness.seen.apply);
    harness.model.scanning = false;
    try dvui.testing.settle(FrameHarness.frame);
    try harness.click("wallpaper-cancel");
    try t.expect(harness.seen.cancel and harness.state.dirty());
    harness.seen = .{};
    try dvui.testing.pressKey(.escape, .none);
    try dvui.testing.settle(FrameHarness.frame);
    try t.expect(harness.seen.cancel and harness.state.dirty());
    try harness.click("wallpaper-defaults");
    try t.expectEqual(D.WallpaperKind.image, harness.state.draft.kind);
    try t.expectEqual(@as(usize, 0), harness.state.draft.path.len);
    try t.expectEqual(D.WallpaperKind.folder, harness.state.initial.kind);
    try t.expect(harness.seen.config_changed and !harness.seen.apply);
}

test "wallpaper frame custom positive interval uses owned text and disables invalid apply" {
    const t = std.testing;
    var harness: FrameHarness = .{ .state = State.init(try folderFixture()) };
    harness.model.image_available = true;
    harness.model.playlist_count = 2;
    harness.state.interval_preset = preset_seconds.len;
    harness.state.draft.recursive = true;
    harness.model.validated_source = harness.state.draft;
    FrameHarness.active = &harness;
    defer FrameHarness.active = null;
    var window = try dvui.testing.init(.{ .window_size = .{ .w = 1080, .h = 848 } });
    defer window.deinit();
    try dvui.testing.settle(FrameHarness.frame);
    const input = dvui.tagGet("wallpaper-interval-custom") orelse return error.TestUnexpectedResult;
    dvui.focusWidget(input.id, null, null);
    try dvui.testing.pressKey(.a, .lcontrol);
    try dvui.testing.writeText("0");
    try dvui.testing.settle(FrameHarness.frame);
    try t.expect(harness.state.interval_invalid);
    try t.expectEqual(@as(u32, 900), harness.state.draft.interval_seconds);
    try harness.click("wallpaper-apply");
    try t.expect(!harness.seen.apply);
    dvui.focusWidget(input.id, null, null);
    try dvui.testing.pressKey(.a, .lcontrol);
    try dvui.testing.writeText("2.5");
    try dvui.testing.settle(FrameHarness.frame);
    try t.expect(!harness.state.interval_invalid);
    try t.expectEqual(@as(u32, 150), harness.state.draft.interval_seconds);
    try harness.click("wallpaper-apply");
    try t.expect(harness.seen.apply);
}

test "wallpaper frame wide columns and narrow scrolling retain fixed footer" {
    const t = std.testing;
    for ([_]f32{ 1080, 520, 360 }) |width| {
        var harness: FrameHarness = .{ .state = State.init(try folderFixture()) };
        harness.model.width = width;
        harness.model.height = 848;
        FrameHarness.active = &harness;
        defer FrameHarness.active = null;
        var window = try dvui.testing.init(.{ .window_size = .{ .w = width, .h = 848 } });
        defer window.deinit();
        try dvui.testing.settle(FrameHarness.frame);
        const preview = dvui.tagGet("wallpaper-preview-card") orelse return error.TestUnexpectedResult;
        const source = dvui.tagGet("wallpaper-source-card") orelse return error.TestUnexpectedResult;
        const scroll = dvui.tagGet("wallpaper-scroll") orelse return error.TestUnexpectedResult;
        const footer = dvui.tagGet("wallpaper-footer") orelse return error.TestUnexpectedResult;
        const apply = dvui.tagGet("wallpaper-apply") orelse return error.TestUnexpectedResult;
        const cancel = dvui.tagGet("wallpaper-cancel") orelse return error.TestUnexpectedResult;
        if (width == 1080) {
            try t.expect(source.rect.x > preview.rect.x + preview.rect.w);
            try t.expectApproxEqAbs(preview.rect.y, source.rect.y, 0.1);
        } else {
            try t.expect(source.rect.y > preview.rect.y + preview.rect.h);
            try t.expectApproxEqAbs(preview.rect.x, source.rect.x, 0.1);
        }
        try t.expect(footer.visible and apply.visible and cancel.visible);
        try t.expect(scroll.rect.y + scroll.rect.h <= footer.rect.y);
        try t.expect(apply.rect.y >= footer.rect.y);
        try t.expect(apply.rect.y + apply.rect.h <= footer.rect.y + footer.rect.h);
        try harness.click("wallpaper-cancel");
        try t.expect(harness.seen.cancel);
    }
}

test "wallpaper snapshots preserve dirty edits and interval text across sync" {
    const t = std.testing;
    var state = State.init(try folderFixture());
    state.interval_preset = preset_seconds.len;
    @memset(&state.interval_text, 0);
    @memcpy(state.interval_text[0..3], "bad");
    state.updateInterval();
    state.sync(state.initial);
    try t.expectEqualStrings("bad", std.mem.sliceTo(&state.interval_text, 0));
    try t.expect(state.interval_invalid);
    state.draft.recursive = true;
    var external = state.initial;
    external.fitting = .tile;
    state.sync(external);
    try t.expect(state.draft.recursive and state.draft.fitting == .fill);
    state.restoreDefaults();
    try t.expectEqual(D.WallpaperKind.image, state.draft.kind);
    try t.expectEqual(@as(usize, 0), state.draft.path.len);
    try t.expect(state.dirty());
    try t.expect(!state.interval_invalid);
}

test "wallpaper effects frame keeps navigation preview focus and pool independent" {
    const t = std.testing;
    var harness: FrameHarness = .{};
    FrameHarness.active = &harness;
    defer FrameHarness.active = null;
    var window = try dvui.testing.init(.{ .window_size = .{ .w = 1080, .h = 848 } });
    defer window.deinit();
    try dvui.testing.settle(FrameHarness.frame);
    try harness.click("wallpaper-effects-entry");
    try t.expectEqual(Page.effects, harness.state.page);
    try harness.click("wallpaper-effects-preview-ripple");
    try t.expectEqual(Effects.Kind.ripple, harness.state.effect_preview_kind);
    try t.expect(!harness.state.dirty() and !harness.seen.config_changed);
    try harness.click("wallpaper-effects-select-wipe");
    try t.expect(effectContains(harness.state.draft.effects, .wipe));
    try harness.click("wallpaper-effects-select-fade");
    try t.expectEqual(Effects.Kind.wipe, harness.state.draft.effects.fixed);
    try t.expectEqual(Effects.Kind.ripple, harness.state.effect_preview_kind);
    try harness.click("wallpaper-effects-select-all");
    try t.expectEqual(Effects.all_mask, harness.state.draft.effects.pool);
    try harness.click("wallpaper-effects-clear");
    try t.expectEqual(@as(u16, 0), harness.state.draft.effects.pool);
    try t.expectEqual(Effects.Kind.ripple, harness.state.effect_preview_kind);
    try harness.click("wallpaper-apply");
    try t.expect(!harness.seen.apply);
    try harness.click("wallpaper-effects-mode-none");
    try harness.click("wallpaper-apply");
    try t.expect(harness.seen.apply); // No source is needed to save preferences.
    try harness.click("wallpaper-effects-back");
    try t.expectEqual(Page.wallpaper, harness.state.page);
    try t.expectEqual(Effects.Mode.none, harness.state.draft.effects.mode);
    try t.expect(harness.state.dirty());
}

test "wallpaper effects frame validates raw duration and keyboard step without clamping" {
    const t = std.testing;
    var harness: FrameHarness = .{};
    harness.state.page = .effects;
    FrameHarness.active = &harness;
    defer FrameHarness.active = null;
    var window = try dvui.testing.init(.{ .window_size = .{ .w = 1080, .h = 848 } });
    defer window.deinit();
    try dvui.testing.settle(FrameHarness.frame);
    const input = dvui.tagGet("wallpaper-effects-duration") orelse return error.TestUnexpectedResult;
    dvui.focusWidget(input.id, null, null);
    try dvui.testing.pressKey(.a, .lcontrol);
    try dvui.testing.writeText("2001");
    try dvui.testing.settle(FrameHarness.frame);
    try t.expect(harness.state.effect_duration_invalid and harness.state.dirty());
    try t.expectEqual(@as(u32, 350), harness.state.draft.effects.duration_ms);
    harness.state.sync(harness.state.initial);
    try t.expectEqualStrings("2001", std.mem.sliceTo(&harness.state.effect_duration_text, 0));
    try harness.click("wallpaper-apply");
    try t.expect(!harness.seen.apply);
    dvui.focusWidget(input.id, null, null);
    try dvui.testing.pressKey(.a, .lcontrol);
    try dvui.testing.writeText("600");
    try dvui.testing.settle(FrameHarness.frame);
    try t.expect(!harness.state.effect_duration_invalid);
    try t.expectEqual(@as(u32, 600), harness.state.draft.effects.duration_ms);
    try dvui.testing.pressKey(.up, .none);
    try dvui.testing.settle(FrameHarness.frame);
    try t.expectEqual(@as(u32, 650), harness.state.draft.effects.duration_ms);
    try harness.click("wallpaper-apply");
    try t.expect(harness.seen.apply);
}

test "wallpaper effects frame emits selected kind and honors reduced motion pending and empty source" {
    const t = std.testing;
    var harness: FrameHarness = .{ .state = State.init(try folderFixture()) };
    harness.state.page = .effects;
    harness.model.image_available = true;
    harness.model.playlist_count = 2;
    harness.model.preview = .{ .ctx = &harness, .paint = FrameHarness.paint };
    FrameHarness.active = &harness;
    defer FrameHarness.active = null;
    var window = try dvui.testing.init(.{ .window_size = .{ .w = 1080, .h = 848 } });
    defer window.deinit();
    try dvui.testing.settle(FrameHarness.frame);
    try harness.click("wallpaper-effects-preview-wipe");
    try harness.click("wallpaper-effects-play");
    try t.expectEqual(@as(?Effects.Kind, .wipe), harness.seen.preview_effect);
    try t.expect(!harness.state.dirty());
    try t.expect(harness.preview_calls > 0);
    harness.model.effect_previewing = true;
    try dvui.testing.settle(FrameHarness.frame);
    try harness.click("wallpaper-effects-play");
    try t.expect(harness.seen.preview_effect == null);
    harness.model.effect_previewing = false;
    harness.model.reduced_motion = true;
    try dvui.testing.settle(FrameHarness.frame);
    try harness.click("wallpaper-effects-play");
    try t.expect(harness.seen.preview_effect == null);
    try t.expectEqual(Effects.Mode.fixed, harness.state.draft.effects.mode);
    try t.expectEqual(@as(u16, 1), harness.state.draft.effects.pool);
    harness.model.reduced_motion = false;
    harness.state.draft.path = .{};
    try dvui.testing.settle(FrameHarness.frame);
    try harness.click("wallpaper-effects-play");
    try t.expect(harness.seen.preview_effect == null);
}

test "wallpaper effects frame uses narrow scroll with fixed shared footer" {
    const t = std.testing;
    for ([_]f32{ 1080, 520, 360 }) |width| {
        var harness: FrameHarness = .{};
        harness.state.page = .effects;
        harness.model.width = width;
        FrameHarness.active = &harness;
        defer FrameHarness.active = null;
        var window = try dvui.testing.init(.{ .window_size = .{ .w = width, .h = 848 } });
        defer window.deinit();
        try dvui.testing.settle(FrameHarness.frame);
        const preview = dvui.tagGet("wallpaper-effects-preview-card") orelse return error.TestUnexpectedResult;
        const pool = dvui.tagGet("wallpaper-effects-pool") orelse return error.TestUnexpectedResult;
        const scroll = dvui.tagGet("wallpaper-effects-scroll") orelse return error.TestUnexpectedResult;
        const footer = dvui.tagGet("wallpaper-footer") orelse return error.TestUnexpectedResult;
        const apply = dvui.tagGet("wallpaper-apply") orelse return error.TestUnexpectedResult;
        if (width >= 960) {
            try t.expect(pool.rect.x > preview.rect.x + preview.rect.w);
        } else {
            try t.expect(pool.rect.y > preview.rect.y + preview.rect.h);
        }
        try t.expect(footer.visible and apply.visible);
        try t.expect(scroll.rect.y + scroll.rect.h <= footer.rect.y);
        try harness.click("wallpaper-cancel");
        try t.expect(harness.seen.cancel);
    }
}

test "wallpaper playback position seed and pause do not dirty settings" {
    const t = std.testing;
    var state = State.init(try folderFixture());
    state.draft.current = try D.Path.init("/fixture/wallpapers/next.png");
    state.draft.seed +%= 1;
    state.draft.paused = !state.draft.paused;
    try t.expect(!state.dirty());
    state.draft.effects.duration_ms = 600;
    try t.expect(state.dirty());
}

test "wallpaper applied playback stays available with an unrelated empty draft source" {
    const t = std.testing;
    var harness: FrameHarness = .{};
    harness.model.playback = .{ .kind = .folder, .count = 3, .available = true, .source_differs = true };
    harness.model.image_available = true;
    harness.model.image_filename = "applied.png";
    harness.model.preview = .{ .ctx = &harness, .paint = FrameHarness.paint };
    FrameHarness.active = &harness;
    defer FrameHarness.active = null;
    var window = try dvui.testing.init(.{ .window_size = .{ .w = 1080, .h = 848 } });
    defer window.deinit();
    try dvui.testing.settle(FrameHarness.frame);
    try t.expect(harness.preview_calls > 0);
    try harness.click("wallpaper-next");
    try t.expect(harness.seen.next and !harness.seen.config_changed);
    try harness.click("wallpaper-pause");
    try t.expect(harness.seen.toggle_pause);
    try t.expect(!harness.state.dirty());
    try t.expectEqual(@as(usize, 0), harness.state.draft.path.len);
}

test "wallpaper clipped text retains borrowed and converted UTF8 ownership" {
    const Harness = struct {
        var value: []const u8 = "";
        var processed: usize = 0;
        fn frame() !dvui.App.Result {
            var text = dvui.textLayout(@src(), .{ .cache_layout = false, .process_events_in_deinit = false }, .{ .rect = .{ .w = 72, .h = 1 }, .font = font(.caption), .padding = .{}, .margin = .{} });
            text.addText(value, .{});
            processed = text.bytes_seen;
            text.deinit();
            return .ok;
        }
    };
    const literal = "遵循「减少动态效果」设置。应用后用于真实换图。\n余下说明不能作为分配起点释放。";
    const owned = try std.testing.allocator.dupe(u8, literal);
    defer std.testing.allocator.free(owned);
    var window = try dvui.testing.init(.{ .window_size = .{ .w = 160, .h = 80 } });
    defer window.deinit();
    for ([_][]const u8{ literal, owned, "first \xFF line\nsecond line remains outside the clip" }) |value| {
        Harness.value = value;
        const converted = try dvui.toUtf8(std.testing.allocator, value);
        defer if (converted.ptr != value.ptr) std.testing.allocator.free(converted);
        try dvui.testing.settle(Harness.frame);
        try std.testing.expect(Harness.processed > 0);
        try std.testing.expect(Harness.processed < converted.len);
        try std.testing.expectEqualStrings(literal, owned);
    }
}

test "wallpaper Apply requires validation of the exact draft catalog source" {
    var state = State.init(try folderFixture());
    state.draft.fitting = .center;
    var model: Model = .{ .width = 1080, .height = 848, .image_available = true, .playlist_count = 2 };
    try std.testing.expect(!canApply(&state, model));
    model.validated_source = state.draft;
    try std.testing.expect(canApply(&state, model));
    state.draft.path = try D.Path.init("/unvalidated-empty-folder");
    try std.testing.expect(!canApply(&state, model));
    state.draft.path = model.validated_source.?.path;
    state.draft.recursive = !state.draft.recursive;
    try std.testing.expect(!canApply(&state, model));
    state.draft.recursive = model.validated_source.?.recursive;
    state.draft.order = if (state.draft.order == .random) .sequential else .random;
    try std.testing.expect(!canApply(&state, model));
    state.draft.order = model.validated_source.?.order;
    model.source_error = "corrupt source";
    try std.testing.expect(!canApply(&state, model));
    model.source_error = null;
    try std.testing.expect(canApply(&state, model));
}

test "wallpaper live manual steps remain enabled before the first image decodes" {
    var harness: FrameHarness = .{ .state = State.init(try folderFixture()) };
    harness.model.playback = .{ .kind = .folder, .count = 2, .available = false, .paused = true };
    FrameHarness.active = &harness;
    defer FrameHarness.active = null;
    var window = try dvui.testing.init(.{ .window_size = .{ .w = 1080, .h = 848 } });
    defer window.deinit();
    try dvui.testing.settle(FrameHarness.frame);
    try harness.click("wallpaper-next");
    try std.testing.expect(harness.seen.next);
    try harness.click("wallpaper-previous");
    try std.testing.expect(harness.seen.previous);
    try harness.click("wallpaper-pause");
    try std.testing.expect(harness.seen.toggle_pause);
}
