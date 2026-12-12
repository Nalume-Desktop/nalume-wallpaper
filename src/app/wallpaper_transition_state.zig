//! Playback-independent effect selection and a finite, on-demand frame clock.
const std = @import("std");
const Effects = @import("../model/wallpaper_effects.zig");
const Self = @This();

pub const Active = struct {
    kind: Effects.Kind,
    started_ms: u64,
    duration_ms: u32,
    backwards: bool,
    seed: u64,
    next_frame_ms: u64,
};

sampler: Effects.Sampler = Effects.Sampler.init(0x7a757368656c6c),
active: ?Active = null,
serial: u64 = 0,

pub fn init(seed: u64) Self {
    return .{ .sampler = Effects.Sampler.init(seed) };
}

/// Call only after a new image has decoded, or an explicit local preview starts.
/// Reduced motion and direct cuts leave the effect queue untouched.
pub fn start(self: *Self, config: Effects.Config, now_ms: u64, backwards: bool, reduced_motion: bool) bool {
    if (reduced_motion or config.mode == .none) {
        self.stop();
        return false;
    }
    const kind = (self.sampler.next(config) catch {
        self.stop();
        return false;
    }) orelse {
        self.stop();
        return false;
    };
    self.serial +%= 1;
    self.active = .{
        .kind = kind,
        .started_ms = now_ms,
        .duration_ms = config.duration_ms,
        .backwards = backwards,
        .seed = std.hash.Wyhash.hash(self.serial, std.mem.asBytes(&now_ms)),
        .next_frame_ms = now_ms +| 16,
    };
    return true;
}

pub fn stop(self: *Self) void {
    self.active = null;
}

pub fn progress(self: *const Self, now_ms: u64) f32 {
    const active = self.active orelse return 1;
    return @min(1, @as(f32, @floatFromInt(now_ms -| active.started_ms)) / @as(f32, @floatFromInt(active.duration_ms)));
}

/// Returns a redraw request, including exactly one final frame. Never catches up
/// by emitting a burst of missed frames when the compositor has withheld a frame.
pub fn pulse(self: *Self, now_ms: u64) bool {
    const active = if (self.active) |*value| value else return false;
    if (now_ms >= active.started_ms +| active.duration_ms) {
        self.stop();
        return true;
    }
    if (now_ms < active.next_frame_ms) return false;
    active.next_frame_ms = now_ms +| 16;
    return true;
}

pub fn nextDeadlineMs(self: *const Self) ?u64 {
    const active = self.active orelse return null;
    return @min(active.next_frame_ms, active.started_ms +| active.duration_ms);
}

test "wallpaper transition clock emits final frame then becomes completely idle" {
    var clock = Self.init(17);
    try std.testing.expect(clock.start(.{ .duration_ms = 350 }, 1000, false, false));
    try std.testing.expectEqual(@as(?u64, 1016), clock.nextDeadlineMs());
    try std.testing.expect(!clock.pulse(1015));
    try std.testing.expect(clock.pulse(1016));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), clock.progress(1175), 0.0001);
    try std.testing.expect(clock.pulse(1350));
    try std.testing.expect(clock.active == null);
    try std.testing.expect(clock.nextDeadlineMs() == null);
    try std.testing.expect(!clock.pulse(10_000));
}

test "wallpaper transition late frames skip work and replacement starts at its own clock" {
    var clock = Self.init(19);
    try std.testing.expect(clock.start(.{ .duration_ms = 1000 }, 1000, true, false));
    try std.testing.expect(clock.pulse(1500));
    try std.testing.expectEqual(@as(?u64, 1516), clock.nextDeadlineMs());
    try std.testing.expect(!clock.pulse(1500));
    try std.testing.expect(clock.start(.{ .duration_ms = 350, .fixed = .ripple, .pool = 1 << @backingInt(Effects.Kind.ripple) }, 1550, false, false));
    try std.testing.expectEqual(Effects.Kind.ripple, clock.active.?.kind);
    try std.testing.expect(!clock.active.?.backwards);
    try std.testing.expectEqual(@as(f32, 0), clock.progress(1550));
}

test "reduced motion and direct cuts never consume the effect pool" {
    const config: Effects.Config = .{ .mode = .random, .pool = Effects.all_mask };
    var actual = Self.init(9123);
    var control = Self.init(9123);
    try std.testing.expect(!actual.start(config, 1, false, true));
    try std.testing.expect(!actual.start(.{ .mode = .none, .pool = 0 }, 2, false, false));
    try std.testing.expect(actual.start(config, 3, false, false));
    try std.testing.expect(control.start(config, 3, false, false));
    try std.testing.expectEqual(control.active.?.kind, actual.active.?.kind);
    actual.stop();
    try std.testing.expect(actual.nextDeadlineMs() == null);
}
