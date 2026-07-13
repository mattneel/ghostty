//! Refcounted UI Automation Simple/Text/Text2 provider for one renderer HWND.

const UiaTextProvider = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.uia_text_provider);
const Snapshot = @import("UiaTextSnapshot.zig");
const AccessibilityEvent = @import("../../AccessibilityEvent.zig");
const UiaTextEvents = @import("UiaTextEvents.zig");
const UiaTextRange = @import("UiaTextRange.zig");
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
const iid_raw_element_provider_advise_events: c.GUID = .{
    .Data1 = 0xa407b27b,
    .Data2 = 0x0f6d,
    .Data3 = 0x4427,
    .Data4 = .{ 0x92, 0x92, 0x47, 0x3c, 0x7b, 0xf9, 0x32, 0x58 },
};
const iid_text_provider: c.GUID = .{
    .Data1 = 0x3589c92c,
    .Data2 = 0x63f3,
    .Data3 = 0x4367,
    .Data4 = .{ 0x99, 0xbb, 0xad, 0xa6, 0x53, 0xb7, 0x7c, 0xf2 },
};
const iid_text_provider_2: c.GUID = .{
    .Data1 = 0x0dc5e6ed,
    .Data2 = 0x3e16,
    .Data3 = 0x4bf1,
    .Data4 = .{ 0x8f, 0x9a, 0xa9, 0x79, 0x87, 0x8b, 0xc1, 0x95 },
};

const text_pattern_id: c.PATTERNID = 10014;
const text_pattern_2_id: c.PATTERNID = 10024;
const control_type_property_id: c.PROPERTYID = 30003;
const name_property_id: c.PROPERTYID = 30005;
const has_keyboard_focus_property_id: c.PROPERTYID = 30008;
const is_keyboard_focusable_property_id: c.PROPERTYID = 30009;
const is_enabled_property_id: c.PROPERTYID = 30010;
const automation_id_property_id: c.PROPERTYID = 30011;
const class_name_property_id: c.PROPERTYID = 30012;
const is_control_element_property_id: c.PROPERTYID = 30016;
const is_content_element_property_id: c.PROPERTYID = 30017;
const native_window_handle_property_id: c.PROPERTYID = 30020;
const is_offscreen_property_id: c.PROPERTYID = 30022;
const provider_description_property_id: c.PROPERTYID = 30107;
const live_setting_property_id: c.PROPERTYID = 30135;
const layout_invalidated_event_id: c.EVENTID = 20008;
const text_selection_changed_event_id: c.EVENTID = 20014;
const text_changed_event_id: c.EVENTID = 20015;
const notification_event_id: c.EVENTID = 20035;
const document_control_type_id: c.LONG = 50030;
const uia_e_element_not_available: c.HRESULT = @bitCast(@as(u32, 0x80040201));
const uia_e_invalid_operation: c.HRESULT = @bitCast(@as(u32, 0x80131509));

const class_name = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyTerminal");
const provider_description = std.unicode.utf8ToUtf16LeStringLiteral(
    "Ghostty Win32 UI Automation terminal text provider",
);
const terminal_output_activity = std.unicode.utf8ToUtf16LeStringLiteral(
    "GhosttyTerminalTextOutput",
);

pub const State = struct {
    focused: bool = false,
    focusable: bool = true,
    enabled: bool = true,
    offscreen: bool = false,
};

pub const Callbacks = struct {
    userdata: ?*anyopaque,
    generation: *const fn (?*anyopaque, *u64) c.HRESULT,
    build_snapshot: *const fn (?*anyopaque, *?*Snapshot.Shared) c.HRESULT,
    state: *const fn (?*anyopaque, *State) c.HRESULT,
    geometry: *const fn (?*anyopaque, *Snapshot.Geometry) c.HRESULT,
    select: *const fn (?*anyopaque, u64, ?Snapshot.PointRange, bool) c.HRESULT,
    scroll_into_view: *const fn (?*anyopaque, u64, Snapshot.RowRange, bool) c.HRESULT,
    /// The core event coalescer is armed only after exact UIA discovery and is
    /// synchronously disarmed before Surface ownership is detached.
    set_events_armed: ?*const fn (?*anyopaque, bool) void = null,
};

/// UIAutomationCore's process-global listener and event entry points are kept
/// behind this narrow seam so the provider's ordering, ownership, and failure
/// behavior can be tested without registering a desktop UIA client.
pub const EventSink = struct {
    userdata: ?*anyopaque = null,
    clients_are_listening: *const fn (?*anyopaque) bool = productionClientsAreListening,
    raise_automation: *const fn (?*anyopaque, *c.IRawElementProviderSimple, c.EVENTID) c.HRESULT = productionRaiseAutomation,
    raise_notification: *const fn (?*anyopaque, *c.IRawElementProviderSimple, c.NotificationKind, c.NotificationProcessing, c.BSTR, c.BSTR) c.HRESULT = productionRaiseNotification,
    alloc_bstr: *const fn (?*anyopaque, []const u16) ?c.BSTR = productionAllocBstr,
    free_bstr: *const fn (?*anyopaque, c.BSTR) void = productionFreeBstr,
};

simple: c.IRawElementProviderSimple = .{ .lpVtbl = @constCast(&simple_vtable) },
text_2: c.ITextProvider2 = .{ .lpVtbl = @constCast(&text_vtable) },
advise_events: c.IRawElementProviderAdviseEvents = .{
    .lpVtbl = @constCast(&advise_events_vtable),
},
ref_count: std.atomic.Value(c.ULONG) = .init(1),
alloc: Allocator,
ui_thread_id: c.DWORD,
hwnd: c.HWND,
name: []u16,
automation_id: []u16,
callbacks: Callbacks,
cached_snapshot: ?*Snapshot.Shared = null,
event_baseline: ?*Snapshot.Shared = null,
echo_fifo: UiaTextEvents.EchoFifo,
event_sink: EventSink = .{},
events_armed: bool = false,
fallback_epoch: u64 = 0,
flushing_events: bool = false,
notification_suppressed: bool = true,
event_subscriptions: EventSubscriptions = .{},
detached: bool = false,

const EventSlot = struct {
    count: u32 = 0,
    epoch: u64 = 0,
    baseline: ?*Snapshot.Shared = null,

    fn active(self: *const EventSlot) bool {
        return self.count > 0;
    }

    fn matches(self: *const EventSlot, epoch: u64) bool {
        return self.active() and self.epoch == epoch;
    }

    fn replaceBaseline(self: *EventSlot, snapshot: *Snapshot.Shared) void {
        if (self.baseline) |current| {
            if (current.value.generation > snapshot.value.generation) return;
            if (current == snapshot) return;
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
    text: EventSlot = .{},
    selection: EventSlot = .{},
    layout: EventSlot = .{},
    notification: EventSlot = .{},

    fn count(self: EventSubscriptions) u64 {
        return @as(u64, self.text.count) + self.selection.count +
            self.layout.count + self.notification.count;
    }

    fn slot(self: *EventSubscriptions, event_id: c.EVENTID) ?*EventSlot {
        return switch (event_id) {
            text_changed_event_id => &self.text,
            text_selection_changed_event_id => &self.selection,
            layout_invalidated_event_id => &self.layout,
            notification_event_id => &self.notification,
            else => null,
        };
    }

    fn clearBaselines(self: *EventSubscriptions) void {
        self.text.clearBaseline();
        self.selection.clearBaseline();
        self.layout.clearBaseline();
        self.notification.clearBaseline();
    }
};

const EventSlotCapture = struct {
    epoch: u64 = 0,
    baseline: ?*Snapshot.Shared = null,

    fn init(slot: *const EventSlot) EventSlotCapture {
        if (!slot.active()) return .{};
        const baseline = slot.baseline;
        if (baseline) |snapshot| snapshot.addRef();
        return .{
            .epoch = slot.epoch,
            .baseline = baseline,
        };
    }

    fn deinit(self: *EventSlotCapture) void {
        if (self.baseline) |snapshot| snapshot.release();
        self.* = undefined;
    }
};

pub fn create(
    alloc: Allocator,
    hwnd: c.HWND,
    name_utf8: []const u8,
    callbacks: Callbacks,
) !*UiaTextProvider {
    return createWithEventSink(alloc, hwnd, name_utf8, callbacks, .{});
}

pub fn createWithEventSink(
    alloc: Allocator,
    hwnd: c.HWND,
    name_utf8: []const u8,
    callbacks: Callbacks,
    event_sink: EventSink,
) !*UiaTextProvider {
    if (hwnd == null) return error.InvalidWindow;
    const name = try std.unicode.utf8ToUtf16LeAlloc(alloc, name_utf8);
    errdefer alloc.free(name);
    const automation_id_utf8 = try std.fmt.allocPrint(
        alloc,
        "ghostty-terminal-{X}",
        .{@intFromPtr(hwnd)},
    );
    defer alloc.free(automation_id_utf8);
    const automation_id = try std.unicode.utf8ToUtf16LeAlloc(alloc, automation_id_utf8);
    errdefer alloc.free(automation_id);
    const self = try alloc.create(UiaTextProvider);
    self.* = .{
        .alloc = alloc,
        .ui_thread_id = c.GetCurrentThreadId(),
        .hwnd = hwnd,
        .name = name,
        .automation_id = automation_id,
        .callbacks = callbacks,
        .echo_fifo = UiaTextEvents.EchoFifo.init(alloc),
        .event_sink = event_sink,
    };
    return self;
}

pub fn simpleProvider(self: *UiaTextProvider) *c.IRawElementProviderSimple {
    return &self.simple;
}

pub fn textProvider2(self: *UiaTextProvider) *c.ITextProvider2 {
    return &self.text_2;
}

pub fn adviseEventsProvider(self: *UiaTextProvider) *c.IRawElementProviderAdviseEvents {
    return &self.advise_events;
}

pub fn addRef(self: *UiaTextProvider) void {
    _ = simpleAddRef(&self.simple);
}

pub fn release(self: *UiaTextProvider) void {
    _ = simpleRelease(&self.simple);
}

pub fn setName(self: *UiaTextProvider, name_utf8: []const u8) !void {
    self.assertUiThread();
    if (self.detached) return;
    const next = try std.unicode.utf8ToUtf16LeAlloc(self.alloc, name_utf8);
    self.alloc.free(self.name);
    self.name = next;
}

/// Return a handled result only for the UIA root object id. Every other
/// `WM_GETOBJECT` request must continue through the existing MSAA/default path.
pub fn wmGetObject(
    self: *UiaTextProvider,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) ?c.LRESULT {
    self.assertUiThread();
    if (self.detached or lparam != c.UiaRootObjectId) return null;
    self.setEventsArmed(true);
    return c.UiaReturnRawElementProvider(self.hwnd, wparam, lparam, &self.simple);
}

/// Record UI-thread input before it is sent to the terminal. Matching leading
/// child output is suppressed from the next polite live notification only;
/// the Text document and its standard events remain unchanged.
pub fn recordInputEcho(self: *UiaTextProvider, input: []const u16) !void {
    self.assertUiThread();
    if (!self.inputEchoEnabled()) return;
    try self.echo_fifo.record(input);
}

/// Whether the native input path should spend any work preparing echo state.
/// Keeping this gate at the provider preserves the no-discovered-client input
/// fast path as well as the output fast path.
pub fn inputEchoEnabled(self: *const UiaTextProvider) bool {
    self.assertUiThread();
    if (!self.eventCollectionEnabled()) return false;
    const advised = self.event_subscriptions.count();
    return if (advised > 0)
        self.event_subscriptions.notification.active()
    else
        self.event_baseline != null;
}

/// Whether native geometry/activity work can produce an observable event.
/// Snapshot generation remains a core concern and advances independently.
pub fn eventCollectionEnabled(self: *const UiaTextProvider) bool {
    self.assertUiThread();
    return !self.detached and self.events_armed;
}

/// Mark the native focus/visibility state before its accessibility batch is
/// flushed. Inactivity suppresses live speech immediately, including when the
/// corresponding snapshot cannot be built. Reactivation alone is not enough
/// to resume speech: a coherent focused and visible event baseline must first
/// publish so output accumulated while inactive cannot be announced on restore.
pub fn setNotificationActivity(
    self: *UiaTextProvider,
    focused: bool,
    visible: bool,
) void {
    self.assertUiThread();
    if (self.detached) return;
    if (!focused or !visible) self.notification_suppressed = true;
}

/// Flush one coalesced batch of accessibility reasons. Snapshot construction,
/// event comparison, and BSTR allocation complete before current cache and
/// event baseline are published together. UIA raises may query re-entrantly
/// and will therefore always observe the newly published snapshot.
pub fn accessibilityChanged(
    self: *UiaTextProvider,
    batch: AccessibilityEvent.Batch,
) c.HRESULT {
    self.assertUiThread();
    if (self.detached) return uia_e_element_not_available;
    if (!self.events_armed) return c.S_FALSE;
    if (self.flushing_events) return uia_e_invalid_operation;

    // A sink may synchronously detach and release Surface ownership while an
    // event is being raised. Keep the COM allocation alive for the full batch.
    _ = providerAddRef(self);
    defer _ = providerRelease(self);
    self.flushing_events = true;
    defer self.flushing_events = false;

    return if (self.event_subscriptions.count() > 0)
        self.accessibilityChangedAdvised(batch)
    else
        self.accessibilityChangedFallback(batch);
}

fn accessibilityChangedFallback(
    self: *UiaTextProvider,
    batch: AccessibilityEvent.Batch,
) c.HRESULT {
    const reasons = batch.reasons;
    const fallback_epoch = self.fallback_epoch;
    const globally_listening = self.event_sink.clients_are_listening(
        self.event_sink.userdata,
    );
    if (self.detached) return uia_e_element_not_available;
    if (!self.fallbackMatches(fallback_epoch)) return c.S_OK;
    if (!globally_listening or self.event_baseline == null) {
        // IRawElementProviderAdviseEvents counts are the exact per-provider
        // subscription contract. The process-global fallback is safe only
        // when an ordinary client query already established the old snapshot;
        // otherwise a first mutation cannot become its own event baseline.
        self.setEventsArmed(false);
        return c.S_FALSE;
    }

    var current: ?*Snapshot.Shared = null;
    const snapshot_hr = self.buildSnapshotAtGeneration(batch.generation, &current);
    if (snapshot_hr < 0) return snapshot_hr;
    defer current.?.release();

    const previous = self.event_baseline orelse return uia_e_invalid_operation;

    var delta = UiaTextEvents.compare(
        self.alloc,
        &previous.value,
        &current.?.value,
        .{ .output = reasons.output },
    ) catch return c.E_OUTOFMEMORY;
    defer delta.deinit();

    const suppression = self.echo_fifo.planSuppression(delta.output);
    const spoken = delta.output[suppression.omit..];
    const announce = !self.notification_suppressed and
        reasons.output and spoken.len > 0 and
        previous.value.geometry.focused and
        previous.value.geometry.visible and
        current.?.value.geometry.focused and
        current.?.value.geometry.visible;

    var display: c.BSTR = null;
    var activity: c.BSTR = null;
    // Allocate before publication so allocation failure remains transactional.
    // The immediate native activity latch is revalidated after the standard
    // callbacks, immediately before live speech is emitted.
    if (announce) {
        display = self.event_sink.alloc_bstr(self.event_sink.userdata, spoken) orelse
            return c.E_OUTOFMEMORY;
        activity = self.event_sink.alloc_bstr(
            self.event_sink.userdata,
            terminal_output_activity,
        ) orelse {
            self.event_sink.free_bstr(self.event_sink.userdata, display);
            return c.E_OUTOFMEMORY;
        };
    }
    defer if (display != null)
        self.event_sink.free_bstr(self.event_sink.userdata, display);
    defer if (activity != null)
        self.event_sink.free_bstr(self.event_sink.userdata, activity);

    if (self.detached) return uia_e_element_not_available;
    if (!self.fallbackMatches(fallback_epoch)) return c.S_OK;

    self.publishEventSnapshot(current.?);
    self.echo_fifo.commitSuppression(suppression);

    if (reasons.text and delta.text_changed) {
        const hr = self.event_sink.raise_automation(
            self.event_sink.userdata,
            &self.simple,
            text_changed_event_id,
        );
        if (hr < 0) log.warn("TextChanged raise failed hr=0x{X}", .{@as(u32, @bitCast(hr))});
        if (!self.fallbackMatches(fallback_epoch)) return c.S_OK;
    }
    if (reasons.selection and delta.selection_changed) {
        const hr = self.event_sink.raise_automation(
            self.event_sink.userdata,
            &self.simple,
            text_selection_changed_event_id,
        );
        if (hr < 0) log.warn("TextSelectionChanged raise failed hr=0x{X}", .{@as(u32, @bitCast(hr))});
        if (!self.fallbackMatches(fallback_epoch)) return c.S_OK;
    }
    if (reasons.visible and delta.visible_changed) {
        const hr = self.event_sink.raise_automation(
            self.event_sink.userdata,
            &self.simple,
            layout_invalidated_event_id,
        );
        if (hr < 0) log.warn("LayoutInvalidated raise failed hr=0x{X}", .{@as(u32, @bitCast(hr))});
        if (!self.fallbackMatches(fallback_epoch)) return c.S_OK;
    }
    // Standard UIA callbacks may synchronously hide or unfocus the Surface.
    if (announce and !self.notification_suppressed) {
        const hr = self.event_sink.raise_notification(
            self.event_sink.userdata,
            &self.simple,
            c.NotificationKind_ActionCompleted,
            c.NotificationProcessing_All,
            display,
            activity,
        );
        if (hr < 0) log.warn("notification raise failed hr=0x{X}", .{@as(u32, @bitCast(hr))});
    }
    return c.S_OK;
}

fn accessibilityChangedAdvised(
    self: *UiaTextProvider,
    batch: AccessibilityEvent.Batch,
) c.HRESULT {
    const reasons = batch.reasons;
    var text_slot = EventSlotCapture.init(&self.event_subscriptions.text);
    defer text_slot.deinit();
    var selection_slot = EventSlotCapture.init(&self.event_subscriptions.selection);
    defer selection_slot.deinit();
    var layout_slot = EventSlotCapture.init(&self.event_subscriptions.layout);
    defer layout_slot.deinit();
    var notification_slot = EventSlotCapture.init(
        &self.event_subscriptions.notification,
    );
    defer notification_slot.deinit();

    if ((self.event_subscriptions.text.active() and text_slot.baseline == null) or
        (self.event_subscriptions.selection.active() and selection_slot.baseline == null) or
        (self.event_subscriptions.layout.active() and layout_slot.baseline == null) or
        (self.event_subscriptions.notification.active() and notification_slot.baseline == null))
    {
        return uia_e_invalid_operation;
    }

    var current: ?*Snapshot.Shared = null;
    const snapshot_hr = self.buildSnapshotAtGeneration(batch.generation, &current);
    if (snapshot_hr < 0) return snapshot_hr;
    defer current.?.release();
    const snapshot = current.?;

    var text_changed = false;
    if (reasons.text) if (text_slot.baseline) |previous| {
        var delta = UiaTextEvents.compare(
            self.alloc,
            &previous.value,
            &snapshot.value,
            .{},
        ) catch return c.E_OUTOFMEMORY;
        defer delta.deinit();
        text_changed = delta.text_changed;
    };

    var selection_changed = false;
    if (reasons.selection) if (selection_slot.baseline) |previous| {
        var delta = UiaTextEvents.compare(
            self.alloc,
            &previous.value,
            &snapshot.value,
            .{},
        ) catch return c.E_OUTOFMEMORY;
        defer delta.deinit();
        selection_changed = delta.selection_changed;
    };

    var layout_changed = false;
    if (reasons.visible) if (layout_slot.baseline) |previous| {
        var delta = UiaTextEvents.compare(
            self.alloc,
            &previous.value,
            &snapshot.value,
            .{},
        ) catch return c.E_OUTOFMEMORY;
        defer delta.deinit();
        layout_changed = delta.visible_changed;
    };

    const notification_relevant =
        (reasons.text or reasons.output or reasons.visible) and
        notification_slot.baseline != null;
    var notification_delta: ?UiaTextEvents.Delta = null;
    defer if (notification_delta) |*delta| delta.deinit();
    var suppression: UiaTextEvents.EchoFifo.Suppression = .{
        .omit = 0,
        .consume = 0,
        .clear = false,
    };
    var announce = false;
    var spoken: []const u16 = &.{};
    if (notification_relevant) {
        const previous = notification_slot.baseline.?;
        notification_delta = UiaTextEvents.compare(
            self.alloc,
            &previous.value,
            &snapshot.value,
            .{ .output = reasons.output },
        ) catch return c.E_OUTOFMEMORY;
        suppression = self.echo_fifo.planSuppression(notification_delta.?.output);
        spoken = notification_delta.?.output[suppression.omit..];
        announce = !self.notification_suppressed and
            reasons.output and spoken.len > 0 and
            previous.value.geometry.focused and
            previous.value.geometry.visible and
            snapshot.value.geometry.focused and
            snapshot.value.geometry.visible;
    }

    var display: c.BSTR = null;
    var activity: c.BSTR = null;
    if (announce) {
        display = self.event_sink.alloc_bstr(self.event_sink.userdata, spoken) orelse
            return c.E_OUTOFMEMORY;
        activity = self.event_sink.alloc_bstr(
            self.event_sink.userdata,
            terminal_output_activity,
        ) orelse {
            self.event_sink.free_bstr(self.event_sink.userdata, display);
            return c.E_OUTOFMEMORY;
        };
    }
    defer if (display != null)
        self.event_sink.free_bstr(self.event_sink.userdata, display);
    defer if (activity != null)
        self.event_sink.free_bstr(self.event_sink.userdata, activity);

    if (self.detached) return uia_e_element_not_available;
    // Exact advice removed during BSTR allocation deliberately abandons this
    // old boundary. It is not a transactional failure for Surface to restore.
    if (!self.events_armed) return c.S_OK;
    self.publishCachedSnapshot(snapshot);
    if (reasons.text and
        self.event_subscriptions.text.matches(text_slot.epoch))
    {
        self.event_subscriptions.text.replaceBaseline(snapshot);
    }
    if (reasons.selection and
        self.event_subscriptions.selection.matches(selection_slot.epoch))
    {
        self.event_subscriptions.selection.replaceBaseline(snapshot);
    }
    if (reasons.visible and
        self.event_subscriptions.layout.matches(layout_slot.epoch))
    {
        self.event_subscriptions.layout.replaceBaseline(snapshot);
    }
    const notification_published = notification_relevant and
        self.event_subscriptions.notification.matches(notification_slot.epoch);
    if (notification_published) {
        self.event_subscriptions.notification.replaceBaseline(snapshot);
        self.updateNotificationSuppression(snapshot);
    }

    if (text_changed and
        self.event_subscriptions.text.matches(text_slot.epoch))
    {
        const hr = self.event_sink.raise_automation(
            self.event_sink.userdata,
            &self.simple,
            text_changed_event_id,
        );
        if (hr < 0) log.warn("TextChanged raise failed hr=0x{X}", .{@as(u32, @bitCast(hr))});
        if (self.detached) return c.S_OK;
    }
    if (selection_changed and
        self.event_subscriptions.selection.matches(selection_slot.epoch))
    {
        const hr = self.event_sink.raise_automation(
            self.event_sink.userdata,
            &self.simple,
            text_selection_changed_event_id,
        );
        if (hr < 0) log.warn("TextSelectionChanged raise failed hr=0x{X}", .{@as(u32, @bitCast(hr))});
        if (self.detached) return c.S_OK;
    }
    if (layout_changed and
        self.event_subscriptions.layout.matches(layout_slot.epoch))
    {
        const hr = self.event_sink.raise_automation(
            self.event_sink.userdata,
            &self.simple,
            layout_invalidated_event_id,
        );
        if (hr < 0) log.warn("LayoutInvalidated raise failed hr=0x{X}", .{@as(u32, @bitCast(hr))});
        if (self.detached) return c.S_OK;
    }

    // Standard callbacks can replace the notification subscription and clear
    // its echo state. Commit only for the exact boundary used to plan it.
    const notification_matches = notification_published and
        self.event_subscriptions.notification.matches(notification_slot.epoch);
    if (notification_matches) self.echo_fifo.commitSuppression(suppression);
    if (announce and notification_matches and !self.notification_suppressed) {
        const hr = self.event_sink.raise_notification(
            self.event_sink.userdata,
            &self.simple,
            c.NotificationKind_ActionCompleted,
            c.NotificationProcessing_All,
            display,
            activity,
        );
        if (hr < 0) log.warn("notification raise failed hr=0x{X}", .{@as(u32, @bitCast(hr))});
    }
    return c.S_OK;
}

fn fallbackMatches(self: *const UiaTextProvider, epoch: u64) bool {
    return !self.detached and self.events_armed and
        self.event_subscriptions.count() == 0 and
        self.fallback_epoch == epoch;
}

fn setEventsArmed(self: *UiaTextProvider, armed: bool) void {
    if (self.events_armed == armed) return;
    self.events_armed = armed;
    self.fallback_epoch +%= 1;
    if (armed) {
        if (self.event_baseline) |previous| {
            self.event_baseline = null;
            previous.release();
        }
        self.primeEventBaselineFromCache();
    } else {
        self.echo_fifo.clear();
        self.notification_suppressed = true;
    }
    if (self.callbacks.set_events_armed) |callback| {
        callback(self.callbacks.userdata, armed);
    }
}

/// Establish the subscription boundary from a coherent current snapshot. UIA
/// calls AdviseEventAdded synchronously while registering a handler, so changes
/// completed before this returns belong to the baseline while later changes
/// are represented by armed core reason batches.
fn primeEventSubscription(
    self: *UiaTextProvider,
    slot: *EventSlot,
    notification: bool,
) c.HRESULT {
    var current: ?*Snapshot.Shared = null;
    const hr = self.buildCurrentSnapshot(&current);
    if (hr < 0) return hr;
    defer current.?.release();
    if (self.detached or !self.events_armed) return uia_e_element_not_available;
    self.publishCachedSnapshot(current.?);
    slot.epoch +%= 1;
    slot.replaceBaseline(current.?);
    if (notification) {
        self.echo_fifo.clear();
        self.updateNotificationSuppression(current.?);
    }
    return c.S_OK;
}

fn primeEventBaselineFromCache(self: *UiaTextProvider) void {
    if (!self.events_armed or self.detached or
        self.event_subscriptions.count() > 0 or self.event_baseline != null) return;
    const cached = self.cached_snapshot orelse return;
    var generation: u64 = 0;
    if (self.callbacks.generation(self.callbacks.userdata, &generation) < 0 or
        cached.value.generation != generation)
    {
        return;
    }
    cached.addRef();
    self.event_baseline = cached;
    self.updateNotificationSuppression(cached);
}

/// Construct or retain a snapshot at the currently observed generation
/// without changing either provider publication slot. Unlike ordinary query
/// acquisition, a twice-raced candidate is rejected because event baselines
/// must only advance to a snapshot known to be current.
fn buildCurrentSnapshot(
    self: *UiaTextProvider,
    output: *?*Snapshot.Shared,
) c.HRESULT {
    output.* = null;
    if (self.detached) return uia_e_element_not_available;

    var attempt: usize = 0;
    while (attempt < 2) : (attempt += 1) {
        var generation: u64 = 0;
        const generation_hr = self.callbacks.generation(
            self.callbacks.userdata,
            &generation,
        );
        if (generation_hr < 0) return generation_hr;
        if (self.cached_snapshot) |cached| {
            if (cached.value.generation == generation) {
                cached.addRef();
                output.* = cached;
                return c.S_OK;
            }
        }

        var candidate: ?*Snapshot.Shared = null;
        const build_hr = self.callbacks.build_snapshot(
            self.callbacks.userdata,
            &candidate,
        );
        if (build_hr == c.S_FALSE and candidate == null) {
            if (attempt + 1 < 2) continue;
            return uia_e_invalid_operation;
        }
        if (build_hr < 0) return build_hr;
        const built = candidate orelse return c.E_UNEXPECTED;

        var current_generation: u64 = 0;
        const current_hr = self.callbacks.generation(
            self.callbacks.userdata,
            &current_generation,
        );
        if (current_hr < 0) {
            built.release();
            return current_hr;
        }
        if (built.value.generation == current_generation) {
            output.* = built;
            return c.S_OK;
        }
        built.release();
    }
    return uia_e_invalid_operation;
}

/// Construct or retain only the snapshot covered by a consumed event batch.
/// A producer that advanced the terminal after consume publishes a newer
/// generation/reason batch; accepting that snapshot here would absorb its
/// semantic change into the older baseline before its own event is delivered.
fn buildSnapshotAtGeneration(
    self: *UiaTextProvider,
    expected_generation: u64,
    output: *?*Snapshot.Shared,
) c.HRESULT {
    output.* = null;
    if (self.detached) return uia_e_element_not_available;

    var attempt: usize = 0;
    while (attempt < 2) : (attempt += 1) {
        var generation: u64 = 0;
        const generation_hr = self.callbacks.generation(
            self.callbacks.userdata,
            &generation,
        );
        if (generation_hr < 0) return generation_hr;
        if (generation != expected_generation) return uia_e_invalid_operation;
        if (self.cached_snapshot) |cached| {
            if (cached.value.generation == expected_generation) {
                cached.addRef();
                output.* = cached;
                return c.S_OK;
            }
        }

        var candidate: ?*Snapshot.Shared = null;
        const build_hr = self.callbacks.build_snapshot(
            self.callbacks.userdata,
            &candidate,
        );
        if (build_hr == c.S_FALSE and candidate == null) {
            if (attempt + 1 < 2) continue;
            return uia_e_invalid_operation;
        }
        if (build_hr < 0) return build_hr;
        const built = candidate orelse return c.E_UNEXPECTED;

        var current_generation: u64 = 0;
        const current_hr = self.callbacks.generation(
            self.callbacks.userdata,
            &current_generation,
        );
        if (current_hr < 0) {
            built.release();
            return current_hr;
        }
        if (built.value.generation != expected_generation or
            current_generation != expected_generation)
        {
            built.release();
            return uia_e_invalid_operation;
        }
        output.* = built;
        return c.S_OK;
    }
    unreachable;
}

fn publishEventSnapshot(
    self: *UiaTextProvider,
    snapshot: *Snapshot.Shared,
) void {
    self.publishCachedSnapshot(snapshot);
    if (self.event_baseline) |current| {
        if (current.value.generation > snapshot.value.generation) return;
        if (current != snapshot) {
            snapshot.addRef();
            self.event_baseline = snapshot;
            current.release();
        }
    } else {
        snapshot.addRef();
        self.event_baseline = snapshot;
    }
    self.updateNotificationSuppression(snapshot);
}

/// Publish query cache state without allowing a reentrant newer snapshot to be
/// overwritten by the outer event batch that triggered the callback.
fn publishCachedSnapshot(
    self: *UiaTextProvider,
    snapshot: *Snapshot.Shared,
) void {
    if (self.cached_snapshot) |current| {
        if (current.value.generation >= snapshot.value.generation) return;
    }
    snapshot.addRef();
    const previous = self.cached_snapshot;
    self.cached_snapshot = snapshot;
    if (previous) |value| value.release();
}

fn updateNotificationSuppression(
    self: *UiaTextProvider,
    snapshot: *const Snapshot.Shared,
) void {
    self.notification_suppressed =
        !snapshot.value.geometry.focused or !snapshot.value.geometry.visible;
}

/// Disconnect Surface ownership before HWND/core teardown. Retained ranges
/// continue to own immutable snapshots, but all live provider actions fail.
pub fn detach(self: *UiaTextProvider) void {
    self.assertUiThread();
    if (self.detached) return;
    self.setEventsArmed(false);
    self.event_subscriptions.clearBaselines();
    self.event_subscriptions = .{};
    self.detached = true;
    const hwnd = self.hwnd;
    self.hwnd = null;
    if (self.cached_snapshot) |snapshot| {
        self.cached_snapshot = null;
        snapshot.release();
    }
    if (self.event_baseline) |snapshot| {
        self.event_baseline = null;
        snapshot.release();
    }
    self.echo_fifo.clear();
    if (hwnd != null) {
        _ = c.UiaReturnRawElementProvider(hwnd, 0, 0, null);
        _ = c.UiaDisconnectProvider(&self.simple);
    }
}

fn destroy(self: *UiaTextProvider) void {
    std.debug.assert(self.ref_count.load(.acquire) == 0);
    // Surface ownership must disconnect while its final provider reference is
    // still alive. Calling UiaDisconnectProvider after the count reaches zero
    // would allow re-entrant COM AddRef/Release against an object being freed.
    std.debug.assert(self.detached);
    self.alloc.free(self.name);
    self.alloc.free(self.automation_id);
    self.echo_fifo.deinit();
    const alloc = self.alloc;
    self.* = undefined;
    alloc.destroy(self);
}

fn assertUiThread(self: *const UiaTextProvider) void {
    std.debug.assert(c.GetCurrentThreadId() == self.ui_thread_id);
}

/// Acquire one caller-owned reference to a coherent immutable snapshot. Cache
/// publication is generation-checked after unlocked construction; a final
/// raced candidate may satisfy the initiating query but is not mislabeled as
/// current or installed in the cache.
fn acquireSnapshot(
    self: *UiaTextProvider,
    output: *?*Snapshot.Shared,
) c.HRESULT {
    self.assertUiThread();
    output.* = null;
    if (self.detached) return uia_e_element_not_available;

    var attempt: usize = 0;
    while (attempt < 2) : (attempt += 1) {
        var generation: u64 = 0;
        const generation_hr = self.callbacks.generation(
            self.callbacks.userdata,
            &generation,
        );
        if (generation_hr < 0) return generation_hr;
        if (self.cached_snapshot) |cached| {
            if (cached.value.generation == generation) {
                if (self.events_armed and
                    self.event_subscriptions.count() == 0 and
                    self.event_baseline == null)
                {
                    cached.addRef();
                    self.event_baseline = cached;
                    self.updateNotificationSuppression(cached);
                }
                cached.addRef();
                output.* = cached;
                return c.S_OK;
            }
        }

        var built: ?*Snapshot.Shared = null;
        const build_hr = self.callbacks.build_snapshot(
            self.callbacks.userdata,
            &built,
        );
        if (build_hr == c.S_FALSE and built == null) {
            if (attempt + 1 < 2) continue;
            return uia_e_invalid_operation;
        }
        if (build_hr < 0) return build_hr;
        const candidate = built orelse return c.E_UNEXPECTED;

        var current_generation: u64 = 0;
        const current_hr = self.callbacks.generation(
            self.callbacks.userdata,
            &current_generation,
        );
        if (current_hr < 0) {
            candidate.release();
            return current_hr;
        }
        if (candidate.value.generation == current_generation) {
            if (self.cached_snapshot) |previous| previous.release();
            self.cached_snapshot = candidate;
            if (self.events_armed and
                self.event_subscriptions.count() == 0 and
                self.event_baseline == null)
            {
                candidate.addRef();
                self.event_baseline = candidate;
                self.updateNotificationSuppression(candidate);
            }
            candidate.addRef();
            output.* = candidate;
            return c.S_OK;
        }

        if (attempt + 1 < 2) {
            candidate.release();
            continue;
        }

        // The copied candidate is internally coherent and can answer this
        // read, but a later query must retry rather than receive it as current.
        output.* = candidate;
        return c.S_OK;
    }
    unreachable;
}

fn rangeCallbacks(self: *UiaTextProvider) UiaTextRange.Callbacks {
    return .{
        .userdata = self,
        .identity = self,
        .add_ref = rangeOwnerAddRef,
        .release = rangeOwnerRelease,
        .get_enclosing = rangeGetEnclosing,
        .geometry = rangeGeometry,
        .select = rangeSelect,
        .scroll_into_view = rangeScrollIntoView,
    };
}

fn rangeGeometry(
    userdata: ?*anyopaque,
    generation: u64,
    output: *Snapshot.Geometry,
) c.HRESULT {
    const self: *UiaTextProvider = @ptrCast(@alignCast(userdata.?));
    if (self.detached) return uia_e_element_not_available;
    var current: u64 = 0;
    const generation_hr = self.callbacks.generation(
        self.callbacks.userdata,
        &current,
    );
    if (generation_hr < 0) return generation_hr;
    if (generation != current) return uia_e_invalid_operation;
    return self.callbacks.geometry(self.callbacks.userdata, output);
}

fn rangeOwnerAddRef(userdata: ?*anyopaque) void {
    _ = providerAddRef(@ptrCast(@alignCast(userdata.?)));
}

fn rangeOwnerRelease(userdata: ?*anyopaque) void {
    _ = providerRelease(@ptrCast(@alignCast(userdata.?)));
}

fn rangeGetEnclosing(
    userdata: ?*anyopaque,
    output: [*c]?*c.IRawElementProviderSimple,
) c.HRESULT {
    const self: *UiaTextProvider = @ptrCast(@alignCast(userdata.?));
    if (output == null) return c.E_POINTER;
    output[0] = null;
    if (self.detached) return uia_e_element_not_available;
    output[0] = &self.simple;
    _ = providerAddRef(self);
    return c.S_OK;
}

fn rangeSelect(
    userdata: ?*anyopaque,
    shared: *Snapshot.Shared,
    range: Snapshot.Range,
    rectangle: bool,
) c.HRESULT {
    const self: *UiaTextProvider = @ptrCast(@alignCast(userdata.?));
    if (self.detached) return uia_e_element_not_available;
    var current: u64 = 0;
    const generation_hr = self.callbacks.generation(self.callbacks.userdata, &current);
    if (generation_hr < 0) return generation_hr;
    const generation = shared.value.generation;
    if (generation != current) return uia_e_invalid_operation;
    return self.callbacks.select(
        self.callbacks.userdata,
        generation,
        shared.value.pointRange(range),
        rectangle,
    );
}

fn rangeScrollIntoView(
    userdata: ?*anyopaque,
    shared: *Snapshot.Shared,
    range: Snapshot.Range,
    degenerate_row: ?u32,
    align_to_top: bool,
) c.HRESULT {
    const self: *UiaTextProvider = @ptrCast(@alignCast(userdata.?));
    if (self.detached) return uia_e_element_not_available;
    var current: u64 = 0;
    const generation_hr = self.callbacks.generation(self.callbacks.userdata, &current);
    if (generation_hr < 0) return generation_hr;
    const generation = shared.value.generation;
    if (generation != current) return uia_e_invalid_operation;
    const rows: Snapshot.RowRange = if (range.start == range.end and
        degenerate_row != null)
        .{ .first = degenerate_row.?, .last = degenerate_row.? }
    else
        shared.value.rowRange(range) orelse return uia_e_invalid_operation;
    return self.callbacks.scroll_into_view(
        self.callbacks.userdata,
        generation,
        rows,
        align_to_top,
    );
}

fn simpleQueryInterface(
    this: [*c]c.IRawElementProviderSimple,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    return queryInterface(fromSimple(this), riid, output);
}

fn simpleAddRef(this: [*c]c.IRawElementProviderSimple) callconv(.c) c.ULONG {
    return providerAddRef(fromSimple(this));
}

fn simpleRelease(this: [*c]c.IRawElementProviderSimple) callconv(.c) c.ULONG {
    return providerRelease(fromSimple(this));
}

fn textQueryInterface(
    this: [*c]c.ITextProvider2,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    return queryInterface(fromText(this), riid, output);
}

fn textAddRef(this: [*c]c.ITextProvider2) callconv(.c) c.ULONG {
    return providerAddRef(fromText(this));
}

fn textRelease(this: [*c]c.ITextProvider2) callconv(.c) c.ULONG {
    return providerRelease(fromText(this));
}

fn adviseQueryInterface(
    this: [*c]c.IRawElementProviderAdviseEvents,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    return queryInterface(fromAdviseEvents(this), riid, output);
}

fn adviseAddRef(this: [*c]c.IRawElementProviderAdviseEvents) callconv(.c) c.ULONG {
    return providerAddRef(fromAdviseEvents(this));
}

fn adviseRelease(this: [*c]c.IRawElementProviderAdviseEvents) callconv(.c) c.ULONG {
    return providerRelease(fromAdviseEvents(this));
}

fn adviseEventAdded(
    this: [*c]c.IRawElementProviderAdviseEvents,
    event_id: c.EVENTID,
    _: [*c]c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    const self = fromAdviseEvents(this);
    self.assertUiThread();
    if (self.detached) return uia_e_element_not_available;
    const slot = self.event_subscriptions.slot(event_id) orelse return c.S_OK;
    if (slot.count == std.math.maxInt(u32)) return c.E_UNEXPECTED;

    if (!slot.active()) {
        const first_exact_subscription = self.event_subscriptions.count() == 0;
        if (!self.events_armed) self.setEventsArmed(true);
        const notification = event_id == notification_event_id;
        const hr = self.primeEventSubscription(slot, notification);
        if (hr < 0) {
            if (first_exact_subscription) self.setEventsArmed(false);
            return hr;
        }
        slot.count = 1;
        self.fallback_epoch +%= 1;
        if (first_exact_subscription and !notification) self.echo_fifo.clear();
        return c.S_OK;
    }
    slot.count += 1;
    return c.S_OK;
}

fn adviseEventRemoved(
    this: [*c]c.IRawElementProviderAdviseEvents,
    event_id: c.EVENTID,
    _: [*c]c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    const self = fromAdviseEvents(this);
    self.assertUiThread();
    if (self.detached) return uia_e_element_not_available;
    const slot = self.event_subscriptions.slot(event_id) orelse return c.S_OK;
    if (!slot.active()) return c.S_OK;
    slot.count -= 1;
    if (slot.count > 0) return c.S_OK;

    slot.epoch +%= 1;
    slot.clearBaseline();
    self.fallback_epoch +%= 1;
    if (event_id == notification_event_id) {
        self.echo_fifo.clear();
        self.notification_suppressed = true;
    }
    if (self.event_subscriptions.count() == 0) self.setEventsArmed(false);
    return c.S_OK;
}

fn queryInterface(
    self: *UiaTextProvider,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) c.HRESULT {
    if (riid == null or output == null) return c.E_POINTER;
    output[0] = null;
    if (guidEqual(riid, &iid_unknown) or
        guidEqual(riid, &iid_raw_element_provider_simple))
    {
        output[0] = &self.simple;
    } else if (guidEqual(riid, &iid_text_provider) or
        guidEqual(riid, &iid_text_provider_2))
    {
        output[0] = &self.text_2;
    } else if (guidEqual(riid, &iid_raw_element_provider_advise_events)) {
        output[0] = &self.advise_events;
    } else {
        return c.E_NOINTERFACE;
    }
    _ = providerAddRef(self);
    return c.S_OK;
}

fn providerAddRef(self: *UiaTextProvider) c.ULONG {
    return self.ref_count.fetchAdd(1, .monotonic) + 1;
}

fn providerRelease(self: *UiaTextProvider) c.ULONG {
    const previous = self.ref_count.fetchSub(1, .release);
    std.debug.assert(previous > 0);
    if (previous != 1) return previous - 1;
    _ = self.ref_count.load(.acquire);
    self.destroy();
    return 0;
}

fn simpleGetProviderOptions(
    _: [*c]c.IRawElementProviderSimple,
    output: [*c]c.ProviderOptions,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = c.ProviderOptions_ServerSideProvider |
        c.ProviderOptions_UseComThreading;
    return c.S_OK;
}

fn simpleGetPatternProvider(
    this: [*c]c.IRawElementProviderSimple,
    pattern_id: c.PATTERNID,
    output: [*c]?*c.IUnknown,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromSimple(this);
    if (self.detached) return uia_e_element_not_available;
    if (pattern_id != text_pattern_id and pattern_id != text_pattern_2_id)
        return c.S_OK;
    output[0] = @ptrCast(&self.text_2);
    _ = providerAddRef(self);
    return c.S_OK;
}

fn simpleGetPropertyValue(
    this: [*c]c.IRawElementProviderSimple,
    property_id: c.PROPERTYID,
    output: [*c]c.VARIANT,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = std.mem.zeroes(c.VARIANT);
    const self = fromSimple(this);
    if (self.detached) return uia_e_element_not_available;

    var state: State = .{};
    const state_hr = self.callbacks.state(self.callbacks.userdata, &state);
    if (state_hr < 0) return state_hr;
    switch (property_id) {
        control_type_property_id => setI4(output, document_control_type_id),
        name_property_id => return setBstr(output, self.name),
        has_keyboard_focus_property_id => setBool(output, state.focused),
        is_keyboard_focusable_property_id => setBool(output, state.focusable),
        is_enabled_property_id => setBool(output, state.enabled),
        automation_id_property_id => return setBstr(output, self.automation_id),
        class_name_property_id => return setBstr(output, class_name),
        is_control_element_property_id,
        is_content_element_property_id,
        => setBool(output, true),
        native_window_handle_property_id => setI4(
            output,
            @bitCast(@as(u32, @truncate(@intFromPtr(self.hwnd)))),
        ),
        is_offscreen_property_id => setBool(output, state.offscreen),
        provider_description_property_id => return setBstr(output, provider_description),
        live_setting_property_id => setI4(output, @intCast(c.Polite)),
        else => {},
    }
    return c.S_OK;
}

fn simpleGetHostRawElementProvider(
    this: [*c]c.IRawElementProviderSimple,
    output: [*c]?*c.IRawElementProviderSimple,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromSimple(this);
    if (self.detached) return uia_e_element_not_available;
    return c.UiaHostProviderFromHwnd(self.hwnd, output);
}

fn textGetSelection(
    this: [*c]c.ITextProvider2,
    output: [*c]?*c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromText(this);
    var shared: ?*Snapshot.Shared = null;
    const snapshot_hr = self.acquireSnapshot(&shared);
    if (snapshot_hr < 0) return snapshot_hr;
    defer shared.?.release();
    const snapshot = &shared.?.value;
    const selection = snapshot.selection;
    const range = if (selection) |value|
        value.range
    else if (snapshot.caret) |caret|
        Snapshot.Range{ .start = caret, .end = caret }
    else
        Snapshot.Range{ .start = @intCast(snapshot.text.len), .end = @intCast(snapshot.text.len) };
    return self.createRangeArray(
        shared.?,
        range,
        if (selection) |value| value.rectangle else false,
        if (selection == null) snapshot.caret_row else null,
        output,
    );
}

fn textGetVisibleRanges(
    this: [*c]c.ITextProvider2,
    output: [*c]?*c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromText(this);
    var shared: ?*Snapshot.Shared = null;
    const snapshot_hr = self.acquireSnapshot(&shared);
    if (snapshot_hr < 0) return snapshot_hr;
    defer shared.?.release();
    const snapshot = &shared.?.value;
    if (!snapshot.geometry.visible or snapshot.visible_range == null)
        return emptyRangeArray(output);
    return self.createRangeArray(shared.?, snapshot.visible_range.?, false, null, output);
}

fn textRangeFromChild(
    _: [*c]c.ITextProvider2,
    _: [*c]c.IRawElementProviderSimple,
    output: [*c]?*c.ITextRangeProvider,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    return c.E_INVALIDARG;
}

fn textRangeFromPoint(
    this: [*c]c.ITextProvider2,
    point: c.UiaPoint,
    output: [*c]?*c.ITextRangeProvider,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromText(this);
    var shared: ?*Snapshot.Shared = null;
    const snapshot_hr = self.acquireSnapshot(&shared);
    if (snapshot_hr < 0) return snapshot_hr;
    defer shared.?.release();
    const snapshot = &shared.?.value;
    const mapped = offsetFromScreenPoint(snapshot, point);
    return self.createRange(
        shared.?,
        .{ .start = mapped.offset, .end = mapped.offset },
        false,
        mapped.row,
        output,
    );
}

fn textGetDocumentRange(
    this: [*c]c.ITextProvider2,
    output: [*c]?*c.ITextRangeProvider,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromText(this);
    var shared: ?*Snapshot.Shared = null;
    const snapshot_hr = self.acquireSnapshot(&shared);
    if (snapshot_hr < 0) return snapshot_hr;
    defer shared.?.release();
    return self.createRange(shared.?, shared.?.value.documentRange(), false, null, output);
}

fn textGetSupportedTextSelection(
    _: [*c]c.ITextProvider2,
    output: [*c]c.SupportedTextSelection,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = c.SupportedTextSelection_Single;
    return c.S_OK;
}

fn textRangeFromAnnotation(
    _: [*c]c.ITextProvider2,
    _: [*c]c.IRawElementProviderSimple,
    output: [*c]?*c.ITextRangeProvider,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    return c.S_OK;
}

fn textGetCaretRange(
    this: [*c]c.ITextProvider2,
    active: [*c]c.BOOL,
    output: [*c]?*c.ITextRangeProvider,
) callconv(.c) c.HRESULT {
    if (active == null or output == null) return c.E_POINTER;
    active[0] = c.FALSE;
    output[0] = null;
    const self = fromText(this);
    var shared: ?*Snapshot.Shared = null;
    const snapshot_hr = self.acquireSnapshot(&shared);
    if (snapshot_hr < 0) return snapshot_hr;
    defer shared.?.release();
    var state: State = .{};
    const state_hr = self.callbacks.state(self.callbacks.userdata, &state);
    if (state_hr < 0) return state_hr;
    const snapshot = &shared.?.value;
    const snapshot_caret = snapshot.caret;
    const caret = snapshot_caret orelse @as(u32, @intCast(snapshot.text.len));
    active[0] = if (state.focused and !state.offscreen and snapshot_caret != null)
        c.TRUE
    else
        c.FALSE;
    return self.createRange(
        shared.?,
        .{ .start = caret, .end = caret },
        false,
        snapshot.caret_row,
        output,
    );
}

fn createRange(
    self: *UiaTextProvider,
    shared: *Snapshot.Shared,
    range: Snapshot.Range,
    rectangle: bool,
    degenerate_row: ?u32,
    output: [*c]?*c.ITextRangeProvider,
) c.HRESULT {
    const result = UiaTextRange.createAtRow(
        self.alloc,
        shared,
        range,
        rectangle,
        degenerate_row,
        self.rangeCallbacks(),
    ) catch |err| return errorHresult(err);
    output[0] = result.textRange();
    return c.S_OK;
}

fn createRangeArray(
    self: *UiaTextProvider,
    shared: *Snapshot.Shared,
    range: Snapshot.Range,
    rectangle: bool,
    degenerate_row: ?u32,
    output: [*c]?*c.SAFEARRAY,
) c.HRESULT {
    var text_range: ?*c.ITextRangeProvider = null;
    const range_hr = self.createRange(
        shared,
        range,
        rectangle,
        degenerate_row,
        &text_range,
    );
    if (range_hr < 0) return range_hr;
    defer _ = call(text_range.?, "Release", .{});
    const array = c.SafeArrayCreateVector(c.VT_UNKNOWN, 0, 1) orelse
        return c.E_OUTOFMEMORY;
    errdefer _ = c.SafeArrayDestroy(array);
    var index: c.LONG = 0;
    const put_hr = c.SafeArrayPutElement(array, &index, text_range.?);
    if (put_hr < 0) return put_hr;
    output[0] = array;
    return c.S_OK;
}

fn emptyRangeArray(output: [*c]?*c.SAFEARRAY) c.HRESULT {
    output[0] = c.SafeArrayCreateVector(c.VT_UNKNOWN, 0, 0) orelse
        return c.E_OUTOFMEMORY;
    return c.S_OK;
}

const PointOffset = struct {
    offset: u32,
    row: ?u32,
};

fn offsetFromScreenPoint(snapshot: *const Snapshot, point: c.UiaPoint) PointOffset {
    const document_end: u32 = @intCast(snapshot.text.len);
    const visible = snapshot.visible_rows orelse return .{
        .offset = document_end,
        .row = null,
    };
    if (snapshot.rows.len == 0 or
        snapshot.geometry.cell_width <= 0 or
        snapshot.geometry.cell_height <= 0 or
        !std.math.isFinite(point.x) or
        !std.math.isFinite(point.y))
    {
        return .{ .offset = document_end, .row = null };
    }

    const geometry = snapshot.geometry;
    const relative_y = point.y - @as(f64, @floatFromInt(geometry.screen_y)) - geometry.padding_y;
    const row_float = @floor(relative_y / geometry.cell_height);
    const max_row_offset: u32 = visible.last - visible.first;
    const row_offset: u32 = if (row_float <= 0)
        0
    else if (row_float >= @as(f64, @floatFromInt(max_row_offset)))
        max_row_offset
    else
        @intFromFloat(row_float);
    const row_index = visible.first + row_offset;
    const columns = snapshot.rows[row_index].columns;

    const relative_x = point.x - @as(f64, @floatFromInt(geometry.screen_x)) - geometry.padding_x;
    const cell_float = relative_x / geometry.cell_width;
    const column_floor = @floor(cell_float);
    const column: u32 = if (column_floor <= 0)
        0
    else if (column_floor >= @as(f64, @floatFromInt(columns - 1)))
        columns - 1
    else
        @intFromFloat(column_floor);
    const affinity: Snapshot.Affinity = if (cell_float >= @as(f64, @floatFromInt(column)) + 0.5)
        .trailing
    else
        .leading;
    return .{
        .offset = snapshot.offsetForPoint(
            .{ .row = row_index, .column = column },
            affinity,
        ) orelse document_end,
        .row = row_index,
    };
}

fn errorHresult(err: anyerror) c.HRESULT {
    return switch (err) {
        error.OutOfMemory => c.E_OUTOFMEMORY,
        error.InvalidArgument,
        error.InvalidRange,
        error.DifferentSnapshot,
        => c.E_INVALIDARG,
        else => c.E_UNEXPECTED,
    };
}

fn setBool(output: [*c]c.VARIANT, value: bool) void {
    output[0].unnamed_0.unnamed_0.vt = c.VT_BOOL;
    output[0].unnamed_0.unnamed_0.unnamed_0.boolVal = if (value)
        c.VARIANT_TRUE
    else
        c.VARIANT_FALSE;
}

fn setI4(output: [*c]c.VARIANT, value: c.LONG) void {
    output[0].unnamed_0.unnamed_0.vt = c.VT_I4;
    output[0].unnamed_0.unnamed_0.unnamed_0.lVal = value;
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

fn productionClientsAreListening(_: ?*anyopaque) bool {
    return c.UiaClientsAreListening() != 0;
}

fn productionRaiseAutomation(
    _: ?*anyopaque,
    provider: *c.IRawElementProviderSimple,
    event_id: c.EVENTID,
) c.HRESULT {
    return c.UiaRaiseAutomationEvent(provider, event_id);
}

fn productionRaiseNotification(
    _: ?*anyopaque,
    provider: *c.IRawElementProviderSimple,
    kind: c.NotificationKind,
    processing: c.NotificationProcessing,
    display: c.BSTR,
    activity: c.BSTR,
) c.HRESULT {
    return c.UiaRaiseNotificationEvent(
        provider,
        kind,
        processing,
        display,
        activity,
    );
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

fn fromSimple(this: [*c]c.IRawElementProviderSimple) *UiaTextProvider {
    return @fieldParentPtr("simple", @as(*c.IRawElementProviderSimple, @ptrCast(this)));
}

fn fromText(this: [*c]c.ITextProvider2) *UiaTextProvider {
    return @fieldParentPtr("text_2", @as(*c.ITextProvider2, @ptrCast(this)));
}

fn fromAdviseEvents(this: [*c]c.IRawElementProviderAdviseEvents) *UiaTextProvider {
    return @fieldParentPtr(
        "advise_events",
        @as(*c.IRawElementProviderAdviseEvents, @ptrCast(this)),
    );
}

fn guidEqual(a: [*c]const c.GUID, b: *const c.GUID) bool {
    return std.mem.eql(u8, std.mem.asBytes(&a[0]), std.mem.asBytes(b));
}

const simple_vtable: c.IRawElementProviderSimpleVtbl = .{
    .QueryInterface = simpleQueryInterface,
    .AddRef = simpleAddRef,
    .Release = simpleRelease,
    .get_ProviderOptions = simpleGetProviderOptions,
    .GetPatternProvider = simpleGetPatternProvider,
    .GetPropertyValue = simpleGetPropertyValue,
    .get_HostRawElementProvider = simpleGetHostRawElementProvider,
};

const text_vtable: c.ITextProvider2Vtbl = .{
    .QueryInterface = textQueryInterface,
    .AddRef = textAddRef,
    .Release = textRelease,
    .GetSelection = textGetSelection,
    .GetVisibleRanges = textGetVisibleRanges,
    .RangeFromChild = textRangeFromChild,
    .RangeFromPoint = textRangeFromPoint,
    .get_DocumentRange = textGetDocumentRange,
    .get_SupportedTextSelection = textGetSupportedTextSelection,
    .RangeFromAnnotation = textRangeFromAnnotation,
    .GetCaretRange = textGetCaretRange,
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

const TestOwner = struct {
    alloc: Allocator,
    generation_value: u64 = 1,
    build_count: usize = 0,
    race_once: bool = false,
    retry_once: bool = false,
    state_value: State = .{ .focused = true },
    geometry_visible: bool = true,
    geometry_x: i32 = 100,
    caret_present: bool = true,
    selected: ?Snapshot.PointRange = null,
    scrolled: ?Snapshot.RowRange = null,
    events_armed: bool = false,
    arm_count: usize = 0,

    fn generation(userdata: ?*anyopaque, output: *u64) c.HRESULT {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        output.* = self.generation_value;
        return c.S_OK;
    }

    fn buildSnapshot(
        userdata: ?*anyopaque,
        output: *?*Snapshot.Shared,
    ) c.HRESULT {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        if (self.retry_once) {
            self.retry_once = false;
            output.* = null;
            return c.S_FALSE;
        }
        output.* = Snapshot.Shared.create(self.alloc, .{
            .generation = self.generation_value,
            .utf8 = "hello",
            .rows = &.{.{ .columns = 8 }},
            .cells = &.{
                .{ .text_start = 0, .text_len = 1, .row = 0, .column = 0 },
                .{ .text_start = 1, .text_len = 1, .row = 0, .column = 1 },
                .{ .text_start = 2, .text_len = 1, .row = 0, .column = 2 },
                .{ .text_start = 3, .text_len = 1, .row = 0, .column = 3 },
                .{ .text_start = 4, .text_len = 1, .row = 0, .column = 4 },
            },
            .viewport = .{ .first = 0, .last = 0 },
            .selection = .{
                .start = .{ .row = 0, .column = 0 },
                .end = .{ .row = 0, .column = 1 },
            },
            .caret = if (self.caret_present) .{ .row = 0, .column = 2 } else null,
            .geometry = .{
                .screen_x = self.geometry_x,
                .screen_y = 200,
                .client_width = 80,
                .client_height = 20,
                .cell_width = 10,
                .cell_height = 20,
                .visible = self.geometry_visible,
                .focused = true,
            },
        }) catch return c.E_OUTOFMEMORY;
        self.build_count += 1;
        if (self.race_once) {
            self.race_once = false;
            self.generation_value += 1;
        }
        return c.S_OK;
    }

    fn state(userdata: ?*anyopaque, output: *State) c.HRESULT {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        output.* = self.state_value;
        return c.S_OK;
    }

    fn geometry(userdata: ?*anyopaque, output: *Snapshot.Geometry) c.HRESULT {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        output.* = .{
            .screen_x = self.geometry_x,
            .screen_y = 200,
            .client_width = 80,
            .client_height = 20,
            .cell_width = 10,
            .cell_height = 20,
            .visible = self.geometry_visible,
            .focused = self.state_value.focused,
        };
        return c.S_OK;
    }

    fn select(
        userdata: ?*anyopaque,
        _: u64,
        range: ?Snapshot.PointRange,
        _: bool,
    ) c.HRESULT {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        self.selected = range;
        return c.S_OK;
    }

    fn scroll(
        userdata: ?*anyopaque,
        _: u64,
        range: Snapshot.RowRange,
        _: bool,
    ) c.HRESULT {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        self.scrolled = range;
        return c.S_OK;
    }

    fn setEventsArmed(userdata: ?*anyopaque, armed: bool) void {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        self.events_armed = armed;
        self.arm_count += 1;
    }

    fn callbacks(self: *TestOwner) Callbacks {
        return .{
            .userdata = self,
            .generation = TestOwner.generation,
            .build_snapshot = TestOwner.buildSnapshot,
            .state = TestOwner.state,
            .geometry = TestOwner.geometry,
            .select = TestOwner.select,
            .scroll_into_view = TestOwner.scroll,
            .set_events_armed = TestOwner.setEventsArmed,
        };
    }
};

const EventTestOwner = struct {
    alloc: Allocator,
    generation_value: u64 = 1,
    utf8: []const u8 = "old",
    caret_column: ?u32 = 0,
    selection_end: ?u32 = null,
    visible: bool = true,
    focused: bool = true,
    screen_x: i32 = 10,
    build_count: usize = 0,
    fail_build: bool = false,
    race_builds: usize = 0,
    events_armed: bool = false,
    arm_count: usize = 0,

    fn batch(self: *const EventTestOwner, reasons: AccessibilityEvent.Reasons) AccessibilityEvent.Batch {
        return .{ .reasons = reasons, .generation = self.generation_value };
    }

    fn generation(userdata: ?*anyopaque, output: *u64) c.HRESULT {
        const self: *EventTestOwner = @ptrCast(@alignCast(userdata.?));
        output.* = self.generation_value;
        return c.S_OK;
    }

    fn buildSnapshot(
        userdata: ?*anyopaque,
        output: *?*Snapshot.Shared,
    ) c.HRESULT {
        const self: *EventTestOwner = @ptrCast(@alignCast(userdata.?));
        output.* = null;
        if (self.fail_build) return c.E_OUTOFMEMORY;
        if (self.utf8.len > 128) return c.E_INVALIDARG;
        var cells: [128]Snapshot.SourceCell = undefined;
        for (self.utf8, 0..) |_, index| {
            cells[index] = .{
                .text_start = @intCast(index),
                .text_len = 1,
                .row = 0,
                .column = @intCast(index),
            };
        }
        const selection: ?Snapshot.SourceSelection = if (self.selection_end) |end|
            .{
                .start = .{ .row = 0, .column = 0 },
                .end = .{ .row = 0, .column = end },
            }
        else
            null;
        const caret: ?Snapshot.SourceCaret = if (self.caret_column) |column|
            .{ .row = 0, .column = column }
        else
            null;
        output.* = Snapshot.Shared.create(self.alloc, .{
            .generation = self.generation_value,
            .utf8 = self.utf8,
            .rows = &.{.{ .columns = 128 }},
            .cells = cells[0..self.utf8.len],
            .viewport = .{ .first = 0, .last = 0 },
            .selection = selection,
            .caret = caret,
            .geometry = .{
                .screen_x = self.screen_x,
                .client_width = 1280,
                .client_height = 20,
                .cell_width = 10,
                .cell_height = 20,
                .visible = self.visible,
                .focused = self.focused,
            },
        }) catch return c.E_OUTOFMEMORY;
        self.build_count += 1;
        if (self.race_builds > 0) {
            self.race_builds -= 1;
            self.generation_value += 1;
        }
        return c.S_OK;
    }

    fn state(userdata: ?*anyopaque, output: *State) c.HRESULT {
        const self: *EventTestOwner = @ptrCast(@alignCast(userdata.?));
        output.* = .{
            .focused = self.focused,
            .offscreen = !self.visible,
        };
        return c.S_OK;
    }

    fn geometry(userdata: ?*anyopaque, output: *Snapshot.Geometry) c.HRESULT {
        const self: *EventTestOwner = @ptrCast(@alignCast(userdata.?));
        output.* = .{
            .screen_x = self.screen_x,
            .client_width = 1280,
            .client_height = 20,
            .cell_width = 10,
            .cell_height = 20,
            .visible = self.visible,
            .focused = self.focused,
        };
        return c.S_OK;
    }

    fn select(_: ?*anyopaque, _: u64, _: ?Snapshot.PointRange, _: bool) c.HRESULT {
        return c.S_OK;
    }

    fn scroll(_: ?*anyopaque, _: u64, _: Snapshot.RowRange, _: bool) c.HRESULT {
        return c.S_OK;
    }

    fn setEventsArmed(userdata: ?*anyopaque, armed: bool) void {
        const self: *EventTestOwner = @ptrCast(@alignCast(userdata.?));
        self.events_armed = armed;
        self.arm_count += 1;
    }

    fn callbacks(self: *EventTestOwner) Callbacks {
        return .{
            .userdata = self,
            .generation = EventTestOwner.generation,
            .build_snapshot = EventTestOwner.buildSnapshot,
            .state = EventTestOwner.state,
            .geometry = EventTestOwner.geometry,
            .select = EventTestOwner.select,
            .scroll_into_view = EventTestOwner.scroll,
            .set_events_armed = EventTestOwner.setEventsArmed,
        };
    }
};

const FakeEventSink = struct {
    listening: bool = true,
    listener_calls: usize = 0,
    bstr_allocations: usize = 0,
    bstr_frees: usize = 0,
    fail_bstr_at: ?usize = null,
    calls: [16]c.EVENTID = undefined,
    call_count: usize = 0,
    notification_count: usize = 0,
    notification_kind: c.NotificationKind = c.NotificationKind_ActionCompleted,
    notification_processing: c.NotificationProcessing = c.NotificationProcessing_All,
    display: [128]u16 = undefined,
    display_len: usize = 0,
    activity_matches: bool = false,
    provider: ?*UiaTextProvider = null,
    query_on_raise: bool = false,
    queried_text: [128]u16 = undefined,
    queried_text_len: usize = 0,
    reenter_flush: bool = false,
    reentrant_hr: c.HRESULT = c.S_OK,
    detach_on_raise: bool = false,
    detach_on_listen: bool = false,
    release_surface_ref: bool = false,
    fail_raises: bool = false,
    deactivate_notification_on_automation: bool = false,
    churn_subscription_on_automation: bool = false,
    churn_subscription_event_id: c.EVENTID = text_changed_event_id,
    subscription_churn_succeeded: bool = false,
    churn_subscription_on_bstr: bool = false,
    readd_subscription_on_bstr: bool = true,
    churn_owner: ?*EventTestOwner = null,
    churn_utf8: []const u8 = "",
    replacement_echo: []const u16 = &.{},
    prepublication_churn_succeeded: bool = false,

    fn eventSink(self: *FakeEventSink) EventSink {
        return .{
            .userdata = self,
            .clients_are_listening = FakeEventSink.clientsAreListening,
            .raise_automation = FakeEventSink.raiseAutomation,
            .raise_notification = FakeEventSink.raiseNotification,
            .alloc_bstr = FakeEventSink.allocBstr,
            .free_bstr = FakeEventSink.freeBstr,
        };
    }

    fn clientsAreListening(userdata: ?*anyopaque) bool {
        const self: *FakeEventSink = @ptrCast(@alignCast(userdata.?));
        self.listener_calls += 1;
        if (self.detach_on_listen) {
            self.detach_on_listen = false;
            const provider = self.provider.?;
            provider.detach();
            if (self.release_surface_ref) {
                self.release_surface_ref = false;
                provider.release();
            }
        }
        return self.listening;
    }

    fn raiseAutomation(
        userdata: ?*anyopaque,
        provider: *c.IRawElementProviderSimple,
        event_id: c.EVENTID,
    ) c.HRESULT {
        const self: *FakeEventSink = @ptrCast(@alignCast(userdata.?));
        self.calls[self.call_count] = event_id;
        self.call_count += 1;
        const owner = fromSimple(provider);
        _ = providerAddRef(owner);
        defer _ = providerRelease(owner);
        if (self.deactivate_notification_on_automation) {
            self.deactivate_notification_on_automation = false;
            owner.setNotificationActivity(false, false);
        }
        if (self.churn_subscription_on_automation) {
            self.churn_subscription_on_automation = false;
            const removed = call(owner.adviseEventsProvider(), "AdviseEventRemoved", .{
                self.churn_subscription_event_id,
                null,
            });
            const added = call(owner.adviseEventsProvider(), "AdviseEventAdded", .{
                self.churn_subscription_event_id,
                null,
            });
            const echo_recorded = echo: {
                if (self.replacement_echo.len == 0) break :echo true;
                if (added != c.S_OK) break :echo false;
                owner.recordInputEcho(self.replacement_echo) catch break :echo false;
                break :echo true;
            };
            self.subscription_churn_succeeded =
                removed == c.S_OK and added == c.S_OK and echo_recorded;
        }
        self.onRaise(owner);
        return if (self.fail_raises) c.E_FAIL else c.S_OK;
    }

    fn raiseNotification(
        userdata: ?*anyopaque,
        provider: *c.IRawElementProviderSimple,
        kind: c.NotificationKind,
        processing: c.NotificationProcessing,
        display: c.BSTR,
        activity: c.BSTR,
    ) c.HRESULT {
        const self: *FakeEventSink = @ptrCast(@alignCast(userdata.?));
        self.notification_count += 1;
        self.notification_kind = kind;
        self.notification_processing = processing;
        const display_units = display[0..c.SysStringLen(display)];
        self.display_len = @min(display_units.len, self.display.len);
        @memcpy(self.display[0..self.display_len], display_units[0..self.display_len]);
        self.activity_matches = std.mem.eql(
            u16,
            activity[0..c.SysStringLen(activity)],
            terminal_output_activity,
        );
        const owner = fromSimple(provider);
        _ = providerAddRef(owner);
        defer _ = providerRelease(owner);
        self.onRaise(owner);
        return if (self.fail_raises) c.E_FAIL else c.S_OK;
    }

    fn onRaise(self: *FakeEventSink, provider: *UiaTextProvider) void {
        if (self.query_on_raise and self.queried_text_len == 0) {
            var range: ?*c.ITextRangeProvider = null;
            if (call(provider.textProvider2(), "get_DocumentRange", .{&range}) == c.S_OK) {
                defer _ = call(range.?, "Release", .{});
                var value: c.BSTR = null;
                if (call(range.?, "GetText", .{ -1, &value }) == c.S_OK) {
                    defer c.SysFreeString(value);
                    const units = value[0..c.SysStringLen(value)];
                    self.queried_text_len = @min(units.len, self.queried_text.len);
                    @memcpy(self.queried_text[0..self.queried_text_len], units[0..self.queried_text_len]);
                }
            }
        }
        if (self.reenter_flush) {
            self.reenter_flush = false;
            self.reentrant_hr = provider.accessibilityChanged(.{
                .reasons = .{ .text = true },
                .generation = 0,
            });
        }
        if (self.detach_on_raise) {
            self.detach_on_raise = false;
            provider.detach();
            if (self.release_surface_ref) {
                self.release_surface_ref = false;
                provider.release();
            }
        }
    }

    fn allocBstr(userdata: ?*anyopaque, value: []const u16) ?c.BSTR {
        const self: *FakeEventSink = @ptrCast(@alignCast(userdata.?));
        if (self.churn_subscription_on_bstr) {
            self.churn_subscription_on_bstr = false;
            const provider = self.provider.?;
            const removed = call(provider.adviseEventsProvider(), "AdviseEventRemoved", .{
                self.churn_subscription_event_id,
                null,
            });
            const owner = self.churn_owner.?;
            owner.generation_value += 1;
            owner.utf8 = self.churn_utf8;
            if (self.readd_subscription_on_bstr) {
                const added = call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
                    self.churn_subscription_event_id,
                    null,
                });
                const echo_recorded = echo: {
                    provider.recordInputEcho(self.replacement_echo) catch break :echo false;
                    break :echo true;
                };
                self.prepublication_churn_succeeded =
                    removed == c.S_OK and added == c.S_OK and echo_recorded;
            } else {
                self.prepublication_churn_succeeded = removed == c.S_OK;
            }
        }
        const index = self.bstr_allocations;
        self.bstr_allocations += 1;
        if (self.fail_bstr_at == index) return null;
        return c.SysAllocStringLen(
            if (value.len == 0) null else value.ptr,
            @intCast(value.len),
        );
    }

    fn freeBstr(userdata: ?*anyopaque, value: c.BSTR) void {
        const self: *FakeEventSink = @ptrCast(@alignCast(userdata.?));
        self.bstr_frees += 1;
        c.SysFreeString(value);
    }
};

/// Shared callback state for the native UI Automation subscription regression.
/// UIAutomationCore may deliver client callbacks on a COM worker or marshal
/// them back through the test STA, so every payload write is synchronized and
/// the completion counters use release/acquire ordering.
const NativeEventRecord = struct {
    mutex: std.Thread.Mutex = .{},
    standard_ids: [8]c.EVENTID = undefined,
    standard_count: std.atomic.Value(u32) = .init(0),
    notification_count: std.atomic.Value(u32) = .init(0),
    overflowed: std.atomic.Value(bool) = .init(false),
    notification_kind: c.NotificationKind = c.NotificationKind_ActionCompleted,
    notification_processing: c.NotificationProcessing = c.NotificationProcessing_All,
    display: [128]u16 = undefined,
    display_len: usize = 0,
    activity: [128]u16 = undefined,
    activity_len: usize = 0,

    fn recordStandard(self: *NativeEventRecord, event_id: c.EVENTID) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const index = self.standard_count.load(.monotonic);
        if (index >= self.standard_ids.len) {
            self.overflowed.store(true, .release);
            return;
        }
        self.standard_ids[index] = event_id;
        self.standard_count.store(index + 1, .release);
    }

    fn recordNotification(
        self: *NativeEventRecord,
        kind: c.NotificationKind,
        processing: c.NotificationProcessing,
        display: c.BSTR,
        activity: c.BSTR,
    ) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.notification_kind = kind;
        self.notification_processing = processing;
        const display_units = if (display == null)
            &[_]u16{}
        else
            display[0..c.SysStringLen(display)];
        self.display_len = @min(display_units.len, self.display.len);
        @memcpy(self.display[0..self.display_len], display_units[0..self.display_len]);
        const activity_units = if (activity == null)
            &[_]u16{}
        else
            activity[0..c.SysStringLen(activity)];
        self.activity_len = @min(activity_units.len, self.activity.len);
        @memcpy(self.activity[0..self.activity_len], activity_units[0..self.activity_len]);
        _ = self.notification_count.fetchAdd(1, .release);
    }

    fn complete(self: *const NativeEventRecord) bool {
        return self.standard_count.load(.acquire) >= 3 and
            self.notification_count.load(.acquire) >= 1;
    }
};

const NativeAutomationEventHandler = struct {
    interface: c.IUIAutomationEventHandler = .{
        .lpVtbl = @constCast(&native_automation_event_handler_vtable),
    },
    ref_count: std.atomic.Value(c.ULONG) = .init(1),
    record: *NativeEventRecord,

    fn fromInterface(this: [*c]c.IUIAutomationEventHandler) *NativeAutomationEventHandler {
        return @fieldParentPtr(
            "interface",
            @as(*c.IUIAutomationEventHandler, @ptrCast(this)),
        );
    }

    fn queryInterface(
        this: [*c]c.IUIAutomationEventHandler,
        riid: [*c]const c.GUID,
        output: [*c]?*anyopaque,
    ) callconv(.c) c.HRESULT {
        if (riid == null or output == null) return c.E_POINTER;
        output[0] = null;
        if (!guidEqual(riid, &iid_unknown) and
            !guidEqual(riid, &c.IID_IUIAutomationEventHandler))
        {
            return c.E_NOINTERFACE;
        }
        output[0] = @ptrCast(this);
        _ = NativeAutomationEventHandler.addRef(this);
        return c.S_OK;
    }

    fn addRef(this: [*c]c.IUIAutomationEventHandler) callconv(.c) c.ULONG {
        const self = fromInterface(this);
        return self.ref_count.fetchAdd(1, .monotonic) + 1;
    }

    fn release(this: [*c]c.IUIAutomationEventHandler) callconv(.c) c.ULONG {
        const self = fromInterface(this);
        const previous = self.ref_count.fetchSub(1, .release);
        std.debug.assert(previous > 0);
        if (previous == 1) _ = self.ref_count.load(.acquire);
        return previous - 1;
    }

    fn handle(
        this: [*c]c.IUIAutomationEventHandler,
        _: [*c]c.IUIAutomationElement,
        event_id: c.EVENTID,
    ) callconv(.c) c.HRESULT {
        fromInterface(this).record.recordStandard(event_id);
        return c.S_OK;
    }
};

const NativeNotificationEventHandler = struct {
    interface: c.IUIAutomationNotificationEventHandler = .{
        .lpVtbl = @constCast(&native_notification_event_handler_vtable),
    },
    ref_count: std.atomic.Value(c.ULONG) = .init(1),
    record: *NativeEventRecord,

    fn fromInterface(this: [*c]c.IUIAutomationNotificationEventHandler) *NativeNotificationEventHandler {
        return @fieldParentPtr(
            "interface",
            @as(*c.IUIAutomationNotificationEventHandler, @ptrCast(this)),
        );
    }

    fn queryInterface(
        this: [*c]c.IUIAutomationNotificationEventHandler,
        riid: [*c]const c.GUID,
        output: [*c]?*anyopaque,
    ) callconv(.c) c.HRESULT {
        if (riid == null or output == null) return c.E_POINTER;
        output[0] = null;
        if (!guidEqual(riid, &iid_unknown) and
            !guidEqual(riid, &c.IID_IUIAutomationNotificationEventHandler))
        {
            return c.E_NOINTERFACE;
        }
        output[0] = @ptrCast(this);
        _ = NativeNotificationEventHandler.addRef(this);
        return c.S_OK;
    }

    fn addRef(this: [*c]c.IUIAutomationNotificationEventHandler) callconv(.c) c.ULONG {
        const self = fromInterface(this);
        return self.ref_count.fetchAdd(1, .monotonic) + 1;
    }

    fn release(this: [*c]c.IUIAutomationNotificationEventHandler) callconv(.c) c.ULONG {
        const self = fromInterface(this);
        const previous = self.ref_count.fetchSub(1, .release);
        std.debug.assert(previous > 0);
        if (previous == 1) _ = self.ref_count.load(.acquire);
        return previous - 1;
    }

    fn handle(
        this: [*c]c.IUIAutomationNotificationEventHandler,
        _: [*c]c.IUIAutomationElement,
        kind: c.NotificationKind,
        processing: c.NotificationProcessing,
        display: c.BSTR,
        activity: c.BSTR,
    ) callconv(.c) c.HRESULT {
        fromInterface(this).record.recordNotification(
            kind,
            processing,
            display,
            activity,
        );
        return c.S_OK;
    }
};

const native_automation_event_handler_vtable: c.IUIAutomationEventHandlerVtbl = .{
    .QueryInterface = NativeAutomationEventHandler.queryInterface,
    .AddRef = NativeAutomationEventHandler.addRef,
    .Release = NativeAutomationEventHandler.release,
    .HandleAutomationEvent = NativeAutomationEventHandler.handle,
};

const native_notification_event_handler_vtable: c.IUIAutomationNotificationEventHandlerVtbl = .{
    .QueryInterface = NativeNotificationEventHandler.queryInterface,
    .AddRef = NativeNotificationEventHandler.addRef,
    .Release = NativeNotificationEventHandler.release,
    .HandleNotificationEvent = NativeNotificationEventHandler.handle,
};

const native_message_batch_limit = 64;

/// Pump a bounded batch and report whether dispatch stayed within the caller's
/// deadline. Bounding the batch prevents an unrelated steady message source
/// from turning a nominally timed native regression into an unbounded drain.
fn pumpNativeMessageBatch(deadline: u64, pending_quit: *?c.INT) bool {
    if (pending_quit.* != null) return false;
    var message: c.MSG = undefined;
    var count: usize = 0;
    while (count < native_message_batch_limit) {
        if (c.GetTickCount64() > deadline) return false;
        if (c.PeekMessageW(&message, null, 0, 0, c.PM_REMOVE) == 0) break;
        if (message.message == c.WM_QUIT) {
            pending_quit.* = @bitCast(@as(c.UINT, @truncate(message.wParam)));
            return false;
        }
        _ = c.TranslateMessage(&message);
        _ = c.DispatchMessageW(&message);
        count += 1;
    }
    return c.GetTickCount64() <= deadline;
}

fn pumpNativeEvents(
    record: *const NativeEventRecord,
    pending_quit: *?c.INT,
    timeout_ms: c.DWORD,
) bool {
    const deadline = c.GetTickCount64() + timeout_ms;
    while (true) {
        if (record.complete()) return c.GetTickCount64() <= deadline;
        if (!pumpNativeMessageBatch(deadline, pending_quit)) return false;
        if (record.complete()) return c.GetTickCount64() <= deadline;
        const now = c.GetTickCount64();
        if (now > deadline) return false;
        const remaining: c.DWORD = @intCast(@min(deadline - now, 50));
        _ = c.MsgWaitForMultipleObjectsEx(
            0,
            null,
            remaining,
            c.QS_ALLINPUT,
            c.MWMO_INPUTAVAILABLE,
        );
    }
}

/// Drain callbacks that UIAutomationCore may still have in flight after the
/// client removes its handlers. Counts must remain unchanged and both handler
/// references must reach the caller's expected ownership counts for a full
/// quiet interval before exact delivery assertions or destruction are safe.
fn quiesceNativeEvents(
    record: *const NativeEventRecord,
    automation_handler: *const NativeAutomationEventHandler,
    notification_handler: *const NativeNotificationEventHandler,
    automation_target_refs: c.ULONG,
    notification_target_refs: c.ULONG,
    pending_quit: *?c.INT,
    timeout_ms: c.DWORD,
) bool {
    const quiet_interval_ms: u64 = 100;
    const deadline = c.GetTickCount64() + timeout_ms;
    var last_standard = record.standard_count.load(.acquire);
    var last_notification = record.notification_count.load(.acquire);
    var quiet_since: ?u64 = null;

    while (true) {
        if (!pumpNativeMessageBatch(deadline, pending_quit)) return false;

        const now = c.GetTickCount64();
        if (now > deadline) return false;
        const standard = record.standard_count.load(.acquire);
        const notification = record.notification_count.load(.acquire);
        const handlers_released =
            automation_handler.ref_count.load(.acquire) == automation_target_refs and
            notification_handler.ref_count.load(.acquire) == notification_target_refs;
        if (standard != last_standard or notification != last_notification) {
            last_standard = standard;
            last_notification = notification;
            quiet_since = if (handlers_released) now else null;
        } else if (handlers_released) {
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
        const remaining: c.DWORD = @intCast(@min(
            @min(deadline - now, quiet_remaining),
            50,
        ));
        _ = c.MsgWaitForMultipleObjectsEx(
            0,
            null,
            remaining,
            c.QS_ALLINPUT,
            c.MWMO_INPUTAVAILABLE,
        );
    }
}

fn testWindow() !c.HWND {
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    return c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW | c.WS_EX_NOACTIVATE,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        null,
        c.WS_OVERLAPPED,
        -32_000,
        -32_000,
        80,
        20,
        null,
        null,
        instance,
        null,
    ) orelse error.CreateTestWindowFailed;
}

fn providerTestSubclassProc(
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
        _ = c.RemoveWindowSubclass(hwnd, providerTestSubclassProc, subclass_id);
    }
    return c.DefSubclassProc(hwnd, message, wparam, lparam);
}

fn rangeFromArray(array: *c.SAFEARRAY) !*c.ITextRangeProvider {
    var index: c.LONG = 0;
    var unknown: ?*c.IUnknown = null;
    if (c.SafeArrayGetElement(array, &index, @ptrCast(&unknown)) < 0 or unknown == null)
        return error.SafeArrayGetElementFailed;
    return @ptrCast(unknown.?);
}

test "UIA point mapping retains trailing blank-row provenance" {
    const testing = std.testing;
    var snapshot = try Snapshot.init(testing.allocator, .{
        .generation = 1,
        .utf8 = "",
        .rows = &.{
            .{ .columns = 4 },
            .{ .columns = 4 },
            .{ .columns = 4 },
        },
        .cells = &.{},
        .viewport = .{ .first = 0, .last = 2 },
        .geometry = .{
            .client_width = 40,
            .client_height = 30,
            .cell_width = 10,
            .cell_height = 10,
            .visible = true,
        },
    });
    defer snapshot.deinit();
    const mapped = offsetFromScreenPoint(&snapshot, .{ .x = 5, .y = 15 });
    try testing.expectEqual(@as(u32, 0), mapped.offset);
    try testing.expectEqual(@as(?u32, 1), mapped.row);
}

test "UIA text provider exposes canonical Simple Text Text2 and event-advice identity" {
    const testing = std.testing;
    const initialized = c.CoInitializeEx(
        null,
        c.COINIT_APARTMENTTHREADED | c.COINIT_DISABLE_OLE1DDE,
    );
    if (initialized < 0 and initialized != c.RPC_E_CHANGED_MODE)
        return error.CoInitializeFailed;
    defer if (initialized >= 0) c.CoUninitialize();
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    try testing.expect(c.GetForegroundWindow() != hwnd);
    var owner: TestOwner = .{ .alloc = testing.allocator };
    const provider = try UiaTextProvider.create(
        testing.allocator,
        hwnd,
        "Terminal content: 日本語",
        owner.callbacks(),
    );
    defer provider.release();
    defer provider.detach();

    var text_raw: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "QueryInterface", .{
        &iid_text_provider,
        &text_raw,
    }));
    try testing.expect(text_raw.? == @as(*anyopaque, @ptrCast(provider.textProvider2())));
    const text: *c.ITextProvider2 = @ptrCast(@alignCast(text_raw.?));
    defer _ = call(text, "Release", .{});
    var identity: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, call(text, "QueryInterface", .{ &iid_unknown, &identity }));
    try testing.expect(identity.? == @as(*anyopaque, @ptrCast(provider.simpleProvider())));
    _ = call(@as(*c.IRawElementProviderSimple, @ptrCast(@alignCast(identity.?))), "Release", .{});

    var advise_raw: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "QueryInterface", .{
        &iid_raw_element_provider_advise_events,
        &advise_raw,
    }));
    try testing.expect(advise_raw.? == @as(*anyopaque, @ptrCast(provider.adviseEventsProvider())));
    const advise: *c.IRawElementProviderAdviseEvents = @ptrCast(@alignCast(advise_raw.?));
    defer _ = call(advise, "Release", .{});
    identity = null;
    try testing.expectEqual(c.S_OK, call(advise, "QueryInterface", .{ &iid_unknown, &identity }));
    try testing.expect(identity.? == @as(*anyopaque, @ptrCast(provider.simpleProvider())));
    _ = call(@as(*c.IRawElementProviderSimple, @ptrCast(@alignCast(identity.?))), "Release", .{});

    var options: c.ProviderOptions = c.ProviderOptions_ClientSideProvider;
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "get_ProviderOptions", .{&options}));
    try testing.expectEqual(
        c.ProviderOptions_ServerSideProvider | c.ProviderOptions_UseComThreading,
        options,
    );
    for ([_]c.PATTERNID{ text_pattern_id, text_pattern_2_id }) |pattern| {
        var pattern_provider: ?*c.IUnknown = null;
        try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "GetPatternProvider", .{
            pattern,
            &pattern_provider,
        }));
        try testing.expect(pattern_provider != null);
        _ = call(pattern_provider.?, "Release", .{});
    }

    var name: c.VARIANT = std.mem.zeroes(c.VARIANT);
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "GetPropertyValue", .{
        name_property_id,
        &name,
    }));
    defer _ = c.VariantClear(&name);
    try testing.expectEqual(@as(c.VARTYPE, c.VT_BSTR), name.unnamed_0.unnamed_0.vt);
    const expected = std.unicode.utf8ToUtf16LeStringLiteral("Terminal content: 日本語");
    try testing.expectEqualSlices(
        u16,
        expected,
        name.unnamed_0.unnamed_0.unnamed_0.bstrVal[0..c.SysStringLen(
            name.unnamed_0.unnamed_0.unnamed_0.bstrVal,
        )],
    );
    var control_type: c.VARIANT = std.mem.zeroes(c.VARIANT);
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "GetPropertyValue", .{
        control_type_property_id,
        &control_type,
    }));
    try testing.expectEqual(document_control_type_id, control_type.unnamed_0.unnamed_0.unnamed_0.lVal);

    var host: ?*c.IRawElementProviderSimple = null;
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "get_HostRawElementProvider", .{&host}));
    try testing.expect(host != null);
    _ = call(host.?, "Release", .{});
    try testing.expect(provider.wmGetObject(0, 0) == null);
    provider.detach();
    provider.detach();
    try testing.expect(c.GetForegroundWindow() != hwnd);
}

test "UIA text provider creation rolls back every allocation failure" {
    const testing = std.testing;
    const initialized = c.CoInitializeEx(
        null,
        c.COINIT_APARTMENTTHREADED | c.COINIT_DISABLE_OLE1DDE,
    );
    if (initialized < 0 and initialized != c.RPC_E_CHANGED_MODE)
        return error.CoInitializeFailed;
    defer if (initialized >= 0) c.CoUninitialize();
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    const Harness = struct {
        fn run(alloc: Allocator, window: c.HWND) !void {
            var owner: TestOwner = .{ .alloc = alloc };
            const provider = try UiaTextProvider.create(
                alloc,
                window,
                "Terminal content: allocation",
                owner.callbacks(),
            );
            provider.detach();
            provider.release();
        }
    };
    try testing.checkAllAllocationFailures(
        testing.allocator,
        Harness.run,
        .{hwnd},
    );
}

test "UIA text provider is discovered through a consumed WM_GETOBJECT request" {
    const testing = std.testing;
    const initialized = c.CoInitializeEx(
        null,
        c.COINIT_APARTMENTTHREADED | c.COINIT_DISABLE_OLE1DDE,
    );
    if (initialized < 0 and initialized != c.RPC_E_CHANGED_MODE)
        return error.CoInitializeFailed;
    defer if (initialized >= 0) c.CoUninitialize();
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    try testing.expect(c.GetForegroundWindow() != hwnd);
    var owner: TestOwner = .{ .alloc = testing.allocator };
    const provider = try UiaTextProvider.create(
        testing.allocator,
        hwnd,
        "Terminal content: discovery",
        owner.callbacks(),
    );
    defer provider.release();
    defer provider.detach();
    try testing.expect(c.SetWindowSubclass(
        hwnd,
        providerTestSubclassProc,
        1,
        @intFromPtr(provider),
    ) != 0);
    defer _ = c.RemoveWindowSubclass(hwnd, providerTestSubclassProc, 1);

    var automation_raw: ?*anyopaque = null;
    const create_hr = c.CoCreateInstance(
        &c.CLSID_CUIAutomation,
        null,
        c.CLSCTX_INPROC_SERVER,
        &c.IID_IUIAutomation,
        &automation_raw,
    );
    if (create_hr < 0 or automation_raw == null)
        return error.CreateUiAutomationFailed;
    const automation: *c.IUIAutomation = @ptrCast(@alignCast(automation_raw.?));
    defer _ = call(automation, "Release", .{});

    var element: ?*c.IUIAutomationElement = null;
    try testing.expectEqual(c.S_OK, call(automation, "ElementFromHandle", .{
        hwnd,
        &element,
    }));
    try testing.expect(element != null);
    defer _ = call(element.?, "Release", .{});
    var name: c.VARIANT = std.mem.zeroes(c.VARIANT);
    try testing.expectEqual(c.S_OK, call(element.?, "GetCurrentPropertyValue", .{
        name_property_id,
        &name,
    }));
    defer _ = c.VariantClear(&name);
    try testing.expectEqual(@as(c.VARTYPE, c.VT_BSTR), name.unnamed_0.unnamed_0.vt);
    try testing.expect(owner.events_armed);
    try testing.expectEqual(@as(usize, 1), owner.arm_count);
    try testing.expectEqual(@as(usize, 0), owner.build_count);
    try testing.expect(c.GetForegroundWindow() != hwnd);
}

test "UIA text provider native subscriptions receive exact terminal events" {
    const testing = std.testing;
    var pending_quit: ?c.INT = null;
    defer if (pending_quit) |code| c.PostQuitMessage(code);
    const initialized = c.CoInitializeEx(
        null,
        c.COINIT_APARTMENTTHREADED | c.COINIT_DISABLE_OLE1DDE,
    );
    if (initialized == c.RPC_E_CHANGED_MODE) return error.SkipZigTest;
    try testing.expect(initialized == c.S_OK or initialized == c.S_FALSE);
    defer c.CoUninitialize();

    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    try testing.expect(c.GetForegroundWindow() != hwnd);

    var owner: EventTestOwner = .{
        .alloc = testing.allocator,
        .utf8 = "old",
    };
    const provider = try UiaTextProvider.create(
        testing.allocator,
        hwnd,
        "Terminal content: native event test",
        owner.callbacks(),
    );
    defer provider.release();
    defer provider.detach();
    try testing.expect(c.SetWindowSubclass(
        hwnd,
        providerTestSubclassProc,
        2,
        @intFromPtr(provider),
    ) != 0);
    defer _ = c.RemoveWindowSubclass(hwnd, providerTestSubclassProc, 2);

    var automation_raw: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, c.CoCreateInstance(
        &c.CLSID_CUIAutomation8,
        null,
        c.CLSCTX_INPROC_SERVER,
        &c.IID_IUIAutomation5,
        &automation_raw,
    ));
    try testing.expect(automation_raw != null);
    const automation: *c.IUIAutomation5 = @ptrCast(@alignCast(automation_raw.?));
    defer _ = call(automation, "Release", .{});

    var element: ?*c.IUIAutomationElement = null;
    try testing.expectEqual(c.S_OK, call(automation, "ElementFromHandle", .{
        hwnd,
        &element,
    }));
    try testing.expect(element != null);
    defer _ = call(element.?, "Release", .{});
    try testing.expect(owner.events_armed);
    try testing.expectEqual(@as(usize, 0), owner.build_count);
    try testing.expect(c.GetForegroundWindow() != hwnd);

    const native_state = state: {
        const record = try testing.allocator.create(NativeEventRecord);
        errdefer testing.allocator.destroy(record);
        record.* = .{};
        const automation_handler = try testing.allocator.create(
            NativeAutomationEventHandler,
        );
        errdefer testing.allocator.destroy(automation_handler);
        automation_handler.* = .{ .record = record };
        const notification_handler = try testing.allocator.create(
            NativeNotificationEventHandler,
        );
        errdefer testing.allocator.destroy(notification_handler);
        notification_handler.* = .{ .record = record };
        break :state .{
            .record = record,
            .automation_handler = automation_handler,
            .notification_handler = notification_handler,
        };
    };
    const record = native_state.record;
    const automation_handler = native_state.automation_handler;
    const notification_handler = native_state.notification_handler;
    var automation_handler_owned = true;
    var notification_handler_owned = true;

    const standard_ids = [_]c.EVENTID{
        text_changed_event_id,
        text_selection_changed_event_id,
        layout_invalidated_event_id,
    };
    var standard_registered: usize = 0;
    var notification_registered = false;
    var cleanup_required = true;
    defer if (cleanup_required) {
        if (notification_registered) {
            _ = call(automation, "RemoveNotificationEventHandler", .{
                element.?,
                &notification_handler.interface,
            });
            notification_registered = false;
        }
        while (standard_registered > 0) {
            standard_registered -= 1;
            _ = call(automation, "RemoveAutomationEventHandler", .{
                standard_ids[standard_registered],
                element.?,
                &automation_handler.interface,
            });
        }
        // If UIAutomationCore does not release every callback reference within
        // the bound, intentionally keep this heap-backed state alive. Leaking
        // on an already failing test is safer than a late COM callback into
        // freed test storage, and the testing allocator still reports it.
        if (quiesceNativeEvents(
            record,
            automation_handler,
            notification_handler,
            @intFromBool(automation_handler_owned),
            @intFromBool(notification_handler_owned),
            &pending_quit,
            3_000,
        )) {
            var automation_refs = automation_handler.ref_count.load(.acquire);
            var notification_refs = notification_handler.ref_count.load(.acquire);
            if (automation_handler_owned) {
                automation_handler_owned = false;
                automation_refs = call(&automation_handler.interface, "Release", .{});
            }
            if (notification_handler_owned) {
                notification_handler_owned = false;
                notification_refs = call(&notification_handler.interface, "Release", .{});
            }
            if (automation_refs == 0 and notification_refs == 0) {
                testing.allocator.destroy(notification_handler);
                testing.allocator.destroy(automation_handler);
                testing.allocator.destroy(record);
            }
        }
    };
    for (standard_ids) |event_id| {
        try testing.expectEqual(c.S_OK, call(automation, "AddAutomationEventHandler", .{
            event_id,
            element.?,
            c.TreeScope_Element,
            null,
            &automation_handler.interface,
        }));
        standard_registered += 1;
        try testing.expect(c.GetForegroundWindow() != hwnd);
    }

    try testing.expectEqual(c.S_OK, call(automation, "AddNotificationEventHandler", .{
        element.?,
        c.TreeScope_Element,
        null,
        &notification_handler.interface,
    }));
    notification_registered = true;

    // The first synchronous AdviseEventAdded call establishes generation 1 as
    // the baseline. Later subscriptions reuse it rather than rebuilding.
    try testing.expectEqual(@as(usize, 1), owner.build_count);
    for ([_]*const EventSlot{
        &provider.event_subscriptions.text,
        &provider.event_subscriptions.selection,
        &provider.event_subscriptions.layout,
        &provider.event_subscriptions.notification,
    }) |slot| {
        try testing.expectEqual(@as(u64, 1), slot.baseline.?.value.generation);
    }
    try testing.expectEqual(@as(u64, 4), provider.event_subscriptions.count());
    try testing.expect(c.GetForegroundWindow() != hwnd);

    owner.generation_value += 1;
    owner.utf8 = "old native";
    owner.caret_column = 2;
    owner.selection_end = 1;
    owner.screen_x = 20;
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .selection = true,
        .visible = true,
        .output = true,
    })));
    try testing.expect(pumpNativeEvents(record, &pending_quit, 3_000));
    try testing.expect(c.GetForegroundWindow() != hwnd);

    // Client-side text inspection happens on this provider STA only after all
    // callback payloads are safely copied and observed.
    var pattern_raw: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, call(element.?, "GetCurrentPatternAs", .{
        text_pattern_id,
        &c.IID_IUIAutomationTextPattern,
        &pattern_raw,
    }));
    try testing.expect(pattern_raw != null);
    const pattern: *c.IUIAutomationTextPattern = @ptrCast(@alignCast(pattern_raw.?));
    defer _ = call(pattern, "Release", .{});
    var document: ?*c.IUIAutomationTextRange = null;
    try testing.expectEqual(c.S_OK, call(pattern, "get_DocumentRange", .{&document}));
    try testing.expect(document != null);
    defer _ = call(document.?, "Release", .{});
    var text: c.BSTR = null;
    try testing.expectEqual(c.S_OK, call(document.?, "GetText", .{ -1, &text }));
    defer c.SysFreeString(text);
    try testing.expectEqualSlices(
        u16,
        std.unicode.utf8ToUtf16LeStringLiteral("old native"),
        text[0..c.SysStringLen(text)],
    );

    // Removing every real client handler drives the provider's advice counts
    // to zero and disarms collection before Surface ownership is detached.
    try testing.expectEqual(c.S_OK, call(automation, "RemoveNotificationEventHandler", .{
        element.?,
        &notification_handler.interface,
    }));
    notification_registered = false;
    while (standard_registered > 0) {
        const index = standard_registered - 1;
        try testing.expectEqual(c.S_OK, call(automation, "RemoveAutomationEventHandler", .{
            standard_ids[index],
            element.?,
            &automation_handler.interface,
        }));
        standard_registered = index;
    }
    try testing.expect(quiesceNativeEvents(
        record,
        automation_handler,
        notification_handler,
        1,
        1,
        &pending_quit,
        3_000,
    ));
    try testing.expectEqual(@as(u64, 0), provider.event_subscriptions.count());
    try testing.expect(!owner.events_armed);
    try testing.expectEqual(@as(usize, 2), owner.arm_count);
    try testing.expectEqual(@as(c.ULONG, 1), automation_handler.ref_count.load(.acquire));
    try testing.expectEqual(@as(c.ULONG, 1), notification_handler.ref_count.load(.acquire));

    record.mutex.lock();
    {
        defer record.mutex.unlock();
        try testing.expect(!record.overflowed.load(.acquire));
        try testing.expectEqual(@as(u32, 3), record.standard_count.load(.acquire));
        try testing.expectEqualSlices(c.EVENTID, &standard_ids, record.standard_ids[0..3]);
        try testing.expectEqual(@as(u32, 1), record.notification_count.load(.acquire));
        try testing.expectEqual(c.NotificationKind_ActionCompleted, record.notification_kind);
        try testing.expectEqual(c.NotificationProcessing_All, record.notification_processing);
        try testing.expectEqualSlices(u16, &.{ ' ', 'n', 'a', 't', 'i', 'v', 'e' }, record.display[0..record.display_len]);
        try testing.expectEqualSlices(u16, terminal_output_activity, record.activity[0..record.activity_len]);
    }

    automation_handler_owned = false;
    try testing.expectEqual(@as(c.ULONG, 0), call(&automation_handler.interface, "Release", .{}));
    notification_handler_owned = false;
    try testing.expectEqual(@as(c.ULONG, 0), call(&notification_handler.interface, "Release", .{}));
    testing.allocator.destroy(notification_handler);
    testing.allocator.destroy(automation_handler);
    testing.allocator.destroy(record);
    cleanup_required = false;
    try testing.expectEqual(c.S_FALSE, provider.accessibilityChanged(owner.batch(.{ .text = true })));
    provider.detach();
    try testing.expect(c.GetForegroundWindow() != hwnd);
}

test "UIA text provider caches coherent snapshots and returns truthful ranges" {
    const testing = std.testing;
    const initialized = c.CoInitializeEx(
        null,
        c.COINIT_APARTMENTTHREADED | c.COINIT_DISABLE_OLE1DDE,
    );
    if (initialized < 0 and initialized != c.RPC_E_CHANGED_MODE)
        return error.CoInitializeFailed;
    defer if (initialized >= 0) c.CoUninitialize();
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    try testing.expect(c.GetForegroundWindow() != hwnd);
    var owner: TestOwner = .{ .alloc = testing.allocator };
    const provider = try UiaTextProvider.create(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
    );
    defer provider.release();
    const text = provider.textProvider2();

    var document_range: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(text, "get_DocumentRange", .{&document_range}));
    try testing.expect(document_range != null);
    defer _ = call(document_range.?, "Release", .{});
    var document_text: c.BSTR = null;
    try testing.expectEqual(c.S_OK, call(document_range.?, "GetText", .{ -1, &document_text }));
    defer c.SysFreeString(document_text);
    try testing.expectEqualSlices(
        u16,
        std.unicode.utf8ToUtf16LeStringLiteral("hello"),
        document_text[0..c.SysStringLen(document_text)],
    );

    var selection_array: ?*c.SAFEARRAY = null;
    try testing.expectEqual(c.S_OK, call(text, "GetSelection", .{&selection_array}));
    defer _ = c.SafeArrayDestroy(selection_array.?);
    const selected = try rangeFromArray(selection_array.?);
    defer _ = call(selected, "Release", .{});
    var selected_text: c.BSTR = null;
    try testing.expectEqual(c.S_OK, call(selected, "GetText", .{ -1, &selected_text }));
    defer c.SysFreeString(selected_text);
    try testing.expectEqualSlices(u16, &.{ 'h', 'e' }, selected_text[0..c.SysStringLen(selected_text)]);

    var visible_array: ?*c.SAFEARRAY = null;
    try testing.expectEqual(c.S_OK, call(text, "GetVisibleRanges", .{&visible_array}));
    defer _ = c.SafeArrayDestroy(visible_array.?);
    try testing.expectEqual(@as(c.ULONG, 1), visible_array.?.rgsabound[0].cElements);
    var active: c.BOOL = c.FALSE;
    var caret: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(text, "GetCaretRange", .{ &active, &caret }));
    try testing.expectEqual(c.TRUE, active);
    defer _ = call(caret.?, "Release", .{});
    var point_range: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(text, "RangeFromPoint", .{
        c.UiaPoint{ .x = 126, .y = 205 },
        &point_range,
    }));
    defer _ = call(point_range.?, "Release", .{});

    try testing.expectEqual(c.S_OK, call(document_range.?, "Select", .{}));
    try testing.expectEqual(Snapshot.PointRange{
        .start = .{ .row = 0, .column = 0 },
        .end = .{ .row = 0, .column = 4 },
    }, owner.selected.?);
    try testing.expectEqual(c.S_OK, call(document_range.?, "ScrollIntoView", .{c.TRUE}));
    try testing.expectEqual(Snapshot.RowRange{ .first = 0, .last = 0 }, owner.scrolled.?);

    owner.geometry_x = 140;
    var rectangles: ?*c.SAFEARRAY = null;
    try testing.expectEqual(c.S_OK, call(document_range.?, "GetBoundingRectangles", .{&rectangles}));
    defer _ = c.SafeArrayDestroy(rectangles.?);
    var rectangle_data: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, c.SafeArrayAccessData(rectangles.?, &rectangle_data));
    defer _ = c.SafeArrayUnaccessData(rectangles.?);
    const rectangle_values: [*]const f64 = @ptrCast(@alignCast(rectangle_data.?));
    try testing.expectEqual(@as(f64, 140), rectangle_values[0]);

    try testing.expectEqual(@as(usize, 1), owner.build_count);
    owner.generation_value += 1;
    owner.retry_once = true;
    try testing.expectEqual(
        uia_e_invalid_operation,
        call(document_range.?, "Select", .{}),
    );
    var stale_rectangles: ?*c.SAFEARRAY = null;
    try testing.expectEqual(
        uia_e_invalid_operation,
        call(document_range.?, "GetBoundingRectangles", .{&stale_rectangles}),
    );
    try testing.expect(stale_rectangles == null);
    var retried_document: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(text, "get_DocumentRange", .{&retried_document}));
    _ = call(retried_document.?, "Release", .{});
    try testing.expectEqual(@as(usize, 2), owner.build_count);

    owner.generation_value += 1;
    owner.race_once = true;
    var next_document: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(text, "get_DocumentRange", .{&next_document}));
    const next_document_range = next_document.?;
    defer _ = call(next_document_range, "Release", .{});
    try testing.expectEqual(@as(usize, 4), owner.build_count);

    owner.generation_value += 1;
    owner.geometry_visible = false;
    owner.state_value.offscreen = true;
    var hidden_active: c.BOOL = c.FALSE;
    var hidden_caret: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(text, "GetCaretRange", .{ &hidden_active, &hidden_caret }));
    try testing.expectEqual(c.FALSE, hidden_active);
    _ = call(hidden_caret.?, "Release", .{});

    owner.generation_value += 1;
    owner.caret_present = false;
    var absent_active: c.BOOL = c.TRUE;
    var absent_caret: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(text, "GetCaretRange", .{ &absent_active, &absent_caret }));
    try testing.expectEqual(c.FALSE, absent_active);
    _ = call(absent_caret.?, "Release", .{});

    provider.detach();
    try testing.expectEqual(uia_e_element_not_available, call(text, "get_DocumentRange", .{&next_document}));
    try testing.expectEqual(uia_e_element_not_available, call(document_range.?, "Select", .{}));
    var retained_text: c.BSTR = null;
    try testing.expectEqual(c.S_OK, call(document_range.?, "GetText", .{ -1, &retained_text }));
    defer c.SysFreeString(retained_text);
    try testing.expect(c.GetForegroundWindow() != hwnd);
}

test "UIA text provider event subscription primes before first mutation without a query" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator, .utf8 = "old" };
    var sink: FakeEventSink = .{ .listening = false };
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();
    try testing.expect(!provider.inputEchoEnabled());

    // Exact provider discovery arms cheap reason collection but constructs no
    // document. The synchronous subscription callback establishes the old
    // snapshot before UIA reports handler registration as complete.
    provider.setEventsArmed(true);
    try testing.expect(!provider.inputEchoEnabled());
    try testing.expectEqual(@as(usize, 0), owner.build_count);
    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
        text_changed_event_id,
        null,
    }));
    try testing.expectEqual(@as(usize, 1), owner.build_count);
    try testing.expectEqual(
        @as(u64, 1),
        provider.event_subscriptions.text.baseline.?.value.generation,
    );
    try testing.expect(provider.notification_suppressed);
    try testing.expect(!provider.inputEchoEnabled());
    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
        text_changed_event_id,
        null,
    }));
    try testing.expectEqual(@as(usize, 1), owner.build_count);

    owner.generation_value += 1;
    owner.utf8 = "old output";
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqualSlices(c.EVENTID, &.{text_changed_event_id}, sink.calls[0..sink.call_count]);
    try testing.expectEqual(@as(usize, 0), sink.notification_count);
    try testing.expectEqual(@as(usize, 0), sink.listener_calls);

    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventRemoved", .{
        text_changed_event_id,
        null,
    }));
    try testing.expect(owner.events_armed);
    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventRemoved", .{
        text_changed_event_id,
        null,
    }));
    try testing.expect(!owner.events_armed);
    try testing.expect(!provider.inputEchoEnabled());
    // An unmatched removal is underflow-safe and cannot spuriously re-arm.
    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventRemoved", .{
        text_changed_event_id,
        null,
    }));
    try testing.expect(!owner.events_armed);
}

test "UIA text provider hidden subscription baseline suppresses notifications" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{
        .alloc = testing.allocator,
        .visible = false,
    };
    var sink: FakeEventSink = .{};
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();

    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
        notification_event_id,
        null,
    }));
    try testing.expect(provider.notification_suppressed);
    try testing.expect(
        !provider.event_subscriptions.notification.baseline.?.value.geometry.visible,
    );
}

test "UIA text provider failed event subscription leaves delivery disarmed" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator, .fail_build = true };
    var sink: FakeEventSink = .{};
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();

    provider.setEventsArmed(true);
    try testing.expectEqual(c.E_OUTOFMEMORY, call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
        notification_event_id,
        null,
    }));
    try testing.expect(!owner.events_armed);
    try testing.expectEqual(@as(u64, 0), provider.event_subscriptions.count());
    try testing.expect(provider.event_baseline == null);

    owner.fail_build = false;
    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
        notification_event_id,
        null,
    }));
    try testing.expect(owner.events_armed);
    try testing.expectEqual(@as(u64, 1), provider.event_subscriptions.count());
}

test "UIA text provider events listener gate performs no snapshot or BSTR work" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator };
    var sink: FakeEventSink = .{ .listening = false };
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();

    provider.setEventsArmed(true);
    try provider.recordInputEcho(&.{ 'e', 'c', 'h', 'o' });
    try testing.expectEqual(c.S_FALSE, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .selection = true,
        .visible = true,
        .output = true,
    })));
    try testing.expectEqual(@as(usize, 1), sink.listener_calls);
    try testing.expectEqual(@as(usize, 0), owner.build_count);
    try testing.expectEqual(@as(usize, 0), sink.bstr_allocations);
    try testing.expectEqual(@as(usize, 0), sink.call_count);
    try testing.expectEqual(@as(usize, 0), sink.notification_count);
    try testing.expect(!owner.events_armed);
    try testing.expectEqual(@as(usize, 0), provider.echo_fifo.pending().len);

    // Input while dormant must not allocate or accumulate stale echo.
    try provider.recordInputEcho(&.{'x'});
    try testing.expectEqual(@as(usize, 0), provider.echo_fifo.pending().len);
    try testing.expectEqual(c.S_FALSE, provider.accessibilityChanged(owner.batch(.{ .text = true })));
    try testing.expectEqual(@as(usize, 1), sink.listener_calls);
}

test "UIA text provider global listener fallback requires a prior query baseline" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator, .utf8 = "old" };
    var sink: FakeEventSink = .{};
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();

    provider.setEventsArmed(true);
    owner.generation_value += 1;
    owner.utf8 = "changed";
    try testing.expectEqual(c.S_FALSE, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqual(@as(usize, 1), sink.listener_calls);
    try testing.expectEqual(@as(usize, 0), owner.build_count);
    try testing.expectEqual(@as(usize, 0), sink.bstr_allocations);
    try testing.expectEqual(@as(usize, 0), sink.call_count);
    try testing.expectEqual(@as(usize, 0), sink.notification_count);
    try testing.expect(!owner.events_armed);
}

test "UIA text provider event self-retain survives listener-time detach and release" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator };
    var sink: FakeEventSink = .{
        .detach_on_listen = true,
        .release_surface_ref = true,
    };
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    sink.provider = provider;

    provider.setEventsArmed(true);
    try testing.expectEqual(
        uia_e_element_not_available,
        provider.accessibilityChanged(owner.batch(.{
            .text = true,
            .selection = true,
            .visible = true,
            .output = true,
        })),
    );
    // The listener probe detached the provider and released Surface ownership.
    // The batch's self-reference kept it alive until the probe returned, and
    // no snapshot or event work happened against the detached object.
    try testing.expectEqual(@as(usize, 1), sink.listener_calls);
    try testing.expectEqual(@as(usize, 0), owner.build_count);
    try testing.expectEqual(@as(usize, 0), sink.bstr_allocations);
    try testing.expectEqual(@as(usize, 0), sink.call_count);
    try testing.expectEqual(@as(usize, 0), sink.notification_count);
    try testing.expect(!owner.events_armed);
}

test "UIA text provider events publish current snapshot before ordered raises" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator };
    var sink: FakeEventSink = .{
        .query_on_raise = true,
        .reenter_flush = true,
    };
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();
    sink.provider = provider;

    provider.setEventsArmed(true);
    try testing.expect(!provider.inputEchoEnabled());
    var baseline: ?*Snapshot.Shared = null;
    try testing.expectEqual(c.S_OK, provider.acquireSnapshot(&baseline));
    baseline.?.release();
    try testing.expect(provider.inputEchoEnabled());
    try testing.expect(provider.event_baseline != null);

    var live: c.VARIANT = std.mem.zeroes(c.VARIANT);
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "GetPropertyValue", .{
        live_setting_property_id,
        &live,
    }));
    try testing.expectEqual(@as(c.LONG, @intCast(c.Polite)), live.unnamed_0.unnamed_0.unnamed_0.lVal);

    owner.generation_value += 1;
    owner.utf8 = "old new";
    owner.caret_column = 2;
    owner.selection_end = 1;
    owner.screen_x = 20;
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .selection = true,
        .visible = true,
        .output = true,
    })));
    try testing.expectEqualSlices(c.EVENTID, &.{
        text_changed_event_id,
        text_selection_changed_event_id,
        layout_invalidated_event_id,
    }, sink.calls[0..sink.call_count]);
    try testing.expectEqual(@as(usize, 1), sink.notification_count);
    try testing.expectEqual(c.NotificationKind_ActionCompleted, sink.notification_kind);
    try testing.expectEqual(c.NotificationProcessing_All, sink.notification_processing);
    try testing.expect(sink.activity_matches);
    try testing.expectEqualSlices(u16, &.{ ' ', 'n', 'e', 'w' }, sink.display[0..sink.display_len]);
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("old new"), sink.queried_text[0..sink.queried_text_len]);
    try testing.expectEqual(uia_e_invalid_operation, sink.reentrant_hr);
    try testing.expectEqual(owner.generation_value, provider.cached_snapshot.?.value.generation);
    try testing.expectEqual(owner.generation_value, provider.event_baseline.?.value.generation);

    // A selection-only mutation raises only the selection event; dirty reasons
    // and immutable comparison must both agree.
    sink.call_count = 0;
    sink.notification_count = 0;
    owner.generation_value += 1;
    owner.caret_column = 3;
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{ .selection = true })));
    try testing.expectEqualSlices(c.EVENTID, &.{text_selection_changed_event_id}, sink.calls[0..sink.call_count]);
    try testing.expectEqual(@as(usize, 0), sink.notification_count);

    sink.call_count = 0;
    sink.fail_raises = true;
    owner.generation_value += 1;
    owner.utf8 = "post commit failure";
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{ .text = true })));
    try testing.expectEqual(owner.generation_value, provider.event_baseline.?.value.generation);
}

test "UIA text provider standard-event reentrancy suppresses pending notification" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator, .utf8 = "old" };
    var sink: FakeEventSink = .{ .deactivate_notification_on_automation = true };
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();

    provider.setEventsArmed(true);
    var baseline: ?*Snapshot.Shared = null;
    try testing.expectEqual(c.S_OK, provider.acquireSnapshot(&baseline));
    baseline.?.release();
    try testing.expect(!provider.notification_suppressed);

    owner.generation_value += 1;
    owner.utf8 = "old output";
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqualSlices(
        c.EVENTID,
        &.{text_changed_event_id},
        sink.calls[0..sink.call_count],
    );
    try testing.expectEqual(@as(usize, 0), sink.notification_count);
    try testing.expect(provider.notification_suppressed);
    try testing.expectEqual(
        owner.generation_value,
        provider.event_baseline.?.value.generation,
    );
    try testing.expectEqual(@as(usize, 2), sink.bstr_allocations);
    try testing.expectEqual(@as(usize, 2), sink.bstr_frees);
}

test "UIA text provider new event slot starts at its own current boundary" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator, .utf8 = "old" };
    var sink: FakeEventSink = .{};
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();

    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
        text_changed_event_id,
        null,
    }));
    try testing.expectEqual(
        @as(u64, 1),
        provider.event_subscriptions.text.baseline.?.value.generation,
    );

    // This output is already complete when notification delivery begins. The
    // existing text subscriber still owns its pending G1 -> G2 transition,
    // while notification starts from a coherent G2 boundary.
    owner.generation_value += 1;
    owner.utf8 = "old pending";
    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
        notification_event_id,
        null,
    }));
    try testing.expectEqual(
        owner.generation_value,
        provider.event_subscriptions.notification.baseline.?.value.generation,
    );
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqualSlices(
        c.EVENTID,
        &.{text_changed_event_id},
        sink.calls[0..sink.call_count],
    );
    try testing.expectEqual(@as(usize, 0), sink.notification_count);

    sink.call_count = 0;
    owner.generation_value += 1;
    owner.utf8 = "old pending!";
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqualSlices(
        c.EVENTID,
        &.{text_changed_event_id},
        sink.calls[0..sink.call_count],
    );
    try testing.expectEqual(@as(usize, 1), sink.notification_count);
    try testing.expectEqualSlices(u16, &.{'!'}, sink.display[0..sink.display_len]);
}

test "UIA text provider event-slot churn preserves unrelated delivery" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator, .utf8 = "old" };
    var sink: FakeEventSink = .{ .churn_subscription_on_automation = true };
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();

    for ([_]c.EVENTID{
        text_changed_event_id,
        layout_invalidated_event_id,
        notification_event_id,
    }) |event_id| {
        try testing.expectEqual(c.S_OK, call(
            provider.adviseEventsProvider(),
            "AdviseEventAdded",
            .{ event_id, null },
        ));
    }
    try testing.expectEqual(@as(u64, 3), provider.event_subscriptions.count());

    owner.generation_value += 1;
    owner.utf8 = "old output";
    owner.screen_x = 20;
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .visible = true,
        .output = true,
    })));
    try testing.expect(sink.subscription_churn_succeeded);
    try testing.expectEqualSlices(
        c.EVENTID,
        &.{ text_changed_event_id, layout_invalidated_event_id },
        sink.calls[0..sink.call_count],
    );
    try testing.expectEqual(@as(usize, 1), sink.notification_count);
    try testing.expectEqualSlices(
        u16,
        std.unicode.utf8ToUtf16LeStringLiteral(" output"),
        sink.display[0..sink.display_len],
    );
    try testing.expectEqual(@as(u64, 3), provider.event_subscriptions.count());
    for ([_]*const EventSlot{
        &provider.event_subscriptions.text,
        &provider.event_subscriptions.layout,
        &provider.event_subscriptions.notification,
    }) |slot| try testing.expectEqual(
        owner.generation_value,
        slot.baseline.?.value.generation,
    );
    try testing.expectEqual(@as(usize, 2), sink.bstr_allocations);
    try testing.expectEqual(@as(usize, 2), sink.bstr_frees);

    // The replacement subscription starts from the published boundary. Only
    // genuinely later output is delivered on its next batch.
    sink.call_count = 0;
    sink.notification_count = 0;
    owner.generation_value += 1;
    owner.utf8 = "old output!";
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqualSlices(
        c.EVENTID,
        &.{text_changed_event_id},
        sink.calls[0..sink.call_count],
    );
    try testing.expectEqual(@as(usize, 1), sink.notification_count);
    try testing.expectEqualSlices(u16, &.{'!'}, sink.display[0..sink.display_len]);
}

test "UIA text provider notification churn preserves later standard events" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator, .utf8 = "old" };
    var sink: FakeEventSink = .{
        .churn_subscription_on_automation = true,
        .churn_subscription_event_id = notification_event_id,
        .replacement_echo = std.unicode.utf8ToUtf16LeStringLiteral("replacement"),
    };
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();

    for ([_]c.EVENTID{
        text_changed_event_id,
        layout_invalidated_event_id,
        notification_event_id,
    }) |event_id| {
        try testing.expectEqual(c.S_OK, call(
            provider.adviseEventsProvider(),
            "AdviseEventAdded",
            .{ event_id, null },
        ));
    }
    try provider.recordInputEcho(&.{'x'});

    // TextChanged replaces only the notification slot. LayoutInvalidated still
    // belongs to its captured boundary, while the prepared old notification
    // and its suppression plan no longer belong to the replacement slot.
    owner.generation_value += 1;
    owner.utf8 = "oldx!";
    owner.screen_x = 20;
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .visible = true,
        .output = true,
    })));
    try testing.expect(sink.subscription_churn_succeeded);
    try testing.expectEqualSlices(
        c.EVENTID,
        &.{ text_changed_event_id, layout_invalidated_event_id },
        sink.calls[0..sink.call_count],
    );
    try testing.expectEqual(@as(usize, 0), sink.notification_count);
    try testing.expectEqual(
        owner.generation_value,
        provider.cached_snapshot.?.value.generation,
    );
    try testing.expectEqual(
        owner.generation_value,
        provider.event_subscriptions.notification.baseline.?.value.generation,
    );
    try testing.expectEqualSlices(
        u16,
        std.unicode.utf8ToUtf16LeStringLiteral("replacement"),
        provider.echo_fifo.pending(),
    );
    try testing.expectEqual(@as(usize, 2), sink.bstr_allocations);
    try testing.expectEqual(@as(usize, 2), sink.bstr_frees);

    sink.call_count = 0;
    owner.generation_value += 1;
    owner.utf8 = "oldx!replacement!";
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqualSlices(
        c.EVENTID,
        &.{text_changed_event_id},
        sink.calls[0..sink.call_count],
    );
    try testing.expectEqual(@as(usize, 1), sink.notification_count);
    try testing.expectEqualSlices(u16, &.{'!'}, sink.display[0..sink.display_len]);
    try testing.expectEqual(@as(usize, 0), provider.echo_fifo.pending().len);
}

test "UIA text provider prepublication churn preserves newer slot cache and echo" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator, .utf8 = "old" };
    var sink: FakeEventSink = .{
        .churn_subscription_event_id = notification_event_id,
        .churn_subscription_on_bstr = true,
        .churn_owner = &owner,
        .churn_utf8 = "oldx!new",
        .replacement_echo = std.unicode.utf8ToUtf16LeStringLiteral("replacement"),
    };
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();
    sink.provider = provider;

    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
        notification_event_id,
        null,
    }));
    try provider.recordInputEcho(&.{'x'});

    // Planning against G1 consumes the old echo, but display allocation
    // synchronously replaces the subscription at G3 and records new echo.
    // The outer G2 batch must not overwrite either replacement boundary.
    owner.generation_value += 1;
    owner.utf8 = "oldx!";
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expect(sink.prepublication_churn_succeeded);
    try testing.expectEqual(@as(u64, 1), provider.event_subscriptions.count());
    try testing.expectEqual(
        owner.generation_value,
        provider.cached_snapshot.?.value.generation,
    );
    try testing.expectEqual(
        owner.generation_value,
        provider.event_subscriptions.notification.baseline.?.value.generation,
    );
    try testing.expectEqualSlices(
        u16,
        std.unicode.utf8ToUtf16LeStringLiteral("replacement"),
        provider.echo_fifo.pending(),
    );
    try testing.expectEqual(@as(usize, 0), sink.notification_count);
    try testing.expectEqual(@as(usize, 2), sink.bstr_allocations);
    try testing.expectEqual(@as(usize, 2), sink.bstr_frees);

    // Only output after the replacement G3 boundary is eligible. The new echo
    // plan is committed by its own batch and only the trailing marker is live.
    owner.generation_value += 1;
    owner.utf8 = "oldx!newreplacement!";
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqual(@as(usize, 1), sink.notification_count);
    try testing.expectEqualSlices(u16, &.{'!'}, sink.display[0..sink.display_len]);
    try testing.expectEqual(@as(usize, 0), provider.echo_fifo.pending().len);
    try testing.expectEqual(@as(usize, 4), sink.bstr_allocations);
    try testing.expectEqual(@as(usize, 4), sink.bstr_frees);
}

test "UIA text provider prepublication removal abandons the old boundary" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator, .utf8 = "old" };
    var sink: FakeEventSink = .{
        .churn_subscription_event_id = notification_event_id,
        .churn_subscription_on_bstr = true,
        .readd_subscription_on_bstr = false,
        .churn_owner = &owner,
        .churn_utf8 = "old!new",
    };
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();
    sink.provider = provider;

    try testing.expectEqual(c.S_OK, call(provider.adviseEventsProvider(), "AdviseEventAdded", .{
        notification_event_id,
        null,
    }));
    owner.generation_value += 1;
    owner.utf8 = "old!";

    // Removing the final exact slot during preparation intentionally abandons
    // this batch. S_OK prevents Surface from restoring a boundary no client
    // owns, while prepared BSTRs remain balanced.
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expect(sink.prepublication_churn_succeeded);
    try testing.expectEqual(@as(u64, 0), provider.event_subscriptions.count());
    try testing.expect(provider.event_subscriptions.notification.baseline == null);
    try testing.expect(!provider.eventCollectionEnabled());
    try testing.expect(!owner.events_armed);
    try testing.expectEqual(@as(usize, 0), sink.notification_count);
    try testing.expectEqual(@as(usize, 2), sink.bstr_allocations);
    try testing.expectEqual(@as(usize, 2), sink.bstr_frees);
}

test "UIA text provider event batch rejects a newer snapshot without absorbing it" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator, .utf8 = "old" };
    var sink: FakeEventSink = .{};
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();
    provider.setEventsArmed(true);
    var baseline: ?*Snapshot.Shared = null;
    try testing.expectEqual(c.S_OK, provider.acquireSnapshot(&baseline));
    baseline.?.release();

    // The UI thread consumed generation 2, then another producer completed a
    // generation-3 selection mutation before snapshot construction began.
    owner.generation_value += 1;
    owner.utf8 = "first";
    const consumed: AccessibilityEvent.Batch = owner.batch(.{ .text = true });
    owner.generation_value += 1;
    owner.caret_column = 2;
    try testing.expectEqual(
        uia_e_invalid_operation,
        provider.accessibilityChanged(consumed),
    );
    try testing.expectEqual(@as(u64, 1), provider.event_baseline.?.value.generation);
    try testing.expectEqual(@as(usize, 0), sink.call_count);

    // Restoring generation 2 into the still-pending generation-3 batch merges
    // its reason bits. The retry compares from the original baseline and emits
    // both truthful events exactly once.
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .selection = true,
    })));
    try testing.expectEqualSlices(c.EVENTID, &.{
        text_changed_event_id,
        text_selection_changed_event_id,
    }, sink.calls[0..sink.call_count]);
    try testing.expectEqual(@as(u64, 3), provider.event_baseline.?.value.generation);
}

test "UIA text provider events suppress echo and gate hidden speech" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator, .utf8 = "prompt" };
    var sink: FakeEventSink = .{};
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();
    provider.setEventsArmed(true);
    var baseline: ?*Snapshot.Shared = null;
    try testing.expectEqual(c.S_OK, provider.acquireSnapshot(&baseline));
    baseline.?.release();

    try provider.recordInputEcho(&.{'X'});
    owner.generation_value += 1;
    owner.utf8 = "promptx";
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqual(@as(usize, 0), sink.notification_count);
    try testing.expectEqual(@as(usize, 0), provider.echo_fifo.pending().len);

    owner.generation_value += 1;
    owner.utf8 = "promptxy";
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqual(@as(usize, 1), sink.notification_count);
    try testing.expectEqual(@as(usize, 2), sink.call_count);
    try testing.expectEqualSlices(u16, &.{'y'}, sink.display[0..sink.display_len]);

    owner.generation_value += 1;
    owner.utf8 = "promptxyz";
    owner.focused = false;
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .selection = true,
        .output = true,
    })));
    try testing.expectEqual(@as(usize, 1), sink.notification_count);
    try testing.expectEqual(@as(usize, 4), sink.call_count);
    try testing.expectEqual(text_changed_event_id, sink.calls[2]);

    owner.generation_value += 1;
    owner.utf8 = "promptxyzz";
    owner.focused = true;
    owner.visible = false;
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .visible = true,
        .output = true,
    })));
    try testing.expectEqual(@as(usize, 1), sink.notification_count);
    try testing.expectEqual(@as(usize, 6), sink.call_count);
    try testing.expectEqual(text_changed_event_id, sink.calls[4]);

    // Output accumulated while hidden must not be reclassified as live speech
    // by the restore that makes the current snapshot visible again.
    owner.generation_value += 1;
    owner.utf8 = "promptxyzzr";
    owner.visible = true;
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .visible = true,
        .output = true,
    })));
    try testing.expectEqual(@as(usize, 1), sink.notification_count);

    // Once a visible baseline is published, genuinely later output is live.
    owner.generation_value += 1;
    owner.utf8 = "promptxyzzrs";
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqual(@as(usize, 2), sink.notification_count);
    try testing.expectEqualSlices(u16, &.{'s'}, sink.display[0..sink.display_len]);
}

test "UIA text provider activity suppression survives failed hide and restore" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator, .utf8 = "old" };
    var sink: FakeEventSink = .{};
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();
    provider.setEventsArmed(true);
    var baseline: ?*Snapshot.Shared = null;
    try testing.expectEqual(c.S_OK, provider.acquireSnapshot(&baseline));
    baseline.?.release();
    try testing.expect(!provider.notification_suppressed);

    // Native inactivity closes the live region before snapshot work. A failed
    // hide batch must not leave speech enabled against the old visible cache.
    provider.setNotificationActivity(true, false);
    try testing.expect(provider.notification_suppressed);
    owner.visible = false;
    owner.generation_value += 1;
    owner.fail_build = true;
    try testing.expectEqual(c.E_OUTOFMEMORY, provider.accessibilityChanged(owner.batch(.{
        .visible = true,
    })));
    try testing.expectEqual(@as(u64, 1), provider.event_baseline.?.value.generation);
    try testing.expect(provider.notification_suppressed);

    // Output arrives while hidden, but its retry also races. The active cache
    // and baseline therefore still predate both the hide and this output.
    owner.fail_build = false;
    owner.generation_value += 1;
    owner.utf8 = "old hidden";
    owner.race_builds = 1;
    try testing.expectEqual(uia_e_invalid_operation, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .visible = true,
        .output = true,
    })));
    try testing.expectEqual(@as(u64, 1), provider.event_baseline.?.value.generation);
    try testing.expectEqual(@as(usize, 0), sink.call_count);
    try testing.expectEqual(@as(usize, 0), sink.notification_count);
    try testing.expect(provider.notification_suppressed);

    // Native activation is only intent to resume. The successful restore
    // publishes accumulated document and layout changes, but does not speak
    // hidden output even though both compared snapshots are visible.
    provider.setNotificationActivity(true, true);
    try testing.expect(provider.notification_suppressed);
    owner.visible = true;
    owner.screen_x = 20;
    owner.generation_value += 1;
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .visible = true,
        .output = true,
    })));
    try testing.expectEqualSlices(c.EVENTID, &.{
        text_changed_event_id,
        layout_invalidated_event_id,
    }, sink.calls[0..sink.call_count]);
    try testing.expectEqual(@as(usize, 0), sink.notification_count);
    try testing.expectEqual(owner.generation_value, provider.event_baseline.?.value.generation);
    try testing.expect(!provider.notification_suppressed);

    // Only output produced after the active baseline is live.
    owner.generation_value += 1;
    owner.utf8 = "old hidden!";
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqual(@as(usize, 1), sink.notification_count);
    try testing.expectEqualSlices(u16, &.{'!'}, sink.display[0..sink.display_len]);
}

test "UIA text provider event BSTR and snapshot failures preserve publication" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator, .utf8 = "a" };
    var sink: FakeEventSink = .{ .fail_bstr_at = 0 };
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();
    provider.setEventsArmed(true);
    var baseline: ?*Snapshot.Shared = null;
    try testing.expectEqual(c.S_OK, provider.acquireSnapshot(&baseline));
    baseline.?.release();
    const baseline_generation = provider.event_baseline.?.value.generation;

    owner.generation_value += 1;
    owner.utf8 = "ab";
    try testing.expectEqual(c.E_OUTOFMEMORY, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqual(baseline_generation, provider.cached_snapshot.?.value.generation);
    try testing.expectEqual(baseline_generation, provider.event_baseline.?.value.generation);
    try testing.expectEqual(@as(usize, 0), sink.call_count);

    // The second BSTR failure frees the prepared display string and is equally
    // transactional.
    sink.fail_bstr_at = sink.bstr_allocations + 1;
    try testing.expectEqual(c.E_OUTOFMEMORY, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqual(@as(usize, 1), sink.bstr_frees);
    try testing.expectEqual(baseline_generation, provider.event_baseline.?.value.generation);

    sink.fail_bstr_at = null;
    owner.fail_build = true;
    try testing.expectEqual(c.E_OUTOFMEMORY, provider.accessibilityChanged(owner.batch(.{ .text = true })));
    try testing.expectEqual(baseline_generation, provider.event_baseline.?.value.generation);
    owner.fail_build = false;
    owner.race_builds = 2;
    try testing.expectEqual(uia_e_invalid_operation, provider.accessibilityChanged(owner.batch(.{
        .text = true,
    })));
    try testing.expectEqual(baseline_generation, provider.event_baseline.?.value.generation);

    owner.race_builds = 0;
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqual(owner.generation_value, provider.event_baseline.?.value.generation);
}

test "UIA text provider event rearm primes current cache without backlog" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator, .utf8 = "old" };
    var sink: FakeEventSink = .{ .listening = false };
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    defer provider.release();
    defer provider.detach();
    provider.setEventsArmed(true);
    var snapshot: ?*Snapshot.Shared = null;
    try testing.expectEqual(c.S_OK, provider.acquireSnapshot(&snapshot));
    snapshot.?.release();
    try testing.expectEqual(c.S_FALSE, provider.accessibilityChanged(owner.batch(.{ .text = true })));

    owner.generation_value += 1;
    owner.utf8 = "new while dormant";
    try testing.expectEqual(c.S_OK, provider.acquireSnapshot(&snapshot));
    snapshot.?.release();
    sink.listening = true;
    provider.setEventsArmed(true);
    try testing.expectEqual(owner.generation_value, provider.event_baseline.?.value.generation);
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqual(@as(usize, 0), sink.call_count);
    try testing.expectEqual(@as(usize, 0), sink.notification_count);

    owner.generation_value += 1;
    owner.utf8 = "new while dormant!";
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .output = true,
    })));
    try testing.expectEqualSlices(c.EVENTID, &.{text_changed_event_id}, sink.calls[0..sink.call_count]);
    try testing.expectEqual(@as(usize, 1), sink.notification_count);
}

test "UIA text provider event self-retain survives raise-time detach and release" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: EventTestOwner = .{ .alloc = testing.allocator, .utf8 = "old" };
    var sink: FakeEventSink = .{
        .detach_on_raise = true,
        .release_surface_ref = true,
    };
    const provider = try UiaTextProvider.createWithEventSink(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
        sink.eventSink(),
    );
    provider.setEventsArmed(true);
    var baseline: ?*Snapshot.Shared = null;
    try testing.expectEqual(c.S_OK, provider.acquireSnapshot(&baseline));
    baseline.?.release();
    owner.generation_value += 1;
    owner.utf8 = "changed";
    owner.caret_column = 2;
    try testing.expectEqual(c.S_OK, provider.accessibilityChanged(owner.batch(.{
        .text = true,
        .selection = true,
    })));
    // The first raise detached the provider. Ordered delivery stops before the
    // second standard event and the final self-release safely destroys it.
    try testing.expectEqual(@as(usize, 1), sink.call_count);
    try testing.expect(!owner.events_armed);
}
