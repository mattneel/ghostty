//! Native per-surface indicator for active key tables and key sequences.

const KeyStateOverlay = @This();

const std = @import("std");
const apprt = @import("../../apprt.zig");
const c = @import("../../os/windows/c.zig").c;
const control_font = @import("ControlFont.zig");
const KeyLabel = @import("KeyLabel.zig");
const KeyStateModel = @import("KeyStateModel.zig");
const native = @import("native.zig");

const log = std.log.scoped(.win32);
const subclass_id: c.UINT_PTR = 1;

pub const Position = enum { top, bottom };

const Drag = struct {
    pointer_y: i32,
    origin_y: i32,
};

const Metrics = struct {
    margin: i32,
    horizontal_padding: i32,
    vertical_padding: i32,
    minimum_height: i32,
};

alloc: std.mem.Allocator = undefined,
parent: c.HWND = null,
hwnd: c.HWND = null,
font: control_font.Message = .{},
model: KeyStateModel = .{},
position: Position = .bottom,
dpi: c.UINT = c.USER_DEFAULT_SCREEN_DPI,
bottom_inset: i32 = 0,
text_width: i32 = 0,
text_height: i32 = 0,
drag: ?Drag = null,
initialized: bool = false,

pub fn init(
    self: *KeyStateOverlay,
    alloc: std.mem.Allocator,
    instance: c.HINSTANCE,
    parent: c.HWND,
) !void {
    self.* = .{
        .alloc = alloc,
        .parent = parent,
        .dpi = control_font.normalizeDpi(c.GetDpiForWindow(parent)),
    };
    errdefer self.deinit();

    self.hwnd = c.CreateWindowExW(
        c.WS_EX_NOACTIVATE,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.SS_CENTER | c.SS_CENTERIMAGE |
            c.SS_ENDELLIPSIS | c.SS_NOPREFIX | c.SS_NOTIFY | c.WS_BORDER,
        0,
        0,
        0,
        0,
        parent,
        null,
        instance,
        null,
    ) orelse return error.CreateKeyStateIndicatorFailed;

    if (c.SetWindowSubclass(
        self.hwnd,
        controlProc,
        subclass_id,
        @intFromPtr(self),
    ) == 0) return error.SetKeyStateSubclassFailed;

    try self.font.update(self.dpi, &.{self.hwnd});
    self.initialized = true;
}

pub fn deinit(self: *KeyStateOverlay) void {
    if (!self.initialized and self.hwnd == null) return;
    self.initialized = false;
    self.drag = null;
    if (self.hwnd != null and c.GetCapture() == self.hwnd) _ = c.ReleaseCapture();
    if (self.hwnd != null and c.IsWindow(self.hwnd) != 0) {
        _ = c.RemoveWindowSubclass(self.hwnd, controlProc, subclass_id);
        if (c.DestroyWindow(self.hwnd) == 0) {
            log.warn("unable to destroy key-state indicator error={d}", .{
                c.GetLastError(),
            });
        }
    }
    self.hwnd = null;
    self.font.deinit();
    self.model.deinit(self.alloc);
    self.* = .{};
}

pub fn keySequence(
    self: *KeyStateOverlay,
    value: apprt.action.KeySequence,
) !void {
    switch (value) {
        .trigger => |trigger| {
            var label: std.Io.Writer.Allocating = .init(self.alloc);
            defer label.deinit();
            const presentable = KeyLabel.format(&label.writer, trigger) catch
                return error.OutOfMemory;
            if (presentable) try self.model.appendSequence(
                self.alloc,
                label.written(),
            );
        },
        .end => self.model.endSequence(self.alloc),
    }
    try self.refreshText();
}

pub fn keyTable(
    self: *KeyStateOverlay,
    value: apprt.action.KeyTable,
) !void {
    switch (value) {
        .activate => |name| try self.model.activateTable(self.alloc, name),
        .deactivate => self.model.deactivateTable(self.alloc),
        .deactivate_all => self.model.deactivateAllTables(self.alloc),
    }
    try self.refreshText();
}

pub fn updateDpi(self: *KeyStateOverlay, dpi_: c.UINT) !void {
    const dpi = control_font.normalizeDpi(dpi_);
    try self.font.update(dpi, &.{self.hwnd});
    self.dpi = dpi;
    try self.refreshText();
}

pub fn layout(
    self: *KeyStateOverlay,
    parent_width: i32,
    parent_height: i32,
    dpi_: c.UINT,
    bottom_inset: i32,
) void {
    if (self.hwnd == null) return;
    self.dpi = control_font.normalizeDpi(dpi_);
    self.bottom_inset = @max(0, bottom_inset);
    if (!self.model.hasState() or parent_width <= 0 or parent_height <= 0) {
        _ = c.ShowWindow(self.hwnd, c.SW_HIDE);
        return;
    }

    const m = metrics(self.dpi);
    const available_width = @max(0, parent_width - m.margin * 2);
    const reserved_bottom = switch (self.position) {
        .top => 0,
        .bottom => self.bottom_inset,
    };
    const available_height = @max(
        0,
        parent_height - m.margin * 2 - reserved_bottom,
    );
    const width = @min(
        available_width,
        @max(1, self.text_width + m.horizontal_padding * 2),
    );
    const height = @min(
        available_height,
        @max(m.minimum_height, self.text_height + m.vertical_padding * 2),
    );
    if (width <= 0 or height <= 0) {
        _ = c.ShowWindow(self.hwnd, c.SW_HIDE);
        return;
    }

    const x = @max(0, @divTrunc(parent_width - width, 2));
    const y = switch (self.position) {
        .top => m.margin,
        .bottom => @max(
            m.margin,
            parent_height - reserved_bottom - m.margin - height,
        ),
    };
    if (c.SetWindowPos(
        self.hwnd,
        null,
        x,
        y,
        width,
        height,
        c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW,
    ) == 0) log.warn("unable to position key-state indicator error={d}", .{
        c.GetLastError(),
    });
}

pub fn handleColor(
    self: *const KeyStateOverlay,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) ?c.LRESULT {
    if (self.hwnd == null or @as(usize, @bitCast(lparam)) != @intFromPtr(self.hwnd))
        return null;
    _ = native.setTextColorAddress(wparam, c.GetSysColor(c.COLOR_INFOTEXT));
    _ = native.setBkColorAddress(wparam, c.GetSysColor(c.COLOR_INFOBK));
    const brush = c.GetSysColorBrush(c.COLOR_INFOBK) orelse return null;
    return @bitCast(@intFromPtr(brush));
}

fn refreshText(self: *KeyStateOverlay) !void {
    if (self.hwnd == null) return;
    var text: std.Io.Writer.Allocating = .init(self.alloc);
    defer text.deinit();
    const visible = self.model.format(&text.writer) catch
        return error.OutOfMemory;
    if (!visible) {
        self.text_width = 0;
        self.text_height = 0;
        _ = c.SetWindowTextW(self.hwnd, null);
        _ = c.ShowWindow(self.hwnd, c.SW_HIDE);
        return;
    }

    const utf16 = try std.unicode.utf8ToUtf16LeAllocZ(self.alloc, text.written());
    defer self.alloc.free(utf16);
    if (c.SetWindowTextW(self.hwnd, utf16.ptr) == 0)
        return error.SetKeyStateTextFailed;
    self.measureText(utf16);
    self.layoutFromParent();
}

fn measureText(self: *KeyStateOverlay, text: [:0]const u16) void {
    const dc = c.GetDC(self.hwnd) orelse return;
    defer _ = c.ReleaseDC(self.hwnd, dc);
    const previous = if (self.font.handle) |font|
        c.SelectObject(dc, @ptrCast(font))
    else
        null;
    defer if (previous != null) {
        _ = c.SelectObject(dc, previous);
    };

    var size: c.SIZE = std.mem.zeroes(c.SIZE);
    if (c.GetTextExtentPoint32W(dc, text.ptr, @intCast(text.len), &size) != 0) {
        self.text_width = @max(0, size.cx);
        self.text_height = @max(0, size.cy);
    }
}

fn layoutFromParent(self: *KeyStateOverlay) void {
    if (self.parent == null) return;
    var rect: c.RECT = undefined;
    if (c.GetClientRect(self.parent, &rect) == 0) return;
    self.layout(
        @max(0, rect.right - rect.left),
        @max(0, rect.bottom - rect.top),
        self.dpi,
        self.bottom_inset,
    );
}

fn beginDrag(self: *KeyStateOverlay) void {
    var pointer: c.POINT = undefined;
    var rect: c.RECT = undefined;
    if (c.GetCursorPos(&pointer) == 0 or c.GetWindowRect(self.hwnd, &rect) == 0)
        return;
    var origin: c.POINT = .{ .x = rect.left, .y = rect.top };
    if (c.ScreenToClient(self.parent, &origin) == 0) return;
    self.drag = .{ .pointer_y = pointer.y, .origin_y = origin.y };
    _ = c.SetCapture(self.hwnd);
}

fn updateDrag(self: *KeyStateOverlay) void {
    const drag = self.drag orelse return;
    var pointer: c.POINT = undefined;
    var rect: c.RECT = undefined;
    if (c.GetCursorPos(&pointer) == 0 or c.GetWindowRect(self.hwnd, &rect) == 0)
        return;
    var origin: c.POINT = .{ .x = rect.left, .y = rect.top };
    if (c.ScreenToClient(self.parent, &origin) == 0) return;
    _ = c.SetWindowPos(
        self.hwnd,
        null,
        origin.x,
        drag.origin_y + pointer.y - drag.pointer_y,
        0,
        0,
        c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_NOACTIVATE,
    );
}

fn finishDrag(self: *KeyStateOverlay, release_capture: bool) void {
    self.drag = null;
    if (release_capture and c.GetCapture() == self.hwnd) _ = c.ReleaseCapture();
    var indicator_rect: c.RECT = undefined;
    var parent_rect: c.RECT = undefined;
    if (c.GetWindowRect(self.hwnd, &indicator_rect) == 0 or
        c.GetClientRect(self.parent, &parent_rect) == 0) return;
    var center: c.POINT = .{
        .x = indicator_rect.left,
        .y = indicator_rect.top +
            @divTrunc(indicator_rect.bottom - indicator_rect.top, 2),
    };
    if (c.ScreenToClient(self.parent, &center) == 0) return;
    self.position = snapPosition(center.y, parent_rect.bottom - parent_rect.top);
    self.layoutFromParent();
}

fn snapPosition(center_y: i32, parent_height: i32) Position {
    return if (center_y < @divTrunc(parent_height, 2)) .top else .bottom;
}

fn controlProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
    _: c.UINT_PTR,
    ref_data: c.DWORD_PTR,
) callconv(.winapi) c.LRESULT {
    const self: *KeyStateOverlay = @ptrFromInt(ref_data);
    switch (message) {
        c.WM_MOUSEACTIVATE => return c.MA_NOACTIVATE,
        c.WM_LBUTTONDOWN => {
            self.beginDrag();
            return 0;
        },
        c.WM_MOUSEMOVE => if (self.drag != null) {
            self.updateDrag();
            return 0;
        },
        c.WM_LBUTTONUP => if (self.drag != null) {
            self.finishDrag(true);
            return 0;
        },
        c.WM_CAPTURECHANGED => if (self.drag != null) self.finishDrag(false),
        c.WM_NCDESTROY => self.hwnd = null,
        else => {},
    }
    return c.DefSubclassProc(hwnd, message, wparam, lparam);
}

fn metrics(dpi: c.UINT) Metrics {
    return .{
        .margin = @max(1, control_font.scale(dpi, 8)),
        .horizontal_padding = @max(1, control_font.scale(dpi, 12)),
        .vertical_padding = @max(1, control_font.scale(dpi, 6)),
        .minimum_height = @max(1, control_font.scale(dpi, 28)),
    };
}

test "Win32 key state indicator owns native text, DPI, and visibility" {
    const testing = std.testing;
    var controls: c.INITCOMMONCONTROLSEX = .{
        .dwSize = @sizeOf(c.INITCOMMONCONTROLSEX),
        .dwICC = c.ICC_STANDARD_CLASSES,
    };
    try testing.expect(c.InitCommonControlsEx(&controls) != 0);
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const static_class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const parent = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW,
        static_class,
        null,
        c.WS_OVERLAPPEDWINDOW | c.WS_CLIPCHILDREN,
        -32_000,
        -32_000,
        640,
        400,
        null,
        null,
        instance,
        null,
    ) orelse return error.CreateTestWindowFailed;
    defer _ = c.DestroyWindow(parent);
    _ = c.ShowWindow(parent, c.SW_SHOWNA);

    var overlay: KeyStateOverlay = .{};
    try overlay.init(testing.allocator, instance, parent);
    const indicator = overlay.hwnd;
    defer overlay.deinit();
    try testing.expect(c.IsWindowVisible(indicator) == 0);
    const ex_style: c.DWORD = @truncate(@as(usize, @bitCast(
        c.GetWindowLongPtrW(indicator, c.GWL_EXSTYLE),
    )));
    try testing.expect(ex_style & c.WS_EX_NOACTIVATE != 0);
    try testing.expectEqual(@as(c.LRESULT, c.MA_NOACTIVATE), c.SendMessageW(
        indicator,
        c.WM_MOUSEACTIVATE,
        0,
        0,
    ));

    try overlay.keyTable(.{ .activate = "resize" });
    try overlay.keySequence(.{ .trigger = .{
        .mods = .{ .ctrl = true },
        .key = .{ .unicode = 'w' },
    } });
    try testing.expect(c.IsWindowVisible(indicator) != 0);
    var text: [256]u16 = undefined;
    const length = c.GetWindowTextW(indicator, &text, text.len);
    try testing.expect(length > 0);
    const utf8 = try std.unicode.utf16LeToUtf8Alloc(
        testing.allocator,
        text[0..@intCast(length)],
    );
    defer testing.allocator.free(utf8);
    try testing.expectEqualStrings(
        "Key table: resize  |  Key sequence: Ctrl+W …",
        utf8,
    );

    overlay.layout(640, 400, 96, 80);
    var indicator_rect: c.RECT = undefined;
    try testing.expect(c.GetWindowRect(indicator, &indicator_rect) != 0);
    var bottom: c.POINT = .{
        .x = indicator_rect.right,
        .y = indicator_rect.bottom,
    };
    try testing.expect(c.ScreenToClient(parent, &bottom) != 0);
    try testing.expect(bottom.y <= 400 - 80);

    overlay.position = .top;
    overlay.layout(640, 400, 96, 80);
    try testing.expect(c.GetWindowRect(indicator, &indicator_rect) != 0);
    var top: c.POINT = .{
        .x = indicator_rect.left,
        .y = indicator_rect.top,
    };
    try testing.expect(c.ScreenToClient(parent, &top) != 0);
    try testing.expectEqual(metrics(96).margin, top.y);
    overlay.position = .bottom;

    try overlay.updateDpi(96);
    const normal = try control_font.logFont(overlay.font.handle);
    try overlay.updateDpi(192);
    const scaled = try control_font.logFont(overlay.font.handle);
    try testing.expect(@abs(scaled.lfHeight) > @abs(normal.lfHeight));

    try overlay.keySequence(.end);
    try overlay.keyTable(.deactivate_all);
    try testing.expect(c.IsWindowVisible(indicator) == 0);
}

test "Win32 key state indicator snaps vertically" {
    const testing = std.testing;
    try testing.expectEqual(Position.top, snapPosition(10, 100));
    try testing.expectEqual(Position.bottom, snapPosition(50, 100));
    try testing.expectEqual(Position.bottom, snapPosition(90, 100));
}
