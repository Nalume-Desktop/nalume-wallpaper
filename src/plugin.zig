//! Shared-library entry point for libnalume_wallpaper.so.
pub const module = @import("wallpaper_module.zig");

comptime {
    _ = &module.nalume_plugin_descriptor;
}
