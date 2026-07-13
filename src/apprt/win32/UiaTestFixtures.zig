//! Test-only native UI Automation fixtures shared by Win32 provider tests.
//!
//! Windows created here stay hidden, offscreen, and nonactivating. The helpers
//! never synthesize input, move the cursor, or change foreground focus.

const std = @import("std");
const c = @import("../../os/windows/c.zig").c;

const iid_unknown: c.GUID = .{
    .Data1 = 0x00000000,
    .Data2 = 0x0000,
    .Data3 = 0x0000,
    .Data4 = .{ 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
};

pub const ComApartment = struct {
    owned: bool,

    pub const Mode = enum {
        allow_changed_mode,
        require_sta,
    };

    pub fn init(mode: Mode) !ComApartment {
        const hr = c.CoInitializeEx(
            null,
            c.COINIT_APARTMENTTHREADED | c.COINIT_DISABLE_OLE1DDE,
        );
        if (hr == c.RPC_E_CHANGED_MODE) {
            if (mode == .require_sta) return error.SkipZigTest;
            return .{ .owned = false };
        }
        if (hr < 0) return error.CoInitializeFailed;
        return .{ .owned = true };
    }

    pub fn deinit(self: *ComApartment) void {
        if (self.owned) c.CoUninitialize();
        self.* = undefined;
    }
};

pub const HiddenWindow = struct {
    hwnd: c.HWND,

    pub fn init() !HiddenWindow {
        const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
            return error.GetModuleHandleFailed);
        const hwnd = c.CreateWindowExW(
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
        ) orelse return error.CreateTestWindowFailed;
        return .{ .hwnd = hwnd };
    }

    pub fn deinit(self: *HiddenWindow) void {
        if (self.hwnd != null and c.IsWindow(self.hwnd) != 0) {
            _ = c.DestroyWindow(self.hwnd);
        }
        self.* = undefined;
    }

    /// Check the only foreground invariant controlled by this fixture. The
    /// user's foreground application may legitimately change during a test,
    /// but this hidden nonactivating HWND must never become it.
    pub fn isNotForeground(self: *const HiddenWindow) bool {
        return c.GetForegroundWindow() != self.hwnd;
    }

    pub fn expectNotForeground(self: *const HiddenWindow) !void {
        try std.testing.expect(self.isNotForeground());
    }
};

pub const ForegroundSnapshot = struct {
    hwnd: c.HWND,

    pub fn capture() ForegroundSnapshot {
        return .{ .hwnd = c.GetForegroundWindow() };
    }

    pub fn expectUnchanged(self: ForegroundSnapshot) !void {
        try std.testing.expectEqual(self.hwnd, c.GetForegroundWindow());
    }
};

pub const PendingQuit = struct {
    code: ?c.INT = null,

    pub fn deinit(self: *PendingQuit) void {
        if (self.code) |value| c.PostQuitMessage(value);
        self.* = undefined;
    }
};

pub const AutomationClient = struct {
    interface: *c.IUIAutomation,

    pub fn init() !AutomationClient {
        var raw: ?*anyopaque = null;
        const hr = c.CoCreateInstance(
            &c.CLSID_CUIAutomation,
            null,
            c.CLSCTX_INPROC_SERVER,
            &c.IID_IUIAutomation,
            &raw,
        );
        if (hr < 0 or raw == null) return error.CreateUiAutomationFailed;
        return .{ .interface = @ptrCast(@alignCast(raw.?)) };
    }

    pub fn deinit(self: *AutomationClient) void {
        _ = call(self.interface, "Release", .{});
        self.* = undefined;
    }
};

pub const AutomationClient5 = struct {
    interface: *c.IUIAutomation5,

    pub fn init() !AutomationClient5 {
        var raw: ?*anyopaque = null;
        const hr = c.CoCreateInstance(
            &c.CLSID_CUIAutomation8,
            null,
            c.CLSCTX_INPROC_SERVER,
            &c.IID_IUIAutomation5,
            &raw,
        );
        // The migrated native subscription regression asserted S_OK exactly;
        // keep that contract rather than weakening it to any success code.
        if (hr != c.S_OK or raw == null) return error.CreateUiAutomationFailed;
        return .{ .interface = @ptrCast(@alignCast(raw.?)) };
    }

    pub fn deinit(self: *AutomationClient5) void {
        _ = call(self.interface, "Release", .{});
        self.* = undefined;
    }
};

/// Shared callback state for native UI Automation subscription regressions.
/// UIAutomationCore may deliver callbacks on a COM worker or marshal them back
/// through the test STA, so payload writes are synchronized and completion
/// counters use release/acquire ordering.
pub const NativeEventRecord = struct {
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

    pub fn complete(self: *const NativeEventRecord) bool {
        return self.standard_count.load(.acquire) >= 3 and
            self.notification_count.load(.acquire) >= 1;
    }
};

pub const NativeAutomationEventHandler = struct {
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
        _ = addRef(this);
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

pub const NativeNotificationEventHandler = struct {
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
        _ = addRef(this);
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
pub fn pumpMessageBatch(deadline: u64, pending_quit: *?c.INT) bool {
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

pub fn pumpNativeEvents(
    record: *const NativeEventRecord,
    pending_quit: *?c.INT,
    timeout_ms: c.DWORD,
) bool {
    const deadline = c.GetTickCount64() + timeout_ms;
    while (true) {
        if (record.complete()) return c.GetTickCount64() <= deadline;
        if (!pumpMessageBatch(deadline, pending_quit)) return false;
        if (record.complete()) return c.GetTickCount64() <= deadline;
        const now = c.GetTickCount64();
        if (now > deadline) return false;
        waitForMessages(@intCast(@min(deadline - now, 50)));
    }
}

/// Drain callbacks that UIAutomationCore may still have in flight after the
/// client removes its handlers. Counts must remain unchanged and both handler
/// references must reach the caller's expected ownership counts for a full
/// quiet interval before exact delivery assertions or destruction are safe.
pub fn quiesceNativeEvents(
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
        if (!pumpMessageBatch(deadline, pending_quit)) return false;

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
        waitForMessages(@intCast(@min(
            @min(deadline - now, quiet_remaining),
            50,
        )));
    }
}

fn waitForMessages(timeout_ms: c.DWORD) void {
    _ = c.MsgWaitForMultipleObjectsEx(
        0,
        null,
        timeout_ms,
        c.QS_ALLINPUT,
        c.MWMO_INPUTAVAILABLE,
    );
}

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

test "UIA native hidden window never becomes foreground" {
    const foreground = ForegroundSnapshot.capture();
    var window = try HiddenWindow.init();
    defer window.deinit();
    try window.expectNotForeground();
    try foreground.expectUnchanged();
}
