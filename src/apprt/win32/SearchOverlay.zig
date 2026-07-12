//! Native per-surface find overlay for the Win32 runtime.

const SearchOverlay = @This();

const std = @import("std");
const c = @import("../../os/windows/c.zig").c;
const control_font = @import("ControlFont.zig");
const SearchModel = @import("SearchModel.zig");
const native = @import("native.zig");

const log = std.log.scoped(.win32);
const debounce_timer_id: usize = 1;
const control_subclass_id: c.UINT_PTR = 1;

const edit_id: u16 = 1000;
const counter_id: u16 = 1008;
const previous_id: u16 = 1016;
const next_id: u16 = 1024;
const close_id: u16 = 1032;

pub const Direction = enum { next, previous };
pub const Corner = enum { top_left, top_right, bottom_left, bottom_right };

pub const Callbacks = struct {
    userdata: *anyopaque,
    search: *const fn (*anyopaque, []const u8) void,
    navigate: *const fn (*anyopaque, Direction) void,
    end: *const fn (*anyopaque) void,
    focus_changed: *const fn (*anyopaque, bool, usize) void,
    layout_changed: *const fn (*anyopaque) void,
};

const Drag = struct {
    pointer: c.POINT,
    origin: c.POINT,
};

const Metrics = struct {
    margin: i32,
    padding: i32,
    grip: i32,
    spacing: i32,
    control_height: i32,
    button_width: i32,
    counter_width: i32,
    edit_width: i32,

    fn width(self: Metrics) i32 {
        return self.padding * 2 + self.edit_width + self.counter_width +
            self.button_width * 3 + self.spacing * 4;
    }

    fn height(self: Metrics) i32 {
        return self.grip + self.padding * 2 + self.control_height;
    }
};

alloc: std.mem.Allocator = undefined,
instance: c.HINSTANCE = null,
parent: c.HWND = null,
hwnd: c.HWND = null,
edit: c.HWND = null,
counter: c.HWND = null,
previous_button: c.HWND = null,
next_button: c.HWND = null,
close_button: c.HWND = null,
callbacks: Callbacks = undefined,
font: control_font.Message = .{},
model: SearchModel = .{},
corner: Corner = .top_right,
dpi: c.UINT = c.USER_DEFAULT_SCREEN_DPI,
right_inset: i32 = 0,
bottom_inset: i32 = 0,
preferred_focus: bool = false,
setting_text: bool = false,
drag: ?Drag = null,
initialized: bool = false,

pub fn init(
    self: *SearchOverlay,
    alloc: std.mem.Allocator,
    instance: c.HINSTANCE,
    parent: c.HWND,
    class_name: [*:0]const u16,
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

    self.hwnd = c.CreateWindowExW(
        c.WS_EX_CLIENTEDGE | c.WS_EX_CONTROLPARENT,
        class_name,
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN,
        0,
        0,
        0,
        0,
        parent,
        null,
        instance,
        self,
    ) orelse return error.CreateSearchOverlayFailed;

    const edit_class = std.unicode.utf8ToUtf16LeStringLiteral("EDIT");
    const static_class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const button_class = std.unicode.utf8ToUtf16LeStringLiteral("BUTTON");
    self.edit = try self.createControl(
        c.WS_EX_CLIENTEDGE,
        edit_class,
        null,
        c.WS_CHILD | c.WS_VISIBLE | c.WS_TABSTOP | c.ES_AUTOHSCROLL,
        edit_id,
    );
    self.counter = try self.createControl(
        0,
        static_class,
        std.unicode.utf8ToUtf16LeStringLiteral("0/0"),
        c.WS_CHILD | c.WS_VISIBLE | c.SS_RIGHT | c.SS_CENTERIMAGE | c.SS_NOPREFIX,
        counter_id,
    );
    self.previous_button = try self.createControl(
        0,
        button_class,
        std.unicode.utf8ToUtf16LeStringLiteral("↑"),
        c.WS_CHILD | c.WS_VISIBLE | c.WS_TABSTOP | c.BS_PUSHBUTTON,
        previous_id,
    );
    self.next_button = try self.createControl(
        0,
        button_class,
        std.unicode.utf8ToUtf16LeStringLiteral("↓"),
        c.WS_CHILD | c.WS_VISIBLE | c.WS_TABSTOP | c.BS_PUSHBUTTON,
        next_id,
    );
    self.close_button = try self.createControl(
        0,
        button_class,
        std.unicode.utf8ToUtf16LeStringLiteral("×"),
        c.WS_CHILD | c.WS_VISIBLE | c.WS_TABSTOP | c.BS_PUSHBUTTON,
        close_id,
    );

    for (self.controls()) |control| {
        if (c.SetWindowSubclass(
            control,
            controlProc,
            control_subclass_id,
            @intFromPtr(self),
        ) == 0) return error.SetSearchControlSubclassFailed;
    }

    const cue = std.unicode.utf8ToUtf16LeStringLiteral("Find…");
    _ = c.SendMessageW(self.edit, c.EM_SETCUEBANNER, 1, ptrLParam(cue.ptr));
    try self.font.update(self.dpi, &self.controls());
    self.initialized = true;
    self.updateCounter();
    self.layoutFromParent();
}

pub fn deinit(self: *SearchOverlay) void {
    if (!self.initialized and self.hwnd == null) return;
    self.initialized = false;
    self.cancelTimer();
    self.drag = null;
    if (self.hwnd != null and c.GetCapture() == self.hwnd) _ = c.ReleaseCapture();
    for (self.controls()) |control| {
        if (control != null and c.IsWindow(control) != 0) {
            _ = c.RemoveWindowSubclass(control, controlProc, control_subclass_id);
        }
    }
    if (self.hwnd != null and c.IsWindow(self.hwnd) != 0) {
        _ = c.SetWindowLongPtrW(self.hwnd, c.GWLP_USERDATA, 0);
        if (c.DestroyWindow(self.hwnd) == 0) {
            log.warn("unable to destroy search overlay error={d}", .{c.GetLastError()});
        }
    }
    self.font.deinit();
    self.model.deinit(self.alloc);
    self.* = .{};
}

pub fn show(self: *SearchOverlay, initial: []const u8) !void {
    const begin = try self.model.begin(self.alloc, initial);
    if (begin.query_changed) try self.setEditText(self.model.needle.items);
    self.updateCounter();
    self.layoutFromParent();
    if (begin.should_dispatch) self.scheduleSearch();
    self.focusField();
}

pub fn hide(self: *SearchOverlay) void {
    const focus = c.GetFocus();
    const restore_renderer = self.containsControl(focus);
    self.cancelTimer();
    self.model.end();
    self.preferred_focus = false;
    self.updateCounter();
    if (self.hwnd != null) _ = c.ShowWindow(self.hwnd, c.SW_HIDE);
    if (restore_renderer and self.parent != null) _ = c.SetFocus(self.parent);
}

pub fn setTotal(self: *SearchOverlay, total: ?usize) void {
    if (!self.model.active) return;
    self.model.setTotal(total);
    self.updateCounter();
}

pub fn setSelected(self: *SearchOverlay, selected: ?usize) void {
    if (!self.model.active) return;
    self.model.setSelected(selected);
    self.updateCounter();
}

pub fn updateDpi(self: *SearchOverlay, dpi_: c.UINT) !void {
    const dpi = control_font.normalizeDpi(dpi_);
    try self.font.update(dpi, &self.controls());
    self.dpi = dpi;
    self.layoutFromParent();
}

pub fn layout(
    self: *SearchOverlay,
    parent_width: i32,
    parent_height: i32,
    dpi_: c.UINT,
    right_inset: i32,
    bottom_inset: i32,
) void {
    if (self.hwnd == null) return;
    self.dpi = control_font.normalizeDpi(dpi_);
    self.right_inset = @max(0, right_inset);
    self.bottom_inset = @max(0, bottom_inset);
    if (parent_width <= 0 or parent_height <= 0) {
        _ = c.ShowWindow(self.hwnd, c.SW_HIDE);
        return;
    }

    const m = metrics(self.dpi);
    const available_width = @max(0, parent_width - m.margin * 2 - self.right_inset);
    const available_height = @max(
        0,
        parent_height - m.margin * 2 - self.bottom_inset,
    );
    const width = @min(m.width(), available_width);
    const height = @min(m.height(), available_height);
    if (width <= 0 or height <= 0) {
        _ = c.ShowWindow(self.hwnd, c.SW_HIDE);
        return;
    }

    const right = switch (self.corner) {
        .top_right, .bottom_right => true,
        else => false,
    };
    const bottom = switch (self.corner) {
        .bottom_left, .bottom_right => true,
        else => false,
    };
    const x = if (right)
        @max(m.margin, parent_width - self.right_inset - m.margin - width)
    else
        m.margin;
    const y = if (bottom)
        @max(m.margin, parent_height - self.bottom_inset - m.margin - height)
    else
        m.margin;
    var flags: c.UINT = c.SWP_NOACTIVATE;
    if (self.model.active) flags |= c.SWP_SHOWWINDOW;
    if (c.SetWindowPos(self.hwnd, null, x, y, width, height, flags) == 0) {
        log.warn("unable to lay out search overlay error={d}", .{c.GetLastError()});
    }
    if (!self.model.active) _ = c.ShowWindow(self.hwnd, c.SW_HIDE);
    self.layoutControls();
}

pub fn focusPreferred(self: *SearchOverlay) bool {
    if (!self.model.active or !self.preferred_focus) return false;
    self.focusField();
    return true;
}

pub fn surfaceFocused(self: *SearchOverlay) void {
    self.preferred_focus = false;
}

pub fn isActive(self: *const SearchOverlay) bool {
    return self.model.active;
}

pub fn topRightReservedHeight(
    self: *const SearchOverlay,
    dpi_: c.UINT,
) i32 {
    if (!self.model.active or self.corner != .top_right) return 0;
    const m = metrics(control_font.normalizeDpi(dpi_));
    return m.margin + m.height();
}

pub fn windowProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) callconv(.winapi) c.LRESULT {
    const self: ?*SearchOverlay = if (message == c.WM_NCCREATE) create: {
        const create_struct: *const c.CREATESTRUCTW = @ptrFromInt(
            @as(usize, @bitCast(lparam)),
        );
        const parameter = create_struct.lpCreateParams orelse return 0;
        const ptr: *SearchOverlay = @ptrCast(@alignCast(parameter));
        c.SetLastError(c.ERROR_SUCCESS);
        if (c.SetWindowLongPtrW(
            hwnd,
            c.GWLP_USERDATA,
            @bitCast(@intFromPtr(ptr)),
        ) == 0 and c.GetLastError() != c.ERROR_SUCCESS) return 0;
        ptr.hwnd = hwnd;
        break :create ptr;
    } else existing: {
        const value = c.GetWindowLongPtrW(hwnd, c.GWLP_USERDATA);
        if (value == 0) break :existing null;
        break :existing @ptrFromInt(@as(usize, @bitCast(value)));
    };

    const overlay = self orelse return c.DefWindowProcW(hwnd, message, wparam, lparam);
    switch (message) {
        c.WM_COMMAND => {
            overlay.handleCommand(wparam);
            return 0;
        },
        c.WM_TIMER => if (wparam == debounce_timer_id) {
            overlay.cancelTimer();
            overlay.dispatchSearch();
            return 0;
        },
        c.WM_SIZE => {
            overlay.layoutControls();
            return 0;
        },
        c.WM_LBUTTONDOWN => {
            overlay.beginDrag();
            return 0;
        },
        c.WM_MOUSEMOVE => if (overlay.drag != null) {
            if (wparam & c.MK_LBUTTON == 0) {
                overlay.finishDrag(true);
            } else {
                overlay.updateDrag();
            }
            return 0;
        },
        c.WM_LBUTTONUP => if (overlay.drag != null) {
            overlay.finishDrag(true);
            return 0;
        },
        c.WM_CAPTURECHANGED, c.WM_CANCELMODE => if (overlay.drag != null) {
            overlay.finishDrag(false);
            return 0;
        },
        c.WM_NCDESTROY => {
            _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            overlay.hwnd = null;
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, message, wparam, lparam);
}

fn createControl(
    self: *SearchOverlay,
    ex_style: c.DWORD,
    class_name: [*:0]const u16,
    title: ?[*:0]const u16,
    style: c.DWORD,
    id: u16,
) !c.HWND {
    return c.CreateWindowExW(
        ex_style,
        class_name,
        title,
        style,
        0,
        0,
        0,
        0,
        self.hwnd,
        controlMenu(id),
        self.instance,
        null,
    ) orelse error.CreateSearchControlFailed;
}

fn controls(self: *const SearchOverlay) [5]c.HWND {
    return .{
        self.edit,
        self.counter,
        self.previous_button,
        self.next_button,
        self.close_button,
    };
}

fn layoutFromParent(self: *SearchOverlay) void {
    if (self.parent == null) return;
    var rect: c.RECT = undefined;
    if (c.GetClientRect(self.parent, &rect) == 0) return;
    self.layout(
        @max(0, rect.right - rect.left),
        @max(0, rect.bottom - rect.top),
        c.GetDpiForWindow(self.parent),
        self.right_inset,
        self.bottom_inset,
    );
}

fn layoutControls(self: *SearchOverlay) void {
    if (self.hwnd == null or self.edit == null) return;
    var rect: c.RECT = undefined;
    if (c.GetClientRect(self.hwnd, &rect) == 0) return;
    const width = @max(0, rect.right - rect.left);
    const height = @max(0, rect.bottom - rect.top);
    const m = metrics(self.dpi);
    const control_height = @max(0, @min(m.control_height, height - m.grip - m.padding * 2));
    const y = @min(height, m.grip + m.padding);
    const fixed = m.counter_width + m.button_width * 3 + m.spacing * 4;
    const edit_width = @max(0, width - m.padding * 2 - fixed);
    var x = m.padding;
    setChildRect(self.edit, x, y, edit_width, control_height);
    x += edit_width + m.spacing;
    setChildRect(self.counter, x, y, m.counter_width, control_height);
    x += m.counter_width + m.spacing;
    setChildRect(self.previous_button, x, y, m.button_width, control_height);
    x += m.button_width + m.spacing;
    setChildRect(self.next_button, x, y, m.button_width, control_height);
    x += m.button_width + m.spacing;
    setChildRect(self.close_button, x, y, m.button_width, control_height);
}

fn handleCommand(self: *SearchOverlay, wparam: c.WPARAM) void {
    const id = lowWord(wparam);
    const notification = highWord(wparam);
    if (id == edit_id and notification == @as(u16, @intCast(c.EN_CHANGE))) {
        if (!self.setting_text) self.editChanged() catch |err|
            log.warn("unable to read native search text error={}", .{err});
        return;
    }
    if (notification != @as(u16, @intCast(c.BN_CLICKED))) return;
    switch (id) {
        previous_id => self.callbacks.navigate(self.callbacks.userdata, .next),
        next_id => self.callbacks.navigate(self.callbacks.userdata, .previous),
        close_id => self.callbacks.end(self.callbacks.userdata),
        else => {},
    }
}

fn editChanged(self: *SearchOverlay) !void {
    const length: usize = @intCast(c.GetWindowTextLengthW(self.edit));
    if (length == 0) {
        if (try self.model.setNeedle(self.alloc, "")) {
            self.updateCounter();
            self.scheduleSearch();
        }
        return;
    }

    const utf16 = try self.alloc.alloc(u16, length + 1);
    defer self.alloc.free(utf16);
    const copied = c.GetWindowTextW(self.edit, utf16.ptr, @intCast(utf16.len));
    if (copied <= 0) return error.GetSearchTextFailed;
    const utf8 = try std.unicode.utf16LeToUtf8Alloc(
        self.alloc,
        utf16[0..@intCast(copied)],
    );
    defer self.alloc.free(utf8);
    if (try self.model.setNeedle(self.alloc, utf8)) {
        self.updateCounter();
        self.scheduleSearch();
    }
}

fn setEditText(self: *SearchOverlay, text: []const u8) !void {
    const utf16 = try std.unicode.utf8ToUtf16LeAllocZ(self.alloc, text);
    defer self.alloc.free(utf16);
    self.setting_text = true;
    defer self.setting_text = false;
    if (c.SetWindowTextW(self.edit, utf16.ptr) == 0)
        return error.SetSearchTextFailed;
}

fn updateCounter(self: *SearchOverlay) void {
    if (self.counter == null) return;
    var buffer: [64]u8 = undefined;
    const text = self.model.formatCounter(&buffer) catch return;
    var wide: [65]u16 = undefined;
    for (text, 0..) |byte, index| wide[index] = byte;
    wide[text.len] = 0;
    _ = c.SetWindowTextW(self.counter, wide[0..text.len :0].ptr);
}

fn scheduleSearch(self: *SearchOverlay) void {
    self.cancelTimer();
    const delay = self.model.debounceMilliseconds();
    if (delay == 0) {
        self.dispatchSearch();
        return;
    }
    if (c.SetTimer(self.hwnd, debounce_timer_id, delay, null) == 0) {
        log.warn("unable to start native search debounce error={d}", .{c.GetLastError()});
        self.dispatchSearch();
    }
}

fn cancelTimer(self: *SearchOverlay) void {
    if (self.hwnd != null) _ = c.KillTimer(self.hwnd, debounce_timer_id);
}

fn dispatchSearch(self: *SearchOverlay) void {
    if (!self.model.active) return;
    self.callbacks.search(self.callbacks.userdata, self.model.needle.items);
}

fn focusField(self: *SearchOverlay) void {
    if (!self.model.active or self.edit == null) return;
    self.preferred_focus = true;
    _ = c.SetFocus(self.edit);
    _ = c.SendMessageW(self.edit, c.EM_SETSEL, 0, -1);
}

fn containsControl(self: *const SearchOverlay, hwnd: c.HWND) bool {
    return hwnd != null and self.hwnd != null and
        (hwnd == self.hwnd or c.IsChild(self.hwnd, hwnd) != 0);
}

fn containsControlAddress(self: *const SearchOverlay, hwnd: usize) bool {
    return hwnd != 0 and self.hwnd != null and
        (hwnd == @intFromPtr(self.hwnd) or native.isChildAddress(self.hwnd, hwnd));
}

fn cycleFocus(self: *SearchOverlay, current: c.HWND, backwards: bool) void {
    const list = [_]c.HWND{
        self.edit,
        self.previous_button,
        self.next_button,
        self.close_button,
    };
    var index: usize = 0;
    for (list, 0..) |control, candidate| {
        if (control == current) {
            index = candidate;
            break;
        }
    }
    index = if (backwards)
        (if (index == 0) list.len - 1 else index - 1)
    else
        (index + 1) % list.len;
    _ = c.SetFocus(list[index]);
}

fn beginDrag(self: *SearchOverlay) void {
    var pointer: c.POINT = undefined;
    if (c.GetCursorPos(&pointer) == 0) return;
    var rect: c.RECT = undefined;
    if (c.GetWindowRect(self.hwnd, &rect) == 0) return;
    var origin: c.POINT = .{ .x = rect.left, .y = rect.top };
    if (c.ScreenToClient(self.parent, &origin) == 0) return;
    self.drag = .{ .pointer = pointer, .origin = origin };
    _ = c.SetCapture(self.hwnd);
}

fn updateDrag(self: *SearchOverlay) void {
    const drag = self.drag orelse return;
    var pointer: c.POINT = undefined;
    if (c.GetCursorPos(&pointer) == 0) return;
    if (c.SetWindowPos(
        self.hwnd,
        null,
        drag.origin.x + pointer.x - drag.pointer.x,
        drag.origin.y + pointer.y - drag.pointer.y,
        0,
        0,
        c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_NOACTIVATE,
    ) == 0) log.warn("unable to drag search overlay error={d}", .{c.GetLastError()});
}

fn finishDrag(self: *SearchOverlay, release_capture: bool) void {
    self.drag = null;
    if (release_capture and c.GetCapture() == self.hwnd) _ = c.ReleaseCapture();
    var overlay_rect: c.RECT = undefined;
    var parent_rect: c.RECT = undefined;
    if (c.GetWindowRect(self.hwnd, &overlay_rect) == 0 or
        c.GetClientRect(self.parent, &parent_rect) == 0) return;
    var center: c.POINT = .{
        .x = overlay_rect.left + @divTrunc(overlay_rect.right - overlay_rect.left, 2),
        .y = overlay_rect.top + @divTrunc(overlay_rect.bottom - overlay_rect.top, 2),
    };
    if (c.ScreenToClient(self.parent, &center) == 0) return;
    const right = center.x >= @divTrunc(parent_rect.right - parent_rect.left, 2);
    const bottom = center.y >= @divTrunc(parent_rect.bottom - parent_rect.top, 2);
    const previous_corner = self.corner;
    self.corner = if (bottom)
        (if (right) .bottom_right else .bottom_left)
    else if (right)
        .top_right
    else
        .top_left;
    self.layoutFromParent();
    if (self.corner != previous_corner) {
        self.callbacks.layout_changed(self.callbacks.userdata);
    }
}

fn clearControl(self: *SearchOverlay, hwnd: c.HWND) void {
    if (self.edit == hwnd) self.edit = null;
    if (self.counter == hwnd) self.counter = null;
    if (self.previous_button == hwnd) self.previous_button = null;
    if (self.next_button == hwnd) self.next_button = null;
    if (self.close_button == hwnd) self.close_button = null;
}

fn controlProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
    _: c.UINT_PTR,
    ref_data: c.DWORD_PTR,
) callconv(.winapi) c.LRESULT {
    const self: *SearchOverlay = @ptrFromInt(ref_data);
    switch (message) {
        c.WM_SETFOCUS => {
            self.preferred_focus = true;
            self.callbacks.focus_changed(self.callbacks.userdata, true, 0);
        },
        c.WM_KILLFOCUS => {
            const destination: usize = wparam;
            if (!self.containsControlAddress(destination) and destination != 0 and
                (destination == @intFromPtr(self.parent) or
                    native.isChildAddress(self.parent, destination)))
            {
                self.preferred_focus = false;
            }
            self.callbacks.focus_changed(self.callbacks.userdata, false, destination);
        },
        c.WM_KEYDOWN => {
            const shifted = c.GetKeyState(c.VK_SHIFT) < 0;
            if (wparam == c.VK_ESCAPE) {
                self.callbacks.end(self.callbacks.userdata);
                return 0;
            }
            if (wparam == c.VK_TAB) {
                self.cycleFocus(hwnd, shifted);
                return 0;
            }
            if (wparam == c.VK_F3 or (hwnd == self.edit and wparam == c.VK_RETURN)) {
                self.callbacks.navigate(
                    self.callbacks.userdata,
                    if (shifted) .previous else .next,
                );
                return 0;
            }
        },
        c.WM_CHAR => if (wparam == '\r' or wparam == '\t' or wparam == 0x1b) return 0,
        c.WM_NCDESTROY => self.clearControl(hwnd),
        else => {},
    }
    return c.DefSubclassProc(hwnd, message, wparam, lparam);
}

fn metrics(dpi: c.UINT) Metrics {
    return .{
        .margin = @max(1, control_font.scale(dpi, 8)),
        .padding = @max(1, control_font.scale(dpi, 6)),
        .grip = @max(1, control_font.scale(dpi, 6)),
        .spacing = @max(1, control_font.scale(dpi, 4)),
        .control_height = @max(1, control_font.scale(dpi, 26)),
        .button_width = @max(1, control_font.scale(dpi, 28)),
        .counter_width = @max(1, control_font.scale(dpi, 58)),
        .edit_width = @max(1, control_font.scale(dpi, 180)),
    };
}

fn setChildRect(hwnd: c.HWND, x: i32, y: i32, width: i32, height: i32) void {
    if (hwnd == null) return;
    _ = c.SetWindowPos(
        hwnd,
        null,
        x,
        y,
        @max(0, width),
        @max(0, height),
        c.SWP_NOZORDER | c.SWP_NOACTIVATE,
    );
}

fn controlMenu(id: u16) c.HMENU {
    return @ptrFromInt(@as(usize, id));
}

fn lowWord(value: c.WPARAM) u16 {
    return @truncate(value);
}

fn highWord(value: c.WPARAM) u16 {
    return @truncate(value >> 16);
}

fn ptrLParam(pointer: anytype) c.LPARAM {
    return @bitCast(@intFromPtr(pointer));
}

test "Win32 search overlay owns Unicode controls, debounce, keys, and DPI" {
    const testing = std.testing;
    const Test = struct {
        query: [128]u8 = undefined,
        query_len: usize = 0,
        search_count: usize = 0,
        next_count: usize = 0,
        previous_count: usize = 0,
        end_count: usize = 0,
        layout_count: usize = 0,

        fn search(userdata: *anyopaque, query: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.query_len = @min(query.len, self.query.len);
            @memcpy(self.query[0..self.query_len], query[0..self.query_len]);
            self.search_count += 1;
        }

        fn navigate(userdata: *anyopaque, direction: Direction) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            switch (direction) {
                .next => self.next_count += 1,
                .previous => self.previous_count += 1,
            }
        }

        fn end(userdata: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.end_count += 1;
        }

        fn focusChanged(_: *anyopaque, _: bool, _: usize) void {}

        fn layoutChanged(userdata: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.layout_count += 1;
        }

        fn windowProc(
            hwnd: c.HWND,
            message: c.UINT,
            wparam: c.WPARAM,
            lparam: c.LPARAM,
        ) callconv(.winapi) c.LRESULT {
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
    const parent_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttySearchParentTest",
    );
    const overlay_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttySearchOverlayTest",
    );
    const parent_wc: c.WNDCLASSEXW = .{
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
    try testing.expect(c.RegisterClassExW(&parent_wc) != 0);
    defer _ = c.UnregisterClassW(parent_class, instance);
    const overlay_wc: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = windowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = c.GetSysColorBrush(c.COLOR_WINDOW),
        .lpszMenuName = null,
        .lpszClassName = overlay_class,
        .hIconSm = null,
    };
    try testing.expect(c.RegisterClassExW(&overlay_wc) != 0);
    defer _ = c.UnregisterClassW(overlay_class, instance);
    const parent = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW,
        parent_class,
        null,
        c.WS_OVERLAPPEDWINDOW | c.WS_CLIPCHILDREN,
        -32_000,
        -32_000,
        640,
        480,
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
        c.WS_CHILD | c.WS_VISIBLE,
        0,
        0,
        640,
        480,
        parent,
        null,
        instance,
        null,
    ) orelse return error.CreateTestRendererFailed;
    _ = c.ShowWindow(parent, c.SW_SHOWNOACTIVATE);

    var state: Test = .{};
    var overlay: SearchOverlay = .{};
    try overlay.init(testing.allocator, instance, parent, overlay_class, .{
        .userdata = &state,
        .search = Test.search,
        .navigate = Test.navigate,
        .end = Test.end,
        .focus_changed = Test.focusChanged,
        .layout_changed = Test.layoutChanged,
    });
    defer overlay.deinit();
    try testing.expectEqual(parent, c.GetParent(overlay.hwnd));
    try testing.expectEqual(overlay.hwnd, c.GetParent(overlay.edit));

    try overlay.show("hello");
    try testing.expectEqual(@as(usize, 1), state.search_count);
    try testing.expectEqualStrings("hello", state.query[0..state.query_len]);
    try testing.expectEqualStrings("hello", overlay.model.needle.items);
    try testing.expectEqual(overlay.edit, c.GetFocus());
    _ = c.SetFocus(renderer);
    try testing.expect(!overlay.preferred_focus);
    try overlay.show("");
    try testing.expect(overlay.preferred_focus);
    try testing.expectEqual(overlay.edit, c.GetFocus());
    try testing.expectEqual(@as(usize, 1), state.search_count);

    const external = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW,
        parent_class,
        null,
        c.WS_OVERLAPPEDWINDOW,
        -32_000,
        -32_000,
        100,
        100,
        null,
        null,
        instance,
        null,
    ) orelse return error.CreateExternalTestWindowFailed;
    defer _ = c.DestroyWindow(external);
    _ = c.ShowWindow(external, c.SW_SHOWNOACTIVATE);
    _ = c.SetFocus(external);
    try testing.expect(overlay.preferred_focus);
    overlay.focusField();

    overlay.hide();
    overlay.setTotal(999);
    overlay.setSelected(998);
    try testing.expectEqual(@as(?usize, null), overlay.model.total);
    try testing.expectEqual(@as(?usize, null), overlay.model.selected);
    try overlay.show("");
    try testing.expectEqual(@as(usize, 2), state.search_count);
    try testing.expectEqualStrings("hello", state.query[0..state.query_len]);

    const short = std.unicode.utf8ToUtf16LeStringLiteral("🙂a");
    try testing.expect(c.SetWindowTextW(overlay.edit, short) != 0);
    try testing.expectEqual(@as(usize, 2), state.search_count);
    _ = c.SendMessageW(overlay.hwnd, c.WM_TIMER, debounce_timer_id, 0);
    try testing.expectEqual(@as(usize, 3), state.search_count);
    try testing.expectEqualStrings("🙂a", state.query[0..state.query_len]);

    const empty = std.unicode.utf8ToUtf16LeStringLiteral("");
    try testing.expect(c.SetWindowTextW(overlay.edit, empty) != 0);
    const after_empty = state.search_count;
    try testing.expect(c.PostMessageW(overlay.edit, c.WM_KEYDOWN, 'Q', 0) != 0);
    var message: c.MSG = std.mem.zeroes(c.MSG);
    while (c.PeekMessageW(&message, null, 0, 0, c.PM_REMOVE) != 0) {
        if (message.message == c.WM_KEYDOWN) _ = c.TranslateMessage(&message);
        _ = c.DispatchMessageW(&message);
    }
    _ = c.SendMessageW(overlay.hwnd, c.WM_TIMER, debounce_timer_id, 0);
    try testing.expectEqual(after_empty + 1, state.search_count);
    try testing.expect(std.ascii.eqlIgnoreCase("q", state.query[0..state.query_len]));

    _ = c.SendMessageW(overlay.edit, c.WM_KEYDOWN, c.VK_RETURN, 0);
    try testing.expectEqual(@as(usize, 1), state.next_count);
    _ = c.SendMessageW(overlay.previous_button, c.BM_CLICK, 0, 0);
    try testing.expectEqual(@as(usize, 2), state.next_count);
    _ = c.SendMessageW(overlay.next_button, c.BM_CLICK, 0, 0);
    try testing.expectEqual(@as(usize, 1), state.previous_count);

    overlay.setTotal(12);
    overlay.setSelected(4);
    var counter_text: [32]u16 = undefined;
    const counter_len = c.GetWindowTextW(overlay.counter, &counter_text, counter_text.len);
    try testing.expect(counter_len > 0);
    try testing.expectEqualSlices(u16, &.{ '5', '/', '1', '2' }, counter_text[0..@intCast(counter_len)]);

    try overlay.updateDpi(96);
    const normal_logfont = try control_font.logFont(overlay.font.handle);
    try overlay.updateDpi(192);
    const scaled_logfont = try control_font.logFont(overlay.font.handle);
    try testing.expect(@abs(scaled_logfont.lfHeight) > @abs(normal_logfont.lfHeight));
    overlay.layout(640, 480, 192, 40, 80);
    var overlay_rect: c.RECT = undefined;
    try testing.expect(c.GetWindowRect(overlay.hwnd, &overlay_rect) != 0);
    var bottom_right: c.POINT = .{ .x = overlay_rect.right, .y = overlay_rect.bottom };
    try testing.expect(c.ScreenToClient(parent, &bottom_right) != 0);
    try testing.expect(bottom_right.x <= 640 - 40);
    try testing.expect(overlay.topRightReservedHeight(192) > 0);

    overlay.corner = .bottom_right;
    overlay.layout(640, 480, 96, 40, 80);
    try testing.expectEqual(@as(i32, 0), overlay.topRightReservedHeight(96));
    try testing.expect(c.GetWindowRect(overlay.hwnd, &overlay_rect) != 0);
    bottom_right = .{ .x = overlay_rect.right, .y = overlay_rect.bottom };
    try testing.expect(c.ScreenToClient(parent, &bottom_right) != 0);
    try testing.expect(bottom_right.y <= 480 - 80);

    try testing.expect(c.SetWindowPos(
        overlay.hwnd,
        null,
        0,
        300,
        0,
        0,
        c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_NOACTIVATE,
    ) != 0);
    overlay.drag = .{
        .pointer = .{ .x = 0, .y = 0 },
        .origin = .{ .x = 0, .y = 300 },
    };
    overlay.finishDrag(false);
    try testing.expectEqual(Corner.bottom_left, overlay.corner);
    try testing.expectEqual(@as(usize, 1), state.layout_count);

    _ = c.SendMessageW(overlay.edit, c.WM_KEYDOWN, c.VK_ESCAPE, 0);
    try testing.expectEqual(@as(usize, 1), state.end_count);
}
