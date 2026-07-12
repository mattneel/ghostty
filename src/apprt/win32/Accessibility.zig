//! Windows accessibility annotation and event foundation.
//!
//! Standard Win32 controls already have mature MSAA/UIA proxies. Ghostty keeps
//! those providers and uses the system accessibility property service to add
//! semantic Unicode metadata to both standard and custom HWNDs.

const Accessibility = @This();

const std = @import("std");
const c = @import("../../os/windows/c.zig").c;

// oleacc.h declares these through DEFINE_GUID, which becomes an unresolved
// extern under translate-c unless one C translation unit defines INITGUID.
// Keeping the authoritative SDK values here avoids adding a C shim solely for
// COM identifiers.
const clsid_acc_prop_services: c.GUID = .{
    .Data1 = 0xb5f8350b,
    .Data2 = 0x0548,
    .Data3 = 0x48b1,
    .Data4 = .{ 0xa6, 0xee, 0x88, 0xbd, 0x00, 0xb4, 0xa5, 0xe7 },
};
const iid_acc_prop_services: c.GUID = .{
    .Data1 = 0x6e26e776,
    .Data2 = 0x04f0,
    .Data3 = 0x495d,
    .Data4 = .{ 0x80, 0xe4, 0x33, 0x30, 0x35, 0x2e, 0x31, 0x69 },
};
const iid_accessible: c.GUID = .{
    .Data1 = 0x618736e0,
    .Data2 = 0x3c3d,
    .Data3 = 0x11cf,
    .Data4 = .{ 0x81, 0x0c, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 },
};
const propid_name: c.MSAAPROPID = .{
    .Data1 = 0x608d3df8,
    .Data2 = 0x8128,
    .Data3 = 0x4aa7,
    .Data4 = .{ 0xa4, 0x28, 0xf5, 0x5e, 0x49, 0x26, 0x72, 0x91 },
};
const propid_description: c.MSAAPROPID = .{
    .Data1 = 0x4d48dfe4,
    .Data2 = 0xbd3f,
    .Data3 = 0x491f,
    .Data4 = .{ 0xa6, 0x48, 0x49, 0x2d, 0x6f, 0x20, 0xc5, 0x88 },
};
const propid_role: c.MSAAPROPID = .{
    .Data1 = 0xcb905ff2,
    .Data2 = 0x7bd1,
    .Data3 = 0x4c05,
    .Data4 = .{ 0xb3, 0xc8, 0xe6, 0xc2, 0x41, 0x36, 0x4d, 0x70 },
};
const propid_state: c.MSAAPROPID = .{
    .Data1 = 0xa8d4d5b0,
    .Data2 = 0x0a21,
    .Data3 = 0x42d0,
    .Data4 = .{ 0xa5, 0xc0, 0x51, 0x4e, 0x98, 0x4f, 0x45, 0x7b },
};

service: ?*c.IAccPropServices = null,

pub fn init(self: *Accessibility) !void {
    std.debug.assert(self.service == null);
    var raw: ?*anyopaque = null;
    const hr = c.CoCreateInstance(
        &clsid_acc_prop_services,
        null,
        c.CLSCTX_INPROC_SERVER,
        &iid_acc_prop_services,
        &raw,
    );
    if (hr < 0 or raw == null) return error.CreateAccessibilityServiceFailed;
    self.service = @ptrCast(@alignCast(raw.?));
}

pub fn deinit(self: *Accessibility) void {
    if (self.service) |service| {
        const unknown: *c.IUnknown = @ptrCast(service);
        _ = call(unknown, "Release", .{});
    }
    self.* = .{};
}

pub fn available(self: *const Accessibility) bool {
    return self.service != null;
}

pub fn setName(
    self: *Accessibility,
    alloc: std.mem.Allocator,
    hwnd: c.HWND,
    value: []const u8,
) !void {
    try self.setString(alloc, hwnd, propid_name, value);
}

pub fn setDescription(
    self: *Accessibility,
    alloc: std.mem.Allocator,
    hwnd: c.HWND,
    value: []const u8,
) !void {
    try self.setString(alloc, hwnd, propid_description, value);
}

pub fn setRole(self: *Accessibility, hwnd: c.HWND, role: c.LONG) !void {
    try self.setInteger(hwnd, propid_role, role);
}

pub fn setState(self: *Accessibility, hwnd: c.HWND, state: c.LONG) !void {
    try self.setInteger(hwnd, propid_state, state);
}

fn setInteger(
    self: *Accessibility,
    hwnd: c.HWND,
    property: c.MSAAPROPID,
    value: c.LONG,
) !void {
    const service = self.service orelse return;
    if (hwnd == null or c.IsWindow(hwnd) == 0) return error.InvalidAccessibilityWindow;
    var variant: c.VARIANT = std.mem.zeroes(c.VARIANT);
    variant.unnamed_0.unnamed_0.vt = c.VT_I4;
    variant.unnamed_0.unnamed_0.unnamed_0.lVal = value;
    const hr = call(service, "SetHwndProp", .{
        hwnd,
        @as(c.DWORD, @bitCast(@as(c.LONG, c.OBJID_CLIENT))),
        @as(c.DWORD, c.CHILDID_SELF),
        property,
        variant,
    });
    if (hr < 0) return error.SetAccessibilityPropertyFailed;
}

fn setString(
    self: *Accessibility,
    alloc: std.mem.Allocator,
    hwnd: c.HWND,
    property: c.MSAAPROPID,
    value: []const u8,
) !void {
    const service = self.service orelse return;
    if (hwnd == null or c.IsWindow(hwnd) == 0) return error.InvalidAccessibilityWindow;
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(alloc, value);
    defer alloc.free(wide);
    const hr = call(service, "SetHwndPropStr", .{
        hwnd,
        @as(c.DWORD, @bitCast(@as(c.LONG, c.OBJID_CLIENT))),
        @as(c.DWORD, c.CHILDID_SELF),
        property,
        wide.ptr,
    });
    if (hr < 0) return error.SetAccessibilityPropertyFailed;
}

pub fn clear(self: *Accessibility, hwnd: c.HWND) void {
    const service = self.service orelse return;
    if (hwnd == null or c.IsWindow(hwnd) == 0) return;
    var properties = [_]c.MSAAPROPID{
        propid_name,
        propid_description,
        propid_role,
        propid_state,
    };
    _ = call(service, "ClearHwndProps", .{
        hwnd,
        @as(c.DWORD, @bitCast(@as(c.LONG, c.OBJID_CLIENT))),
        @as(c.DWORD, c.CHILDID_SELF),
        &properties,
        properties.len,
    });
}

/// Read the name through the same public MSAA proxy used by assistive
/// technology. Primarily useful for native integration verification.
pub fn readName(alloc: std.mem.Allocator, hwnd: c.HWND) ![]u8 {
    if (hwnd == null or c.IsWindow(hwnd) == 0) return error.InvalidAccessibilityWindow;
    var raw: ?*anyopaque = null;
    const object_hr = c.AccessibleObjectFromWindow(
        hwnd,
        @as(c.DWORD, @bitCast(@as(c.LONG, c.OBJID_CLIENT))),
        &iid_accessible,
        &raw,
    );
    if (object_hr < 0 or raw == null) return error.GetAccessibleObjectFailed;
    const accessible: *c.IAccessible = @ptrCast(@alignCast(raw.?));
    defer {
        const unknown: *c.IUnknown = @ptrCast(accessible);
        _ = call(unknown, "Release", .{});
    }

    var child: c.VARIANT = std.mem.zeroes(c.VARIANT);
    child.unnamed_0.unnamed_0.vt = c.VT_I4;
    child.unnamed_0.unnamed_0.unnamed_0.lVal = c.CHILDID_SELF;
    var name: c.BSTR = null;
    const name_hr = call(accessible, "get_accName", .{ child, &name });
    if (name_hr < 0 or name == null) return error.GetAccessibleNameFailed;
    defer c.SysFreeString(name);
    return std.unicode.utf16LeToUtf8Alloc(alloc, name[0..c.SysStringLen(name)]);
}

pub fn notifyNameChanged(hwnd: c.HWND) void {
    notify(c.EVENT_OBJECT_NAMECHANGE, hwnd);
}

pub fn notifyDescriptionChanged(hwnd: c.HWND) void {
    notify(c.EVENT_OBJECT_DESCRIPTIONCHANGE, hwnd);
}

pub fn notifyFocus(hwnd: c.HWND) void {
    notify(c.EVENT_OBJECT_FOCUS, hwnd);
}

pub fn notifyReorder(hwnd: c.HWND) void {
    notify(c.EVENT_OBJECT_REORDER, hwnd);
}

pub fn notifySelection(hwnd: c.HWND) void {
    notify(c.EVENT_OBJECT_SELECTION, hwnd);
}

pub fn notifyStateChanged(hwnd: c.HWND) void {
    notify(c.EVENT_OBJECT_STATECHANGE, hwnd);
}

pub fn tabName(
    alloc: std.mem.Allocator,
    index: usize,
    total: usize,
    title: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(alloc, "Tab {d} of {d}: {s}", .{
        index + 1,
        total,
        title,
    });
}

pub fn paneName(
    alloc: std.mem.Allocator,
    index: usize,
    total: usize,
    title: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(alloc, "Terminal pane {d} of {d}: {s}", .{
        index + 1,
        total,
        title,
    });
}

pub fn terminalName(alloc: std.mem.Allocator, title: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "Terminal content: {s}", .{title});
}

pub fn tabState(selected: bool) c.LONG {
    return if (selected)
        c.STATE_SYSTEM_SELECTED
    else
        c.STATE_SYSTEM_INVISIBLE | c.STATE_SYSTEM_OFFSCREEN;
}

pub fn paneState(selected: bool, focused: bool, visible: bool) c.LONG {
    var state: c.LONG = c.STATE_SYSTEM_FOCUSABLE;
    if (selected) state |= c.STATE_SYSTEM_SELECTED;
    if (focused) state |= c.STATE_SYSTEM_FOCUSED;
    if (!visible) state |= c.STATE_SYSTEM_INVISIBLE | c.STATE_SYSTEM_OFFSCREEN;
    return state;
}

pub fn decorativeState() c.LONG {
    return c.STATE_SYSTEM_INVISIBLE | c.STATE_SYSTEM_OFFSCREEN |
        c.STATE_SYSTEM_UNAVAILABLE;
}

fn notify(event: c.DWORD, hwnd: c.HWND) void {
    if (hwnd == null or c.IsWindow(hwnd) == 0) return;
    c.NotifyWinEvent(event, hwnd, c.OBJID_CLIENT, c.CHILDID_SELF);
}

inline fn call(
    object: anytype,
    comptime method: []const u8,
    args: anytype,
) @TypeOf(@call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args)) {
    return @call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args);
}

test "Win32 accessibility service annotates a hidden Unicode HWND" {
    const testing = std.testing;
    const initialized = c.CoInitializeEx(
        null,
        c.COINIT_APARTMENTTHREADED | c.COINIT_DISABLE_OLE1DDE,
    );
    if (initialized < 0 and initialized != c.RPC_E_CHANGED_MODE)
        return error.CoInitializeFailed;
    defer if (initialized >= 0) c.CoUninitialize();

    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const static_class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const hwnd = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW | c.WS_EX_NOACTIVATE,
        static_class,
        null,
        c.WS_OVERLAPPED,
        -32_000,
        -32_000,
        100,
        50,
        null,
        null,
        instance,
        null,
    ) orelse return error.CreateTestWindowFailed;
    defer _ = c.DestroyWindow(hwnd);

    var accessibility: Accessibility = .{};
    try accessibility.init();
    defer accessibility.deinit();
    try testing.expect(accessibility.available());
    try accessibility.setName(testing.allocator, hwnd, "Terminal pane 日本語");
    try accessibility.setDescription(testing.allocator, hwnd, "Ghostty terminal content");
    try accessibility.setRole(hwnd, c.ROLE_SYSTEM_PANE);
    try accessibility.setState(hwnd, c.STATE_SYSTEM_FOCUSABLE);
    Accessibility.notifyNameChanged(hwnd);

    var raw: ?*anyopaque = null;
    const object_hr = c.AccessibleObjectFromWindow(
        hwnd,
        @as(c.DWORD, @bitCast(@as(c.LONG, c.OBJID_CLIENT))),
        &iid_accessible,
        &raw,
    );
    try testing.expect(object_hr >= 0 and raw != null);
    const accessible: *c.IAccessible = @ptrCast(@alignCast(raw.?));
    defer {
        const unknown: *c.IUnknown = @ptrCast(accessible);
        _ = call(unknown, "Release", .{});
    }
    var child: c.VARIANT = std.mem.zeroes(c.VARIANT);
    child.unnamed_0.unnamed_0.vt = c.VT_I4;
    child.unnamed_0.unnamed_0.unnamed_0.lVal = c.CHILDID_SELF;
    var name: c.BSTR = null;
    const name_hr = call(accessible, "get_accName", .{ child, &name });
    try testing.expect(name_hr >= 0 and name != null);
    defer c.SysFreeString(name);
    const expected = std.unicode.utf8ToUtf16LeStringLiteral("Terminal pane 日本語");
    try testing.expectEqualSlices(
        u16,
        expected[0..expected.len],
        name[0..c.SysStringLen(name)],
    );
    var role: c.VARIANT = std.mem.zeroes(c.VARIANT);
    try testing.expect(call(accessible, "get_accRole", .{ child, &role }) >= 0);
    try testing.expectEqual(
        @as(c.LONG, c.ROLE_SYSTEM_PANE),
        role.unnamed_0.unnamed_0.unnamed_0.lVal,
    );
    accessibility.clear(hwnd);
}

test "Win32 accessibility hierarchy labels preserve order and Unicode" {
    const testing = std.testing;
    const tab = try tabName(testing.allocator, 1, 4, "日本語 shell");
    defer testing.allocator.free(tab);
    try testing.expectEqualStrings("Tab 2 of 4: 日本語 shell", tab);

    const pane = try paneName(testing.allocator, 2, 3, "build");
    defer testing.allocator.free(pane);
    try testing.expectEqualStrings("Terminal pane 3 of 3: build", pane);

    const terminal = try terminalName(testing.allocator, "remote");
    defer testing.allocator.free(terminal);
    try testing.expectEqualStrings("Terminal content: remote", terminal);
}

test "Win32 accessibility hierarchy states distinguish selection and visibility" {
    const testing = std.testing;
    try testing.expectEqual(@as(c.LONG, c.STATE_SYSTEM_SELECTED), tabState(true));
    try testing.expect(tabState(false) & c.STATE_SYSTEM_INVISIBLE != 0);

    const active = paneState(true, true, true);
    try testing.expect(active & c.STATE_SYSTEM_FOCUSABLE != 0);
    try testing.expect(active & c.STATE_SYSTEM_SELECTED != 0);
    try testing.expect(active & c.STATE_SYSTEM_FOCUSED != 0);
    try testing.expect(active & c.STATE_SYSTEM_INVISIBLE == 0);

    const hidden = paneState(false, false, false);
    try testing.expect(hidden & c.STATE_SYSTEM_OFFSCREEN != 0);
    try testing.expect(hidden & c.STATE_SYSTEM_INVISIBLE != 0);
    try testing.expect(decorativeState() & c.STATE_SYSTEM_UNAVAILABLE != 0);
}
