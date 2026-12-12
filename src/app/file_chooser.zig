//! Asynchronous XDG FileChooser portal over libdbus.BusRuntime (std.Io).
//! Runs via io.concurrent (no std.Thread.spawn, no clock_gettime, no 20ms poll),
//! receives portal responses via SignalStream, wakes the GUI via Waker, and
//! interrupts immediately on cancel() or destroy() with a bounded 250ms Close.
const std = @import("std");
const dbus = @import("libdbus");
const Text = @import("file_operations").Text;
const Waker = @import("waker.zig").Waker;

pub const Kind = enum { image, folder };
pub const Options = struct {
    kind: Kind,
    title: []const u8,
    parent_window: []const u8 = "",
    current_folder: ?[]const u8 = null,
};
pub const Result = struct { id: u64, path: ?Text = null, err: ?anyerror = null };

const Snapshot = struct {
    kind: Kind,
    title: Text,
    parent: Text,
    folder: ?Text,

    fn init(options: Options) !Snapshot {
        const folder = if (options.current_folder) |value| try Text.init(value) else null;
        if (folder) |value| if (value.len == 0 or value.bytes[0] != '/') return error.InvalidPath;
        return .{ .kind = options.kind, .title = try Text.init(options.title), .parent = try Text.init(options.parent_window), .folder = folder };
    }
};

pub fn create(allocator: std.mem.Allocator, io: std.Io) !*Worker {
    return createWithWaker(allocator, io, .noop);
}

pub fn createWithWaker(allocator: std.mem.Allocator, io: std.Io, waker: Waker) !*Worker {
    const self = try allocator.create(Worker);
    errdefer allocator.destroy(self);
    self.* = .{ .allocator = allocator, .io = io, .waker = waker };
    self.task = try io.concurrent(Worker.main, .{self});
    return self;
}

pub const Worker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    waker: Waker = .noop,
    task: ?std.Io.Future(void) = null,
    mutex: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
    cancel_cond: std.Io.Condition = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    active_id: std.atomic.Value(u64) = .init(0),
    cancelled_id: std.atomic.Value(u64) = .init(0),
    next_id: u64 = 1,
    queued: ?Snapshot = null,
    result: ?Result = null,

    pub fn setWaker(self: *Worker, waker: Waker) void {
        self.mutex.lockUncancelable(self.io);
        self.waker = waker;
        self.mutex.unlock(self.io);
    }

    /// Copies every string. Busy on contention, an active request or unread result.
    /// No D-Bus, allocation, filesystem access or mutex wait on the submitting thread.
    pub fn submit(self: *Worker, options: Options) !u64 {
        if (!self.mutex.tryLock()) return error.Busy;
        defer self.mutex.unlock(self.io);
        if (self.stopping.load(.acquire)) return error.Stopped;
        if (self.active_id.load(.acquire) != 0) return error.Busy;
        if (self.next_id == 0) return error.IdExhausted;
        const snapshot = try Snapshot.init(options);
        const id = self.next_id;
        self.next_id +%= 1;
        self.active_id.store(id, .release);
        self.queued = snapshot;
        self.wake.signal(self.io);
        return id;
    }

    /// Abandon the owner's request. A late or unread completion releases the
    /// slot without requiring a controller to keep polling a discarded ID.
    pub fn cancel(self: *Worker, id: u64) void {
        if (id == 0) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.active_id.load(.monotonic) != id) return;
        if (self.queued != null or self.result != null) {
            self.queued = null;
            self.releaseResultSlot();
        } else {
            self.cancelled_id.store(id, .release);
            self.cancel_cond.broadcast(self.io);
        }
    }

    /// Only the owner can consume a completed request.
    pub fn takeResultFor(self: *Worker, id: u64) ?Result {
        if (!self.mutex.tryLock()) return null;
        defer self.mutex.unlock(self.io);
        const result = self.result orelse return null;
        if (result.id != id) return null;
        self.releaseResultSlot();
        return result;
    }

    fn releaseResultSlot(self: *Worker) void {
        self.result = null;
        self.active_id.store(0, .release);
    }

    fn finishLocked(self: *Worker, result: Result) void {
        std.debug.assert(self.active_id.load(.monotonic) == result.id);
        if (self.isCancelled(result.id)) {
            self.releaseResultSlot();
        } else {
            self.result = result;
        }
    }

    /// Includes an unread completion. Does not acquire a mutex or wait.
    pub fn pending(self: *Worker) bool {
        return self.active_id.load(.acquire) != 0;
    }

    /// Cancels active work, attempts Request.Close, awaits the task, and discards unread result.
    /// No remote acknowledgement is required to terminate the worker.
    pub fn destroy(self: *Worker) void {
        self.stopping.store(true, .release);
        self.mutex.lockUncancelable(self.io);
        self.wake.signal(self.io);
        self.cancel_cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        if (self.task) |*task| task.await(self.io);
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    fn isCancelled(self: *Worker, id: u64) bool {
        return self.stopping.load(.acquire) or self.cancelled_id.load(.acquire) == id;
    }

    fn waitCancel(self: *Worker, id: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.isCancelled(id)) {
            self.cancel_cond.wait(self.io, &self.mutex) catch return;
        }
    }

    fn main(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            while (self.queued == null and !self.stopping.load(.acquire))
                self.wake.waitUncancelable(self.io, &self.mutex);
            if (self.stopping.load(.acquire)) return;
            const snapshot = self.queued.?;
            const id = self.active_id.load(.acquire);
            self.queued = null;
            self.mutex.unlock(self.io);
            var result: Result = .{ .id = id };
            result.path = self.choose(id, snapshot) catch |err| blk: {
                if (err != error.Cancelled and err != error.Canceled) result.err = err;
                break :blk null;
            };
            self.mutex.lockUncancelable(self.io);
            self.finishLocked(result);
            const waker = self.waker;
            self.mutex.unlock(self.io);
            waker.wake();
            self.mutex.lockUncancelable(self.io);
        }
    }

    fn choose(self: *Worker, id: u64, options: Snapshot) !?Text {
        if (self.isCancelled(id)) return error.Cancelled;
        const Outcome = union(enum) {
            dialog: anyerror!?Text,
            canceled: void,
        };
        var select_buf: [2]Outcome = undefined;
        var sel: std.Io.Select(Outcome) = .init(self.io, &select_buf);
        defer sel.cancelDiscard();
        try sel.concurrent(.canceled, waitCancel, .{ self, id });
        try sel.concurrent(.dialog, runPortalDialog, .{ self.io, id, options });
        return switch (try sel.await()) {
            .dialog => |outcome| outcome,
            .canceled => error.Cancelled,
        };
    }
};

fn runPortalDialog(io: std.Io, id: u64, options: Snapshot) !?Text {
    var detail = try dbus.Error.init();
    defer detail.deinit();
    const bus = dbus.BusRuntime.connect(std.heap.smp_allocator, io, .session, &detail) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.Unavailable,
    };
    defer bus.deinit();

    const unique = bus.uniqueName() orelse return error.Unavailable;
    const namespace = try requestNamespace(unique);
    var token_buffer: [64]u8 = undefined;
    const token = try std.fmt.bufPrintSentinel(&token_buffer, "zushell_{d}", .{id}, 0);
    var handle_buffer: [4096]u8 = undefined;
    const predicted_slice = try std.fmt.bufPrintSentinel(&handle_buffer, "{s}/{s}", .{ namespace.slice(), token }, 0);
    const predicted = try Text.init(predicted_slice);

    const stream = bus.subscribe(.{
        .sender = .{ .name = destination },
        .interface = "org.freedesktop.portal.Request",
        .member = "Response",
        .path_namespace = ztext(&namespace),
    }, .{ .timeout = .{ .milliseconds = call_timeout_ms } }) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        error.Disconnected => return error.Disconnected,
        else => return error.Unavailable,
    };
    defer stream.deinit();

    var sent = false;
    var finished = false;
    var actual_handle: ?Text = null;
    defer if (sent and !finished) closePortalHandle(io, bus, actual_handle orelse predicted);

    var open = try dbus.Message.methodCall(.{
        .destination = destination,
        .path = portal_path,
        .interface = "org.freedesktop.portal.FileChooser",
        .member = "OpenFile",
    });
    defer open.deinit();
    try appendOpenFile(&open, options, token);

    sent = true;
    var reply = bus.call(&open, .{ .timeout = .{ .milliseconds = call_timeout_ms } }) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        error.Disconnected => return error.Disconnected,
        else => return error.PortalFailed,
    };
    defer reply.deinit();

    if (errorFromReply(&reply)) |err| return err;
    if (!std.mem.eql(u8, reply.signature().bytes, "o")) return error.InvalidSignature;
    var body = reply.iter();
    const handle_str = (try body.read(dbus.ObjectPath)).bytes;
    try body.expectEnd();
    if (!validHandle(namespace.slice(), handle_str)) return error.InvalidPortalHandle;
    actual_handle = try Text.init(handle_str);

    // Wait on SignalStream for the matching Response signal (also picks up any
    // early Response buffered before OpenFile returned).
    while (true) {
        var msg = stream.next(io) catch |err| switch (err) {
            error.Canceled => return err,
            error.Closed => return error.Disconnected,
        };
        defer msg.deinit();
        const path = msg.path() orelse continue;
        if (!validHandle(namespace.slice(), path)) continue;
        if (!std.mem.eql(u8, actual_handle.?.slice(), path)) continue;
        const decoded = try readResponse(&msg, id);
        finished = true;
        if (decoded.err) |err| return err;
        return decoded.path;
    }
}

fn closePortalHandle(io: std.Io, bus: anytype, handle: Text) void {
    // Protect the bounded 250ms Request.Close from the parent task's cancellation.
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    var message = dbus.Message.methodCall(.{
        .destination = destination,
        .path = ztext(&handle),
        .interface = "org.freedesktop.portal.Request",
        .member = "Close",
        .auto_start = false,
    }) catch return;
    defer message.deinit();
    var reply = bus.call(&message, .{ .timeout = .{ .milliseconds = 250 } }) catch return;
    reply.deinit();
}

const destination = "org.freedesktop.portal.Desktop";
const portal_path = "/org/freedesktop/portal/desktop";
const request_root = portal_path ++ "/request/";
const call_timeout_ms = 5_000;

fn errorFromReply(message: *const dbus.Message) ?anyerror {
    const name = message.errorName() orelse return null;
    if (std.mem.endsWith(u8, name, ".ServiceUnknown") or std.mem.endsWith(u8, name, ".NameHasNoOwner")) return error.Unavailable;
    if (std.mem.endsWith(u8, name, ".UnknownMethod") or std.mem.endsWith(u8, name, ".UnknownInterface") or std.mem.endsWith(u8, name, ".NotSupported")) return error.FileChooserUnavailable;
    if (std.mem.endsWith(u8, name, ".NoReply") or std.mem.endsWith(u8, name, ".Timeout")) return error.TimedOut;
    if (std.mem.endsWith(u8, name, ".AccessDenied")) return error.AccessDenied;
    return error.PortalFailed;
}

fn validHandle(namespace: []const u8, handle: []const u8) bool {
    return std.mem.startsWith(u8, handle, namespace) and handle.len > namespace.len + 1 and handle[namespace.len] == '/';
}

fn requestNamespace(unique: []const u8) !Text {
    if (unique.len < 2 or unique[0] != ':') return error.InvalidBusName;
    var result = try Text.init(request_root);
    for (unique[1..]) |byte| {
        if (result.len >= result.bytes.len - 1) return error.PathTooLong;
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_') return error.InvalidBusName;
        result.bytes[result.len] = if (byte == '.') '_' else byte;
        result.len += 1;
    }
    result.bytes[result.len] = 0;
    return result;
}

fn ztext(text: *const Text) [:0]const u8 {
    return text.bytes[0..text.len :0];
}

fn writeOption(writer: *dbus.Writer, key: [:0]const u8, signature: [:0]const u8, value: anytype) !void {
    var entry: dbus.Writer = undefined;
    try writer.open(.dict_entry, null, &entry);
    defer entry.deinit();
    try entry.write(dbus.String{ .bytes = key });
    var variant: dbus.Writer = undefined;
    try entry.open(.variant, signature, &variant);
    defer variant.deinit();
    try variant.write(value);
    try variant.close();
    try entry.close();
}

fn appendOpenFile(message: *dbus.Message, options: Snapshot, token: [:0]const u8) !void {
    var writer = message.writer();
    defer writer.deinit();
    try writer.write(dbus.String{ .bytes = ztext(&options.parent) });
    try writer.write(dbus.String{ .bytes = ztext(&options.title) });
    var array: dbus.Writer = undefined;
    try writer.open(.array, "{sv}", &array);
    defer array.deinit();
    try writeOption(&array, "handle_token", "s", dbus.String{ .bytes = token });
    try writeOption(&array, "multiple", "b", false);
    try writeOption(&array, "directory", "b", options.kind == .folder);
    if (options.folder) |folder| {
        var entry: dbus.Writer = undefined;
        try array.open(.dict_entry, null, &entry);
        defer entry.deinit();
        try entry.write(dbus.String{ .bytes = "current_folder" });
        var variant: dbus.Writer = undefined;
        try entry.open(.variant, "ay", &variant);
        defer variant.deinit();
        var bytes: dbus.Writer = undefined;
        try variant.open(.array, "y", &bytes);
        defer bytes.deinit();
        // Portal requires a NUL-terminated native path byte array.
        for (folder.bytes[0 .. folder.len + 1]) |byte| try bytes.write(byte);
        try bytes.close();
        try variant.close();
        try entry.close();
    }
    if (options.kind == .image) {
        var entry: dbus.Writer = undefined;
        try array.open(.dict_entry, null, &entry);
        defer entry.deinit();
        try entry.write(dbus.String{ .bytes = "filters" });
        var variant: dbus.Writer = undefined;
        try entry.open(.variant, "a(sa(us))", &variant);
        defer variant.deinit();
        var filters: dbus.Writer = undefined;
        try variant.open(.array, "(sa(us))", &filters);
        defer filters.deinit();
        var filter: dbus.Writer = undefined;
        try filters.open(.structure, null, &filter);
        defer filter.deinit();
        try filter.write(dbus.String{ .bytes = "Images" });
        var patterns: dbus.Writer = undefined;
        try filter.open(.array, "(us)", &patterns);
        defer patterns.deinit();
        var pattern: dbus.Writer = undefined;
        try patterns.open(.structure, null, &pattern);
        defer pattern.deinit();
        try pattern.write(@as(u32, 1));
        try pattern.write(dbus.String{ .bytes = "image/*" });
        try pattern.close();
        try patterns.close();
        try filter.close();
        try filters.close();
        try variant.close();
        try entry.close();
    }
    try array.close();
    try writer.finish();
}

fn readResponse(message: *const dbus.Message, id: u64) !Result {
    if (!std.mem.eql(u8, message.signature().bytes, "ua{sv}")) return error.InvalidSignature;
    var body = message.iter();
    const code = try body.read(u32);
    switch (code) {
        1 => return .{ .id = id },
        0 => {},
        2 => return error.PortalFailed,
        else => return error.InvalidResponse,
    }
    var array = try body.enter(.array);
    var path: ?Text = null;
    while (array.peek() != null) {
        var entry = try array.enter(.dict_entry);
        const key = (try entry.read(dbus.String)).bytes;
        if (std.mem.eql(u8, key, "uris")) {
            if (path != null) return error.InvalidResponse;
            var variant = try entry.enter(.variant);
            var uris = try variant.enter(.array);
            path = try decodeUri((try uris.read(dbus.String)).bytes);
            // multiple=false: reject unexpected extra selections.
            if (uris.peek() != null) return error.InvalidResponse;
            try variant.expectEnd();
        } else {
            if (entry.peek() != .variant) return error.InvalidResponse;
            try entry.skip();
        }
        try entry.expectEnd();
    }
    try body.expectEnd();
    return .{ .id = id, .path = path orelse return error.InvalidResponse };
}

/// Strict local absolute file:// URI decoder. Percent decoding precedes UTF-8
/// validation; '+' stays '+'. Query/fragment delimiters must be percent-encoded.
fn decodeUri(uri: []const u8) !Text {
    if (!std.ascii.startsWithIgnoreCase(uri, "file://")) return error.NonLocalUri;
    const rest = uri[7..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.InvalidUri;
    const authority = rest[0..slash];
    if (authority.len != 0 and !std.ascii.eqlIgnoreCase(authority, "localhost")) return error.NonLocalUri;
    const encoded = rest[slash..];
    // Maximum representable URI is three encoded bytes per output byte.
    if (encoded.len > 3 * 4095) return error.PathTooLong;
    var result: Text = .{};
    var index: usize = 0;
    while (index < encoded.len) {
        var byte = encoded[index];
        if (byte == '%') {
            if (encoded.len - index < 3) return error.InvalidUri;
            const high = std.fmt.charToDigit(encoded[index + 1], 16) catch return error.InvalidUri;
            const low = std.fmt.charToDigit(encoded[index + 2], 16) catch return error.InvalidUri;
            byte = high * 16 + low;
            index += 2;
        } else if (byte == '?' or byte == '#' or byte <= 0x20 or byte == 0x7f) return error.InvalidUri;
        if (byte == 0) return error.InvalidPath;
        if (result.len >= result.bytes.len - 1) return error.PathTooLong;
        result.bytes[result.len] = byte;
        result.len += 1;
        index += 1;
    }
    if (!std.unicode.utf8ValidateSlice(result.slice())) return error.InvalidUtf8;
    if (result.len == 0 or result.bytes[0] != '/' or (result.len > 1 and result.bytes[1] == '/')) return error.InvalidPath;
    result.bytes[result.len] = 0;
    return result;
}

test "chooser missing portal interface is distinct from a failed dialog" {
    const cases = [_]struct { name: [:0]const u8, err: anyerror }{
        .{ .name = "org.freedesktop.DBus.Error.UnknownMethod", .err = error.FileChooserUnavailable },
        .{ .name = "org.freedesktop.DBus.Error.UnknownInterface", .err = error.FileChooserUnavailable },
        .{ .name = "org.freedesktop.DBus.Error.NotSupported", .err = error.FileChooserUnavailable },
        .{ .name = "org.freedesktop.DBus.Error.ServiceUnknown", .err = error.Unavailable },
        .{ .name = "org.freedesktop.DBus.Error.NoReply", .err = error.TimedOut },
        .{ .name = "org.freedesktop.DBus.Error.AccessDenied", .err = error.AccessDenied },
        .{ .name = "org.freedesktop.portal.Error.Failed", .err = error.PortalFailed },
    };
    for (cases) |case| {
        var request = try dbus.Message.methodCall(.{ .path = "/test", .member = "Test" });
        defer request.deinit();
        dbus.c.dbus_message_set_serial(request.raw(), 1);
        var reply = try request.errorReply(case.name, null);
        defer reply.deinit();
        try std.testing.expectEqual(case.err, errorFromReply(&reply).?);
    }
    var signal = try dbus.Message.signal("/test", "org.test.Test", "Test");
    defer signal.deinit();
    try std.testing.expect(errorFromReply(&signal) == null);
}

test "chooser URI local paths, percent UTF-8 and literal plus" {
    const cases = [_]struct { uri: []const u8, path: []const u8 }{
        .{ .uri = "file:///", .path = "/" },
        .{ .uri = "file:///tmp/a+b%20c%23%3f%25", .path = "/tmp/a+b c#?%" },
        .{ .uri = "file://localhost/home/%E4%B8%AD%E6%96%87.png", .path = "/home/中文.png" },
        .{ .uri = "FILE://LOCALHOST/tmp/é", .path = "/tmp/é" },
        .{ .uri = "file:///tmp/%2520", .path = "/tmp/%20" },
    };
    for (cases) |case| {
        const text = try decodeUri(case.uri);
        try std.testing.expectEqualStrings(case.path, text.slice());
        try std.testing.expectEqual(@as(u8, 0), text.bytes[text.len]);
    }
}

test "chooser URI rejects remote, malformed, NUL, invalid UTF-8 and oversized paths" {
    for ([_][]const u8{ "https://localhost/a", "file://server/a", "file://user@localhost/a", "file://localhost:12/a", "file://%6cocalhost/a" }) |uri|
        try std.testing.expectError(error.NonLocalUri, decodeUri(uri));
    for ([_][]const u8{ "file://", "file://localhost", "file:///tmp/%", "file:///tmp/%0", "file:///tmp/%xx", "file:///tmp/a?b", "file:///tmp/a#b", "file:///a b" }) |uri|
        try std.testing.expectError(error.InvalidUri, decodeUri(uri));
    try std.testing.expectError(error.InvalidPath, decodeUri("file:///tmp/%00a"));
    try std.testing.expectError(error.InvalidPath, decodeUri("file:////server/a"));
    for ([_][]const u8{ "file:///%ff", "file:///%c0%80", "file:///%ed%a0%80", "file:///%e4%b8" }) |uri|
        try std.testing.expectError(error.InvalidUtf8, decodeUri(uri));
    const tail: [4094]u8 = @splat('a');
    const max_uri = "file:///" ++ tail;
    const max = try decodeUri(max_uri);
    try std.testing.expectEqual(@as(u16, 4095), max.len);
    try std.testing.expectError(error.PathTooLong, decodeUri(max_uri ++ "a"));
    const encoded_tail = comptime blk: {
        @setEvalBranchQuota(10_000);
        var bytes: [4094 * 3]u8 = undefined;
        for (0..4094) |i| @memcpy(bytes[i * 3 ..][0..3], "%61");
        break :blk bytes;
    };
    const encoded_max = "file:///" ++ encoded_tail;
    const decoded = try decodeUri(encoded_max);
    try std.testing.expectEqual(@as(u16, 4095), decoded.len);
    try std.testing.expectError(error.PathTooLong, decodeUri(encoded_max ++ "%61"));
}

test "chooser snapshots own all options and validate before accepting" {
    var title = [_]u8{ 'P', 'i', 'c', 'k' };
    var parent = [_]u8{ 'x', '1', '1', ':', '1' };
    var folder = [_]u8{ '/', 't', 'm', 'p' };
    const snapshot = try Snapshot.init(.{ .kind = .folder, .title = &title, .parent_window = &parent, .current_folder = &folder });
    @memset(&title, 'x');
    @memset(&parent, 'x');
    @memset(&folder, 'x');
    try std.testing.expectEqualStrings("Pick", snapshot.title.slice());
    try std.testing.expectEqualStrings("x11:1", snapshot.parent.slice());
    try std.testing.expectEqualStrings("/tmp", snapshot.folder.?.slice());
    try std.testing.expectError(error.InvalidPath, Snapshot.init(.{ .kind = .image, .title = "Pick", .current_folder = "relative" }));
    try std.testing.expectError(error.InvalidPath, Snapshot.init(.{ .kind = .image, .title = "bad\x00title" }));
}

test "chooser request handle namespace and boundary checking" {
    const namespace = try requestNamespace(":1.234");
    try std.testing.expectEqualStrings(request_root ++ "1_234", namespace.slice());
    try std.testing.expect(validHandle(namespace.slice(), request_root ++ "1_234/other_token"));
    try std.testing.expect(!validHandle(namespace.slice(), request_root ++ "1_2345/token"));
    try std.testing.expect(!validHandle(namespace.slice(), namespace.slice()));
    try std.testing.expectError(error.InvalidBusName, requestNamespace("bad"));
    try std.testing.expectError(error.InvalidBusName, requestNamespace(":evil'name"));
}

// Native messages exercise the actual wire codec without opening a connection.
fn responseFixture(code: u32, uris: ?[]const [:0]const u8) !dbus.Message {
    var message = try dbus.Message.signal("/test", "org.test.Test", "Response");
    errdefer message.deinit();
    var writer = message.writer();
    defer writer.deinit();
    try writer.write(code);
    var array: dbus.Writer = undefined;
    try writer.open(.array, "{sv}", &array);
    defer array.deinit();
    try writeOption(&array, "writable", "b", true);
    if (uris) |values| {
        var entry: dbus.Writer = undefined;
        try array.open(.dict_entry, null, &entry);
        defer entry.deinit();
        try entry.write(dbus.String{ .bytes = "uris" });
        var variant: dbus.Writer = undefined;
        try entry.open(.variant, "as", &variant);
        defer variant.deinit();
        var strings: dbus.Writer = undefined;
        try variant.open(.array, "s", &strings);
        defer strings.deinit();
        for (values) |value| try strings.write(dbus.String{ .bytes = value });
        try strings.close();
        try variant.close();
        try entry.close();
    }
    try array.close();
    try writer.finish();
    return message;
}

test "chooser OpenFile encodes folder image filters and terminated current_folder" {
    for ([_]Kind{ .folder, .image }) |kind| {
        var message = try dbus.Message.methodCall(.{ .path = portal_path, .member = "OpenFile" });
        defer message.deinit();
        try appendOpenFile(&message, try Snapshot.init(.{ .kind = kind, .title = "Pick", .parent_window = "wayland:exported", .current_folder = "/tmp/中文" }), "token_9");
        try std.testing.expectEqualStrings("ssa{sv}", message.signature().bytes);
        var body = message.iter();
        try std.testing.expectEqualStrings("wayland:exported", (try body.read(dbus.String)).bytes);
        try std.testing.expectEqualStrings("Pick", (try body.read(dbus.String)).bytes);
        var options = try body.enter(.array);
        var has_directory = false;
        var has_filter = false;
        var has_folder = false;
        while (options.peek() != null) {
            var entry = try options.enter(.dict_entry);
            const key = (try entry.read(dbus.String)).bytes;
            var variant = try entry.enter(.variant);
            if (std.mem.eql(u8, key, "handle_token")) {
                try std.testing.expectEqualStrings("token_9", (try variant.read(dbus.String)).bytes);
            } else if (std.mem.eql(u8, key, "directory") or std.mem.eql(u8, key, "multiple")) {
                try std.testing.expectEqual(std.mem.eql(u8, key, "directory") and kind == .folder, try variant.read(bool));
                has_directory = has_directory or std.mem.eql(u8, key, "directory");
            } else if (std.mem.eql(u8, key, "current_folder")) {
                try std.testing.expectEqualStrings("/tmp/中文\x00", try variant.readBytes());
                has_folder = true;
            } else if (std.mem.eql(u8, key, "filters")) {
                var filters = try variant.enter(.array);
                var filter = try filters.enter(.structure);
                try std.testing.expectEqualStrings("Images", (try filter.read(dbus.String)).bytes);
                var patterns = try filter.enter(.array);
                var pattern = try patterns.enter(.structure);
                try std.testing.expectEqual(@as(u32, 1), try pattern.read(u32));
                try std.testing.expectEqualStrings("image/*", (try pattern.read(dbus.String)).bytes);
                try pattern.expectEnd();
                try patterns.expectEnd();
                try filter.expectEnd();
                try filters.expectEnd();
                has_filter = true;
            } else return error.UnexpectedOption;
            try variant.expectEnd();
            try entry.expectEnd();
        }
        try body.expectEnd();
        try std.testing.expect(has_directory and has_folder);
        try std.testing.expectEqual(kind == .image, has_filter);
    }
}

test "chooser Response decodes one URI and skips unknown variants" {
    var wire = try responseFixture(0, &.{"file://localhost/tmp/%E4%B8%AD.png"});
    defer wire.deinit();
    const result = try readResponse(&wire, 99);
    try std.testing.expectEqual(@as(u64, 99), result.id);
    try std.testing.expectEqualStrings("/tmp/中.png", result.path.?.slice());
    try std.testing.expect(result.err == null);
}

test "chooser Response cancellation failure and malformed success are distinct" {
    for ([_]u32{ 1, 2, 9 }) |code| {
        var wire = try responseFixture(code, null);
        defer wire.deinit();
        if (code == 1) {
            const result = try readResponse(&wire, 1);
            try std.testing.expect(result.path == null and result.err == null);
        } else try std.testing.expectError(if (code == 2) error.PortalFailed else error.InvalidResponse, readResponse(&wire, 1));
    }
    for ([_][]const [:0]const u8{ &.{}, &.{ "file:///one", "file:///two" }, &.{"file://remote/one"} }) |uris| {
        var wire = try responseFixture(0, uris);
        defer wire.deinit();
        if (readResponse(&wire, 1)) |_| return error.AcceptedMalformedSelection else |_| {}
    }
    var missing = try responseFixture(0, null);
    defer missing.deinit();
    try std.testing.expectError(error.InvalidResponse, readResponse(&missing, 1));
    var wrong = try dbus.Message.signal("/test", "org.test.Test", "Response");
    defer wrong.deinit();
    try std.testing.expectError(error.InvalidSignature, readResponse(&wrong, 1));
}

test "chooser releases cancelled queued, running and unread requests" {
    const t = std.testing;
    // Drive all three orderings without starting a real portal dialog.
    var worker: Worker = .{ .allocator = t.allocator, .io = t.io };
    const options: Options = .{ .kind = .folder, .title = "Pick" };
    const queued = try worker.submit(options);
    try t.expect(worker.pending());
    try t.expectError(error.Busy, worker.submit(options));
    worker.cancel(queued + 1);
    try t.expect(worker.pending());
    worker.cancel(queued);
    try t.expect(!worker.pending());
    try t.expect(worker.queued == null);

    const running = try worker.submit(options);
    worker.queued = null;
    worker.cancel(running);
    try t.expect(worker.pending());
    worker.finishLocked(.{ .id = running, .path = try Text.init("/late") });
    try t.expect(!worker.pending());
    try t.expect(worker.takeResultFor(running) == null);

    const unread = try worker.submit(options);
    worker.queued = null;
    worker.finishLocked(.{ .id = unread, .path = try Text.init("/unread") });
    try t.expect(worker.takeResultFor(running) == null);
    worker.cancel(unread);
    try t.expect(!worker.pending());
    try t.expect(worker.takeResultFor(unread) == null);

    const finished = try worker.submit(options);
    worker.queued = null;
    worker.finishLocked(.{ .id = finished, .path = try Text.init("/owned") });
    worker.mutex.lockUncancelable(worker.io);
    try t.expect(worker.takeResultFor(finished) == null);
    try t.expectError(error.Busy, worker.submit(options));
    worker.mutex.unlock(worker.io);
    try t.expectEqual(finished, worker.takeResultFor(finished).?.id);
    try t.expect(!worker.pending());
    worker.stopping.store(true, .release);
    try t.expectError(error.Stopped, worker.submit(options));
    const idle = try create(t.allocator, t.io);
    idle.destroy();
}

const TestCloseBus = struct {
    handle: ?Text = null,
    fn call(self: *TestCloseBus, message: *const dbus.Message, options: dbus.Connection.CallOptions) !dbus.Message {
        try std.testing.expectEqual(@as(u31, 250), options.timeout.milliseconds);
        try std.testing.expect(!message.autoStart());
        try std.testing.expectEqualStrings(destination, message.destination().?);
        try std.testing.expectEqualStrings("org.freedesktop.portal.Request", message.interface().?);
        try std.testing.expectEqualStrings("Close", message.member().?);
        self.handle = try Text.init(message.path().?);
        return error.Disconnected;
    }
};

test "chooser Close targets the portal Request with auto_start=false and 250ms timeout" {
    const actual = try Text.init(request_root ++ "1_23/legacy");
    var mock: TestCloseBus = .{};
    closePortalHandle(std.testing.io, &mock, actual);
    try std.testing.expectEqualStrings(actual.slice(), mock.handle.?.slice());
}
