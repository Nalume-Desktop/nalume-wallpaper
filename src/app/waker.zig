//! Zero-dependency wakeup handle for interrupting the GUI Wayland event loop
//! from any std.Io background task without polling.
const std = @import("std");

pub const Waker = struct {
    fd: ?c_int = null,

    pub const noop: Waker = .{ .fd = null };

    pub fn fromFd(fd: c_int) Waker {
        return .{ .fd = fd };
    }

    pub fn wake(self: Waker) void {
        const fd = self.fd orelse return;
        const one: u64 = 1;
        while (true) {
            const rc = std.os.linux.write(fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => return,
                .INTR => continue,
                .AGAIN => return,
                else => return,
            }
        }
    }
};
