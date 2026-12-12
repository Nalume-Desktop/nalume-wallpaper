//! Monotonic timing and local wall-clock helpers backed by std.Io.Clock.
const std = @import("std");
pub const LocalClock = struct {
    hour: u8,
    minute: u8,
    second: u8,
    date: ?[]const u8 = null,
};

pub const ns_per_ms = 1_000_000;

pub fn nowNs(io: std.Io) u64 {
    const ns = std.Io.Clock.awake.now(io).nanoseconds;
    return if (ns > 0) @intCast(ns) else 0;
}

pub fn nowMs(io: std.Io) u64 {
    return nowNs(io) / ns_per_ms;
}

pub fn deadlineTimeout(deadline: i128, now: i128) i32 {
    const remaining = @max(deadline -| now, 0);
    return @intCast(@min(@divTrunc(remaining, ns_per_ms) + @intFromBool(@mod(remaining, ns_per_ms) != 0), 250));
}

// Linux libc struct tm, including its timezone extension fields.
const LocalTime = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

extern "c" fn localtime_r(timer: *const std.c.time_t, result: *LocalTime) ?*LocalTime;

pub fn localClock(io: std.Io, storage: *[64]u8) ?LocalClock {
    const seconds = @divFloor(std.Io.Clock.now(.real, io).nanoseconds, std.time.ns_per_s);
    const time = std.math.cast(std.c.time_t, seconds) orelse return null;
    var local: LocalTime = undefined;
    if (localtime_r(&time, &local) == null) return null;
    if (local.hour < 0 or local.hour > 23 or local.min < 0 or local.min > 59 or local.sec < 0 or local.sec > 60) return null;
    const date = std.fmt.bufPrint(storage, "{d}年 {d}月{d}日", .{ local.year + 1900, local.mon + 1, local.mday }) catch null;
    return .{ .hour = @intCast(local.hour), .minute = @intCast(local.min), .second = @intCast(local.sec), .date = date };
}

test "deadline waits round up and preserve the idle cap" {
    try std.testing.expectEqual(@as(i32, 0), deadlineTimeout(0, 0));
    try std.testing.expectEqual(@as(i32, 0), deadlineTimeout(0, 10));
    try std.testing.expectEqual(@as(i32, 0), deadlineTimeout(-1, 0));
    try std.testing.expectEqual(@as(i32, 1), deadlineTimeout(1, 0));
    try std.testing.expectEqual(@as(i32, 16), deadlineTimeout(16_000_000, 0));
    try std.testing.expectEqual(@as(i32, 17), deadlineTimeout(16_666_667, 0));
    try std.testing.expectEqual(@as(i32, 250), deadlineTimeout(1_000_000_000, 0));
    try std.testing.expectEqual(@as(i32, 250), deadlineTimeout(std.math.maxInt(i128), std.math.minInt(i128)));
}
