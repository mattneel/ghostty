//! Detachable UI Automation fragment provider for one Win32 tab page.
//!
//! Provider objects retain only immutable `UiaChromeModel` snapshots and
//! scalar element keys. They never retain a Tab, Window, Surface, split-tree,
//! or layout pointer, so client-held COM references remain safe after the live
//! page owner detaches.

const UiaChromeProvider = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Model = @import("UiaChromeModel.zig");
const c = @import("../../os/windows/c.zig").c;

const iid_unknown: c.GUID = .{
    .Data1 = 0x00000000,
    .Data2 = 0x0000,
    .Data3 = 0x0000,
    .Data4 = .{ 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
};
const iid_raw_element_provider_simple: c.GUID = .{
    .Data1 = 0xd6dd68d1,
    .Data2 = 0x86fd,
    .Data3 = 0x4332,
    .Data4 = .{ 0x86, 0x66, 0x9a, 0xbe, 0xde, 0xa2, 0xd2, 0x4c },
};
const iid_raw_element_provider_fragment: c.GUID = .{
    .Data1 = 0xf7063da8,
    .Data2 = 0x8359,
    .Data3 = 0x439c,
    .Data4 = .{ 0x92, 0x97, 0xbb, 0xc5, 0x29, 0x9a, 0x7d, 0x87 },
};
const iid_raw_element_provider_fragment_root: c.GUID = .{
    .Data1 = 0x620ce2a5,
    .Data2 = 0xab8f,
    .Data3 = 0x40a9,
    .Data4 = .{ 0x86, 0xcb, 0xde, 0x3c, 0x75, 0x59, 0x9b, 0x58 },
};
const iid_raw_element_provider_hwnd_override: c.GUID = .{
    .Data1 = 0x1d5df27c,
    .Data2 = 0x8947,
    .Data3 = 0x4425,
    .Data4 = .{ 0xb8, 0xd9, 0x79, 0x78, 0x7b, 0xb4, 0x60, 0xb8 },
};
const iid_raw_element_provider_advise_events: c.GUID = .{
    .Data1 = 0xa407b27b,
    .Data2 = 0x0f6d,
    .Data3 = 0x4427,
    .Data4 = .{ 0x92, 0x92, 0x47, 0x3c, 0x7b, 0xf9, 0x32, 0x58 },
};

const control_type_property_id: c.PROPERTYID = 30003;
const name_property_id: c.PROPERTYID = 30005;
const bounding_rectangle_property_id: c.PROPERTYID = 30001;
const has_keyboard_focus_property_id: c.PROPERTYID = 30008;
const is_keyboard_focusable_property_id: c.PROPERTYID = 30009;
const is_enabled_property_id: c.PROPERTYID = 30010;
const automation_id_property_id: c.PROPERTYID = 30011;
const class_name_property_id: c.PROPERTYID = 30012;
const is_control_element_property_id: c.PROPERTYID = 30016;
const is_content_element_property_id: c.PROPERTYID = 30017;
const native_window_handle_property_id: c.PROPERTYID = 30020;
const is_offscreen_property_id: c.PROPERTYID = 30022;
const orientation_property_id: c.PROPERTYID = 30023;
const provider_description_property_id: c.PROPERTYID = 30107;

const group_control_type_id: c.LONG = 50026;
const thumb_control_type_id: c.LONG = 50027;
const pane_control_type_id: c.LONG = 50033;

const uia_e_element_not_available: c.HRESULT = @bitCast(@as(u32, c.UIA_E_ELEMENTNOTAVAILABLE));
const uia_e_not_supported: c.HRESULT = @bitCast(@as(u32, c.UIA_E_NOTSUPPORTED));
const rpc_e_wrong_thread: c.HRESULT = @bitCast(@as(u32, 0x8001010e));

const root_class_name = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyTabPage");
const group_class_name = std.unicode.utf8ToUtf16LeStringLiteral("GhosttySplitGroup");
const pane_class_name = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyTerminalPane");
const divider_class_name = std.unicode.utf8ToUtf16LeStringLiteral("GhosttySplitDivider");
const provider_description = std.unicode.utf8ToUtf16LeStringLiteral(
    "Ghostty Win32 UI Automation tab-page fragment provider",
);

simple: c.IRawElementProviderSimple = .{ .lpVtbl = @constCast(&root_simple_vtable) },
fragment: c.IRawElementProviderFragment = .{ .lpVtbl = @constCast(&root_fragment_vtable) },
fragment_root: c.IRawElementProviderFragmentRoot = .{
    .lpVtbl = @constCast(&fragment_root_vtable),
},
hwnd_override: c.IRawElementProviderHwndOverride = .{
    .lpVtbl = @constCast(&hwnd_override_vtable),
},
advise_events: c.IRawElementProviderAdviseEvents = .{
    .lpVtbl = @constCast(&advise_events_vtable),
},
ref_count: std.atomic.Value(c.ULONG) = .init(1),
alloc: Allocator,
ui_thread_id: c.DWORD,
hwnd: c.HWND,
provider_id: u64,
current: ?*Model.Shared,
detached: bool = false,

pub fn create(alloc: Allocator, initial: *Model.Shared) Allocator.Error!*UiaChromeProvider {
    const self = try alloc.create(UiaChromeProvider);
    initial.addRef();
    self.* = .{
        .alloc = alloc,
        .ui_thread_id = c.GetCurrentThreadId(),
        .hwnd = hwndFromInt(initial.value.root.hwnd),
        .provider_id = initial.value.provider_id,
        .current = initial,
    };
    return self;
}

pub fn simpleProvider(self: *UiaChromeProvider) *c.IRawElementProviderSimple {
    return &self.simple;
}

pub fn fragmentProvider(self: *UiaChromeProvider) *c.IRawElementProviderFragment {
    return &self.fragment;
}

pub fn fragmentRootProvider(self: *UiaChromeProvider) *c.IRawElementProviderFragmentRoot {
    return &self.fragment_root;
}

pub fn hwndOverrideProvider(self: *UiaChromeProvider) *c.IRawElementProviderHwndOverride {
    return &self.hwnd_override;
}

pub fn adviseEventsProvider(self: *UiaChromeProvider) *c.IRawElementProviderAdviseEvents {
    return &self.advise_events;
}

pub fn addRef(self: *UiaChromeProvider) void {
    _ = providerAddRef(self);
}

pub fn release(self: *UiaChromeProvider) void {
    _ = providerRelease(self);
}

/// Atomically replace the current complete immutable value. Callers retain
/// their own reference; the provider acquires exactly one publication ref.
pub fn publish(self: *UiaChromeProvider, next: *Model.Shared) c.HRESULT {
    if (!self.isUiThread()) return rpc_e_wrong_thread;
    if (self.detached) return uia_e_element_not_available;
    if (next.value.provider_id != self.provider_id or
        next.value.root.hwnd != @intFromPtr(self.hwnd))
    {
        return c.E_INVALIDARG;
    }
    const previous = self.current orelse return uia_e_element_not_available;
    if (previous == next) return c.S_FALSE;
    // Reentrant event/action guards compare revisions after external calls.
    // A distinct value must therefore advance the revision, never replace the
    // current model under the same revision identity.
    if (next.value.revision <= previous.value.revision) return c.E_INVALIDARG;
    next.addRef();
    self.current = next;
    previous.release();
    return c.S_OK;
}

/// Return a handled result only for the UIA root object id. All other object
/// requests continue through the page HWND's existing default/MSAA path.
pub fn wmGetObject(
    self: *UiaChromeProvider,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) ?c.LRESULT {
    if (!self.isUiThread() or self.detached or lparam != c.UiaRootObjectId)
        return null;
    return c.UiaReturnRawElementProvider(self.hwnd, wparam, lparam, &self.simple);
}

/// Clear all owner-visible state before asking UIAutomationCore to disconnect.
/// Retained children keep only this now-detached allocation alive.
pub fn detach(self: *UiaChromeProvider) void {
    std.debug.assert(self.isUiThread());
    if (self.detached) return;
    self.detached = true;
    const hwnd = self.hwnd;
    self.hwnd = null;
    const previous = self.current;
    self.current = null;
    if (previous) |snapshot| snapshot.release();
    if (hwnd != null) {
        _ = c.UiaReturnRawElementProvider(hwnd, 0, 0, null);
        _ = c.UiaDisconnectProvider(&self.simple);
    }
}

fn isUiThread(self: *const UiaChromeProvider) bool {
    return c.GetCurrentThreadId() == self.ui_thread_id;
}

fn acquireCurrent(self: *UiaChromeProvider, output: *?*Model.Shared) c.HRESULT {
    output.* = null;
    if (!self.isUiThread()) return rpc_e_wrong_thread;
    if (self.detached) return uia_e_element_not_available;
    const snapshot = self.current orelse return uia_e_element_not_available;
    snapshot.addRef();
    output.* = snapshot;
    return c.S_OK;
}

fn destroy(self: *UiaChromeProvider) void {
    std.debug.assert(self.ref_count.load(.acquire) == 0);
    std.debug.assert(self.detached);
    std.debug.assert(self.current == null);
    std.debug.assert(self.hwnd == null);
    const alloc = self.alloc;
    self.* = undefined;
    alloc.destroy(self);
}

fn providerAddRef(self: *UiaChromeProvider) c.ULONG {
    return self.ref_count.fetchAdd(1, .monotonic) + 1;
}

fn providerRelease(self: *UiaChromeProvider) c.ULONG {
    const previous = self.ref_count.fetchSub(1, .release);
    std.debug.assert(previous > 0);
    if (previous != 1) return previous - 1;
    _ = self.ref_count.load(.acquire);
    self.destroy();
    return 0;
}

const ChromeElement = struct {
    simple: c.IRawElementProviderSimple = .{ .lpVtbl = @constCast(&element_simple_vtable) },
    fragment: c.IRawElementProviderFragment = .{ .lpVtbl = @constCast(&element_fragment_vtable) },
    ref_count: std.atomic.Value(c.ULONG) = .init(1),
    alloc: Allocator,
    owner: *UiaChromeProvider,
    key: Model.NodeKey,

    fn create(
        alloc: Allocator,
        owner: *UiaChromeProvider,
        key: Model.NodeKey,
    ) Allocator.Error!*ChromeElement {
        const self = try alloc.create(ChromeElement);
        _ = providerAddRef(owner);
        self.* = .{ .alloc = alloc, .owner = owner, .key = key };
        return self;
    }

    fn destroy(self: *ChromeElement) void {
        std.debug.assert(self.ref_count.load(.acquire) == 0);
        const alloc = self.alloc;
        const owner = self.owner;
        self.* = undefined;
        alloc.destroy(self);
        _ = providerRelease(owner);
    }

    fn addRef(self: *ChromeElement) c.ULONG {
        return self.ref_count.fetchAdd(1, .monotonic) + 1;
    }

    fn release(self: *ChromeElement) c.ULONG {
        const previous = self.ref_count.fetchSub(1, .release);
        std.debug.assert(previous > 0);
        if (previous != 1) return previous - 1;
        _ = self.ref_count.load(.acquire);
        self.destroy();
        return 0;
    }

    fn acquireResolved(
        self: *ChromeElement,
        shared_output: *?*Model.Shared,
        index_output: *u32,
    ) c.HRESULT {
        const hr = self.owner.acquireCurrent(shared_output);
        if (hr < 0) return hr;
        const shared = shared_output.*.?;
        index_output.* = shared.value.resolve(self.key) orelse {
            shared_output.* = null;
            shared.release();
            return uia_e_element_not_available;
        };
        return c.S_OK;
    }
};

fn rootQueryInterface(
    this: *UiaChromeProvider,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    if (riid == null) return c.E_POINTER;
    if (guidEqual(riid, &iid_unknown) or
        guidEqual(riid, &iid_raw_element_provider_simple))
    {
        output[0] = &this.simple;
    } else if (guidEqual(riid, &iid_raw_element_provider_fragment)) {
        output[0] = &this.fragment;
    } else if (guidEqual(riid, &iid_raw_element_provider_fragment_root)) {
        output[0] = &this.fragment_root;
    } else if (guidEqual(riid, &iid_raw_element_provider_hwnd_override)) {
        output[0] = &this.hwnd_override;
    } else if (guidEqual(riid, &iid_raw_element_provider_advise_events)) {
        output[0] = &this.advise_events;
    } else {
        return c.E_NOINTERFACE;
    }
    _ = providerAddRef(this);
    return c.S_OK;
}

fn elementQueryInterface(
    this: *ChromeElement,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    if (riid == null) return c.E_POINTER;
    if (guidEqual(riid, &iid_unknown) or
        guidEqual(riid, &iid_raw_element_provider_simple))
    {
        output[0] = &this.simple;
    } else if (guidEqual(riid, &iid_raw_element_provider_fragment)) {
        output[0] = &this.fragment;
    } else {
        return c.E_NOINTERFACE;
    }
    _ = this.addRef();
    return c.S_OK;
}

fn rootSimpleQueryInterface(
    this: [*c]c.IRawElementProviderSimple,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    return rootQueryInterface(fromRootSimple(this), riid, output);
}

fn rootSimpleAddRef(this: [*c]c.IRawElementProviderSimple) callconv(.c) c.ULONG {
    return providerAddRef(fromRootSimple(this));
}

fn rootSimpleRelease(this: [*c]c.IRawElementProviderSimple) callconv(.c) c.ULONG {
    return providerRelease(fromRootSimple(this));
}

fn rootFragmentQueryInterface(
    this: [*c]c.IRawElementProviderFragment,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    return rootQueryInterface(fromRootFragment(this), riid, output);
}

fn rootFragmentAddRef(this: [*c]c.IRawElementProviderFragment) callconv(.c) c.ULONG {
    return providerAddRef(fromRootFragment(this));
}

fn rootFragmentRelease(this: [*c]c.IRawElementProviderFragment) callconv(.c) c.ULONG {
    return providerRelease(fromRootFragment(this));
}

fn fragmentRootQueryInterface(
    this: [*c]c.IRawElementProviderFragmentRoot,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    return rootQueryInterface(fromFragmentRoot(this), riid, output);
}

fn fragmentRootAddRef(this: [*c]c.IRawElementProviderFragmentRoot) callconv(.c) c.ULONG {
    return providerAddRef(fromFragmentRoot(this));
}

fn fragmentRootRelease(this: [*c]c.IRawElementProviderFragmentRoot) callconv(.c) c.ULONG {
    return providerRelease(fromFragmentRoot(this));
}

fn hwndOverrideQueryInterface(
    this: [*c]c.IRawElementProviderHwndOverride,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    return rootQueryInterface(fromHwndOverride(this), riid, output);
}

fn hwndOverrideAddRef(this: [*c]c.IRawElementProviderHwndOverride) callconv(.c) c.ULONG {
    return providerAddRef(fromHwndOverride(this));
}

fn hwndOverrideRelease(this: [*c]c.IRawElementProviderHwndOverride) callconv(.c) c.ULONG {
    return providerRelease(fromHwndOverride(this));
}

fn adviseQueryInterface(
    this: [*c]c.IRawElementProviderAdviseEvents,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    return rootQueryInterface(fromAdviseEvents(this), riid, output);
}

fn adviseAddRef(this: [*c]c.IRawElementProviderAdviseEvents) callconv(.c) c.ULONG {
    return providerAddRef(fromAdviseEvents(this));
}

fn adviseRelease(this: [*c]c.IRawElementProviderAdviseEvents) callconv(.c) c.ULONG {
    return providerRelease(fromAdviseEvents(this));
}

fn elementSimpleQueryInterface(
    this: [*c]c.IRawElementProviderSimple,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    return elementQueryInterface(fromElementSimple(this), riid, output);
}

fn elementSimpleAddRef(this: [*c]c.IRawElementProviderSimple) callconv(.c) c.ULONG {
    return fromElementSimple(this).addRef();
}

fn elementSimpleRelease(this: [*c]c.IRawElementProviderSimple) callconv(.c) c.ULONG {
    return fromElementSimple(this).release();
}

fn elementFragmentQueryInterface(
    this: [*c]c.IRawElementProviderFragment,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    return elementQueryInterface(fromElementFragment(this), riid, output);
}

fn elementFragmentAddRef(this: [*c]c.IRawElementProviderFragment) callconv(.c) c.ULONG {
    return fromElementFragment(this).addRef();
}

fn elementFragmentRelease(this: [*c]c.IRawElementProviderFragment) callconv(.c) c.ULONG {
    return fromElementFragment(this).release();
}

fn getProviderOptions(output: [*c]c.ProviderOptions) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = c.ProviderOptions_ServerSideProvider |
        c.ProviderOptions_UseComThreading;
    return c.S_OK;
}

fn rootSimpleGetProviderOptions(
    _: [*c]c.IRawElementProviderSimple,
    output: [*c]c.ProviderOptions,
) callconv(.c) c.HRESULT {
    return getProviderOptions(output);
}

fn elementSimpleGetProviderOptions(
    _: [*c]c.IRawElementProviderSimple,
    output: [*c]c.ProviderOptions,
) callconv(.c) c.HRESULT {
    return getProviderOptions(output);
}

fn rootSimpleGetPatternProvider(
    this: [*c]c.IRawElementProviderSimple,
    _: c.PATTERNID,
    output: [*c]?*c.IUnknown,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    var shared: ?*Model.Shared = null;
    const hr = fromRootSimple(this).acquireCurrent(&shared);
    if (hr < 0) return hr;
    shared.?.release();
    return c.S_OK;
}

fn elementSimpleGetPatternProvider(
    this: [*c]c.IRawElementProviderSimple,
    _: c.PATTERNID,
    output: [*c]?*c.IUnknown,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    var shared: ?*Model.Shared = null;
    var index: u32 = 0;
    const hr = fromElementSimple(this).acquireResolved(&shared, &index);
    if (hr < 0) return hr;
    shared.?.release();
    return c.S_OK;
}

fn rootSimpleGetPropertyValue(
    this: [*c]c.IRawElementProviderSimple,
    property_id: c.PROPERTYID,
    output: [*c]c.VARIANT,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = std.mem.zeroes(c.VARIANT);
    const self = fromRootSimple(this);
    var shared: ?*Model.Shared = null;
    const hr = self.acquireCurrent(&shared);
    if (hr < 0) return hr;
    defer shared.?.release();
    const root = shared.?.value.root;
    return switch (property_id) {
        bounding_rectangle_property_id => setRect(output, root.bounds),
        control_type_property_id => setI4(output, pane_control_type_id),
        name_property_id => setBstr(output, root.name),
        has_keyboard_focus_property_id,
        is_keyboard_focusable_property_id,
        => setBoolResult(output, false),
        is_enabled_property_id => setBoolResult(output, true),
        automation_id_property_id => setBstr(output, root.automation_id),
        class_name_property_id => setBstr(output, root_class_name),
        is_control_element_property_id,
        is_content_element_property_id,
        => setBoolResult(output, true),
        native_window_handle_property_id => setI4(
            output,
            @bitCast(@as(u32, @truncate(root.hwnd))),
        ),
        is_offscreen_property_id => setBoolResult(output, root.offscreen),
        provider_description_property_id => setBstr(output, provider_description),
        else => c.S_OK,
    };
}

fn elementSimpleGetPropertyValue(
    this: [*c]c.IRawElementProviderSimple,
    property_id: c.PROPERTYID,
    output: [*c]c.VARIANT,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = std.mem.zeroes(c.VARIANT);
    const self = fromElementSimple(this);
    var shared: ?*Model.Shared = null;
    var index: u32 = 0;
    const hr = self.acquireResolved(&shared, &index);
    if (hr < 0) return hr;
    defer shared.?.release();
    const node = shared.?.value.nodes[index];
    return switch (property_id) {
        bounding_rectangle_property_id => setRect(output, node.bounds),
        control_type_property_id => setI4(output, switch (node.kind) {
            .split_group => group_control_type_id,
            .pane => pane_control_type_id,
            .divider => thumb_control_type_id,
        }),
        name_property_id => if (node.kind == .divider)
            c.S_OK
        else
            setBstr(output, node.name),
        has_keyboard_focus_property_id => setBoolResult(
            output,
            node.kind == .pane and node.target.pane.focused,
        ),
        is_keyboard_focusable_property_id => setBoolResult(output, node.kind == .pane),
        is_enabled_property_id => setBoolResult(output, node.enabled),
        automation_id_property_id => setBstr(output, node.automation_id),
        class_name_property_id => setBstr(output, switch (node.kind) {
            .split_group => group_class_name,
            .pane => pane_class_name,
            .divider => divider_class_name,
        }),
        is_control_element_property_id => setBoolResult(output, node.isControl()),
        is_content_element_property_id => setBoolResult(output, node.isContent()),
        is_offscreen_property_id => setBoolResult(output, node.offscreen),
        orientation_property_id => switch (node.kind) {
            .pane => c.S_OK,
            .split_group => setI4(output, orientationValue(node.target.split_group.orientation)),
            .divider => setI4(output, orientationValue(node.target.divider.orientation)),
        },
        provider_description_property_id => setBstr(output, provider_description),
        else => c.S_OK,
    };
}

fn rootSimpleGetHostRawElementProvider(
    this: [*c]c.IRawElementProviderSimple,
    output: [*c]?*c.IRawElementProviderSimple,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromRootSimple(this);
    var shared: ?*Model.Shared = null;
    const hr = self.acquireCurrent(&shared);
    if (hr < 0) return hr;
    defer shared.?.release();
    const hwnd = hwndFromInt(shared.?.value.root.hwnd);
    if (c.IsWindow(hwnd) == 0) return uia_e_element_not_available;
    return c.UiaHostProviderFromHwnd(hwnd, output);
}

fn elementSimpleGetHostRawElementProvider(
    this: [*c]c.IRawElementProviderSimple,
    output: [*c]?*c.IRawElementProviderSimple,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromElementSimple(this);
    var shared: ?*Model.Shared = null;
    var index: u32 = 0;
    const hr = self.acquireResolved(&shared, &index);
    if (hr < 0) return hr;
    defer shared.?.release();
    const node = shared.?.value.nodes[index];
    if (node.kind != .pane) return c.S_OK;
    const hwnd = hwndFromInt(node.target.pane.host_hwnd);
    if (c.IsWindow(hwnd) == 0) return uia_e_element_not_available;
    return c.UiaHostProviderFromHwnd(hwnd, output);
}

fn rootFragmentNavigate(
    this: [*c]c.IRawElementProviderFragment,
    direction: c.NavigateDirection,
    output: [*c]?*c.IRawElementProviderFragment,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const model_direction = navigationDirection(direction) orelse return c.E_INVALIDARG;
    const self = fromRootFragment(this);
    var shared: ?*Model.Shared = null;
    const hr = self.acquireCurrent(&shared);
    if (hr < 0) return hr;
    defer shared.?.release();
    const result = shared.?.value.navigate(.root, model_direction) orelse return c.S_OK;
    return returnFragment(self, &shared.?.value, result, output);
}

fn elementFragmentNavigate(
    this: [*c]c.IRawElementProviderFragment,
    direction: c.NavigateDirection,
    output: [*c]?*c.IRawElementProviderFragment,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const model_direction = navigationDirection(direction) orelse return c.E_INVALIDARG;
    const self = fromElementFragment(this);
    var shared: ?*Model.Shared = null;
    var index: u32 = 0;
    const hr = self.acquireResolved(&shared, &index);
    if (hr < 0) return hr;
    defer shared.?.release();
    const result = shared.?.value.navigate(.{ .node = index }, model_direction) orelse
        return c.S_OK;
    return returnFragment(self.owner, &shared.?.value, result, output);
}

fn rootFragmentGetRuntimeId(
    this: [*c]c.IRawElementProviderFragment,
    output: [*c]?*c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    var shared: ?*Model.Shared = null;
    const hr = fromRootFragment(this).acquireCurrent(&shared);
    if (hr < 0) return hr;
    shared.?.release();
    // The HWND-hosted page root deliberately lets its host runtime ID remain
    // authoritative.
    return c.S_OK;
}

fn elementFragmentGetRuntimeId(
    this: [*c]c.IRawElementProviderFragment,
    output: [*c]?*c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromElementFragment(this);
    var shared: ?*Model.Shared = null;
    var index: u32 = 0;
    const hr = self.acquireResolved(&shared, &index);
    if (hr < 0) return hr;
    defer shared.?.release();
    const id = shared.?.value.runtimeId(index) orelse return uia_e_element_not_available;
    return setRuntimeId(output, id);
}

fn rootFragmentGetBoundingRectangle(
    this: [*c]c.IRawElementProviderFragment,
    output: [*c]c.UiaRect,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = std.mem.zeroes(c.UiaRect);
    var shared: ?*Model.Shared = null;
    const hr = fromRootFragment(this).acquireCurrent(&shared);
    if (hr < 0) return hr;
    defer shared.?.release();
    output[0] = toUiaRect(shared.?.value.root.bounds);
    return c.S_OK;
}

fn elementFragmentGetBoundingRectangle(
    this: [*c]c.IRawElementProviderFragment,
    output: [*c]c.UiaRect,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = std.mem.zeroes(c.UiaRect);
    const self = fromElementFragment(this);
    var shared: ?*Model.Shared = null;
    var index: u32 = 0;
    const hr = self.acquireResolved(&shared, &index);
    if (hr < 0) return hr;
    defer shared.?.release();
    output[0] = toUiaRect(shared.?.value.nodes[index].bounds);
    return c.S_OK;
}

fn rootFragmentGetEmbeddedFragmentRoots(
    this: [*c]c.IRawElementProviderFragment,
    output: [*c]?*c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    var shared: ?*Model.Shared = null;
    const hr = fromRootFragment(this).acquireCurrent(&shared);
    if (hr < 0) return hr;
    shared.?.release();
    return c.S_OK;
}

fn elementFragmentGetEmbeddedFragmentRoots(
    this: [*c]c.IRawElementProviderFragment,
    output: [*c]?*c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromElementFragment(this);
    var shared: ?*Model.Shared = null;
    var index: u32 = 0;
    const hr = self.acquireResolved(&shared, &index);
    if (hr < 0) return hr;
    shared.?.release();
    return c.S_OK;
}

fn rootFragmentSetFocus(this: [*c]c.IRawElementProviderFragment) callconv(.c) c.HRESULT {
    var shared: ?*Model.Shared = null;
    const hr = fromRootFragment(this).acquireCurrent(&shared);
    if (hr < 0) return hr;
    shared.?.release();
    return uia_e_not_supported;
}

fn elementFragmentSetFocus(this: [*c]c.IRawElementProviderFragment) callconv(.c) c.HRESULT {
    const self = fromElementFragment(this);
    var shared: ?*Model.Shared = null;
    var index: u32 = 0;
    const hr = self.acquireResolved(&shared, &index);
    if (hr < 0) return hr;
    shared.?.release();
    return uia_e_not_supported;
}

fn rootFragmentGetFragmentRoot(
    this: [*c]c.IRawElementProviderFragment,
    output: [*c]?*c.IRawElementProviderFragmentRoot,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromRootFragment(this);
    var shared: ?*Model.Shared = null;
    const hr = self.acquireCurrent(&shared);
    if (hr < 0) return hr;
    shared.?.release();
    output[0] = &self.fragment_root;
    _ = providerAddRef(self);
    return c.S_OK;
}

fn elementFragmentGetFragmentRoot(
    this: [*c]c.IRawElementProviderFragment,
    output: [*c]?*c.IRawElementProviderFragmentRoot,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromElementFragment(this);
    var shared: ?*Model.Shared = null;
    var index: u32 = 0;
    const hr = self.acquireResolved(&shared, &index);
    if (hr < 0) return hr;
    shared.?.release();
    output[0] = &self.owner.fragment_root;
    _ = providerAddRef(self.owner);
    return c.S_OK;
}

fn fragmentRootElementProviderFromPoint(
    this: [*c]c.IRawElementProviderFragmentRoot,
    x: f64,
    y: f64,
    output: [*c]?*c.IRawElementProviderFragment,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromFragmentRoot(this);
    var shared: ?*Model.Shared = null;
    const hr = self.acquireCurrent(&shared);
    if (hr < 0) return hr;
    defer shared.?.release();
    const result = shared.?.value.elementFromPoint(x, y) orelse return c.S_OK;
    return returnFragment(self, &shared.?.value, result, output);
}

fn fragmentRootGetFocus(
    this: [*c]c.IRawElementProviderFragmentRoot,
    output: [*c]?*c.IRawElementProviderFragment,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromFragmentRoot(this);
    var shared: ?*Model.Shared = null;
    const hr = self.acquireCurrent(&shared);
    if (hr < 0) return hr;
    defer shared.?.release();
    const index = shared.?.value.focusedPane() orelse return c.S_OK;
    return returnFragment(self, &shared.?.value, .{ .node = index }, output);
}

fn hwndOverrideGetOverrideProviderForHwnd(
    this: [*c]c.IRawElementProviderHwndOverride,
    hwnd: c.HWND,
    output: [*c]?*c.IRawElementProviderSimple,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromHwndOverride(this);
    var shared: ?*Model.Shared = null;
    const hr = self.acquireCurrent(&shared);
    if (hr < 0) return hr;
    defer shared.?.release();
    if (hwnd == null) return c.S_OK;
    const hwnd_value = @intFromPtr(hwnd);
    var match: ?u32 = null;
    for (shared.?.value.nodes, 0..) |node, i| {
        if (node.kind != .pane or node.target.pane.host_hwnd != hwnd_value) continue;
        if (match != null) return c.E_UNEXPECTED;
        match = @intCast(i);
    }
    const index = match orelse return c.S_OK;
    if (c.IsWindow(hwnd) == 0) return uia_e_element_not_available;
    const child = ChromeElement.create(
        self.alloc,
        self,
        shared.?.value.nodeKey(index),
    ) catch return c.E_OUTOFMEMORY;
    output[0] = &child.simple;
    return c.S_OK;
}

fn adviseEventAdded(
    this: [*c]c.IRawElementProviderAdviseEvents,
    _: c.EVENTID,
    _: [*c]c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    var shared: ?*Model.Shared = null;
    const hr = fromAdviseEvents(this).acquireCurrent(&shared);
    if (hr < 0) return hr;
    shared.?.release();
    // WUIAC-7 adds exact listener bookkeeping and event publication.
    return c.S_OK;
}

fn adviseEventRemoved(
    this: [*c]c.IRawElementProviderAdviseEvents,
    _: c.EVENTID,
    _: [*c]c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    var shared: ?*Model.Shared = null;
    const hr = fromAdviseEvents(this).acquireCurrent(&shared);
    if (hr < 0) return hr;
    shared.?.release();
    return c.S_OK;
}

fn returnFragment(
    owner: *UiaChromeProvider,
    model: *const Model,
    element: Model.Element,
    output: [*c]?*c.IRawElementProviderFragment,
) c.HRESULT {
    switch (element) {
        .root => {
            output[0] = &owner.fragment;
            _ = providerAddRef(owner);
        },
        .node => |index| {
            const child = ChromeElement.create(
                owner.alloc,
                owner,
                model.nodeKey(index),
            ) catch return c.E_OUTOFMEMORY;
            output[0] = &child.fragment;
        },
    }
    return c.S_OK;
}

fn navigationDirection(direction: c.NavigateDirection) ?Model.NavigationDirection {
    return switch (direction) {
        c.NavigateDirection_Parent => .parent,
        c.NavigateDirection_NextSibling => .next_sibling,
        c.NavigateDirection_PreviousSibling => .previous_sibling,
        c.NavigateDirection_FirstChild => .first_child,
        c.NavigateDirection_LastChild => .last_child,
        else => null,
    };
}

const SafeArrayOps = struct {
    userdata: ?*anyopaque = null,
    create: *const fn (?*anyopaque, c.VARTYPE, c.ULONG) ?*c.SAFEARRAY = safeArrayCreate,
    put: *const fn (?*anyopaque, *c.SAFEARRAY, *c.LONG, *anyopaque) c.HRESULT = safeArrayPut,
    destroy: *const fn (?*anyopaque, *c.SAFEARRAY) c.HRESULT = safeArrayDestroy,
};

fn safeArrayCreate(_: ?*anyopaque, element_type: c.VARTYPE, count: c.ULONG) ?*c.SAFEARRAY {
    return c.SafeArrayCreateVector(element_type, 0, count);
}

fn safeArrayPut(
    _: ?*anyopaque,
    array: *c.SAFEARRAY,
    index: *c.LONG,
    value: *anyopaque,
) c.HRESULT {
    return c.SafeArrayPutElement(array, index, value);
}

fn safeArrayDestroy(_: ?*anyopaque, array: *c.SAFEARRAY) c.HRESULT {
    return c.SafeArrayDestroy(array);
}

fn setRuntimeId(output: [*c]?*c.SAFEARRAY, id: Model.RuntimeId) c.HRESULT {
    return setRuntimeIdWithOps(output, id, .{});
}

fn setRuntimeIdWithOps(
    output: [*c]?*c.SAFEARRAY,
    id: Model.RuntimeId,
    ops: SafeArrayOps,
) c.HRESULT {
    const array = ops.create(ops.userdata, c.VT_I4, id.len) orelse
        return c.E_OUTOFMEMORY;
    var transferred = false;
    defer {
        if (!transferred) _ = ops.destroy(ops.userdata, array);
    }
    for (id, 0..) |component, i| {
        var index: c.LONG = @intCast(i);
        var value: c.LONG = component;
        const hr = ops.put(ops.userdata, array, &index, @ptrCast(&value));
        if (hr < 0) return hr;
    }
    output[0] = array;
    transferred = true;
    return c.S_OK;
}

fn setRect(output: [*c]c.VARIANT, rect: Model.Rect) c.HRESULT {
    return setRectWithOps(output, rect, .{});
}

fn setRectWithOps(
    output: [*c]c.VARIANT,
    rect: Model.Rect,
    ops: SafeArrayOps,
) c.HRESULT {
    const array = ops.create(ops.userdata, c.VT_R8, 4) orelse
        return c.E_OUTOFMEMORY;
    var transferred = false;
    defer {
        if (!transferred) _ = ops.destroy(ops.userdata, array);
    }
    const values = [_]f64{ rect.x, rect.y, rect.width, rect.height };
    for (values, 0..) |component, i| {
        var index: c.LONG = @intCast(i);
        var value = component;
        const hr = ops.put(ops.userdata, array, &index, @ptrCast(&value));
        if (hr < 0) return hr;
    }
    output[0].unnamed_0.unnamed_0.vt = @intCast(c.VT_ARRAY | c.VT_R8);
    output[0].unnamed_0.unnamed_0.unnamed_0.parray = array;
    transferred = true;
    return c.S_OK;
}

fn setBoolResult(output: [*c]c.VARIANT, value: bool) c.HRESULT {
    output[0].unnamed_0.unnamed_0.vt = c.VT_BOOL;
    output[0].unnamed_0.unnamed_0.unnamed_0.boolVal = if (value)
        c.VARIANT_TRUE
    else
        c.VARIANT_FALSE;
    return c.S_OK;
}

fn setI4(output: [*c]c.VARIANT, value: c.LONG) c.HRESULT {
    output[0].unnamed_0.unnamed_0.vt = c.VT_I4;
    output[0].unnamed_0.unnamed_0.unnamed_0.lVal = value;
    return c.S_OK;
}

fn setBstr(output: [*c]c.VARIANT, value: []const u16) c.HRESULT {
    const result = c.SysAllocStringLen(
        if (value.len == 0) null else value.ptr,
        @intCast(value.len),
    );
    if (result == null) return c.E_OUTOFMEMORY;
    output[0].unnamed_0.unnamed_0.vt = c.VT_BSTR;
    output[0].unnamed_0.unnamed_0.unnamed_0.bstrVal = result;
    return c.S_OK;
}

fn orientationValue(orientation: Model.Orientation) c.LONG {
    return switch (orientation) {
        .horizontal => c.OrientationType_Horizontal,
        .vertical => c.OrientationType_Vertical,
    };
}

fn toUiaRect(rect: Model.Rect) c.UiaRect {
    return .{ .left = rect.x, .top = rect.y, .width = rect.width, .height = rect.height };
}

/// Win32 HANDLE values are opaque tokens, not dereferenceable Zig pointers;
/// the kernel does not promise the pointee alignment encoded by translated C
/// typedefs. Preserve the exact token bits without an invalid alignment check.
fn hwndFromInt(value: usize) c.HWND {
    @setRuntimeSafety(false);
    return @ptrFromInt(value);
}

fn guidEqual(a: [*c]const c.GUID, b: *const c.GUID) bool {
    return std.mem.eql(u8, std.mem.asBytes(&a[0]), std.mem.asBytes(b));
}

fn fromRootSimple(this: [*c]c.IRawElementProviderSimple) *UiaChromeProvider {
    return @fieldParentPtr("simple", @as(*c.IRawElementProviderSimple, @ptrCast(this)));
}

fn fromRootFragment(this: [*c]c.IRawElementProviderFragment) *UiaChromeProvider {
    return @fieldParentPtr("fragment", @as(*c.IRawElementProviderFragment, @ptrCast(this)));
}

fn fromFragmentRoot(this: [*c]c.IRawElementProviderFragmentRoot) *UiaChromeProvider {
    return @fieldParentPtr(
        "fragment_root",
        @as(*c.IRawElementProviderFragmentRoot, @ptrCast(this)),
    );
}

fn fromHwndOverride(this: [*c]c.IRawElementProviderHwndOverride) *UiaChromeProvider {
    return @fieldParentPtr(
        "hwnd_override",
        @as(*c.IRawElementProviderHwndOverride, @ptrCast(this)),
    );
}

fn fromAdviseEvents(this: [*c]c.IRawElementProviderAdviseEvents) *UiaChromeProvider {
    return @fieldParentPtr(
        "advise_events",
        @as(*c.IRawElementProviderAdviseEvents, @ptrCast(this)),
    );
}

fn fromElementSimple(this: [*c]c.IRawElementProviderSimple) *ChromeElement {
    return @fieldParentPtr("simple", @as(*c.IRawElementProviderSimple, @ptrCast(this)));
}

fn fromElementFragment(this: [*c]c.IRawElementProviderFragment) *ChromeElement {
    return @fieldParentPtr("fragment", @as(*c.IRawElementProviderFragment, @ptrCast(this)));
}

const root_simple_vtable: c.IRawElementProviderSimpleVtbl = .{
    .QueryInterface = rootSimpleQueryInterface,
    .AddRef = rootSimpleAddRef,
    .Release = rootSimpleRelease,
    .get_ProviderOptions = rootSimpleGetProviderOptions,
    .GetPatternProvider = rootSimpleGetPatternProvider,
    .GetPropertyValue = rootSimpleGetPropertyValue,
    .get_HostRawElementProvider = rootSimpleGetHostRawElementProvider,
};

const element_simple_vtable: c.IRawElementProviderSimpleVtbl = .{
    .QueryInterface = elementSimpleQueryInterface,
    .AddRef = elementSimpleAddRef,
    .Release = elementSimpleRelease,
    .get_ProviderOptions = elementSimpleGetProviderOptions,
    .GetPatternProvider = elementSimpleGetPatternProvider,
    .GetPropertyValue = elementSimpleGetPropertyValue,
    .get_HostRawElementProvider = elementSimpleGetHostRawElementProvider,
};

const root_fragment_vtable: c.IRawElementProviderFragmentVtbl = .{
    .QueryInterface = rootFragmentQueryInterface,
    .AddRef = rootFragmentAddRef,
    .Release = rootFragmentRelease,
    .Navigate = rootFragmentNavigate,
    .GetRuntimeId = rootFragmentGetRuntimeId,
    .get_BoundingRectangle = rootFragmentGetBoundingRectangle,
    .GetEmbeddedFragmentRoots = rootFragmentGetEmbeddedFragmentRoots,
    .SetFocus = rootFragmentSetFocus,
    .get_FragmentRoot = rootFragmentGetFragmentRoot,
};

const element_fragment_vtable: c.IRawElementProviderFragmentVtbl = .{
    .QueryInterface = elementFragmentQueryInterface,
    .AddRef = elementFragmentAddRef,
    .Release = elementFragmentRelease,
    .Navigate = elementFragmentNavigate,
    .GetRuntimeId = elementFragmentGetRuntimeId,
    .get_BoundingRectangle = elementFragmentGetBoundingRectangle,
    .GetEmbeddedFragmentRoots = elementFragmentGetEmbeddedFragmentRoots,
    .SetFocus = elementFragmentSetFocus,
    .get_FragmentRoot = elementFragmentGetFragmentRoot,
};

const fragment_root_vtable: c.IRawElementProviderFragmentRootVtbl = .{
    .QueryInterface = fragmentRootQueryInterface,
    .AddRef = fragmentRootAddRef,
    .Release = fragmentRootRelease,
    .ElementProviderFromPoint = fragmentRootElementProviderFromPoint,
    .GetFocus = fragmentRootGetFocus,
};

const hwnd_override_vtable: c.IRawElementProviderHwndOverrideVtbl = .{
    .QueryInterface = hwndOverrideQueryInterface,
    .AddRef = hwndOverrideAddRef,
    .Release = hwndOverrideRelease,
    .GetOverrideProviderForHwnd = hwndOverrideGetOverrideProviderForHwnd,
};

const advise_events_vtable: c.IRawElementProviderAdviseEventsVtbl = .{
    .QueryInterface = adviseQueryInterface,
    .AddRef = adviseAddRef,
    .Release = adviseRelease,
    .AdviseEventAdded = adviseEventAdded,
    .AdviseEventRemoved = adviseEventRemoved,
};

inline fn call(
    object: anytype,
    comptime method: []const u8,
    args: anytype,
) @TypeOf(@call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args)) {
    return @call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args);
}

const UiaTestFixtures = @import("UiaTestFixtures.zig");
const AutomationClient = UiaTestFixtures.AutomationClient;
const ComApartment = UiaTestFixtures.ComApartment;
const HiddenWindow = UiaTestFixtures.HiddenWindow;

const HiddenChildWindow = struct {
    hwnd: c.HWND,

    fn init(parent: c.HWND) !HiddenChildWindow {
        const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
            return error.GetModuleHandleFailed);
        const hwnd = c.CreateWindowExW(
            c.WS_EX_NOACTIVATE,
            std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
            null,
            c.WS_CHILD,
            0,
            0,
            80,
            20,
            parent,
            null,
            instance,
            null,
        ) orelse return error.CreateTestWindowFailed;
        return .{ .hwnd = hwnd };
    }

    fn deinit(self: *HiddenChildWindow) void {
        if (self.hwnd != null and c.IsWindow(self.hwnd) != 0)
            _ = c.DestroyWindow(self.hwnd);
        self.* = undefined;
    }
};

fn providerTestSubclassProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
    subclass_id: c.UINT_PTR,
    ref_data: c.DWORD_PTR,
) callconv(.winapi) c.LRESULT {
    const provider: *UiaChromeProvider = @ptrFromInt(ref_data);
    if (message == c.WM_GETOBJECT) {
        if (provider.wmGetObject(wparam, lparam)) |result| return result;
    } else if (message == c.WM_NCDESTROY) {
        _ = c.RemoveWindowSubclass(hwnd, providerTestSubclassProc, subclass_id);
    }
    return c.DefSubclassProc(hwnd, message, wparam, lparam);
}

fn testShared(
    alloc: Allocator,
    root_hwnd: c.HWND,
    first_host: c.HWND,
    second_host: c.HWND,
    revision: u64,
    structure_generation: u64,
) !*Model.Shared {
    const first_name = std.unicode.utf8ToUtf16LeStringLiteral("Terminal 日本語");
    const second_name = std.unicode.utf8ToUtf16LeStringLiteral("Terminal Δ");
    const group_id = structure_generation * 100 + 1;
    const divider_id = structure_generation * 100 + 2;
    const source_nodes = [_]Model.SourceNode{
        .{ .pane = .{
            .pane_id = 101,
            .name = first_name,
            .automation_id = std.unicode.utf8ToUtf16LeStringLiteral("pane-101"),
            .host_hwnd = @intFromPtr(first_host),
            .bounds = .{ .x = -300, .y = -180, .width = 140, .height = 120 },
            .active = true,
            .focused = true,
        } },
        .{ .pane = .{
            .pane_id = 202,
            .name = second_name,
            .automation_id = std.unicode.utf8ToUtf16LeStringLiteral("pane-202"),
            .host_hwnd = @intFromPtr(second_host),
            .bounds = .{ .x = -156, .y = -180, .width = 136, .height = 120 },
        } },
        .{ .split = .{
            .group_id = group_id,
            .divider_id = divider_id,
            .handle_index = 7,
            .orientation = .horizontal,
            .left = 0,
            .right = 1,
            .group_name = std.unicode.utf8ToUtf16LeStringLiteral("Split group"),
            .group_automation_id = std.unicode.utf8ToUtf16LeStringLiteral("split-group"),
            .divider_name = std.unicode.utf8ToUtf16LeStringLiteral("Split divider"),
            .divider_automation_id = std.unicode.utf8ToUtf16LeStringLiteral("split-divider"),
            .bounds = .{ .x = -300, .y = -180, .width = 280, .height = 120 },
            .divider_bounds = .{ .x = -160, .y = -180, .width = 4, .height = 120 },
            .containing_bounds = .{ .x = -300, .y = -180, .width = 280, .height = 120 },
            .divider_thickness = 4,
        } },
    };
    return Model.Shared.create(alloc, .{
        .provider_id = 0x1122334455667788,
        .revision = revision,
        .structure_generation = structure_generation,
        .root = .{
            .name = std.unicode.utf8ToUtf16LeStringLiteral("Project Ω"),
            .automation_id = std.unicode.utf8ToUtf16LeStringLiteral("tab-page"),
            .hwnd = @intFromPtr(root_hwnd),
            .bounds = .{ .x = -320, .y = -200, .width = 320, .height = 160 },
        },
        .nodes = &source_nodes,
        .root_node = 2,
    });
}

fn nodeIndex(model: *const Model, kind: Model.NodeKind, id: u64) u32 {
    for (model.nodes, 0..) |node, i| {
        if (node.kind == kind and node.id == id) return @intCast(i);
    }
    unreachable;
}

fn runtimeId(fragment: *c.IRawElementProviderFragment) !Model.RuntimeId {
    var array: ?*c.SAFEARRAY = null;
    try std.testing.expectEqual(c.S_OK, call(fragment, "GetRuntimeId", .{&array}));
    defer _ = c.SafeArrayDestroy(array.?);
    var lower: c.LONG = 0;
    var upper: c.LONG = 0;
    try std.testing.expectEqual(c.S_OK, c.SafeArrayGetLBound(array.?, 1, &lower));
    try std.testing.expectEqual(c.S_OK, c.SafeArrayGetUBound(array.?, 1, &upper));
    try std.testing.expectEqual(@as(c.LONG, 0), lower);
    try std.testing.expectEqual(@as(c.LONG, 5), upper);
    var result: Model.RuntimeId = undefined;
    for (&result, 0..) |*component, i| {
        var index: c.LONG = @intCast(i);
        var value: c.LONG = 0;
        try std.testing.expectEqual(
            c.S_OK,
            c.SafeArrayGetElement(array.?, &index, &value),
        );
        component.* = value;
    }
    return result;
}

fn expectSameRuntime(
    left: *c.IRawElementProviderFragment,
    right: *c.IRawElementProviderFragment,
) !void {
    try std.testing.expectEqual(runtimeId(left), runtimeId(right));
}

fn expectBstr(value: *const c.VARIANT, expected: []const u16) !void {
    try std.testing.expectEqual(@as(c.VARTYPE, c.VT_BSTR), value.unnamed_0.unnamed_0.vt);
    const string = value.unnamed_0.unnamed_0.unnamed_0.bstrVal;
    try std.testing.expectEqualSlices(u16, expected, string[0..c.SysStringLen(string)]);
}

fn expectRectVariant(value: *const c.VARIANT, expected: Model.Rect) !void {
    try std.testing.expectEqual(
        @as(c.VARTYPE, @intCast(c.VT_ARRAY | c.VT_R8)),
        value.unnamed_0.unnamed_0.vt,
    );
    const array = value.unnamed_0.unnamed_0.unnamed_0.parray;
    const expected_values = [_]f64{ expected.x, expected.y, expected.width, expected.height };
    for (expected_values, 0..) |expected_value, i| {
        var index: c.LONG = @intCast(i);
        var actual: f64 = 0;
        try std.testing.expectEqual(c.S_OK, c.SafeArrayGetElement(array, &index, &actual));
        try std.testing.expectEqual(expected_value, actual);
    }
}

test "UIA chrome provider exposes canonical identities properties navigation and HWND composition" {
    const testing = std.testing;
    var apartment = try ComApartment.init(.allow_changed_mode);
    defer apartment.deinit();
    var root_window = try HiddenWindow.init();
    defer root_window.deinit();
    var page_window = try HiddenChildWindow.init(root_window.hwnd);
    defer page_window.deinit();
    var first_host = try HiddenWindow.init();
    defer first_host.deinit();
    var second_host = try HiddenWindow.init();
    defer second_host.deinit();
    var unknown_window = try HiddenWindow.init();
    defer unknown_window.deinit();
    try root_window.expectNotForeground();
    try first_host.expectNotForeground();
    try second_host.expectNotForeground();

    const shared = try testShared(
        testing.allocator,
        page_window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        1,
        11,
    );
    defer shared.release();
    const provider = try UiaChromeProvider.create(testing.allocator, shared);
    defer provider.release();
    defer provider.detach();
    try testing.expectEqual(@as(usize, 2), shared.ref_count.load(.acquire));

    var options: c.ProviderOptions = c.ProviderOptions_ClientSideProvider;
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "get_ProviderOptions", .{&options}));
    try testing.expectEqual(
        c.ProviderOptions_ServerSideProvider | c.ProviderOptions_UseComThreading,
        options,
    );

    const InterfaceCase = struct { iid: *const c.GUID, expected: *anyopaque };
    const interface_cases = [_]InterfaceCase{
        .{ .iid = &iid_unknown, .expected = @ptrCast(provider.simpleProvider()) },
        .{ .iid = &iid_raw_element_provider_simple, .expected = @ptrCast(provider.simpleProvider()) },
        .{ .iid = &iid_raw_element_provider_fragment, .expected = @ptrCast(provider.fragmentProvider()) },
        .{ .iid = &iid_raw_element_provider_fragment_root, .expected = @ptrCast(provider.fragmentRootProvider()) },
        .{ .iid = &iid_raw_element_provider_hwnd_override, .expected = @ptrCast(provider.hwndOverrideProvider()) },
        .{ .iid = &iid_raw_element_provider_advise_events, .expected = @ptrCast(provider.adviseEventsProvider()) },
    };
    for (interface_cases) |case| {
        var raw: ?*anyopaque = null;
        try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "QueryInterface", .{
            case.iid,
            &raw,
        }));
        try testing.expect(raw.? == case.expected);
        const unknown: *c.IUnknown = @ptrCast(@alignCast(raw.?));
        var identity: ?*anyopaque = null;
        try testing.expectEqual(c.S_OK, call(unknown, "QueryInterface", .{
            &iid_unknown,
            &identity,
        }));
        try testing.expect(identity.? == @as(*anyopaque, @ptrCast(provider.simpleProvider())));
        _ = call(@as(*c.IUnknown, @ptrCast(@alignCast(identity.?))), "Release", .{});
        _ = call(unknown, "Release", .{});
    }
    var unknown_raw: ?*anyopaque = @ptrFromInt(1);
    const bogus_iid: c.GUID = .{
        .Data1 = 0xaaaaaaaa,
        .Data2 = 0xbbbb,
        .Data3 = 0xcccc,
        .Data4 = .{ 1, 2, 3, 4, 5, 6, 7, 8 },
    };
    try testing.expectEqual(c.E_NOINTERFACE, call(provider.simpleProvider(), "QueryInterface", .{
        &bogus_iid,
        &unknown_raw,
    }));
    try testing.expect(unknown_raw == null);

    var pattern: ?*c.IUnknown = @ptrFromInt(@alignOf(c.IUnknown));
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "GetPatternProvider", .{
        c.UIA_TransformPatternId,
        &pattern,
    }));
    try testing.expect(pattern == null);

    var property: c.VARIANT = std.mem.zeroes(c.VARIANT);
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "GetPropertyValue", .{
        name_property_id,
        &property,
    }));
    try expectBstr(&property, std.unicode.utf8ToUtf16LeStringLiteral("Project Ω"));
    _ = c.VariantClear(&property);
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "GetPropertyValue", .{
        bounding_rectangle_property_id,
        &property,
    }));
    try expectRectVariant(&property, shared.value.root.bounds);
    _ = c.VariantClear(&property);
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "GetPropertyValue", .{
        control_type_property_id,
        &property,
    }));
    try testing.expectEqual(pane_control_type_id, property.unnamed_0.unnamed_0.unnamed_0.lVal);
    _ = c.VariantClear(&property);
    const RootBoolCase = struct { id: c.PROPERTYID, expected: c.VARIANT_BOOL };
    for ([_]RootBoolCase{
        .{ .id = has_keyboard_focus_property_id, .expected = c.VARIANT_FALSE },
        .{ .id = is_keyboard_focusable_property_id, .expected = c.VARIANT_FALSE },
        .{ .id = is_enabled_property_id, .expected = c.VARIANT_TRUE },
        .{ .id = is_control_element_property_id, .expected = c.VARIANT_TRUE },
        .{ .id = is_content_element_property_id, .expected = c.VARIANT_TRUE },
        .{ .id = is_offscreen_property_id, .expected = c.VARIANT_FALSE },
    }) |case| {
        property = std.mem.zeroes(c.VARIANT);
        try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "GetPropertyValue", .{
            case.id,
            &property,
        }));
        try testing.expectEqual(@as(c.VARTYPE, c.VT_BOOL), property.unnamed_0.unnamed_0.vt);
        try testing.expectEqual(case.expected, property.unnamed_0.unnamed_0.unnamed_0.boolVal);
        _ = c.VariantClear(&property);
    }
    property = std.mem.zeroes(c.VARIANT);
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "GetPropertyValue", .{
        @as(c.PROPERTYID, 39999),
        &property,
    }));
    try testing.expectEqual(@as(c.VARTYPE, c.VT_EMPTY), property.unnamed_0.unnamed_0.vt);

    var root_runtime: ?*c.SAFEARRAY = @ptrFromInt(@alignOf(c.SAFEARRAY));
    try testing.expectEqual(c.S_OK, call(provider.fragmentProvider(), "GetRuntimeId", .{&root_runtime}));
    try testing.expect(root_runtime == null);
    var root_bounds: c.UiaRect = undefined;
    try testing.expectEqual(c.S_OK, call(provider.fragmentProvider(), "get_BoundingRectangle", .{&root_bounds}));
    try testing.expectEqual(toUiaRect(shared.value.root.bounds), root_bounds);
    var embedded: ?*c.SAFEARRAY = @ptrFromInt(@alignOf(c.SAFEARRAY));
    try testing.expectEqual(c.S_OK, call(provider.fragmentProvider(), "GetEmbeddedFragmentRoots", .{&embedded}));
    try testing.expect(embedded == null);
    var returned_root: ?*c.IRawElementProviderFragmentRoot = null;
    try testing.expectEqual(c.S_OK, call(provider.fragmentProvider(), "get_FragmentRoot", .{&returned_root}));
    try testing.expect(returned_root.? == provider.fragmentRootProvider());
    _ = call(returned_root.?, "Release", .{});

    var no_parent: ?*c.IRawElementProviderFragment = @ptrFromInt(
        @alignOf(c.IRawElementProviderFragment),
    );
    try testing.expectEqual(c.S_OK, call(provider.fragmentProvider(), "Navigate", .{
        c.NavigateDirection_Parent,
        &no_parent,
    }));
    try testing.expect(no_parent == null);

    var group: ?*c.IRawElementProviderFragment = null;
    try testing.expectEqual(c.S_OK, call(provider.fragmentProvider(), "Navigate", .{
        c.NavigateDirection_FirstChild,
        &group,
    }));
    defer _ = call(group.?, "Release", .{});
    const group_object = fromElementFragment(group.?);
    try testing.expectEqual(@as(c.ULONG, 2), provider.ref_count.load(.acquire));
    var group_simple_raw: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, call(group.?, "QueryInterface", .{
        &iid_raw_element_provider_simple,
        &group_simple_raw,
    }));
    const group_simple: *c.IRawElementProviderSimple = @ptrCast(@alignCast(group_simple_raw.?));
    try testing.expect(group_simple == &group_object.simple);
    var group_identity: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, call(group.?, "QueryInterface", .{
        &iid_unknown,
        &group_identity,
    }));
    try testing.expect(group_identity.? == @as(*anyopaque, @ptrCast(group_simple)));
    _ = call(@as(*c.IUnknown, @ptrCast(@alignCast(group_identity.?))), "Release", .{});
    _ = call(group_simple, "Release", .{});
    var forbidden_root: ?*anyopaque = @ptrFromInt(1);
    try testing.expectEqual(c.E_NOINTERFACE, call(group.?, "QueryInterface", .{
        &iid_raw_element_provider_fragment_root,
        &forbidden_root,
    }));
    try testing.expect(forbidden_root == null);

    property = std.mem.zeroes(c.VARIANT);
    try testing.expectEqual(c.S_OK, call(&group_object.simple, "GetPropertyValue", .{
        control_type_property_id,
        &property,
    }));
    try testing.expectEqual(group_control_type_id, property.unnamed_0.unnamed_0.unnamed_0.lVal);
    _ = c.VariantClear(&property);
    try testing.expectEqual(c.S_OK, call(&group_object.simple, "GetPropertyValue", .{
        is_content_element_property_id,
        &property,
    }));
    try testing.expectEqual(c.VARIANT_TRUE, property.unnamed_0.unnamed_0.unnamed_0.boolVal);
    _ = c.VariantClear(&property);
    try testing.expectEqual(c.S_OK, call(&group_object.simple, "GetPropertyValue", .{
        orientation_property_id,
        &property,
    }));
    try testing.expectEqual(
        @as(c.LONG, c.OrientationType_Horizontal),
        property.unnamed_0.unnamed_0.unnamed_0.lVal,
    );
    _ = c.VariantClear(&property);
    var group_host: ?*c.IRawElementProviderSimple = @ptrFromInt(
        @alignOf(c.IRawElementProviderSimple),
    );
    try testing.expectEqual(c.S_OK, call(&group_object.simple, "get_HostRawElementProvider", .{&group_host}));
    try testing.expect(group_host == null);

    const group_index = nodeIndex(&shared.value, .split_group, 1101);
    try testing.expectEqual(shared.value.runtimeId(group_index).?, try runtimeId(group.?));

    var first_pane: ?*c.IRawElementProviderFragment = null;
    try testing.expectEqual(c.S_OK, call(group.?, "Navigate", .{
        c.NavigateDirection_FirstChild,
        &first_pane,
    }));
    defer _ = call(first_pane.?, "Release", .{});
    var divider: ?*c.IRawElementProviderFragment = null;
    try testing.expectEqual(c.S_OK, call(first_pane.?, "Navigate", .{
        c.NavigateDirection_NextSibling,
        &divider,
    }));
    defer _ = call(divider.?, "Release", .{});
    var previous_pane: ?*c.IRawElementProviderFragment = null;
    try testing.expectEqual(c.S_OK, call(divider.?, "Navigate", .{
        c.NavigateDirection_PreviousSibling,
        &previous_pane,
    }));
    defer _ = call(previous_pane.?, "Release", .{});
    try expectSameRuntime(first_pane.?, previous_pane.?);
    var second_pane: ?*c.IRawElementProviderFragment = null;
    try testing.expectEqual(c.S_OK, call(divider.?, "Navigate", .{
        c.NavigateDirection_NextSibling,
        &second_pane,
    }));
    defer _ = call(second_pane.?, "Release", .{});
    var no_next: ?*c.IRawElementProviderFragment = @ptrFromInt(
        @alignOf(c.IRawElementProviderFragment),
    );
    try testing.expectEqual(c.S_OK, call(second_pane.?, "Navigate", .{
        c.NavigateDirection_NextSibling,
        &no_next,
    }));
    try testing.expect(no_next == null);
    var pane_parent: ?*c.IRawElementProviderFragment = null;
    try testing.expectEqual(c.S_OK, call(second_pane.?, "Navigate", .{
        c.NavigateDirection_Parent,
        &pane_parent,
    }));
    defer _ = call(pane_parent.?, "Release", .{});
    try expectSameRuntime(group.?, pane_parent.?);

    const first_object = fromElementFragment(first_pane.?);
    property = std.mem.zeroes(c.VARIANT);
    try testing.expectEqual(c.S_OK, call(&first_object.simple, "GetPropertyValue", .{
        name_property_id,
        &property,
    }));
    try expectBstr(&property, std.unicode.utf8ToUtf16LeStringLiteral("Terminal 日本語"));
    _ = c.VariantClear(&property);
    try testing.expectEqual(c.S_OK, call(&first_object.simple, "GetPropertyValue", .{
        has_keyboard_focus_property_id,
        &property,
    }));
    try testing.expectEqual(c.VARIANT_TRUE, property.unnamed_0.unnamed_0.unnamed_0.boolVal);
    _ = c.VariantClear(&property);
    var pane_host: ?*c.IRawElementProviderSimple = null;
    try testing.expectEqual(c.S_OK, call(&first_object.simple, "get_HostRawElementProvider", .{&pane_host}));
    try testing.expect(pane_host != null);
    _ = call(pane_host.?, "Release", .{});
    try testing.expectEqual(uia_e_not_supported, call(first_pane.?, "SetFocus", .{}));
    const divider_object = fromElementFragment(divider.?);
    property = std.mem.zeroes(c.VARIANT);
    try testing.expectEqual(c.S_OK, call(&divider_object.simple, "GetPropertyValue", .{
        control_type_property_id,
        &property,
    }));
    try testing.expectEqual(thumb_control_type_id, property.unnamed_0.unnamed_0.unnamed_0.lVal);
    _ = c.VariantClear(&property);
    try testing.expectEqual(c.S_OK, call(&divider_object.simple, "GetPropertyValue", .{
        name_property_id,
        &property,
    }));
    try testing.expectEqual(@as(c.VARTYPE, c.VT_EMPTY), property.unnamed_0.unnamed_0.vt);
    try testing.expectEqual(c.S_OK, call(&divider_object.simple, "GetPropertyValue", .{
        is_content_element_property_id,
        &property,
    }));
    try testing.expectEqual(c.VARIANT_FALSE, property.unnamed_0.unnamed_0.unnamed_0.boolVal);
    _ = c.VariantClear(&property);

    var at_pane: ?*c.IRawElementProviderFragment = null;
    try testing.expectEqual(c.S_OK, call(provider.fragmentRootProvider(), "ElementProviderFromPoint", .{
        -250.0,
        -150.0,
        &at_pane,
    }));
    defer _ = call(at_pane.?, "Release", .{});
    try expectSameRuntime(first_pane.?, at_pane.?);
    var at_divider: ?*c.IRawElementProviderFragment = null;
    try testing.expectEqual(c.S_OK, call(provider.fragmentRootProvider(), "ElementProviderFromPoint", .{
        -159.0,
        -150.0,
        &at_divider,
    }));
    defer _ = call(at_divider.?, "Release", .{});
    try expectSameRuntime(divider.?, at_divider.?);
    var outside: ?*c.IRawElementProviderFragment = @ptrFromInt(
        @alignOf(c.IRawElementProviderFragment),
    );
    try testing.expectEqual(c.S_OK, call(provider.fragmentRootProvider(), "ElementProviderFromPoint", .{
        100.0,
        100.0,
        &outside,
    }));
    try testing.expect(outside == null);
    var focused: ?*c.IRawElementProviderFragment = null;
    try testing.expectEqual(c.S_OK, call(provider.fragmentRootProvider(), "GetFocus", .{&focused}));
    defer _ = call(focused.?, "Release", .{});
    try expectSameRuntime(first_pane.?, focused.?);

    var root_host: ?*c.IRawElementProviderSimple = null;
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "get_HostRawElementProvider", .{&root_host}));
    try testing.expect(root_host != null);
    _ = call(root_host.?, "Release", .{});

    var overridden_first: ?*c.IRawElementProviderSimple = null;
    try testing.expectEqual(c.S_OK, call(provider.hwndOverrideProvider(), "GetOverrideProviderForHwnd", .{
        first_host.hwnd,
        &overridden_first,
    }));
    defer _ = call(overridden_first.?, "Release", .{});
    var overridden_fragment_raw: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, call(overridden_first.?, "QueryInterface", .{
        &iid_raw_element_provider_fragment,
        &overridden_fragment_raw,
    }));
    const overridden_fragment: *c.IRawElementProviderFragment = @ptrCast(@alignCast(overridden_fragment_raw.?));
    defer _ = call(overridden_fragment, "Release", .{});
    try expectSameRuntime(first_pane.?, overridden_fragment);
    var overridden_host: ?*c.IRawElementProviderSimple = null;
    try testing.expectEqual(c.S_OK, call(overridden_first.?, "get_HostRawElementProvider", .{&overridden_host}));
    try testing.expect(overridden_host != null);
    _ = call(overridden_host.?, "Release", .{});

    var overridden_second: ?*c.IRawElementProviderSimple = null;
    try testing.expectEqual(c.S_OK, call(provider.hwndOverrideProvider(), "GetOverrideProviderForHwnd", .{
        second_host.hwnd,
        &overridden_second,
    }));
    defer _ = call(overridden_second.?, "Release", .{});
    var second_fragment_raw: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, call(overridden_second.?, "QueryInterface", .{
        &iid_raw_element_provider_fragment,
        &second_fragment_raw,
    }));
    const second_fragment: *c.IRawElementProviderFragment = @ptrCast(@alignCast(second_fragment_raw.?));
    defer _ = call(second_fragment, "Release", .{});
    try expectSameRuntime(second_pane.?, second_fragment);
    var no_override: ?*c.IRawElementProviderSimple = @ptrFromInt(
        @alignOf(c.IRawElementProviderSimple),
    );
    for ([_]c.HWND{ unknown_window.hwnd, page_window.hwnd, null }) |hwnd| {
        no_override = @ptrFromInt(@alignOf(c.IRawElementProviderSimple));
        try testing.expectEqual(c.S_OK, call(provider.hwndOverrideProvider(), "GetOverrideProviderForHwnd", .{
            hwnd,
            &no_override,
        }));
        try testing.expect(no_override == null);
    }

    try testing.expect(provider.wmGetObject(0, 0) == null);
    try testing.expect(c.SetWindowSubclass(
        page_window.hwnd,
        providerTestSubclassProc,
        41,
        @intFromPtr(provider),
    ) != 0);
    defer _ = c.RemoveWindowSubclass(page_window.hwnd, providerTestSubclassProc, 41);
    var automation_client = try AutomationClient.init();
    defer automation_client.deinit();
    var native_root: ?*c.IUIAutomationElement = null;
    try testing.expectEqual(c.S_OK, call(automation_client.interface, "ElementFromHandle", .{
        page_window.hwnd,
        &native_root,
    }));
    try testing.expect(native_root != null);
    defer _ = call(native_root.?, "Release", .{});
    var native_root_name: c.BSTR = null;
    try testing.expectEqual(c.S_OK, call(native_root.?, "get_CurrentName", .{&native_root_name}));
    defer c.SysFreeString(native_root_name);
    try testing.expectEqualSlices(
        u16,
        std.unicode.utf8ToUtf16LeStringLiteral("Project Ω"),
        native_root_name[0..c.SysStringLen(native_root_name)],
    );
    var native_type: c.CONTROLTYPEID = 0;
    try testing.expectEqual(c.S_OK, call(native_root.?, "get_CurrentControlType", .{&native_type}));
    try testing.expectEqual(@as(c.CONTROLTYPEID, pane_control_type_id), native_type);
    var walker: ?*c.IUIAutomationTreeWalker = null;
    try testing.expectEqual(c.S_OK, call(automation_client.interface, "get_ControlViewWalker", .{&walker}));
    try testing.expect(walker != null);
    defer _ = call(walker.?, "Release", .{});
    var native_first_child: ?*c.IUIAutomationElement = null;
    try testing.expectEqual(c.S_OK, call(walker.?, "GetFirstChildElement", .{
        native_root.?,
        &native_first_child,
    }));
    try testing.expect(native_first_child != null);
    defer _ = call(native_first_child.?, "Release", .{});
    native_type = 0;
    try testing.expectEqual(c.S_OK, call(native_first_child.?, "get_CurrentControlType", .{&native_type}));
    try testing.expectEqual(@as(c.CONTROLTYPEID, group_control_type_id), native_type);
    var native_child_name: c.BSTR = null;
    try testing.expectEqual(c.S_OK, call(native_first_child.?, "get_CurrentName", .{&native_child_name}));
    defer c.SysFreeString(native_child_name);
    try testing.expect(native_child_name != null);
    try testing.expectEqualSlices(
        u16,
        std.unicode.utf8ToUtf16LeStringLiteral("Split group"),
        native_child_name[0..c.SysStringLen(native_child_name)],
    );
    try root_window.expectNotForeground();
    try first_host.expectNotForeground();
    try second_host.expectNotForeground();
}

test "UIA chrome lifetime retains scalar identities then detaches and rejects stale generations" {
    const testing = std.testing;
    var apartment = try ComApartment.init(.allow_changed_mode);
    defer apartment.deinit();
    var root_window = try HiddenWindow.init();
    defer root_window.deinit();
    var first_host = try HiddenWindow.init();
    defer first_host.deinit();
    var second_host = try HiddenWindow.init();
    defer second_host.deinit();

    const initial = try testShared(
        testing.allocator,
        root_window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        1,
        11,
    );
    defer initial.release();
    const replacement = try testShared(
        testing.allocator,
        root_window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        2,
        12,
    );
    defer replacement.release();
    const provider = try UiaChromeProvider.create(testing.allocator, initial);

    const equal_revision = try testShared(
        testing.allocator,
        root_window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        1,
        11,
    );
    defer equal_revision.release();
    const lower_revision = try testShared(
        testing.allocator,
        root_window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        0,
        11,
    );
    defer lower_revision.release();
    const wrong_provider = try testShared(
        testing.allocator,
        root_window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        2,
        12,
    );
    defer wrong_provider.release();
    wrong_provider.value.provider_id +%= 1;
    const wrong_root = try testShared(
        testing.allocator,
        root_window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        2,
        12,
    );
    defer wrong_root.release();
    wrong_root.value.root.hwnd +%= 1;
    try testing.expectEqual(c.S_FALSE, provider.publish(initial));
    try testing.expectEqual(c.E_INVALIDARG, provider.publish(equal_revision));
    try testing.expectEqual(c.E_INVALIDARG, provider.publish(lower_revision));
    try testing.expectEqual(c.E_INVALIDARG, provider.publish(wrong_provider));
    try testing.expectEqual(c.E_INVALIDARG, provider.publish(wrong_root));
    try testing.expect(provider.current.? == initial);

    var group: ?*c.IRawElementProviderFragment = null;
    try testing.expectEqual(c.S_OK, call(provider.fragmentProvider(), "Navigate", .{
        c.NavigateDirection_FirstChild,
        &group,
    }));
    var pane: ?*c.IRawElementProviderFragment = null;
    try testing.expectEqual(c.S_OK, call(group.?, "Navigate", .{
        c.NavigateDirection_FirstChild,
        &pane,
    }));
    const pane_before = try runtimeId(pane.?);
    var held_override_raw: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "QueryInterface", .{
        &iid_raw_element_provider_hwnd_override,
        &held_override_raw,
    }));
    const held_override: *c.IRawElementProviderHwndOverride = @ptrCast(@alignCast(held_override_raw.?));
    var held_host: ?*c.IRawElementProviderSimple = null;
    try testing.expectEqual(c.S_OK, call(held_override, "GetOverrideProviderForHwnd", .{
        first_host.hwnd,
        &held_host,
    }));

    const WrongThreadCall = struct {
        simple: *c.IRawElementProviderSimple,
        hr: c.HRESULT = c.S_OK,
        variant_type: c.VARTYPE = c.VT_I4,

        fn run(self: *@This()) void {
            var value: c.VARIANT = std.mem.zeroes(c.VARIANT);
            value.unnamed_0.unnamed_0.vt = c.VT_I4;
            value.unnamed_0.unnamed_0.unnamed_0.lVal = 99;
            self.hr = call(self.simple, "GetPropertyValue", .{ name_property_id, &value });
            self.variant_type = value.unnamed_0.unnamed_0.vt;
        }
    };
    var wrong_thread: WrongThreadCall = .{ .simple = &fromElementFragment(pane.?).simple };
    const thread = try std.Thread.spawn(.{}, WrongThreadCall.run, .{&wrong_thread});
    thread.join();
    try testing.expectEqual(rpc_e_wrong_thread, wrong_thread.hr);
    try testing.expectEqual(@as(c.VARTYPE, c.VT_EMPTY), wrong_thread.variant_type);

    try testing.expectEqual(c.S_OK, provider.publish(replacement));
    try testing.expectEqual(@as(usize, 1), initial.ref_count.load(.acquire));
    try testing.expectEqual(@as(usize, 2), replacement.ref_count.load(.acquire));

    var stale_property: c.VARIANT = std.mem.zeroes(c.VARIANT);
    stale_property.unnamed_0.unnamed_0.vt = c.VT_I4;
    stale_property.unnamed_0.unnamed_0.unnamed_0.lVal = 99;
    try testing.expectEqual(uia_e_element_not_available, call(
        &fromElementFragment(group.?).simple,
        "GetPropertyValue",
        .{ name_property_id, &stale_property },
    ));
    try testing.expectEqual(@as(c.VARTYPE, c.VT_EMPTY), stale_property.unnamed_0.unnamed_0.vt);
    try testing.expectEqual(pane_before, try runtimeId(pane.?));

    provider.detach();
    provider.detach();
    try testing.expectEqual(@as(usize, 1), replacement.ref_count.load(.acquire));
    try testing.expect(provider.current == null);
    try testing.expect(provider.hwnd == null);

    var unavailable_pattern: ?*c.IUnknown = @ptrFromInt(@alignOf(c.IUnknown));
    try testing.expectEqual(uia_e_element_not_available, call(provider.simpleProvider(), "GetPatternProvider", .{
        c.UIA_TransformPatternId,
        &unavailable_pattern,
    }));
    try testing.expect(unavailable_pattern == null);
    var unavailable_navigation: ?*c.IRawElementProviderFragment = @ptrFromInt(
        @alignOf(c.IRawElementProviderFragment),
    );
    try testing.expectEqual(uia_e_element_not_available, call(pane.?, "Navigate", .{
        c.NavigateDirection_Parent,
        &unavailable_navigation,
    }));
    try testing.expect(unavailable_navigation == null);
    var unavailable_override: ?*c.IRawElementProviderSimple = @ptrFromInt(
        @alignOf(c.IRawElementProviderSimple),
    );
    try testing.expectEqual(uia_e_element_not_available, call(held_override, "GetOverrideProviderForHwnd", .{
        first_host.hwnd,
        &unavailable_override,
    }));
    try testing.expect(unavailable_override == null);
    var unavailable_host_property: c.VARIANT = std.mem.zeroes(c.VARIANT);
    unavailable_host_property.unnamed_0.unnamed_0.vt = c.VT_I4;
    try testing.expectEqual(uia_e_element_not_available, call(held_host.?, "GetPropertyValue", .{
        name_property_id,
        &unavailable_host_property,
    }));
    try testing.expectEqual(
        @as(c.VARTYPE, c.VT_EMPTY),
        unavailable_host_property.unnamed_0.unnamed_0.vt,
    );
    var unavailable_bounds: c.UiaRect = .{
        .left = 1,
        .top = 2,
        .width = 3,
        .height = 4,
    };
    try testing.expectEqual(uia_e_element_not_available, call(pane.?, "get_BoundingRectangle", .{
        &unavailable_bounds,
    }));
    try testing.expectEqual(std.mem.zeroes(c.UiaRect), unavailable_bounds);

    // Drop the owning page reference first. The two retained children and the
    // held root interface keep only the detached allocation alive.
    provider.release();
    _ = call(held_override, "Release", .{});
    try testing.expectEqual(@as(c.ULONG, 0), call(group.?, "Release", .{}));
    try testing.expectEqual(@as(c.ULONG, 0), call(pane.?, "Release", .{}));
    try testing.expectEqual(@as(c.ULONG, 0), call(held_host.?, "Release", .{}));
    try root_window.expectNotForeground();
}

test "UIA chrome provider initializes E_POINTER outputs and sweeps allocation failure" {
    const testing = std.testing;
    var apartment = try ComApartment.init(.allow_changed_mode);
    defer apartment.deinit();
    var root_window = try HiddenWindow.init();
    defer root_window.deinit();
    var first_host = try HiddenWindow.init();
    defer first_host.deinit();
    var second_host = try HiddenWindow.init();
    defer second_host.deinit();
    const shared = try testShared(
        testing.allocator,
        root_window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        1,
        11,
    );
    defer shared.release();

    const provider = try UiaChromeProvider.create(testing.allocator, shared);
    defer provider.release();
    defer provider.detach();
    try testing.expectEqual(c.E_POINTER, call(provider.simpleProvider(), "get_ProviderOptions", .{null}));
    try testing.expectEqual(c.E_POINTER, call(provider.simpleProvider(), "GetPatternProvider", .{
        c.UIA_TransformPatternId,
        null,
    }));
    try testing.expectEqual(c.E_POINTER, call(provider.simpleProvider(), "GetPropertyValue", .{
        name_property_id,
        null,
    }));
    try testing.expectEqual(c.E_POINTER, call(provider.simpleProvider(), "get_HostRawElementProvider", .{null}));
    try testing.expectEqual(c.E_POINTER, call(provider.fragmentProvider(), "Navigate", .{
        c.NavigateDirection_FirstChild,
        null,
    }));
    try testing.expectEqual(c.E_POINTER, call(provider.fragmentProvider(), "GetRuntimeId", .{null}));
    try testing.expectEqual(c.E_POINTER, call(provider.fragmentProvider(), "get_BoundingRectangle", .{null}));
    try testing.expectEqual(c.E_POINTER, call(provider.fragmentProvider(), "GetEmbeddedFragmentRoots", .{null}));
    try testing.expectEqual(c.E_POINTER, call(provider.fragmentProvider(), "get_FragmentRoot", .{null}));
    try testing.expectEqual(c.E_POINTER, call(provider.fragmentRootProvider(), "ElementProviderFromPoint", .{
        0.0,
        0.0,
        null,
    }));
    try testing.expectEqual(c.E_POINTER, call(provider.fragmentRootProvider(), "GetFocus", .{null}));
    try testing.expectEqual(c.E_POINTER, call(provider.hwndOverrideProvider(), "GetOverrideProviderForHwnd", .{
        first_host.hwnd,
        null,
    }));
    try testing.expectEqual(c.E_POINTER, call(provider.simpleProvider(), "QueryInterface", .{
        &iid_unknown,
        null,
    }));
    var initialized_qi: ?*anyopaque = @ptrFromInt(1);
    try testing.expectEqual(c.E_POINTER, call(provider.simpleProvider(), "QueryInterface", .{
        null,
        &initialized_qi,
    }));
    try testing.expect(initialized_qi == null);

    var child_fragment: ?*c.IRawElementProviderFragment = null;
    try testing.expectEqual(c.S_OK, call(provider.fragmentProvider(), "Navigate", .{
        c.NavigateDirection_FirstChild,
        &child_fragment,
    }));
    try testing.expect(child_fragment != null);
    defer _ = call(child_fragment.?, "Release", .{});
    const child = fromElementFragment(child_fragment.?);

    try testing.expectEqual(c.E_POINTER, call(&child.simple, "QueryInterface", .{
        &iid_unknown,
        null,
    }));
    try testing.expectEqual(c.E_POINTER, call(child_fragment.?, "QueryInterface", .{
        &iid_unknown,
        null,
    }));
    var initialized_child_qi: ?*anyopaque = @ptrFromInt(1);
    try testing.expectEqual(c.E_POINTER, call(&child.simple, "QueryInterface", .{
        null,
        &initialized_child_qi,
    }));
    try testing.expect(initialized_child_qi == null);
    initialized_child_qi = @ptrFromInt(1);
    try testing.expectEqual(c.E_POINTER, call(child_fragment.?, "QueryInterface", .{
        null,
        &initialized_child_qi,
    }));
    try testing.expect(initialized_child_qi == null);
    try testing.expectEqual(c.E_POINTER, call(&child.simple, "get_ProviderOptions", .{null}));
    try testing.expectEqual(c.E_POINTER, call(&child.simple, "GetPatternProvider", .{
        c.UIA_TransformPatternId,
        null,
    }));
    try testing.expectEqual(c.E_POINTER, call(&child.simple, "GetPropertyValue", .{
        name_property_id,
        null,
    }));
    try testing.expectEqual(c.E_POINTER, call(&child.simple, "get_HostRawElementProvider", .{null}));
    try testing.expectEqual(c.E_POINTER, call(child_fragment.?, "Navigate", .{
        c.NavigateDirection_FirstChild,
        null,
    }));
    try testing.expectEqual(c.E_POINTER, call(child_fragment.?, "GetRuntimeId", .{null}));
    try testing.expectEqual(c.E_POINTER, call(child_fragment.?, "get_BoundingRectangle", .{null}));
    try testing.expectEqual(c.E_POINTER, call(child_fragment.?, "GetEmbeddedFragmentRoots", .{null}));
    try testing.expectEqual(c.E_POINTER, call(child_fragment.?, "get_FragmentRoot", .{null}));

    const FailingArrayOps = struct {
        const Self = @This();

        array: c.SAFEARRAY = std.mem.zeroes(c.SAFEARRAY),
        put_count: usize = 0,
        destroy_count: usize = 0,

        fn create(
            userdata: ?*anyopaque,
            _: c.VARTYPE,
            _: c.ULONG,
        ) ?*c.SAFEARRAY {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            return &self.array;
        }

        fn put(
            userdata: ?*anyopaque,
            _: *c.SAFEARRAY,
            _: *c.LONG,
            _: *anyopaque,
        ) c.HRESULT {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.put_count += 1;
            return if (self.put_count == 2) c.E_FAIL else c.S_OK;
        }

        fn destroy(
            userdata: ?*anyopaque,
            _: *c.SAFEARRAY,
        ) c.HRESULT {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.destroy_count += 1;
            return c.S_OK;
        }

        fn ops(self: *@This()) SafeArrayOps {
            return .{
                .userdata = self,
                .create = Self.create,
                .put = Self.put,
                .destroy = Self.destroy,
            };
        }
    };
    var failing_array: FailingArrayOps = .{};
    var failed_runtime: ?*c.SAFEARRAY = null;
    const expected_runtime = shared.value.runtimeId(nodeIndex(&shared.value, .pane, 101)).?;
    try testing.expectEqual(c.E_FAIL, setRuntimeIdWithOps(
        &failed_runtime,
        expected_runtime,
        failing_array.ops(),
    ));
    try testing.expect(failed_runtime == null);
    try testing.expectEqual(@as(usize, 2), failing_array.put_count);
    try testing.expectEqual(@as(usize, 1), failing_array.destroy_count);
    failing_array.put_count = 0;
    failing_array.destroy_count = 0;
    var failed_rect: c.VARIANT = std.mem.zeroes(c.VARIANT);
    try testing.expectEqual(c.E_FAIL, setRectWithOps(
        &failed_rect,
        shared.value.root.bounds,
        failing_array.ops(),
    ));
    try testing.expectEqual(@as(c.VARTYPE, c.VT_EMPTY), failed_rect.unnamed_0.unnamed_0.vt);
    try testing.expectEqual(@as(usize, 2), failing_array.put_count);
    try testing.expectEqual(@as(usize, 1), failing_array.destroy_count);

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(
            testing.allocator,
            .{ .fail_index = fail_index },
        );
        const candidate = UiaChromeProvider.create(failing.allocator(), shared) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        var output: ?*c.IRawElementProviderFragment = @ptrFromInt(
            @alignOf(c.IRawElementProviderFragment),
        );
        const hr = call(candidate.fragmentProvider(), "Navigate", .{
            c.NavigateDirection_FirstChild,
            &output,
        });
        if (hr == c.E_OUTOFMEMORY) {
            try testing.expect(output == null);
        } else {
            try testing.expectEqual(c.S_OK, hr);
            try testing.expect(output != null);
            _ = call(output.?, "Release", .{});
        }
        candidate.detach();
        candidate.release();
        if (!failing.has_induced_failure) break;
    }
    try root_window.expectNotForeground();
    try first_host.expectNotForeground();
    try second_host.expectNotForeground();
}
