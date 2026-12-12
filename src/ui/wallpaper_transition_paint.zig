//! GPU wallpaper transitions. Call render/capture only inside the owning Window's
//! begin/end pair. Runtime owns time, image lifetime and repaint scheduling.
//! Painter is single-owner state: do not copy an active painter between views.
const std = @import("std");
const dvui = @import("dvui");
const D = @import("../model/desktop_components.zig");
const Wallpaper = @import("../app/desktop_wallpaper.zig");
const Placement = @import("desktop_wallpaper_paint.zig");

pub const Source = struct { config: D.Wallpaper, image: ?*const Wallpaper.Image = null, zoom: f32 = 1 };
pub const Options = struct {
    kind: D.Effects.Kind,
    progress: f32,
    backwards: bool = false,
    seed: u64 = 0,
};

const Key = dvui.Texture.Cache.Key;
const TextureRef = struct { key: Key, texture: dvui.Texture };
var identities: std.atomic.Value(u64) = .init(1);

pub const Painter = struct {
    identity: u64 = 0,
    sequence: u64 = 0,
    last_key: ?Key = null,
    snapshot_key: ?Key = null,
    last_window: ?*dvui.Window = null,
    snapshot_window: ?*dvui.Window = null,

    /// Freeze the last complete output, including its transparent margins.
    /// Cache.get must succeed now; a key is never a claim of texture ownership.
    /// A failed capture clears an older snapshot so the caller's from fallback wins.
    pub fn capture(self: *Painter) bool {
        self.finish();
        const cw = dvui.currentWindow();
        if (self.last_window != cw) return false;
        const key = self.last_key orelse return false;
        if (cw.texture_cache.get(key) == null) return false;
        self.snapshot_key = key;
        self.snapshot_window = cw;
        return true;
    }

    /// Cache owns all textures. No GPU calls, manual free, or live Window needed.
    pub fn finish(self: *Painter) void {
        self.snapshot_key = null;
        self.snapshot_window = null;
    }

    pub fn render(self: *Painter, from: Source, to: Source, options: Options, area: dvui.RectScale, screen: dvui.Size) !void {
        const area_size = dvui.Size.cast(area.r.size());
        if (!validSize(area_size) or !validSize(screen) or !std.math.isFinite(area.r.x) or !std.math.isFinite(area.r.y) or !std.math.isFinite(area.s) or area.s <= 0) return;
        if (self.identity == 0) self.identity = identities.fetchAdd(1, .monotonic);
        const cw = dvui.currentWindow();
        // Pin only the frozen frame, never all previous output keys.
        var snapshot: ?TextureRef = null;
        if (self.snapshot_window == cw) {
            if (self.snapshot_key) |key| {
                if (cw.texture_cache.get(key)) |texture| snapshot = .{ .key = key, .texture = texture };
            }
        }
        const p = unit(options.progress);
        const full = Dimensions.fromSize(area_size);
        // Blur is intentionally bounded in fill-rate during the animation.
        // Both endpoints use the exact full-size source, without blur/downsampling.
        const output_size = if (options.kind == .focus and p > 0 and p < 1) full.limited(960) else full;
        const output = try dvui.Texture.Target.create(output_size.createOptions(.linear));
        var target_owned = true;
        defer if (target_owned) cw.backend.textureDestroyTarget(output);
        {
            const previous = try beginTarget(output);
            defer _ = previous.setAsCurrent();
            const previous_clip = dvui.clipGet();
            dvui.clipSet(output_size.rect());
            defer dvui.clipSet(previous_clip);
            const previous_alpha = dvui.alpha(1);
            dvui.alphaSet(1);
            defer dvui.alphaSet(previous_alpha);
            // Preserve exact adjacent tile boundaries at fractional preview scales.
            const previous_snap = dvui.snapToPixelsSet(false);
            defer _ = dvui.snapToPixelsSet(previous_snap);
            if (options.kind == .pixelate and p > 0 and p < 1) {
                const stage = pixelStage(p);
                if (stage.old_full > 0) try self.layer(from, snapshot, full, screen, output_size, options, false, false, stage.old_full);
                if (stage.old_pixel > 0) try self.layer(from, snapshot, full, screen, output_size, options, false, true, stage.old_pixel);
                if (stage.new_pixel > 0) try self.layer(to, null, full, screen, output_size, options, true, true, stage.new_pixel);
                if (stage.new_full > 0) try self.layer(to, null, full, screen, output_size, options, true, false, stage.new_full);
            } else {
                if (p < 1) try self.layer(from, snapshot, full, screen, output_size, options, false, false, 1);
                if (p > 0) try self.layer(to, null, full, screen, output_size, options, true, false, 1);
            }
        }
        // The Target must no longer be current before conversion destroys it.
        const texture = try cw.backend.textureFromTarget(output);
        target_owned = false;
        self.sequence +%= 1;
        const key = self.makeKey(0x6f7574707574, &.{self.sequence});
        try cacheTexture(key, texture);
        // Render with ordinary source-over only AFTER additive composition.
        // Restore inherited alpha/clipping/deferred-render state for the final draw.
        try dvui.renderTexture(texture, area, .{});
        self.last_key = key;
        self.last_window = cw;
    }

    fn makeKey(self: *const Painter, tag: u64, values: []const u64) Key {
        var hash = std.hash.Wyhash.init(0xd55a_7770_7472_616e);
        hash.update(std.mem.asBytes(&self.identity));
        hash.update(std.mem.asBytes(&tag));
        hash.update(std.mem.sliceAsBytes(values));
        return hash.final();
    }

    fn layer(self: *Painter, source: Source, snapshot: ?TextureRef, full: Dimensions, screen: dvui.Size, output: Dimensions, options: Options, incoming: bool, pixel: bool, weight: f32) !void {
        var reference = snapshot orelse (try self.sourceTexture(source, full, screen) orelse return);
        if (pixel) reference = try self.pixelTexture(reference);
        const texture = reference.texture;
        const cw = dvui.currentWindow();
        // Both colour AND alpha are summed. Source-over here would darken the
        // outgoing translucent image and leak old content into transparent fit bars.
        try cw.backend.textureBlend(texture, .add);
        defer cw.backend.textureBlend(texture, .over) catch {};
        const p = unit(options.progress);
        if (options.kind == .focus and p > 0 and p < 1) {
            // Separable-Gaussian 3x3 product kernel, 9 GPU samples per source.
            // UV offsets are relative to the view, independent of output resolution.
            const radius = 0.018 * 4 * p * (1 - p);
            const taps = [_]f32{ 0.25, 0.5, 0.25 };
            for (0..3) |iy| for (0..3) |ix| {
                try drawMesh(texture, output, screen, options, incoming, .{
                    .weight = weight * taps[ix] * taps[iy],
                    .offset = .{ .x = (@as(f32, @floatFromInt(ix)) - 1) * radius * screen.h / screen.w, .y = (@as(f32, @floatFromInt(iy)) - 1) * radius },
                });
            };
        } else if (options.kind == .refraction and p > 0 and p < 1) {
            // Small red/cyan offset taps add dispersion while keeping every tap
            // premultiplied (RGB <= alpha), including translucent picture edges.
            const fringe = 0.10 * 4 * p * (1 - p);
            try drawMesh(texture, output, screen, options, incoming, .{ .weight = weight * (1 - fringe) });
            try drawMesh(texture, output, screen, options, incoming, .{ .weight = weight * fringe / 2, .dispersion = -0.003, .tint = .red });
            try drawMesh(texture, output, screen, options, incoming, .{ .weight = weight * fringe / 2, .dispersion = 0.003, .tint = .cyan });
        } else {
            try drawMesh(texture, output, screen, options, incoming, .{ .weight = weight });
        }
    }

    fn sourceTexture(self: *Painter, source: Source, size: Dimensions, screen: dvui.Size) !?TextureRef {
        if (source.config.path.len == 0) return null;
        const image = source.image orelse return null;
        if (image.width == 0 or image.height == 0) return null;
        const tiled = source.config.fitting == .tile and image.tile != null;
        const rgba = if (tiled) image.tile.?.rgba else image.rgba;
        const iw = if (tiled) image.tile.?.width else image.width;
        const ih = if (tiled) image.tile.?.height else image.height;
        if (iw == 0 or ih == 0) return null;
        const key = self.makeKey(0x736f75726365, &.{
            @intFromPtr(rgba.ptr),        iw,                           ih,                                 size.w,                                              size.h,
            @as(u32, @bitCast(screen.w)), @as(u32, @bitCast(screen.h)), @backingInt(source.config.fitting), std.hash.Wyhash.hash(0, source.config.path.slice()), @as(u32, @bitCast(source.zoom)),
        });
        const cw = dvui.currentWindow();
        if (cw.texture_cache.get(key)) |texture| return .{ .key = key, .texture = texture };
        // CPU image storage is straight RGBA. ImageSource performs the existing
        // cached upload/PMA conversion; all textures below are premultiplied.
        const pixels: dvui.ImageSource = .{ .pixels = .{ .rgba = rgba, .width = iw, .height = ih } };
        const input = try pixels.getTexture();
        const target = try dvui.Texture.Target.create(size.createOptions(.linear));
        var target_owned = true;
        defer if (target_owned) cw.backend.textureDestroyTarget(target);
        {
            const previous = try beginTarget(target);
            defer _ = previous.setAsCurrent();
            const previous_clip = dvui.clipGet();
            dvui.clipSet(size.rect());
            defer dvui.clipSet(previous_clip);
            const image_size: dvui.Size = .{ .w = @floatFromInt(iw), .h = @floatFromInt(ih) };
            if (source.config.fitting == .tile) {
                // Match renderInto's optional prebuilt tile atlas and partial tiles.
                var y: f32 = 0;
                while (y < screen.h) : (y += image_size.h) {
                    var x: f32 = 0;
                    while (x < screen.w) : (x += image_size.w) {
                        const rect: dvui.Rect = .{ .x = x, .y = y, .w = @min(image_size.w, screen.w - x), .h = @min(image_size.h, screen.h - y) };
                        try paintPlaced(input, rect, .{ .w = rect.w / image_size.w, .h = rect.h / image_size.h }, size, screen, source.zoom);
                    }
                }
            } else {
                try paintPlaced(input, Placement.placement(source.config.fitting, screen, image_size), .{ .w = 1, .h = 1 }, size, screen, source.zoom);
            }
        }
        const texture = try cw.backend.textureFromTarget(target);
        target_owned = false;
        try cacheTexture(key, texture);
        return .{ .key = key, .texture = texture };
    }

    fn pixelTexture(self: *Painter, source: TextureRef) !TextureRef {
        const key = self.makeKey(0x706978656c, &.{source.key});
        const cw = dvui.currentWindow();
        if (cw.texture_cache.get(key)) |texture| return .{ .key = key, .texture = texture };
        const size = (Dimensions{ .w = source.texture.width, .h = source.texture.height }).limited(64);
        const target = try dvui.Texture.Target.create(size.createOptions(.nearest));
        var target_owned = true;
        defer if (target_owned) cw.backend.textureDestroyTarget(target);
        {
            const previous = try beginTarget(target);
            defer _ = previous.setAsCurrent();
            const previous_clip = dvui.clipGet();
            dvui.clipSet(size.rect());
            defer dvui.clipSet(previous_clip);
            // One GPU downsample; the resulting texture uses nearest on enlargement.
            try dvui.renderTexture(source.texture, .{ .r = size.rect(), .s = 1 }, .{});
        }
        const texture = try cw.backend.textureFromTarget(target);
        target_owned = false;
        try cacheTexture(key, texture);
        return .{ .key = key, .texture = texture };
    }
};

fn cacheTexture(key: Key, texture: dvui.Texture) !void {
    const cw = dvui.currentWindow();
    // On insertion failure ownership has not transferred to Cache.
    errdefer cw.backend.textureDestroy(texture);
    try cw.texture_cache.add(cw.gpa, key, texture);
}

const Dimensions = struct {
    w: u32,
    h: u32,

    fn fromSize(size: dvui.Size) Dimensions {
        return .{ .w = @intFromFloat(@ceil(size.w)), .h = @intFromFloat(@ceil(size.h)) };
    }
    fn limited(self: Dimensions, maximum: u32) Dimensions {
        const longest = @max(self.w, self.h);
        if (longest <= maximum) return self;
        return .{ .w = @max(1, @as(u32, @intCast(@as(u64, self.w) * maximum / longest))), .h = @max(1, @as(u32, @intCast(@as(u64, self.h) * maximum / longest))) };
    }
    fn rect(self: Dimensions) dvui.Rect.Physical {
        return .{ .w = @floatFromInt(self.w), .h = @floatFromInt(self.h) };
    }
    fn createOptions(self: Dimensions, interpolation: dvui.enums.TextureInterpolation) dvui.Texture.CreateOptions {
        return .{ .width = self.w, .height = self.h, .interpolation = interpolation };
    }
};

// clear() may reset the actual backend to the screen. Always bind AFTER clear,
// and check setAsCurrent's logged-error path before submitting any triangles.
fn beginTarget(target: dvui.Texture.Target) !dvui.RenderTarget {
    const cw = dvui.currentWindow();
    const previous = cw.render_target;
    errdefer _ = previous.setAsCurrent();
    target.clear();
    _ = dvui.RenderTarget.setAsCurrent(.{ .texture = target, .offset = .{} });
    const current = cw.render_target.texture orelse return error.BackendError;
    if (current.ptr != target.ptr) return error.BackendError;
    return previous;
}

fn validSize(size: dvui.Size) bool {
    return std.math.isFinite(size.w) and std.math.isFinite(size.h) and size.w > 0 and size.h > 0 and size.w <= 32768 and size.h <= 32768;
}

fn paintPlaced(texture: dvui.Texture, rect: dvui.Rect, uv: dvui.Rect, size: Dimensions, screen: dvui.Size, zoom_value: f32) !void {
    const sx = @as(f32, @floatFromInt(size.w)) / screen.w;
    const sy = @as(f32, @floatFromInt(size.h)) / screen.h;
    const zoom = if (std.math.isFinite(zoom_value) and zoom_value > 0) zoom_value else 1;
    const crop: dvui.Rect = .{ .x = uv.x + uv.w * (1 - 1 / zoom) / 2, .y = uv.y + uv.h * (1 - 1 / zoom) / 2, .w = uv.w / zoom, .h = uv.h / zoom };
    try dvui.renderTexture(texture, .{ .r = .{ .x = rect.x * sx, .y = rect.y * sy, .w = rect.w * sx, .h = rect.h * sy }, .s = 1 }, .{ .uv = crop });
}

const Point = struct { x: f32 = 0, y: f32 = 0 };
const Tint = enum { white, red, cyan };
const Tap = struct { weight: f32 = 1, offset: Point = .{}, dispersion: f32 = 0, tint: Tint = .white };
const Sample = struct { uv: Point, shift: f32 = 0, weight: f32 };

/// Maximum 48x32 cells / 1617 shared vertices / 3072 triangles per draw.
/// Vertex colours interpolate spatial masks; UVs drive actual GPU resampling.
fn drawMesh(texture: dvui.Texture, size: Dimensions, screen: dvui.Size, options: Options, incoming: bool, tap: Tap) !void {
    const spatial = switch (options.kind) {
        .wipe, .circle, .dissolve, .ripple, .refraction => unit(options.progress) > 0 and unit(options.progress) < 1,
        else => false,
    };
    const nx: usize = if (spatial) 48 else 1;
    const ny: usize = if (spatial) 32 else 1;
    const allocator = dvui.currentWindow().lifo();
    var builder = try dvui.Triangles.Builder.init(allocator, (nx + 1) * (ny + 1), nx * ny * 6);
    defer builder.deinit(allocator);
    const width: f32 = @floatFromInt(size.w);
    const height: f32 = @floatFromInt(size.h);
    for (0..ny + 1) |iy| for (0..nx + 1) |ix| {
        const point: Point = .{ .x = @as(f32, @floatFromInt(ix)) / @as(f32, @floatFromInt(nx)), .y = @as(f32, @floatFromInt(iy)) / @as(f32, @floatFromInt(ny)) };
        const sample = sampleAt(options, incoming, point, screen);
        const byte: u8 = @intFromFloat(@round(255 * unit(sample.weight * tap.weight)));
        builder.appendVertex(.{
            .pos = .{ .x = (point.x + sample.shift) * width, .y = point.y * height },
            // Let the GPU sampler clamp outside UVs. Clamping the four quad
            // corners on the CPU would turn blur translations into image scaling.
            .uv = .{ sample.uv.x + tap.offset.x + tap.dispersion * 4 * unit(options.progress) * (1 - unit(options.progress)), sample.uv.y + tap.offset.y },
            .col = .{ .r = if (tap.tint == .cyan) 0 else byte, .g = if (tap.tint == .red) 0 else byte, .b = if (tap.tint == .red) 0 else byte, .a = byte },
        });
    };
    for (0..ny) |iy| for (0..nx) |ix| {
        const a: dvui.Vertex.Index = @intCast(iy * (nx + 1) + ix);
        const b = a + 1;
        const c = a + @as(dvui.Vertex.Index, @intCast(nx + 1));
        const d = c + 1;
        builder.appendTriangles(&.{ a, c, b, b, c, d });
    };
    try dvui.renderTriangles(builder.build_unowned(), texture);
}

fn sampleAt(options: Options, incoming: bool, point: Point, screen: dvui.Size) Sample {
    const p = unit(options.progress);
    if (p <= 0 or p >= 1) return .{ .uv = point, .weight = if (incoming) p else 1 - p };
    const q = smooth(p);
    var uv = point;
    var amount = q;
    var shift: f32 = 0;
    const envelope = 4 * p * (1 - p);
    switch (options.kind) {
        .fade, .focus => {},
        .pixelate => amount = if (incoming) 1 else 0, // stage supplies complete weights
        .wipe => {
            const x = if (options.backwards) 1 - point.x else point.x;
            amount = smooth((q * 1.12 - 0.06 - x) / 0.12 + 0.5);
        },
        .slide => {
            const direction: f32 = if (options.backwards) -1 else 1;
            shift = direction * (if (incoming) 1 - q else -q);
            amount = if (incoming) 1 else 0;
        },
        .zoom => {
            const scale = 1 + 0.065 * (if (incoming) 1 - q else q);
            uv = .{ .x = (point.x - 0.5) / scale + 0.5, .y = (point.y - 0.5) / scale + 0.5 };
        },
        .circle, .ripple => {
            const dx = (point.x - 0.5) * screen.w;
            const dy = (point.y - 0.5) * screen.h;
            const distance = @sqrt(dx * dx + dy * dy);
            const corner = @sqrt(screen.w * screen.w + screen.h * screen.h) * 0.5;
            const radius = distance / corner;
            amount = smooth((q * 1.16 - 0.08 - radius) / 0.16 + 0.5);
            if (options.kind == .ripple) {
                const delta = radius - q;
                const ring = @exp(-delta * delta * 55);
                const displacement = @sin(delta * 44) * ring * 0.024 * envelope * @min(screen.w, screen.h);
                const denominator = @max(distance, 1);
                uv.x += dx / denominator * displacement / screen.w;
                uv.y += dy / denominator * displacement / screen.h;
            }
        },
        .dissolve => amount = smooth((q * 1.12 - 0.06 - noise(point.x * 18, point.y * 12, options.seed)) / 0.10 + 0.5),
        .refraction => {
            const phase = noise(0, 0, options.seed) * 6.2831853;
            const grain = noise(point.x * 12, point.y * 9, options.seed) - 0.5;
            const wave_x = @sin(point.y * 22 + p * 8 + phase) + grain * 1.4;
            const wave_y = @cos(point.x * 19 - p * 7 + phase) + grain;
            uv.x += wave_x * 0.018 * envelope * screen.h / screen.w;
            uv.y += wave_y * 0.014 * envelope;
        },
    }
    return .{ .uv = uv, .shift = shift, .weight = if (incoming) amount else 1 - amount };
}

const PixelStage = struct { old_full: f32 = 0, old_pixel: f32 = 0, new_pixel: f32 = 0, new_full: f32 = 0 };
fn pixelStage(progress: f32) PixelStage {
    const p = unit(progress);
    if (p < 1.0 / 3.0) {
        const q = smooth(p * 3);
        return .{ .old_full = 1 - q, .old_pixel = q };
    }
    if (p < 2.0 / 3.0) {
        const q = smooth(p * 3 - 1);
        return .{ .old_pixel = 1 - q, .new_pixel = q };
    }
    const q = smooth(p * 3 - 2);
    return .{ .new_pixel = 1 - q, .new_full = q };
}

fn unit(value: f32) f32 {
    return if (std.math.isFinite(value)) @min(1, @max(0, value)) else 0;
}
fn smooth(value: f32) f32 {
    const t = unit(value);
    return t * t * (3 - 2 * t);
}
fn randomCell(x: u32, y: u32, seed: u64) f32 {
    var bits = seed ^ (@as(u64, x) *% 0x9e3779b185ebca87) ^ (@as(u64, y) *% 0xc2b2ae3d27d4eb4f);
    bits = (bits ^ (bits >> 30)) *% 0xbf58476d1ce4e5b9;
    bits = (bits ^ (bits >> 27)) *% 0x94d049bb133111eb;
    bits ^= bits >> 31;
    return @as(f32, @floatFromInt(bits >> 40)) / 16777215.0;
}
fn noise(x: f32, y: f32, seed: u64) f32 {
    const ix: u32 = @intFromFloat(@floor(x));
    const iy: u32 = @intFromFloat(@floor(y));
    const fx = smooth(x - @floor(x));
    const fy = smooth(y - @floor(y));
    const a = std.math.lerp(randomCell(ix, iy, seed), randomCell(ix + 1, iy, seed), fx);
    const b = std.math.lerp(randomCell(ix, iy + 1, seed), randomCell(ix + 1, iy + 1, seed), fx);
    return std.math.lerp(a, b, fy);
}

test "all effect endpoints preserve complete source geometry and alpha weights" {
    const screen: dvui.Size = .{ .w = 1920, .h = 1080 };
    for (D.Effects.kinds) |kind| for ([_]f32{ 0, 1 }) |p| for ([_]Point{ .{}, .{ .x = 0.5, .y = 0.5 }, .{ .x = 1, .y = 1 } }) |point| {
        const a = sampleAt(.{ .kind = kind, .progress = p, .seed = 42 }, false, point, screen);
        const b = sampleAt(.{ .kind = kind, .progress = p, .seed = 42 }, true, point, screen);
        try std.testing.expectEqualDeep(point, a.uv);
        try std.testing.expectEqualDeep(point, b.uv);
        try std.testing.expectEqual(@as(f32, 0), a.shift);
        try std.testing.expectEqual(@as(f32, 0), b.shift);
        try std.testing.expectEqual(1 - p, a.weight);
        try std.testing.expectEqual(p, b.weight);
    };
}

test "spatial masks complement and backwards wipe mirrors the forward wipe" {
    const screen: dvui.Size = .{ .w = 1920, .h = 1080 };
    for ([_]D.Effects.Kind{ .fade, .wipe, .circle, .dissolve, .ripple, .refraction }) |kind| for (0..11) |i| {
        const point: Point = .{ .x = @as(f32, @floatFromInt(i)) / 10, .y = 0.3 };
        const opts: Options = .{ .kind = kind, .progress = 0.4, .seed = 987 };
        const old = sampleAt(opts, false, point, screen);
        const new = sampleAt(opts, true, point, screen);
        try std.testing.expectApproxEqAbs(@as(f32, 1), old.weight + new.weight, 0.00001);
        if (kind == .wipe) {
            var reverse = opts;
            reverse.backwards = true;
            const mirrored = sampleAt(reverse, true, .{ .x = 1 - point.x, .y = point.y }, screen);
            try std.testing.expectApproxEqAbs(new.weight, mirrored.weight, 0.00001);
        }
    };
    const slide_old = sampleAt(.{ .kind = .slide, .progress = 0.5 }, false, .{}, screen);
    const slide_new = sampleAt(.{ .kind = .slide, .progress = 0.5 }, true, .{}, screen);
    try std.testing.expectApproxEqAbs(@as(f32, 1), slide_new.shift - slide_old.shift, 0.00001);
}

test "pixel stages conserve weight and use only pixel sources at midpoint" {
    for (0..101) |i| {
        const s = pixelStage(@as(f32, @floatFromInt(i)) / 100);
        try std.testing.expectApproxEqAbs(@as(f32, 1), s.old_full + s.old_pixel + s.new_pixel + s.new_full, 0.00001);
    }
    const middle = pixelStage(0.5);
    try std.testing.expectEqual(@as(f32, 0), middle.old_full + middle.new_full);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), middle.old_pixel, 0.00001);
    try std.testing.expectEqualDeep(PixelStage{ .old_full = 1 }, pixelStage(0));
    try std.testing.expectEqualDeep(PixelStage{ .new_full = 1 }, pixelStage(1));
}

test "seeded spatial noise is stable nonuniform and resolution bounds preserve aspect" {
    const a = noise(1.25, 3.75, 91);
    try std.testing.expectEqual(a, noise(1.25, 3.75, 91));
    try std.testing.expect(a >= 0 and a <= 1);
    try std.testing.expect(a != noise(1.25, 3.75, 92));
    try std.testing.expect(a != noise(7.25, 3.75, 91));
    try std.testing.expectEqualDeep(Dimensions{ .w = 960, .h = 540 }, (Dimensions{ .w = 3840, .h = 2160 }).limited(960));
    try std.testing.expectEqualDeep(Dimensions{ .w = 36, .h = 64 }, (Dimensions{ .w = 1080, .h = 1920 }).limited(64));
}
