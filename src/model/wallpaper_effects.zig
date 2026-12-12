//! Wallpaper effect preferences and independent, allocation-free playback state.
//! Only next() consumes an effect; failed image loads and previews need not call it.
const std = @import("std");

pub const Kind = enum {
    fade,
    wipe,
    slide,
    zoom,
    focus,
    circle,
    pixelate,
    dissolve,
    ripple,
    refraction,

    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .fade => "淡入淡出",
            .wipe => "柔边擦除",
            .slide => "平移推进",
            .zoom => "缩放淡化",
            .focus => "景深交接",
            .circle => "圆形扩散",
            .pixelate => "像素化重组",
            .dissolve => "噪声溶解",
            .ripple => "水波扩散",
            .refraction => "玻璃折射",
        };
    }

    pub fn description(self: Kind) []const u8 {
        return switch (self) {
            .fade => "平滑交接两张壁纸",
            .wipe => "柔和边缘扫过画面",
            .slide => "新图进入，旧图移出",
            .zoom => "轻微缩放并渐变交接",
            .focus => "模糊后重新对焦",
            .circle => "从圆心向外揭开新图",
            .pixelate => "像素块聚合为新画面",
            .dissolve => "沿不规则纹理逐渐显露",
            .ripple => "波纹经过并切换画面",
            .refraction => "短暂折射后恢复清晰",
        };
    }
};

pub const Mode = enum { none, fixed, sequential, random };
/// Stable catalog order also defines pool bits and sequential playback order.
pub const kinds = std.meta.tags(Kind);
pub const all_mask: u16 = 1023;

fn bit(kind: Kind) u16 {
    return @as(u16, 1) << @intCast(@backingInt(kind));
}

pub const Config = struct {
    mode: Mode = .fixed,
    pool: u16 = 1,
    fixed: Kind = .fade,
    duration_ms: u32 = 350,

    pub fn contains(self: Config, kind: Kind) bool {
        return self.pool & bit(kind) != 0;
    }

    /// Clearing the pool is a valid draft operation. Validation decides whether
    /// the current mode can be applied; none retains the previous fixed choice.
    pub fn set(self: *Config, kind: Kind, enabled: bool) void {
        if (enabled) {
            self.pool |= bit(kind);
        } else {
            self.pool &= ~bit(kind);
        }
        if (!self.contains(self.fixed)) {
            for (kinds) |candidate| {
                if (self.contains(candidate)) {
                    self.fixed = candidate;
                    break;
                }
            }
        }
    }

    pub fn validate(self: Config) !void {
        if (self.duration_ms < 100 or self.duration_ms > 2000) return error.InvalidWallpaperEffectDuration;
        if (self.pool & ~all_mask != 0) return error.InvalidWallpaperEffectPool;
        if (self.mode != .none and self.pool == 0) return error.EmptyWallpaperEffectPool;
        if (self.mode == .fixed and !self.contains(self.fixed)) return error.InvalidWallpaperFixedEffect;
    }

    pub fn eql(self: Config, other: Config) bool {
        return self.mode == other.mode and self.pool == other.pool and
            self.fixed == other.fixed and self.duration_ms == other.duration_ms;
    }
};

/// Runtime only: never serialize this state or share it with the image playlist.
/// Sequential and random cursors are independent. none/fixed do not advance
/// either cursor; duration/fixed changes do not discard an in-flight cycle.
/// A changed random pool starts a fresh cycle and avoids the last random effect
/// when possible. Sequential pool edits continue after the last catalog index.
/// Copy the sampler for speculative work, then commit the copy on image success.
pub const Sampler = struct {
    rng: std.Random.DefaultPrng,
    sequential_last: ?Kind = null,
    random_pool: u16 = 0,
    random_cycle: [kinds.len]Kind = @splat(.fade),
    random_len: usize = 0,
    random_position: usize = 0,
    random_last: ?Kind = null,

    pub fn init(seed: u64) Sampler {
        return .{ .rng = .init(seed) };
    }

    pub fn reset(self: *Sampler, seed: u64) void {
        self.* = init(seed);
    }

    /// An invalid config returns an error before changing any runtime state.
    /// null means an immediate switch without animation.
    pub fn next(self: *Sampler, config: Config) !?Kind {
        try config.validate();
        switch (config.mode) {
            .none => return null,
            .fixed => return config.fixed,
            .sequential => {
                const start: usize = if (self.sequential_last) |last| @as(usize, @backingInt(last)) + 1 else 0;
                for (0..kinds.len) |offset| {
                    const candidate = kinds[(start + offset) % kinds.len];
                    if (config.contains(candidate)) {
                        self.sequential_last = candidate;
                        return candidate;
                    }
                }
                unreachable; // validate guarantees a nonempty, known pool.
            },
            .random => {
                if (self.random_pool != config.pool or self.random_position == self.random_len) self.shuffle(config);
                const result = self.random_cycle[self.random_position];
                self.random_position += 1;
                self.random_last = result;
                return result;
            },
        }
    }

    /// The next choice without consuming a cursor or random number.
    pub fn peek(self: *const Sampler, config: Config) !?Kind {
        var copy = self.*;
        return copy.next(config);
    }

    fn shuffle(self: *Sampler, config: Config) void {
        self.random_pool = config.pool;
        self.random_len = 0;
        self.random_position = 0;
        for (kinds) |kind| {
            if (config.contains(kind)) {
                self.random_cycle[self.random_len] = kind;
                self.random_len += 1;
            }
        }
        self.rng.random().shuffleWithIndex(Kind, self.random_cycle[0..self.random_len], u32);
        if (self.random_len > 1 and self.random_last == self.random_cycle[0]) {
            std.mem.swap(Kind, &self.random_cycle[0], &self.random_cycle[1]);
        }
    }
};

test "effect catalog defaults duration boundaries and exact preference equality" {
    const defaults: Config = .{};
    try defaults.validate();
    try std.testing.expectEqual(@as(usize, 10), kinds.len);
    var mask: u16 = 0;
    for (kinds) |kind| {
        mask |= bit(kind);
        try std.testing.expect(std.unicode.utf8ValidateSlice(kind.label()));
        try std.testing.expect(std.unicode.utf8ValidateSlice(kind.description()));
        try std.testing.expect(kind.label().len > 0 and kind.description().len > 0);
    }
    try std.testing.expectEqual(all_mask, mask);
    try std.testing.expectEqualStrings("淡入淡出", Kind.fade.label());
    try std.testing.expectEqualStrings("短暂折射后恢复清晰", Kind.refraction.description());
    for ([_]u32{ 100, 350, 2000 }) |duration| try (Config{ .duration_ms = duration }).validate();
    for ([_]u32{ 0, 99, 2001, std.math.maxInt(u32) }) |duration| {
        try std.testing.expectError(error.InvalidWallpaperEffectDuration, (Config{ .mode = .none, .duration_ms = duration }).validate());
    }
    try std.testing.expectError(error.InvalidWallpaperEffectPool, (Config{ .mode = .none, .pool = 1024 }).validate());
    try std.testing.expectError(error.InvalidWallpaperFixedEffect, (Config{ .pool = bit(.wipe) }).validate());
    try std.testing.expect(!defaults.eql(.{ .mode = .none }));
    try std.testing.expect(!defaults.eql(.{ .pool = all_mask }));
    try std.testing.expect(!defaults.eql(.{ .fixed = .wipe }));
    try std.testing.expect(!defaults.eql(.{ .duration_ms = 400 }));
    try std.testing.expect(defaults.eql(.{}));
}

test "effect pool repairs fixed selection and keeps empty none preferences" {
    var config: Config = .{};
    config.set(.refraction, true);
    config.set(.circle, true);
    config.set(.fade, false);
    try std.testing.expectEqual(Kind.circle, config.fixed);
    try std.testing.expect(config.contains(.circle) and !config.contains(.fade));
    config.set(.circle, false);
    try std.testing.expectEqual(Kind.refraction, config.fixed);
    config.set(.refraction, false);
    try std.testing.expectEqual(Kind.refraction, config.fixed);
    for ([_]Mode{ .fixed, .sequential, .random }) |mode| {
        config.mode = mode;
        try std.testing.expectError(error.EmptyWallpaperEffectPool, config.validate());
    }
    config.mode = .none;
    try config.validate();
    config.set(.slide, true);
    try std.testing.expectEqual(Kind.slide, config.fixed);
    try config.validate();
}

test "effect sequential cursor skips unchecked kinds and fixed none previews do not advance" {
    var sampler = Sampler.init(42);
    var config: Config = .{ .mode = .sequential, .pool = bit(.wipe) | bit(.circle) | bit(.refraction) };
    for ([_]Kind{ .wipe, .circle, .refraction, .wipe }) |expected| {
        try std.testing.expectEqual(@as(?Kind, expected), try sampler.peek(config));
        try std.testing.expectEqual(@as(?Kind, expected), try sampler.next(config));
    }
    const before = sampler;
    try std.testing.expectEqual(@as(?Kind, .fade), try sampler.next(.{}));
    try std.testing.expectEqual(@as(?Kind, null), try sampler.next(.{ .mode = .none, .pool = 0 }));
    try std.testing.expectError(error.EmptyWallpaperEffectPool, sampler.next(.{ .mode = .random, .pool = 0 }));
    try std.testing.expect(std.meta.eql(before, sampler));
    config.set(.circle, false);
    try std.testing.expectEqual(@as(?Kind, .refraction), try sampler.next(config));
    config.pool = bit(.zoom);
    for (0..5) |_| try std.testing.expectEqual(@as(?Kind, .zoom), try sampler.next(config));
}

test "effect random deterministic shuffle exhausts sparse pools and avoids cycle repeats" {
    for (0..8) |seed| {
        for (1..kinds.len + 1) |count| {
            // Build sparse pools, including the last catalog entry.
            var config: Config = .{ .mode = .random, .pool = 0 };
            for (0..count) |i| config.set(kinds[(i * 3) % kinds.len], true);
            var sampler = Sampler.init(seed);
            var duplicate = Sampler.init(seed);
            var last: ?Kind = null;
            for (0..12) |_| {
                var seen: u16 = 0;
                for (0..count) |i| {
                    const peeked = try sampler.peek(config);
                    const kind = (try sampler.next(config)).?;
                    try std.testing.expectEqual(peeked, @as(?Kind, kind));
                    try std.testing.expectEqual(try duplicate.next(config), @as(?Kind, kind));
                    try std.testing.expect(config.contains(kind));
                    try std.testing.expect(seen & bit(kind) == 0);
                    if (i == 0 and count > 1) try std.testing.expect(last != kind);
                    seen |= bit(kind);
                    last = kind;
                }
                try std.testing.expectEqual(config.pool, seen);
            }
            sampler.reset(seed);
            var fresh = Sampler.init(seed);
            try std.testing.expectEqual(try fresh.next(config), try sampler.next(config));
        }
    }
}

test "effect random pool changes rebuild safely and temporary fixed mode preserves its queue" {
    var sampler = Sampler.init(99);
    const config: Config = .{ .mode = .random, .pool = all_mask };
    const first = (try sampler.next(config)).?;
    var duplicate = sampler;
    for (0..4) |_| {
        _ = try sampler.next(.{});
        _ = try sampler.next(.{ .mode = .none });
    }
    try std.testing.expectEqual(try duplicate.next(config), try sampler.next(config));
    const current = sampler.random_last.?;
    var reduced: Config = .{ .mode = .random, .pool = 0 };
    reduced.set(current, true);
    reduced.set(if (current == .fade) .refraction else .fade, true);
    const next_kind = (try sampler.next(reduced)).?;
    try std.testing.expect(next_kind != current);
    try std.testing.expectEqual(@as(?Kind, current), try sampler.next(reduced));
    reduced.pool = bit(first);
    for (0..5) |_| try std.testing.expectEqual(@as(?Kind, first), try sampler.next(reduced));
}
