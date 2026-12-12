const std = @import("std");
const Components = @import("nalume_ui").components;

/// Remember a dismissed error without borrowing a controller's message buffer.
/// A cleared or changed error can be shown again.
pub const State = struct {
    dismissed: ?u64 = null,

    pub fn pending(self: *State, message: ?[]const u8) ?[]const u8 {
        if (message) |text| {
            if (self.dismissed != key(text)) {
                self.dismissed = null;
                return text;
            }
        } else self.dismissed = null;
        return null;
    }

    pub fn dismiss(self: *State, message: []const u8) void {
        self.dismissed = key(message);
    }

    pub fn render(self: *State, src: std.builtin.SourceLocation, title: []const u8, message: ?[]const u8, tag: ?[]const u8) bool {
        const text = self.pending(message) orelse return false;
        if (show(src, title, text, tag)) self.dismiss(text);
        return true;
    }

    fn key(message: []const u8) u64 {
        return std.hash.Wyhash.hash(0, message);
    }
};

pub fn show(src: std.builtin.SourceLocation, title: []const u8, message: []const u8, tag: ?[]const u8) bool {
    return Components.messageDialog(src, .{
        .title = title,
        .message = message,
        .kind = .failure,
        .actions = &.{.{ .label = "确定", .tone = .primary }},
        .tag = tag,
    }) != .pending;
}
