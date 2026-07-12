//! Win32 declarations that are macros in the SDK headers and therefore do not
//! translate cleanly through `@cImport`.

const c = @import("../../os/windows/c.zig").c;

pub const window_class_name = @import("std").unicode.utf8ToUtf16LeStringLiteral(
    "GhosttyWindow",
);
pub const surface_class_name = @import("std").unicode.utf8ToUtf16LeStringLiteral(
    "GhosttySurface",
);
pub const surface_host_class_name = @import("std").unicode.utf8ToUtf16LeStringLiteral(
    "GhosttySurfaceHost",
);
pub const search_overlay_class_name = @import("std").unicode.utf8ToUtf16LeStringLiteral(
    "GhosttySearchOverlay",
);
pub const command_palette_class_name = @import("std").unicode.utf8ToUtf16LeStringLiteral(
    "GhosttyCommandPalette",
);
pub const title_editor_class_name = @import("std").unicode.utf8ToUtf16LeStringLiteral(
    "GhosttyTitleEditor",
);
pub const tab_overview_class_name = @import("std").unicode.utf8ToUtf16LeStringLiteral(
    "GhosttyTabOverview",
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
pub const list_view_class_name = @import("std").unicode.utf8ToUtf16LeStringLiteral(
    "SysListView32",
);
pub const progress_class_name = @import("std").unicode.utf8ToUtf16LeStringLiteral(
    "msctls_progress32",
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
const UnalignedHwnd = *align(1) c.struct_HWND__;
const UnalignedHdc = *align(1) c.struct_HDC__;

extern "user32" fn LoadCursorW(
    instance: c.HINSTANCE,
    name: ResourceName,
) callconv(.winapi) c.HCURSOR;

extern "user32" fn LoadIconW(
    instance: c.HINSTANCE,
    name: ResourceName,
) callconv(.winapi) c.HICON;

extern "user32" fn IsChild(
    parent: c.HWND,
    child: UnalignedHwnd,
) callconv(.winapi) c.BOOL;

extern "user32" fn SetWindowPos(
    hwnd: c.HWND,
    insert_after: UnalignedHwnd,
    x: c_int,
    y: c_int,
    width: c_int,
    height: c_int,
    flags: c.UINT,
) callconv(.winapi) c.BOOL;

extern "gdi32" fn SetTextColor(
    dc: UnalignedHdc,
    color: c.COLORREF,
) callconv(.winapi) c.COLORREF;

extern "gdi32" fn SetBkColor(
    dc: UnalignedHdc,
    color: c.COLORREF,
) callconv(.winapi) c.COLORREF;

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

/// HWND values carried through WPARAM/LPARAM are opaque integers and Windows
/// does not promise the alignment implied by the translated SDK pointer type.
pub inline fn isChildAddress(parent: c.HWND, child: usize) bool {
    if (parent == null or child == 0) return false;
    return IsChild(parent, @ptrFromInt(child)) != 0;
}

pub inline fn setWindowPosAfter(
    hwnd: c.HWND,
    insert_after: isize,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    flags: c.UINT,
) c.BOOL {
    return SetWindowPos(
        hwnd,
        @ptrFromInt(@as(usize, @bitCast(insert_after))),
        x,
        y,
        width,
        height,
        flags,
    );
}

/// GDI handles carried through WPARAM are opaque integers and may not satisfy
/// the alignment inferred by translated pointer declarations.
pub inline fn setTextColorAddress(dc: usize, color: c.COLORREF) c.COLORREF {
    return SetTextColor(@ptrFromInt(dc), color);
}

pub inline fn setBkColorAddress(dc: usize, color: c.COLORREF) c.COLORREF {
    return SetBkColor(@ptrFromInt(dc), color);
}

test "Win32 special insert-after handles do not require pointer alignment" {
    const std = @import("std");
    const testing = std.testing;
    const Test = struct {
        fn expectTopmost(hwnd: c.HWND, expected: bool) !void {
            // The topmost band is global desktop state. Interactive window
            // managers may adjust it concurrently, so repeat the same API
            // transition for a short bounded interval before failing.
            for (0..10) |_| {
                try testing.expect(setWindowPosAfter(
                    hwnd,
                    if (expected) -1 else -2,
                    0,
                    0,
                    0,
                    0,
                    c.SWP_NOMOVE | c.SWP_NOSIZE | c.SWP_NOACTIVATE,
                ) != 0);
                const ex_style: c.DWORD = @truncate(@as(usize, @bitCast(
                    c.GetWindowLongPtrW(hwnd, c.GWL_EXSTYLE),
                )));
                if ((ex_style & c.WS_EX_TOPMOST != 0) == expected) return;
                std.Thread.sleep(std.time.ns_per_ms);
            }
            return error.TestUnexpectedResult;
        }
    };
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const static_class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const hwnd = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW,
        static_class,
        null,
        c.WS_OVERLAPPEDWINDOW,
        -32_000,
        -32_000,
        100,
        100,
        null,
        null,
        instance,
        null,
    ) orelse return error.CreateTestWindowFailed;
    defer _ = c.DestroyWindow(hwnd);
    // SetWindowPos is allowed to defer z-band state for a never-shown HWND.
    // Keep the fixture offscreen and nonactivating, but make it a real visible
    // z-order participant before asserting TOPMOST/NOTOPMOST semantics.
    _ = c.ShowWindow(hwnd, c.SW_SHOWNA);

    try Test.expectTopmost(hwnd, true);
    try Test.expectTopmost(hwnd, false);
}
