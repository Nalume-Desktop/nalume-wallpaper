//! Shared strict JSON extraction and sibling config path helpers.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn siblingConfigPath(a: Allocator, settings_path: ?[]const u8, filename: []const u8, comptime invalid_err: anyerror) !?[]u8 {
    const path = settings_path orelse return null;
    return try std.fs.path.join(a, &.{ std.fs.path.dirname(path) orelse return invalid_err, filename });
}

pub fn rejectUnknown(value: std.json.Value, allowed: []const []const u8, comptime invalid_err: anyerror) !void {
    if (value != .object) return invalid_err;
    var fields = value.object.iterator();
    while (fields.next()) |entry| {
        for (allowed) |key| {
            if (std.mem.eql(u8, entry.key_ptr.*, key)) break;
        } else return error.UnknownField;
    }
}

pub fn field(value: std.json.Value, key: []const u8, comptime invalid_err: anyerror) !std.json.Value {
    if (value != .object) return invalid_err;
    return value.object.get(key) orelse return invalid_err;
}

pub fn integer(value: std.json.Value, comptime invalid_err: anyerror) !u64 {
    switch (value) {
        .integer => |n| return if (n >= 0) @intCast(n) else invalid_err,
        .number_string => |text| {
            if (text.len == 0) return invalid_err;
            for (text) |c| if (c < '0' or c > '9') return invalid_err;
            return std.fmt.parseInt(u64, text, 10) catch invalid_err;
        },
        else => return invalid_err,
    }
}

pub fn boolean(value: std.json.Value, comptime invalid_err: anyerror) !bool {
    if (value != .bool) return invalid_err;
    return value.bool;
}

pub fn string(value: std.json.Value, comptime invalid_err: anyerror) ![]const u8 {
    if (value != .string) return invalid_err;
    return value.string;
}

pub fn enumeration(comptime T: type, value: std.json.Value, comptime invalid_err: anyerror) !T {
    const text = try string(value, invalid_err);
    inline for (@typeInfo(T).@"enum".field_names) |entry| {
        if (std.mem.eql(u8, entry, text)) return @field(T, entry);
    }
    return invalid_err;
}
