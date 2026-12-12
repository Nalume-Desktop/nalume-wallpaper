//! Desktop value snapshots. No borrowed strings, filesystem effects, or service ownership.
const std = @import("std");
pub const Effects = @import("wallpaper_effects.zig");
pub const capacity = 16;
pub const grid: f32 = 8;
pub const coordinate_limit: f32 = 1_000_000;
pub const Kind = enum { clock, folder, trash };
pub const DisplayMode = enum { icons, list };
pub const Sort = enum { name, modified, type };
pub const WallpaperKind = enum { image, folder };
pub const Fitting = enum { fill, fit, stretch, center, tile };
pub const WallpaperOrder = enum { sequential, random };

/// Fixed, owned UTF-8. A failed set leaves the previous value intact.
pub fn fixedString(comptime size: usize) type {
    return struct {
        bytes: [size]u8 = @splat(0),
        len: usize = 0,
        const Self = @This();
        pub fn init(value: []const u8) !Self {
            var result: Self = .{};
            try result.set(value);
            return result;
        }
        pub fn set(self: *Self, value: []const u8) !void {
            if (value.len > size) return error.TextTooLong;
            if (!std.unicode.utf8ValidateSlice(value) or std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidUtf8;
            // Copy before clearing the tail so set(slice()) and overlapping values work.
            std.mem.copyForwards(u8, self.bytes[0..value.len], value);
            @memset(self.bytes[value.len..], 0);
            self.len = value.len;
        }
        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..@min(self.len, size)];
        }
        pub fn validate(self: *const Self) !void {
            if (self.len > size) return error.TextTooLong;
            if (!std.unicode.utf8ValidateSlice(self.slice()) or std.mem.indexOfScalar(u8, self.slice(), 0) != null) return error.InvalidUtf8;
        }
    };
}
pub const Text = fixedString(256);
pub const Path = fixedString(4096);
pub const Rect = struct {
    x: f32 = 64,
    y: f32 = 96,
    w: f32 = 360,
    h: f32 = 160,
    pub fn validate(self: Rect) !void {
        for ([_]f32{ self.x, self.y, self.w, self.h }) |value| {
            if (!std.math.isFinite(value) or @abs(value) > coordinate_limit) return error.InvalidDesktopRect;
        }
        if (self.w <= 0 or self.h <= 0) return error.InvalidDesktopRect;
    }
    pub fn clamped(self: Rect, available: Rect) Rect {
        return clamp(self, available);
    }
};
pub const Wallpaper = struct {
    kind: WallpaperKind = .image,
    path: Path = .{},
    fitting: Fitting = .fill,
    recursive: bool = false,
    rotate: bool = true,
    interval_seconds: u32 = 900,
    order: WallpaperOrder = .random,
    @"resume": bool = true,
    paused: bool = false,
    current: Path = .{},
    seed: u64 = 0,
    effects: Effects.Config = .{},

    pub fn validate(self: *const Wallpaper) !void {
        try self.path.validate();
        try self.current.validate();
        if (self.path.len != 0 and !std.fs.path.isAbsolute(self.path.slice())) return error.InvalidWallpaperPath;
        if (self.current.len != 0 and !std.fs.path.isAbsolute(self.current.slice())) return error.InvalidWallpaperPath;
        if (self.interval_seconds == 0) return error.InvalidWallpaperInterval;
        try self.effects.validate();
    }

    pub fn eql(a: Wallpaper, b: Wallpaper) bool {
        return a.kind == b.kind and a.fitting == b.fitting and
            a.recursive == b.recursive and a.rotate == b.rotate and
            a.interval_seconds == b.interval_seconds and a.order == b.order and
            a.@"resume" == b.@"resume" and a.paused == b.paused and a.seed == b.seed and
            std.mem.eql(u8, a.path.slice(), b.path.slice()) and
            std.mem.eql(u8, a.current.slice(), b.current.slice()) and a.effects.eql(b.effects);
    }
};
pub const Instance = struct {
    id: u64 = 0,
    kind: Kind = .clock,
    rect: Rect = .{},
    title: Text = .{},
    folder_path: Path = .{},
    folder_show_title: bool = true,
    folder_show_background: bool = true,
    trash_show_background: bool = true,
    show_hidden: bool = false,
    show_extensions: bool = true,
    display_mode: DisplayMode = .icons,
    sort: Sort = .name,
    descending: bool = false,
    clock_show_date: bool = true,
    clock_show_seconds: bool = false,
    twenty_four_hour: bool = true,
    trash_show_name: bool = true,
    clock_show_background: bool = false,
    pub fn validate(self: *const Instance) !void {
        try self.rect.validate();
        try self.title.validate();
        try self.folder_path.validate();
        if (self.kind == .folder and (self.folder_path.len == 0 or !std.fs.path.isAbsolute(self.folder_path.slice()))) return error.InvalidFolderPath;
    }
};
pub const Definition = struct { kind: Kind, name: []const u8, detail: []const u8 };
pub const catalog = [_]Definition{
    .{ .kind = .clock, .name = "时钟", .detail = "本地时间与日期" },
    .{ .kind = .folder, .name = "文件夹", .detail = "显示明确选择的目录" },
    .{ .kind = .trash, .name = "回收站", .detail = "打开回收站" },
};
pub fn name(kind: Kind) []const u8 {
    for (catalog) |entry| if (entry.kind == kind) return entry.name;
    unreachable;
}
pub const Config = struct {
    next_id: u64 = 1,
    instances: [capacity]Instance = @splat(.{}),
    len: u8 = 0,
    /// Optimistic save receipt; never encoded.
    source_hash: ?u64 = null,
    single_click_open: bool = false,
    pub fn defaults() Config {
        var result: Config = .{};
        _ = result.add(.clock, null) catch unreachable;
        _ = result.add(.trash, null) catch unreachable;
        return result;
    }
    pub fn get(self: *Config, id: u64) ?*Instance {
        for (self.instances[0..@min(self.len, capacity)]) |*item| if (item.id == id) return item;
        return null;
    }
    pub fn getConst(self: *const Config, id: u64) ?*const Instance {
        for (self.instances[0..@min(self.len, capacity)]) |*item| if (item.id == id) return item;
        return null;
    }
    pub fn find(self: *const Config, id: u64) ?*const Instance {
        return self.getConst(id);
    }
    pub fn byKind(self: *const Config, kind: Kind) ?*const Instance {
        for (self.instances[0..@min(self.len, capacity)]) |*item| if (item.kind == kind) return item;
        return null;
    }
    /// Only trash is a singleton. Failure never consumes an id or changes a draft.
    pub fn add(self: *Config, kind: Kind, path: ?[]const u8) !u64 {
        if (kind == .trash and self.byKind(.trash) != null) return error.DuplicateComponent;
        if (self.len >= capacity) return error.TooManyComponents;
        if (self.next_id == 0 or self.next_id == std.math.maxInt(u64)) return error.DesktopIdExhausted;
        var item: Instance = .{ .id = self.next_id, .kind = kind, .title = try Text.init(name(kind)) };
        if (kind == .folder) {
            item.folder_path = try Path.init(path orelse "");
            item.rect = .{ .x = 464, .y = 96, .w = 448, .h = 360 };
        } else if (kind == .trash) item.rect = .{ .x = 64, .y = 320, .w = 104, .h = 120 };
        if (kind != .folder or path != null) try item.validate();
        self.instances[self.len] = item;
        self.len += 1;
        self.next_id += 1;
        return item.id;
    }
    /// Removes presentation only; never touches files or trash contents.
    pub fn remove(self: *Config, id: u64) void {
        for (self.instances[0..@min(self.len, capacity)], 0..) |item, index| if (item.id == id) {
            std.mem.copyForwards(Instance, self.instances[index .. self.len - 1], self.instances[index + 1 .. self.len]);
            self.len -= 1;
            self.instances[self.len] = .{};
            return;
        };
    }
    pub fn validate(self: *const Config) !void {
        if (self.len > capacity or self.next_id == 0) return error.InvalidDesktopConfig;
        for (self.instances[0..self.len], 0..) |*item, index| {
            if (item.id == 0 or item.id >= self.next_id) return error.InvalidDesktopId;
            try item.validate();
            for (self.instances[0..index]) |other| {
                if (other.id == item.id or (item.kind == .trash and other.kind == .trash)) return error.DuplicateComponent;
            }
        }
    }
    /// Receipt and inactive array slots do not affect draft equality.
    pub fn eql(self: *const Config, other: *const Config) bool {
        if (self.len != other.len or self.len > capacity or self.next_id != other.next_id or self.single_click_open != other.single_click_open) return false;
        for (self.instances[0..self.len], other.instances[0..other.len]) |left, right| if (!std.meta.eql(left, right)) return false;
        return true;
    }
};
pub fn defaults() Config {
    return Config.defaults();
}
/// Logical usable desktop rectangle; the bar is excluded from its top edge.
pub fn bounds(width: f32, height: f32, top_inset: f32) Rect {
    const w = finiteSize(width);
    const h = finiteSize(height);
    const top = std.math.clamp(finiteSize(top_inset), 0, h);
    return .{ .x = 0, .y = top, .w = w, .h = h - top };
}
fn finiteSize(value: f32) f32 {
    return if (std.math.isFinite(value)) std.math.clamp(value, 0, coordinate_limit) else 0;
}
/// Rendering clamp: tiny/zero surfaces may produce zero footprints, without changing persisted sizes.
pub fn clamp(rect: Rect, available: Rect) Rect {
    const area = Rect{ .x = if (std.math.isFinite(available.x)) available.x else 0, .y = if (std.math.isFinite(available.y)) available.y else 0, .w = finiteSize(available.w), .h = finiteSize(available.h) };
    const w = @min(finiteSize(rect.w), area.w);
    const h = @min(finiteSize(rect.h), area.h);
    return .{ .x = std.math.clamp(if (std.math.isFinite(rect.x)) rect.x else area.x, area.x, area.x + area.w - w), .y = std.math.clamp(if (std.math.isFinite(rect.y)) rect.y else area.y, area.y, area.y + area.h - h), .w = w, .h = h };
}
pub fn snap(value: f32) f32 {
    if (!std.math.isFinite(value)) return 0;
    return @round(std.math.clamp(value, -coordinate_limit, coordinate_limit) / grid) * grid;
}

test "desktop defaults snapshots singleton and monotonic identities" {
    var config = defaults();
    try config.validate();
    try std.testing.expectEqual(@as(u8, 2), config.len);
    try std.testing.expect(config.byKind(.folder) == null);
    const original = config;
    try std.testing.expectError(error.InvalidFolderPath, config.add(.folder, "relative"));
    try std.testing.expectError(error.DuplicateComponent, config.add(.trash, null));
    try std.testing.expect(config.eql(&original));
    const folder = try config.add(.folder, "/tmp/文件夹");
    const second = try config.add(.folder, "/tmp/another");
    try config.get(folder).?.title.set("草稿");
    try std.testing.expect(original.getConst(folder) == null);
    config.remove(folder);
    try std.testing.expect(config.getConst(folder) == null);
    try std.testing.expect(config.getConst(second) != null);
    try std.testing.expect(try config.add(.clock, null) > second);
    while (config.len < capacity) _ = try config.add(.clock, null);
    try std.testing.expectError(error.TooManyComponents, config.add(.clock, null));
    try config.validate();
}
test "unconfigured folders are editable drafts but cannot be saved" {
    var config = defaults();
    const id = try config.add(.folder, null);
    try std.testing.expectEqual(@as(usize, 0), config.get(id).?.folder_path.len);
    try std.testing.expectError(error.InvalidFolderPath, config.validate());
    try config.get(id).?.folder_path.set("/tmp");
    try config.validate();
}

test "desktop strict strings ids and finite rectangles" {
    var title = try Text.init("中文");
    try std.testing.expectError(error.InvalidUtf8, title.set("\xff"));
    try std.testing.expectEqualStrings("中文", title.slice());
    try title.set(title.slice()[3..]);
    try std.testing.expectEqualStrings("文", title.slice());
    var config = defaults();
    config.instances[1].id = config.instances[0].id;
    try std.testing.expectError(error.DuplicateComponent, config.validate());
    config = defaults();
    config.next_id = 2;
    try std.testing.expectError(error.InvalidDesktopId, config.validate());
    config = defaults();
    config.instances[0].rect.x = std.math.nan(f32);
    try std.testing.expectError(error.InvalidDesktopRect, config.validate());
    config = defaults();
    config.next_id = std.math.maxInt(u64);
    try std.testing.expectError(error.DesktopIdExhausted, config.add(.clock, null));
}
test "desktop clamp stays inside usable fractional and tiny surfaces with eight pixel snap" {
    for (0..1024) |width| {
        const area = bounds(@as(f32, @floatFromInt(width)) / 2, 340.5, 32.25);
        const result = clamp(.{ .x = -40, .y = 900, .w = 448, .h = 360 }, area);
        try std.testing.expect(result.x >= area.x and result.y >= area.y);
        try std.testing.expect(result.x + result.w <= area.x + area.w + 0.001);
        try std.testing.expect(result.y + result.h <= area.y + area.h + 0.001);
    }
    try std.testing.expectEqual(@as(f32, 16), snap(13));
    try std.testing.expectEqual(@as(f32, -16), snap(-13));
    const tiny = clamp(.{}, bounds(0, 0, 30));
    try std.testing.expectEqual(@as(f32, 0), tiny.w);
    try std.testing.expectEqual(@as(f32, 0), tiny.h);
}
