const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const ui_dep = b.dependency("nalume_ui", .{ .target = target, .optimize = optimize });
    const ui_mod = ui_dep.module("nalume_ui");
    const dvui_mod = ui_mod.import_table.get("dvui").?;
    const views_mod = ui_mod.import_table.get("views").?;
    const appearance_bus = ui_dep.module("appearance_bus");
    const host_dep = b.dependency("nalume_host", .{ .target = target, .optimize = optimize });
    const host_sdk_mod = host_dep.module("nalume_host");
    const runtime_lib = host_dep.artifact("nalume_runtime");
    b.installArtifact(runtime_lib);

    const files_mod = b.dependency("file_operations", .{ .target = target, .optimize = optimize }).module("file_operations");
    const icons_mod = b.dependency("system_icons", .{ .target = target, .optimize = optimize, .backend = .wayland, .@"native-types" = false }).module("system_icons");
    const fonts_mod = b.dependency("system_fonts", .{ .target = target, .optimize = optimize }).module("system_fonts");
    const libdbus_mod = b.dependency("libdbus", .{ .target = target, .optimize = optimize }).module("libdbus");

    const addImports = struct {
        fn apply(
            m: *std.Build.Module,
            dvui_m: *std.Build.Module,
            views_m: *std.Build.Module,
            ui_m: *std.Build.Module,
            bus_m: *std.Build.Module,
            host_m: *std.Build.Module,
            files_m: *std.Build.Module,
            icons_m: *std.Build.Module,
            fonts_m: *std.Build.Module,
            dbus_m: *std.Build.Module,
            rt: *std.Build.Step.Compile,
        ) void {
            m.addImport("dvui", dvui_m);
            m.addImport("views", views_m);
            m.addImport("nalume_ui", ui_m);
            m.addImport("appearance_bus", bus_m);
            m.addImport("nalume_host", host_m);
            m.addImport("file_operations", files_m);
            m.addImport("system_icons", icons_m);
            m.addImport("system_fonts", fonts_m);
            m.addImport("libdbus", dbus_m);
            m.linkLibrary(rt);
        }
    }.apply;

    // 1. nalume-host plugin: libnalume_wallpaper.so
    const plugin_mod = b.createModule(.{
        .root_source_file = b.path("src/plugin.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addImports(plugin_mod, dvui_mod, views_mod, ui_mod, appearance_bus, host_sdk_mod, files_mod, icons_mod, fonts_mod, libdbus_mod, runtime_lib);
    const plugin_lib = b.addLibrary(.{
        .use_llvm = true,
        .name = "nalume_wallpaper",
        .linkage = .dynamic,
        .root_module = plugin_mod,
    });
    b.installArtifact(plugin_lib);

    // 2. Dual-mode launcher: nalume-wallpaper
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addImports(exe_mod, dvui_mod, views_mod, ui_mod, appearance_bus, host_sdk_mod, files_mod, icons_mod, fonts_mod, libdbus_mod, runtime_lib);
    const exe = b.addExecutable(.{
        .use_llvm = true,
        .name = "nalume-wallpaper",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run nalume-wallpaper").dependOn(&run_cmd.step);
}
