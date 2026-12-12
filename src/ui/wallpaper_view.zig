//! DVUI rendering and GPU texture retirement for a `WallpaperController`.
//! Keeps all DVUI/GL rendering state out of `src/app/wallpaper_controller.zig`.
const std = @import("std");
const dvui = @import("dvui");
const Wallpaper = @import("../app/desktop_wallpaper.zig");
const Controller = @import("../app/wallpaper_controller.zig");
const Paint = @import("desktop_wallpaper_paint.zig");
const TransitionPaint = @import("wallpaper_transition_paint.zig");

const Self = @This();

painter: TransitionPaint.Painter = .{},

pub fn reset(self: *Self) void {
    self.painter.finish();
}

pub fn render(self: *Self, controller: *Controller, width: f32, height: f32) void {
    const scale = dvui.windowNaturalScale();
    if (width > 0 and height > 0) controller.screen_size = .{ .w = width * scale, .h = height * scale };
    // Install the ordinary full-window transparent root before painting the frame.
    Paint.render(controller.config, null, width, height);
    self.renderInto(controller, .{ .r = .{ .w = width * scale, .h = height * scale }, .s = scale }, .{ .w = controller.screen_size.w, .h = controller.screen_size.h });
}

pub fn renderInto(self: *Self, controller: *Controller, area: dvui.RectScale, screen: dvui.Size) void {
    self.prepareTransition(controller);
    self.retireTextures(controller);
    const config = controller.paintingConfig();
    if (controller.animation.active != null or controller.demo_transition) {
        const active = controller.animation.active;
        const from_image = if (controller.demo_transition) controller.displayedImage() else if (controller.retired_image) |*image| image else null;
        self.painter.render(
            .{ .config = if (controller.demo_transition) config else controller.retired_config, .image = from_image, .zoom = if (controller.demo_transition) controller.demo_from_zoom else 1 },
            .{ .config = config, .image = controller.displayedImage(), .zoom = if (controller.demo_transition) controller.demo_to_zoom else 1 },
            .{ .kind = if (active) |value| value.kind else .fade, .progress = controller.animation.progress(controller.last_now_ms), .backwards = if (active) |value| value.backwards else false, .seed = if (active) |value| value.seed else 0 },
            area,
            screen,
        ) catch |err| {
            std.log.warn("wallpaper transition failed: {s}; displaying the final image", .{@errorName(err)});
            // The source image remains usable if a target allocation fails.
            controller.animation.stop();
            controller.demo_transition = false;
            self.painter.finish();
            self.retireTextures(controller);
            Paint.renderInto(config, controller.displayedImage(), area, screen);
        };
    } else Paint.renderInto(config, controller.displayedImage(), area, screen);
    controller.visible_config = config;
    controller.image_exposed = controller.image != null;
}

pub fn prepareTransition(self: *Self, controller: *Controller) void {
    if (!controller.transition_pending) return;
    if (controller.capture_pending and !controller.reduced_motion) {
        _ = self.painter.capture();
    } else self.painter.finish();
    controller.startPendingTransition();
}

pub fn retireTextures(self: *Self, controller: *Controller) void {
    if (controller.discarded_image) |*old| if (releaseImage(old)) {
        controller.discarded_image = null;
    };
    if (controller.animation.active == null and !controller.transition_pending) {
        self.painter.finish();
        if (controller.retired_image) |*old| if (releaseImage(old)) {
            controller.retired_image = null;
        };
    }
}

fn releaseImage(old: *Wallpaper.Image) bool {
    const window = dvui.currentWindow();
    const source: dvui.ImageSource = .{ .pixels = .{ .rgba = old.rgba, .width = old.width, .height = old.height } };
    window.texture_cache.invalidate(window.gpa, source.hash()) catch return false;
    if (old.tile) |tile| {
        const tiled: dvui.ImageSource = .{ .pixels = .{ .rgba = tile.rgba, .width = tile.width, .height = tile.height } };
        window.texture_cache.invalidate(window.gpa, tiled.hash()) catch return false;
    }
    old.deinit();
    return true;
}
