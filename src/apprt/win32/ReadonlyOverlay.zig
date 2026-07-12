//! Native per-surface read-only indicator for the Win32 runtime.

const ReadonlyOverlay = @This();

const std = @import("std");
const apprt = @import("../../apprt.zig");
const c = @import("../../os/windows/c.zig").c;
const control_font = @import("ControlFont.zig");
const native = @import("native.zig");

const log = std.log.scoped(.win32);
const button_id: u16 = 3000;
const control_subclass_id: c.UINT_PTR = 1;

const button_text = std.unicode.utf8ToUtf16LeStringLiteral("Read-only");
const tooltip_text: [*:0]const u16 = tooltip: {
    @setEvalBranchQuota(2_000);
    break :tooltip std.unicode.utf8ToUtf16LeStringLiteral(
        "This terminal is in read-only mode. You can still view, select, and " ++
            "scroll through the content, but no input events will be sent to " ++
            "the running application.",
    );
};

pub const Callbacks = struct {
    userdata: *anyopaque,
    disable: *const fn (*anyopaque) void,
    focus_changed: ?*const fn (*anyopaque, bool, usize) void = null,
};

const Metrics = struct {
    margin: i32,
    width: i32,
    height: i32,
};

instance: c.HINSTANCE = null,
parent: c.HWND = null,
button: c.HWND = null,
tooltip: c.HWND = null,
tool_id: c.UINT_PTR = 0,
callbacks: Callbacks = undefined,
font: control_font.Message = .{},
dpi: c.UINT = c.USER_DEFAULT_SCREEN_DPI,
enabled: bool = false,
tooltip_registered: bool = false,
initialized: bool = false,

pub fn init(
    self: *ReadonlyOverlay,
    instance: c.HINSTANCE,
    parent: c.HWND,
    callbacks: Callbacks,
) !void {
    self.* = .{
        .instance = instance,
        .parent = parent,
        .callbacks = callbacks,
        .dpi = control_font.normalizeDpi(c.GetDpiForWindow(parent)),
    };
    errdefer self.deinit();

    self.button = c.CreateWindowExW(
        c.WS_EX_NOACTIVATE,
        std.unicode.utf8ToUtf16LeStringLiteral("BUTTON"),
        button_text,
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.BS_PUSHBUTTON,
        0,
        0,
        0,
        0,
        parent,
        controlMenu(button_id),
        instance,
        null,
    ) orelse return error.CreateReadonlyButtonFailed;
    self.tool_id = @intFromPtr(self.button);

    if (c.SetWindowSubclass(
        self.button,
        controlProc,
        control_subclass_id,
        @intFromPtr(self),
    ) == 0) return error.SetReadonlySubclassFailed;

    self.tooltip = c.CreateWindowExW(
        c.WS_EX_TOPMOST | c.WS_EX_NOACTIVATE,
        std.unicode.utf8ToUtf16LeStringLiteral("tooltips_class32"),
        null,
        c.WS_POPUP | c.TTS_ALWAYSTIP | c.TTS_NOPREFIX,
        0,
        0,
        0,
        0,
        parent,
        null,
        instance,
        null,
    ) orelse return error.CreateReadonlyTooltipFailed;

    var tool = self.toolInfo();
    if (c.SendMessageW(
        self.tooltip,
        c.TTM_ADDTOOLW,
        0,
        ptrLParam(&tool),
    ) == 0) return error.AddReadonlyTooltipToolFailed;
    self.tooltip_registered = true;
    _ = c.SendMessageW(
        self.tooltip,
        c.TTM_SETMAXTIPWIDTH,
        0,
        control_font.scale(self.dpi, 360),
    );

    try self.font.update(self.dpi, &.{self.button});
    self.initialized = true;
}

pub fn deinit(self: *ReadonlyOverlay) void {
    if (!self.initialized and self.button == null and self.tooltip == null) return;
    self.initialized = false;
    self.enabled = false;

    if (self.tooltip != null and c.IsWindow(self.tooltip) != 0) {
        if (self.tooltip_registered) {
            var tool = self.toolInfo();
            _ = c.SendMessageW(
                self.tooltip,
                c.TTM_DELTOOLW,
                0,
                ptrLParam(&tool),
            );
        }
        if (c.DestroyWindow(self.tooltip) == 0) {
            log.warn("unable to destroy read-only tooltip error={d}", .{
                c.GetLastError(),
            });
        }
    }
    self.tooltip = null;
    self.tooltip_registered = false;

    if (self.button != null and c.IsWindow(self.button) != 0) {
        _ = c.RemoveWindowSubclass(
            self.button,
            controlProc,
            control_subclass_id,
        );
        if (c.DestroyWindow(self.button) == 0) {
            log.warn("unable to destroy read-only button error={d}", .{
                c.GetLastError(),
            });
        }
    }
    self.button = null;
    self.font.deinit();
    self.* = .{};
}

pub fn set(self: *ReadonlyOverlay, value: apprt.action.Readonly) void {
    const enabled = value == .on;
    if (self.enabled == enabled) return;
    self.enabled = enabled;
    if (!enabled) _ = c.ShowWindow(self.button, c.SW_HIDE);
    self.layoutFromParent();
}

pub fn isEnabled(self: *const ReadonlyOverlay) bool {
    return self.enabled;
}

pub fn updateDpi(self: *ReadonlyOverlay, dpi_: c.UINT) !void {
    const dpi = control_font.normalizeDpi(dpi_);
    try self.font.update(dpi, &.{self.button});
    self.dpi = dpi;
    if (self.tooltip != null) {
        _ = c.SendMessageW(
            self.tooltip,
            c.TTM_SETMAXTIPWIDTH,
            0,
            control_font.scale(dpi, 360),
        );
    }
    self.layoutFromParent();
}

pub fn layout(
    self: *ReadonlyOverlay,
    parent_width: i32,
    parent_height: i32,
    dpi_: c.UINT,
    right_inset: i32,
    top_inset: i32,
) void {
    if (self.button == null) return;
    self.dpi = control_font.normalizeDpi(dpi_);
    if (!self.enabled or parent_width <= 0 or parent_height <= 0) {
        _ = c.ShowWindow(self.button, c.SW_HIDE);
        return;
    }

    const m = metrics(self.dpi);
    const right = @max(0, right_inset);
    const top = @max(0, top_inset);
    const available_width = @max(0, parent_width - m.margin * 2 - right);
    const available_height = @max(0, parent_height - m.margin * 2 - top);
    const width = @min(m.width, available_width);
    const height = @min(m.height, available_height);
    if (width <= 0 or height <= 0) {
        _ = c.ShowWindow(self.button, c.SW_HIDE);
        return;
    }

    const x = @max(m.margin, parent_width - right - m.margin - width);
    const y = m.margin + top;
    if (c.SetWindowPos(
        self.button,
        c.HWND_TOP,
        x,
        y,
        width,
        height,
        c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW,
    ) == 0) log.warn("unable to lay out read-only button error={d}", .{
        c.GetLastError(),
    });
}

pub fn handleCommand(
    self: *ReadonlyOverlay,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) bool {
    if (lowWord(wparam) != button_id or highWord(wparam) != c.BN_CLICKED or
        @as(usize, @bitCast(lparam)) != self.tool_id)
    {
        return false;
    }

    const callback = self.callbacks;
    callback.disable(callback.userdata);
    return true;
}

pub fn handleColor(
    self: *const ReadonlyOverlay,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) ?c.LRESULT {
    if (message != c.WM_CTLCOLORBTN or self.button == null or
        @as(usize, @bitCast(lparam)) != self.tool_id)
    {
        return null;
    }
    _ = native.setTextColorAddress(wparam, c.GetSysColor(c.COLOR_INFOTEXT));
    _ = native.setBkColorAddress(wparam, c.GetSysColor(c.COLOR_INFOBK));
    const brush = c.GetSysColorBrush(c.COLOR_INFOBK) orelse return null;
    return @bitCast(@intFromPtr(brush));
}

fn toolInfo(self: *const ReadonlyOverlay) c.TOOLINFOW {
    var tool: c.TOOLINFOW = std.mem.zeroes(c.TOOLINFOW);
    tool.cbSize = @sizeOf(c.TOOLINFOW);
    tool.uFlags = c.TTF_IDISHWND | c.TTF_SUBCLASS;
    tool.hwnd = self.parent;
    tool.uId = self.tool_id;
    tool.hinst = self.instance;
    tool.lpszText = @constCast(tooltip_text);
    return tool;
}

fn layoutFromParent(self: *ReadonlyOverlay) void {
    if (self.parent == null) return;
    var rect: c.RECT = undefined;
    if (c.GetClientRect(self.parent, &rect) == 0) return;
    self.layout(
        @max(0, rect.right - rect.left),
        @max(0, rect.bottom - rect.top),
        self.dpi,
        0,
        0,
    );
}

fn metrics(dpi: c.UINT) Metrics {
    return .{
        .margin = @max(1, control_font.scale(dpi, 8)),
        .width = @max(1, control_font.scale(dpi, 104)),
        .height = @max(1, control_font.scale(dpi, 30)),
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
    const self: *ReadonlyOverlay = @ptrFromInt(ref_data);
    switch (message) {
        c.WM_MOUSEACTIVATE => return c.MA_NOACTIVATE,
        c.WM_SETFOCUS, c.WM_KILLFOCUS => if (self.callbacks.focus_changed) |callback|
            callback(
                self.callbacks.userdata,
                message == c.WM_SETFOCUS,
                wparam,
            ),
        c.WM_NCDESTROY => if (self.button == hwnd) {
            self.button = null;
            self.tool_id = 0;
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

fn ptrLParam(pointer: anytype) c.LPARAM {
    return @bitCast(@intFromPtr(pointer));
}

fn noopDisable(_: *anyopaque) void {}

test "Win32 read-only overlay owns native button tooltip DPI and callback" {
    const testing = std.testing;
    const Test = struct {
        overlay: ?*ReadonlyOverlay = null,
        disables: usize = 0,
        destroy_on_disable: bool = false,

        fn disable(userdata: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.disables += 1;
            if (self.destroy_on_disable) {
                self.overlay.?.deinit();
            } else {
                self.overlay.?.set(.off);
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
                c.WM_CTLCOLORBTN => if (overlay.handleColor(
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

    var controls: c.INITCOMMONCONTROLSEX = .{
        .dwSize = @sizeOf(c.INITCOMMONCONTROLSEX),
        .dwICC = c.ICC_STANDARD_CLASSES,
    };
    try testing.expect(c.InitCommonControlsEx(&controls) != 0);
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const owner_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttyReadonlyOverlayOwnerTest",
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
        640,
        480,
        null,
        null,
        instance,
        &state,
    ) orelse return error.CreateTestOwnerFailed;
    defer _ = c.DestroyWindow(owner);
    _ = c.ShowWindow(owner, c.SW_SHOWNA);

    var overlay: ReadonlyOverlay = .{};
    try overlay.init(instance, owner, .{
        .userdata = &state,
        .disable = Test.disable,
    });
    state.overlay = &overlay;
    defer overlay.deinit();

    const button = overlay.button;
    const tooltip = overlay.tooltip;
    try testing.expect(c.IsWindow(button) != 0);
    try testing.expect(c.IsWindow(tooltip) != 0);
    try testing.expect(overlay.tooltip_registered);
    try testing.expect(c.IsWindowVisible(button) == 0);
    try testing.expectEqual(@as(c.LRESULT, c.MA_NOACTIVATE), c.SendMessageW(
        button,
        c.WM_MOUSEACTIVATE,
        0,
        0,
    ));

    var title: [64]u16 = undefined;
    const title_length = c.GetWindowTextW(button, &title, title.len);
    try testing.expect(title_length > 0);
    const title_utf8 = try std.unicode.utf16LeToUtf8Alloc(
        testing.allocator,
        title[0..@intCast(title_length)],
    );
    defer testing.allocator.free(title_utf8);
    try testing.expectEqualStrings("Read-only", title_utf8);
    const tooltip_utf8 = try std.unicode.utf16LeToUtf8Alloc(
        testing.allocator,
        std.mem.span(tooltip_text),
    );
    defer testing.allocator.free(tooltip_utf8);
    try testing.expectEqualStrings(
        "This terminal is in read-only mode. You can still view, select, and " ++
            "scroll through the content, but no input events will be sent to " ++
            "the running application.",
        tooltip_utf8,
    );

    overlay.set(.on);
    overlay.set(.on);
    try testing.expect(overlay.isEnabled());
    try testing.expect(c.IsWindowVisible(button) != 0);

    try overlay.updateDpi(96);
    const normal = try control_font.logFont(overlay.font.handle);
    overlay.layout(640, 480, 96, 20, 30);
    var normal_rect: c.RECT = undefined;
    try testing.expect(c.GetWindowRect(button, &normal_rect) != 0);
    try overlay.updateDpi(192);
    const scaled = try control_font.logFont(overlay.font.handle);
    overlay.layout(640, 480, 192, 20, 30);
    var scaled_rect: c.RECT = undefined;
    try testing.expect(c.GetWindowRect(button, &scaled_rect) != 0);
    try testing.expect(@abs(scaled.lfHeight) > @abs(normal.lfHeight));
    try testing.expect(
        scaled_rect.right - scaled_rect.left > normal_rect.right - normal_rect.left,
    );

    _ = c.SendMessageW(button, c.BM_CLICK, 0, 0);
    try testing.expectEqual(@as(usize, 1), state.disables);
    try testing.expect(!overlay.isEnabled());
    try testing.expect(c.IsWindowVisible(button) == 0);

    overlay.set(.on);
    overlay.layout(1, 1, 96, 0, 0);
    try testing.expect(c.IsWindowVisible(button) == 0);
    overlay.layout(640, 480, 96, 0, 0);
    try testing.expect(c.IsWindowVisible(button) != 0);

    state.destroy_on_disable = true;
    _ = c.SendMessageW(button, c.BM_CLICK, 0, 0);
    try testing.expectEqual(@as(usize, 2), state.disables);
    try testing.expect(!overlay.initialized);
    try testing.expect(c.IsWindow(button) == 0);
    try testing.expect(c.IsWindow(tooltip) == 0);
}

test "Win32 read-only overlay unwinds a failed native initialization" {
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
    var overlay: ReadonlyOverlay = .{};
    try testing.expectError(
        error.CreateReadonlyButtonFailed,
        overlay.init(instance, stale_parent, .{
            .userdata = &userdata,
            .disable = noopDisable,
        }),
    );
    try testing.expect(!overlay.initialized);
    try testing.expectEqual(@as(c.HWND, null), overlay.button);
    try testing.expectEqual(@as(c.HWND, null), overlay.tooltip);
    overlay.deinit();
}
