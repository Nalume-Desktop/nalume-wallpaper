//! Independent wallpaper snapshots and persistence.
const std = @import("std");
const D = @import("../model/desktop_components.zig");
const AtomicFile = @import("atomic_file.zig");
const Json = @import("json_helpers.zig");
const Allocator = std.mem.Allocator;

pub const schema: u64 = 1;
pub const max_file_size = 256 * 1024;

pub const Snapshot = struct {
    wallpaper: D.Wallpaper = .{},
    /// Receipt of the saved wallpaper document.
    source_hash: ?u64 = null,
};

pub fn configPath(gpa: Allocator, settings_path: ?[]const u8) !?[]u8 {
    return Json.siblingConfigPath(gpa, settings_path, "wallpaper.json", error.InvalidWallpaperPath);
}

fn field(value: std.json.Value, key: []const u8) !std.json.Value {
    return Json.field(value, key, error.InvalidWallpaperDocument);
}

fn integer(value: std.json.Value) !u64 {
    return Json.integer(value, error.InvalidWallpaperDocument);
}

fn string(value: std.json.Value) ![]const u8 {
    return Json.string(value, error.InvalidWallpaperDocument);
}

fn boolean(value: std.json.Value) !bool {
    return Json.boolean(value, error.InvalidWallpaperDocument);
}

fn enumeration(comptime T: type, value: std.json.Value) !T {
    return Json.enumeration(T, value, error.InvalidWallpaperDocument);
}

fn readEffects(value: std.json.Value) !D.Effects.Config {
    if (value != .object) return error.InvalidWallpaperDocument;
    var effects: D.Effects.Config = .{};
    if (value.object.get("mode")) |v| effects.mode = try enumeration(D.Effects.Mode, v);
    if (value.object.get("fixed")) |v| effects.fixed = try enumeration(D.Effects.Kind, v);
    if (value.object.get("duration_ms")) |v| {
        effects.duration_ms = std.math.cast(u32, try integer(v)) orelse return error.InvalidWallpaperEffectDuration;
    }
    if (value.object.get("pool")) |v| {
        if (v != .array) return error.InvalidWallpaperDocument;
        effects.pool = 0;
        for (v.array.items) |item| {
            const kind = try enumeration(D.Effects.Kind, item);
            if (effects.contains(kind)) return error.InvalidWallpaperEffectPool;
            // Do not use Config.set: parsing must reject a dangling fixed value,
            // rather than silently repairing user-authored preferences.
            effects.pool |= @as(u16, 1) << @intCast(@backingInt(kind));
        }
    }
    try effects.validate();
    return effects;
}

fn readWallpaper(value: std.json.Value) !D.Wallpaper {
    var wallpaper: D.Wallpaper = .{};
    const kind = try field(value, "kind");
    wallpaper.kind = try enumeration(D.WallpaperKind, kind);
    if (value.object.get("fitting")) |v| wallpaper.fitting = try enumeration(D.Fitting, v);
    if (value.object.get("path")) |v| try wallpaper.path.set(try string(v));
    if (value.object.get("current")) |v| try wallpaper.current.set(try string(v));
    inline for (.{ "recursive", "rotate", "resume", "paused" }) |name| {
        if (value.object.get(name)) |v| @field(wallpaper, name) = try boolean(v);
    }
    if (value.object.get("interval_seconds")) |v| {
        wallpaper.interval_seconds = std.math.cast(u32, try integer(v)) orelse return error.InvalidWallpaperInterval;
    }
    if (value.object.get("order")) |v| wallpaper.order = try enumeration(D.WallpaperOrder, v);
    if (value.object.get("seed")) |v| wallpaper.seed = try integer(v);
    if (value.object.get("effects")) |v| wallpaper.effects = try readEffects(v);
    try wallpaper.validate();
    return wallpaper;
}

fn document(gpa: Allocator, bytes: []const u8) !std.json.Parsed(std.json.Value) {
    if (bytes.len > max_file_size) return error.WallpaperDocumentTooLarge;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    // Keep decimal tokens intact, including seeds greater than i64 and 2^53.
    return std.json.parseFromSlice(std.json.Value, gpa, bytes, .{ .parse_numbers = false });
}

pub fn parse(gpa: Allocator, bytes: []const u8) !Snapshot {
    const parsed = try document(gpa, bytes);
    defer parsed.deinit();
    if (try integer(try field(parsed.value, "schema")) != schema) return error.UnsupportedWallpaperSchema;
    return .{
        .wallpaper = try readWallpaper(try field(parsed.value, "wallpaper")),
        .source_hash = std.hash.Wyhash.hash(0, bytes),
    };
}

pub fn load(gpa: Allocator, io: std.Io, path: ?[]const u8) !Snapshot {
    const destination = path orelse return .{};
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, destination, gpa, .limited(max_file_size)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer gpa.free(bytes);
    return parse(gpa, bytes);
}

pub fn encode(gpa: Allocator, snapshot: *const Snapshot) ![]u8 {
    try snapshot.wallpaper.validate();
    const wallpaper = &snapshot.wallpaper;
    var pool: [D.Effects.kinds.len]D.Effects.Kind = undefined;
    var pool_len: usize = 0;
    for (D.Effects.kinds) |kind| {
        if (wallpaper.effects.contains(kind)) {
            pool[pool_len] = kind;
            pool_len += 1;
        }
    }
    const bytes = try std.json.Stringify.valueAlloc(gpa, .{
        .schema = schema,
        .wallpaper = .{
            .kind = wallpaper.kind,
            .fitting = wallpaper.fitting,
            .path = wallpaper.path.slice(),
            .recursive = wallpaper.recursive,
            .rotate = wallpaper.rotate,
            .interval_seconds = wallpaper.interval_seconds,
            .order = wallpaper.order,
            .@"resume" = wallpaper.@"resume",
            .paused = wallpaper.paused,
            .current = wallpaper.current.slice(),
            .seed = wallpaper.seed,
            .effects = .{
                .mode = wallpaper.effects.mode,
                .pool = pool[0..pool_len],
                .fixed = wallpaper.effects.fixed,
                .duration_ms = wallpaper.effects.duration_ms,
            },
        },
    }, .{});
    errdefer gpa.free(bytes);
    if (bytes.len > max_file_size) return error.WallpaperDocumentTooLarge;
    return bytes;
}

/// Only the returned snapshot carries the committed receipt; errors preserve the draft.
pub fn save(gpa: Allocator, io: std.Io, path: ?[]const u8, snapshot: Snapshot) !Snapshot {
    const destination = path orelse return error.WallpaperPathUnavailable;
    const bytes = try encode(gpa, &snapshot);
    defer gpa.free(bytes);
    // Compute the receipt before committing: no fallible work follows the rename.
    var receipt = snapshot;
    receipt.source_hash = std.hash.Wyhash.hash(0, bytes);
    AtomicFile.writeAtomicChecked(gpa, io, destination, bytes, max_file_size, snapshot.source_hash) catch |err| return switch (err) {
        error.FileConflict => error.WallpaperFileConflict,
        error.InvalidPath => error.InvalidWallpaperPath,
        error.TemporaryCollision => error.WallpaperTemporaryCollision,
        else => err,
    };
    return receipt;
}

test "wallpaper preferences roundtrip every field kind fitting and full width seed" {
    const gpa = std.testing.allocator;
    inline for (std.meta.tags(D.WallpaperKind)) |kind| {
        inline for (std.meta.tags(D.Fitting)) |fitting| {
            for ([_]u64{ 0, 9_007_199_254_740_993, std.math.maxInt(i64), std.math.maxInt(u64) }) |seed| {
                const snapshot: Snapshot = .{ .wallpaper = .{
                    .kind = kind,
                    .fitting = fitting,
                    .path = try D.Path.init("/tmp/壁纸目录"),
                    .recursive = true,
                    .rotate = false,
                    .interval_seconds = std.math.maxInt(u32),
                    .order = .sequential,
                    .@"resume" = false,
                    .paused = true,
                    .current = try D.Path.init("/tmp/壁纸目录/current.png"),
                    .seed = seed,
                } };
                const bytes = try encode(gpa, &snapshot);
                defer gpa.free(bytes);
                const restored = try parse(gpa, bytes);
                try std.testing.expect(snapshot.wallpaper.eql(restored.wallpaper));
                try std.testing.expectEqual(std.hash.Wyhash.hash(0, bytes), restored.source_hash.?);
            }
        }
    }
    try std.testing.expectError(error.InvalidWallpaperDocument, parse(gpa, "{\"schema\":1,\"wallpaper\":{\"kind\":\"transparent\"}}"));
    const empty = try parse(gpa, "{\"schema\":1,\"wallpaper\":{\"kind\":\"image\",\"path\":\"\"}}");
    try std.testing.expect(empty.wallpaper.eql(.{}));
    const empty_bytes = try encode(gpa, &empty);
    defer gpa.free(empty_bytes);
    try std.testing.expect((try parse(gpa, empty_bytes)).wallpaper.eql(.{}));
    try std.testing.expectEqual(@as(?[]u8, null), try configPath(gpa, null));
    const path = (try configPath(gpa, "/tmp/config/settings.json")).?;
    defer gpa.free(path);
    try std.testing.expectEqualStrings("/tmp/config/wallpaper.json", path);
}

test "wallpaper preferences reject invalid schema settings types and integer tokens" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedWallpaperSchema, parse(gpa, "{\"schema\":2}"));
    try std.testing.expectError(error.InvalidWallpaperDocument, parse(gpa, "{}"));
    const invalid = [_][]const u8{
        "{\"kind\":\"builtin\"}",
        "{\"kind\":\"unknown\"}",
        "{\"kind\":\"image\",\"rotate\":1}",
        "{\"kind\":\"image\",\"fitting\":\"bad\"}",
        "{\"kind\":\"image\",\"order\":\"bad\"}",
        "{\"kind\":\"image\",\"seed\":18446744073709551616}",
        "{\"kind\":\"image\",\"seed\":-1}",
        "{\"kind\":\"image\",\"seed\":1.0}",
        "{\"kind\":\"image\",\"seed\":1e3}",
        "{\"kind\":\"image\",\"seed\":\"12\"}",
    };
    for (invalid) |wallpaper| {
        const bytes = try std.fmt.allocPrint(gpa, "{{\"schema\":1,\"wallpaper\":{s}}}", .{wallpaper});
        defer gpa.free(bytes);
        try std.testing.expectError(error.InvalidWallpaperDocument, parse(gpa, bytes));
    }
    try std.testing.expectError(error.InvalidWallpaperPath, parse(gpa, "{\"schema\":1,\"wallpaper\":{\"kind\":\"image\",\"path\":\"relative.png\"}}"));
    try std.testing.expectError(error.InvalidWallpaperPath, parse(gpa, "{\"schema\":1,\"wallpaper\":{\"kind\":\"image\",\"current\":\"relative.png\"}}"));
    try std.testing.expectError(error.InvalidWallpaperInterval, parse(gpa, "{\"schema\":1,\"wallpaper\":{\"kind\":\"image\",\"interval_seconds\":0}}"));
    try std.testing.expectError(error.InvalidWallpaperInterval, parse(gpa, "{\"schema\":1,\"wallpaper\":{\"kind\":\"image\",\"interval_seconds\":4294967296}}"));
    try std.testing.expectError(error.InvalidUtf8, parse(gpa, "\xff"));
    try std.testing.expectError(error.InvalidUtf8, parse(gpa, "{\"schema\":1,\"wallpaper\":{\"kind\":\"image\",\"path\":\"\\u0000\"}}"));
    const oversized = try gpa.alloc(u8, max_file_size + 1);
    defer gpa.free(oversized);
    @memset(oversized, ' ');
    try std.testing.expectError(error.WallpaperDocumentTooLarge, parse(gpa, oversized));
}

test "wallpaper preferences default only when the configuration is missing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/wallpaper.json", .{tmp.sub_path});
    defer gpa.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "desktop.json", .data = "{\"wallpaper\":{\"kind\":\"image\",\"path\":\"/tmp/old.png\"}}" });
    const missing = try load(gpa, io, path);
    try std.testing.expect(missing.wallpaper.eql(.{}));
    try std.testing.expect(missing.source_hash == null);
    try tmp.dir.writeFile(io, .{ .sub_path = "wallpaper.json", .data = "{}" });
    try std.testing.expectError(error.InvalidWallpaperDocument, load(gpa, io, path));
    try std.testing.expectError(error.WallpaperFileConflict, save(gpa, io, path, missing));
}

test "wallpaper preferences atomic receipts reject stale saves and preserve original on failure" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/wallpaper.json", .{tmp.sub_path});
    defer gpa.free(path);
    const missing: Snapshot = .{};
    var committed = try save(gpa, io, path, missing);
    try std.testing.expectError(error.WallpaperFileConflict, save(gpa, io, path, missing));
    const stale = committed;
    committed.wallpaper.paused = true;
    committed = try save(gpa, io, path, committed);
    try std.testing.expectError(error.WallpaperFileConflict, save(gpa, io, path, stale));
    const original = try tmp.dir.readFileAlloc(io, "wallpaper.json", gpa, .limited(max_file_size));
    defer gpa.free(original);
    var draft = committed;
    draft.wallpaper.paused = false;
    const Failure = struct {
        fn sync(_: ?*anyopaque, _: std.Io.File) std.Io.File.SyncError!void {
            return error.InputOutput;
        }
        fn rename(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir, _: []const u8) std.Io.Dir.RenameError!void {
            return error.AccessDenied;
        }
    };
    var vtable = io.vtable.*;
    vtable.fileSync = Failure.sync;
    const failing_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    try std.testing.expectError(error.InputOutput, save(gpa, failing_io, path, draft));
    vtable.fileSync = io.vtable.fileSync;
    vtable.dirRename = Failure.rename;
    try std.testing.expectError(error.AccessDenied, save(gpa, failing_io, path, draft));
    const after = try tmp.dir.readFileAlloc(io, "wallpaper.json", gpa, .limited(max_file_size));
    defer gpa.free(after);
    try std.testing.expectEqualStrings(original, after);
    try std.testing.expectEqual(committed.source_hash, draft.source_hash);
    var iterator = tmp.dir.iterate();
    while (try iterator.next(io)) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, entry.name, ".tmp-") == null);
    }
    const file = try tmp.dir.openFile(io, "wallpaper.json", .{});
    defer file.close(io);
    try std.testing.expectEqual(@as(u32, 0o600), (try file.stat(io)).permissions.toMode() & 0o777);
    var invalid = committed;
    invalid.wallpaper.interval_seconds = 0;
    try std.testing.expectError(error.InvalidWallpaperInterval, save(gpa, io, path, invalid));
    try std.testing.expectError(error.WallpaperPathUnavailable, save(gpa, io, null, committed));
    try tmp.dir.deleteFile(io, "wallpaper.json");
    try std.testing.expectError(error.WallpaperFileConflict, save(gpa, io, path, committed));
}

test "wallpaper effects roundtrip modes catalog names none retention and old defaults" {
    const gpa = std.testing.allocator;
    for (std.meta.tags(D.Effects.Mode)) |mode| {
        for (D.Effects.kinds) |fixed| {
            const snapshot: Snapshot = .{ .wallpaper = .{ .effects = .{
                .mode = mode,
                .pool = D.Effects.all_mask,
                .fixed = fixed,
                .duration_ms = 2000,
            } } };
            const bytes = try encode(gpa, &snapshot);
            defer gpa.free(bytes);
            const restored = try parse(gpa, bytes);
            try std.testing.expect(snapshot.wallpaper.eql(restored.wallpaper));
            const parsed = try document(gpa, bytes);
            defer parsed.deinit();
            try std.testing.expectEqual(schema, try integer(try field(parsed.value, "schema")));
            const effects = try field(try field(parsed.value, "wallpaper"), "effects");
            const pool = try field(effects, "pool");
            try std.testing.expect(pool == .array);
            try std.testing.expectEqual(D.Effects.kinds.len, pool.array.items.len);
            for (pool.array.items, D.Effects.kinds) |entry, kind| {
                try std.testing.expectEqualStrings(@tagName(kind), try string(entry));
            }
        }
    }
    const none: Snapshot = .{ .wallpaper = .{ .effects = .{ .mode = .none, .pool = 0, .fixed = .ripple, .duration_ms = 100 } } };
    const bytes = try encode(gpa, &none);
    defer gpa.free(bytes);
    try std.testing.expect(none.wallpaper.eql((try parse(gpa, bytes)).wallpaper));
    const old = try parse(gpa, "{\"schema\":1,\"wallpaper\":{\"kind\":\"image\"}}");
    try std.testing.expect(old.wallpaper.effects.eql(.{}));
    const partial = try parse(gpa, "{\"schema\":1,\"wallpaper\":{\"kind\":\"image\",\"effects\":{\"duration_ms\":600}}}");
    try std.testing.expect(partial.wallpaper.effects.eql(.{ .duration_ms = 600 }));
    const defaults: D.Wallpaper = .{};
    try std.testing.expect(!defaults.eql(partial.wallpaper));
}

test "wallpaper effects reject malformed pool enum types durations and dangling fixed values" {
    const gpa = std.testing.allocator;
    const Case = struct { effects: []const u8, err: anyerror };
    const cases = [_]Case{
        .{ .effects = "null", .err = error.InvalidWallpaperDocument },
        .{ .effects = "[]", .err = error.InvalidWallpaperDocument },
        .{ .effects = "{\"mode\":\"future\"}", .err = error.InvalidWallpaperDocument },
        .{ .effects = "{\"mode\":1}", .err = error.InvalidWallpaperDocument },
        .{ .effects = "{\"fixed\":\"future\"}", .err = error.InvalidWallpaperDocument },
        .{ .effects = "{\"fixed\":false}", .err = error.InvalidWallpaperDocument },
        .{ .effects = "{\"pool\":1023}", .err = error.InvalidWallpaperDocument },
        .{ .effects = "{\"pool\":\"fade\"}", .err = error.InvalidWallpaperDocument },
        .{ .effects = "{\"pool\":[0]}", .err = error.InvalidWallpaperDocument },
        .{ .effects = "{\"pool\":[\"future\"]}", .err = error.InvalidWallpaperDocument },
        .{ .effects = "{\"pool\":[\"fade\",\"fade\"]}", .err = error.InvalidWallpaperEffectPool },
        .{ .effects = "{\"pool\":[\"wipe\"],\"fixed\":\"fade\"}", .err = error.InvalidWallpaperFixedEffect },
        .{ .effects = "{\"pool\":[]}", .err = error.EmptyWallpaperEffectPool },
        .{ .effects = "{\"mode\":\"sequential\",\"pool\":[]}", .err = error.EmptyWallpaperEffectPool },
        .{ .effects = "{\"mode\":\"random\",\"pool\":[]}", .err = error.EmptyWallpaperEffectPool },
        .{ .effects = "{\"duration_ms\":99}", .err = error.InvalidWallpaperEffectDuration },
        .{ .effects = "{\"duration_ms\":2001}", .err = error.InvalidWallpaperEffectDuration },
        .{ .effects = "{\"duration_ms\":4294967296}", .err = error.InvalidWallpaperEffectDuration },
        .{ .effects = "{\"duration_ms\":-1}", .err = error.InvalidWallpaperDocument },
        .{ .effects = "{\"duration_ms\":350.0}", .err = error.InvalidWallpaperDocument },
        .{ .effects = "{\"duration_ms\":3.5e2}", .err = error.InvalidWallpaperDocument },
        .{ .effects = "{\"duration_ms\":\"350\"}", .err = error.InvalidWallpaperDocument },
    };
    for (cases) |case| {
        const bytes = try std.fmt.allocPrint(gpa, "{{\"schema\":1,\"wallpaper\":{{\"kind\":\"image\",\"effects\":{s}}}}}", .{case.effects});
        defer gpa.free(bytes);
        try std.testing.expectError(case.err, parse(gpa, bytes));
    }
    var invalid: Snapshot = .{};
    invalid.wallpaper.effects.pool = 1024;
    try std.testing.expectError(error.InvalidWallpaperEffectPool, encode(gpa, &invalid));
    invalid.wallpaper.effects = .{ .pool = 0 };
    try std.testing.expectError(error.EmptyWallpaperEffectPool, encode(gpa, &invalid));
    invalid.wallpaper.effects = .{ .duration_ms = 99 };
    try std.testing.expectError(error.InvalidWallpaperEffectDuration, encode(gpa, &invalid));
    invalid.wallpaper.effects = .{ .fixed = .wipe };
    try std.testing.expectError(error.InvalidWallpaperFixedEffect, encode(gpa, &invalid));
}

test "wallpaper effects save through the existing receipt" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/wallpaper.json", .{tmp.sub_path});
    defer gpa.free(path);
    var draft = try load(gpa, io, path);
    try std.testing.expect(draft.wallpaper.effects.eql(.{}));
    draft.wallpaper.effects = .{ .mode = .random, .pool = D.Effects.all_mask, .fixed = .circle, .duration_ms = 600 };
    var saved = try save(gpa, io, path, draft);
    try std.testing.expect(saved.wallpaper.eql((try load(gpa, io, path)).wallpaper));
    const stale = saved;
    saved.wallpaper.effects = .{ .mode = .none, .pool = 0, .fixed = .circle, .duration_ms = 600 };
    saved = try save(gpa, io, path, saved);
    try std.testing.expectError(error.WallpaperFileConflict, save(gpa, io, path, stale));
    var invalid = saved;
    invalid.wallpaper.effects.duration_ms = 2001;
    try std.testing.expectError(error.InvalidWallpaperEffectDuration, save(gpa, io, path, invalid));
    const restored = try load(gpa, io, path);
    try std.testing.expect(saved.wallpaper.eql(restored.wallpaper));
    try std.testing.expectEqual(saved.source_hash, restored.source_hash);
}
