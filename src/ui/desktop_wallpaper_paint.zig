//! Pure wallpaper placement shared by the background surface and settings preview.
const std = @import("std");
const dvui = @import("dvui");
const D = @import("../model/desktop_components.zig");
const Wallpaper = @import("../app/desktop_wallpaper.zig");

/// Geometry is in physical screen pixels. The preview scales this same geometry.
pub fn placement(fitting: D.Fitting, screen: dvui.Size, image: dvui.Size) dvui.Rect {
    if (screen.w <= 0 or screen.h <= 0 or image.w <= 0 or image.h <= 0) return .{};
    const size: dvui.Size = switch (fitting) {
        .stretch => screen,
        .center, .tile => image,
        .fill, .fit => blk: {
            const ratio = if (fitting == .fill) @max(screen.w / image.w, screen.h / image.h) else @min(screen.w / image.w, screen.h / image.h);
            break :blk .{ .w = image.w * ratio, .h = image.h * ratio };
        },
    };
    return .{ .x = if (fitting == .tile) 0 else (screen.w - size.w) / 2, .y = if (fitting == .tile) 0 else (screen.h - size.h) / 2, .w = size.w, .h = size.h };
}

pub fn render(config: D.Wallpaper, image: ?*const Wallpaper.Image, width: f32, height: f32) void {
    if (config.path.len == 0 or image == null or width <= 0 or height <= 0) return;
    const scale = dvui.windowNaturalScale();
    const screen: dvui.Size = .{ .w = width * scale, .h = height * scale };
    renderInto(config, image, .{ .r = .{ .w = screen.w, .h = screen.h }, .s = scale }, screen);
}

pub fn renderInto(config: D.Wallpaper, image: ?*const Wallpaper.Image, area: dvui.RectScale, screen: dvui.Size) void {
    if (config.path.len == 0 or image == null or area.r.w <= 0 or area.r.h <= 0 or screen.w <= 0 or screen.h <= 0) return;
    const pixels = image.?;
    const tiled = config.fitting == .tile and pixels.tile != null;
    const rgba = if (tiled) pixels.tile.?.rgba else pixels.rgba;
    const iw: f32 = @floatFromInt(if (tiled) pixels.tile.?.width else pixels.width);
    const ih: f32 = @floatFromInt(if (tiled) pixels.tile.?.height else pixels.height);
    const source: dvui.ImageSource = .{ .pixels = .{ .rgba = rgba, .width = @intFromFloat(iw), .height = @intFromFloat(ih) } };
    const texture = source.getTexture() catch return;
    const previous_clip = dvui.clip(area.r);
    defer dvui.clipSet(previous_clip);
    const previous_alpha = dvui.alpha(1);
    dvui.alphaSet(1);
    defer dvui.alphaSet(previous_alpha);
    const sx = area.r.w / screen.w;
    const sy = area.r.h / screen.h;
    if (config.fitting == .tile) {
        var y: f32 = 0;
        while (y < screen.h) : (y += ih) {
            var x: f32 = 0;
            while (x < screen.w) : (x += iw) {
                const w = @min(iw, screen.w - x);
                const h = @min(ih, screen.h - y);
                dvui.renderTexture(texture, .{ .r = .{ .x = area.r.x + x * sx, .y = area.r.y + y * sy, .w = w * sx, .h = h * sy }, .s = area.s }, .{ .uv = .{ .w = w / iw, .h = h / ih } }) catch {};
            }
        }
    } else {
        const rect = placement(config.fitting, screen, .{ .w = iw, .h = ih });
        dvui.renderTexture(texture, .{ .r = .{ .x = area.r.x + rect.x * sx, .y = area.r.y + rect.y * sy, .w = rect.w * sx, .h = rect.h * sy }, .s = area.s }, .{}) catch {};
    }
}

test "desktop transparent wallpaper and unavailable images perform no painting" {
    render(.{}, null, 1920, 1080);
    render(.{ .kind = .image }, null, 1920, 1080);
    var unused_image: Wallpaper.Image = undefined;
    render(.{}, &unused_image, 1920, 1080);
}

test "wallpaper fitting geometry preserves aspect, stretches, centers and tiles in physical pixels" {
    const screen: dvui.Size = .{ .w = 1920, .h = 1080 };
    const image: dvui.Size = .{ .w = 800, .h = 600 };
    const filled = placement(.fill, screen, image);
    try std.testing.expectApproxEqAbs(@as(f32, 0), filled.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, -180), filled.y, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1920), filled.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1440), filled.h, 0.001);
    const fitted = placement(.fit, screen, image);
    try std.testing.expectApproxEqAbs(@as(f32, 240), fitted.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0), fitted.y, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1440), fitted.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1080), fitted.h, 0.001);
    try std.testing.expectEqualDeep(dvui.Rect{ .w = 1920, .h = 1080 }, placement(.stretch, screen, image));
    try std.testing.expectEqualDeep(dvui.Rect{ .x = 560, .y = 240, .w = 800, .h = 600 }, placement(.center, screen, image));
    try std.testing.expectEqualDeep(dvui.Rect{ .w = 800, .h = 600 }, placement(.tile, screen, image));
    try std.testing.expectEqualDeep(dvui.Rect{ .x = -1040, .y = -460, .w = 4000, .h = 2000 }, placement(.center, screen, .{ .w = 4000, .h = 2000 }));
}
