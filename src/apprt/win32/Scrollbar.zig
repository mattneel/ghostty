//! Native vertical scrollbar for one Win32 terminal surface host.

const Scrollbar = @This();

const std = @import("std");
const terminal = @import("../../terminal/main.zig");
const c = @import("../../os/windows/c.zig").c;
const control_font = @import("ControlFont.zig");
const Model = @import("ScrollbarModel.zig");

const log = std.log.scoped(.win32);
const subclass_id: c.UINT_PTR = 1;

pub const Callbacks = struct {
    userdata: *anyopaque,
    scroll_to_row: *const fn (*anyopaque, usize) void,
    focus_changed: *const fn (*anyopaque, bool, usize) void,
};

parent: c.HWND = null,
hwnd: c.HWND = null,
callbacks: Callbacks = undefined,
model: Model = .{},
enabled: bool = true,
visible: bool = false,
last_sent_row: ?usize = null,
initialized: bool = false,

pub fn init(
    self: *Scrollbar,
    instance: c.HINSTANCE,
    parent: c.HWND,
    enabled: bool,
    callbacks: Callbacks,
) !void {
    self.* = .{
        .parent = parent,
        .callbacks = callbacks,
        .enabled = enabled,
    };
    const scrollbar_class = std.unicode.utf8ToUtf16LeStringLiteral("SCROLLBAR");
    const hwnd = c.CreateWindowExW(
        0,
        scrollbar_class,
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.SBS_VERT,
        0,
        0,
        0,
        0,
        parent,
        null,
        instance,
        null,
    ) orelse return error.CreateScrollbarFailed;
    self.hwnd = hwnd;
    errdefer {
        _ = c.DestroyWindow(hwnd);
        self.hwnd = null;
    }
    if (c.SetWindowSubclass(
        hwnd,
        controlProc,
        subclass_id,
        @intFromPtr(self),
    ) == 0) return error.SetScrollbarSubclassFailed;
    self.initialized = true;
    self.applyNative();
}

pub fn deinit(self: *Scrollbar) void {
    if (!self.initialized and self.hwnd == null) return;
    self.initialized = false;
    if (self.hwnd != null and c.IsWindow(self.hwnd) != 0) {
        _ = c.RemoveWindowSubclass(self.hwnd, controlProc, subclass_id);
        if (c.DestroyWindow(self.hwnd) == 0) {
            log.warn("unable to destroy native scrollbar error={d}", .{c.GetLastError()});
        }
    }
    self.* = .{};
}

pub fn setState(self: *Scrollbar, state: terminal.Scrollbar) void {
    if (!self.initialized) return;
    self.model.set(.{
        .total = state.total,
        .offset = state.offset,
        .len = state.len,
    });
    self.last_sent_row = null;
    self.applyNative();
}

pub fn setEnabled(self: *Scrollbar, enabled: bool) void {
    self.enabled = enabled;
}

pub fn layout(self: *Scrollbar, width: i32, height: i32, dpi: c.UINT) void {
    if (!self.initialized or self.hwnd == null) return;
    const show = self.enabled and self.model.isScrollable() and
        width > 0 and height > 0;
    self.visible = show;
    if (!show) {
        _ = c.ShowWindow(self.hwnd, c.SW_HIDE);
        return;
    }

    const scrollbar_width = widthForDpi(dpi);
    if (c.SetWindowPos(
        self.hwnd,
        null,
        @max(0, width - scrollbar_width),
        0,
        @min(width, scrollbar_width),
        height,
        c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW,
    ) == 0) log.warn("unable to lay out native scrollbar error={d}", .{
        c.GetLastError(),
    });
}

pub fn gutterWidth(self: *const Scrollbar, dpi: c.UINT) i32 {
    return if (self.visible) widthForDpi(dpi) else 0;
}

pub fn handleScroll(
    self: *Scrollbar,
    wparam: c.WPARAM,
    control: usize,
) bool {
    if (!self.initialized or control != @intFromPtr(self.hwnd)) return false;
    const request: c.UINT = @truncate(wparam);
    const command: Model.Command = switch (request) {
        c.SB_LINEUP => .line_up,
        c.SB_LINEDOWN => .line_down,
        c.SB_PAGEUP => .page_up,
        c.SB_PAGEDOWN => .page_down,
        c.SB_TOP => .top,
        c.SB_BOTTOM => .bottom,
        c.SB_THUMBTRACK, c.SB_THUMBPOSITION => thumb: {
            var info: c.SCROLLINFO = std.mem.zeroes(c.SCROLLINFO);
            info.cbSize = @sizeOf(c.SCROLLINFO);
            info.fMask = c.SIF_TRACKPOS | c.SIF_POS;
            if (c.GetScrollInfo(self.hwnd, c.SB_CTL, &info) == 0) {
                log.warn("unable to read scrollbar track position error={d}", .{
                    c.GetLastError(),
                });
                return true;
            }
            break :thumb .{ .thumb = info.nTrackPos };
        },
        c.SB_ENDSCROLL => return true,
        else => return false,
    };

    const row = self.model.target(command);
    if (row == self.model.state.offset or self.last_sent_row == row) return true;
    self.model.setOffset(row);
    self.last_sent_row = row;
    self.applyNative();
    self.callbacks.scroll_to_row(self.callbacks.userdata, row);
    return true;
}

fn applyNative(self: *Scrollbar) void {
    if (self.hwnd == null) return;
    const native = self.model.native();
    var info: c.SCROLLINFO = std.mem.zeroes(c.SCROLLINFO);
    info.cbSize = @sizeOf(c.SCROLLINFO);
    info.fMask = c.SIF_RANGE | c.SIF_PAGE | c.SIF_POS;
    info.nMin = native.minimum;
    info.nMax = native.maximum;
    info.nPage = native.page;
    info.nPos = native.position;
    _ = c.SetScrollInfo(self.hwnd, c.SB_CTL, &info, 1);
}

fn widthForDpi(dpi: c.UINT) i32 {
    return @max(1, c.GetSystemMetricsForDpi(
        c.SM_CXVSCROLL,
        control_font.normalizeDpi(dpi),
    ));
}

fn controlProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
    _: c.UINT_PTR,
    ref_data: c.DWORD_PTR,
) callconv(.winapi) c.LRESULT {
    const self: *Scrollbar = @ptrFromInt(ref_data);
    switch (message) {
        c.WM_SETFOCUS => self.callbacks.focus_changed(
            self.callbacks.userdata,
            true,
            0,
        ),
        c.WM_KILLFOCUS => self.callbacks.focus_changed(
            self.callbacks.userdata,
            false,
            wparam,
        ),
        c.WM_NCDESTROY => self.hwnd = null,
        else => {},
    }
    return c.DefSubclassProc(hwnd, message, wparam, lparam);
}

test "Win32 scrollbar applies native state without feedback" {
    const testing = std.testing;
    const Test = struct {
        rows: [8]usize = undefined,
        row_count: usize = 0,
        focus_count: usize = 0,

        fn scrollToRow(userdata: *anyopaque, row: usize) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.rows[self.row_count] = row;
            self.row_count += 1;
        }

        fn focusChanged(_: *anyopaque, _: bool, _: usize) void {}

        fn windowProc(
            hwnd: c.HWND,
            message: c.UINT,
            wparam: c.WPARAM,
            lparam: c.LPARAM,
        ) callconv(.winapi) c.LRESULT {
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        }

        fn visibleStyle(hwnd: c.HWND) bool {
            const style: c.DWORD = @truncate(@as(usize, @bitCast(
                c.GetWindowLongPtrW(hwnd, c.GWL_STYLE),
            )));
            return style & c.WS_VISIBLE != 0;
        }
    };

    var controls: c.INITCOMMONCONTROLSEX = .{
        .dwSize = @sizeOf(c.INITCOMMONCONTROLSEX),
        .dwICC = c.ICC_STANDARD_CLASSES,
    };
    try testing.expect(c.InitCommonControlsEx(&controls) != 0);
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const parent_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttyScrollbarParentTest",
    );
    const wc: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = Test.windowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = parent_class,
        .hIconSm = null,
    };
    try testing.expect(c.RegisterClassExW(&wc) != 0);
    defer _ = c.UnregisterClassW(parent_class, instance);
    const parent = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW,
        parent_class,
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
    ) orelse return error.CreateTestWindowFailed;
    defer _ = c.DestroyWindow(parent);

    const static_class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const renderer = c.CreateWindowExW(
        0,
        static_class,
        null,
        c.WS_CHILD,
        0,
        0,
        320,
        200,
        parent,
        null,
        instance,
        null,
    ) orelse return error.CreateTestRendererFailed;

    var state: Test = .{};
    var scrollbar: Scrollbar = .{};
    try scrollbar.init(instance, parent, true, .{
        .userdata = &state,
        .scroll_to_row = Test.scrollToRow,
        .focus_changed = Test.focusChanged,
    });
    defer scrollbar.deinit();
    scrollbar.setState(.{ .total = 100, .offset = 20, .len = 10 });
    try testing.expectEqual(@as(usize, 0), state.row_count);
    scrollbar.layout(320, 200, 96);
    try testing.expect(scrollbar.visible);
    try testing.expect(Test.visibleStyle(scrollbar.hwnd));
    try testing.expectEqual(parent, c.GetParent(scrollbar.hwnd));

    var info: c.SCROLLINFO = std.mem.zeroes(c.SCROLLINFO);
    info.cbSize = @sizeOf(c.SCROLLINFO);
    info.fMask = c.SIF_ALL;
    try testing.expect(c.GetScrollInfo(scrollbar.hwnd, c.SB_CTL, &info) != 0);
    try testing.expectEqual(@as(c.INT, 99), info.nMax);
    try testing.expectEqual(@as(c.UINT, 10), info.nPage);
    try testing.expectEqual(@as(c.INT, 20), info.nPos);

    try testing.expect(scrollbar.handleScroll(c.SB_LINEDOWN, @intFromPtr(scrollbar.hwnd)));
    try testing.expectEqual(@as(usize, 1), state.row_count);
    try testing.expectEqual(@as(usize, 21), state.rows[0]);
    try testing.expectEqual(@as(usize, 21), scrollbar.model.state.offset);

    scrollbar.setState(.{ .total = 100, .offset = 0, .len = 10 });
    try testing.expect(scrollbar.handleScroll(c.SB_TOP, @intFromPtr(scrollbar.hwnd)));
    try testing.expectEqual(@as(usize, 1), state.row_count);

    var renderer_rect: c.RECT = undefined;
    try testing.expect(c.GetClientRect(renderer, &renderer_rect) != 0);
    try testing.expectEqual(@as(c.LONG, 320), renderer_rect.right);
    try testing.expectEqual(@as(c.LONG, 200), renderer_rect.bottom);

    scrollbar.setEnabled(false);
    scrollbar.layout(320, 200, 96);
    try testing.expect(!scrollbar.visible);
    try testing.expect(!Test.visibleStyle(scrollbar.hwnd));
}
