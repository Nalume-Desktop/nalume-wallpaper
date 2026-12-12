//! Background wallpaper-only saves and reloads backed by std.Io (AsyncConfigStore).
const std = @import("std");
const Preferences = @import("wallpaper_preferences.zig");
const Store = @import("config_store.zig").AsyncConfigStore(Preferences.Snapshot, Ops);
const Allocator = std.mem.Allocator;
const Snapshot = Preferences.Snapshot;

const Ops = struct {
    pub fn defaultValue() Snapshot {
        return .{};
    }
    pub fn load(gpa: Allocator, io: std.Io, path: ?[]const u8) anyerror!Snapshot {
        return Preferences.load(gpa, io, path);
    }
    pub fn save(gpa: Allocator, io: std.Io, path: ?[]const u8, settings: Snapshot) anyerror!Snapshot {
        return Preferences.save(gpa, io, path, settings);
    }
};

pub const Completion = Store.Completion;
pub const Saver = Store.Saver;
pub const Worker = Store.Worker;

const submitEventually = Store.TestHelper.submitEventually;
const reloadEventually = Store.TestHelper.reloadEventually;
const completionEventually = Store.TestHelper.completionEventually;

fn fixedReceipt(_: Allocator, snapshot: Snapshot) anyerror!Snapshot {
    var receipt = snapshot;
    receipt.source_hash = 123;
    return receipt;
}

test "wallpaper writer owns snapshots and paths and never blocks UI polling on save" {
    const D = @import("../model/desktop_components.zig");
    const io = std.testing.io;
    var gate: Store.TestHelper.HeldSaver = .{ .expected_path = "wallpaper.json", .transform = fixedReceipt };
    var path = "wallpaper.json".*;
    const worker = try Worker.createWithSaver(std.testing.allocator, io, &path, gate.hook());
    defer _ = worker.destroy();
    defer gate.release(io);
    var draft: Snapshot = .{ .wallpaper = .{ .kind = .folder, .path = try D.Path.init("/tmp/original"), .seed = std.math.maxInt(u64) } };
    const original = draft;
    try submitEventually(worker, draft);
    try draft.wallpaper.path.set("/tmp/changed");
    @memset(&path, 'x');
    gate.waitEntered(io);
    for (0..100) |_| {
        try std.testing.expect(worker.busy());
        try std.testing.expect(worker.takeCompletion() == null);
        try std.testing.expectError(error.Busy, worker.submit(draft));
        try std.testing.expectError(error.Busy, worker.submitReload());
    }
    try std.testing.expectEqualStrings("wallpaper.json", worker.path.?);
    gate.release(io);
    const completion = try completionEventually(worker);
    try std.testing.expect(completion.save_error == null);
    try std.testing.expect(!completion.reloaded);
    try std.testing.expect(original.wallpaper.eql(completion.settings.wallpaper));
    try std.testing.expect(original.wallpaper.eql(gate.saved.?.wallpaper));
    try std.testing.expectEqual(@as(?u64, 123), completion.settings.source_hash);
    try std.testing.expect(worker.takeCompletion() == null);
}

test "wallpaper writer drains shutdown and returns original failed save receipt" {
    const worker = try Worker.create(std.testing.allocator, std.testing.io, null);
    var draft: Snapshot = .{ .source_hash = 17 };
    draft.wallpaper.paused = true;
    try submitEventually(worker, draft);
    const completion = worker.destroy().?;
    try std.testing.expectEqual(error.WallpaperPathUnavailable, completion.save_error.?);
    try std.testing.expect(draft.wallpaper.eql(completion.settings.wallpaper));
    try std.testing.expectEqual(draft.source_hash, completion.settings.source_hash);
}

test "wallpaper writer reload reports malformed data and retains save receipts" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/wallpaper.json", .{tmp.sub_path});
    defer gpa.free(path);
    const worker = try Worker.create(gpa, io, path);
    defer _ = worker.destroy();
    try reloadEventually(worker);
    const missing = try completionEventually(worker);
    try std.testing.expect(missing.reloaded and missing.save_error == null);
    try std.testing.expect(missing.settings.wallpaper.eql(.{}));
    try std.testing.expect(missing.settings.source_hash == null);
    try submitEventually(worker, missing.settings);
    const saved = try completionEventually(worker);
    try std.testing.expect(saved.save_error == null and saved.settings.source_hash != null);
    var draft = saved.settings;
    draft.wallpaper.paused = true;
    try submitEventually(worker, draft);
    const updated = try completionEventually(worker);
    try std.testing.expect(updated.save_error == null);
    try tmp.dir.writeFile(io, .{ .sub_path = "wallpaper.json", .data = "{}" });
    try submitEventually(worker, updated.settings);
    const conflict = try completionEventually(worker);
    try std.testing.expectEqual(error.WallpaperFileConflict, conflict.save_error.?);
    try std.testing.expectEqual(updated.settings.source_hash, conflict.settings.source_hash);
    try reloadEventually(worker);
    const malformed = try completionEventually(worker);
    try std.testing.expect(malformed.reloaded);
    try std.testing.expectEqual(error.InvalidWallpaperDocument, malformed.save_error.?);
}
