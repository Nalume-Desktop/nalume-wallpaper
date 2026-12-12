//! Shared font-alias bridge between nalume_ui.fonts.Fonts (in nalume-host or
//! standalone launchers) and DVUI views inside modular plugins.
const std = @import("std");
const dvui = @import("dvui");
const nalume_ui = @import("nalume_ui");
const abi = @import("nalume_host").abi;

pub fn publish(fonts: *const nalume_ui.fonts.Fonts) void {
    var body_z: [128]u8 = @splat(0);
    var mono_z: [128]u8 = @splat(0);
    const body = fonts.bodyAlias();
    const mono = fonts.monoAlias();
    const bn = @min(body.len, body_z.len - 1);
    const mn = @min(mono.len, mono_z.len - 1);
    @memcpy(body_z[0..bn], body[0..bn]);
    @memcpy(mono_z[0..mn], mono[0..mn]);
    _ = abi.RuntimeC.nalume_runtime_set_font_aliases(@ptrCast(&body_z), @ptrCast(&mono_z));
}

pub fn generation() u64 {
    return abi.RuntimeC.nalume_runtime_font_generation();
}

/// Apply the active system + CJK fallback font aliases onto the current DVUI frame's theme.
pub fn applyTheme() void {
    var body_buf: [128]u8 = @splat(0);
    var mono_buf: [128]u8 = @splat(0);
    _ = abi.RuntimeC.nalume_runtime_get_font_aliases(&body_buf, body_buf.len, &mono_buf, mono_buf.len);
    const body = std.mem.sliceTo(&body_buf, 0);
    if (body.len == 0 or body.len > dvui.Font.NAME_MAX_LEN) return;
    const mono = std.mem.sliceTo(&mono_buf, 0);

    var theme = dvui.themeGet();
    theme.font_body = nalume_ui.typography.resolve(theme.font_body.withFamily(body), .body);
    theme.font_title = nalume_ui.typography.resolve(theme.font_body, .section);
    theme.font_heading = nalume_ui.typography.resolve(theme.font_body, .page);
    if (mono.len > 0 and mono.len <= dvui.Font.NAME_MAX_LEN) {
        theme.font_mono = nalume_ui.typography.resolve(theme.font_mono.withFamily(mono), .mono);
    }
    dvui.themeSet(theme);
}
