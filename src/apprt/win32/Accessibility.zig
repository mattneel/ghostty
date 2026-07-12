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
    };
    _ = call(service, "ClearHwndProps", .{
        hwnd,
        @as(c.DWORD, @bitCast(@as(c.LONG, c.OBJID_CLIENT))),
        @as(c.DWORD, c.CHILDID_SELF),
        &properties,
        properties.len,
    });
}

pub fn notifyNameChanged(hwnd: c.HWND) void {
    notify(c.EVENT_OBJECT_NAMECHANGE, hwnd);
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
    accessibility.clear(hwnd);
}
