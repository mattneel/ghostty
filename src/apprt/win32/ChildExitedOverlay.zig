//! Native per-surface child-process exit banner for the Win32 runtime.

const ChildExitedOverlay = @This();

const std = @import("std");
const c = @import("../../os/windows/c.zig").c;
const ChildExitedModel = @import("ChildExitedModel.zig");
const control_font = @import("ControlFont.zig");
const native = @import("native.zig");

const log = std.log.scoped(.win32);
const message_id: u16 = 3008;
const close_id: u16 = 3016;
const control_subclass_id: c.UINT_PTR = 1;

pub const Callbacks = struct {
    userdata: *anyopaque,
    close: *const fn (*anyopaque) void,
    focus_changed: ?*const fn (*anyopaque, bool, usize) void = null,
};

const Metrics = struct {
    margin: i32,
    spacing: i32,
    height: i32,
    close_width: i32,
};

alloc: std.mem.Allocator = undefined,
instance: c.HINSTANCE = null,
parent: c.HWND = null,
message: c.HWND = null,
close_button: c.HWND = null,
callbacks: Callbacks = undefined,
font: control_font.Message = .{},
model: ChildExitedModel = .{},
dpi: c.UINT = c.USER_DEFAULT_SCREEN_DPI,
visible: bool = false,
close_dispatched: bool = false,
initialized: bool = false,

pub fn init(
    self: *ChildExitedOverlay,
    alloc: std.mem.Allocator,
    instance: c.HINSTANCE,
    parent: c.HWND,
    callbacks: Callbacks,
) !void {
    self.* = .{
        .alloc = alloc,
        .instance = instance,
        .parent = parent,
        .callbacks = callbacks,
        .dpi = control_font.normalizeDpi(c.GetDpiForWindow(parent)),
    };
    errdefer self.deinit();

    self.message = c.CreateWindowExW(
        c.WS_EX_NOACTIVATE,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.WS_BORDER | c.SS_LEFT |
            c.SS_CENTERIMAGE | c.SS_ENDELLIPSIS | c.SS_NOPREFIX,
        0,
        0,
        0,
        0,
        parent,
        controlMenu(message_id),
        instance,
        null,
    ) orelse return error.CreateChildExitedMessageFailed;

    self.close_button = c.CreateWindowExW(
        c.WS_EX_NOACTIVATE,
        std.unicode.utf8ToUtf16LeStringLiteral("BUTTON"),
        std.unicode.utf8ToUtf16LeStringLiteral("Close"),
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.BS_PUSHBUTTON,
        0,
        0,
        0,
        0,
        parent,
        controlMenu(close_id),
        instance,
        null,
    ) orelse return error.CreateChildExitedCloseFailed;

    for (self.controls()) |control| {
        if (c.SetWindowSubclass(
            control,
            controlProc,
            control_subclass_id,
            @intFromPtr(self),
        ) == 0) return error.SetChildExitedSubclassFailed;
    }

    try self.font.update(self.dpi, &self.controls());
    self.initialized = true;
}

pub fn deinit(self: *ChildExitedOverlay) void {
    if (!self.initialized and self.message == null and self.close_button == null)
        return;
    self.initialized = false;
    self.visible = false;

    for (self.controls()) |control| {
        if (control == null or c.IsWindow(control) == 0) continue;
        _ = c.RemoveWindowSubclass(control, controlProc, control_subclass_id);
        if (c.DestroyWindow(control) == 0) {
            log.warn("unable to destroy child-exit control error={d}", .{
                c.GetLastError(),
            });
        }
    }
    self.message = null;
    self.close_button = null;
    self.font.deinit();
    self.model.clear();
    self.* = .{};
}

pub fn show(
    self: *ChildExitedOverlay,
    info: ChildExitedModel.Info,
) !void {
    var replacement: ChildExitedModel = .{};
    replacement.set(info);
    var text: std.Io.Writer.Allocating = .init(self.alloc);
    defer text.deinit();
    if (!try replacement.format(&text.writer)) return error.EmptyChildExitedState;
    const utf16 = try std.unicode.utf8ToUtf16LeAllocZ(
        self.alloc,
        text.written(),
    );
    defer self.alloc.free(utf16);
    if (c.SetWindowTextW(self.message, utf16.ptr) == 0)
        return error.SetChildExitedTextFailed;

    self.model = replacement;
    self.visible = true;
    self.close_dispatched = false;
    _ = c.EnableWindow(self.close_button, 1);
    self.layoutFromParent();
}

pub fn clear(self: *ChildExitedOverlay) void {
    self.visible = false;
    self.close_dispatched = false;
    self.model.clear();
    if (self.message != null) {
        _ = c.SetWindowTextW(self.message, null);
        _ = c.ShowWindow(self.message, c.SW_HIDE);
    }
    if (self.close_button != null) _ = c.ShowWindow(self.close_button, c.SW_HIDE);
}

pub fn isVisible(self: *const ChildExitedOverlay) bool {
    return self.visible;
}

pub fn updateDpi(self: *ChildExitedOverlay, dpi_: c.UINT) !void {
    const dpi = control_font.normalizeDpi(dpi_);
    try self.font.update(dpi, &self.controls());
    self.dpi = dpi;
    self.layoutFromParent();
}

pub fn layout(
    self: *ChildExitedOverlay,
    parent_width: i32,
    parent_height: i32,
    dpi_: c.UINT,
    right_inset: i32,
) void {
    if (self.message == null or self.close_button == null) return;
    self.dpi = control_font.normalizeDpi(dpi_);
    if (!self.visible or parent_width <= 0 or parent_height <= 0) {
        self.hideControls();
        return;
    }

    const m = metrics(self.dpi);
    const right = @max(0, right_inset);
    const available_width = @max(0, parent_width - m.margin * 2 - right);
    const available_height = @max(0, parent_height - m.margin * 2);
    const height = @min(m.height, available_height);
    const close_width = @min(m.close_width, available_width);
    const message_width = @max(0, available_width - close_width - m.spacing);
    if (height <= 0 or close_width <= 0 or message_width <= 0) {
        self.hideControls();
        return;
    }

    const x = m.margin;
    const y = @max(m.margin, parent_height - m.margin - height);
    if (c.SetWindowPos(
        self.message,
        c.HWND_TOP,
        x,
        y,
        message_width,
        height,
        c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW,
    ) == 0) log.warn("unable to lay out child-exit message error={d}", .{
        c.GetLastError(),
    });
    if (c.SetWindowPos(
        self.close_button,
        c.HWND_TOP,
        x + message_width + m.spacing,
        y,
        close_width,
        height,
        c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW,
    ) == 0) log.warn("unable to lay out child-exit close button error={d}", .{
        c.GetLastError(),
    });
}

pub fn reservedBottomHeight(self: *const ChildExitedOverlay, dpi_: c.UINT) i32 {
    if (!self.visible) return 0;
    const m = metrics(control_font.normalizeDpi(dpi_));
    return m.margin + m.height;
}

pub fn handleCommand(
    self: *ChildExitedOverlay,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) bool {
    if (lowWord(wparam) != close_id or highWord(wparam) != c.BN_CLICKED or
        self.close_button == null or
        @as(usize, @bitCast(lparam)) != @intFromPtr(self.close_button))
    {
        return false;
    }
    if (self.close_dispatched) return true;
    self.close_dispatched = true;
    _ = c.EnableWindow(self.close_button, 0);
    const callback = self.callbacks;
    callback.close(callback.userdata);
    return true;
}

pub fn handleColor(
    self: *const ChildExitedOverlay,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) ?c.LRESULT {
    if (message != c.WM_CTLCOLORSTATIC or self.message == null or
        @as(usize, @bitCast(lparam)) != @intFromPtr(self.message))
    {
        return null;
    }
    const level = self.model.level() orelse return null;
    const text_color: c_int = switch (level) {
        .success => c.COLOR_INFOTEXT,
        .failure => c.COLOR_HIGHLIGHTTEXT,
    };
    const background_color: c_int = switch (level) {
        .success => c.COLOR_INFOBK,
        .failure => c.COLOR_HIGHLIGHT,
    };
    _ = native.setTextColorAddress(wparam, c.GetSysColor(text_color));
    _ = native.setBkColorAddress(wparam, c.GetSysColor(background_color));
    const brush = c.GetSysColorBrush(background_color) orelse return null;
    return @bitCast(@intFromPtr(brush));
}

fn controls(self: *const ChildExitedOverlay) [2]c.HWND {
    return .{ self.message, self.close_button };
}

fn hideControls(self: *ChildExitedOverlay) void {
    _ = c.ShowWindow(self.message, c.SW_HIDE);
    _ = c.ShowWindow(self.close_button, c.SW_HIDE);
}

fn layoutFromParent(self: *ChildExitedOverlay) void {
    if (self.parent == null) return;
    var rect: c.RECT = undefined;
    if (c.GetClientRect(self.parent, &rect) == 0) return;
    self.layout(
        @max(0, rect.right - rect.left),
        @max(0, rect.bottom - rect.top),
        self.dpi,
        0,
    );
}

fn metrics(dpi: c.UINT) Metrics {
    return .{
        .margin = @max(1, control_font.scale(dpi, 8)),
        .spacing = @max(1, control_font.scale(dpi, 6)),
        .height = @max(1, control_font.scale(dpi, 36)),
        .close_width = @max(1, control_font.scale(dpi, 72)),
    };
}

fn controlProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
    _: c.UINT_PTR,
    ref_data: c.DWORD_PTR,
) callconv(.winapi) c.LRESULT {
    const self: *ChildExitedOverlay = @ptrFromInt(ref_data);
    switch (message) {
        c.WM_MOUSEACTIVATE => return c.MA_NOACTIVATE,
        c.WM_SETFOCUS, c.WM_KILLFOCUS => if (self.callbacks.focus_changed) |callback|
            callback(
                self.callbacks.userdata,
                message == c.WM_SETFOCUS,
                wparam,
            ),
        c.WM_NCDESTROY => {
            if (self.message == hwnd) self.message = null;
            if (self.close_button == hwnd) self.close_button = null;
        },
        else => {},
    }
    return c.DefSubclassProc(hwnd, message, wparam, lparam);
}

fn lowWord(value: c.WPARAM) u16 {
    return @truncate(value);
}

fn highWord(value: c.WPARAM) u16 {
    return @truncate(value >> 16);
}

fn controlMenu(id: u16) c.HMENU {
    return @ptrFromInt(@as(usize, id));
}

fn noopClose(_: *anyopaque) void {}

fn windowText(
    alloc: std.mem.Allocator,
    hwnd: c.HWND,
) ![]u8 {
    const length = c.GetWindowTextLengthW(hwnd);
    if (length < 0) return error.GetWindowTextLengthFailed;
    const units = try alloc.alloc(u16, @as(usize, @intCast(length)) + 1);
    defer alloc.free(units);
    const copied = c.GetWindowTextW(hwnd, units.ptr, @intCast(units.len));
    if (copied < 0) return error.GetWindowTextFailed;
    return try std.unicode.utf16LeToUtf8Alloc(alloc, units[0..@intCast(copied)]);
}

test "Win32 child exited overlay owns native text colors DPI and close" {
    const testing = std.testing;
    const Test = struct {
        overlay: ?*ChildExitedOverlay = null,
        closes: usize = 0,
        destroy_on_close: bool = false,

        fn close(userdata: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.closes += 1;
            if (self.destroy_on_close) {
                self.overlay.?.deinit();
            } else {
                self.overlay.?.clear();
            }
        }

        fn ownerProc(
            hwnd: c.HWND,
            message: c.UINT,
            wparam: c.WPARAM,
            lparam: c.LPARAM,
        ) callconv(.winapi) c.LRESULT {
            const self: ?*@This() = if (message == c.WM_NCCREATE) create: {
                const create_struct: *const c.CREATESTRUCTW = @ptrFromInt(
                    @as(usize, @bitCast(lparam)),
                );
                const parameter = create_struct.lpCreateParams orelse return 0;
                const ptr: *@This() = @ptrCast(@alignCast(parameter));
                _ = c.SetWindowLongPtrW(
                    hwnd,
                    c.GWLP_USERDATA,
                    @bitCast(@intFromPtr(ptr)),
                );
                break :create ptr;
            } else existing: {
                const value = c.GetWindowLongPtrW(hwnd, c.GWLP_USERDATA);
                if (value == 0) break :existing null;
                break :existing @ptrFromInt(@as(usize, @bitCast(value)));
            };
            const state = self orelse
                return c.DefWindowProcW(hwnd, message, wparam, lparam);
            if (state.overlay) |overlay| switch (message) {
                c.WM_COMMAND => if (overlay.handleCommand(wparam, lparam)) return 0,
                c.WM_CTLCOLORSTATIC => if (overlay.handleColor(
                    message,
                    wparam,
                    lparam,
                )) |result| return result,
                else => {},
            };
            if (message == c.WM_NCDESTROY) {
                _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            }
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        }
    };

    var common_controls: c.INITCOMMONCONTROLSEX = .{
        .dwSize = @sizeOf(c.INITCOMMONCONTROLSEX),
        .dwICC = c.ICC_STANDARD_CLASSES,
    };
    try testing.expect(c.InitCommonControlsEx(&common_controls) != 0);
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const owner_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttyChildExitedOverlayOwnerTest",
    );
    const owner_wc: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = Test.ownerProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = c.GetSysColorBrush(c.COLOR_WINDOW),
        .lpszMenuName = null,
        .lpszClassName = owner_class,
        .hIconSm = null,
    };
    try testing.expect(c.RegisterClassExW(&owner_wc) != 0);
    defer _ = c.UnregisterClassW(owner_class, instance);

    var state: Test = .{};
    const owner = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW,
        owner_class,
        null,
        c.WS_OVERLAPPEDWINDOW | c.WS_CLIPCHILDREN,
        -32_000,
        -32_000,
        720,
        480,
        null,
        null,
        instance,
        &state,
    ) orelse return error.CreateTestOwnerFailed;
    defer _ = c.DestroyWindow(owner);
    _ = c.ShowWindow(owner, c.SW_SHOWNA);

    var overlay: ChildExitedOverlay = .{};
    try overlay.init(testing.allocator, instance, owner, .{
        .userdata = &state,
        .close = Test.close,
    });
    state.overlay = &overlay;
    defer overlay.deinit();

    const message = overlay.message;
    const close_button = overlay.close_button;
    try testing.expect(c.IsWindowVisible(message) == 0);
    try testing.expect(c.IsWindowVisible(close_button) == 0);
    try testing.expectEqual(@as(i32, 0), overlay.reservedBottomHeight(96));
    try testing.expectEqual(@as(c.LRESULT, c.MA_NOACTIVATE), c.SendMessageW(
        close_button,
        c.WM_MOUSEACTIVATE,
        0,
        0,
    ));

    try overlay.show(.{ .exit_code = 0, .runtime_ms = 10_000 });
    try testing.expect(overlay.isVisible());
    try testing.expect(c.IsWindowVisible(message) != 0);
    try testing.expect(c.IsWindowVisible(close_button) != 0);
    try testing.expect(overlay.reservedBottomHeight(96) > 0);
    const success = try windowText(testing.allocator, message);
    defer testing.allocator.free(success);
    try testing.expectEqualStrings(
        "Command succeeded. Press any key to close the terminal.",
        success,
    );

    const dc = c.GetDC(message) orelse return error.GetTestDcFailed;
    defer _ = c.ReleaseDC(message, dc);
    const success_brush = c.GetSysColorBrush(c.COLOR_INFOBK) orelse
        return error.GetTestBrushFailed;
    try testing.expectEqual(@as(?c.LRESULT, @bitCast(@intFromPtr(success_brush))), overlay.handleColor(
        c.WM_CTLCOLORSTATIC,
        @intFromPtr(dc),
        @bitCast(@as(isize, @intCast(@intFromPtr(message)))),
    ));

    try overlay.updateDpi(96);
    const normal = try control_font.logFont(overlay.font.handle);
    overlay.layout(720, 480, 96, 24);
    var normal_rect: c.RECT = undefined;
    try testing.expect(c.GetWindowRect(message, &normal_rect) != 0);
    try overlay.updateDpi(192);
    const scaled = try control_font.logFont(overlay.font.handle);
    overlay.layout(720, 480, 192, 24);
    var scaled_rect: c.RECT = undefined;
    try testing.expect(c.GetWindowRect(message, &scaled_rect) != 0);
    try testing.expect(@abs(scaled.lfHeight) > @abs(normal.lfHeight));
    try testing.expect(
        scaled_rect.bottom - scaled_rect.top > normal_rect.bottom - normal_rect.top,
    );

    try overlay.show(.{ .exit_code = 7, .runtime_ms = 1234 });
    const failure = try windowText(testing.allocator, message);
    defer testing.allocator.free(failure);
    try testing.expectEqualStrings(
        "Command failed with exit code 7 after 1.234 s. " ++
            "Press any key to close the terminal.",
        failure,
    );
    try testing.expectEqual(ChildExitedModel.Level.failure, overlay.model.level().?);
    const failure_brush = c.GetSysColorBrush(c.COLOR_HIGHLIGHT) orelse
        return error.GetTestBrushFailed;
    try testing.expectEqual(@as(?c.LRESULT, @bitCast(@intFromPtr(failure_brush))), overlay.handleColor(
        c.WM_CTLCOLORSTATIC,
        @intFromPtr(dc),
        @bitCast(@as(isize, @intCast(@intFromPtr(message)))),
    ));

    _ = c.SendMessageW(close_button, c.BM_CLICK, 0, 0);
    try testing.expectEqual(@as(usize, 1), state.closes);
    try testing.expect(!overlay.isVisible());
    try testing.expect(c.IsWindowVisible(message) == 0);
    try testing.expect(c.IsWindowVisible(close_button) == 0);

    try overlay.show(.{ .exit_code = 0xc000_0005, .runtime_ms = 42 });
    const status = try windowText(testing.allocator, message);
    defer testing.allocator.free(status);
    try testing.expect(std.mem.indexOf(u8, status, "0xC0000005") != null);
    overlay.layout(1, 1, 96, 0);
    try testing.expect(c.IsWindowVisible(message) == 0);
    try testing.expect(c.IsWindowVisible(close_button) == 0);
    overlay.layout(720, 480, 96, 0);
    try testing.expect(c.IsWindowVisible(message) != 0);

    state.destroy_on_close = true;
    _ = c.SendMessageW(close_button, c.BM_CLICK, 0, 0);
    try testing.expectEqual(@as(usize, 2), state.closes);
    try testing.expect(!overlay.initialized);
    try testing.expect(c.IsWindow(message) == 0);
    try testing.expect(c.IsWindow(close_button) == 0);
}

test "Win32 child exited overlay unwinds a failed native initialization" {
    const testing = std.testing;
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const stale_parent = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        null,
        c.WS_OVERLAPPED,
        -32_000,
        -32_000,
        1,
        1,
        null,
        null,
        instance,
        null,
    ) orelse return error.CreateTestOwnerFailed;
    try testing.expect(c.DestroyWindow(stale_parent) != 0);

    var userdata: u8 = 0;
    var overlay: ChildExitedOverlay = .{};
    try testing.expectError(
        error.CreateChildExitedMessageFailed,
        overlay.init(testing.allocator, instance, stale_parent, .{
            .userdata = &userdata,
            .close = noopClose,
        }),
    );
    try testing.expect(!overlay.initialized);
    try testing.expectEqual(@as(c.HWND, null), overlay.message);
    try testing.expectEqual(@as(c.HWND, null), overlay.close_button);
    overlay.deinit();
}
