//! Win32 declarations that are macros in the SDK headers and therefore do not
//! translate cleanly through `@cImport`.

const c = @import("../../os/windows/c.zig").c;

pub const window_class_name = @import("std").unicode.utf8ToUtf16LeStringLiteral(
    "GhosttyWindow",
);
pub const surface_class_name = @import("std").unicode.utf8ToUtf16LeStringLiteral(
    "GhosttySurface",
);
pub const tab_content_class_name = @import("std").unicode.utf8ToUtf16LeStringLiteral(
    "GhosttyTabContent",
);
pub const split_overlay_class_name = @import("std").unicode.utf8ToUtf16LeStringLiteral(
    "GhosttySplitOverlay",
);
pub const tab_control_class_name = @import("std").unicode.utf8ToUtf16LeStringLiteral(
    "SysTabControl32",
);
pub const default_window_title = @import("std").unicode.utf8ToUtf16LeStringLiteral(
    "Ghostty",
);

pub const icon_ghostty: u16 = 1;

pub const cursor_arrow: u16 = 32512;
pub const cursor_ibeam: u16 = 32513;
pub const cursor_wait: u16 = 32514;
pub const cursor_cross: u16 = 32515;
pub const cursor_size_nwse: u16 = 32642;
pub const cursor_size_nesw: u16 = 32643;
pub const cursor_size_we: u16 = 32644;
pub const cursor_size_ns: u16 = 32645;
pub const cursor_size_all: u16 = 32646;
pub const cursor_no: u16 = 32648;
pub const cursor_hand: u16 = 32649;
pub const cursor_app_starting: u16 = 32650;
pub const cursor_help: u16 = 32651;

// MAKEINTRESOURCE deliberately creates an address that may not satisfy WCHAR
// alignment. Zig's translated LPCWSTR correctly retains that alignment and
// therefore cannot express the macro value. Keep the SDK function ABI but
// relax only this parameter to the byte-aligned representation Windows uses.
const ResourceName = *align(1) const u16;

extern "user32" fn LoadCursorW(
    instance: c.HINSTANCE,
    name: ResourceName,
) callconv(.winapi) c.HCURSOR;

extern "user32" fn LoadIconW(
    instance: c.HINSTANCE,
    name: ResourceName,
) callconv(.winapi) c.HICON;

pub inline fn insertAfter(value: isize) c.HWND {
    return @ptrFromInt(@as(usize, @bitCast(value)));
}

inline fn intResource(id: u16) ResourceName {
    return @ptrFromInt(@as(usize, id));
}

pub inline fn cursor(id: u16) c.HCURSOR {
    return LoadCursorW(null, intResource(id));
}

pub inline fn icon(instance: c.HINSTANCE, id: u16) c.HICON {
    return LoadIconW(instance, intResource(id));
}

pub inline fn colorRef(color: anytype) c.COLORREF {
    return @as(c.COLORREF, color.r) |
        (@as(c.COLORREF, color.g) << 8) |
        (@as(c.COLORREF, color.b) << 16);
}
