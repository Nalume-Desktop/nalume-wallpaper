//! Generic std.Io-backed single-slot background configuration store.
//! Replaces duplicated mutex/condition/thread persistence workers across settings,
//! bar components, desktop layout, and wallpaper configurations.
//!
//! Runs via `io.concurrent` (no raw std.Thread.spawn) and wakes the GUI event loop
//! immediately via Waker upon completion so no 10ms polling is required.
const std = @import("std");
const Waker = @import("waker.zig").Waker;
const Allocator = std.mem.Allocator;

/// `Config` is a value-owned snapshot type.
/// `Ops` must provide:
/// - `pub fn defaultValue() Config`
/// - `pub fn save(gpa: Allocator, io: std.Io, path: ?[]const u8, value: Config) anyerror!Config`
/// Optionally, `Ops` may provide:
/// - `pub fn load(gpa: Allocator, io: std.Io, path: ?[]const u8) anyerror!Config`
pub fn AsyncConfigStore(comptime Config: type, comptime Ops: type) type {
    const supports_reload = @hasDecl(Ops, "load");

    return struct {
        pub const Completion = struct {
            settings: Config,
            save_error: ?anyerror = null,
            reloaded: bool = false,
        };

        pub const Saver = struct {
            context: ?*anyopaque = null,
            saveFn: *const fn (?*anyopaque, Allocator, std.Io, ?[]const u8, Config) anyerror!Config = defaultSave,

            fn defaultSave(_: ?*anyopaque, a: Allocator, io: std.Io, path: ?[]const u8, value: Config) anyerror!Config {
                return Ops.save(a, io, path, value);
            }
        };

        pub const Worker = struct {
            gpa: Allocator,
            io: std.Io,
            path: ?[]u8,
            saver: Saver,
            waker: Waker = .noop,
            task: ?std.Io.Future(void) = null,
            mutex: std.Io.Mutex = .init,
            wake: std.Io.Condition = .init,
            stopping: bool = false,
            outstanding: bool = false,
            pending: ?Config = null,
            reload_pending: bool = false,
            completion: ?Completion = null,

            pub fn create(gpa: Allocator, io: std.Io, path: ?[]const u8) !*Worker {
                return createWithOptions(gpa, io, path, .{}, .noop);
            }

            pub fn createWithWaker(gpa: Allocator, io: std.Io, path: ?[]const u8, waker: Waker) !*Worker {
                return createWithOptions(gpa, io, path, .{}, waker);
            }

            pub fn createWithSaver(gpa: Allocator, io: std.Io, path: ?[]const u8, saver: Saver) !*Worker {
                return createWithOptions(gpa, io, path, saver, .noop);
            }

            pub fn createWithOptions(gpa: Allocator, io: std.Io, path: ?[]const u8, saver: Saver, waker: Waker) !*Worker {
                const self = try gpa.create(Worker);
                errdefer gpa.destroy(self);
                const owned_path = if (path) |p| try gpa.dupe(u8, p) else null;
                errdefer if (owned_path) |p| gpa.free(p);
                self.* = .{ .gpa = gpa, .io = io, .path = owned_path, .saver = saver, .waker = waker };
                self.task = try io.concurrent(workerMain, .{self});
                return self;
            }

            pub fn setWaker(self: *Worker, waker: Waker) void {
                self.mutex.lockUncancelable(self.io);
                self.waker = waker;
                self.mutex.unlock(self.io);
            }

            /// A completion holds the slot until consumed, including failed saves.
            pub fn submit(self: *Worker, settings: Config) error{Busy}!void {
                if (!self.mutex.tryLock()) return error.Busy;
                defer self.mutex.unlock(self.io);
                if (self.outstanding or self.stopping) return error.Busy;
                self.outstanding = true;
                self.pending = settings;
                self.wake.signal(self.io);
            }

            pub fn submitReload(self: *Worker) error{Busy}!void {
                comptime if (!supports_reload) @compileError("This store does not support reload");
                if (!self.mutex.tryLock()) return error.Busy;
                defer self.mutex.unlock(self.io);
                if (self.outstanding or self.stopping) return error.Busy;
                self.outstanding = true;
                self.reload_pending = true;
                self.wake.signal(self.io);
            }

            pub fn busy(self: *Worker) bool {
                if (!self.mutex.tryLock()) return true;
                defer self.mutex.unlock(self.io);
                return self.outstanding;
            }

            /// Returns exactly once per accepted snapshot; no allocation or waiting.
            pub fn takeCompletion(self: *Worker) ?Completion {
                if (!self.mutex.tryLock()) return null;
                defer self.mutex.unlock(self.io);
                const result = self.completion orelse return null;
                self.completion = null;
                self.outstanding = false;
                return result;
            }

            /// Finishes accepted pending/running work, joins the concurrent task, frees resources,
            /// and returns any unconsumed completion so shutdown errors are never silently lost.
            pub fn destroy(self: *Worker) ?Completion {
                self.mutex.lockUncancelable(self.io);
                self.stopping = true;
                self.wake.signal(self.io);
                self.mutex.unlock(self.io);
                if (self.task) |*task| task.await(self.io);
                const result = self.completion;
                const gpa = self.gpa;
                if (self.path) |path| gpa.free(path);
                gpa.destroy(self);
                return result;
            }

            fn workerMain(self: *Worker) void {
                // Persistence transactions must complete accepted work even during shutdown.
                const old_protect = self.io.swapCancelProtection(.blocked);
                defer _ = self.io.swapCancelProtection(old_protect);

                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                while (true) {
                    while (self.pending == null and !self.reload_pending and !self.stopping)
                        self.wake.waitUncancelable(self.io, &self.mutex);
                    // Accepted pending work wins over stopping.
                    const reload = self.reload_pending;
                    if (self.pending == null and !reload) return;
                    const settings = self.pending orelse Ops.defaultValue();
                    self.pending = null;
                    self.reload_pending = false;
                    const waker = self.waker;
                    self.mutex.unlock(self.io);

                    var result: Completion = .{ .settings = settings, .reloaded = reload };
                    result.settings = blk: {
                        if (comptime supports_reload) {
                            if (reload) break :blk Ops.load(std.heap.smp_allocator, self.io, self.path) catch |err| {
                                result.save_error = err;
                                break :blk settings;
                            };
                        }
                        break :blk self.saver.saveFn(self.saver.context, std.heap.smp_allocator, self.io, self.path, settings) catch |err| {
                            result.save_error = err;
                            break :blk settings;
                        };
                    };

                    self.mutex.lockUncancelable(self.io);
                    std.debug.assert(self.completion == null);
                    self.completion = result;
                    const active_waker = if (self.waker.fd != null) self.waker else waker;
                    self.mutex.unlock(self.io);
                    active_waker.wake();
                    self.mutex.lockUncancelable(self.io);
                }
            }
        };

        pub const TestHelper = struct {
            const wait_budget_ns = 30 * std.time.ns_per_s;

            pub const HeldSaver = struct {
                mutex: std.Io.Mutex = .init,
                condition: std.Io.Condition = .init,
                entered: bool = false,
                released: bool = false,
                saved: ?Config = null,
                failure: ?anyerror = null,
                expected_path: ?[]const u8 = null,
                transform: ?*const fn (Allocator, Config) anyerror!Config = null,

                pub fn hook(self: *HeldSaver) Saver {
                    return .{ .context = self, .saveFn = save };
                }

                fn save(context: ?*anyopaque, a: Allocator, io: std.Io, path: ?[]const u8, settings: Config) anyerror!Config {
                    const self: *HeldSaver = @ptrCast(@alignCast(context.?));
                    self.mutex.lockUncancelable(io);
                    defer self.mutex.unlock(io);
                    self.entered = true;
                    self.condition.broadcast(io);
                    while (!self.released) self.condition.waitUncancelable(io, &self.mutex);
                    if (self.expected_path) |expected| try std.testing.expectEqualStrings(expected, path.?);
                    self.saved = settings;
                    if (self.failure) |err| return err;
                    return if (self.transform) |f| try f(a, settings) else settings;
                }

                pub fn waitEntered(self: *HeldSaver, io: std.Io) void {
                    self.mutex.lockUncancelable(io);
                    defer self.mutex.unlock(io);
                    while (!self.entered) self.condition.waitUncancelable(io, &self.mutex);
                }

                pub fn release(self: *HeldSaver, io: std.Io) void {
                    self.mutex.lockUncancelable(io);
                    defer self.mutex.unlock(io);
                    self.released = true;
                    self.condition.broadcast(io);
                }
            };

            pub fn submitEventually(worker: *Worker, settings: Config) !void {
                const deadline = std.Io.Clock.boot.now(worker.io).nanoseconds + wait_budget_ns;
                while (true) {
                    worker.submit(settings) catch {
                        if (std.Io.Clock.boot.now(worker.io).nanoseconds >= deadline) return error.TestSubmitTimeout;
                        try std.Io.sleep(worker.io, .fromMilliseconds(1), .awake);
                        continue;
                    };
                    return;
                }
            }

            pub fn reloadEventually(worker: *Worker) !void {
                const deadline = std.Io.Clock.boot.now(worker.io).nanoseconds + wait_budget_ns;
                while (true) {
                    worker.submitReload() catch {
                        if (std.Io.Clock.boot.now(worker.io).nanoseconds >= deadline) return error.TestSubmitTimeout;
                        try std.Io.sleep(worker.io, .fromMilliseconds(1), .awake);
                        continue;
                    };
                    return;
                }
            }

            pub fn completionEventually(worker: *Worker) !Completion {
                const deadline = std.Io.Clock.boot.now(worker.io).nanoseconds + wait_budget_ns;
                while (true) {
                    if (worker.takeCompletion()) |value| return value;
                    if (std.Io.Clock.boot.now(worker.io).nanoseconds >= deadline) return error.TestCompletionTimeout;
                    try std.Io.sleep(worker.io, .fromMilliseconds(1), .awake);
                }
            }
        };
    };
}
