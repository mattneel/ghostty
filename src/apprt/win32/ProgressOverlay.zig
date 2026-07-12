//! Surface-owned native Win32 progress control and stale-report timer.

const ProgressOverlay = @This();

const std = @import("std");
const c = @import("../../os/windows/c.zig").c;
const control_font = @import("ControlFont.zig");
const native = @import("native.zig");
const ProgressModel = @import("ProgressModel.zig");

const log = std.log.scoped(.win32);
const control_subclass_id: c.UINT_PTR = 1;
const stale_timeout_ms: c.UINT = 15 * std.time.ms_per_s;

pub const Callbacks = struct {
    userdata: *anyopaque,
    changed: *const fn (*anyopaque) void,
};

parent: c.HWND = null,
hwnd: c.HWND = null,
callbacks: ?Callbacks = null,
model: ProgressModel = .{},
dpi: c.UINT = c.USER_DEFAULT_SCREEN_DPI,
right_inset: i32 = 0,
next_timer_id: usize = 1,
active_timer_id: usize = 0,
active_generation: u64 = 0,
initialized: bool = false,

pub fn init(
    self: *ProgressOverlay,
    instance: c.HINSTANCE,
    parent: c.HWND,
    callbacks: ?Callbacks,
) !void {
    self.* = .{
        .parent = parent,
        .callbacks = callbacks,
        .dpi = control_font.normalizeDpi(c.GetDpiForWindow(parent)),
    };
    errdefer self.destroyNative();

    self.hwnd = c.CreateWindowExW(
        0,
        native.progress_class_name,
        null,
        c.WS_CHILD | c.PBS_SMOOTH,
        0,
        0,
        0,
        0,
        parent,
        null,
        instance,
        null,
    ) orelse return error.CreateProgressOverlayFailed;
    if (c.SetWindowSubclass(
        self.hwnd,
        controlProc,
        control_subclass_id,
        @intFromPtr(self),
    ) == 0) return error.SetProgressOverlaySubclassFailed;
    _ = c.SendMessageW(self.hwnd, c.PBM_SETRANGE32, 0, 100);
    self.initialized = true;
    self.layout(0);
}

pub fn deinit(self: *ProgressOverlay) void {
    if (!self.initialized and self.hwnd == null) return;
    self.cancelTimer();
    self.destroyNative();
    self.* = .{};
}

pub fn set(
    self: *ProgressOverlay,
    report: ProgressModel.Report,
    enabled: bool,
) void {
    if (!self.initialized) return;
    self.cancelTimer();
    if (enabled) self.model.apply(report) else self.model.clear();
    self.applyNative();
    if (self.model.visible()) self.scheduleTimer();
    self.notifyChanged();
}

pub fn clear(self: *ProgressOverlay) void {
    if (!self.initialized) return;
    self.cancelTimer();
    self.model.clear();
    self.applyNative();
    self.notifyChanged();
}

pub fn isVisible(self: *const ProgressOverlay) bool {
    return self.model.visible();
}

pub fn timerId(self: *const ProgressOverlay) usize {
    return self.active_timer_id;
}

pub fn layout(self: *ProgressOverlay, right_inset_: i32) void {
    if (self.hwnd == null or self.parent == null) return;
    self.right_inset = @max(0, right_inset_);
    var rect: c.RECT = undefined;
    if (c.GetClientRect(self.parent, &rect) == 0) return;
    const width = @max(0, rect.right - rect.left - self.right_inset);
    const height = @max(1, control_font.scale(self.dpi, 4));
    if (c.SetWindowPos(
        self.hwnd,
        c.HWND_TOP,
        rect.left,
        rect.top,
        width,
        height,
        c.SWP_NOACTIVATE,
    ) == 0) log.warn("unable to lay out progress overlay error={d}", .{
        c.GetLastError(),
    });
}

pub fn updateDpi(self: *ProgressOverlay, dpi_: c.UINT) void {
    self.dpi = control_font.normalizeDpi(dpi_);
    self.layout(self.right_inset);
}

pub fn refreshSystemSettings(self: *ProgressOverlay) void {
    if (!self.initialized) return;
    self.updateDpi(c.GetDpiForWindow(self.parent));
    self.applyNative();
}

fn applyNative(self: *ProgressOverlay) void {
    if (self.hwnd == null) return;
    _ = c.SendMessageW(self.hwnd, c.PBM_SETMARQUEE, 0, 0);
    if (!self.model.visible()) {
        self.setMarqueeStyle(false);
        _ = c.ShowWindow(self.hwnd, c.SW_HIDE);
        return;
    }

    const state: c.WPARAM = switch (self.model.kind) {
        .determinate_normal, .marquee_normal => c.PBST_NORMAL,
        .determinate_error, .marquee_error => c.PBST_ERROR,
        .determinate_paused => c.PBST_PAUSED,
        .hidden => unreachable,
    };
    if (self.model.marquee()) {
        self.setMarqueeStyle(true);
        _ = c.SendMessageW(self.hwnd, c.PBM_SETSTATE, state, 0);
        _ = c.SendMessageW(self.hwnd, c.PBM_SETMARQUEE, 1, 30);
    } else {
        self.setMarqueeStyle(false);
        _ = c.SendMessageW(self.hwnd, c.PBM_SETRANGE32, 0, 100);
        _ = c.SendMessageW(self.hwnd, c.PBM_SETSTATE, state, 0);
        _ = c.SendMessageW(self.hwnd, c.PBM_SETPOS, self.model.position, 0);
    }
    _ = c.ShowWindow(self.hwnd, c.SW_SHOWNA);
    self.layout(self.right_inset);
}

fn setMarqueeStyle(self: *ProgressOverlay, enabled: bool) void {
    if (self.hwnd == null) return;
    const style: c.DWORD = @truncate(@as(usize, @bitCast(c.GetWindowLongPtrW(
        self.hwnd,
        c.GWL_STYLE,
    ))));
    const replacement = if (enabled)
        style | c.PBS_MARQUEE
    else
        style & ~@as(c.DWORD, c.PBS_MARQUEE);
    if (replacement == style) return;
    c.SetLastError(c.ERROR_SUCCESS);
    if (c.SetWindowLongPtrW(
        self.hwnd,
        c.GWL_STYLE,
        @bitCast(@as(usize, replacement)),
    ) == 0 and c.GetLastError() != c.ERROR_SUCCESS) {
        log.warn("unable to change progress marquee style error={d}", .{
            c.GetLastError(),
        });
        return;
    }
    if (c.SetWindowPos(
        self.hwnd,
        null,
        0,
        0,
        0,
        0,
        c.SWP_FRAMECHANGED | c.SWP_NOMOVE | c.SWP_NOSIZE |
            c.SWP_NOACTIVATE | c.SWP_NOZORDER,
    ) == 0) log.warn("unable to refresh progress style error={d}", .{
        c.GetLastError(),
    });
}

fn scheduleTimer(self: *ProgressOverlay) void {
    if (self.hwnd == null) return;
    var id = self.next_timer_id;
    self.next_timer_id +%= 1;
    if (self.next_timer_id == 0) self.next_timer_id = 1;
    if (id == 0) id = 1;
    if (c.SetTimer(self.hwnd, id, stale_timeout_ms, null) == 0) {
        log.warn("unable to start progress expiry timer error={d}", .{
            c.GetLastError(),
        });
        return;
    }
    self.active_timer_id = id;
    self.active_generation = self.model.generation;
}

fn cancelTimer(self: *ProgressOverlay) void {
    if (self.hwnd != null and self.active_timer_id != 0) {
        _ = c.KillTimer(self.hwnd, self.active_timer_id);
    }
    self.active_timer_id = 0;
    self.active_generation = 0;
}

fn handleTimer(self: *ProgressOverlay, timer_id: usize) void {
    if (timer_id == 0 or timer_id != self.active_timer_id) return;
    const generation = self.active_generation;
    self.cancelTimer();
    if (self.model.expire(generation)) {
        self.applyNative();
        self.notifyChanged();
    }
}

fn notifyChanged(self: *ProgressOverlay) void {
    const callbacks = self.callbacks orelse return;
    callbacks.changed(callbacks.userdata);
}

fn destroyNative(self: *ProgressOverlay) void {
    self.cancelTimer();
    if (self.hwnd != null and c.IsWindow(self.hwnd) != 0) {
        _ = c.RemoveWindowSubclass(
            self.hwnd,
            controlProc,
            control_subclass_id,
        );
        if (c.DestroyWindow(self.hwnd) == 0) {
            log.warn("unable to destroy progress overlay error={d}", .{
                c.GetLastError(),
            });
        }
    }
    self.hwnd = null;
    self.parent = null;
    self.initialized = false;
}

fn controlProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
    _: c.UINT_PTR,
    ref_data: c.DWORD_PTR,
) callconv(.winapi) c.LRESULT {
    const self: *ProgressOverlay = @ptrFromInt(ref_data);
    switch (message) {
        c.WM_TIMER => {
            self.handleTimer(wparam);
            return 0;
        },
        c.WM_NCDESTROY => {
            if (self.hwnd == hwnd) self.hwnd = null;
            self.active_timer_id = 0;
            self.active_generation = 0;
        },
        else => {},
    }
    return c.DefSubclassProc(hwnd, message, wparam, lparam);
}

test "Win32 progress overlay maps states timers DPI and teardown" {
    const testing = std.testing;
    const Test = struct {
        fn changed(userdata: *anyopaque) void {
            const count: *usize = @ptrCast(@alignCast(userdata));
            count.* += 1;
        }
    };
    var common_controls: c.INITCOMMONCONTROLSEX = .{
        .dwSize = @sizeOf(c.INITCOMMONCONTROLSEX),
        .dwICC = c.ICC_PROGRESS_CLASS,
    };
    try testing.expect(c.InitCommonControlsEx(&common_controls) != 0);
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const static_class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const parent = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW | c.WS_EX_NOACTIVATE,
        static_class,
        null,
        c.WS_OVERLAPPEDWINDOW | c.WS_CLIPCHILDREN,
        -32_000,
        -32_000,
        320,
        200,
        null,
        null,
        instance,
        null,
    ) orelse return error.CreateTestParentFailed;
    defer _ = c.DestroyWindow(parent);
    _ = c.ShowWindow(parent, c.SW_SHOWNA);

    var changes: usize = 0;
    var overlay: ProgressOverlay = .{};
    try overlay.init(instance, parent, .{
        .userdata = &changes,
        .changed = Test.changed,
    });
    defer overlay.deinit();
    try testing.expect(!overlay.isVisible());

    overlay.set(.{ .state = .set, .progress = 140 }, true);
    try testing.expectEqual(@as(usize, 1), changes);
    try testing.expect(overlay.isVisible());
    try testing.expect(c.IsWindowVisible(overlay.hwnd) != 0);
    try testing.expectEqual(@as(c.LRESULT, 100), c.SendMessageW(
        overlay.hwnd,
        c.PBM_GETPOS,
        0,
        0,
    ));
    try testing.expectEqual(@as(c.LRESULT, c.PBST_NORMAL), c.SendMessageW(
        overlay.hwnd,
        c.PBM_GETSTATE,
        0,
        0,
    ));
    const stale_timer = overlay.timerId();
    try testing.expect(stale_timer != 0);

    overlay.set(.{ .state = .@"error", .progress = 42 }, true);
    const current_timer = overlay.timerId();
    try testing.expect(current_timer != 0 and current_timer != stale_timer);
    try testing.expectEqual(@as(c.LRESULT, c.PBST_ERROR), c.SendMessageW(
        overlay.hwnd,
        c.PBM_GETSTATE,
        0,
        0,
    ));
    overlay.handleTimer(stale_timer);
    try testing.expect(overlay.isVisible());

    overlay.set(.{ .state = .pause }, true);
    try testing.expectEqual(@as(u8, 42), overlay.model.position);
    try testing.expectEqual(@as(c.LRESULT, c.PBST_PAUSED), c.SendMessageW(
        overlay.hwnd,
        c.PBM_GETSTATE,
        0,
        0,
    ));

    overlay.set(.{ .state = .indeterminate }, true);
    try testing.expectEqual(ProgressModel.Kind.marquee_normal, overlay.model.kind);
    overlay.set(.{ .state = .@"error" }, true);
    try testing.expectEqual(ProgressModel.Kind.marquee_error, overlay.model.kind);

    overlay.layout(20);
    overlay.updateDpi(96);
    const height_96 = control_font.scale(overlay.dpi, 4);
    overlay.updateDpi(192);
    const height_192 = control_font.scale(overlay.dpi, 4);
    try testing.expect(height_192 > height_96);
    var rect_192: c.RECT = undefined;
    try testing.expect(c.GetWindowRect(overlay.hwnd, &rect_192) != 0);
    var parent_rect: c.RECT = undefined;
    try testing.expect(c.GetClientRect(parent, &parent_rect) != 0);
    try testing.expectEqual(
        @max(0, parent_rect.right - parent_rect.left - 20),
        rect_192.right - rect_192.left,
    );

    const expiry_timer = overlay.timerId();
    const changes_before_expiry = changes;
    overlay.handleTimer(expiry_timer);
    try testing.expectEqual(changes_before_expiry + 1, changes);
    try testing.expect(!overlay.isVisible());
    try testing.expect(c.IsWindowVisible(overlay.hwnd) == 0);
    try testing.expectEqual(@as(usize, 0), overlay.timerId());

    overlay.set(.{ .state = .set, .progress = 1 }, false);
    try testing.expect(!overlay.isVisible());
    overlay.set(.{ .state = .set, .progress = 1 }, true);
    overlay.set(.{ .state = .remove }, true);
    try testing.expect(!overlay.isVisible());
    try testing.expectEqual(@as(usize, 0), overlay.timerId());

    overlay.deinit();
    overlay.deinit();
    try testing.expect(overlay.hwnd == null);
}

test "Win32 progress overlay state is independent per Surface host" {
    const testing = std.testing;
    var common_controls: c.INITCOMMONCONTROLSEX = .{
        .dwSize = @sizeOf(c.INITCOMMONCONTROLSEX),
        .dwICC = c.ICC_PROGRESS_CLASS,
    };
    try testing.expect(c.InitCommonControlsEx(&common_controls) != 0);
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const static_class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const parent = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW | c.WS_EX_NOACTIVATE,
        static_class,
        null,
        c.WS_OVERLAPPEDWINDOW,
        -32_000,
        -32_000,
        200,
        100,
        null,
        null,
        instance,
        null,
    ) orelse return error.CreateTestParentFailed;
    defer _ = c.DestroyWindow(parent);

    var first: ProgressOverlay = .{};
    try first.init(instance, parent, null);
    defer first.deinit();
    var second: ProgressOverlay = .{};
    try second.init(instance, parent, null);
    defer second.deinit();
    first.set(.{ .state = .set, .progress = 10 }, true);
    second.set(.{ .state = .@"error", .progress = 90 }, true);
    first.clear();
    try testing.expect(!first.isVisible());
    try testing.expect(second.isVisible());
    try testing.expectEqual(@as(u8, 90), second.model.position);
}

test "Win32 progress overlay unwinds invalid parent" {
    const testing = std.testing;
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    var overlay: ProgressOverlay = .{};
    try testing.expectError(
        error.CreateProgressOverlayFailed,
        overlay.init(instance, @ptrFromInt(8), null),
    );
    overlay.deinit();
    try testing.expect(overlay.hwnd == null);
}
