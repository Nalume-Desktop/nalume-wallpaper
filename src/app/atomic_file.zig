//! Shared atomic file replacement and optimistic-lock helpers for JSON preferences.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub var temp_sequence: std.atomic.Value(u64) = .init(0);

pub const WriteError = error{
    FileConflict,
    TemporaryCollision,
    InvalidPath,
};

pub fn checkSourceHash(gpa: Allocator, io: std.Io, destination: []const u8, max_file_size: usize, expected: ?u64) !void {
    const current = std.Io.Dir.cwd().readFileAlloc(io, destination, gpa, .limited(max_file_size)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (current) |data| gpa.free(data);
    const hash: ?u64 = if (current) |data| std.hash.Wyhash.hash(0, data) else null;
    if (hash != expected) return error.FileConflict;
}

const HashCheck = struct {
    max_file_size: usize,
    expected_hash: ?u64,
};

fn replaceAtomic(gpa: Allocator, io: std.Io, destination: []const u8, bytes: []const u8, check: ?HashCheck) !void {
    for (0..16) |_| {
        const seq = temp_sequence.fetchAdd(1, .monotonic);
        const temporary = try std.fmt.allocPrint(gpa, "{s}.tmp-{d}-{d}", .{ destination, std.os.linux.getpid(), seq });
        defer gpa.free(temporary);
        var file = std.Io.Dir.cwd().createFile(io, temporary, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        var open = true;
        defer if (open) file.close(io);
        defer std.Io.Dir.cwd().deleteFile(io, temporary) catch {};
        try file.writeStreamingAll(io, bytes);
        try file.sync(io);
        file.close(io);
        open = false;
        if (check) |c| try checkSourceHash(gpa, io, destination, c.max_file_size, c.expected_hash);
        try std.Io.Dir.rename(.cwd(), temporary, .cwd(), destination, io);
        return;
    }
    return error.TemporaryCollision;
}

/// Atomically replaces `destination` with `bytes` using an exclusive sibling temp file + fsync + rename.
pub fn writeAtomic(gpa: Allocator, io: std.Io, destination: []const u8, bytes: []const u8) !void {
    const parent = std.fs.path.dirname(destination) orelse return error.InvalidPath;
    try std.Io.Dir.cwd().createDirPath(io, parent);
    try replaceAtomic(gpa, io, destination, bytes, null);
}

/// Acquires a sibling advisory lock, verifies `expected_hash`, writes/syncs a private temp file,
/// re-checks `expected_hash`, and atomically renames over `destination`.
pub fn writeAtomicChecked(
    gpa: Allocator,
    io: std.Io,
    destination: []const u8,
    bytes: []const u8,
    max_file_size: usize,
    expected_hash: ?u64,
) !void {
    const parent = std.fs.path.dirname(destination) orelse return error.InvalidPath;
    try std.Io.Dir.cwd().createDirPath(io, parent);
    const lock_path = try std.fmt.allocPrint(gpa, "{s}.lock", .{destination});
    defer gpa.free(lock_path);
    const lock_file = try std.Io.Dir.cwd().createFile(io, lock_path, .{ .truncate = false, .permissions = .fromMode(0o600) });
    defer lock_file.close(io);
    try lock_file.lock(io, .exclusive);
    defer lock_file.unlock(io);

    try checkSourceHash(gpa, io, destination, max_file_size, expected_hash);
    try replaceAtomic(gpa, io, destination, bytes, .{ .max_file_size = max_file_size, .expected_hash = expected_hash });
}
