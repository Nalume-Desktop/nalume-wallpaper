//! Independent Wallpaper module: works both as a nalume-host plugin
//! (libnalume_wallpaper.so sharing one EGLContext) and in standalone mode.
//! Registers L1+L2 extensions into "bar.items" and "desk.context_menu" slots.
const std = @import("std");
const dvui = @import("dvui");
const utils = @import("views");
const nalume_ui = @import("nalume_ui");
const AppearanceBus = @import("appearance_bus");
const host_sdk = @import("nalume_host");
const abi = host_sdk.abi;
const Clock = @import("app/clock.zig");
const Waker = @import("app/waker.zig").Waker;
const FileChooser = @import("app/file_chooser.zig");
const WallpaperController = @import("app/wallpaper_controller.zig");
const WallpaperSettingsController = @import("app/wallpaper_settings_controller.zig");
const WallpaperUI = @import("ui/wallpaper_ui.zig");
const WallpaperView = @import("ui/wallpaper_view.zig");
const HostFonts = @import("host_fonts.zig");

fn defaultConfigPath(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    if (env.get("XDG_CONFIG_HOME")) |dir| {
        if (dir.len > 0) return try std.fs.path.join(gpa, &.{ dir, "zushell", "settings.json" });
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0) return try std.fs.path.join(gpa, &.{ home, ".config", "zushell", "settings.json" });
    }
    return null;
}

pub const WallpaperModule = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    manager: *utils.Manager,
    waker: Waker,
    theme_root: ?[]u8 = null,
    config_path: ?[]u8 = null,
    file_chooser: ?*FileChooser.Worker = null,
    controller: ?*WallpaperController = null,
    settings_controller: ?*WallpaperSettingsController = null,
    wallpaper_view: ?*utils.View = null,
    settings_view: ?*utils.View = null,
    painter: WallpaperView = .{},
    preview_painter: WallpaperView = .{},
    last_font_generation: u64 = 0,
    reduced_motion: bool = false,
    theme_config: nalume_ui.theme.Config = .{},
    seed_publish_group: std.Io.Group = .init,
    last_published_seed: ?u24 = null,
    clock_pending_open_settings: bool = false,
    pending_next: bool = false,
    pending_prev: bool = false,
    slots_registered: bool = false,
    embedded_settings_active: bool = false,

    pub fn create(
        gpa: std.mem.Allocator,
        io: std.Io,
        manager: *utils.Manager,
        env: *const std.process.Environ.Map,
    ) !*WallpaperModule {
        const self = try gpa.create(WallpaperModule);
        errdefer gpa.destroy(self);

        const waker = Waker.fromFd(manager.waker().fd);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .manager = manager,
            .waker = waker,
        };
        errdefer self.destroy();

        self.theme_root = try nalume_ui.config_paths.rootPath(gpa, env);
        self.config_path = try defaultConfigPath(gpa, env);

        self.file_chooser = try FileChooser.createWithWaker(gpa, io, waker);
        self.settings_controller = try WallpaperSettingsController.create(gpa, io, self.config_path, self.file_chooser.?);
        self.settings_controller.?.setWaker(waker);
        self.controller = try WallpaperController.create(gpa, io, self.settings_controller.?.startupConfig());
        self.controller.?.setWaker(waker);
        self.settings_controller.?.bindPlayback(self.controller.?);

        self.wallpaper_view = try self.createWallpaperView();
        self.registerSlots();
        return self;
    }

    pub fn destroy(self: *WallpaperModule) void {
        self.unregisterSlots();
        self.seed_publish_group.await(self.io) catch {};
        self.closeSettings();
        if (self.settings_controller) |c| c.destroy();
        self.settings_controller = null;
        if (self.wallpaper_view) |view| if (self.manager.hasView(view)) view.deinit();
        self.wallpaper_view = null;
        if (self.controller) |c| c.destroy();
        self.controller = null;
        if (self.file_chooser) |c| c.destroy();
        self.file_chooser = null;
        if (self.config_path) |p| self.gpa.free(p);
        self.config_path = null;
        if (self.theme_root) |p| self.gpa.free(p);
        self.theme_root = null;
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn createWallpaperView(self: *WallpaperModule) !*utils.View {
        const view = try self.manager.createLayer(.{
            .layer = .background,
            .namespace = "nalume-wallpaper",
            .width = 0,
            .height = 0,
            .anchor = .{ .top = true, .bottom = true, .left = true, .right = true },
            .exclusive_zone = -1,
            .keyboard_interactivity = .none,
            .input_transparent = true,
        });
        view.backend.background_color = .{ 0, 0, 0, 0 };
        view.frame_schedule.idle_redraw = false;
        view.frame_deadline_ns = 0;
        return view;
    }

    fn redrawView(self: *WallpaperModule, maybe_view: ?*utils.View) void {
        if (maybe_view) |view| if (self.manager.hasView(view)) {
            view.frame_deadline_ns = 0;
        };
    }

    fn registerSlots(self: *WallpaperModule) void {
        if (self.slots_registered) return;
        const bar_item: abi.SlotItem = .{
            .id = "wallpaper.switcher",
            .slot = "bar.items",
            .label = "壁纸",
            .icon = "image",
            .tooltip = "左键切换下一张壁纸，右键打开壁纸设置",
            .order = 50,
            .enabled = true,
            .user_data = self,
            .on_click = onBarItemClick,
            .open_popup = onOpenSettingsPopup,
        };
        const desk_next: abi.SlotItem = .{
            .id = "wallpaper.next",
            .slot = "desk.context_menu",
            .label = "下一张壁纸",
            .icon = "go-next",
            .tooltip = "切换到下一张壁纸",
            .order = 10,
            .enabled = true,
            .user_data = self,
            .on_click = onDeskNextClick,
        };
        const desk_settings: abi.SlotItem = .{
            .id = "wallpaper.settings",
            .slot = "desk.context_menu",
            .label = "壁纸设置",
            .icon = "preferences-desktop-wallpaper",
            .tooltip = "打开壁纸设置",
            .order = 20,
            .enabled = true,
            .user_data = self,
            .on_click = onDeskSettingsClick,
            .open_popup = onOpenSettingsPopup,
        };
        const settings_page: abi.SlotItem = .{
            .id = "wallpaper",
            .slot = "settings.pages",
            .label = "壁纸",
            .icon = "image",
            .tooltip = "配置桌面壁纸、轮播与切换动效",
            .order = 20,
            .enabled = true,
            .user_data = self,
            .on_click = onSettingsPageActivate,
            .render_inline = onSettingsPageRenderInline,
        };
        _ = abi.RuntimeC.nalume_runtime_slot_register(&bar_item);
        _ = abi.RuntimeC.nalume_runtime_slot_register(&desk_next);
        _ = abi.RuntimeC.nalume_runtime_slot_register(&desk_settings);
        _ = abi.RuntimeC.nalume_runtime_slot_register(&settings_page);
        self.slots_registered = true;
    }

    fn unregisterSlots(self: *WallpaperModule) void {
        if (!self.slots_registered) return;
        _ = abi.RuntimeC.nalume_runtime_slot_unregister("wallpaper.switcher");
        _ = abi.RuntimeC.nalume_runtime_slot_unregister("wallpaper.next");
        _ = abi.RuntimeC.nalume_runtime_slot_unregister("wallpaper.settings");
        _ = abi.RuntimeC.nalume_runtime_slot_unregister("wallpaper");
        self.slots_registered = false;
    }

    fn onBarItemClick(raw: ?*anyopaque, button: abi.SlotClickButton, anchor: abi.SlotAnchor) callconv(.c) void {
        _ = anchor;
        const self: *WallpaperModule = @ptrCast(@alignCast(raw orelse return));
        switch (button) {
            .left => self.pending_next = true,
            .right, .middle => self.clock_pending_open_settings = true,
        }
        self.waker.wake();
    }

    fn onDeskNextClick(raw: ?*anyopaque, button: abi.SlotClickButton, anchor: abi.SlotAnchor) callconv(.c) void {
        _ = button;
        _ = anchor;
        const self: *WallpaperModule = @ptrCast(@alignCast(raw orelse return));
        self.pending_next = true;
        self.waker.wake();
    }

    fn onDeskSettingsClick(raw: ?*anyopaque, button: abi.SlotClickButton, anchor: abi.SlotAnchor) callconv(.c) void {
        _ = button;
        _ = anchor;
        const self: *WallpaperModule = @ptrCast(@alignCast(raw orelse return));
        self.clock_pending_open_settings = true;
        self.waker.wake();
    }

    fn onOpenSettingsPopup(raw: ?*anyopaque, anchor: abi.SlotAnchor) callconv(.c) void {
        _ = anchor;
        const self: *WallpaperModule = @ptrCast(@alignCast(raw orelse return));
        self.clock_pending_open_settings = true;
        self.waker.wake();
    }

    fn onSettingsPageActivate(raw: ?*anyopaque, button: abi.SlotClickButton, anchor: abi.SlotAnchor) callconv(.c) void {
        _ = button;
        _ = anchor;
        const self: *WallpaperModule = @ptrCast(@alignCast(raw orelse return));
        const sc = self.settings_controller orelse return;
        const wc = self.controller orelse return;
        if (!sc.visible) {
            sc.open(wc.config) catch |err| {
                std.log.warn("wallpaper embedded settings open: {s}", .{@errorName(err)});
                return;
            };
        }
        self.embedded_settings_active = true;
        abi.RuntimeC.nalume_runtime_request_settings_redraw();
        self.waker.wake();
    }

    fn onSettingsPageRenderInline(raw: ?*anyopaque, dvui_window: ?*anyopaque) callconv(.c) bool {
        const self: *WallpaperModule = @ptrCast(@alignCast(raw orelse return false));
        const win: *dvui.Window = @ptrCast(@alignCast(dvui_window orelse return false));
        const sc = self.settings_controller orelse return false;
        const wc = self.controller orelse return false;

        const prev_win = dvui.current_window;
        dvui.current_window = win;
        defer dvui.current_window = prev_win;

        if (!sc.visible) {
            sc.open(wc.config) catch |err| {
                std.log.warn("wallpaper embedded settings open: {s}", .{@errorName(err)});
                return false;
            };
        }
        self.embedded_settings_active = true;

        const pane_rect = dvui.parentGet().data().contentRect();
        const now_ms = Clock.nowMs(self.io);
        const screen = wc.screen_size;
        var preview_ctx: PreviewContext = .{
            .module = self,
            .runtime = sc.preview orelse undefined,
            .screen = .{ .w = screen.w, .h = screen.h },
        };
        const preview_surface: ?WallpaperUI.Preview = if (sc.preview != null) .{ .ctx = &preview_ctx, .paint = PreviewContext.paint } else null;
        var theme_cfg = self.theme_config;
        theme_cfg.opacity = 100;
        theme_cfg.background_opacity = 100;
        theme_cfg.surface_opacity = 100;
        theme_cfg.foreground_opacity = 100;
        const model_value = sc.viewModel(theme_cfg, self.reduced_motion, pane_rect.w, pane_rect.h, now_ms, preview_surface);
        HostFonts.applyTheme();
        const rendered = WallpaperUI.render(&sc.state, model_value);
        HostFonts.applyTheme();
        const result = if (sc.confirm_discard) blk: {
            if (WallpaperUI.discardConfirmation()) |decision| sc.acceptDiscardDecision(decision);
            break :blk WallpaperUI.Result{};
        } else rendered;

        sc.consume(result, now_ms);
        if (result.previous or result.next or result.toggle_pause) self.redrawView(self.wallpaper_view);
        if (sc.takeCloseRequest()) {
            // In embedded mode, cancelling resets the draft instead of destroying the host Settings window.
            sc.state = WallpaperUI.State.init(wc.config);
            abi.RuntimeC.nalume_runtime_request_settings_redraw();
            self.waker.wake();
        } else if (result.config_changed or result.choose_image or result.choose_folder or result.previous or result.next or result.toggle_pause or result.preview_effect != null or result.apply or result.cancel or result.reload) {
            abi.RuntimeC.nalume_runtime_request_settings_redraw();
            self.waker.wake();
        }
        return true;
    }

    pub fn openSettings(self: *WallpaperModule) !void {
        if (abi.RuntimeC.nalume_runtime_has_settings_host()) {
            _ = abi.RuntimeC.nalume_runtime_request_open_settings("wallpaper");
            self.waker.wake();
            return;
        }
        const sc = self.settings_controller orelse return;
        const wc = self.controller orelse return;
        if (self.settings_view) |view| {
            if (self.manager.hasView(view) and view.isOpen()) {
                view.frame_deadline_ns = 0;
                return;
            }
            self.closeSettings();
        }
        try sc.open(wc.config);
        errdefer sc.close();
        const view = try self.manager.createWindow(.{
            .title = "Nalume - 壁纸",
            .app_id = "nalume-wallpaper",
            .width = 1080,
            .height = 848,
        });
        view.backend.background_color = .{ 0, 0, 0, 0 };
        view.frame_schedule.idle_redraw = false;
        view.frame_deadline_ns = 0;
        self.settings_view = view;
    }

    pub fn closeSettings(self: *WallpaperModule) void {
        if (self.settings_view) |view| {
            if (self.manager.hasView(view)) view.deinit();
        }
        self.settings_view = null;
        self.preview_painter.reset();
        if (self.settings_controller) |sc| sc.close();
    }

    fn publishSeed(self: *WallpaperModule, seed: u24) void {
        if (self.last_published_seed == seed) return;
        const path = self.theme_root orelse return;
        self.last_published_seed = seed;
        self.seed_publish_group.concurrent(self.io, seedWorker, .{ self.io, path, seed }) catch {
            self.last_published_seed = null;
        };
    }

    fn seedWorker(io: std.Io, path: []const u8, seed: u24) void {
        const prev = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev);
        nalume_ui.theme_store.commitWallpaperSeed(std.heap.smp_allocator, io, path, seed) catch return;
        AppearanceBus.publish(io) catch {};
    }

    pub fn poll(self: *WallpaperModule, now_ms: u64) bool {
        var changed = false;
        const font_gen = HostFonts.generation();
        if (font_gen != self.last_font_generation) {
            self.last_font_generation = font_gen;
            self.redrawView(self.settings_view);
            changed = true;
        }
        if (self.clock_pending_open_settings) {
            self.clock_pending_open_settings = false;
            self.openSettings() catch |err| std.log.warn("wallpaper openSettings: {s}", .{@errorName(err)});
            changed = true;
        }
        if (self.controller) |wc| {
            if (self.pending_next) {
                self.pending_next = false;
                if (wc.next(now_ms)) {
                    self.redrawView(self.wallpaper_view);
                    self.redrawView(self.settings_view);
                    changed = true;
                }
            }
            if (self.pending_prev) {
                self.pending_prev = false;
                if (wc.previous(now_ms)) {
                    self.redrawView(self.wallpaper_view);
                    self.redrawView(self.settings_view);
                    changed = true;
                }
            }
            const motion_changed = wc.setReducedMotion(self.reduced_motion);
            if (wc.poll(now_ms) or motion_changed) {
                self.redrawView(self.wallpaper_view);
                changed = true;
            }
            if (wc.takeSeedColor()) |seed| self.publishSeed(seed);
        }
        if (self.settings_controller) |sc| {
            if (sc.poll(now_ms)) {
                self.redrawView(self.settings_view);
                if (self.embedded_settings_active) abi.RuntimeC.nalume_runtime_request_settings_redraw();
                changed = true;
            }
            if (sc.takeApplied()) |config| {
                if (self.controller) |wc| if (wc.update(config)) {
                    self.redrawView(self.wallpaper_view);
                    if (self.embedded_settings_active) abi.RuntimeC.nalume_runtime_request_settings_redraw();
                    changed = true;
                };
            }
            if (self.controller) |wc| sc.recordPlayback(wc.config);
        }
        return changed;
    }

    const PreviewContext = struct {
        module: *WallpaperModule,
        runtime: *WallpaperController,
        screen: dvui.Size,

        fn paint(raw: *anyopaque, area: dvui.RectScale) void {
            const ctx: *const @This() = @ptrCast(@alignCast(raw));
            ctx.module.preview_painter.renderInto(ctx.runtime, area, ctx.screen);
        }
    };

    pub fn render(self: *WallpaperModule) void {
        if (self.wallpaper_view) |view| {
            if (!self.manager.hasView(view) or !view.isOpen()) {
                if (self.manager.hasView(view)) view.deinit();
                self.wallpaper_view = null;
            } else if (view.renderReady()) {
                const size = view.size();
                view.begin() catch return;
                self.painter.render(self.controller.?, size.w, size.h);
                view.end() catch {};
            }
        }
        self.renderSettings() catch |err| std.log.warn("wallpaper settings render: {s}", .{@errorName(err)});
    }

    fn renderSettings(self: *WallpaperModule) !void {
        const view = self.settings_view orelse return;
        const sc = self.settings_controller orelse return;
        const wc = self.controller orelse return;
        if (!self.manager.hasView(view)) {
            self.settings_view = null;
            self.preview_painter.reset();
            sc.close();
            return;
        }
        if (!view.isOpen() or view.backend.close_requested) {
            view.open = true;
            view.backend.close_requested = false;
            if (sc.requestClose()) {
                self.closeSettings();
                return;
            }
            view.frame_deadline_ns = 0;
        }
        if (!view.renderReady()) return;
        const size = view.size();
        const now_ms = Clock.nowMs(self.io);
        const screen = wc.screen_size;
        try view.begin();
        HostFonts.applyTheme();
        var preview_ctx: PreviewContext = .{ .module = self, .runtime = sc.preview orelse undefined, .screen = .{ .w = screen.w, .h = screen.h } };
        const preview_surface: ?WallpaperUI.Preview = if (sc.preview != null) .{ .ctx = &preview_ctx, .paint = PreviewContext.paint } else null;
        const model_value = sc.viewModel(self.theme_config, self.reduced_motion, size.w, size.h, now_ms, preview_surface);
        const rendered = WallpaperUI.render(&sc.state, model_value);
        const result = if (sc.confirm_discard) blk: {
            if (WallpaperUI.discardConfirmation()) |decision| sc.acceptDiscardDecision(decision);
            break :blk WallpaperUI.Result{};
        } else rendered;
        try view.end();
        sc.consume(result, now_ms);
        if (result.previous or result.next or result.toggle_pause) self.redrawView(self.wallpaper_view);
        if (sc.takeCloseRequest()) {
            self.closeSettings();
        } else if (result.config_changed or result.choose_image or result.choose_folder or result.previous or result.next or result.toggle_pause or result.preview_effect != null or result.apply or result.cancel or result.reload) {
            view.frame_deadline_ns = 0;
        }
    }

    pub fn nextDeadlineMs(self: *const WallpaperModule) u64 {
        if (self.controller) |wc| {
            if (wc.nextDeadlineMs()) |d| return d;
        }
        return abi.no_deadline;
    }
};

// ============================================================================
// nalume-host Plugin C-ABI Entry (libnalume_wallpaper.so)
// ============================================================================
const PluginWrapper = struct {
    io_threaded: std.Io.Threaded,
    env: std.process.Environ.Map,
    module: *WallpaperModule,
};

fn pluginInit(host: *const abi.HostApi, args_ptr: [*]const u8, args_len: usize) callconv(.c) ?*anyopaque {
    const args = args_ptr[0..args_len];
    const manager_ptr = host.views_manager orelse return null;
    const manager: *utils.Manager = @ptrCast(@alignCast(manager_ptr));
    const gpa = std.heap.c_allocator;

    const wrapper = gpa.create(PluginWrapper) catch return null;
    wrapper.io_threaded = .init(gpa, .{});
    const io = wrapper.io_threaded.io();
    wrapper.env = std.process.Environ.Map.init(gpa);

    if (std.c.getenv("HOME")) |h| wrapper.env.put("HOME", std.mem.span(h)) catch {};
    if (std.c.getenv("XDG_CONFIG_HOME")) |c_dir| wrapper.env.put("XDG_CONFIG_HOME", std.mem.span(c_dir)) catch {};
    if (std.c.getenv("XDG_RUNTIME_DIR")) |r_dir| wrapper.env.put("XDG_RUNTIME_DIR", std.mem.span(r_dir)) catch {};

    wrapper.module = WallpaperModule.create(gpa, io, manager, &wrapper.env) catch {
        wrapper.env.deinit();
        wrapper.io_threaded.deinit();
        gpa.destroy(wrapper);
        return null;
    };
    if (std.mem.indexOf(u8, args, "--settings") != null) {
        wrapper.module.clock_pending_open_settings = true;
    }
    _ = abi.RuntimeC.nalume_runtime_register_plugin(1);
    return wrapper;
}

fn pluginActivate(raw: *anyopaque, args_ptr: [*]const u8, args_len: usize) callconv(.c) void {
    const wrapper: *PluginWrapper = @ptrCast(@alignCast(raw));
    const args = args_ptr[0..args_len];
    if (std.mem.indexOf(u8, args, "--settings") != null) {
        wrapper.module.clock_pending_open_settings = true;
        wrapper.module.waker.wake();
    }
}

fn pluginPoll(raw: *anyopaque, now_ms: u64) callconv(.c) bool {
    const wrapper: *PluginWrapper = @ptrCast(@alignCast(raw));
    return wrapper.module.poll(now_ms);
}

fn pluginRender(raw: *anyopaque) callconv(.c) void {
    const wrapper: *PluginWrapper = @ptrCast(@alignCast(raw));
    wrapper.module.render();
}

fn pluginNextDeadline(raw: *anyopaque) callconv(.c) u64 {
    const wrapper: *PluginWrapper = @ptrCast(@alignCast(raw));
    return wrapper.module.nextDeadlineMs();
}

fn pluginDeinit(raw: *anyopaque) callconv(.c) void {
    const wrapper: *PluginWrapper = @ptrCast(@alignCast(raw));
    const gpa = std.heap.c_allocator;
    wrapper.module.destroy();
    wrapper.env.deinit();
    wrapper.io_threaded.deinit();
    _ = abi.RuntimeC.nalume_runtime_register_plugin(-1);
    gpa.destroy(wrapper);
}

pub export const nalume_plugin_descriptor: abi.PluginDescriptor = .{
    .abi_hash = abi.current_abi_hash,
    .name = "nalume-wallpaper",
    .init = pluginInit,
    .poll = pluginPoll,
    .render = pluginRender,
    .next_deadline_ms = pluginNextDeadline,
    .deinit = pluginDeinit,
    .activate = pluginActivate,
};
