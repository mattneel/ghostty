//! Detachable UI Automation fragment provider for one Win32 tab page.
//!
//! Provider objects retain only immutable `UiaChromeModel` snapshots and
//! scalar element keys. They never retain a Tab, Window, Surface, split-tree,
//! or layout pointer, so client-held COM references remain safe after the live
//! page owner detaches.

const UiaChromeProvider = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.uia_chrome_provider);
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
const iid_transform_provider: c.GUID = .{
    .Data1 = 0x6829ddc4,
    .Data2 = 0x4f91,
    .Data3 = 0x4ffa,
    .Data4 = .{ 0xb8, 0x6f, 0xbd, 0x3e, 0x29, 0x87, 0xcb, 0x4c },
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

const structure_changed_event_id: c.EVENTID = 20002;
const automation_property_changed_event_id: c.EVENTID = 20004;

const group_control_type_id: c.LONG = 50026;
const thumb_control_type_id: c.LONG = 50027;
const pane_control_type_id: c.LONG = 50033;

const uia_e_element_not_available: c.HRESULT = @bitCast(@as(u32, c.UIA_E_ELEMENTNOTAVAILABLE));
const uia_e_element_not_enabled: c.HRESULT = @bitCast(@as(u32, c.UIA_E_ELEMENTNOTENABLED));
const uia_e_invalid_operation: c.HRESULT = @bitCast(@as(u32, c.UIA_E_INVALIDOPERATION));
const uia_e_not_supported: c.HRESULT = @bitCast(@as(u32, c.UIA_E_NOTSUPPORTED));
const rpc_e_wrong_thread: c.HRESULT = @bitCast(@as(u32, 0x8001010e));

const root_class_name = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyTabPage");
const group_class_name = std.unicode.utf8ToUtf16LeStringLiteral("GhosttySplitGroup");
const pane_class_name = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyTerminalPane");
const divider_class_name = std.unicode.utf8ToUtf16LeStringLiteral("GhosttySplitDivider");
const provider_description = std.unicode.utf8ToUtf16LeStringLiteral(
    "Ghostty Win32 UI Automation tab-page fragment provider",
);

/// Private posted-message identity for one provider allocation. A detached
/// provider may leave a stale page message behind while a replacement provider
/// is attached to the same HWND, so the queue token cannot be only a boolean.
var next_event_turn_cookie: std.atomic.Value(usize) = .init(1);

fn allocateEventTurnCookie() usize {
    var current = next_event_turn_cookie.load(.monotonic);
    while (true) {
        if (current == 0 or current == std.math.maxInt(usize))
            @panic("Win32 UIA chrome event-turn identity space exhausted");
        if (next_event_turn_cookie.cmpxchgWeak(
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

/// Pointer-free identity for one exact live split divider. The orientation is
/// structural: horizontal means a left/right split (and therefore a vertical
/// visual divider bar), while vertical means a top/bottom split.
pub const DividerActionKey = struct {
    generation: u64,
    divider_id: u64,
    handle_index: u32,
    structural_orientation: Model.Orientation,

    fn eql(self: DividerActionKey, other: DividerActionKey) bool {
        return self.generation == other.generation and
            self.divider_id == other.divider_id and
            self.handle_index == other.handle_index and
            self.structural_orientation == other.structural_orientation;
    }
};

/// Detachable owner callbacks. Only copied scalar identities cross this seam;
/// provider code never retains a live Tab, Window, Surface, tree, or layout.
pub const ActionCallbacks = struct {
    userdata: ?*anyopaque,
    focus_pane: *const fn (?*anyopaque, u64) c.HRESULT,
    move_divider: *const fn (?*anyopaque, DividerActionKey, f64, f64) c.HRESULT,
};

/// UIAutomationCore's process-global listener and event entry points are kept
/// behind this seam so event ordering, ownership, and failure behavior can be
/// exercised without registering a desktop-wide UIA client.
pub const EventSink = struct {
    userdata: ?*anyopaque = null,
    clients_are_listening: *const fn (?*anyopaque) bool = productionClientsAreListening,
    raise_structure: *const fn (
        ?*anyopaque,
        *c.IRawElementProviderSimple,
        c.StructureChangeType,
        [*c]c.INT,
        c.INT,
    ) c.HRESULT = productionRaiseStructure,
    raise_property: *const fn (
        ?*anyopaque,
        *c.IRawElementProviderSimple,
        c.PROPERTYID,
        c.VARIANT,
        c.VARIANT,
    ) c.HRESULT = productionRaiseProperty,
    /// Chrome never raises custom focus/selection automation events. Keeping
    /// this entry point injectable makes that negative contract observable.
    raise_automation: *const fn (
        ?*anyopaque,
        *c.IRawElementProviderSimple,
        c.EVENTID,
    ) c.HRESULT = productionRaiseAutomation,
    alloc_bstr: *const fn (?*anyopaque, []const u16) ?c.BSTR = productionAllocBstr,
    free_bstr: *const fn (?*anyopaque, c.BSTR) void = productionFreeBstr,
    safe_array_create: *const fn (?*anyopaque, c.VARTYPE, c.ULONG) ?*c.SAFEARRAY = safeArrayCreate,
    safe_array_put: *const fn (?*anyopaque, *c.SAFEARRAY, *c.LONG, *anyopaque) c.HRESULT = safeArrayPut,
    safe_array_destroy: *const fn (?*anyopaque, *c.SAFEARRAY) c.HRESULT = safeArrayDestroy,
};

/// Result of consuming one provider-owned posted event turn. A nested STA pump
/// is allowed to consume a queued token while the outer flush is active; only
/// the successful outer turn may schedule the still-dirty replacement.
pub const EventTurnClaim = enum {
    stale,
    busy,
    ready,
};

const EventKind = enum {
    structure,
    name,
    bounds,
    offscreen,
    focus,
};

const EventSlot = struct {
    count: u32 = 0,
    epoch: u64 = 0,
    baseline: ?*Model.Shared = null,

    fn active(self: *const EventSlot) bool {
        return self.count > 0;
    }

    fn matches(self: *const EventSlot, epoch: u64) bool {
        return self.active() and self.epoch == epoch;
    }

    fn replaceBaseline(self: *EventSlot, snapshot: *Model.Shared) void {
        if (self.baseline) |current| {
            if (current.value.revision > snapshot.value.revision or
                current == snapshot) return;
        }
        snapshot.addRef();
        const previous = self.baseline;
        self.baseline = snapshot;
        if (previous) |value| value.release();
    }

    fn clearBaseline(self: *EventSlot) void {
        if (self.baseline) |previous| {
            self.baseline = null;
            previous.release();
        }
    }
};

const EventSubscriptions = struct {
    structure: EventSlot = .{},
    name: EventSlot = .{},
    bounds: EventSlot = .{},
    offscreen: EventSlot = .{},
    focus: EventSlot = .{},

    fn count(self: EventSubscriptions) u64 {
        return @as(u64, self.structure.count) + self.name.count +
            self.bounds.count + self.offscreen.count + self.focus.count;
    }

    fn slot(self: *EventSubscriptions, kind: EventKind) *EventSlot {
        return switch (kind) {
            .structure => &self.structure,
            .name => &self.name,
            .bounds => &self.bounds,
            .offscreen => &self.offscreen,
            .focus => &self.focus,
        };
    }

    fn clear(self: *EventSubscriptions) void {
        inline for (std.meta.fields(EventSubscriptions)) |field| {
            const slot_value = &@field(self, field.name);
            slot_value.count = 0;
            slot_value.epoch +%= 1;
            slot_value.clearBaseline();
        }
    }
};

const EventSlotCapture = struct {
    epoch: u64 = 0,
    baseline: ?*Model.Shared = null,

    fn init(slot: *const EventSlot) EventSlotCapture {
        if (!slot.active()) return .{};
        if (slot.baseline) |snapshot| snapshot.addRef();
        return .{ .epoch = slot.epoch, .baseline = slot.baseline };
    }

    fn deinit(self: *EventSlotCapture) void {
        if (self.baseline) |snapshot| snapshot.release();
        self.* = undefined;
    }
};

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
event_turn_cookie: usize,
current: ?*Model.Shared,
action_callbacks: ?ActionCallbacks,
event_sink: EventSink = .{},
event_subscriptions: EventSubscriptions = .{},
exact_advice_observed: bool = false,
fallback_baseline: ?*Model.Shared = null,
fallback_epoch: u64 = 0,
fallback_armed: bool = false,
event_dirty: bool = false,
event_turn_queued: bool = false,
flushing_events: bool = false,
detached: bool = false,

pub fn create(
    alloc: Allocator,
    initial: *Model.Shared,
    action_callbacks: ActionCallbacks,
) Allocator.Error!*UiaChromeProvider {
    return createWithEventSink(alloc, initial, action_callbacks, .{});
}

pub fn createWithEventSink(
    alloc: Allocator,
    initial: *Model.Shared,
    action_callbacks: ActionCallbacks,
    event_sink: EventSink,
) Allocator.Error!*UiaChromeProvider {
    const self = try alloc.create(UiaChromeProvider);
    initial.addRef();
    self.* = .{
        .alloc = alloc,
        .ui_thread_id = c.GetCurrentThreadId(),
        .hwnd = hwndFromInt(initial.value.root.hwnd),
        .provider_id = initial.value.provider_id,
        .event_turn_cookie = allocateEventTurnCookie(),
        .current = initial,
        .action_callbacks = action_callbacks,
        .event_sink = event_sink,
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
    if (self.event_subscriptions.count() > 0 or self.fallback_armed)
        self.event_dirty = true;
    return c.S_OK;
}

/// Publication itself never calls UIAutomationCore. The page schedules this
/// dirty boundary onto a later window-message turn after committing its own
/// revision, at which point `flushPublishedEvents` may enter external code.
pub fn eventDeliveryPending(self: *const UiaChromeProvider) bool {
    return self.isUiThread() and !self.detached and self.event_dirty and
        (self.event_subscriptions.count() > 0 or self.fallback_armed);
}

/// Coalesce dirty chrome delivery onto one later page-window turn. The provider
/// owns both the HWND and token, so a detached/replaced provider cannot let an
/// old message consume a newer provider's work.
pub fn schedulePublishedEventTurn(
    self: *UiaChromeProvider,
    message_id: c.UINT,
) bool {
    if (!self.eventDeliveryPending() or self.event_turn_queued or
        self.hwnd == null or c.IsWindow(self.hwnd) == 0)
    {
        return false;
    }
    if (c.PostMessageW(
        self.hwnd,
        message_id,
        @intCast(self.event_turn_cookie),
        0,
    ) == 0) {
        log.warn("unable to schedule UIA chrome event flush error={d}", .{
            c.GetLastError(),
        });
        return false;
    }
    self.event_turn_queued = true;
    return true;
}

/// Claim the exact provider allocation represented by a posted message before
/// entering the externally reentrant event sink. Busy nested dispatch consumes
/// its token deliberately; the outer successful flush replaces it afterward.
pub fn claimPublishedEventTurn(
    self: *UiaChromeProvider,
    cookie: c.WPARAM,
) EventTurnClaim {
    if (!self.isUiThread() or self.detached or !self.event_turn_queued or
        cookie != self.event_turn_cookie)
    {
        return .stale;
    }
    self.event_turn_queued = false;
    return if (self.flushing_events) .busy else .ready;
}

pub fn publishedEventTurnQueued(self: *const UiaChromeProvider) bool {
    return self.isUiThread() and !self.detached and self.event_turn_queued;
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
    const hwnd = self.hwnd;
    _ = providerAddRef(self);
    const result = c.UiaReturnRawElementProvider(hwnd, wparam, lparam, &self.simple);
    if (!self.detached and self.hwnd == hwnd and self.current != null)
        self.armFallbackFromCurrent();
    _ = providerRelease(self);
    return result;
}

/// Clear all owner-visible state before asking UIAutomationCore to disconnect.
/// Retained children keep only this now-detached allocation alive.
pub fn detach(self: *UiaChromeProvider) void {
    std.debug.assert(self.isUiThread());
    if (self.detached) return;
    self.detached = true;
    self.action_callbacks = null;
    self.event_dirty = false;
    self.event_turn_queued = false;
    self.event_subscriptions.clear();
    self.clearFallback();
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
    std.debug.assert(self.event_subscriptions.count() == 0);
    std.debug.assert(!self.event_turn_queued);
    std.debug.assert(self.fallback_baseline == null);
    std.debug.assert(!self.fallback_armed);
    const alloc = self.alloc;
    self.* = undefined;
    alloc.destroy(self);
}

fn armFallbackFromCurrent(self: *UiaChromeProvider) void {
    if (self.detached or self.exact_advice_observed or self.fallback_armed or
        self.event_subscriptions.count() > 0) return;
    const snapshot = self.current orelse return;
    snapshot.addRef();
    self.fallback_baseline = snapshot;
    self.fallback_epoch +%= 1;
    self.fallback_armed = true;
    self.event_dirty = false;
}

fn clearFallback(self: *UiaChromeProvider) void {
    self.fallback_epoch +%= 1;
    self.fallback_armed = false;
    if (self.fallback_baseline) |previous| {
        self.fallback_baseline = null;
        previous.release();
    }
}

fn observeExactAdvice(self: *UiaChromeProvider) void {
    if (self.exact_advice_observed) return;
    self.exact_advice_observed = true;
    self.clearFallback();
    self.event_dirty = false;
}

const EventBoundary = union(enum) {
    fallback: u64,
    exact: struct {
        kind: EventKind,
        epoch: u64,
    },
};

const CapturedSlot = struct {
    kind: EventKind,
    active: bool,
    capture: EventSlotCapture,

    fn init(kind: EventKind, slot: *const EventSlot) CapturedSlot {
        return .{
            .kind = kind,
            .active = slot.active(),
            .capture = EventSlotCapture.init(slot),
        };
    }

    fn deinit(self: *CapturedSlot) void {
        self.capture.deinit();
        self.* = undefined;
    }
};

const OwnedVariant = struct {
    value: c.VARIANT = std.mem.zeroes(c.VARIANT),
    allocation: union(enum) {
        none,
        bstr: c.BSTR,
        array: *c.SAFEARRAY,
    } = .none,

    fn deinit(self: *OwnedVariant, sink: EventSink) void {
        switch (self.allocation) {
            .none => {},
            .bstr => |value| sink.free_bstr(sink.userdata, value),
            .array => |value| _ = sink.safe_array_destroy(sink.userdata, value),
        }
        self.* = undefined;
    }
};

const PreparedProperty = struct {
    boundary: EventBoundary,
    subject: Model.Subject,
    sender: *c.IRawElementProviderSimple,
    child: ?*ChromeElement,
    property_id: c.PROPERTYID,
    old_value: OwnedVariant,
    new_value: OwnedVariant,

    fn deinit(self: *PreparedProperty, sink: EventSink) void {
        self.old_value.deinit(sink);
        self.new_value.deinit(sink);
        if (self.child) |child| _ = child.release();
        self.* = undefined;
    }
};

/// Deliver the newest published chrome boundary. All diffs and owned VARIANT
/// payloads are prepared before any baseline advances or UIA callback runs.
/// A failed preparation therefore leaves the prior boundary retryable.
pub fn flushPublishedEvents(self: *UiaChromeProvider) c.HRESULT {
    if (!self.isUiThread()) return rpc_e_wrong_thread;
    if (self.detached) return uia_e_element_not_available;
    if (!self.event_dirty or
        (self.event_subscriptions.count() == 0 and !self.fallback_armed))
    {
        return c.S_FALSE;
    }
    if (self.flushing_events) return uia_e_invalid_operation;

    // Every sink operation is externally reentrant, including listener probes
    // and test-injected allocation hooks. Keep the detachable COM allocation
    // alive until all captures and prepared senders have been released.
    _ = providerAddRef(self);
    defer _ = providerRelease(self);
    self.flushing_events = true;
    defer self.flushing_events = false;

    return if (self.event_subscriptions.count() > 0)
        self.flushAdvisedEvents()
    else
        self.flushFallbackEvents();
}

fn flushAdvisedEvents(self: *UiaChromeProvider) c.HRESULT {
    var captures = [_]CapturedSlot{
        CapturedSlot.init(.structure, &self.event_subscriptions.structure),
        CapturedSlot.init(.name, &self.event_subscriptions.name),
        CapturedSlot.init(.bounds, &self.event_subscriptions.bounds),
        CapturedSlot.init(.offscreen, &self.event_subscriptions.offscreen),
        CapturedSlot.init(.focus, &self.event_subscriptions.focus),
    };
    defer for (&captures) |*capture| capture.deinit();

    for (captures) |capture| {
        if (capture.active and capture.capture.baseline == null)
            return uia_e_invalid_operation;
    }

    var target: ?*Model.Shared = null;
    const current_hr = self.acquireCurrent(&target);
    if (current_hr < 0) return current_hr;
    defer target.?.release();

    var properties: std.ArrayList(PreparedProperty) = .empty;
    defer {
        for (properties.items) |*property| property.deinit(self.event_sink);
        properties.deinit(self.alloc);
    }
    var structure_boundary: ?EventBoundary = null;

    for (captures) |capture| {
        if (!capture.active) continue;
        var delta = Model.diff(
            self.alloc,
            &capture.capture.baseline.?.value,
            &target.?.value,
            diffMask(capture.kind),
        ) catch return c.E_OUTOFMEMORY;
        defer delta.deinit();
        const boundary: EventBoundary = .{ .exact = .{
            .kind = capture.kind,
            .epoch = capture.capture.epoch,
        } };
        if (delta.structure_changed) structure_boundary = boundary;
        for (delta.properties) |change| {
            const prepare_hr = self.appendPreparedProperty(
                &properties,
                capture.capture.baseline.?,
                target.?,
                change,
                boundary,
            );
            if (prepare_hr < 0) return prepare_hr;
        }
    }

    if (self.detached or self.current != target.?) return c.S_OK;
    for (captures) |capture| {
        if (!capture.active) continue;
        const slot = self.event_subscriptions.slot(capture.kind);
        if (slot.matches(capture.capture.epoch))
            slot.replaceBaseline(target.?);
    }
    if (self.current == target.? and self.exactBaselinesMatch(target.?))
        self.event_dirty = false;

    if (structure_boundary) |boundary| {
        if (self.boundaryMatches(boundary, target.?, .root)) {
            const raise_hr = self.event_sink.raise_structure(
                self.event_sink.userdata,
                &self.simple,
                c.StructureChangeType_ChildrenInvalidated,
                null,
                0,
            );
            if (raise_hr < 0) log.warn(
                "StructureChanged raise failed hr=0x{X}",
                .{@as(u32, @bitCast(raise_hr))},
            );
        }
    }
    self.raisePreparedProperties(target.?, properties.items);
    return c.S_OK;
}

fn flushFallbackEvents(self: *UiaChromeProvider) c.HRESULT {
    const epoch = self.fallback_epoch;
    const baseline = self.fallback_baseline orelse {
        if (self.fallbackMatches(epoch)) {
            self.clearFallback();
            self.event_dirty = false;
        }
        return c.S_FALSE;
    };
    baseline.addRef();
    defer baseline.release();

    const listening = self.event_sink.clients_are_listening(
        self.event_sink.userdata,
    );
    if (!self.fallbackMatches(epoch)) return c.S_OK;
    if (!listening) {
        self.clearFallback();
        self.event_dirty = false;
        return c.S_FALSE;
    }

    var target: ?*Model.Shared = null;
    const current_hr = self.acquireCurrent(&target);
    if (current_hr < 0) return current_hr;
    defer target.?.release();

    var delta = Model.diff(
        self.alloc,
        &baseline.value,
        &target.?.value,
        Model.DiffMask.all,
    ) catch return c.E_OUTOFMEMORY;
    defer delta.deinit();

    const boundary: EventBoundary = .{ .fallback = epoch };
    var properties: std.ArrayList(PreparedProperty) = .empty;
    defer {
        for (properties.items) |*property| property.deinit(self.event_sink);
        properties.deinit(self.alloc);
    }
    for (delta.properties) |change| {
        const prepare_hr = self.appendPreparedProperty(
            &properties,
            baseline,
            target.?,
            change,
            boundary,
        );
        if (prepare_hr < 0) return prepare_hr;
    }

    if (!self.boundaryMatches(boundary, target.?, .root)) return c.S_OK;
    self.replaceFallbackBaseline(target.?);
    self.event_dirty = false;

    if (delta.structure_changed and
        self.boundaryMatches(boundary, target.?, .root))
    {
        const raise_hr = self.event_sink.raise_structure(
            self.event_sink.userdata,
            &self.simple,
            c.StructureChangeType_ChildrenInvalidated,
            null,
            0,
        );
        if (raise_hr < 0) log.warn(
            "StructureChanged raise failed hr=0x{X}",
            .{@as(u32, @bitCast(raise_hr))},
        );
    }
    self.raisePreparedProperties(target.?, properties.items);
    return c.S_OK;
}

fn appendPreparedProperty(
    self: *UiaChromeProvider,
    properties: *std.ArrayList(PreparedProperty),
    old: *Model.Shared,
    new: *Model.Shared,
    change: Model.PropertyChange,
    boundary: EventBoundary,
) c.HRESULT {
    var old_value: OwnedVariant = .{};
    var hr = preparePropertyVariant(
        self.event_sink,
        &old.value,
        change.subject,
        change.property,
        &old_value,
    );
    if (hr < 0) return hr;
    var old_owned = true;
    defer if (old_owned) old_value.deinit(self.event_sink);

    var new_value: OwnedVariant = .{};
    hr = preparePropertyVariant(
        self.event_sink,
        &new.value,
        change.subject,
        change.property,
        &new_value,
    );
    if (hr < 0) return hr;
    var new_owned = true;
    defer if (new_owned) new_value.deinit(self.event_sink);

    var child: ?*ChromeElement = null;
    const sender = switch (change.subject) {
        .root => &self.simple,
        .node => |key| blk: {
            if (new.value.resolve(key) == null) return c.E_UNEXPECTED;
            child = ChromeElement.create(self.alloc, self, key) catch
                return c.E_OUTOFMEMORY;
            break :blk &child.?.simple;
        },
    };
    var child_owned = child != null;
    defer {
        if (child_owned) _ = child.?.release();
    }

    properties.append(self.alloc, .{
        .boundary = boundary,
        .subject = change.subject,
        .sender = sender,
        .child = child,
        .property_id = propertyId(change.property),
        .old_value = old_value,
        .new_value = new_value,
    }) catch return c.E_OUTOFMEMORY;
    old_owned = false;
    new_owned = false;
    child_owned = false;
    return c.S_OK;
}

fn raisePreparedProperties(
    self: *UiaChromeProvider,
    target: *Model.Shared,
    properties: []PreparedProperty,
) void {
    for (properties) |property| {
        if (!self.boundaryMatches(
            property.boundary,
            target,
            property.subject,
        )) continue;
        const raise_hr = self.event_sink.raise_property(
            self.event_sink.userdata,
            property.sender,
            property.property_id,
            property.old_value.value,
            property.new_value.value,
        );
        if (raise_hr < 0) log.warn(
            "property changed raise failed id={d} hr=0x{X}",
            .{ property.property_id, @as(u32, @bitCast(raise_hr)) },
        );
    }
}

fn fallbackMatches(self: *const UiaChromeProvider, epoch: u64) bool {
    return !self.detached and self.fallback_armed and
        self.event_subscriptions.count() == 0 and
        self.fallback_epoch == epoch;
}

fn boundaryMatches(
    self: *UiaChromeProvider,
    boundary: EventBoundary,
    target: *Model.Shared,
    subject: Model.Subject,
) bool {
    if (self.detached or self.current != target) return false;
    switch (subject) {
        .root => {},
        .node => |key| if (target.value.resolve(key) == null) return false,
    }
    return switch (boundary) {
        .fallback => |epoch| self.fallbackMatches(epoch),
        .exact => |exact| self.event_subscriptions
            .slot(exact.kind).matches(exact.epoch),
    };
}

fn replaceFallbackBaseline(
    self: *UiaChromeProvider,
    snapshot: *Model.Shared,
) void {
    if (self.fallback_baseline) |current| {
        if (current.value.revision > snapshot.value.revision or
            current == snapshot) return;
    }
    snapshot.addRef();
    const previous = self.fallback_baseline;
    self.fallback_baseline = snapshot;
    if (previous) |value| value.release();
}

fn exactBaselinesMatch(
    self: *UiaChromeProvider,
    snapshot: *Model.Shared,
) bool {
    if (self.event_subscriptions.count() == 0) return false;
    inline for (std.meta.fields(EventSubscriptions)) |field| {
        const slot = &@field(self.event_subscriptions, field.name);
        if (slot.active() and slot.baseline != snapshot) return false;
    }
    return true;
}

fn diffMask(kind: EventKind) Model.DiffMask {
    return switch (kind) {
        .structure => .{ .structure = true },
        .name => .{ .name = true },
        .bounds => .{ .bounds = true },
        .offscreen => .{ .offscreen = true },
        .focus => .{ .focus = true },
    };
}

fn propertyId(property: Model.Property) c.PROPERTYID {
    return switch (property) {
        .name => name_property_id,
        .bounds => bounding_rectangle_property_id,
        .offscreen => is_offscreen_property_id,
        .focus => has_keyboard_focus_property_id,
    };
}

fn preparePropertyVariant(
    sink: EventSink,
    model: *const Model,
    subject: Model.Subject,
    property: Model.Property,
    output: *OwnedVariant,
) c.HRESULT {
    output.* = .{};
    const node: ?*const Model.Node = switch (subject) {
        .root => null,
        .node => |key| if (model.resolve(key)) |index|
            &model.nodes[index]
        else
            return c.E_UNEXPECTED,
    };
    switch (property) {
        .name => {
            const value: []const u16 = switch (subject) {
                .root => model.root.name,
                .node => node.?.name,
            };
            const allocated = sink.alloc_bstr(sink.userdata, value) orelse
                return c.E_OUTOFMEMORY;
            output.value.unnamed_0.unnamed_0.vt = c.VT_BSTR;
            output.value.unnamed_0.unnamed_0.unnamed_0.bstrVal = allocated;
            output.allocation = .{ .bstr = allocated };
        },
        .bounds => {
            const rect = switch (subject) {
                .root => model.root.bounds,
                .node => node.?.bounds,
            };
            const array = sink.safe_array_create(
                sink.userdata,
                c.VT_R8,
                4,
            ) orelse return c.E_OUTOFMEMORY;
            var transferred = false;
            defer {
                if (!transferred)
                    _ = sink.safe_array_destroy(sink.userdata, array);
            }
            const values = [_]f64{ rect.x, rect.y, rect.width, rect.height };
            for (values, 0..) |component, i| {
                var index: c.LONG = @intCast(i);
                var value = component;
                const put_hr = sink.safe_array_put(
                    sink.userdata,
                    array,
                    &index,
                    @ptrCast(&value),
                );
                if (put_hr < 0) return put_hr;
            }
            output.value.unnamed_0.unnamed_0.vt = @intCast(c.VT_ARRAY | c.VT_R8);
            output.value.unnamed_0.unnamed_0.unnamed_0.parray = array;
            output.allocation = .{ .array = array };
            transferred = true;
        },
        .offscreen => {
            const value = switch (subject) {
                .root => model.root.offscreen,
                .node => node.?.offscreen,
            };
            _ = setBoolResult(&output.value, value);
        },
        .focus => {
            if (node == null or node.?.kind != .pane) return c.E_UNEXPECTED;
            _ = setBoolResult(&output.value, node.?.target.pane.focused);
        },
    }
    return c.S_OK;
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
    transform: c.ITransformProvider = .{ .lpVtbl = @constCast(&element_transform_vtable) },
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
    } else if (guidEqual(riid, &iid_transform_provider) and
        this.key.kind == .divider)
    {
        output[0] = &this.transform;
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

fn elementTransformQueryInterface(
    this: [*c]c.ITransformProvider,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    return elementQueryInterface(fromElementTransform(this), riid, output);
}

fn elementTransformAddRef(this: [*c]c.ITransformProvider) callconv(.c) c.ULONG {
    return fromElementTransform(this).addRef();
}

fn elementTransformRelease(this: [*c]c.ITransformProvider) callconv(.c) c.ULONG {
    return fromElementTransform(this).release();
}

fn getProviderOptions(
    output: [*c]c.ProviderOptions,
    override_provider: bool,
) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = c.ProviderOptions_ServerSideProvider |
        c.ProviderOptions_UseComThreading |
        c.ProviderOptions_ProviderOwnsSetFocus |
        (if (override_provider) c.ProviderOptions_OverrideProvider else 0);
    return c.S_OK;
}

fn rootSimpleGetProviderOptions(
    _: [*c]c.IRawElementProviderSimple,
    output: [*c]c.ProviderOptions,
) callconv(.c) c.HRESULT {
    return getProviderOptions(output, false);
}

fn elementSimpleGetProviderOptions(
    this: [*c]c.IRawElementProviderSimple,
    output: [*c]c.ProviderOptions,
) callconv(.c) c.HRESULT {
    return getProviderOptions(
        output,
        fromElementSimple(this).key.kind == .pane,
    );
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
    pattern_id: c.PATTERNID,
    output: [*c]?*c.IUnknown,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    var shared: ?*Model.Shared = null;
    var index: u32 = 0;
    const hr = fromElementSimple(this).acquireResolved(&shared, &index);
    if (hr < 0) return hr;
    defer shared.?.release();
    if (pattern_id == c.UIA_TransformPatternId and
        shared.?.value.nodes[index].kind == .divider)
    {
        output[0] = @ptrCast(&fromElementSimple(this).transform);
        _ = fromElementSimple(this).addRef();
    }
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
            .pane, .split_group => c.S_OK,
            .divider => setI4(
                output,
                dividerVisualOrientationValue(node.target.divider.orientation),
            ),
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
    const pane_id = pane_id: {
        const node = &shared.?.value.nodes[index];
        if (node.kind != .pane) {
            shared.?.release();
            return uia_e_not_supported;
        }
        if (!node.enabled) {
            shared.?.release();
            return uia_e_element_not_enabled;
        }
        break :pane_id node.target.pane.pane_id;
    };
    const callbacks = self.owner.action_callbacks orelse {
        shared.?.release();
        return uia_e_element_not_available;
    };

    // A reentrant owner callback may publish, remove this pane, detach the
    // provider, and release the client's last external reference. Retain this
    // exact COM object while holding no snapshot or live-model pointer.
    _ = self.addRef();
    defer _ = self.release();
    {
        const previous = shared.?;
        shared = null;
        previous.release();
    }
    const callback_hr = callbacks.focus_pane(callbacks.userdata, pane_id);

    var current: ?*Model.Shared = null;
    var current_index: u32 = 0;
    const current_hr = self.acquireResolved(&current, &current_index);
    if (current_hr < 0) return current_hr;
    defer current.?.release();
    const current_node = &current.?.value.nodes[current_index];
    if (current_node.kind != .pane or
        current_node.target.pane.pane_id != pane_id)
    {
        return uia_e_element_not_available;
    }
    return callback_hr;
}

fn dividerActionKey(node: *const Model.Node) ?DividerActionKey {
    if (node.kind != .divider) return null;
    return .{
        .generation = node.target.divider.generation,
        .divider_id = node.id,
        .handle_index = node.target.divider.handle_index,
        .structural_orientation = node.target.divider.orientation,
    };
}

fn elementTransformMove(
    this: [*c]c.ITransformProvider,
    x: f64,
    y: f64,
) callconv(.c) c.HRESULT {
    const self = fromElementTransform(this);
    var shared: ?*Model.Shared = null;
    var index: u32 = 0;
    const hr = self.acquireResolved(&shared, &index);
    if (hr < 0) return hr;
    const key = key: {
        const node = &shared.?.value.nodes[index];
        const value = dividerActionKey(node) orelse {
            shared.?.release();
            return uia_e_not_supported;
        };
        if (!node.enabled) {
            shared.?.release();
            return uia_e_element_not_enabled;
        }
        if (node.offscreen) {
            shared.?.release();
            return uia_e_element_not_available;
        }
        break :key value;
    };
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) {
        shared.?.release();
        return c.E_INVALIDARG;
    }
    const callbacks = self.owner.action_callbacks orelse {
        shared.?.release();
        return uia_e_element_not_available;
    };

    _ = self.addRef();
    defer _ = self.release();
    {
        const previous = shared.?;
        shared = null;
        previous.release();
    }
    const callback_hr = callbacks.move_divider(callbacks.userdata, key, x, y);

    var current: ?*Model.Shared = null;
    var current_index: u32 = 0;
    const current_hr = self.acquireResolved(&current, &current_index);
    if (current_hr < 0) return current_hr;
    defer current.?.release();
    const current_key = dividerActionKey(&current.?.value.nodes[current_index]) orelse
        return uia_e_element_not_available;
    if (!current_key.eql(key)) return uia_e_element_not_available;
    return callback_hr;
}

fn validateCurrentDivider(self: *ChromeElement) c.HRESULT {
    var shared: ?*Model.Shared = null;
    var index: u32 = 0;
    const hr = self.acquireResolved(&shared, &index);
    if (hr < 0) return hr;
    defer shared.?.release();
    const node = &shared.?.value.nodes[index];
    if (node.kind != .divider) return uia_e_not_supported;
    return c.S_OK;
}

fn elementTransformResize(
    this: [*c]c.ITransformProvider,
    _: f64,
    _: f64,
) callconv(.c) c.HRESULT {
    const hr = validateCurrentDivider(fromElementTransform(this));
    if (hr < 0) return hr;
    return uia_e_invalid_operation;
}

fn elementTransformRotate(
    this: [*c]c.ITransformProvider,
    _: f64,
) callconv(.c) c.HRESULT {
    const hr = validateCurrentDivider(fromElementTransform(this));
    if (hr < 0) return hr;
    return uia_e_invalid_operation;
}

fn elementTransformGetCanMove(
    this: [*c]c.ITransformProvider,
    output: [*c]c.BOOL,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = c.FALSE;
    const self = fromElementTransform(this);
    var shared: ?*Model.Shared = null;
    var index: u32 = 0;
    const hr = self.acquireResolved(&shared, &index);
    if (hr < 0) return hr;
    defer shared.?.release();
    if (shared.?.value.nodes[index].kind != .divider) return uia_e_not_supported;
    output[0] = c.TRUE;
    return c.S_OK;
}

fn elementTransformGetCanResize(
    this: [*c]c.ITransformProvider,
    output: [*c]c.BOOL,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = c.FALSE;
    const self = fromElementTransform(this);
    var shared: ?*Model.Shared = null;
    var index: u32 = 0;
    const hr = self.acquireResolved(&shared, &index);
    if (hr < 0) return hr;
    defer shared.?.release();
    if (shared.?.value.nodes[index].kind != .divider) return uia_e_not_supported;
    return c.S_OK;
}

fn elementTransformGetCanRotate(
    this: [*c]c.ITransformProvider,
    output: [*c]c.BOOL,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = c.FALSE;
    const self = fromElementTransform(this);
    var shared: ?*Model.Shared = null;
    var index: u32 = 0;
    const hr = self.acquireResolved(&shared, &index);
    if (hr < 0) return hr;
    defer shared.?.release();
    if (shared.?.value.nodes[index].kind != .divider) return uia_e_not_supported;
    return c.S_OK;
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
        if (node.kind != .pane or
            node.parent == null or
            node.target.pane.host_hwnd != hwnd_value) continue;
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
    event_id: c.EVENTID,
    property_ids: [*c]c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    const self = fromAdviseEvents(this);
    var shared: ?*Model.Shared = null;
    const hr = self.acquireCurrent(&shared);
    if (hr < 0) return hr;
    defer shared.?.release();
    self.observeExactAdvice();

    var additions: AdviceCounts = .{};
    const parse_hr = adviceCounts(event_id, property_ids, &additions);
    if (parse_hr < 0) return parse_hr;
    // Once UIAutomationCore calls the exact advice interface it owns event
    // discovery for this provider allocation, even when this particular event
    // is native-owned or outside our mapped chrome set. Never fall back to a
    // process-global listener probe after exact advice has been observed.
    if (additions.total() == 0) return c.S_OK;

    inline for (std.meta.fields(AdviceCounts)) |field| {
        const amount = @field(additions, field.name);
        const slot = self.event_subscriptions.slot(
            @field(EventKind, field.name),
        );
        if (amount > std.math.maxInt(u32) - slot.count)
            return c.E_UNEXPECTED;
    }

    const first_exact = self.event_subscriptions.count() == 0;
    if (first_exact) {
        self.clearFallback();
        self.event_dirty = false;
    }
    inline for (std.meta.fields(AdviceCounts)) |field| {
        const amount = @field(additions, field.name);
        if (amount != 0) {
            const slot = self.event_subscriptions.slot(
                @field(EventKind, field.name),
            );
            if (!slot.active()) {
                slot.epoch +%= 1;
                slot.replaceBaseline(shared.?);
            }
            slot.count += amount;
        }
    }
    return c.S_OK;
}

fn adviseEventRemoved(
    this: [*c]c.IRawElementProviderAdviseEvents,
    event_id: c.EVENTID,
    property_ids: [*c]c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    const self = fromAdviseEvents(this);
    var shared: ?*Model.Shared = null;
    const hr = self.acquireCurrent(&shared);
    if (hr < 0) return hr;
    defer shared.?.release();
    self.observeExactAdvice();

    var removals: AdviceCounts = .{};
    const parse_hr = adviceCounts(event_id, property_ids, &removals);
    if (parse_hr < 0) return parse_hr;
    inline for (std.meta.fields(AdviceCounts)) |field| {
        const amount = @field(removals, field.name);
        if (amount != 0) {
            const slot = self.event_subscriptions.slot(
                @field(EventKind, field.name),
            );
            slot.count -|= amount;
            if (!slot.active() and slot.baseline != null) {
                slot.epoch +%= 1;
                slot.clearBaseline();
            }
        }
    }
    if (self.event_subscriptions.count() == 0) self.event_dirty = false;
    return c.S_OK;
}

const AdviceCounts = struct {
    structure: u32 = 0,
    name: u32 = 0,
    bounds: u32 = 0,
    offscreen: u32 = 0,
    focus: u32 = 0,

    fn total(self: AdviceCounts) u64 {
        return @as(u64, self.structure) + self.name + self.bounds +
            self.offscreen + self.focus;
    }

    fn increment(self: *AdviceCounts, kind: EventKind) c.HRESULT {
        // A property SAFEARRAY describes one handler registration. Duplicate
        // IDs in that borrowed array must not inflate its AddRef-like count.
        switch (kind) {
            .structure => self.structure = 1,
            .name => self.name = 1,
            .bounds => self.bounds = 1,
            .offscreen => self.offscreen = 1,
            .focus => self.focus = 1,
        }
        return c.S_OK;
    }
};

fn adviceCounts(
    event_id: c.EVENTID,
    property_ids: [*c]c.SAFEARRAY,
    output: *AdviceCounts,
) c.HRESULT {
    output.* = .{};
    if (event_id == structure_changed_event_id)
        return output.increment(.structure);
    if (event_id != automation_property_changed_event_id or
        property_ids == null) return c.S_OK;

    var lower: c.LONG = 0;
    var upper: c.LONG = 0;
    var hr = c.SafeArrayGetLBound(property_ids, 1, &lower);
    if (hr < 0) return hr;
    hr = c.SafeArrayGetUBound(property_ids, 1, &upper);
    if (hr < 0) return hr;
    if (upper < lower) return c.S_OK;

    var index = lower;
    while (true) {
        var property_id: c.PROPERTYID = 0;
        hr = c.SafeArrayGetElement(property_ids, &index, &property_id);
        if (hr < 0) return hr;
        const kind: ?EventKind = switch (property_id) {
            name_property_id => .name,
            bounding_rectangle_property_id => .bounds,
            is_offscreen_property_id => .offscreen,
            has_keyboard_focus_property_id => .focus,
            else => null,
        };
        if (kind) |value| {
            hr = output.increment(value);
            if (hr < 0) return hr;
        }
        if (index == upper) break;
        index += 1;
    }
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

fn productionClientsAreListening(_: ?*anyopaque) bool {
    return c.UiaClientsAreListening() != 0;
}

fn productionRaiseStructure(
    _: ?*anyopaque,
    provider: *c.IRawElementProviderSimple,
    change_type: c.StructureChangeType,
    runtime_id: [*c]c.INT,
    runtime_id_len: c.INT,
) c.HRESULT {
    return c.UiaRaiseStructureChangedEvent(
        provider,
        change_type,
        runtime_id,
        runtime_id_len,
    );
}

fn productionRaiseProperty(
    _: ?*anyopaque,
    provider: *c.IRawElementProviderSimple,
    property_id: c.PROPERTYID,
    old_value: c.VARIANT,
    new_value: c.VARIANT,
) c.HRESULT {
    return c.UiaRaiseAutomationPropertyChangedEvent(
        provider,
        property_id,
        old_value,
        new_value,
    );
}

fn productionRaiseAutomation(
    _: ?*anyopaque,
    provider: *c.IRawElementProviderSimple,
    event_id: c.EVENTID,
) c.HRESULT {
    return c.UiaRaiseAutomationEvent(provider, event_id);
}

fn productionAllocBstr(_: ?*anyopaque, value: []const u16) ?c.BSTR {
    return c.SysAllocStringLen(
        if (value.len == 0) null else value.ptr,
        @intCast(value.len),
    );
}

fn productionFreeBstr(_: ?*anyopaque, value: c.BSTR) void {
    c.SysFreeString(value);
}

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

fn dividerVisualOrientationValue(structural: Model.Orientation) c.LONG {
    return switch (structural) {
        .horizontal => c.OrientationType_Vertical,
        .vertical => c.OrientationType_Horizontal,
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

fn fromElementTransform(this: [*c]c.ITransformProvider) *ChromeElement {
    return @fieldParentPtr("transform", @as(*c.ITransformProvider, @ptrCast(this)));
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

const element_transform_vtable: c.ITransformProviderVtbl = .{
    .QueryInterface = elementTransformQueryInterface,
    .AddRef = elementTransformAddRef,
    .Release = elementTransformRelease,
    .Move = elementTransformMove,
    .Resize = elementTransformResize,
    .Rotate = elementTransformRotate,
    .get_CanMove = elementTransformGetCanMove,
    .get_CanResize = elementTransformGetCanResize,
    .get_CanRotate = elementTransformGetCanRotate,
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
const Accessibility = @import("Accessibility.zig");
const UiaTextProvider = @import("UiaTextProvider.zig");
const UiaTextSnapshot = @import("UiaTextSnapshot.zig");
const AutomationClient = UiaTestFixtures.AutomationClient;
const ComApartment = UiaTestFixtures.ComApartment;
const HiddenWindow = UiaTestFixtures.HiddenWindow;
const PendingQuit = UiaTestFixtures.PendingQuit;
const native = @import("native.zig");

const HiddenChildWindow = struct {
    hwnd: c.HWND,

    fn init(parent: c.HWND) !HiddenChildWindow {
        const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
            return error.GetModuleHandleFailed);
        const hwnd = c.CreateWindowExW(
            c.WS_EX_NOACTIVATE,
            std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
            null,
            c.WS_CHILD | c.WS_VISIBLE,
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

fn testNoopFocusPane(_: ?*anyopaque, _: u64) c.HRESULT {
    return c.S_OK;
}

fn testNoopMoveDivider(
    _: ?*anyopaque,
    _: DividerActionKey,
    _: f64,
    _: f64,
) c.HRESULT {
    return c.S_OK;
}

fn testNoopActionCallbacks() ActionCallbacks {
    return .{
        .userdata = null,
        .focus_pane = testNoopFocusPane,
        .move_divider = testNoopMoveDivider,
    };
}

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

fn textProviderTestSubclassProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
    subclass_id: c.UINT_PTR,
    ref_data: c.DWORD_PTR,
) callconv(.winapi) c.LRESULT {
    const provider: *UiaTextProvider = @ptrFromInt(ref_data);
    if (message == c.WM_GETOBJECT) {
        if (provider.wmGetObject(wparam, lparam)) |result| return result;
    } else if (message == c.WM_NCDESTROY) {
        _ = c.RemoveWindowSubclass(hwnd, textProviderTestSubclassProc, subclass_id);
    }
    return c.DefSubclassProc(hwnd, message, wparam, lparam);
}

fn testTextGeneration(_: ?*anyopaque, output: *u64) c.HRESULT {
    output.* = 1;
    return c.S_OK;
}

fn testTextBuildSnapshot(
    _: ?*anyopaque,
    output: *?*UiaTextSnapshot.Shared,
) c.HRESULT {
    output.* = null;
    return uia_e_element_not_available;
}

fn testTextState(_: ?*anyopaque, output: *UiaTextProvider.State) c.HRESULT {
    output.* = .{
        .focused = false,
        .focusable = true,
        .enabled = true,
        .offscreen = true,
    };
    return c.S_OK;
}

fn testTextGeometry(_: ?*anyopaque, output: *UiaTextSnapshot.Geometry) c.HRESULT {
    output.* = .{
        .visible = false,
        .focused = false,
    };
    return c.S_OK;
}

fn testTextSelect(
    _: ?*anyopaque,
    _: u64,
    _: ?UiaTextSnapshot.PointRange,
    _: bool,
) c.HRESULT {
    return uia_e_element_not_available;
}

fn testTextScrollIntoView(
    _: ?*anyopaque,
    _: u64,
    _: UiaTextSnapshot.RowRange,
    _: bool,
) c.HRESULT {
    return uia_e_element_not_available;
}

fn testTextCallbacks() UiaTextProvider.Callbacks {
    return .{
        .userdata = null,
        .generation = testTextGeneration,
        .build_snapshot = testTextBuildSnapshot,
        .state = testTextState,
        .geometry = testTextGeometry,
        .select = testTextSelect,
        .scroll_into_view = testTextScrollIntoView,
    };
}

pub const NativeTextWindow = struct {
    window: HiddenChildWindow,
    provider: *UiaTextProvider,
    subclass_id: c.UINT_PTR,

    pub fn init(
        alloc: Allocator,
        parent: c.HWND,
        subclass_id: c.UINT_PTR,
        name: []const u8,
    ) !NativeTextWindow {
        var window = try HiddenChildWindow.init(parent);
        errdefer window.deinit();
        const provider = try UiaTextProvider.create(
            alloc,
            window.hwnd,
            name,
            testTextCallbacks(),
        );
        errdefer {
            provider.detach();
            provider.release();
        }
        if (c.SetWindowSubclass(
            window.hwnd,
            textProviderTestSubclassProc,
            subclass_id,
            @intFromPtr(provider),
        ) == 0) return error.InstallTextProviderSubclassFailed;
        return .{
            .window = window,
            .provider = provider,
            .subclass_id = subclass_id,
        };
    }

    pub fn deinit(self: *NativeTextWindow) void {
        if (self.window.hwnd != null and c.IsWindow(self.window.hwnd) != 0) {
            _ = c.RemoveWindowSubclass(
                self.window.hwnd,
                textProviderTestSubclassProc,
                self.subclass_id,
            );
        }
        self.provider.detach();
        self.provider.release();
        self.window.deinit();
        self.* = undefined;
    }

    pub fn hwnd(self: *const NativeTextWindow) c.HWND {
        return self.window.hwnd;
    }
};

fn testShared(
    alloc: Allocator,
    root_hwnd: c.HWND,
    first_host: c.HWND,
    second_host: c.HWND,
    revision: u64,
    structure_generation: u64,
) !*Model.Shared {
    return testSharedWithZoom(
        alloc,
        root_hwnd,
        first_host,
        second_host,
        revision,
        structure_generation,
        null,
    );
}

fn testSharedWithZoom(
    alloc: Allocator,
    root_hwnd: c.HWND,
    first_host: c.HWND,
    second_host: c.HWND,
    revision: u64,
    structure_generation: u64,
    zoomed_pane_id: ?u64,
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
        .zoomed_pane_id = zoomed_pane_id,
    });
}

fn testSinglePaneShared(
    alloc: Allocator,
    root_hwnd: c.HWND,
    host_hwnd: c.HWND,
    revision: u64,
    structure_generation: u64,
    pane_id: u64,
) !*Model.Shared {
    const source_nodes = [_]Model.SourceNode{
        .{ .pane = .{
            .pane_id = pane_id,
            .name = std.unicode.utf8ToUtf16LeStringLiteral("Only pane"),
            .automation_id = std.unicode.utf8ToUtf16LeStringLiteral("only-pane"),
            .host_hwnd = @intFromPtr(host_hwnd),
            .bounds = .{ .x = -300, .y = -180, .width = 280, .height = 120 },
            .active = true,
            .focused = true,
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
        .root_node = 0,
    });
}

const EventFocus = enum { none, first, second };

const EventSnapshotOptions = struct {
    revision: u64,
    structure_generation: u64 = 1,
    root_name: []const u16 = std.unicode.utf8ToUtf16LeStringLiteral("Event root old"),
    first_name: []const u16 = std.unicode.utf8ToUtf16LeStringLiteral("Event pane one old"),
    second_name: []const u16 = std.unicode.utf8ToUtf16LeStringLiteral("Event pane two old"),
    root_bounds: Model.Rect = .{ .x = -500, .y = -300, .width = 400, .height = 200 },
    first_bounds: Model.Rect = .{ .x = -480, .y = -280, .width = 178, .height = 160 },
    second_bounds: Model.Rect = .{ .x = -298, .y = -280, .width = 178, .height = 160 },
    root_offscreen: bool = false,
    first_offscreen: bool = false,
    second_offscreen: bool = false,
    focus: EventFocus = .first,
};

fn testEventShared(
    alloc: Allocator,
    root_hwnd: c.HWND,
    first_host: c.HWND,
    second_host: c.HWND,
    options: EventSnapshotOptions,
) !*Model.Shared {
    const first_focused = options.focus == .first;
    const second_focused = options.focus == .second;
    const group_id = options.structure_generation * 100 + 31;
    const divider_id = options.structure_generation * 100 + 32;
    const source_nodes = [_]Model.SourceNode{
        .{ .pane = .{
            .pane_id = 101,
            .name = options.first_name,
            .automation_id = std.unicode.utf8ToUtf16LeStringLiteral("event-pane-101"),
            .host_hwnd = @intFromPtr(first_host),
            .bounds = options.first_bounds,
            .offscreen = options.first_offscreen,
            .active = first_focused,
            .focused = first_focused,
        } },
        .{ .pane = .{
            .pane_id = 202,
            .name = options.second_name,
            .automation_id = std.unicode.utf8ToUtf16LeStringLiteral("event-pane-202"),
            .host_hwnd = @intFromPtr(second_host),
            .bounds = options.second_bounds,
            .offscreen = options.second_offscreen,
            .active = second_focused,
            .focused = second_focused,
        } },
        .{ .split = .{
            .group_id = group_id,
            .divider_id = divider_id,
            .handle_index = 11,
            .orientation = .horizontal,
            .left = 0,
            .right = 1,
            .group_name = std.unicode.utf8ToUtf16LeStringLiteral("Event split group"),
            .group_automation_id = std.unicode.utf8ToUtf16LeStringLiteral("event-split-group"),
            .divider_name = std.unicode.utf8ToUtf16LeStringLiteral("Event split divider"),
            .divider_automation_id = std.unicode.utf8ToUtf16LeStringLiteral("event-split-divider"),
            .bounds = .{ .x = -480, .y = -280, .width = 360, .height = 160 },
            .divider_bounds = .{ .x = -302, .y = -280, .width = 4, .height = 160 },
            .containing_bounds = .{ .x = -480, .y = -280, .width = 360, .height = 160 },
            .divider_thickness = 4,
        } },
    };
    return Model.Shared.create(alloc, .{
        .provider_id = 0x1122334455667788,
        .revision = options.revision,
        .structure_generation = options.structure_generation,
        .root = .{
            .name = options.root_name,
            .automation_id = std.unicode.utf8ToUtf16LeStringLiteral("event-tab-page"),
            .hwnd = @intFromPtr(root_hwnd),
            .bounds = options.root_bounds,
            .offscreen = options.root_offscreen,
        },
        .nodes = &source_nodes,
        .root_node = 2,
    });
}

fn testNativeSinglePaneShared(
    alloc: Allocator,
    root_hwnd: c.HWND,
    host_hwnd: c.HWND,
    provider_id: u64,
    pane_id: u64,
    name: []const u16,
) !*Model.Shared {
    const source_nodes = [_]Model.SourceNode{
        .{ .pane = .{
            .pane_id = pane_id,
            .name = name,
            .automation_id = std.unicode.utf8ToUtf16LeStringLiteral(
                "native-terminal-pane",
            ),
            .host_hwnd = @intFromPtr(host_hwnd),
            .bounds = .{ .x = -32_000, .y = -32_000, .width = 320, .height = 160 },
            .offscreen = true,
            .active = true,
        } },
    };
    return Model.Shared.create(alloc, .{
        .provider_id = provider_id,
        .revision = 1,
        .structure_generation = 1,
        .root = .{
            .name = name,
            .automation_id = std.unicode.utf8ToUtf16LeStringLiteral(
                "native-tab-page",
            ),
            .hwnd = @intFromPtr(root_hwnd),
            .bounds = .{ .x = -32_000, .y = -32_000, .width = 320, .height = 160 },
            .offscreen = true,
        },
        .nodes = &source_nodes,
        .root_node = 0,
    });
}

fn testPointerLParam(pointer: anytype) c.LPARAM {
    return @bitCast(@intFromPtr(pointer));
}

fn expectAutomationElementsEqual(
    automation: *c.IUIAutomation,
    actual: *c.IUIAutomationElement,
    expected: *c.IUIAutomationElement,
) !void {
    try std.testing.expect(try automationElementsEqual(
        automation,
        actual,
        expected,
    ));
}

fn automationElementsEqual(
    automation: *c.IUIAutomation,
    actual: *c.IUIAutomationElement,
    expected: *c.IUIAutomationElement,
) !bool {
    var equal: c.BOOL = c.FALSE;
    try std.testing.expectEqual(c.S_OK, call(automation, "CompareElements", .{
        actual,
        expected,
        &equal,
    }));
    return equal == c.TRUE;
}

fn expectNativeControllerFor(
    automation: *c.IUIAutomation,
    tab_item: *c.IUIAutomationElement,
    expected_page: *c.IUIAutomationElement,
) !void {
    var relation: ?*c.IUIAutomationElementArray = null;
    try std.testing.expectEqual(c.S_OK, call(
        tab_item,
        "get_CurrentControllerFor",
        .{&relation},
    ));
    try std.testing.expect(relation != null);
    defer _ = call(relation.?, "Release", .{});

    var length: c.INT = 0;
    try std.testing.expectEqual(c.S_OK, call(
        relation.?,
        "get_Length",
        .{&length},
    ));
    try std.testing.expectEqual(@as(c.INT, 1), length);

    var page: ?*c.IUIAutomationElement = null;
    try std.testing.expectEqual(c.S_OK, call(
        relation.?,
        "GetElement",
        .{ 0, &page },
    ));
    try std.testing.expect(page != null);
    defer _ = call(page.?, "Release", .{});
    try expectAutomationElementsEqual(automation, page.?, expected_page);
}

const native_text_pattern_id: c.PATTERNID = 10014;
const native_text_pattern_2_id: c.PATTERNID = 10024;
const native_text_subtree_node_limit: usize = 64;

const NativeTextMatchState = struct {
    visited: usize = 0,
    expected: []const *c.IUIAutomationElement,
    seen: []bool,
};

fn nativeElementHasPattern(
    element: *c.IUIAutomationElement,
    pattern_id: c.PATTERNID,
) !bool {
    var pattern: ?*c.IUnknown = null;
    const hr = call(element, "GetCurrentPattern", .{ pattern_id, &pattern });
    if (hr < 0) {
        if (pattern) |value| _ = call(value, "Release", .{});
        try std.testing.expect(hr >= 0);
    }
    if (pattern) |value| {
        _ = call(value, "Release", .{});
        return true;
    }
    return false;
}

fn expectNativeAutomationId(
    element: *c.IUIAutomationElement,
    expected: []const u16,
) !void {
    var automation_id: c.BSTR = null;
    try std.testing.expectEqual(c.S_OK, call(
        element,
        "get_CurrentAutomationId",
        .{&automation_id},
    ));
    try std.testing.expect(automation_id != null);
    defer c.SysFreeString(automation_id);
    try std.testing.expectEqualSlices(
        u16,
        expected,
        automation_id[0..c.SysStringLen(automation_id)],
    );
}

fn inspectNativeTextSubtree(
    automation: *c.IUIAutomation,
    walker: *c.IUIAutomationTreeWalker,
    element: *c.IUIAutomationElement,
    state: *NativeTextMatchState,
) !void {
    state.visited += 1;
    try std.testing.expect(state.visited <= native_text_subtree_node_limit);

    const has_text = try nativeElementHasPattern(element, native_text_pattern_id);
    const has_text_2 = try nativeElementHasPattern(element, native_text_pattern_2_id);
    try std.testing.expectEqual(has_text, has_text_2);
    if (has_text) {
        var match: ?usize = null;
        for (state.expected, 0..) |expected, index| {
            if (!try automationElementsEqual(automation, element, expected))
                continue;
            try std.testing.expect(match == null);
            match = index;
        }
        try std.testing.expect(match != null);
        try std.testing.expect(!state.seen[match.?]);
        state.seen[match.?] = true;
    }

    var child: ?*c.IUIAutomationElement = null;
    const child_hr = call(walker, "GetFirstChildElement", .{ element, &child });
    if (child_hr != c.S_OK) {
        if (child) |value| _ = call(value, "Release", .{});
        try std.testing.expectEqual(c.S_OK, child_hr);
        return;
    }
    while (child) |current| {
        child = null;
        defer _ = call(current, "Release", .{});
        try inspectNativeTextSubtree(
            automation,
            walker,
            current,
            state,
        );

        var next: ?*c.IUIAutomationElement = null;
        const next_hr = call(walker, "GetNextSiblingElement", .{
            current,
            &next,
        });
        if (next_hr != c.S_OK) {
            if (next) |value| _ = call(value, "Release", .{});
            try std.testing.expectEqual(c.S_OK, next_hr);
            return;
        }
        child = next;
    }
}

fn expectNativeTextProviders(
    automation: *c.IUIAutomation,
    walker: *c.IUIAutomationTreeWalker,
    page: *c.IUIAutomationElement,
    renderer_hwnds: []const c.HWND,
) !void {
    const alloc = std.testing.allocator;
    const renderers = try alloc.alloc(*c.IUIAutomationElement, renderer_hwnds.len);
    defer alloc.free(renderers);
    var initialized: usize = 0;
    defer for (renderers[0..initialized]) |renderer| {
        _ = call(renderer, "Release", .{});
    };
    for (renderer_hwnds, 0..) |renderer_hwnd, index| {
        var renderer: ?*c.IUIAutomationElement = null;
        try std.testing.expectEqual(c.S_OK, call(automation, "ElementFromHandle", .{
            renderer_hwnd,
            &renderer,
        }));
        try std.testing.expect(renderer != null);
        renderers[index] = renderer.?;
        initialized += 1;
        try std.testing.expect(try nativeElementHasPattern(
            renderer.?,
            native_text_pattern_id,
        ));
        try std.testing.expect(try nativeElementHasPattern(
            renderer.?,
            native_text_pattern_2_id,
        ));
    }

    const seen = try alloc.alloc(bool, renderers.len);
    defer alloc.free(seen);
    @memset(seen, false);
    var state: NativeTextMatchState = .{
        .expected = renderers,
        .seen = seen,
    };
    try inspectNativeTextSubtree(
        automation,
        walker,
        page,
        &state,
    );
    for (state.seen) |matched| try std.testing.expect(matched);
}

fn expectExactlyOneNativeTextProvider(
    automation: *c.IUIAutomation,
    walker: *c.IUIAutomationTreeWalker,
    page: *c.IUIAutomationElement,
    renderer_hwnd: c.HWND,
) !void {
    return expectNativeTextProviders(
        automation,
        walker,
        page,
        &.{renderer_hwnd},
    );
}

pub fn expectNativePageTextProviders(
    page_hwnd: c.HWND,
    renderer_hwnds: []const c.HWND,
) !void {
    var automation = try AutomationClient.init();
    defer automation.deinit();
    var page: ?*c.IUIAutomationElement = null;
    try std.testing.expectEqual(c.S_OK, call(automation.interface, "ElementFromHandle", .{
        page_hwnd,
        &page,
    }));
    try std.testing.expect(page != null);
    defer _ = call(page.?, "Release", .{});

    var raw_walker: ?*c.IUIAutomationTreeWalker = null;
    try std.testing.expectEqual(c.S_OK, call(
        automation.interface,
        "get_RawViewWalker",
        .{&raw_walker},
    ));
    try std.testing.expect(raw_walker != null);
    defer _ = call(raw_walker.?, "Release", .{});
    try expectNativeTextProviders(
        automation.interface,
        raw_walker.?,
        page.?,
        renderer_hwnds,
    );

    var control_walker: ?*c.IUIAutomationTreeWalker = null;
    try std.testing.expectEqual(c.S_OK, call(
        automation.interface,
        "get_ControlViewWalker",
        .{&control_walker},
    ));
    try std.testing.expect(control_walker != null);
    defer _ = call(control_walker.?, "Release", .{});
    try expectNativeTextProviders(
        automation.interface,
        control_walker.?,
        page.?,
        renderer_hwnds,
    );
}

fn expectNativeChromeRelations(
    automation: *c.IUIAutomation,
    owner_hwnd: c.HWND,
    tab_control: c.HWND,
    expected_pages: []const c.HWND,
    expected_page_names: []const []const u16,
    expected_renderers: []const c.HWND,
) !void {
    try std.testing.expectEqual(expected_pages.len, expected_page_names.len);
    try std.testing.expectEqual(expected_pages.len, expected_renderers.len);

    var owner: ?*c.IUIAutomationElement = null;
    try std.testing.expectEqual(c.S_OK, call(automation, "ElementFromHandle", .{
        owner_hwnd,
        &owner,
    }));
    try std.testing.expect(owner != null);
    defer _ = call(owner.?, "Release", .{});

    var tabs: ?*c.IUIAutomationElement = null;
    try std.testing.expectEqual(c.S_OK, call(automation, "ElementFromHandle", .{
        tab_control,
        &tabs,
    }));
    try std.testing.expect(tabs != null);
    defer _ = call(tabs.?, "Release", .{});

    var control_walker: ?*c.IUIAutomationTreeWalker = null;
    try std.testing.expectEqual(c.S_OK, call(
        automation,
        "get_ControlViewWalker",
        .{&control_walker},
    ));
    try std.testing.expect(control_walker != null);
    defer _ = call(control_walker.?, "Release", .{});

    var raw_walker: ?*c.IUIAutomationTreeWalker = null;
    try std.testing.expectEqual(c.S_OK, call(
        automation,
        "get_RawViewWalker",
        .{&raw_walker},
    ));
    try std.testing.expect(raw_walker != null);
    defer _ = call(raw_walker.?, "Release", .{});

    var tab_item: ?*c.IUIAutomationElement = null;
    try std.testing.expectEqual(c.S_OK, call(
        control_walker.?,
        "GetFirstChildElement",
        .{ tabs.?, &tab_item },
    ));

    for (
        expected_pages,
        expected_page_names,
        expected_renderers,
    ) |page_hwnd, expected_name, renderer_hwnd| {
        try std.testing.expect(tab_item != null);
        const current_item = tab_item.?;
        defer _ = call(current_item, "Release", .{});

        var item_type: c.CONTROLTYPEID = 0;
        try std.testing.expectEqual(c.S_OK, call(
            current_item,
            "get_CurrentControlType",
            .{&item_type},
        ));
        try std.testing.expectEqual(
            @as(c.CONTROLTYPEID, c.UIA_TabItemControlTypeId),
            item_type,
        );

        var page: ?*c.IUIAutomationElement = null;
        try std.testing.expectEqual(c.S_OK, call(
            automation,
            "ElementFromHandle",
            .{ page_hwnd, &page },
        ));
        try std.testing.expect(page != null);
        defer _ = call(page.?, "Release", .{});

        var page_type: c.CONTROLTYPEID = 0;
        try std.testing.expectEqual(c.S_OK, call(
            page.?,
            "get_CurrentControlType",
            .{&page_type},
        ));
        try std.testing.expectEqual(
            @as(c.CONTROLTYPEID, pane_control_type_id),
            page_type,
        );

        var page_name: c.BSTR = null;
        try std.testing.expectEqual(c.S_OK, call(
            page.?,
            "get_CurrentName",
            .{&page_name},
        ));
        try std.testing.expect(page_name != null);
        defer c.SysFreeString(page_name);
        try std.testing.expectEqualSlices(
            u16,
            expected_name,
            page_name[0..c.SysStringLen(page_name)],
        );

        // Establish that the renderer provider and its native HWND ancestry
        // are independently healthy before checking custom-fragment merging.
        const host_hwnd = c.GetParent(renderer_hwnd) orelse
            return error.NativeRendererHostMissing;
        var host: ?*c.IUIAutomationElement = null;
        try std.testing.expectEqual(c.S_OK, call(automation, "ElementFromHandle", .{
            host_hwnd,
            &host,
        }));
        try std.testing.expect(host != null);
        defer _ = call(host.?, "Release", .{});
        try expectExactlyOneNativeTextProvider(
            automation,
            raw_walker.?,
            host.?,
            renderer_hwnd,
        );

        try expectNativeControllerFor(automation, current_item, page.?);

        var raw_parent: ?*c.IUIAutomationElement = null;
        try std.testing.expectEqual(c.S_OK, call(
            raw_walker.?,
            "GetParentElement",
            .{ page.?, &raw_parent },
        ));
        try std.testing.expect(raw_parent != null);
        defer _ = call(raw_parent.?, "Release", .{});
        try expectAutomationElementsEqual(automation, raw_parent.?, owner.?);

        try expectExactlyOneNativeTextProvider(
            automation,
            raw_walker.?,
            page.?,
            renderer_hwnd,
        );
        try expectExactlyOneNativeTextProvider(
            automation,
            control_walker.?,
            page.?,
            renderer_hwnd,
        );

        var next_item: ?*c.IUIAutomationElement = null;
        try std.testing.expectEqual(c.S_OK, call(
            control_walker.?,
            "GetNextSiblingElement",
            .{ current_item, &next_item },
        ));
        tab_item = next_item;
    }
    try std.testing.expect(tab_item == null);
}

const FakeActionOwner = struct {
    provider: ?*UiaChromeProvider = null,
    focus_result: c.HRESULT = c.S_OK,
    move_result: c.HRESULT = c.S_OK,
    publish_on_focus: ?*Model.Shared = null,
    publish_on_move: ?*Model.Shared = null,
    detach_on_focus: bool = false,
    detach_on_move: bool = false,
    release_on_focus: ?*c.IUnknown = null,
    release_on_move: ?*c.IUnknown = null,
    focus_count: usize = 0,
    move_count: usize = 0,
    pane_id: u64 = 0,
    divider_key: DividerActionKey = .{
        .generation = 0,
        .divider_id = 0,
        .handle_index = 0,
        .structural_orientation = .horizontal,
    },
    move_x: f64 = 0,
    move_y: f64 = 0,
    reentrant_hr: c.HRESULT = c.S_OK,

    fn callbacks(self: *FakeActionOwner) ActionCallbacks {
        return .{
            .userdata = self,
            .focus_pane = focusPane,
            .move_divider = moveDivider,
        };
    }

    fn focusPane(userdata: ?*anyopaque, pane_id: u64) c.HRESULT {
        const self: *FakeActionOwner = @ptrCast(@alignCast(userdata.?));
        self.focus_count += 1;
        self.pane_id = pane_id;
        if (self.publish_on_focus) |next|
            self.reentrant_hr = self.provider.?.publish(next);
        if (self.detach_on_focus) self.provider.?.detach();
        if (self.release_on_focus) |unknown| {
            self.release_on_focus = null;
            _ = call(unknown, "Release", .{});
        }
        return self.focus_result;
    }

    fn moveDivider(
        userdata: ?*anyopaque,
        key: DividerActionKey,
        x: f64,
        y: f64,
    ) c.HRESULT {
        const self: *FakeActionOwner = @ptrCast(@alignCast(userdata.?));
        self.move_count += 1;
        self.divider_key = key;
        self.move_x = x;
        self.move_y = y;
        if (self.publish_on_move) |next|
            self.reentrant_hr = self.provider.?.publish(next);
        if (self.detach_on_move) self.provider.?.detach();
        if (self.release_on_move) |unknown| {
            self.release_on_move = null;
            _ = call(unknown, "Release", .{});
        }
        return self.move_result;
    }
};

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

const RecordedVariant = struct {
    valid: bool = true,
    variant_type: c.VARTYPE = c.VT_EMPTY,
    boolean: bool = false,
    rect: [4]f64 = .{ 0, 0, 0, 0 },
    text: [96]u16 = @splat(0),
    text_len: usize = 0,

    fn capture(value: c.VARIANT) RecordedVariant {
        var result: RecordedVariant = .{
            .variant_type = value.unnamed_0.unnamed_0.vt,
        };
        switch (value.unnamed_0.unnamed_0.vt) {
            c.VT_BSTR => {
                const bstr = value.unnamed_0.unnamed_0.unnamed_0.bstrVal;
                if (bstr == null) {
                    result.valid = false;
                    return result;
                }
                const units = bstr[0..c.SysStringLen(bstr)];
                result.text_len = @min(units.len, result.text.len);
                @memcpy(
                    result.text[0..result.text_len],
                    units[0..result.text_len],
                );
            },
            c.VT_BOOL => result.boolean =
                value.unnamed_0.unnamed_0.unnamed_0.boolVal == c.VARIANT_TRUE,
            c.VT_ARRAY | c.VT_R8 => {
                const array = value.unnamed_0.unnamed_0.unnamed_0.parray;
                if (array == null) {
                    result.valid = false;
                    return result;
                }
                for (&result.rect, 0..) |*component, i| {
                    var index: c.LONG = @intCast(i);
                    if (c.SafeArrayGetElement(array, &index, component) < 0) {
                        result.valid = false;
                        return result;
                    }
                }
            },
            else => result.valid = false,
        }
        return result;
    }
};

const FakeChromeEvent = struct {
    kind: enum { structure, property },
    property_id: c.PROPERTYID = 0,
    structure_type: c.StructureChangeType = c.StructureChangeType_ChildAdded,
    sender_query_hr: c.HRESULT = c.E_UNEXPECTED,
    sender_id: [96]u16 = @splat(0),
    sender_id_len: usize = 0,
    old_value: RecordedVariant = .{},
    new_value: RecordedVariant = .{},
};

const FakeChromeEventSink = struct {
    provider: ?*UiaChromeProvider = null,
    listening: bool = true,
    detach_on_listen: bool = false,
    detach_on_raise: bool = false,
    publish_on_raise: ?*Model.Shared = null,
    reenter_flush: bool = false,
    churn_property_advice_on_raise: ?*c.SAFEARRAY = null,
    listener_calls: usize = 0,
    structure_calls: usize = 0,
    property_calls: usize = 0,
    automation_calls: usize = 0,
    bstr_allocations: usize = 0,
    bstr_frees: usize = 0,
    array_create_attempts: usize = 0,
    array_creations: usize = 0,
    array_destroys: usize = 0,
    array_puts: usize = 0,
    fail_bstr_at: ?usize = null,
    fail_array_at: ?usize = null,
    fail_put_at: ?usize = null,
    fail_raise_at: ?usize = null,
    raise_attempts: usize = 0,
    publish_hr: c.HRESULT = c.S_OK,
    reentrant_flush_hr: c.HRESULT = c.S_OK,
    churn_remove_hr: c.HRESULT = c.S_OK,
    churn_add_hr: c.HRESULT = c.S_OK,
    overflowed: bool = false,
    events: [48]FakeChromeEvent = undefined,
    event_count: usize = 0,

    fn eventSink(self: *FakeChromeEventSink) EventSink {
        return .{
            .userdata = self,
            .clients_are_listening = clientsAreListening,
            .raise_structure = raiseStructure,
            .raise_property = raiseProperty,
            .raise_automation = raiseAutomation,
            .alloc_bstr = allocBstr,
            .free_bstr = freeBstr,
            .safe_array_create = createArray,
            .safe_array_put = putArray,
            .safe_array_destroy = destroyArray,
        };
    }

    fn clientsAreListening(userdata: ?*anyopaque) bool {
        const self: *FakeChromeEventSink = @ptrCast(@alignCast(userdata.?));
        self.listener_calls += 1;
        if (self.detach_on_listen) self.provider.?.detach();
        return self.listening;
    }

    fn raiseStructure(
        userdata: ?*anyopaque,
        sender: *c.IRawElementProviderSimple,
        change_type: c.StructureChangeType,
        runtime_id: [*c]c.INT,
        runtime_id_len: c.INT,
    ) c.HRESULT {
        const self: *FakeChromeEventSink = @ptrCast(@alignCast(userdata.?));
        self.structure_calls += 1;
        const raise_index = self.raise_attempts;
        self.raise_attempts += 1;
        if (runtime_id != null or runtime_id_len != 0) self.overflowed = true;
        var event: FakeChromeEvent = .{
            .kind = .structure,
            .structure_type = change_type,
        };
        captureSender(sender, &event);
        self.append(event);
        self.onRaise();
        return if (self.fail_raise_at == raise_index) c.E_FAIL else c.S_OK;
    }

    fn raiseProperty(
        userdata: ?*anyopaque,
        sender: *c.IRawElementProviderSimple,
        property_id: c.PROPERTYID,
        old_value: c.VARIANT,
        new_value: c.VARIANT,
    ) c.HRESULT {
        const self: *FakeChromeEventSink = @ptrCast(@alignCast(userdata.?));
        self.property_calls += 1;
        const raise_index = self.raise_attempts;
        self.raise_attempts += 1;
        var event: FakeChromeEvent = .{
            .kind = .property,
            .property_id = property_id,
            .old_value = RecordedVariant.capture(old_value),
            .new_value = RecordedVariant.capture(new_value),
        };
        captureSender(sender, &event);
        self.append(event);
        self.onRaise();
        return if (self.fail_raise_at == raise_index) c.E_FAIL else c.S_OK;
    }

    fn raiseAutomation(
        userdata: ?*anyopaque,
        _: *c.IRawElementProviderSimple,
        _: c.EVENTID,
    ) c.HRESULT {
        const self: *FakeChromeEventSink = @ptrCast(@alignCast(userdata.?));
        self.automation_calls += 1;
        return c.S_OK;
    }

    fn allocBstr(userdata: ?*anyopaque, value: []const u16) ?c.BSTR {
        const self: *FakeChromeEventSink = @ptrCast(@alignCast(userdata.?));
        const index = self.bstr_allocations;
        self.bstr_allocations += 1;
        if (self.fail_bstr_at == index) return null;
        return c.SysAllocStringLen(
            if (value.len == 0) null else value.ptr,
            @intCast(value.len),
        );
    }

    fn freeBstr(userdata: ?*anyopaque, value: c.BSTR) void {
        const self: *FakeChromeEventSink = @ptrCast(@alignCast(userdata.?));
        self.bstr_frees += 1;
        c.SysFreeString(value);
    }

    fn createArray(
        userdata: ?*anyopaque,
        element_type: c.VARTYPE,
        count: c.ULONG,
    ) ?*c.SAFEARRAY {
        const self: *FakeChromeEventSink = @ptrCast(@alignCast(userdata.?));
        const index = self.array_create_attempts;
        self.array_create_attempts += 1;
        if (self.fail_array_at == index) return null;
        self.array_creations += 1;
        return c.SafeArrayCreateVector(element_type, 0, count);
    }

    fn putArray(
        userdata: ?*anyopaque,
        array: *c.SAFEARRAY,
        index: *c.LONG,
        value: *anyopaque,
    ) c.HRESULT {
        const self: *FakeChromeEventSink = @ptrCast(@alignCast(userdata.?));
        const call_index = self.array_puts;
        self.array_puts += 1;
        if (self.fail_put_at == call_index) return c.E_FAIL;
        return c.SafeArrayPutElement(array, index, value);
    }

    fn destroyArray(userdata: ?*anyopaque, array: *c.SAFEARRAY) c.HRESULT {
        const self: *FakeChromeEventSink = @ptrCast(@alignCast(userdata.?));
        self.array_destroys += 1;
        return c.SafeArrayDestroy(array);
    }

    fn captureSender(
        sender: *c.IRawElementProviderSimple,
        event: *FakeChromeEvent,
    ) void {
        var value: c.VARIANT = std.mem.zeroes(c.VARIANT);
        event.sender_query_hr = call(sender, "GetPropertyValue", .{
            automation_id_property_id,
            &value,
        });
        defer _ = c.VariantClear(&value);
        if (event.sender_query_hr < 0 or
            value.unnamed_0.unnamed_0.vt != c.VT_BSTR) return;
        const bstr = value.unnamed_0.unnamed_0.unnamed_0.bstrVal;
        if (bstr == null) return;
        const units = bstr[0..c.SysStringLen(bstr)];
        event.sender_id_len = @min(units.len, event.sender_id.len);
        @memcpy(
            event.sender_id[0..event.sender_id_len],
            units[0..event.sender_id_len],
        );
    }

    fn append(self: *FakeChromeEventSink, event: FakeChromeEvent) void {
        if (self.event_count >= self.events.len) {
            self.overflowed = true;
            return;
        }
        self.events[self.event_count] = event;
        self.event_count += 1;
    }

    fn onRaise(self: *FakeChromeEventSink) void {
        if (self.churn_property_advice_on_raise) |ids| {
            self.churn_property_advice_on_raise = null;
            const advise = self.provider.?.adviseEventsProvider();
            self.churn_remove_hr = call(advise, "AdviseEventRemoved", .{
                automation_property_changed_event_id,
                ids,
            });
            self.churn_add_hr = call(advise, "AdviseEventAdded", .{
                automation_property_changed_event_id,
                ids,
            });
        }
        if (self.publish_on_raise) |next| {
            self.publish_on_raise = null;
            self.publish_hr = self.provider.?.publish(next);
        }
        if (self.reenter_flush) {
            self.reenter_flush = false;
            self.reentrant_flush_hr = self.provider.?.flushPublishedEvents();
        }
        if (self.detach_on_raise) {
            self.detach_on_raise = false;
            self.provider.?.detach();
        }
    }
};

fn propertyIdSafeArray(ids: []const c.PROPERTYID) !*c.SAFEARRAY {
    const array = c.SafeArrayCreateVector(c.VT_I4, 0, @intCast(ids.len)) orelse
        return error.OutOfMemory;
    errdefer _ = c.SafeArrayDestroy(array);
    for (ids, 0..) |property_id, i| {
        var index: c.LONG = @intCast(i);
        var value = property_id;
        const hr = c.SafeArrayPutElement(array, &index, &value);
        if (hr < 0) return error.SafeArrayPutFailed;
    }
    return array;
}

fn expectEventSender(event: FakeChromeEvent, expected: []const u16) !void {
    try std.testing.expectEqual(c.S_OK, event.sender_query_hr);
    try std.testing.expectEqualSlices(
        u16,
        expected,
        event.sender_id[0..event.sender_id_len],
    );
}

fn expectRecordedText(value: RecordedVariant, expected: []const u16) !void {
    try std.testing.expect(value.valid);
    try std.testing.expectEqual(@as(c.VARTYPE, c.VT_BSTR), value.variant_type);
    try std.testing.expectEqualSlices(u16, expected, value.text[0..value.text_len]);
}

const NativeChromeEventRecord = struct {
    property_count: std.atomic.Value(u32) = .init(0),
    structure_count: std.atomic.Value(u32) = .init(0),
    property_id: std.atomic.Value(c.PROPERTYID) = .init(0),
    property_type: std.atomic.Value(c.VARTYPE) = .init(c.VT_EMPTY),
    structure_type: std.atomic.Value(c.INT) = .init(-1),
    invalid: std.atomic.Value(bool) = .init(false),

    fn complete(self: *const NativeChromeEventRecord) bool {
        return self.property_count.load(.acquire) >= 1 and
            self.structure_count.load(.acquire) >= 1;
    }
};

const NativeChromePropertyHandler = struct {
    interface: c.IUIAutomationPropertyChangedEventHandler = .{
        .lpVtbl = @constCast(&native_chrome_property_handler_vtable),
    },
    ref_count: std.atomic.Value(c.ULONG) = .init(1),
    record: *NativeChromeEventRecord,

    fn fromInterface(
        this: [*c]c.IUIAutomationPropertyChangedEventHandler,
    ) *NativeChromePropertyHandler {
        return @fieldParentPtr(
            "interface",
            @as(*c.IUIAutomationPropertyChangedEventHandler, @ptrCast(this)),
        );
    }

    fn queryInterface(
        this: [*c]c.IUIAutomationPropertyChangedEventHandler,
        riid: [*c]const c.GUID,
        output: [*c]?*anyopaque,
    ) callconv(.c) c.HRESULT {
        if (riid == null or output == null) return c.E_POINTER;
        output[0] = null;
        if (!guidEqual(riid, &iid_unknown) and
            !guidEqual(riid, &c.IID_IUIAutomationPropertyChangedEventHandler))
        {
            return c.E_NOINTERFACE;
        }
        output[0] = @ptrCast(this);
        _ = NativeChromePropertyHandler.addRef(this);
        return c.S_OK;
    }

    fn addRef(
        this: [*c]c.IUIAutomationPropertyChangedEventHandler,
    ) callconv(.c) c.ULONG {
        const self = fromInterface(this);
        return self.ref_count.fetchAdd(1, .monotonic) + 1;
    }

    fn release(
        this: [*c]c.IUIAutomationPropertyChangedEventHandler,
    ) callconv(.c) c.ULONG {
        const self = fromInterface(this);
        const previous = self.ref_count.fetchSub(1, .release);
        std.debug.assert(previous > 0);
        if (previous == 1) _ = self.ref_count.load(.acquire);
        return previous - 1;
    }

    fn handle(
        this: [*c]c.IUIAutomationPropertyChangedEventHandler,
        sender: [*c]c.IUIAutomationElement,
        property_id: c.PROPERTYID,
        new_value: c.VARIANT,
    ) callconv(.c) c.HRESULT {
        const record = fromInterface(this).record;
        if (sender == null) record.invalid.store(true, .release);
        record.property_id.store(property_id, .release);
        record.property_type.store(new_value.unnamed_0.unnamed_0.vt, .release);
        _ = record.property_count.fetchAdd(1, .release);
        return c.S_OK;
    }
};

const NativeChromeStructureHandler = struct {
    interface: c.IUIAutomationStructureChangedEventHandler = .{
        .lpVtbl = @constCast(&native_chrome_structure_handler_vtable),
    },
    ref_count: std.atomic.Value(c.ULONG) = .init(1),
    record: *NativeChromeEventRecord,

    fn fromInterface(
        this: [*c]c.IUIAutomationStructureChangedEventHandler,
    ) *NativeChromeStructureHandler {
        return @fieldParentPtr(
            "interface",
            @as(*c.IUIAutomationStructureChangedEventHandler, @ptrCast(this)),
        );
    }

    fn queryInterface(
        this: [*c]c.IUIAutomationStructureChangedEventHandler,
        riid: [*c]const c.GUID,
        output: [*c]?*anyopaque,
    ) callconv(.c) c.HRESULT {
        if (riid == null or output == null) return c.E_POINTER;
        output[0] = null;
        if (!guidEqual(riid, &iid_unknown) and
            !guidEqual(riid, &c.IID_IUIAutomationStructureChangedEventHandler))
        {
            return c.E_NOINTERFACE;
        }
        output[0] = @ptrCast(this);
        _ = NativeChromeStructureHandler.addRef(this);
        return c.S_OK;
    }

    fn addRef(
        this: [*c]c.IUIAutomationStructureChangedEventHandler,
    ) callconv(.c) c.ULONG {
        const self = fromInterface(this);
        return self.ref_count.fetchAdd(1, .monotonic) + 1;
    }

    fn release(
        this: [*c]c.IUIAutomationStructureChangedEventHandler,
    ) callconv(.c) c.ULONG {
        const self = fromInterface(this);
        const previous = self.ref_count.fetchSub(1, .release);
        std.debug.assert(previous > 0);
        if (previous == 1) _ = self.ref_count.load(.acquire);
        return previous - 1;
    }

    fn handle(
        this: [*c]c.IUIAutomationStructureChangedEventHandler,
        sender: [*c]c.IUIAutomationElement,
        change_type: c.StructureChangeType,
        _: [*c]c.SAFEARRAY,
    ) callconv(.c) c.HRESULT {
        const record = fromInterface(this).record;
        if (sender == null) record.invalid.store(true, .release);
        record.structure_type.store(change_type, .release);
        _ = record.structure_count.fetchAdd(1, .release);
        return c.S_OK;
    }
};

const native_chrome_property_handler_vtable: c.IUIAutomationPropertyChangedEventHandlerVtbl = .{
    .QueryInterface = NativeChromePropertyHandler.queryInterface,
    .AddRef = NativeChromePropertyHandler.addRef,
    .Release = NativeChromePropertyHandler.release,
    .HandlePropertyChangedEvent = NativeChromePropertyHandler.handle,
};

const native_chrome_structure_handler_vtable: c.IUIAutomationStructureChangedEventHandlerVtbl = .{
    .QueryInterface = NativeChromeStructureHandler.queryInterface,
    .AddRef = NativeChromeStructureHandler.addRef,
    .Release = NativeChromeStructureHandler.release,
    .HandleStructureChangedEvent = NativeChromeStructureHandler.handle,
};

fn waitForNativeChromeMessages(timeout_ms: c.DWORD) void {
    _ = c.MsgWaitForMultipleObjectsEx(
        0,
        null,
        timeout_ms,
        c.QS_ALLINPUT,
        c.MWMO_INPUTAVAILABLE,
    );
}

fn pumpNativeChromeEvents(
    record: *const NativeChromeEventRecord,
    pending_quit: *?c.INT,
    timeout_ms: c.DWORD,
) bool {
    const deadline = c.GetTickCount64() + timeout_ms;
    while (true) {
        if (record.complete()) return c.GetTickCount64() <= deadline;
        if (!UiaTestFixtures.pumpMessageBatch(deadline, pending_quit))
            return false;
        if (record.complete()) return c.GetTickCount64() <= deadline;
        const now = c.GetTickCount64();
        if (now > deadline) return false;
        waitForNativeChromeMessages(@intCast(@min(deadline - now, 50)));
    }
}

fn quiesceNativeChromeEvents(
    record: *const NativeChromeEventRecord,
    property_handler: *const NativeChromePropertyHandler,
    structure_handler: *const NativeChromeStructureHandler,
    property_target_refs: c.ULONG,
    structure_target_refs: c.ULONG,
    pending_quit: *?c.INT,
    timeout_ms: c.DWORD,
) bool {
    const quiet_interval_ms: u64 = 100;
    const deadline = c.GetTickCount64() + timeout_ms;
    var last_property = record.property_count.load(.acquire);
    var last_structure = record.structure_count.load(.acquire);
    var quiet_since: ?u64 = null;
    while (true) {
        if (!UiaTestFixtures.pumpMessageBatch(deadline, pending_quit))
            return false;
        const now = c.GetTickCount64();
        if (now > deadline) return false;
        const property_count = record.property_count.load(.acquire);
        const structure_count = record.structure_count.load(.acquire);
        const released =
            property_handler.ref_count.load(.acquire) == property_target_refs and
            structure_handler.ref_count.load(.acquire) == structure_target_refs;
        if (property_count != last_property or structure_count != last_structure) {
            last_property = property_count;
            last_structure = structure_count;
            quiet_since = if (released) now else null;
        } else if (released) {
            const stable_since = quiet_since orelse blk: {
                quiet_since = now;
                break :blk now;
            };
            if (now - stable_since >= quiet_interval_ms) return true;
        } else {
            quiet_since = null;
        }
        const quiet_remaining = if (quiet_since) |stable_since|
            quiet_interval_ms -| (now - stable_since)
        else
            quiet_interval_ms;
        waitForNativeChromeMessages(@intCast(@min(
            @min(deadline - now, quiet_remaining),
            50,
        )));
    }
}

test "UIA chrome event advice tracks exact masks and deduplicates property ids" {
    const testing = std.testing;
    var apartment = try ComApartment.init(.allow_changed_mode);
    defer apartment.deinit();
    var window = try HiddenWindow.init();
    defer window.deinit();
    var first_host = try HiddenChildWindow.init(window.hwnd);
    defer first_host.deinit();
    var second_host = try HiddenChildWindow.init(window.hwnd);
    defer second_host.deinit();

    const initial = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{ .revision = 1 },
    );
    defer initial.release();
    var sink: FakeChromeEventSink = .{ .listening = false };
    const provider = try createWithEventSink(
        testing.allocator,
        initial,
        testNoopActionCallbacks(),
        sink.eventSink(),
    );
    sink.provider = provider;
    defer provider.release();
    defer provider.detach();

    provider.armFallbackFromCurrent();
    try testing.expect(provider.fallback_armed);
    const ids = try propertyIdSafeArray(&.{
        name_property_id,
        name_property_id,
        bounding_rectangle_property_id,
        39999,
    });
    defer _ = c.SafeArrayDestroy(ids);
    const advise = provider.adviseEventsProvider();
    try testing.expectEqual(c.S_OK, call(advise, "AdviseEventAdded", .{
        automation_property_changed_event_id,
        ids,
    }));
    try testing.expect(!provider.fallback_armed);
    try testing.expectEqual(@as(u32, 1), provider.event_subscriptions.name.count);
    try testing.expectEqual(@as(u32, 1), provider.event_subscriptions.bounds.count);
    try testing.expect(provider.event_subscriptions.name.baseline == initial);
    try testing.expect(provider.event_subscriptions.bounds.baseline == initial);

    try testing.expectEqual(c.S_OK, call(advise, "AdviseEventAdded", .{
        automation_property_changed_event_id,
        ids,
    }));
    try testing.expectEqual(@as(u32, 2), provider.event_subscriptions.name.count);
    try testing.expectEqual(@as(u32, 2), provider.event_subscriptions.bounds.count);
    try testing.expectEqual(c.S_OK, call(advise, "AdviseEventAdded", .{
        structure_changed_event_id,
        null,
    }));
    try testing.expectEqual(@as(u32, 1), provider.event_subscriptions.structure.count);

    // Native focus owns AutomationFocusChanged. Chrome advice deliberately
    // accepts only the exact HasKeyboardFocus property subscription.
    try testing.expectEqual(c.S_OK, call(advise, "AdviseEventAdded", .{
        @as(c.EVENTID, 20005),
        ids,
    }));
    try testing.expectEqual(@as(u64, 5), provider.event_subscriptions.count());

    try testing.expectEqual(c.S_OK, call(advise, "AdviseEventRemoved", .{
        automation_property_changed_event_id,
        ids,
    }));
    try testing.expectEqual(@as(u32, 1), provider.event_subscriptions.name.count);
    try testing.expectEqual(c.S_OK, call(advise, "AdviseEventRemoved", .{
        automation_property_changed_event_id,
        ids,
    }));
    try testing.expect(provider.event_subscriptions.name.baseline == null);
    try testing.expect(provider.event_subscriptions.bounds.baseline == null);
    try testing.expectEqual(c.S_OK, call(advise, "AdviseEventRemoved", .{
        structure_changed_event_id,
        null,
    }));
    try testing.expectEqual(@as(u64, 0), provider.event_subscriptions.count());

    // Extra removals are idempotent and cannot underflow an AddRef-like slot.
    try testing.expectEqual(c.S_OK, call(advise, "AdviseEventRemoved", .{
        automation_property_changed_event_id,
        ids,
    }));
    try testing.expectEqual(@as(u64, 0), provider.event_subscriptions.count());
    provider.event_subscriptions.name.replaceBaseline(initial);
    provider.event_subscriptions.name.count = std.math.maxInt(u32);
    try testing.expectEqual(c.E_UNEXPECTED, call(advise, "AdviseEventAdded", .{
        automation_property_changed_event_id,
        ids,
    }));
    try testing.expectEqual(
        std.math.maxInt(u32),
        provider.event_subscriptions.name.count,
    );
    try testing.expectEqual(@as(u32, 0), provider.event_subscriptions.bounds.count);
    provider.event_subscriptions.name.count = 0;
    provider.event_subscriptions.name.clearBaseline();
    try testing.expectEqual(@as(usize, 0), sink.listener_calls);
    try testing.expectEqual(@as(usize, 0), sink.automation_calls);
}

test "UIA chrome event batch raises exact ordered senders and owned payloads" {
    const testing = std.testing;
    var apartment = try ComApartment.init(.allow_changed_mode);
    defer apartment.deinit();
    var window = try HiddenWindow.init();
    defer window.deinit();
    var first_host = try HiddenChildWindow.init(window.hwnd);
    defer first_host.deinit();
    var second_host = try HiddenChildWindow.init(window.hwnd);
    defer second_host.deinit();

    const initial = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{ .revision = 1 },
    );
    defer initial.release();
    const next = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{
            .revision = 2,
            .structure_generation = 2,
            .root_name = std.unicode.utf8ToUtf16LeStringLiteral("Event root new"),
            .first_name = std.unicode.utf8ToUtf16LeStringLiteral("Event pane one new"),
            .second_name = std.unicode.utf8ToUtf16LeStringLiteral("Event pane two new"),
            .root_bounds = .{ .x = -510, .y = -310, .width = 420, .height = 220 },
            .first_bounds = .{ .x = -490, .y = -290, .width = 188, .height = 170 },
            .second_bounds = .{ .x = -298, .y = -290, .width = 188, .height = 170 },
            .first_offscreen = true,
            .focus = .second,
        },
    );
    defer next.release();

    // Before WM_GETOBJECT discovery or exact advice, publication is a strict
    // zero-work fast path: no listener probe, diff allocation, payload, child
    // sender, or raise. A fail-at-zero allocator makes the diff part explicit.
    {
        var undiscovered_sink: FakeChromeEventSink = .{};
        const undiscovered = try createWithEventSink(
            testing.allocator,
            initial,
            testNoopActionCallbacks(),
            undiscovered_sink.eventSink(),
        );
        undiscovered_sink.provider = undiscovered;
        defer undiscovered.release();
        defer undiscovered.detach();
        var no_alloc = testing.FailingAllocator.init(
            testing.allocator,
            .{ .fail_index = 0 },
        );
        undiscovered.alloc = no_alloc.allocator();
        try testing.expectEqual(c.S_OK, undiscovered.publish(next));
        try testing.expect(!undiscovered.eventDeliveryPending());
        try testing.expectEqual(c.S_FALSE, undiscovered.flushPublishedEvents());
        try testing.expect(!no_alloc.has_induced_failure);
        try testing.expectEqual(@as(usize, 0), undiscovered_sink.listener_calls);
        try testing.expectEqual(@as(usize, 0), undiscovered_sink.bstr_allocations);
        try testing.expectEqual(@as(usize, 0), undiscovered_sink.array_creations);
        try testing.expectEqual(@as(usize, 0), undiscovered_sink.event_count);
        undiscovered.alloc = testing.allocator;
    }

    var sink: FakeChromeEventSink = .{ .listening = false };
    const provider = try createWithEventSink(
        testing.allocator,
        initial,
        testNoopActionCallbacks(),
        sink.eventSink(),
    );
    sink.provider = provider;
    defer provider.release();
    defer provider.detach();
    const ids = try propertyIdSafeArray(&.{
        name_property_id,
        bounding_rectangle_property_id,
        is_offscreen_property_id,
        has_keyboard_focus_property_id,
    });
    defer _ = c.SafeArrayDestroy(ids);
    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
        automation_property_changed_event_id,
        ids,
    }));
    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
        structure_changed_event_id,
        null,
    }));

    try testing.expectEqual(c.S_OK, provider.publish(next));
    try testing.expect(provider.eventDeliveryPending());
    try testing.expectEqual(@as(usize, 0), sink.event_count);
    try testing.expectEqual(c.S_OK, provider.flushPublishedEvents());
    try testing.expectEqual(c.S_FALSE, provider.flushPublishedEvents());
    try testing.expect(!provider.eventDeliveryPending());
    try testing.expectEqual(@as(usize, 0), sink.listener_calls);
    try testing.expectEqual(@as(usize, 0), sink.automation_calls);
    try testing.expect(!sink.overflowed);
    try testing.expectEqual(@as(usize, 1), sink.structure_calls);
    try testing.expectEqual(c.StructureChangeType_ChildrenInvalidated, sink.events[0].structure_type);
    try expectEventSender(
        sink.events[0],
        std.unicode.utf8ToUtf16LeStringLiteral("event-tab-page"),
    );

    const expected_ids = [_]c.PROPERTYID{
        name_property_id,
        name_property_id,
        name_property_id,
        bounding_rectangle_property_id,
        bounding_rectangle_property_id,
        bounding_rectangle_property_id,
        is_offscreen_property_id,
        has_keyboard_focus_property_id,
        has_keyboard_focus_property_id,
    };
    try testing.expectEqual(expected_ids.len + 1, sink.event_count);
    for (expected_ids, 1..) |property_id, index| {
        try testing.expectEqual(.property, sink.events[index].kind);
        try testing.expectEqual(property_id, sink.events[index].property_id);
        try testing.expect(sink.events[index].old_value.valid);
        try testing.expect(sink.events[index].new_value.valid);
    }
    const root_id = std.unicode.utf8ToUtf16LeStringLiteral("event-tab-page");
    const first_id = std.unicode.utf8ToUtf16LeStringLiteral("event-pane-101");
    const second_id = std.unicode.utf8ToUtf16LeStringLiteral("event-pane-202");
    try expectEventSender(sink.events[1], root_id);
    try expectEventSender(sink.events[2], first_id);
    try expectEventSender(sink.events[3], second_id);
    try expectRecordedText(
        sink.events[1].old_value,
        std.unicode.utf8ToUtf16LeStringLiteral("Event root old"),
    );
    try expectRecordedText(
        sink.events[1].new_value,
        std.unicode.utf8ToUtf16LeStringLiteral("Event root new"),
    );
    try expectEventSender(sink.events[4], root_id);
    try expectEventSender(sink.events[5], first_id);
    try expectEventSender(sink.events[6], second_id);
    try testing.expectEqualSlices(
        f64,
        &.{ -500, -300, 400, 200 },
        &sink.events[4].old_value.rect,
    );
    try testing.expectEqualSlices(
        f64,
        &.{ -510, -310, 420, 220 },
        &sink.events[4].new_value.rect,
    );
    try expectEventSender(sink.events[7], first_id);
    try testing.expect(!sink.events[7].old_value.boolean);
    try testing.expect(sink.events[7].new_value.boolean);
    try expectEventSender(sink.events[8], first_id);
    try testing.expect(sink.events[8].old_value.boolean);
    try testing.expect(!sink.events[8].new_value.boolean);
    try expectEventSender(sink.events[9], second_id);
    try testing.expect(!sink.events[9].old_value.boolean);
    try testing.expect(sink.events[9].new_value.boolean);
    try testing.expectEqual(sink.bstr_allocations, sink.bstr_frees);
    try testing.expectEqual(sink.array_creations, sink.array_destroys);
    inline for (std.meta.fields(EventSubscriptions)) |field| {
        const slot = &@field(provider.event_subscriptions, field.name);
        if (slot.active()) try testing.expect(slot.baseline == next);
    }
}

test "UIA chrome event preparation is transactional and callbacks are reentrant safe" {
    const testing = std.testing;
    var apartment = try ComApartment.init(.allow_changed_mode);
    defer apartment.deinit();
    var window = try HiddenWindow.init();
    defer window.deinit();
    var first_host = try HiddenChildWindow.init(window.hwnd);
    defer first_host.deinit();
    var second_host = try HiddenChildWindow.init(window.hwnd);
    defer second_host.deinit();
    const initial = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{ .revision = 1 },
    );
    defer initial.release();
    const second = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{
            .revision = 2,
            .root_name = std.unicode.utf8ToUtf16LeStringLiteral("second"),
            .root_bounds = .{ .x = -501, .y = -300, .width = 400, .height = 200 },
        },
    );
    defer second.release();
    const third = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{
            .revision = 3,
            .root_name = std.unicode.utf8ToUtf16LeStringLiteral("third"),
            .root_bounds = .{ .x = -502, .y = -300, .width = 400, .height = 200 },
        },
    );
    defer third.release();

    var sink: FakeChromeEventSink = .{};
    const provider = try createWithEventSink(
        testing.allocator,
        initial,
        testNoopActionCallbacks(),
        sink.eventSink(),
    );
    sink.provider = provider;
    defer provider.release();
    defer provider.detach();
    const ids = try propertyIdSafeArray(&.{
        name_property_id,
        bounding_rectangle_property_id,
    });
    defer _ = c.SafeArrayDestroy(ids);
    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
        automation_property_changed_event_id,
        ids,
    }));
    try testing.expectEqual(c.S_OK, provider.publish(second));

    sink.fail_bstr_at = 1;
    try testing.expectEqual(c.E_OUTOFMEMORY, provider.flushPublishedEvents());
    try testing.expectEqual(@as(usize, 0), sink.event_count);
    try testing.expect(provider.event_subscriptions.name.baseline == initial);
    try testing.expect(provider.event_subscriptions.bounds.baseline == initial);
    try testing.expect(provider.eventDeliveryPending());
    try testing.expectEqual(@as(usize, 1), sink.bstr_frees);

    sink.fail_bstr_at = null;
    sink.fail_array_at = sink.array_create_attempts;
    try testing.expectEqual(c.E_OUTOFMEMORY, provider.flushPublishedEvents());
    try testing.expectEqual(@as(usize, 0), sink.event_count);
    try testing.expect(provider.event_subscriptions.name.baseline == initial);
    try testing.expect(provider.event_subscriptions.bounds.baseline == initial);
    try testing.expectEqual(sink.array_creations, sink.array_destroys);

    sink.fail_array_at = null;
    sink.fail_put_at = sink.array_puts;
    try testing.expectEqual(c.E_FAIL, provider.flushPublishedEvents());
    try testing.expectEqual(@as(usize, 0), sink.event_count);
    try testing.expect(provider.event_subscriptions.name.baseline == initial);
    try testing.expect(provider.event_subscriptions.bounds.baseline == initial);
    try testing.expectEqual(sink.array_creations, sink.array_destroys);

    sink.fail_put_at = null;
    sink.publish_on_raise = third;
    sink.reenter_flush = true;
    try testing.expectEqual(c.S_OK, provider.flushPublishedEvents());
    try testing.expectEqual(c.S_OK, sink.publish_hr);
    try testing.expectEqual(uia_e_invalid_operation, sink.reentrant_flush_hr);
    try testing.expect(provider.current == third);
    try testing.expect(provider.eventDeliveryPending());
    // The reentrant publication invalidates the outer target before its Bounds
    // event. A later flush compares the advanced revision-2 baseline to 3.
    try testing.expectEqual(@as(usize, 1), sink.event_count);
    try testing.expectEqual(c.S_OK, provider.flushPublishedEvents());
    try testing.expectEqual(@as(usize, 3), sink.event_count);
    try testing.expectEqual(sink.bstr_allocations - 1, sink.bstr_frees);
    // One failed BSTR allocation has no matching free; every successful one
    // and every SAFEARRAY is released before the flush returns.
    try testing.expectEqual(sink.array_creations, sink.array_destroys);
    try testing.expectEqual(@as(usize, 0), sink.automation_calls);

    const fourth = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{
            .revision = 4,
            .root_name = std.unicode.utf8ToUtf16LeStringLiteral("fourth"),
            .root_bounds = .{ .x = -503, .y = -300, .width = 400, .height = 200 },
        },
    );
    defer fourth.release();
    try testing.expectEqual(c.S_OK, provider.publish(fourth));
    sink.detach_on_raise = true;
    try testing.expectEqual(c.S_OK, provider.flushPublishedEvents());
    try testing.expect(provider.detached);
    try testing.expectEqual(sink.array_creations, sink.array_destroys);
}

test "UIA chrome event sink failure advances baseline without duplicate delivery" {
    const testing = std.testing;
    var apartment = try ComApartment.init(.allow_changed_mode);
    defer apartment.deinit();
    var window = try HiddenWindow.init();
    defer window.deinit();
    var first_host = try HiddenChildWindow.init(window.hwnd);
    defer first_host.deinit();
    var second_host = try HiddenChildWindow.init(window.hwnd);
    defer second_host.deinit();
    const initial = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{ .revision = 1 },
    );
    defer initial.release();
    const next = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{
            .revision = 2,
            .root_name = std.unicode.utf8ToUtf16LeStringLiteral("raise failure"),
        },
    );
    defer next.release();
    var sink: FakeChromeEventSink = .{ .fail_raise_at = 0 };
    const provider = try createWithEventSink(
        testing.allocator,
        initial,
        testNoopActionCallbacks(),
        sink.eventSink(),
    );
    sink.provider = provider;
    defer provider.release();
    defer provider.detach();
    const ids = try propertyIdSafeArray(&.{name_property_id});
    defer _ = c.SafeArrayDestroy(ids);
    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
        automation_property_changed_event_id,
        ids,
    }));
    try testing.expectEqual(c.S_OK, provider.publish(next));
    // UIAutomationCore raise failures are diagnostic only. Publication and
    // the exact subscription boundary already committed transactionally.
    try testing.expectEqual(c.S_OK, provider.flushPublishedEvents());
    try testing.expectEqual(@as(usize, 1), sink.raise_attempts);
    try testing.expectEqual(@as(usize, 1), sink.event_count);
    try testing.expect(provider.event_subscriptions.name.baseline == next);
    try testing.expect(!provider.eventDeliveryPending());
    try testing.expectEqual(c.S_FALSE, provider.flushPublishedEvents());
    try testing.expectEqual(@as(usize, 1), sink.raise_attempts);
    try testing.expectEqual(sink.bstr_allocations, sink.bstr_frees);
}

test "UIA chrome event reentrant child removal drops stale prepared senders" {
    const testing = std.testing;
    var apartment = try ComApartment.init(.allow_changed_mode);
    defer apartment.deinit();
    var window = try HiddenWindow.init();
    defer window.deinit();
    var first_host = try HiddenChildWindow.init(window.hwnd);
    defer first_host.deinit();
    var second_host = try HiddenChildWindow.init(window.hwnd);
    defer second_host.deinit();
    const initial = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{ .revision = 1 },
    );
    defer initial.release();
    const changed = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{
            .revision = 2,
            .first_name = std.unicode.utf8ToUtf16LeStringLiteral("first changed"),
            .second_name = std.unicode.utf8ToUtf16LeStringLiteral("second changed"),
        },
    );
    defer changed.release();
    const removed = try testSinglePaneShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        3,
        1,
        101,
    );
    defer removed.release();
    var sink: FakeChromeEventSink = .{ .publish_on_raise = removed };
    const provider = try createWithEventSink(
        testing.allocator,
        initial,
        testNoopActionCallbacks(),
        sink.eventSink(),
    );
    sink.provider = provider;
    defer provider.release();
    defer provider.detach();
    const ids = try propertyIdSafeArray(&.{name_property_id});
    defer _ = c.SafeArrayDestroy(ids);
    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
        automation_property_changed_event_id,
        ids,
    }));
    try testing.expectEqual(c.S_OK, provider.publish(changed));
    const refs_before = provider.ref_count.load(.acquire);
    try testing.expectEqual(c.S_OK, provider.flushPublishedEvents());
    try testing.expectEqual(c.S_OK, sink.publish_hr);
    try testing.expect(provider.current == removed);
    try testing.expect(provider.eventDeliveryPending());
    // Pane 202 had a fully owned prepared sender and BSTR pair, but the
    // reentrant model removed it before delivery. Only Pane 101 was raised.
    try testing.expectEqual(@as(usize, 1), sink.event_count);
    try expectEventSender(
        sink.events[0],
        std.unicode.utf8ToUtf16LeStringLiteral("event-pane-101"),
    );
    try testing.expectEqual(refs_before, provider.ref_count.load(.acquire));
    try testing.expectEqual(sink.bstr_allocations, sink.bstr_frees);
}

test "UIA chrome event advice churn invalidates only the replaced slot" {
    const testing = std.testing;
    var apartment = try ComApartment.init(.allow_changed_mode);
    defer apartment.deinit();
    var window = try HiddenWindow.init();
    defer window.deinit();
    var first_host = try HiddenChildWindow.init(window.hwnd);
    defer first_host.deinit();
    var second_host = try HiddenChildWindow.init(window.hwnd);
    defer second_host.deinit();
    const initial = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{ .revision = 1 },
    );
    defer initial.release();
    const next = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{
            .revision = 2,
            .root_name = std.unicode.utf8ToUtf16LeStringLiteral("root changed"),
            .first_name = std.unicode.utf8ToUtf16LeStringLiteral("first changed"),
            .second_name = std.unicode.utf8ToUtf16LeStringLiteral("second changed"),
            .root_bounds = .{ .x = -510, .y = -300, .width = 400, .height = 200 },
            .first_bounds = .{ .x = -481, .y = -280, .width = 178, .height = 160 },
            .second_bounds = .{ .x = -297, .y = -280, .width = 178, .height = 160 },
        },
    );
    defer next.release();
    const all_ids = try propertyIdSafeArray(&.{
        name_property_id,
        bounding_rectangle_property_id,
    });
    defer _ = c.SafeArrayDestroy(all_ids);
    const name_ids = try propertyIdSafeArray(&.{name_property_id});
    defer _ = c.SafeArrayDestroy(name_ids);
    var sink: FakeChromeEventSink = .{
        .churn_property_advice_on_raise = name_ids,
    };
    const provider = try createWithEventSink(
        testing.allocator,
        initial,
        testNoopActionCallbacks(),
        sink.eventSink(),
    );
    sink.provider = provider;
    defer provider.release();
    defer provider.detach();
    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
        automation_property_changed_event_id,
        all_ids,
    }));
    const old_name_epoch = provider.event_subscriptions.name.epoch;
    const old_bounds_epoch = provider.event_subscriptions.bounds.epoch;
    try testing.expectEqual(c.S_OK, provider.publish(next));
    try testing.expectEqual(c.S_OK, provider.flushPublishedEvents());
    try testing.expectEqual(c.S_OK, sink.churn_remove_hr);
    try testing.expectEqual(c.S_OK, sink.churn_add_hr);
    try testing.expect(provider.event_subscriptions.name.epoch != old_name_epoch);
    try testing.expectEqual(old_bounds_epoch, provider.event_subscriptions.bounds.epoch);
    try testing.expect(provider.event_subscriptions.name.baseline == next);
    try testing.expect(provider.event_subscriptions.bounds.baseline == next);
    try testing.expectEqual(@as(usize, 4), sink.event_count);
    try testing.expectEqual(name_property_id, sink.events[0].property_id);
    for (sink.events[1..4]) |event|
        try testing.expectEqual(bounding_rectangle_property_id, event.property_id);
    try testing.expectEqual(sink.bstr_allocations, sink.bstr_frees);
    try testing.expectEqual(sink.array_creations, sink.array_destroys);
}

test "UIA chrome event unknown advice permanently suppresses fallback work" {
    const testing = std.testing;
    const native_owned_event_id: c.EVENTID = 20005;
    var apartment = try ComApartment.init(.allow_changed_mode);
    defer apartment.deinit();
    var window = try HiddenWindow.init();
    defer window.deinit();
    var first_host = try HiddenChildWindow.init(window.hwnd);
    defer first_host.deinit();
    var second_host = try HiddenChildWindow.init(window.hwnd);
    defer second_host.deinit();
    const initial = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{ .revision = 1 },
    );
    defer initial.release();
    const second = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{
            .revision = 2,
            .root_name = std.unicode.utf8ToUtf16LeStringLiteral("unknown advice two"),
        },
    );
    defer second.release();
    const third = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{
            .revision = 3,
            .root_name = std.unicode.utf8ToUtf16LeStringLiteral("unknown advice three"),
        },
    );
    defer third.release();

    var add_sink: FakeChromeEventSink = .{};
    const add_provider = try createWithEventSink(
        testing.allocator,
        initial,
        testNoopActionCallbacks(),
        add_sink.eventSink(),
    );
    add_sink.provider = add_provider;
    defer add_provider.release();
    defer add_provider.detach();
    add_provider.armFallbackFromCurrent();
    try testing.expect(add_provider.fallback_armed);
    try testing.expectEqual(c.S_OK, call(
        add_provider.adviseEventsProvider(),
        "AdviseEventAdded",
        .{ native_owned_event_id, @as([*c]c.SAFEARRAY, null) },
    ));
    try testing.expect(add_provider.exact_advice_observed);
    try testing.expect(!add_provider.fallback_armed);
    add_provider.armFallbackFromCurrent();
    try testing.expect(!add_provider.fallback_armed);
    var add_no_alloc = testing.FailingAllocator.init(
        testing.allocator,
        .{ .fail_index = 0 },
    );
    add_provider.alloc = add_no_alloc.allocator();
    try testing.expectEqual(c.S_OK, add_provider.publish(second));
    try testing.expect(!add_provider.eventDeliveryPending());
    try testing.expectEqual(c.S_FALSE, add_provider.flushPublishedEvents());
    try testing.expectEqual(c.S_OK, call(
        add_provider.adviseEventsProvider(),
        "AdviseEventRemoved",
        .{ native_owned_event_id, @as([*c]c.SAFEARRAY, null) },
    ));
    try testing.expectEqual(c.S_OK, add_provider.publish(third));
    try testing.expectEqual(c.S_FALSE, add_provider.flushPublishedEvents());
    try testing.expect(!add_no_alloc.has_induced_failure);
    try testing.expectEqual(@as(usize, 0), add_sink.listener_calls);
    try testing.expectEqual(@as(usize, 0), add_sink.bstr_allocations);
    try testing.expectEqual(@as(usize, 0), add_sink.array_create_attempts);
    try testing.expectEqual(@as(usize, 0), add_sink.event_count);
    add_provider.alloc = testing.allocator;

    var remove_sink: FakeChromeEventSink = .{};
    const remove_provider = try createWithEventSink(
        testing.allocator,
        initial,
        testNoopActionCallbacks(),
        remove_sink.eventSink(),
    );
    remove_sink.provider = remove_provider;
    defer remove_provider.release();
    defer remove_provider.detach();
    remove_provider.armFallbackFromCurrent();
    try testing.expectEqual(c.S_OK, remove_provider.publish(second));
    try testing.expect(remove_provider.eventDeliveryPending());
    try testing.expectEqual(c.S_OK, call(
        remove_provider.adviseEventsProvider(),
        "AdviseEventRemoved",
        .{ native_owned_event_id, @as([*c]c.SAFEARRAY, null) },
    ));
    try testing.expect(remove_provider.exact_advice_observed);
    try testing.expect(!remove_provider.fallback_armed);
    try testing.expect(!remove_provider.eventDeliveryPending());
    remove_provider.armFallbackFromCurrent();
    try testing.expect(!remove_provider.fallback_armed);
    var remove_no_alloc = testing.FailingAllocator.init(
        testing.allocator,
        .{ .fail_index = 0 },
    );
    remove_provider.alloc = remove_no_alloc.allocator();
    try testing.expectEqual(c.S_FALSE, remove_provider.flushPublishedEvents());
    try testing.expectEqual(c.S_OK, remove_provider.publish(third));
    try testing.expectEqual(c.S_FALSE, remove_provider.flushPublishedEvents());
    try testing.expect(!remove_no_alloc.has_induced_failure);
    try testing.expectEqual(@as(usize, 0), remove_sink.listener_calls);
    try testing.expectEqual(@as(usize, 0), remove_sink.bstr_allocations);
    try testing.expectEqual(@as(usize, 0), remove_sink.array_create_attempts);
    try testing.expectEqual(@as(usize, 0), remove_sink.event_count);
    remove_provider.alloc = testing.allocator;
}

test "UIA chrome event fallback listener probe safely disarms or detaches" {
    const testing = std.testing;
    var apartment = try ComApartment.init(.allow_changed_mode);
    defer apartment.deinit();
    var window = try HiddenWindow.init();
    defer window.deinit();
    var first_host = try HiddenChildWindow.init(window.hwnd);
    defer first_host.deinit();
    var second_host = try HiddenChildWindow.init(window.hwnd);
    defer second_host.deinit();
    const initial = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{ .revision = 1 },
    );
    defer initial.release();
    const next = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{
            .revision = 2,
            .root_name = std.unicode.utf8ToUtf16LeStringLiteral("fallback next"),
        },
    );
    defer next.release();

    var sink: FakeChromeEventSink = .{ .listening = false };
    const provider = try createWithEventSink(
        testing.allocator,
        initial,
        testNoopActionCallbacks(),
        sink.eventSink(),
    );
    sink.provider = provider;
    defer provider.release();
    defer provider.detach();
    provider.armFallbackFromCurrent();
    try testing.expectEqual(c.S_OK, provider.publish(next));
    const provider_refs = provider.ref_count.load(.acquire);
    try testing.expectEqual(c.S_FALSE, provider.flushPublishedEvents());
    try testing.expectEqual(@as(usize, 1), sink.listener_calls);
    try testing.expectEqual(@as(usize, 0), sink.bstr_allocations);
    try testing.expectEqual(@as(usize, 0), sink.array_creations);
    try testing.expectEqual(@as(usize, 0), sink.structure_calls);
    try testing.expectEqual(@as(usize, 0), sink.property_calls);
    // No child sender survives or is even created on the false-listener path;
    // the temporary flush self-retain returns to the exact prior count.
    try testing.expectEqual(provider_refs, provider.ref_count.load(.acquire));
    try testing.expect(!provider.fallback_armed);
    try testing.expect(!provider.eventDeliveryPending());

    var detach_sink: FakeChromeEventSink = .{
        .listening = true,
        .detach_on_listen = true,
    };
    const detach_provider = try createWithEventSink(
        testing.allocator,
        initial,
        testNoopActionCallbacks(),
        detach_sink.eventSink(),
    );
    detach_sink.provider = detach_provider;
    defer detach_provider.release();
    defer detach_provider.detach();
    detach_provider.armFallbackFromCurrent();
    try testing.expectEqual(c.S_OK, detach_provider.publish(next));
    try testing.expectEqual(c.S_OK, detach_provider.flushPublishedEvents());
    try testing.expect(detach_provider.detached);
    try testing.expectEqual(@as(usize, 0), detach_sink.event_count);
}

test "UIA chrome event native property and structure subscriptions receive exact batch" {
    const testing = std.testing;
    var pending_quit: PendingQuit = .{};
    defer pending_quit.deinit();
    var apartment = try ComApartment.init(.require_sta);
    defer apartment.deinit();
    var window = try HiddenWindow.init();
    defer window.deinit();
    try window.expectNotForeground();
    var first_host = try HiddenChildWindow.init(window.hwnd);
    defer first_host.deinit();
    var second_host = try HiddenChildWindow.init(window.hwnd);
    defer second_host.deinit();

    const initial = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{
            .revision = 1,
            .root_bounds = .{ .x = -32_000, .y = -32_000, .width = 400, .height = 200 },
            .root_offscreen = true,
            .focus = .none,
        },
    );
    defer initial.release();
    const next = try testEventShared(
        testing.allocator,
        window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        .{
            .revision = 2,
            .structure_generation = 2,
            .root_name = std.unicode.utf8ToUtf16LeStringLiteral(
                "Native chrome event root",
            ),
            .root_bounds = .{ .x = -32_000, .y = -32_000, .width = 400, .height = 200 },
            .root_offscreen = true,
            .focus = .none,
        },
    );
    defer next.release();
    const provider = try create(
        testing.allocator,
        initial,
        testNoopActionCallbacks(),
    );
    defer provider.release();
    defer provider.detach();
    try testing.expect(c.SetWindowSubclass(
        window.hwnd,
        providerTestSubclassProc,
        17,
        @intFromPtr(provider),
    ) != 0);
    defer _ = c.RemoveWindowSubclass(
        window.hwnd,
        providerTestSubclassProc,
        17,
    );

    var automation_client = try AutomationClient.init();
    defer automation_client.deinit();
    const automation = automation_client.interface;
    var element: ?*c.IUIAutomationElement = null;
    try testing.expectEqual(c.S_OK, call(automation, "ElementFromHandle", .{
        window.hwnd,
        &element,
    }));
    try testing.expect(element != null);
    defer _ = call(element.?, "Release", .{});
    try window.expectNotForeground();

    const native_state = state: {
        const record = try testing.allocator.create(NativeChromeEventRecord);
        errdefer testing.allocator.destroy(record);
        record.* = .{};
        const property_handler = try testing.allocator.create(
            NativeChromePropertyHandler,
        );
        errdefer testing.allocator.destroy(property_handler);
        property_handler.* = .{ .record = record };
        const structure_handler = try testing.allocator.create(
            NativeChromeStructureHandler,
        );
        errdefer testing.allocator.destroy(structure_handler);
        structure_handler.* = .{ .record = record };
        break :state .{
            .record = record,
            .property_handler = property_handler,
            .structure_handler = structure_handler,
        };
    };
    const record = native_state.record;
    const property_handler = native_state.property_handler;
    const structure_handler = native_state.structure_handler;
    var property_handler_owned = true;
    var structure_handler_owned = true;
    var property_registered = false;
    var structure_registered = false;
    var cleanup_required = true;
    defer if (cleanup_required) {
        if (structure_registered) {
            _ = call(automation, "RemoveStructureChangedEventHandler", .{
                element.?,
                &structure_handler.interface,
            });
            structure_registered = false;
        }
        if (property_registered) {
            _ = call(automation, "RemovePropertyChangedEventHandler", .{
                element.?,
                &property_handler.interface,
            });
            property_registered = false;
        }
        // Never free callback storage until UIAutomationCore has released its
        // exact references and remained quiet for a bounded interval.
        if (quiesceNativeChromeEvents(
            record,
            property_handler,
            structure_handler,
            @intFromBool(property_handler_owned),
            @intFromBool(structure_handler_owned),
            &pending_quit.code,
            3_000,
        )) {
            var property_refs = property_handler.ref_count.load(.acquire);
            var structure_refs = structure_handler.ref_count.load(.acquire);
            if (property_handler_owned) {
                property_handler_owned = false;
                property_refs = call(&property_handler.interface, "Release", .{});
            }
            if (structure_handler_owned) {
                structure_handler_owned = false;
                structure_refs = call(&structure_handler.interface, "Release", .{});
            }
            if (property_refs == 0 and structure_refs == 0) {
                testing.allocator.destroy(structure_handler);
                testing.allocator.destroy(property_handler);
                testing.allocator.destroy(record);
            }
        }
    };

    var property_id: c.PROPERTYID = name_property_id;
    try testing.expectEqual(c.S_OK, call(
        automation,
        "AddPropertyChangedEventHandlerNativeArray",
        .{
            element.?,
            c.TreeScope_Element,
            null,
            &property_handler.interface,
            &property_id,
            1,
        },
    ));
    property_registered = true;
    try testing.expectEqual(c.S_OK, call(automation, "AddStructureChangedEventHandler", .{
        element.?,
        c.TreeScope_Element,
        null,
        &structure_handler.interface,
    }));
    structure_registered = true;
    try testing.expectEqual(@as(u32, 1), provider.event_subscriptions.name.count);
    try testing.expectEqual(@as(u32, 1), provider.event_subscriptions.structure.count);
    try testing.expect(provider.event_subscriptions.name.baseline == initial);
    try testing.expect(provider.event_subscriptions.structure.baseline == initial);
    try window.expectNotForeground();

    try testing.expectEqual(c.S_OK, provider.publish(next));
    try testing.expectEqual(c.S_OK, provider.flushPublishedEvents());
    try testing.expect(pumpNativeChromeEvents(
        record,
        &pending_quit.code,
        3_000,
    ));
    try window.expectNotForeground();

    try testing.expectEqual(c.S_OK, call(automation, "RemoveStructureChangedEventHandler", .{
        element.?,
        &structure_handler.interface,
    }));
    structure_registered = false;
    try testing.expectEqual(c.S_OK, call(automation, "RemovePropertyChangedEventHandler", .{
        element.?,
        &property_handler.interface,
    }));
    property_registered = false;
    try testing.expect(quiesceNativeChromeEvents(
        record,
        property_handler,
        structure_handler,
        1,
        1,
        &pending_quit.code,
        3_000,
    ));
    try testing.expectEqual(@as(u64, 0), provider.event_subscriptions.count());
    try testing.expectEqual(@as(c.ULONG, 1), property_handler.ref_count.load(.acquire));
    try testing.expectEqual(@as(c.ULONG, 1), structure_handler.ref_count.load(.acquire));
    try testing.expect(!record.invalid.load(.acquire));
    try testing.expectEqual(@as(u32, 1), record.property_count.load(.acquire));
    try testing.expectEqual(@as(u32, 1), record.structure_count.load(.acquire));
    try testing.expectEqual(name_property_id, record.property_id.load(.acquire));
    try testing.expectEqual(@as(c.VARTYPE, c.VT_BSTR), record.property_type.load(.acquire));
    try testing.expectEqual(
        @as(c.INT, c.StructureChangeType_ChildrenInvalidated),
        record.structure_type.load(.acquire),
    );
    try window.expectNotForeground();

    property_handler_owned = false;
    try testing.expectEqual(
        @as(c.ULONG, 0),
        call(&property_handler.interface, "Release", .{}),
    );
    structure_handler_owned = false;
    try testing.expectEqual(
        @as(c.ULONG, 0),
        call(&structure_handler.interface, "Release", .{}),
    );
    testing.allocator.destroy(structure_handler);
    testing.allocator.destroy(property_handler);
    testing.allocator.destroy(record);
    cleanup_required = false;
}

test "UIA chrome native ControllerFor maps production page roots" {
    const testing = std.testing;
    var apartment = try ComApartment.init(.require_sta);
    defer apartment.deinit();
    var owner = try HiddenWindow.init();
    defer owner.deinit();
    try owner.expectNotForeground();

    var controls: c.INITCOMMONCONTROLSEX = .{
        .dwSize = @sizeOf(c.INITCOMMONCONTROLSEX),
        .dwICC = c.ICC_TAB_CLASSES,
    };
    try testing.expect(c.InitCommonControlsEx(&controls) != 0);

    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const tab_control = c.CreateWindowExW(
        0,
        native.tab_control_class_name,
        null,
        c.WS_CHILD | c.WS_VISIBLE | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN |
            c.TCS_FOCUSNEVER,
        0,
        0,
        480,
        240,
        owner.hwnd,
        null,
        instance,
        null,
    ) orelse return error.CreateTestTabControlFailed;
    defer _ = c.DestroyWindow(tab_control);

    var first_page = try HiddenChildWindow.init(owner.hwnd);
    defer first_page.deinit();
    var second_page = try HiddenChildWindow.init(owner.hwnd);
    defer second_page.deinit();
    var first_host = try HiddenChildWindow.init(first_page.hwnd);
    defer first_host.deinit();
    var second_host = try HiddenChildWindow.init(second_page.hwnd);
    defer second_host.deinit();
    var first_renderer = try HiddenChildWindow.init(first_host.hwnd);
    defer first_renderer.deinit();
    var second_renderer = try HiddenChildWindow.init(second_host.hwnd);
    defer second_renderer.deinit();
    try testing.expectEqual(owner.hwnd, c.GetParent(tab_control));
    try testing.expectEqual(owner.hwnd, c.GetParent(first_page.hwnd));
    try testing.expectEqual(owner.hwnd, c.GetParent(second_page.hwnd));
    try testing.expectEqual(first_page.hwnd, c.GetParent(first_host.hwnd));
    try testing.expectEqual(second_page.hwnd, c.GetParent(second_host.hwnd));
    try testing.expectEqual(first_host.hwnd, c.GetParent(first_renderer.hwnd));
    try testing.expectEqual(second_host.hwnd, c.GetParent(second_renderer.hwnd));

    // Exercise the same native child enumeration as a visible application,
    // while the nonactivating tool window remains fully offscreen.
    try testing.expect(c.MonitorFromWindow(
        owner.hwnd,
        c.MONITOR_DEFAULTTONULL,
    ) == null);
    _ = c.ShowWindow(owner.hwnd, c.SW_SHOWNA);
    defer _ = c.ShowWindow(owner.hwnd, c.SW_HIDE);
    try owner.expectNotForeground();

    const first_name = std.unicode.utf8ToUtf16LeStringLiteral(
        "Native page 日本語",
    );
    const second_name = std.unicode.utf8ToUtf16LeStringLiteral(
        "Native page Ελληνικά",
    );
    const first_shared = try testNativeSinglePaneShared(
        testing.allocator,
        first_page.hwnd,
        first_host.hwnd,
        0xA11CE00000000001,
        0xA11CE00000000101,
        first_name,
    );
    defer first_shared.release();
    const first_provider = try UiaChromeProvider.create(
        testing.allocator,
        first_shared,
        testNoopActionCallbacks(),
    );
    var first_provider_live = true;
    defer if (first_provider_live) {
        first_provider.detach();
        first_provider.release();
    };

    const second_shared = try testNativeSinglePaneShared(
        testing.allocator,
        second_page.hwnd,
        second_host.hwnd,
        0xA11CE00000000002,
        0xA11CE00000000202,
        second_name,
    );
    defer second_shared.release();
    const second_provider = try UiaChromeProvider.create(
        testing.allocator,
        second_shared,
        testNoopActionCallbacks(),
    );
    var second_provider_live = true;
    defer if (second_provider_live) {
        second_provider.detach();
        second_provider.release();
    };
    try testing.expectEqual(
        @as(c.ULONG, 1),
        first_provider.ref_count.load(.acquire),
    );
    try testing.expectEqual(
        @as(c.ULONG, 1),
        second_provider.ref_count.load(.acquire),
    );

    var first_subclass_installed = c.SetWindowSubclass(
        first_page.hwnd,
        providerTestSubclassProc,
        81,
        @intFromPtr(first_provider),
    ) != 0;
    try testing.expect(first_subclass_installed);
    defer {
        if (first_subclass_installed) _ = c.RemoveWindowSubclass(
            first_page.hwnd,
            providerTestSubclassProc,
            81,
        );
    }
    var second_subclass_installed = c.SetWindowSubclass(
        second_page.hwnd,
        providerTestSubclassProc,
        82,
        @intFromPtr(second_provider),
    ) != 0;
    try testing.expect(second_subclass_installed);
    defer {
        if (second_subclass_installed) _ = c.RemoveWindowSubclass(
            second_page.hwnd,
            providerTestSubclassProc,
            82,
        );
    }

    const first_text_provider = try UiaTextProvider.create(
        testing.allocator,
        first_renderer.hwnd,
        "Native renderer one",
        testTextCallbacks(),
    );
    defer {
        first_text_provider.detach();
        first_text_provider.release();
    }
    try testing.expect(c.SetWindowSubclass(
        first_renderer.hwnd,
        textProviderTestSubclassProc,
        91,
        @intFromPtr(first_text_provider),
    ) != 0);
    defer _ = c.RemoveWindowSubclass(
        first_renderer.hwnd,
        textProviderTestSubclassProc,
        91,
    );

    const second_text_provider = try UiaTextProvider.create(
        testing.allocator,
        second_renderer.hwnd,
        "Native renderer two",
        testTextCallbacks(),
    );
    defer {
        second_text_provider.detach();
        second_text_provider.release();
    }
    try testing.expect(c.SetWindowSubclass(
        second_renderer.hwnd,
        textProviderTestSubclassProc,
        92,
        @intFromPtr(second_text_provider),
    ) != 0);
    defer _ = c.RemoveWindowSubclass(
        second_renderer.hwnd,
        textProviderTestSubclassProc,
        92,
    );

    var first_item: c.TCITEMW = std.mem.zeroes(c.TCITEMW);
    first_item.mask = c.TCIF_TEXT;
    first_item.pszText = @constCast(first_name);
    var second_item: c.TCITEMW = std.mem.zeroes(c.TCITEMW);
    second_item.mask = c.TCIF_TEXT;
    second_item.pszText = @constCast(second_name);
    try testing.expect(c.SendMessageW(
        tab_control,
        c.TCM_INSERTITEMW,
        0,
        testPointerLParam(&first_item),
    ) >= 0);
    try testing.expect(c.SendMessageW(
        tab_control,
        c.TCM_INSERTITEMW,
        1,
        testPointerLParam(&second_item),
    ) >= 0);
    _ = c.SendMessageW(tab_control, c.TCM_SETCURSEL, 0, 0);

    var accessibility: Accessibility = .{};
    try accessibility.init();
    defer accessibility.deinit();
    const first_target = try Accessibility.Target.tabItem(tab_control, 0);
    const second_target = try Accessibility.Target.tabItem(tab_control, 1);
    var first_relation = false;
    var second_relation = false;
    defer {
        if (first_relation) accessibility.clearControllerFor(first_target);
        if (second_relation) accessibility.clearControllerFor(second_target);
    }

    const relation_mode = try accessibility.setControllerFor(
        testing.allocator,
        first_target,
        first_provider.simpleProvider(),
    );
    try testing.expect(relation_mode != .unavailable);
    first_relation = true;
    try testing.expectEqual(
        relation_mode,
        try accessibility.setControllerFor(
            testing.allocator,
            second_target,
            second_provider.simpleProvider(),
        ),
    );
    second_relation = true;

    // The helper has already destroyed its local VARIANT/SAFEARRAY. Exactly
    // one retained provider reference now belongs to each native annotation.
    try testing.expectEqual(
        @as(c.ULONG, 2),
        first_provider.ref_count.load(.acquire),
    );
    try testing.expectEqual(
        @as(c.ULONG, 2),
        second_provider.ref_count.load(.acquire),
    );

    {
        var automation = try AutomationClient.init();
        defer automation.deinit();
        const pages = [_]c.HWND{ first_page.hwnd, second_page.hwnd };
        const names = [_][]const u16{ first_name, second_name };
        const renderers = [_]c.HWND{
            first_renderer.hwnd,
            second_renderer.hwnd,
        };
        try expectNativeChromeRelations(
            automation.interface,
            owner.hwnd,
            tab_control,
            &pages,
            &names,
            &renderers,
        );
    }
    try owner.expectNotForeground();

    const first_before_reorder_clear = first_provider.ref_count.load(.acquire);
    const second_before_reorder_clear = second_provider.ref_count.load(.acquire);
    accessibility.clearControllerFor(first_target);
    first_relation = false;
    accessibility.clearControllerFor(second_target);
    second_relation = false;
    try testing.expectEqual(
        first_before_reorder_clear - 1,
        first_provider.ref_count.load(.acquire),
    );
    try testing.expectEqual(
        second_before_reorder_clear - 1,
        second_provider.ref_count.load(.acquire),
    );

    try testing.expect(c.SendMessageW(
        tab_control,
        c.TCM_DELETEALLITEMS,
        0,
        0,
    ) != 0);
    try testing.expect(c.SendMessageW(
        tab_control,
        c.TCM_INSERTITEMW,
        0,
        testPointerLParam(&second_item),
    ) >= 0);
    try testing.expect(c.SendMessageW(
        tab_control,
        c.TCM_INSERTITEMW,
        1,
        testPointerLParam(&first_item),
    ) >= 0);
    _ = c.SendMessageW(tab_control, c.TCM_SETCURSEL, 0, 0);

    const first_before_reapply = first_provider.ref_count.load(.acquire);
    const second_before_reapply = second_provider.ref_count.load(.acquire);
    try testing.expectEqual(
        relation_mode,
        try accessibility.setControllerFor(
            testing.allocator,
            first_target,
            second_provider.simpleProvider(),
        ),
    );
    first_relation = true;
    try testing.expectEqual(
        relation_mode,
        try accessibility.setControllerFor(
            testing.allocator,
            second_target,
            first_provider.simpleProvider(),
        ),
    );
    second_relation = true;
    try testing.expectEqual(
        first_before_reapply + 1,
        first_provider.ref_count.load(.acquire),
    );
    try testing.expectEqual(
        second_before_reapply + 1,
        second_provider.ref_count.load(.acquire),
    );

    // Use a fresh client so no cached native TabItem can conceal a stale
    // index-to-page relation after the common-control children were rebuilt.
    {
        var automation = try AutomationClient.init();
        defer automation.deinit();
        const pages = [_]c.HWND{ second_page.hwnd, first_page.hwnd };
        const names = [_][]const u16{ second_name, first_name };
        const renderers = [_]c.HWND{
            second_renderer.hwnd,
            first_renderer.hwnd,
        };
        try expectNativeChromeRelations(
            automation.interface,
            owner.hwnd,
            tab_control,
            &pages,
            &names,
            &renderers,
        );
    }
    try owner.expectNotForeground();

    const first_before_final_clear = first_provider.ref_count.load(.acquire);
    const second_before_final_clear = second_provider.ref_count.load(.acquire);
    accessibility.clearControllerFor(first_target);
    first_relation = false;
    accessibility.clearControllerFor(second_target);
    second_relation = false;
    try testing.expectEqual(
        first_before_final_clear - 1,
        first_provider.ref_count.load(.acquire),
    );
    try testing.expectEqual(
        second_before_final_clear - 1,
        second_provider.ref_count.load(.acquire),
    );

    try testing.expect(c.RemoveWindowSubclass(
        first_page.hwnd,
        providerTestSubclassProc,
        81,
    ) != 0);
    first_subclass_installed = false;
    try testing.expect(c.RemoveWindowSubclass(
        second_page.hwnd,
        providerTestSubclassProc,
        82,
    ) != 0);
    second_subclass_installed = false;

    first_provider.detach();
    second_provider.detach();
    try testing.expectEqual(
        @as(c.ULONG, 1),
        first_provider.ref_count.load(.acquire),
    );
    try testing.expectEqual(
        @as(c.ULONG, 1),
        second_provider.ref_count.load(.acquire),
    );
    try testing.expectEqual(
        @as(c.ULONG, 1),
        first_shared.ref_count.load(.acquire),
    );
    try testing.expectEqual(
        @as(c.ULONG, 1),
        second_shared.ref_count.load(.acquire),
    );
    first_provider.release();
    first_provider_live = false;
    second_provider.release();
    second_provider_live = false;
    try owner.expectNotForeground();
}

test "UIA chrome native zoom restore composes only reachable renderer Text" {
    const testing = std.testing;
    const normal_generation: u64 = 31;
    const zoom_generation = normal_generation + 1;
    const restored_generation = zoom_generation + 1;
    var apartment = try ComApartment.init(.require_sta);
    defer apartment.deinit();
    var owner = try HiddenWindow.init();
    defer owner.deinit();
    var page = try HiddenChildWindow.init(owner.hwnd);
    defer page.deinit();
    var first_host = try HiddenChildWindow.init(page.hwnd);
    defer first_host.deinit();
    var second_host = try HiddenChildWindow.init(page.hwnd);
    defer second_host.deinit();
    var first_renderer = try NativeTextWindow.init(
        testing.allocator,
        first_host.hwnd,
        111,
        "Zoom renderer one",
    );
    defer first_renderer.deinit();
    var second_renderer = try NativeTextWindow.init(
        testing.allocator,
        second_host.hwnd,
        112,
        "Zoom renderer two",
    );
    defer second_renderer.deinit();

    try testing.expect(c.MonitorFromWindow(
        owner.hwnd,
        c.MONITOR_DEFAULTTONULL,
    ) == null);
    _ = c.ShowWindow(owner.hwnd, c.SW_SHOWNA);
    defer _ = c.ShowWindow(owner.hwnd, c.SW_HIDE);
    try owner.expectNotForeground();

    const normal = try testShared(
        testing.allocator,
        page.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        1,
        normal_generation,
    );
    defer normal.release();
    const zoomed = try testSharedWithZoom(
        testing.allocator,
        page.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        2,
        zoom_generation,
        101,
    );
    defer zoomed.release();
    const restored = try testShared(
        testing.allocator,
        page.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        3,
        restored_generation,
    );
    defer restored.release();
    var action_owner: FakeActionOwner = .{};
    const provider = try UiaChromeProvider.create(
        testing.allocator,
        normal,
        action_owner.callbacks(),
    );
    action_owner.provider = provider;
    var provider_live = true;
    defer if (provider_live) {
        provider.detach();
        provider.release();
    };
    try testing.expect(c.SetWindowSubclass(
        page.hwnd,
        providerTestSubclassProc,
        113,
        @intFromPtr(provider),
    ) != 0);
    var page_subclass_installed = true;
    defer if (page_subclass_installed) {
        _ = c.RemoveWindowSubclass(
            page.hwnd,
            providerTestSubclassProc,
            113,
        );
    };

    const both_renderers = [_]c.HWND{
        first_renderer.hwnd(),
        second_renderer.hwnd(),
    };
    try expectNativePageTextProviders(page.hwnd, &both_renderers);
    try owner.expectNotForeground();

    _ = c.ShowWindow(second_host.hwnd, c.SW_HIDE);
    try testing.expectEqual(c.S_OK, provider.publish(zoomed));
    var active_override: ?*c.IRawElementProviderSimple = null;
    try testing.expectEqual(c.S_OK, call(
        provider.hwndOverrideProvider(),
        "GetOverrideProviderForHwnd",
        .{ first_host.hwnd, &active_override },
    ));
    try testing.expect(active_override != null);
    _ = call(active_override.?, "Release", .{});
    var retained_override: ?*c.IRawElementProviderSimple = @ptrFromInt(
        @alignOf(c.IRawElementProviderSimple),
    );
    try testing.expectEqual(c.S_OK, call(
        provider.hwndOverrideProvider(),
        "GetOverrideProviderForHwnd",
        .{ second_host.hwnd, &retained_override },
    ));
    try testing.expect(retained_override == null);
    try expectNativePageTextProviders(page.hwnd, &.{first_renderer.hwnd()});
    try owner.expectNotForeground();

    _ = c.ShowWindow(second_host.hwnd, c.SW_SHOWNA);
    try testing.expectEqual(c.S_OK, provider.publish(restored));
    var restored_override: ?*c.IRawElementProviderSimple = null;
    try testing.expectEqual(c.S_OK, call(
        provider.hwndOverrideProvider(),
        "GetOverrideProviderForHwnd",
        .{ second_host.hwnd, &restored_override },
    ));
    try testing.expect(restored_override != null);
    _ = call(restored_override.?, "Release", .{});
    try expectNativePageTextProviders(page.hwnd, &both_renderers);
    try owner.expectNotForeground();

    // Exercise the restored fragment through the real client API. ControlView
    // must preserve the visual split order rather than exposing the HWND host
    // hierarchy as duplicate controls.
    {
        var automation = try AutomationClient.init();
        defer automation.deinit();
        var native_page: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, call(
            automation.interface,
            "ElementFromHandle",
            .{ page.hwnd, &native_page },
        ));
        try testing.expect(native_page != null);
        defer _ = call(native_page.?, "Release", .{});

        var walker: ?*c.IUIAutomationTreeWalker = null;
        try testing.expectEqual(c.S_OK, call(
            automation.interface,
            "get_ControlViewWalker",
            .{&walker},
        ));
        try testing.expect(walker != null);
        defer _ = call(walker.?, "Release", .{});

        var control_type: c.CONTROLTYPEID = 0;
        try testing.expectEqual(c.S_OK, call(
            native_page.?,
            "get_CurrentControlType",
            .{&control_type},
        ));
        try testing.expectEqual(
            @as(c.CONTROLTYPEID, pane_control_type_id),
            control_type,
        );
        try expectNativeAutomationId(
            native_page.?,
            std.unicode.utf8ToUtf16LeStringLiteral("tab-page"),
        );

        var native_group: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, call(
            walker.?,
            "GetFirstChildElement",
            .{ native_page.?, &native_group },
        ));
        try testing.expect(native_group != null);
        defer _ = call(native_group.?, "Release", .{});
        control_type = 0;
        try testing.expectEqual(c.S_OK, call(
            native_group.?,
            "get_CurrentControlType",
            .{&control_type},
        ));
        try testing.expectEqual(
            @as(c.CONTROLTYPEID, group_control_type_id),
            control_type,
        );
        try expectNativeAutomationId(
            native_group.?,
            std.unicode.utf8ToUtf16LeStringLiteral("split-group"),
        );

        var extra_group: ?*c.IUIAutomationElement = @ptrFromInt(
            @alignOf(c.IUIAutomationElement),
        );
        try testing.expectEqual(c.S_OK, call(
            walker.?,
            "GetNextSiblingElement",
            .{ native_group.?, &extra_group },
        ));
        try testing.expect(extra_group == null);

        var first_pane: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, call(
            walker.?,
            "GetFirstChildElement",
            .{ native_group.?, &first_pane },
        ));
        try testing.expect(first_pane != null);
        defer _ = call(first_pane.?, "Release", .{});

        var divider: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, call(
            walker.?,
            "GetNextSiblingElement",
            .{ first_pane.?, &divider },
        ));
        try testing.expect(divider != null);
        defer _ = call(divider.?, "Release", .{});

        var second_pane: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, call(
            walker.?,
            "GetNextSiblingElement",
            .{ divider.?, &second_pane },
        ));
        try testing.expect(second_pane != null);
        defer _ = call(second_pane.?, "Release", .{});

        const ordered_children = [_]struct {
            element: *c.IUIAutomationElement,
            control_type: c.CONTROLTYPEID,
            automation_id: []const u16,
        }{
            .{
                .element = first_pane.?,
                .control_type = pane_control_type_id,
                .automation_id = std.unicode.utf8ToUtf16LeStringLiteral(
                    "pane-101",
                ),
            },
            .{
                .element = divider.?,
                .control_type = thumb_control_type_id,
                .automation_id = std.unicode.utf8ToUtf16LeStringLiteral(
                    "split-divider",
                ),
            },
            .{
                .element = second_pane.?,
                .control_type = pane_control_type_id,
                .automation_id = std.unicode.utf8ToUtf16LeStringLiteral(
                    "pane-202",
                ),
            },
        };
        for (ordered_children) |child| {
            control_type = 0;
            try testing.expectEqual(c.S_OK, call(
                child.element,
                "get_CurrentControlType",
                .{&control_type},
            ));
            try testing.expectEqual(child.control_type, control_type);
            try expectNativeAutomationId(
                child.element,
                child.automation_id,
            );
        }
        var extra_child: ?*c.IUIAutomationElement = @ptrFromInt(
            @alignOf(c.IUIAutomationElement),
        );
        try testing.expectEqual(c.S_OK, call(
            walker.?,
            "GetNextSiblingElement",
            .{ second_pane.?, &extra_child },
        ));
        try testing.expect(extra_child == null);

        try testing.expectEqual(c.S_OK, call(first_pane.?, "SetFocus", .{}));
        try testing.expectEqual(@as(usize, 1), action_owner.focus_count);
        try testing.expectEqual(@as(u64, 101), action_owner.pane_id);
        try owner.expectNotForeground();

        var transform_raw: ?*anyopaque = null;
        try testing.expectEqual(c.S_OK, call(
            divider.?,
            "GetCurrentPatternAs",
            .{
                c.UIA_TransformPatternId,
                &c.IID_IUIAutomationTransformPattern,
                &transform_raw,
            },
        ));
        try testing.expect(transform_raw != null);
        const transform: *c.IUIAutomationTransformPattern = @ptrCast(
            @alignCast(transform_raw.?),
        );
        defer _ = call(transform, "Release", .{});
        const move_x = -123.5;
        const move_y = 456.25;
        try testing.expectEqual(c.S_OK, call(
            transform,
            "Move",
            .{ move_x, move_y },
        ));
        try testing.expectEqual(@as(usize, 1), action_owner.move_count);
        try testing.expectEqual(
            restored_generation,
            action_owner.divider_key.generation,
        );
        try testing.expectEqual(
            restored_generation * 100 + 2,
            action_owner.divider_key.divider_id,
        );
        try testing.expectEqual(
            @as(u32, 7),
            action_owner.divider_key.handle_index,
        );
        try testing.expectEqual(
            Model.Orientation.horizontal,
            action_owner.divider_key.structural_orientation,
        );
        try testing.expectEqual(move_x, action_owner.move_x);
        try testing.expectEqual(move_y, action_owner.move_y);
        try owner.expectNotForeground();

        // The client-side element may outlive its detached live page. Calls
        // remain memory-safe and report the provider's terminal state.
        provider.detach();
        try testing.expectEqual(
            uia_e_element_not_available,
            call(first_pane.?, "SetFocus", .{}),
        );
        try testing.expectEqual(@as(usize, 1), action_owner.focus_count);
        try testing.expectEqual(@as(usize, 1), action_owner.move_count);
        try owner.expectNotForeground();
    }
    try testing.expectEqual(@as(c.ULONG, 1), provider.ref_count.load(.acquire));

    try testing.expect(c.RemoveWindowSubclass(
        page.hwnd,
        providerTestSubclassProc,
        113,
    ) != 0);
    page_subclass_installed = false;
    try testing.expectEqual(@as(usize, 1), restored.ref_count.load(.acquire));
    provider.release();
    provider_live = false;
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
    const provider = try UiaChromeProvider.create(
        testing.allocator,
        shared,
        testNoopActionCallbacks(),
    );
    defer provider.release();
    defer provider.detach();
    try testing.expectEqual(@as(usize, 2), shared.ref_count.load(.acquire));

    var options: c.ProviderOptions = c.ProviderOptions_ClientSideProvider;
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "get_ProviderOptions", .{&options}));
    try testing.expectEqual(
        c.ProviderOptions_ServerSideProvider |
            c.ProviderOptions_UseComThreading |
            c.ProviderOptions_ProviderOwnsSetFocus,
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
    try testing.expectEqual(@as(c.VARTYPE, c.VT_EMPTY), property.unnamed_0.unnamed_0.vt);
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
    try testing.expectEqual(c.S_OK, call(first_pane.?, "SetFocus", .{}));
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

test "UIA chrome zoom exposes HWND overrides only for reachable panes" {
    const testing = std.testing;
    const normal_generation: u64 = 11;
    const zoom_generation = normal_generation + 1;
    const restored_generation = zoom_generation + 1;
    var apartment = try ComApartment.init(.allow_changed_mode);
    defer apartment.deinit();
    var root_window = try HiddenWindow.init();
    defer root_window.deinit();
    var first_host = try HiddenWindow.init();
    defer first_host.deinit();
    var second_host = try HiddenWindow.init();
    defer second_host.deinit();

    const normal = try testShared(
        testing.allocator,
        root_window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        1,
        normal_generation,
    );
    defer normal.release();
    const zoomed = try testSharedWithZoom(
        testing.allocator,
        root_window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        2,
        zoom_generation,
        101,
    );
    defer zoomed.release();
    const restored = try testShared(
        testing.allocator,
        root_window.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        3,
        restored_generation,
    );
    defer restored.release();
    const provider = try UiaChromeProvider.create(
        testing.allocator,
        normal,
        testNoopActionCallbacks(),
    );
    var provider_live = true;
    defer if (provider_live) {
        provider.detach();
        provider.release();
    };

    var first_simple: ?*c.IRawElementProviderSimple = null;
    try testing.expectEqual(c.S_OK, call(
        provider.hwndOverrideProvider(),
        "GetOverrideProviderForHwnd",
        .{ first_host.hwnd, &first_simple },
    ));
    try testing.expect(first_simple != null);
    defer _ = call(first_simple.?, "Release", .{});
    var first_fragment_raw: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, call(first_simple.?, "QueryInterface", .{
        &iid_raw_element_provider_fragment,
        &first_fragment_raw,
    }));
    const first_fragment: *c.IRawElementProviderFragment = @ptrCast(
        @alignCast(first_fragment_raw.?),
    );
    defer _ = call(first_fragment, "Release", .{});
    const first_runtime = try runtimeId(first_fragment);

    var second_simple: ?*c.IRawElementProviderSimple = null;
    try testing.expectEqual(c.S_OK, call(
        provider.hwndOverrideProvider(),
        "GetOverrideProviderForHwnd",
        .{ second_host.hwnd, &second_simple },
    ));
    try testing.expect(second_simple != null);
    defer _ = call(second_simple.?, "Release", .{});
    var second_fragment_raw: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, call(second_simple.?, "QueryInterface", .{
        &iid_raw_element_provider_fragment,
        &second_fragment_raw,
    }));
    const second_fragment: *c.IRawElementProviderFragment = @ptrCast(
        @alignCast(second_fragment_raw.?),
    );
    defer _ = call(second_fragment, "Release", .{});
    const second_runtime = try runtimeId(second_fragment);

    try testing.expectEqual(c.S_OK, provider.publish(zoomed));
    try testing.expectEqual(@as(usize, 1), normal.ref_count.load(.acquire));
    try testing.expectEqual(second_runtime, try runtimeId(second_fragment));

    var zoom_child: ?*c.IRawElementProviderFragment = null;
    try testing.expectEqual(c.S_OK, call(provider.fragmentProvider(), "Navigate", .{
        c.NavigateDirection_FirstChild,
        &zoom_child,
    }));
    try testing.expect(zoom_child != null);
    try testing.expectEqual(first_runtime, try runtimeId(zoom_child.?));
    _ = call(zoom_child.?, "Release", .{});

    var active_override: ?*c.IRawElementProviderSimple = null;
    try testing.expectEqual(c.S_OK, call(
        provider.hwndOverrideProvider(),
        "GetOverrideProviderForHwnd",
        .{ first_host.hwnd, &active_override },
    ));
    try testing.expect(active_override != null);
    _ = call(active_override.?, "Release", .{});
    var retained_override: ?*c.IRawElementProviderSimple = @ptrFromInt(
        @alignOf(c.IRawElementProviderSimple),
    );
    try testing.expectEqual(c.S_OK, call(
        provider.hwndOverrideProvider(),
        "GetOverrideProviderForHwnd",
        .{ second_host.hwnd, &retained_override },
    ));
    try testing.expect(retained_override == null);

    try testing.expectEqual(c.S_OK, provider.publish(restored));
    try testing.expectEqual(@as(usize, 1), zoomed.ref_count.load(.acquire));
    var restored_override: ?*c.IRawElementProviderSimple = null;
    try testing.expectEqual(c.S_OK, call(
        provider.hwndOverrideProvider(),
        "GetOverrideProviderForHwnd",
        .{ second_host.hwnd, &restored_override },
    ));
    try testing.expect(restored_override != null);
    var restored_fragment_raw: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, call(restored_override.?, "QueryInterface", .{
        &iid_raw_element_provider_fragment,
        &restored_fragment_raw,
    }));
    const restored_fragment: *c.IRawElementProviderFragment = @ptrCast(
        @alignCast(restored_fragment_raw.?),
    );
    try testing.expectEqual(second_runtime, try runtimeId(restored_fragment));
    _ = call(restored_fragment, "Release", .{});
    _ = call(restored_override.?, "Release", .{});

    provider.detach();
    try testing.expectEqual(@as(usize, 1), restored.ref_count.load(.acquire));
    provider.release();
    provider_live = false;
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
    const provider = try UiaChromeProvider.create(
        testing.allocator,
        initial,
        testNoopActionCallbacks(),
    );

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

    const provider = try UiaChromeProvider.create(
        testing.allocator,
        shared,
        testNoopActionCallbacks(),
    );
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
        const candidate = UiaChromeProvider.create(
            failing.allocator(),
            shared,
            testNoopActionCallbacks(),
        ) catch |err| {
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

test "UIA chrome action exposes exact pane focus and divider transform semantics" {
    const testing = std.testing;
    var apartment = try ComApartment.init(.allow_changed_mode);
    defer apartment.deinit();
    var root_window = try HiddenWindow.init();
    defer root_window.deinit();
    var first_host = try HiddenWindow.init();
    defer first_host.deinit();
    var second_host = try HiddenWindow.init();
    defer second_host.deinit();
    try root_window.expectNotForeground();
    try first_host.expectNotForeground();
    try second_host.expectNotForeground();

    // Pattern exposure, canonical identity, ref ownership, capabilities, and
    // ordinary exact-scalar callbacks all share one coherent initial value.
    {
        const shared = try testShared(
            testing.allocator,
            root_window.hwnd,
            first_host.hwnd,
            second_host.hwnd,
            1,
            11,
        );
        defer shared.release();
        // A hidden/offscreen page still performs logical pane selection. The
        // owner callback decides whether native focus is currently eligible.
        shared.value.root.offscreen = true;
        const first_index = nodeIndex(&shared.value, .pane, 101);
        shared.value.nodes[first_index].offscreen = true;

        var owner: FakeActionOwner = .{};
        const provider = try UiaChromeProvider.create(
            testing.allocator,
            shared,
            owner.callbacks(),
        );
        owner.provider = provider;
        defer provider.release();
        defer provider.detach();

        const group_index = nodeIndex(&shared.value, .split_group, 1101);
        const divider_index = nodeIndex(&shared.value, .divider, 1102);
        const group = try ChromeElement.create(
            testing.allocator,
            provider,
            shared.value.nodeKey(group_index),
        );
        defer _ = group.release();
        const pane = try ChromeElement.create(
            testing.allocator,
            provider,
            shared.value.nodeKey(first_index),
        );
        defer _ = pane.release();
        const divider = try ChromeElement.create(
            testing.allocator,
            provider,
            shared.value.nodeKey(divider_index),
        );
        defer _ = divider.release();

        const expected_options = c.ProviderOptions_ServerSideProvider |
            c.ProviderOptions_UseComThreading |
            c.ProviderOptions_ProviderOwnsSetFocus;
        var options: c.ProviderOptions = c.ProviderOptions_ClientSideProvider;
        try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "get_ProviderOptions", .{&options}));
        try testing.expectEqual(expected_options, options);
        options = c.ProviderOptions_ClientSideProvider;
        try testing.expectEqual(c.S_OK, call(&group.simple, "get_ProviderOptions", .{&options}));
        try testing.expectEqual(expected_options, options);
        options = c.ProviderOptions_ClientSideProvider;
        try testing.expectEqual(c.S_OK, call(&pane.simple, "get_ProviderOptions", .{&options}));
        try testing.expectEqual(
            expected_options | c.ProviderOptions_OverrideProvider,
            options,
        );
        options = c.ProviderOptions_ClientSideProvider;
        try testing.expectEqual(c.S_OK, call(&divider.simple, "get_ProviderOptions", .{&options}));
        try testing.expectEqual(expected_options, options);

        var transform_raw: ?*anyopaque = @ptrFromInt(1);
        try testing.expectEqual(c.E_NOINTERFACE, call(provider.simpleProvider(), "QueryInterface", .{
            &iid_transform_provider,
            &transform_raw,
        }));
        try testing.expect(transform_raw == null);
        for ([_]*ChromeElement{ group, pane }) |element| {
            transform_raw = @ptrFromInt(1);
            try testing.expectEqual(c.E_NOINTERFACE, call(&element.simple, "QueryInterface", .{
                &iid_transform_provider,
                &transform_raw,
            }));
            try testing.expect(transform_raw == null);
        }

        try testing.expectEqual(@as(c.ULONG, 1), divider.ref_count.load(.acquire));
        var pattern: ?*c.IUnknown = null;
        try testing.expectEqual(c.S_OK, call(&divider.simple, "GetPatternProvider", .{
            c.UIA_TransformPatternId,
            &pattern,
        }));
        try testing.expect(pattern != null);
        try testing.expect(@as(*anyopaque, @ptrCast(pattern.?)) == @as(*anyopaque, @ptrCast(&divider.transform)));
        try testing.expectEqual(@as(c.ULONG, 2), divider.ref_count.load(.acquire));

        var identity: ?*anyopaque = null;
        try testing.expectEqual(c.S_OK, call(pattern.?, "QueryInterface", .{
            &iid_unknown,
            &identity,
        }));
        try testing.expect(identity.? == @as(*anyopaque, @ptrCast(&divider.simple)));
        try testing.expectEqual(@as(c.ULONG, 3), divider.ref_count.load(.acquire));
        _ = call(@as(*c.IUnknown, @ptrCast(@alignCast(identity.?))), "Release", .{});
        try testing.expectEqual(@as(c.ULONG, 2), divider.ref_count.load(.acquire));
        _ = call(pattern.?, "Release", .{});
        try testing.expectEqual(@as(c.ULONG, 1), divider.ref_count.load(.acquire));

        transform_raw = null;
        try testing.expectEqual(c.S_OK, call(&divider.fragment, "QueryInterface", .{
            &iid_transform_provider,
            &transform_raw,
        }));
        try testing.expect(transform_raw.? == @as(*anyopaque, @ptrCast(&divider.transform)));
        try testing.expectEqual(@as(c.ULONG, 2), divider.ref_count.load(.acquire));
        _ = call(@as(*c.IUnknown, @ptrCast(@alignCast(transform_raw.?))), "Release", .{});
        try testing.expectEqual(@as(c.ULONG, 1), divider.ref_count.load(.acquire));
        try testing.expectEqual(c.E_POINTER, call(&divider.transform, "QueryInterface", .{
            &iid_unknown,
            null,
        }));
        var initialized_transform_qi: ?*anyopaque = @ptrFromInt(1);
        try testing.expectEqual(c.E_POINTER, call(&divider.transform, "QueryInterface", .{
            null,
            &initialized_transform_qi,
        }));
        try testing.expect(initialized_transform_qi == null);
        var fragment_raw: ?*anyopaque = null;
        try testing.expectEqual(c.S_OK, call(&divider.transform, "QueryInterface", .{
            &iid_raw_element_provider_fragment,
            &fragment_raw,
        }));
        try testing.expect(fragment_raw.? == @as(*anyopaque, @ptrCast(&divider.fragment)));
        var transform_identity: ?*anyopaque = null;
        try testing.expectEqual(c.S_OK, call(
            @as(*c.IUnknown, @ptrCast(@alignCast(fragment_raw.?))),
            "QueryInterface",
            .{ &iid_unknown, &transform_identity },
        ));
        try testing.expect(transform_identity.? == @as(*anyopaque, @ptrCast(&divider.simple)));
        _ = call(@as(*c.IUnknown, @ptrCast(@alignCast(transform_identity.?))), "Release", .{});
        _ = call(@as(*c.IUnknown, @ptrCast(@alignCast(fragment_raw.?))), "Release", .{});
        try testing.expectEqual(@as(c.ULONG, 1), divider.ref_count.load(.acquire));

        for ([_]c.PATTERNID{
            c.UIA_InvokePatternId,
            c.UIA_SelectionItemPatternId,
            c.UIA_SelectionPatternId,
            c.UIA_RangeValuePatternId,
        }) |pattern_id| {
            pattern = @ptrFromInt(@alignOf(c.IUnknown));
            try testing.expectEqual(c.S_OK, call(&divider.simple, "GetPatternProvider", .{
                pattern_id,
                &pattern,
            }));
            try testing.expect(pattern == null);
        }
        for ([_]*c.IRawElementProviderSimple{
            provider.simpleProvider(),
            &group.simple,
            &pane.simple,
        }) |simple| {
            pattern = @ptrFromInt(@alignOf(c.IUnknown));
            try testing.expectEqual(c.S_OK, call(simple, "GetPatternProvider", .{
                c.UIA_TransformPatternId,
                &pattern,
            }));
            try testing.expect(pattern == null);
        }

        try testing.expectEqual(c.E_POINTER, call(&divider.transform, "get_CanMove", .{null}));
        try testing.expectEqual(c.E_POINTER, call(&divider.transform, "get_CanResize", .{null}));
        try testing.expectEqual(c.E_POINTER, call(&divider.transform, "get_CanRotate", .{null}));
        var capability: c.BOOL = c.FALSE;
        try testing.expectEqual(c.S_OK, call(&divider.transform, "get_CanMove", .{&capability}));
        try testing.expectEqual(c.TRUE, capability);
        capability = c.TRUE;
        try testing.expectEqual(c.S_OK, call(&divider.transform, "get_CanResize", .{&capability}));
        try testing.expectEqual(c.FALSE, capability);
        capability = c.TRUE;
        try testing.expectEqual(c.S_OK, call(&divider.transform, "get_CanRotate", .{&capability}));
        try testing.expectEqual(c.FALSE, capability);

        var property: c.VARIANT = std.mem.zeroes(c.VARIANT);
        try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "GetPropertyValue", .{
            orientation_property_id,
            &property,
        }));
        try testing.expectEqual(@as(c.VARTYPE, c.VT_EMPTY), property.unnamed_0.unnamed_0.vt);
        try testing.expectEqual(c.S_OK, call(&group.simple, "GetPropertyValue", .{
            orientation_property_id,
            &property,
        }));
        try testing.expectEqual(@as(c.VARTYPE, c.VT_EMPTY), property.unnamed_0.unnamed_0.vt);
        try testing.expectEqual(c.S_OK, call(&pane.simple, "GetPropertyValue", .{
            orientation_property_id,
            &property,
        }));
        try testing.expectEqual(@as(c.VARTYPE, c.VT_EMPTY), property.unnamed_0.unnamed_0.vt);
        try testing.expectEqual(c.S_OK, call(&divider.simple, "GetPropertyValue", .{
            orientation_property_id,
            &property,
        }));
        try testing.expectEqual(@as(c.VARTYPE, c.VT_I4), property.unnamed_0.unnamed_0.vt);
        try testing.expectEqual(
            @as(c.LONG, c.OrientationType_Vertical),
            property.unnamed_0.unnamed_0.unnamed_0.lVal,
        );

        try testing.expectEqual(uia_e_not_supported, call(provider.fragmentProvider(), "SetFocus", .{}));
        try testing.expectEqual(uia_e_not_supported, call(&group.fragment, "SetFocus", .{}));
        try testing.expectEqual(uia_e_not_supported, call(&divider.fragment, "SetFocus", .{}));
        try testing.expectEqual(@as(usize, 0), owner.focus_count);
        try testing.expectEqual(c.S_OK, call(&pane.fragment, "SetFocus", .{}));
        try testing.expectEqual(@as(usize, 1), owner.focus_count);
        try testing.expectEqual(@as(u64, 101), owner.pane_id);

        const x: f64 = -247.25;
        const y: f64 = 91.5;
        try testing.expectEqual(c.S_OK, call(&divider.transform, "Move", .{ x, y }));
        try testing.expectEqual(@as(usize, 1), owner.move_count);
        try testing.expectEqual(@as(u64, 11), owner.divider_key.generation);
        try testing.expectEqual(@as(u64, 1102), owner.divider_key.divider_id);
        try testing.expectEqual(@as(u32, 7), owner.divider_key.handle_index);
        try testing.expectEqual(Model.Orientation.horizontal, owner.divider_key.structural_orientation);
        try testing.expectEqual(x, owner.move_x);
        try testing.expectEqual(y, owner.move_y);
        try testing.expectEqual(uia_e_invalid_operation, call(&divider.transform, "Resize", .{ 42.5, 99.25 }));
        try testing.expectEqual(uia_e_invalid_operation, call(&divider.transform, "Rotate", .{-33.75}));
        try testing.expectEqual(@as(usize, 1), owner.move_count);

        for ([_][2]f64{
            .{ std.math.nan(f64), 0 },
            .{ 0, std.math.nan(f64) },
            .{ std.math.inf(f64), 0 },
            .{ 0, -std.math.inf(f64) },
        }) |coordinates| {
            try testing.expectEqual(c.E_INVALIDARG, call(&divider.transform, "Move", .{
                coordinates[0],
                coordinates[1],
            }));
        }
        try testing.expectEqual(@as(usize, 1), owner.move_count);

        owner.focus_result = c.E_FAIL;
        try testing.expectEqual(c.E_FAIL, call(&pane.fragment, "SetFocus", .{}));
        owner.move_result = c.E_ABORT;
        try testing.expectEqual(c.E_ABORT, call(&divider.transform, "Move", .{ -1.5, -2.25 }));
        try testing.expectEqual(@as(usize, 2), owner.focus_count);
        try testing.expectEqual(@as(usize, 2), owner.move_count);

        const WrongThread = struct {
            pane: *c.IRawElementProviderFragment,
            transform: *c.ITransformProvider,
            focus_hr: c.HRESULT = c.S_OK,
            move_hr: c.HRESULT = c.S_OK,
            resize_hr: c.HRESULT = c.S_OK,
            capability_hr: c.HRESULT = c.S_OK,
            capability: c.BOOL = c.TRUE,

            fn run(self: *@This()) void {
                self.focus_hr = call(self.pane, "SetFocus", .{});
                self.move_hr = call(self.transform, "Move", .{ 1.25, 2.5 });
                self.resize_hr = call(self.transform, "Resize", .{ 10.0, 20.0 });
                self.capability_hr = call(self.transform, "get_CanMove", .{&self.capability});
            }
        };
        var wrong_thread: WrongThread = .{
            .pane = &pane.fragment,
            .transform = &divider.transform,
        };
        const thread = try std.Thread.spawn(.{}, WrongThread.run, .{&wrong_thread});
        thread.join();
        try testing.expectEqual(rpc_e_wrong_thread, wrong_thread.focus_hr);
        try testing.expectEqual(rpc_e_wrong_thread, wrong_thread.move_hr);
        try testing.expectEqual(rpc_e_wrong_thread, wrong_thread.resize_hr);
        try testing.expectEqual(rpc_e_wrong_thread, wrong_thread.capability_hr);
        try testing.expectEqual(c.FALSE, wrong_thread.capability);
        try testing.expectEqual(@as(usize, 2), owner.focus_count);
        try testing.expectEqual(@as(usize, 2), owner.move_count);
    }

    // Disabled elements retain their capabilities but reject every action
    // without crossing the owner callback boundary.
    {
        const shared = try testShared(
            testing.allocator,
            root_window.hwnd,
            first_host.hwnd,
            second_host.hwnd,
            1,
            21,
        );
        defer shared.release();
        const pane_index = nodeIndex(&shared.value, .pane, 101);
        const divider_index = nodeIndex(&shared.value, .divider, 2102);
        shared.value.nodes[pane_index].enabled = false;
        shared.value.nodes[divider_index].enabled = false;
        var owner: FakeActionOwner = .{};
        const provider = try UiaChromeProvider.create(
            testing.allocator,
            shared,
            owner.callbacks(),
        );
        owner.provider = provider;
        defer provider.release();
        defer provider.detach();
        const pane = try ChromeElement.create(
            testing.allocator,
            provider,
            shared.value.nodeKey(pane_index),
        );
        defer _ = pane.release();
        const divider = try ChromeElement.create(
            testing.allocator,
            provider,
            shared.value.nodeKey(divider_index),
        );
        defer _ = divider.release();

        try testing.expectEqual(uia_e_element_not_enabled, call(&pane.fragment, "SetFocus", .{}));
        try testing.expectEqual(uia_e_element_not_enabled, call(&divider.transform, "Move", .{ 1.0, 2.0 }));
        try testing.expectEqual(uia_e_invalid_operation, call(&divider.transform, "Resize", .{ 1.0, 2.0 }));
        try testing.expectEqual(uia_e_invalid_operation, call(&divider.transform, "Rotate", .{1.0}));
        var can_move: c.BOOL = c.FALSE;
        try testing.expectEqual(c.S_OK, call(&divider.transform, "get_CanMove", .{&can_move}));
        try testing.expectEqual(c.TRUE, can_move);
        try testing.expectEqual(@as(usize, 0), owner.focus_count);
        try testing.expectEqual(@as(usize, 0), owner.move_count);
    }

    // Offscreen panes remain logically focusable, but an offscreen divider is
    // not a currently visible movable control and never reaches its callback.
    {
        const shared = try testShared(
            testing.allocator,
            root_window.hwnd,
            first_host.hwnd,
            second_host.hwnd,
            1,
            26,
        );
        defer shared.release();
        const pane_index = nodeIndex(&shared.value, .pane, 101);
        const divider_index = nodeIndex(&shared.value, .divider, 2602);
        shared.value.nodes[pane_index].offscreen = true;
        shared.value.nodes[divider_index].offscreen = true;
        var owner: FakeActionOwner = .{};
        const provider = try UiaChromeProvider.create(
            testing.allocator,
            shared,
            owner.callbacks(),
        );
        owner.provider = provider;
        defer provider.release();
        defer provider.detach();
        const pane = try ChromeElement.create(
            testing.allocator,
            provider,
            shared.value.nodeKey(pane_index),
        );
        defer _ = pane.release();
        const divider = try ChromeElement.create(
            testing.allocator,
            provider,
            shared.value.nodeKey(divider_index),
        );
        defer _ = divider.release();

        try testing.expectEqual(c.S_OK, call(&pane.fragment, "SetFocus", .{}));
        try testing.expectEqual(@as(usize, 1), owner.focus_count);
        try testing.expectEqual(@as(u64, 101), owner.pane_id);
        try testing.expectEqual(uia_e_element_not_available, call(&divider.transform, "Move", .{
            1.25,
            2.5,
        }));
        try testing.expectEqual(uia_e_element_not_available, call(&divider.transform, "Move", .{
            std.math.nan(f64),
            std.math.inf(f64),
        }));
        try testing.expectEqual(@as(usize, 0), owner.move_count);
    }

    // The visual divider Orientation is perpendicular to its structural split
    // orientation, while the owner callback receives the structural value.
    {
        const shared = try testShared(
            testing.allocator,
            root_window.hwnd,
            first_host.hwnd,
            second_host.hwnd,
            1,
            31,
        );
        defer shared.release();
        const group_index = nodeIndex(&shared.value, .split_group, 3101);
        const divider_index = nodeIndex(&shared.value, .divider, 3102);
        shared.value.nodes[group_index].target.split_group.orientation = .vertical;
        shared.value.nodes[divider_index].target.divider.orientation = .vertical;
        var owner: FakeActionOwner = .{};
        const provider = try UiaChromeProvider.create(
            testing.allocator,
            shared,
            owner.callbacks(),
        );
        owner.provider = provider;
        defer provider.release();
        defer provider.detach();
        const divider = try ChromeElement.create(
            testing.allocator,
            provider,
            shared.value.nodeKey(divider_index),
        );
        defer _ = divider.release();
        var property: c.VARIANT = std.mem.zeroes(c.VARIANT);
        try testing.expectEqual(c.S_OK, call(&divider.simple, "GetPropertyValue", .{
            orientation_property_id,
            &property,
        }));
        try testing.expectEqual(
            @as(c.LONG, c.OrientationType_Horizontal),
            property.unnamed_0.unnamed_0.unnamed_0.lVal,
        );
        try testing.expectEqual(c.S_OK, call(&divider.transform, "Move", .{ -3.5, 4.25 }));
        try testing.expectEqual(Model.Orientation.vertical, owner.divider_key.structural_orientation);
    }

    // A publication that removes a pane or advances divider generation makes
    // retained action providers unavailable before any callback is attempted.
    {
        const initial = try testShared(
            testing.allocator,
            root_window.hwnd,
            first_host.hwnd,
            second_host.hwnd,
            1,
            41,
        );
        defer initial.release();
        const next_generation = try testShared(
            testing.allocator,
            root_window.hwnd,
            first_host.hwnd,
            second_host.hwnd,
            2,
            42,
        );
        defer next_generation.release();
        const removed = try testSinglePaneShared(
            testing.allocator,
            root_window.hwnd,
            second_host.hwnd,
            3,
            43,
            202,
        );
        defer removed.release();
        var owner: FakeActionOwner = .{};
        const provider = try UiaChromeProvider.create(
            testing.allocator,
            initial,
            owner.callbacks(),
        );
        owner.provider = provider;
        defer provider.release();
        defer provider.detach();
        const pane = try ChromeElement.create(
            testing.allocator,
            provider,
            initial.value.nodeKey(nodeIndex(&initial.value, .pane, 101)),
        );
        defer _ = pane.release();
        const divider = try ChromeElement.create(
            testing.allocator,
            provider,
            initial.value.nodeKey(nodeIndex(&initial.value, .divider, 4102)),
        );
        defer _ = divider.release();

        try testing.expectEqual(c.S_OK, provider.publish(next_generation));
        try testing.expectEqual(uia_e_element_not_available, call(&divider.transform, "Move", .{ 1.0, 2.0 }));
        try testing.expectEqual(uia_e_element_not_available, call(&divider.transform, "Move", .{
            std.math.nan(f64),
            std.math.inf(f64),
        }));
        try testing.expectEqual(uia_e_element_not_available, call(&divider.transform, "Resize", .{ 1.0, 2.0 }));
        var capability: c.BOOL = c.TRUE;
        try testing.expectEqual(uia_e_element_not_available, call(&divider.transform, "get_CanMove", .{&capability}));
        try testing.expectEqual(c.FALSE, capability);
        try testing.expectEqual(c.S_OK, provider.publish(removed));
        try testing.expectEqual(uia_e_element_not_available, call(&pane.fragment, "SetFocus", .{}));
        try testing.expectEqual(@as(usize, 0), owner.focus_count);
        try testing.expectEqual(@as(usize, 0), owner.move_count);
    }

    // Reentrant publications are observed after the callback: retained scalar
    // identity succeeds, while changed handle identity or removal is reported
    // as unavailable even when the callback itself returned success.
    {
        const initial = try testShared(
            testing.allocator,
            root_window.hwnd,
            first_host.hwnd,
            second_host.hwnd,
            1,
            51,
        );
        defer initial.release();
        const after_focus = try testShared(
            testing.allocator,
            root_window.hwnd,
            first_host.hwnd,
            second_host.hwnd,
            2,
            51,
        );
        defer after_focus.release();
        const after_move = try testShared(
            testing.allocator,
            root_window.hwnd,
            first_host.hwnd,
            second_host.hwnd,
            3,
            51,
        );
        defer after_move.release();
        const changed_key = try testShared(
            testing.allocator,
            root_window.hwnd,
            first_host.hwnd,
            second_host.hwnd,
            4,
            51,
        );
        defer changed_key.release();
        const changed_divider_index = nodeIndex(&changed_key.value, .divider, 5102);
        changed_key.value.nodes[changed_divider_index].target.divider.handle_index = 99;
        const removed = try testSinglePaneShared(
            testing.allocator,
            root_window.hwnd,
            second_host.hwnd,
            5,
            52,
            202,
        );
        defer removed.release();
        var owner: FakeActionOwner = .{};
        const provider = try UiaChromeProvider.create(
            testing.allocator,
            initial,
            owner.callbacks(),
        );
        owner.provider = provider;
        defer provider.release();
        defer provider.detach();
        const pane = try ChromeElement.create(
            testing.allocator,
            provider,
            initial.value.nodeKey(nodeIndex(&initial.value, .pane, 101)),
        );
        defer _ = pane.release();
        const divider = try ChromeElement.create(
            testing.allocator,
            provider,
            initial.value.nodeKey(nodeIndex(&initial.value, .divider, 5102)),
        );
        defer _ = divider.release();

        owner.publish_on_focus = after_focus;
        try testing.expectEqual(c.S_OK, call(&pane.fragment, "SetFocus", .{}));
        try testing.expectEqual(c.S_OK, owner.reentrant_hr);
        owner.publish_on_focus = null;
        owner.publish_on_move = after_move;
        try testing.expectEqual(c.S_OK, call(&divider.transform, "Move", .{ 6.5, -7.25 }));
        try testing.expectEqual(c.S_OK, owner.reentrant_hr);
        owner.publish_on_move = changed_key;
        try testing.expectEqual(uia_e_element_not_available, call(&divider.transform, "Move", .{ 8.5, 9.25 }));
        try testing.expectEqual(c.S_OK, owner.reentrant_hr);
        owner.publish_on_move = null;
        owner.publish_on_focus = removed;
        try testing.expectEqual(uia_e_element_not_available, call(&pane.fragment, "SetFocus", .{}));
        try testing.expectEqual(c.S_OK, owner.reentrant_hr);
        try testing.expectEqual(@as(usize, 2), owner.focus_count);
        try testing.expectEqual(@as(usize, 2), owner.move_count);
    }

    // Detach and release of the caller's last element reference during Move
    // cannot free the callback frame. Post-callback identity revalidation wins
    // and all later calls deterministically initialize outputs as unavailable.
    {
        const shared = try testShared(
            testing.allocator,
            root_window.hwnd,
            first_host.hwnd,
            second_host.hwnd,
            1,
            61,
        );
        defer shared.release();
        var owner: FakeActionOwner = .{};
        const provider = try UiaChromeProvider.create(
            testing.allocator,
            shared,
            owner.callbacks(),
        );
        owner.provider = provider;
        defer provider.release();
        const divider = try ChromeElement.create(
            testing.allocator,
            provider,
            shared.value.nodeKey(nodeIndex(&shared.value, .divider, 6102)),
        );
        const retained = try ChromeElement.create(
            testing.allocator,
            provider,
            shared.value.nodeKey(nodeIndex(&shared.value, .divider, 6102)),
        );
        defer _ = retained.release();
        owner.detach_on_move = true;
        owner.release_on_move = @ptrCast(&divider.transform);
        try testing.expectEqual(uia_e_element_not_available, call(&divider.transform, "Move", .{
            -10.5,
            20.25,
        }));
        try testing.expectEqual(@as(usize, 1), owner.move_count);
        try testing.expect(provider.detached);
        try testing.expect(provider.action_callbacks == null);
        try testing.expect(provider.current == null);
        try testing.expectEqual(uia_e_element_not_available, call(&retained.transform, "Move", .{
            std.math.nan(f64),
            std.math.inf(f64),
        }));
        var capability: c.BOOL = c.TRUE;
        try testing.expectEqual(uia_e_element_not_available, call(&retained.transform, "get_CanMove", .{&capability}));
        try testing.expectEqual(c.FALSE, capability);

        var pattern: ?*c.IUnknown = @ptrFromInt(@alignOf(c.IUnknown));
        try testing.expectEqual(uia_e_element_not_available, call(provider.simpleProvider(), "GetPatternProvider", .{
            c.UIA_TransformPatternId,
            &pattern,
        }));
        try testing.expect(pattern == null);
    }

    // SetFocus has the same self-retention contract as Transform.Move. A
    // callback may detach the owner and release the caller's last pane
    // reference; the active frame still revalidates safely and reports the
    // detached element unavailable.
    {
        const shared = try testShared(
            testing.allocator,
            root_window.hwnd,
            first_host.hwnd,
            second_host.hwnd,
            1,
            71,
        );
        defer shared.release();
        var owner: FakeActionOwner = .{};
        const provider = try UiaChromeProvider.create(
            testing.allocator,
            shared,
            owner.callbacks(),
        );
        owner.provider = provider;
        defer provider.release();
        const pane_key = shared.value.nodeKey(nodeIndex(&shared.value, .pane, 101));
        const pane = try ChromeElement.create(testing.allocator, provider, pane_key);
        const retained = try ChromeElement.create(testing.allocator, provider, pane_key);
        defer _ = retained.release();
        owner.detach_on_focus = true;
        owner.release_on_focus = @ptrCast(&pane.fragment);
        try testing.expectEqual(
            uia_e_element_not_available,
            call(&pane.fragment, "SetFocus", .{}),
        );
        try testing.expectEqual(@as(usize, 1), owner.focus_count);
        try testing.expectEqual(@as(u64, 101), owner.pane_id);
        try testing.expect(provider.detached);
        try testing.expect(provider.action_callbacks == null);
        try testing.expect(provider.current == null);
        try testing.expectEqual(@as(usize, 1), shared.ref_count.load(.acquire));
        try testing.expectEqual(@as(c.ULONG, 2), provider.ref_count.load(.acquire));
        try testing.expectEqual(
            uia_e_element_not_available,
            call(&retained.fragment, "SetFocus", .{}),
        );
        try testing.expectEqual(@as(usize, 1), owner.focus_count);
    }

    // A client-owned Transform pattern remains a valid COM object after a
    // normal owner detach, while every stateful method reports the detached
    // element unavailable and initializes capability outputs deterministically.
    {
        const shared = try testShared(
            testing.allocator,
            root_window.hwnd,
            first_host.hwnd,
            second_host.hwnd,
            1,
            81,
        );
        defer shared.release();
        var owner: FakeActionOwner = .{};
        const provider = try UiaChromeProvider.create(
            testing.allocator,
            shared,
            owner.callbacks(),
        );
        owner.provider = provider;
        defer provider.release();
        const divider = try ChromeElement.create(
            testing.allocator,
            provider,
            shared.value.nodeKey(nodeIndex(&shared.value, .divider, 8102)),
        );

        var pattern: ?*c.IUnknown = null;
        try testing.expectEqual(c.S_OK, call(&divider.simple, "GetPatternProvider", .{
            c.UIA_TransformPatternId,
            &pattern,
        }));
        try testing.expect(pattern != null);
        var transform_raw: ?*anyopaque = null;
        try testing.expectEqual(c.S_OK, call(pattern.?, "QueryInterface", .{
            &iid_transform_provider,
            &transform_raw,
        }));
        const transform: *c.ITransformProvider = @ptrCast(@alignCast(transform_raw.?));
        try testing.expect(@as(*anyopaque, @ptrCast(transform)) == @as(*anyopaque, @ptrCast(&divider.transform)));
        try testing.expectEqual(@as(c.ULONG, 3), divider.ref_count.load(.acquire));
        _ = call(pattern.?, "Release", .{});
        try testing.expectEqual(@as(c.ULONG, 2), divider.ref_count.load(.acquire));
        _ = divider.release();
        try testing.expectEqual(@as(c.ULONG, 1), divider.ref_count.load(.acquire));

        provider.detach();
        try testing.expect(provider.detached);
        try testing.expect(provider.action_callbacks == null);
        try testing.expect(provider.current == null);
        try testing.expectEqual(@as(usize, 1), shared.ref_count.load(.acquire));
        try testing.expectEqual(@as(c.ULONG, 2), provider.ref_count.load(.acquire));

        var capability: c.BOOL = c.TRUE;
        try testing.expectEqual(
            uia_e_element_not_available,
            call(transform, "get_CanMove", .{&capability}),
        );
        try testing.expectEqual(c.FALSE, capability);
        capability = c.TRUE;
        try testing.expectEqual(
            uia_e_element_not_available,
            call(transform, "get_CanResize", .{&capability}),
        );
        try testing.expectEqual(c.FALSE, capability);
        capability = c.TRUE;
        try testing.expectEqual(
            uia_e_element_not_available,
            call(transform, "get_CanRotate", .{&capability}),
        );
        try testing.expectEqual(c.FALSE, capability);
        try testing.expectEqual(uia_e_element_not_available, call(transform, "Move", .{
            std.math.nan(f64),
            std.math.inf(f64),
        }));
        try testing.expectEqual(
            uia_e_element_not_available,
            call(transform, "Resize", .{ std.math.nan(f64), std.math.inf(f64) }),
        );
        try testing.expectEqual(
            uia_e_element_not_available,
            call(transform, "Rotate", .{std.math.nan(f64)}),
        );
        try testing.expectEqual(@as(usize, 0), owner.move_count);

        var identity: ?*anyopaque = null;
        try testing.expectEqual(c.S_OK, call(transform, "QueryInterface", .{
            &iid_unknown,
            &identity,
        }));
        try testing.expect(identity.? == @as(*anyopaque, @ptrCast(&divider.simple)));
        try testing.expectEqual(@as(c.ULONG, 2), divider.ref_count.load(.acquire));
        _ = call(@as(*c.IUnknown, @ptrCast(@alignCast(identity.?))), "Release", .{});
        try testing.expectEqual(@as(c.ULONG, 1), divider.ref_count.load(.acquire));
        try testing.expectEqual(@as(c.ULONG, 0), call(transform, "Release", .{}));
        try testing.expectEqual(@as(c.ULONG, 1), provider.ref_count.load(.acquire));
    }

    try root_window.expectNotForeground();
    try first_host.expectNotForeground();
    try second_host.expectNotForeground();
}
