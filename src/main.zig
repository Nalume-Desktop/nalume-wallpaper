//! Dual-mode launcher for nalume-wallpaper:
//! Attaches to nalume-host (sharing EGLContext) if host.sock is present,
//! otherwise runs WallpaperModule standalone automatically.
const std = @import("std");
const utils = @import("views");
const nalume_ui = @import("nalume_ui");
const AppearanceBus = @import("appearance_bus");
const host_sdk = @import("nalume_host");
const Clock = @import("app/clock.zig");
const HostFonts = @import("host_fonts.zig");
const WallpaperModule = @import("wallpaper_module.zig").WallpaperModule;

const StandaloneCtx = struct {
    init: std.process.Init,
    open_settings: bool = false,
};

fn runStandalone(ctx: StandaloneCtx) !void {
    const gpa = ctx.init.gpa;
    const io = ctx.init.io;
    const env = ctx.init.environ_map;

    const config_root_path = try nalume_ui.config_paths.rootPath(gpa, env);
    defer if (config_root_path) |p| gpa.free(p);
    var config_root: ?std.Io.Dir = null;
    defer if (config_root) |*d| d.close(io);

    if (config_root_path) |path| {
        if (std.Io.Dir.cwd().createDirPathOpen(io, path, .{})) |dir| {
            config_root = dir;
            nalume_ui.theme_store.initialize(io, dir) catch {};
            if (nalume_ui.theme_store.load(gpa, io, dir)) |loaded| {
                var cat = loaded;
                defer cat.deinit();
                nalume_ui.theme.setAppearance(cat.appearance());
            } else |_| {}
        } else |_| {}
    }

    const app_dir = try nalume_ui.config_paths.appPath(gpa, env, "wallpaper");
    defer if (app_dir) |d| gpa.free(d);
    const fonts = try nalume_ui.fonts.Fonts.createInConfigDirectory(gpa, io, app_dir);
    defer fonts.destroy();

    var manager = try utils.Manager.connect(gpa, io, null);
    defer manager.deinit();
    manager.font_hooks = fonts.hooks();

    const module = try WallpaperModule.create(gpa, io, &manager, env);
    defer module.destroy();
    if (ctx.open_settings) module.clock_pending_open_settings = true;

    while (module.wallpaper_view != null) {
        if (fonts.poll()) HostFonts.publish(fonts);
        const now = Clock.nowMs(io);
        _ = module.poll(now);
        module.render();
        var timeout_ms: i32 = if (fonts.busy()) 16 else 50;
        const deadline = module.nextDeadlineMs();
        if (deadline != host_sdk.abi.no_deadline) {
            timeout_ms = @intCast(@min(deadline -| now, @as(u64, @intCast(timeout_ms))));
        }
        try manager.dispatchWithTimeout(timeout_ms);
        _ = manager.takeWake();
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var force_standalone = false;
    var open_settings = false;
    var socket_override: ?[]const u8 = null;
    var plugin_override: ?[]const u8 = null;

    var args_it = try init.minimal.args.iterateAllocator(gpa);
    defer args_it.deinit();
    _ = args_it.next();
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--standalone")) {
            force_standalone = true;
        } else if (std.mem.eql(u8, arg, "--settings")) {
            open_settings = true;
        } else if (std.mem.eql(u8, arg, "--socket")) {
            socket_override = args_it.next();
        } else if (std.mem.eql(u8, arg, "--plugin")) {
            plugin_override = args_it.next();
        }
    }

    const socket_path = if (socket_override) |s|
        try gpa.dupe(u8, s)
    else
        try host_sdk.ipc.defaultSocketPath(gpa, init.environ_map);
    defer gpa.free(socket_path);

    _ = try host_sdk.launcher.runDualMode(.{
        .socket_path = socket_path,
        .plugin_so_path = plugin_override orelse "libnalume_wallpaper.so",
        .args = if (open_settings) "--settings" else "",
        .force_standalone = force_standalone,
    }, StandaloneCtx{ .init = init, .open_settings = open_settings }, runStandalone);
}
