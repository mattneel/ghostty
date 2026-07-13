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
const iid_acc_prop_server: c.GUID = .{
    .Data1 = 0x76c0dbbb,
    .Data2 = 0x15e0,
    .Data3 = 0x4e7b,
    .Data4 = .{ 0xb6, 0x1b, 0x20, 0xee, 0xea, 0x20, 0x01, 0xe0 },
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
// uiautomationcoreapi.h also declares this through DEFINE_GUID. As with the
// oleacc identifiers above, taking the translated extern's address would add
// an unresolved symbol unless a C translation unit defined INITGUID.
const controller_for_property: c.MSAAPROPID = .{
    .Data1 = 0x51124c8a,
    .Data2 = 0xa5d2,
    .Data3 = 0x4f13,
    .Data4 = .{ 0x9b, 0xe6, 0x7f, 0xa8, 0xba, 0x9d, 0x3a, 0x90 },
};

/// Process-wide identity source for accessibility objects that outlive any one
/// immutable tree revision. Zero is reserved as an invalid/sentinel identity,
/// and exhaustion terminates before the counter can wrap and reuse an ID.
var next_stable_id: std.atomic.Value(u64) = .init(1);

pub fn allocateStableId() u64 {
    var current = next_stable_id.load(.monotonic);
    while (true) {
        if (current == 0 or current == std.math.maxInt(u64)) {
            @panic("Win32 accessibility identity space exhausted");
        }
        if (next_stable_id.cmpxchgWeak(
            current,
            current + 1,
            .monotonic,
            .monotonic,
        )) |observed| {
            current = observed;
            continue;
        }
        return current;
    }
}

pub const Target = struct {
    hwnd: c.HWND,
    object_id: c.LONG = c.OBJID_CLIENT,
    child_id: c.LONG = c.CHILDID_SELF,

    pub fn hwndClient(hwnd: c.HWND) Target {
        return .{ .hwnd = hwnd };
    }

    pub fn tabItem(hwnd: c.HWND, index: usize) !Target {
        const one_based = std.math.add(usize, index, 1) catch
            return error.InvalidAccessibilityChild;
        return .{
            .hwnd = hwnd,
            .child_id = std.math.cast(c.LONG, one_based) orelse
                return error.InvalidAccessibilityChild,
        };
    }
};

service: ?*c.IAccPropServices = null,
controller_for_capability: ControllerForCapability = .unknown,

const ControllerForCapability = enum { unknown, direct, server, unsupported };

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
    try self.setNameTarget(alloc, .hwndClient(hwnd), value);
}

pub fn setNameTarget(
    self: *Accessibility,
    alloc: std.mem.Allocator,
    target: Target,
    value: []const u8,
) !void {
    try self.setString(alloc, target, propid_name, value);
}

pub fn setDescription(
    self: *Accessibility,
    alloc: std.mem.Allocator,
    hwnd: c.HWND,
    value: []const u8,
) !void {
    try self.setDescriptionTarget(alloc, .hwndClient(hwnd), value);
}

pub fn setDescriptionTarget(
    self: *Accessibility,
    alloc: std.mem.Allocator,
    target: Target,
    value: []const u8,
) !void {
    try self.setString(alloc, target, propid_description, value);
}

pub fn setRole(self: *Accessibility, hwnd: c.HWND, role: c.LONG) !void {
    try self.setRoleTarget(.hwndClient(hwnd), role);
}

pub fn setRoleTarget(self: *Accessibility, target: Target, role: c.LONG) !void {
    try self.setInteger(target, propid_role, role);
}

pub fn setState(self: *Accessibility, hwnd: c.HWND, state: c.LONG) !void {
    try self.setStateTarget(.hwndClient(hwnd), state);
}

pub fn setStateTarget(self: *Accessibility, target: Target, state: c.LONG) !void {
    try self.setInteger(target, propid_state, state);
}

fn setInteger(
    self: *Accessibility,
    target: Target,
    property: c.MSAAPROPID,
    value: c.LONG,
) !void {
    const service = self.service orelse return;
    try validateTarget(target);
    var variant: c.VARIANT = std.mem.zeroes(c.VARIANT);
    variant.unnamed_0.unnamed_0.vt = c.VT_I4;
    variant.unnamed_0.unnamed_0.unnamed_0.lVal = value;
    const hr = call(service, "SetHwndProp", .{
        target.hwnd,
        targetObjectId(target),
        targetChildId(target),
        property,
        variant,
    });
    if (hr < 0) return error.SetAccessibilityPropertyFailed;
}

fn setString(
    self: *Accessibility,
    alloc: std.mem.Allocator,
    target: Target,
    property: c.MSAAPROPID,
    value: []const u8,
) !void {
    const service = self.service orelse return;
    try validateTarget(target);
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(alloc, value);
    defer alloc.free(wide);
    const hr = call(service, "SetHwndPropStr", .{
        target.hwnd,
        targetObjectId(target),
        targetChildId(target),
        property,
        wide.ptr,
    });
    if (hr < 0) return error.SetAccessibilityPropertyFailed;
}

pub fn clear(self: *Accessibility, hwnd: c.HWND) void {
    self.clearTarget(.hwndClient(hwnd));
}

pub fn clearTarget(self: *Accessibility, target: Target) void {
    const service = self.service orelse return;
    validateTarget(target) catch return;
    var properties = [_]c.MSAAPROPID{
        propid_name,
        propid_description,
        propid_role,
        propid_state,
        controller_for_property,
    };
    _ = call(service, "ClearHwndProps", .{
        target.hwnd,
        targetObjectId(target),
        targetChildId(target),
        &properties,
        properties.len,
    });
}

pub fn setControllerFor(
    self: *Accessibility,
    alloc: std.mem.Allocator,
    target: Target,
    page_provider: *c.IRawElementProviderSimple,
) !ControllerForMode {
    const service = self.service orelse return .unavailable;
    try validateTarget(target);

    switch (self.controller_for_capability) {
        .unsupported => return .unavailable,
        .direct => {
            const hr = try setControllerForDirect(service, target, page_provider);
            return self.finishCachedControllerFor(.direct, hr);
        },
        .server => {
            const hr = try setControllerForServer(
                alloc,
                service,
                target,
                page_provider,
            );
            return self.finishCachedControllerFor(.server, hr);
        },
        .unknown => {
            const direct_hr = try setControllerForDirect(
                service,
                target,
                page_provider,
            );
            if (direct_hr >= 0) {
                self.controller_for_capability = .direct;
                return .direct;
            }
            if (direct_hr != c.E_INVALIDARG)
                return error.SetAccessibilityRelationFailed;

            // Direct relation arrays are conclusively unsupported for this
            // runtime. Cache the server path before allocating it so an
            // operational failure cannot cause a later direct re-probe.
            self.controller_for_capability = .server;
            const server_hr = try setControllerForServer(
                alloc,
                service,
                target,
                page_provider,
            );
            return self.finishProbedServerControllerFor(server_hr);
        },
    }
}

fn finishCachedControllerFor(
    self: *Accessibility,
    capability: ControllerForCapability,
    hr: c.HRESULT,
) !ControllerForMode {
    std.debug.assert(capability == .direct or capability == .server);
    std.debug.assert(self.controller_for_capability == capability);
    if (hr < 0) return switch (capability) {
        .direct => error.SetAccessibilityRelationFailed,
        .server => error.SetAccessibilityRelationServerFailed,
        .unknown, .unsupported => unreachable,
    };
    return switch (capability) {
        .direct => .direct,
        .server => .server,
        .unknown, .unsupported => unreachable,
    };
}

/// Resolve the first server attempt after direct annotation was conclusively
/// rejected. Only E_INVALIDARG from both documented paths means the relation
/// is unsupported; operational failures keep the cached server selection.
fn finishProbedServerControllerFor(
    self: *Accessibility,
    server_hr: c.HRESULT,
) !ControllerForMode {
    std.debug.assert(self.controller_for_capability == .server);
    if (server_hr >= 0) return .server;
    if (server_hr == c.E_INVALIDARG) {
        self.controller_for_capability = .unsupported;
        return .unavailable;
    }
    return error.SetAccessibilityRelationServerFailed;
}

fn setControllerForDirect(
    service: *c.IAccPropServices,
    target: Target,
    page_provider: *c.IRawElementProviderSimple,
) !c.HRESULT {
    const array = c.SafeArrayCreateVector(c.VT_UNKNOWN, 0, 1) orelse
        return error.CreateAccessibilityRelationFailed;
    var array_owned = true;
    errdefer {
        if (array_owned) _ = c.SafeArrayDestroy(array);
    }

    var index: c.LONG = 0;
    if (c.SafeArrayPutElement(array, &index, page_provider) < 0)
        return error.SetAccessibilityRelationElementFailed;

    var value: c.VARIANT = std.mem.zeroes(c.VARIANT);
    value.unnamed_0.unnamed_0.vt = c.VT_ARRAY | c.VT_UNKNOWN;
    value.unnamed_0.unnamed_0.unnamed_0.parray = array;
    array_owned = false;
    defer _ = c.VariantClear(&value);

    return call(service, "SetHwndProp", .{
        target.hwnd,
        targetObjectId(target),
        targetChildId(target),
        controller_for_property,
        value,
    });
}

fn setControllerForServer(
    alloc: std.mem.Allocator,
    service: *c.IAccPropServices,
    target: Target,
    page_provider: *c.IRawElementProviderSimple,
) !c.HRESULT {
    // The immutable server owns one page-provider reference while the
    // IAccPropServices registration retains it. ClearHwndProps releases both.
    const server_annotation = try ControllerForServer.create(
        alloc,
        page_provider,
    );
    defer _ = ControllerForServer.release(&server_annotation.interface);
    var property = controller_for_property;
    return call(service, "SetHwndPropServer", .{
        target.hwnd,
        targetObjectId(target),
        targetChildId(target),
        &property,
        1,
        &server_annotation.interface,
        c.ANNO_THIS,
    });
}

pub const ControllerForMode = enum { unavailable, direct, server };

pub fn clearControllerFor(self: *Accessibility, target: Target) void {
    const service = self.service orelse return;
    validateTarget(target) catch return;
    var property = controller_for_property;
    _ = call(service, "ClearHwndProps", .{
        target.hwnd,
        targetObjectId(target),
        targetChildId(target),
        &property,
        1,
    });
}

/// Read the name through the same public MSAA proxy used by assistive
/// technology. Primarily useful for native integration verification.
pub fn readName(alloc: std.mem.Allocator, hwnd: c.HWND) ![]u8 {
    return readNameTarget(alloc, .hwndClient(hwnd));
}

pub fn readNameTarget(alloc: std.mem.Allocator, target: Target) ![]u8 {
    try validateTarget(target);
    var raw: ?*anyopaque = null;
    const object_hr = c.AccessibleObjectFromWindow(
        target.hwnd,
        targetObjectId(target),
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
    child.unnamed_0.unnamed_0.unnamed_0.lVal = target.child_id;
    var name: c.BSTR = null;
    const name_hr = call(accessible, "get_accName", .{ child, &name });
    if (name_hr < 0 or name == null) return error.GetAccessibleNameFailed;
    defer c.SysFreeString(name);
    return std.unicode.utf16LeToUtf8Alloc(alloc, name[0..c.SysStringLen(name)]);
}

pub fn notifyNameChanged(hwnd: c.HWND) void {
    notifyTarget(c.EVENT_OBJECT_NAMECHANGE, .hwndClient(hwnd));
}

pub fn notifyNameChangedTarget(target: Target) void {
    notifyTarget(c.EVENT_OBJECT_NAMECHANGE, target);
}

pub fn notifyDescriptionChanged(hwnd: c.HWND) void {
    notifyTarget(c.EVENT_OBJECT_DESCRIPTIONCHANGE, .hwndClient(hwnd));
}

pub fn notifyDescriptionChangedTarget(target: Target) void {
    notifyTarget(c.EVENT_OBJECT_DESCRIPTIONCHANGE, target);
}

pub fn notifyFocus(hwnd: c.HWND) void {
    notifyTarget(c.EVENT_OBJECT_FOCUS, .hwndClient(hwnd));
}

pub fn notifyFocusTarget(target: Target) void {
    notifyTarget(c.EVENT_OBJECT_FOCUS, target);
}

pub fn notifyReorder(hwnd: c.HWND) void {
    notifyTarget(c.EVENT_OBJECT_REORDER, .hwndClient(hwnd));
}

pub fn notifyReorderTarget(target: Target) void {
    notifyTarget(c.EVENT_OBJECT_REORDER, target);
}

pub fn notifySelection(hwnd: c.HWND) void {
    notifyTarget(c.EVENT_OBJECT_SELECTION, .hwndClient(hwnd));
}

pub fn notifySelectionTarget(target: Target) void {
    notifyTarget(c.EVENT_OBJECT_SELECTION, target);
}

pub fn notifyStateChanged(hwnd: c.HWND) void {
    notifyTarget(c.EVENT_OBJECT_STATECHANGE, .hwndClient(hwnd));
}

pub fn notifyStateChangedTarget(target: Target) void {
    notifyTarget(c.EVENT_OBJECT_STATECHANGE, target);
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

fn notifyTarget(event: c.DWORD, target: Target) void {
    validateTarget(target) catch return;
    c.NotifyWinEvent(event, target.hwnd, target.object_id, target.child_id);
}

fn validateTarget(target: Target) !void {
    if (target.hwnd == null or c.IsWindow(target.hwnd) == 0)
        return error.InvalidAccessibilityWindow;
    if (target.child_id < c.CHILDID_SELF) return error.InvalidAccessibilityChild;
}

fn targetObjectId(target: Target) c.DWORD {
    return @bitCast(target.object_id);
}

fn targetChildId(target: Target) c.DWORD {
    return @bitCast(target.child_id);
}

const ControllerForServer = struct {
    interface: c.IAccPropServer = .{
        .lpVtbl = @constCast(&vtable),
    },
    ref_count: std.atomic.Value(c.ULONG) = .init(1),
    alloc: std.mem.Allocator,
    page_provider: *c.IRawElementProviderSimple,

    fn create(
        alloc: std.mem.Allocator,
        page_provider: *c.IRawElementProviderSimple,
    ) !*ControllerForServer {
        const self = try alloc.create(ControllerForServer);
        self.* = .{
            .alloc = alloc,
            .page_provider = page_provider,
        };
        _ = call(page_provider, "AddRef", .{});
        return self;
    }

    fn fromInterface(this: [*c]c.IAccPropServer) *ControllerForServer {
        return @fieldParentPtr(
            "interface",
            @as(*c.IAccPropServer, @ptrCast(this)),
        );
    }

    fn queryInterface(
        this: [*c]c.IAccPropServer,
        riid: [*c]const c.GUID,
        output: [*c]?*anyopaque,
    ) callconv(.c) c.HRESULT {
        if (output == null) return c.E_POINTER;
        output[0] = null;
        if (riid == null) return c.E_POINTER;
        if (!guidEqual(riid, &iid_unknown) and
            !guidEqual(riid, &iid_acc_prop_server)) return c.E_NOINTERFACE;
        output[0] = @ptrCast(this);
        _ = addRef(this);
        return c.S_OK;
    }

    fn addRef(this: [*c]c.IAccPropServer) callconv(.c) c.ULONG {
        const self = fromInterface(this);
        return self.ref_count.fetchAdd(1, .monotonic) + 1;
    }

    fn release(this: [*c]c.IAccPropServer) callconv(.c) c.ULONG {
        const self = fromInterface(this);
        const previous = self.ref_count.fetchSub(1, .release);
        std.debug.assert(previous > 0);
        if (previous != 1) return previous - 1;
        _ = self.ref_count.load(.acquire);
        _ = call(self.page_provider, "Release", .{});
        self.alloc.destroy(self);
        return 0;
    }

    fn getPropValue(
        this: [*c]c.IAccPropServer,
        _: [*c]const c.BYTE,
        _: c.DWORD,
        property: c.MSAAPROPID,
        output: [*c]c.VARIANT,
        has_property: [*c]c.BOOL,
    ) callconv(.c) c.HRESULT {
        if (output != null) output[0] = std.mem.zeroes(c.VARIANT);
        if (has_property != null) has_property[0] = 0;
        if (output == null or has_property == null) return c.E_POINTER;
        if (!guidEqual(&property, &controller_for_property)) return c.S_OK;

        const array = c.SafeArrayCreateVector(c.VT_UNKNOWN, 0, 1) orelse
            return c.E_OUTOFMEMORY;
        var index: c.LONG = 0;
        const put_hr = c.SafeArrayPutElement(
            array,
            &index,
            fromInterface(this).page_provider,
        );
        if (put_hr < 0) {
            _ = c.SafeArrayDestroy(array);
            return put_hr;
        }
        output[0].unnamed_0.unnamed_0.vt = c.VT_ARRAY | c.VT_UNKNOWN;
        output[0].unnamed_0.unnamed_0.unnamed_0.parray = array;
        has_property[0] = 1;
        return c.S_OK;
    }

    const vtable: c.IAccPropServerVtbl = .{
        .QueryInterface = queryInterface,
        .AddRef = addRef,
        .Release = release,
        .GetPropValue = getPropValue,
    };
};

const iid_unknown: c.GUID = .{
    .Data1 = 0x00000000,
    .Data2 = 0x0000,
    .Data3 = 0x0000,
    .Data4 = .{ 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
};

fn guidEqual(a: [*c]const c.GUID, b: *const c.GUID) bool {
    return std.mem.eql(u8, std.mem.asBytes(&a[0]), std.mem.asBytes(b));
}

inline fn call(
    object: anytype,
    comptime method: []const u8,
    args: anytype,
) @TypeOf(@call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args)) {
    return @call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args);
}

test "Win32 accessibility stable IDs are nonzero and process-monotonic" {
    const first = allocateStableId();
    const second = allocateStableId();
    try std.testing.expect(first != 0);
    try std.testing.expect(second > first);
}

test "Win32 accessibility UIA ControllerFor fallback capability is conclusive" {
    const testing = std.testing;

    var accessibility: Accessibility = .{
        .controller_for_capability = .server,
    };
    try testing.expectError(
        error.SetAccessibilityRelationServerFailed,
        accessibility.finishProbedServerControllerFor(c.E_FAIL),
    );
    try testing.expectEqual(
        ControllerForCapability.server,
        accessibility.controller_for_capability,
    );

    try testing.expectEqual(
        ControllerForMode.server,
        try accessibility.finishProbedServerControllerFor(c.S_OK),
    );
    try testing.expectEqual(
        ControllerForCapability.server,
        accessibility.controller_for_capability,
    );

    accessibility.controller_for_capability = .server;
    try testing.expectEqual(
        ControllerForMode.unavailable,
        try accessibility.finishProbedServerControllerFor(c.E_INVALIDARG),
    );
    try testing.expectEqual(
        ControllerForCapability.unsupported,
        accessibility.controller_for_capability,
    );

    accessibility.controller_for_capability = .direct;
    try testing.expectError(
        error.SetAccessibilityRelationFailed,
        accessibility.finishCachedControllerFor(.direct, c.E_INVALIDARG),
    );
    try testing.expectEqual(
        ControllerForCapability.direct,
        accessibility.controller_for_capability,
    );

    accessibility.controller_for_capability = .server;
    try testing.expectError(
        error.SetAccessibilityRelationServerFailed,
        accessibility.finishCachedControllerFor(.server, c.E_INVALIDARG),
    );
    try testing.expectEqual(
        ControllerForCapability.server,
        accessibility.controller_for_capability,
    );
}

test "Win32 accessibility UIA ControllerFor server initializes COM outputs" {
    const testing = std.testing;
    var server: ControllerForServer = .{
        .alloc = undefined,
        .page_provider = undefined,
    };

    var output_marker: u8 = 0;
    var output: ?*anyopaque = @ptrCast(&output_marker);
    try testing.expectEqual(c.E_POINTER, call(&server.interface, "QueryInterface", .{
        null,
        &output,
    }));
    try testing.expect(output == null);
    try testing.expectEqual(@as(c.ULONG, 1), server.ref_count.load(.acquire));

    const unsupported: c.GUID = std.mem.zeroes(c.GUID);
    output = @ptrCast(&output_marker);
    try testing.expectEqual(c.E_NOINTERFACE, call(&server.interface, "QueryInterface", .{
        &unsupported,
        &output,
    }));
    try testing.expect(output == null);
    try testing.expectEqual(@as(c.ULONG, 1), server.ref_count.load(.acquire));

    try testing.expectEqual(c.S_OK, call(&server.interface, "QueryInterface", .{
        &iid_unknown,
        &output,
    }));
    try testing.expect(output == @as(?*anyopaque, @ptrCast(&server.interface)));
    try testing.expectEqual(@as(c.ULONG, 2), server.ref_count.load(.acquire));
    try testing.expectEqual(@as(c.ULONG, 1), call(&server.interface, "Release", .{}));

    var value: c.VARIANT = std.mem.zeroes(c.VARIANT);
    value.unnamed_0.unnamed_0.vt = c.VT_I4;
    value.unnamed_0.unnamed_0.unnamed_0.lVal = 42;
    try testing.expectEqual(c.E_POINTER, call(&server.interface, "GetPropValue", .{
        null,
        0,
        controller_for_property,
        &value,
        null,
    }));
    try testing.expectEqual(@as(c.VARTYPE, c.VT_EMPTY), value.unnamed_0.unnamed_0.vt);

    var has_property: c.BOOL = 1;
    try testing.expectEqual(c.E_POINTER, call(&server.interface, "GetPropValue", .{
        null,
        0,
        controller_for_property,
        null,
        &has_property,
    }));
    try testing.expectEqual(@as(c.BOOL, 0), has_property);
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
    const first_item = try Target.tabItem(null, 0);
    try testing.expectEqual(@as(c.LONG, 1), first_item.child_id);
    try testing.expectError(
        error.InvalidAccessibilityChild,
        Target.tabItem(null, std.math.maxInt(usize)),
    );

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
