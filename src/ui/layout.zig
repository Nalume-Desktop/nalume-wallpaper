//! Bento containers and scroll regions; children remain owned by the caller.
const std = @import("std");
const dvui = @import("dvui");
const Design = @import("nalume_ui").design;
const Theme = @import("nalume_ui").theme;
const C = &Theme.colors;
const radii = &Theme.radii;

pub fn card(src: std.builtin.SourceLocation, id: usize) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .vertical }, .{ .id_extra = id, .expand = .horizontal, .background = true, .color_fill = .{ .color = C.surface }, .corners = .all(radii.surface), .border = .{}, .padding = .all(Design.Space.card), .margin = .{ .h = Design.Space.card } });
}

pub fn testTag(comptime kind: []const u8, id: usize) ?[]const u8 {
    if (!@import("builtin").is_test) return null;
    return std.fmt.allocPrint(dvui.currentWindow().arena(), "bento-" ++ kind ++ "-{d}", .{id}) catch unreachable;
}

pub fn columns(src: std.builtin.SourceLocation, id: usize) *dvui.BoxWidget {
    const wide = dvui.parentGet().data().contentRect().w >= Design.Size.module_breakpoint;
    return dvui.box(src, .{ .dir = if (wide) .horizontal else .vertical }, .{ .id_extra = id, .expand = .horizontal, .padding = .{}, .margin = .{ .h = Design.Space.card }, .tag = testTag("columns", id) });
}

pub fn module(src: std.builtin.SourceLocation, id: usize, left_fraction: f32, first: bool, height: f32) *dvui.BoxWidget {
    const available = dvui.parentGet().data().contentRect().w;
    const wide = available >= Design.Size.module_breakpoint;
    const fraction = if (first) left_fraction else 1 - left_fraction;
    const width = @max(0, (available - Design.Space.card) * fraction - 2 * Design.Space.card);
    return dvui.box(src, .{ .dir = .vertical }, .{ .id_extra = id, .expand = if (wide) .none else .horizontal, .min_size_content = .{ .w = if (wide) width else 0, .h = if (wide) @max(0, height - 2 * Design.Space.card) else 0 }, .max_size_content = if (wide) .width(width) else .all(dvui.max_float_safe), .padding = .all(Design.Space.card), .margin = .{ .w = if (wide and first) Design.Space.card else 0, .h = if (!wide and first) Design.Space.card else 0 }, .background = true, .color_fill = .{ .color = C.surface }, .corners = .all(radii.surface), .border = .{}, .tag = testTag("module", id) });
}

pub fn scrollRegion(src: std.builtin.SourceLocation, id: usize, height: f32) *dvui.ScrollAreaWidget {
    // Theme.install supplies an 8px native hit strip with a 4px visible thumb.
    return dvui.scrollArea(src, .{ .horizontal = .none, .vertical = .auto, .vertical_bar = .auto }, .{ .id_extra = id, .expand = .horizontal, .min_size_content = .{ .h = height }, .max_size_content = .height(height), .background = false, .padding = .{}, .margin = .{}, .color_text = .{ .color = C.muted } });
}

/// Defaults for unbounded page/menu scrolling; callers may constrain the viewport.
pub fn scroll(src: std.builtin.SourceLocation, init_opts: dvui.ScrollAreaWidget.InitOpts, opts: dvui.Options) *dvui.ScrollAreaWidget {
    return dvui.scrollArea(src, init_opts, @as(dvui.Options, .{ .background = false, .padding = .{}, .margin = .{} }).override(opts));
}
