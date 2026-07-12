//! Native Window-owned modeless editor for surface and tab title overrides.

const TitleEditor = @This();

const std = @import("std");
const c = @import("../../os/windows/c.zig").c;
const control_font = @import("ControlFont.zig");
const native = @import("native.zig");
const Accessibility = @import("Accessibility.zig");

const log = std.log.scoped(.win32);
const control_subclass_id: c.UINT_PTR = 1;

const label_id: u16 = 2100;
const edit_id: u16 = 2108;
const ok_id: u16 = 2116;
const cancel_id: u16 = 2124;
const max_title_utf16: usize = 4096;

const ShowMode = enum { activate, offscreen_no_activate };

pub const Target = union(enum) {
    surface: usize,
    tab: usize,
};

pub const Callbacks = struct {
    userdata: *anyopaque,
    accessibility: ?*Accessibility = null,
    /// `text` is borrowed only for this call. The receiver must copy it before
    /// returning if the value will outlive the callback.
    commit: *const fn (*anyopaque, Target, []const u8) void,
    restore_focus: ?*const fn (*anyopaque, usize, usize) void = null,
};

const Metrics = struct {
    padding: i32,
    spacing: i32,
    control_height: i32,
    label_width: i32,
    button_width: i32,
    popup_width: i32,
    popup_height: i32,
    work_margin: i32,
};

alloc: std.mem.Allocator = undefined,
instance: c.HINSTANCE = null,
owner: c.HWND = null,
class_name: [*:0]const u16 = undefined,
callbacks: Callbacks = undefined,
hwnd: c.HWND = null,
label: c.HWND = null,
edit: c.HWND = null,
ok_button: c.HWND = null,
cancel_button: c.HWND = null,
font: control_font.Message = .{},
dpi: c.UINT = c.USER_DEFAULT_SCREEN_DPI,
target: ?Target = null,
invoking_surface: usize = 0,
restore_focus: c.HWND = null,
visible: bool = false,
created: bool = false,
initialized: bool = false,

pub fn init(
    self: *TitleEditor,
    alloc: std.mem.Allocator,
    instance: c.HINSTANCE,
    owner: c.HWND,
    class_name: [*:0]const u16,
    callbacks: Callbacks,
) void {
    self.* = .{
        .alloc = alloc,
        .instance = instance,
        .owner = owner,
        .class_name = class_name,
        .callbacks = callbacks,
        .dpi = control_font.normalizeDpi(c.GetDpiForWindow(owner)),
        .initialized = true,
    };
}

pub fn deinit(self: *TitleEditor) void {
    if (!self.initialized) return;
    self.visible = false;
    self.target = null;
    self.destroyNative();
    self.* = .{};
}

pub fn show(
    self: *TitleEditor,
    invoking_surface: usize,
    target: Target,
    initial: []const u8,
    anchor: c.RECT,
) !void {
    try self.showWithMode(invoking_surface, target, initial, anchor, .activate);
}

fn showWithMode(
    self: *TitleEditor,
    invoking_surface: usize,
    target: Target,
    initial: []const u8,
    anchor: c.RECT,
    mode: ShowMode,
) !void {
    if (!self.initialized) return error.TitleEditorNotInitialized;
    try self.ensureCreated();

    const initial_utf16 = try std.unicode.utf8ToUtf16LeAllocZ(
        self.alloc,
        initial,
    );
    defer self.alloc.free(initial_utf16);

    if (self.visible) self.hide(false);
    self.target = target;
    self.invoking_surface = invoking_surface;
    self.restore_focus = if (mode == .activate) c.GetFocus() else null;
    errdefer {
        self.target = null;
        self.invoking_surface = 0;
        self.restore_focus = null;
    }
    try self.updateLabels(target);
    if (c.SetWindowTextW(self.edit, initial_utf16.ptr) == 0)
        return error.SetTitleEditorTextFailed;
    self.place(anchor, mode == .activate);

    self.visible = true;
    _ = c.ShowWindow(self.hwnd, switch (mode) {
        .activate => c.SW_SHOW,
        .offscreen_no_activate => c.SW_SHOWNA,
    });
    if (mode == .activate) {
        _ = c.SetActiveWindow(self.hwnd);
        _ = c.SetFocus(self.edit);
        _ = c.SendMessageW(self.edit, c.EM_SETSEL, 0, -1);
    }
}

pub fn hide(self: *TitleEditor, restore: bool) void {
    if (!self.visible) {
        self.target = null;
        self.invoking_surface = 0;
        self.restore_focus = null;
        return;
    }
    self.visible = false;
    self.target = null;
    const foreground = c.GetForegroundWindow();
    const may_restore = restore and
        (foreground == self.hwnd or foreground == self.owner);
    _ = c.ShowWindow(self.hwnd, c.SW_HIDE);
    if (may_restore) if (self.callbacks.restore_focus) |callback| callback(
        self.callbacks.userdata,
        self.invoking_surface,
        if (self.restore_focus) |hwnd| @intFromPtr(hwnd) else 0,
    );
    self.invoking_surface = 0;
    self.restore_focus = null;
}

pub fn ownerHidden(self: *TitleEditor) void {
    self.hide(false);
}

pub fn refreshSystemSettings(self: *TitleEditor) void {
    if (!self.created) return;
    self.updateDpi(c.GetDpiForWindow(self.hwnd)) catch |err| {
        log.warn("unable to refresh title-editor font error={}", .{err});
    };
}

pub fn isVisible(self: *const TitleEditor) bool {
    return self.visible;
}

pub fn currentTarget(self: *const TitleEditor) ?Target {
    return self.target;
}

fn ensureCreated(self: *TitleEditor) !void {
    if (self.created) return;
    errdefer self.destroyNative();

    self.hwnd = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW | c.WS_EX_CONTROLPARENT,
        self.class_name,
        std.unicode.utf8ToUtf16LeStringLiteral("Edit Ghostty Title"),
        c.WS_POPUP | c.WS_BORDER | c.WS_CLIPCHILDREN | c.WS_CLIPSIBLINGS,
        -32_000,
        -32_000,
        1,
        1,
        self.owner,
        null,
        self.instance,
        self,
    ) orelse return error.CreateTitleEditorFailed;

    self.label = try self.createControl(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        std.unicode.utf8ToUtf16LeStringLiteral("Title:"),
        c.WS_CHILD | c.WS_VISIBLE | c.SS_LEFT | c.SS_CENTERIMAGE |
            c.SS_NOPREFIX,
        label_id,
    );
    self.edit = try self.createControl(
        c.WS_EX_CLIENTEDGE,
        std.unicode.utf8ToUtf16LeStringLiteral("EDIT"),
        null,
        c.WS_CHILD | c.WS_VISIBLE | c.WS_TABSTOP | c.ES_AUTOHSCROLL,
        edit_id,
    );
    self.ok_button = try self.createControl(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("BUTTON"),
        std.unicode.utf8ToUtf16LeStringLiteral("OK"),
        c.WS_CHILD | c.WS_VISIBLE | c.WS_TABSTOP | c.BS_DEFPUSHBUTTON,
        ok_id,
    );
    self.cancel_button = try self.createControl(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("BUTTON"),
        std.unicode.utf8ToUtf16LeStringLiteral("Cancel"),
        c.WS_CHILD | c.WS_VISIBLE | c.WS_TABSTOP | c.BS_PUSHBUTTON,
        cancel_id,
    );

    for (self.interactiveControls()) |control| {
        if (c.SetWindowSubclass(
            control,
            controlProc,
            control_subclass_id,
            @intFromPtr(self),
        ) == 0) return error.SetTitleEditorSubclassFailed;
    }
    _ = c.SendMessageW(self.edit, c.EM_SETLIMITTEXT, max_title_utf16, 0);

    self.dpi = control_font.normalizeDpi(c.GetDpiForWindow(self.hwnd));
    try self.font.update(self.dpi, &self.controls());
    self.created = true;
    self.annotateAccessibility();
    self.layoutChildren();
}

fn destroyNative(self: *TitleEditor) void {
    self.visible = false;
    self.target = null;
    self.restore_focus = null;
    self.clearAccessibility();
    for (self.interactiveControls()) |control| {
        if (control != null and c.IsWindow(control) != 0) {
            _ = c.RemoveWindowSubclass(
                control,
                controlProc,
                control_subclass_id,
            );
        }
    }
    if (self.hwnd != null and c.IsWindow(self.hwnd) != 0) {
        _ = c.SetWindowLongPtrW(self.hwnd, c.GWLP_USERDATA, 0);
        if (c.DestroyWindow(self.hwnd) == 0) {
            log.warn("unable to destroy title editor error={d}", .{
                c.GetLastError(),
            });
        }
    }
    self.font.deinit();
    self.hwnd = null;
    self.label = null;
    self.edit = null;
    self.ok_button = null;
    self.cancel_button = null;
    self.created = false;
}

fn annotateAccessibility(self: *TitleEditor) void {
    const accessibility = self.callbacks.accessibility orelse return;
    const named_controls = [_]struct { hwnd: c.HWND, name: []const u8 }{
        .{ .hwnd = self.hwnd, .name = "Edit terminal title" },
        .{ .hwnd = self.edit, .name = "Title" },
    };
    for (named_controls) |control| accessibility.setName(
        self.alloc,
        control.hwnd,
        control.name,
    ) catch |err| log.warn("unable to name title-editor control error={}", .{err});
}

fn clearAccessibility(self: *TitleEditor) void {
    const accessibility = self.callbacks.accessibility orelse return;
    for (self.controls()) |control| accessibility.clear(control);
    accessibility.clear(self.hwnd);
}

fn createControl(
    self: *TitleEditor,
    ex_style: c.DWORD,
    class_name: [*:0]const u16,
    text: ?[*:0]const u16,
    style: c.DWORD,
    id: u16,
) !c.HWND {
    return c.CreateWindowExW(
        ex_style,
        class_name,
        text,
        style,
        0,
        0,
        0,
        0,
        self.hwnd,
        controlMenu(id),
        self.instance,
        null,
    ) orelse error.CreateTitleEditorControlFailed;
}

fn updateLabels(self: *TitleEditor, target: Target) !void {
    const label_text = switch (target) {
        .surface => "Surface title:",
        .tab => "Tab title:",
    };
    const window_text = switch (target) {
        .surface => "Edit Surface Title",
        .tab => "Edit Tab Title",
    };
    try setControlText(self.alloc, self.label, label_text);
    try setControlText(self.alloc, self.hwnd, window_text);
}

fn commit(self: *TitleEditor) void {
    const target = self.target orelse return;
    const length = c.GetWindowTextLengthW(self.edit);
    if (length < 0 or length > max_title_utf16) return;

    var utf16: [max_title_utf16 + 1]u16 = undefined;
    const copied = c.GetWindowTextW(self.edit, &utf16, @intCast(utf16.len));
    if (copied < 0) return;
    var utf8: [max_title_utf16 * 4]u8 = undefined;
    const utf8_len = std.unicode.utf16LeToUtf8(
        &utf8,
        utf16[0..@intCast(copied)],
    ) catch |err| {
        log.warn("unable to decode title-editor text error={}", .{err});
        return;
    };

    const callbacks = self.callbacks;
    self.hide(true);
    // The receiver may destroy this component or its owner. This must remain
    // the final operation and the borrowed stack text is valid for the call.
    callbacks.commit(callbacks.userdata, target, utf8[0..utf8_len]);
}

fn place(self: *TitleEditor, anchor: c.RECT, clamp_to_work_area: bool) void {
    self.dpi = control_font.normalizeDpi(c.GetDpiForWindow(self.owner));
    const m = metrics(self.dpi);
    var monitor_info: c.MONITORINFO = std.mem.zeroes(c.MONITORINFO);
    monitor_info.cbSize = @sizeOf(c.MONITORINFO);
    const monitor = c.MonitorFromRect(&anchor, c.MONITOR_DEFAULTTONEAREST);
    const work = if (clamp_to_work_area and monitor != null and
        c.GetMonitorInfoW(monitor, &monitor_info) != 0)
        monitor_info.rcWork
    else
        anchor;
    const work_width = @max(1, work.right - work.left);
    const work_height = @max(1, work.bottom - work.top);
    const width = @min(m.popup_width, @max(1, work_width - m.work_margin * 2));
    const height = @min(m.popup_height, @max(1, work_height - m.work_margin * 2));
    const anchor_center = anchor.left + @divTrunc(anchor.right - anchor.left, 2);
    const max_x = work.right - m.work_margin - width;
    const max_y = work.bottom - m.work_margin - height;
    const x = std.math.clamp(
        anchor_center - @divTrunc(width, 2),
        work.left + m.work_margin,
        @max(work.left + m.work_margin, max_x),
    );
    const y = std.math.clamp(
        anchor.top + @max(m.work_margin, @divTrunc(anchor.bottom - anchor.top, 8)),
        work.top + m.work_margin,
        @max(work.top + m.work_margin, max_y),
    );
    if (c.SetWindowPos(
        self.hwnd,
        null,
        x,
        y,
        width,
        height,
        c.SWP_NOACTIVATE,
    ) == 0) log.warn("unable to position title editor error={d}", .{
        c.GetLastError(),
    });
    self.layoutChildren();
}

fn updateDpi(self: *TitleEditor, dpi_: c.UINT) !void {
    const dpi = control_font.normalizeDpi(dpi_);
    try self.font.update(dpi, &self.controls());
    self.dpi = dpi;
    self.layoutChildren();
}

fn layoutChildren(self: *TitleEditor) void {
    if (!self.created and self.hwnd == null) return;
    var rect: c.RECT = undefined;
    if (c.GetClientRect(self.hwnd, &rect) == 0) return;
    const width = @max(0, rect.right - rect.left);
    const height = @max(0, rect.bottom - rect.top);
    const m = metrics(self.dpi);
    const inner_width = @max(0, width - m.padding * 2);
    const edit_width = @max(0, inner_width - m.label_width - m.spacing);
    setChildRect(
        self.label,
        m.padding,
        m.padding,
        m.label_width,
        m.control_height,
    );
    setChildRect(
        self.edit,
        m.padding + m.label_width + m.spacing,
        m.padding,
        edit_width,
        m.control_height,
    );
    const buttons_y = @max(
        m.padding + m.control_height + m.spacing,
        height - m.padding - m.control_height,
    );
    setChildRect(
        self.cancel_button,
        width - m.padding - m.button_width,
        buttons_y,
        m.button_width,
        m.control_height,
    );
    setChildRect(
        self.ok_button,
        width - m.padding - m.button_width * 2 - m.spacing,
        buttons_y,
        m.button_width,
        m.control_height,
    );
}

fn cycleFocus(self: *TitleEditor, current: c.HWND, backwards: bool) void {
    const focus_controls = [_]c.HWND{
        self.edit,
        self.ok_button,
        self.cancel_button,
    };
    var index: usize = 0;
    for (focus_controls, 0..) |control, candidate| {
        if (control == current) {
            index = candidate;
            break;
        }
    }
    index = if (backwards)
        (if (index == 0) focus_controls.len - 1 else index - 1)
    else
        (index + 1) % focus_controls.len;
    _ = c.SetFocus(focus_controls[index]);
}

fn handleControlKey(self: *TitleEditor, hwnd: c.HWND, key: c.WPARAM) bool {
    if (key == c.VK_ESCAPE) {
        self.hide(true);
        return true;
    }
    if (key == c.VK_RETURN) {
        self.commit();
        return true;
    }
    if (key == c.VK_TAB) {
        self.cycleFocus(hwnd, c.GetKeyState(c.VK_SHIFT) < 0);
        return true;
    }
    return false;
}

pub fn windowProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) callconv(.winapi) c.LRESULT {
    const self: ?*TitleEditor = if (message == c.WM_NCCREATE) create: {
        const create_struct: *const c.CREATESTRUCTW = @ptrFromInt(
            @as(usize, @bitCast(lparam)),
        );
        const parameter = create_struct.lpCreateParams orelse return 0;
        const ptr: *TitleEditor = @ptrCast(@alignCast(parameter));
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
    const editor = self orelse return c.DefWindowProcW(hwnd, message, wparam, lparam);

    switch (message) {
        c.WM_CLOSE => {
            editor.hide(true);
            return 0;
        },
        c.WM_ACTIVATE => {
            if (lowWord(wparam) == c.WA_INACTIVE and editor.visible) {
                editor.hide(true);
            }
            return 0;
        },
        c.WM_SIZE => {
            editor.layoutChildren();
            return 0;
        },
        c.WM_COMMAND => {
            const id = lowWord(wparam);
            const notification = highWord(wparam);
            if (id == ok_id and notification == c.BN_CLICKED) {
                editor.commit();
                return 0;
            }
            if (id == cancel_id and notification == c.BN_CLICKED) {
                editor.hide(true);
                return 0;
            }
        },
        c.WM_DPICHANGED => {
            const dpi: c.UINT = lowWord(wparam);
            const suggested: *const c.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (c.SetWindowPos(
                hwnd,
                null,
                suggested.left,
                suggested.top,
                suggested.right - suggested.left,
                suggested.bottom - suggested.top,
                c.SWP_NOACTIVATE | c.SWP_NOZORDER,
            ) == 0) log.warn("unable to apply title-editor DPI rect error={d}", .{
                c.GetLastError(),
            });
            editor.updateDpi(dpi) catch |err| {
                log.warn("unable to update title-editor DPI error={}", .{err});
            };
            return 0;
        },
        c.WM_SETTINGCHANGE => {
            editor.refreshSystemSettings();
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        c.WM_CTLCOLORSTATIC => {
            _ = native.setTextColorAddress(
                wparam,
                c.GetSysColor(c.COLOR_WINDOWTEXT),
            );
            _ = native.setBkColorAddress(wparam, c.GetSysColor(c.COLOR_WINDOW));
            if (c.GetSysColorBrush(c.COLOR_WINDOW)) |brush| {
                return @bitCast(@intFromPtr(brush));
            }
        },
        c.WM_NCDESTROY => {
            _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            editor.hwnd = null;
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, message, wparam, lparam);
}

fn controlProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
    _: c.UINT_PTR,
    ref_data: c.DWORD_PTR,
) callconv(.winapi) c.LRESULT {
    const self: *TitleEditor = @ptrFromInt(ref_data);
    switch (message) {
        c.WM_KEYDOWN => if (self.handleControlKey(hwnd, wparam)) return 0,
        c.WM_CHAR => if (wparam == '\r' or wparam == '\t' or wparam == 0x1b)
            return 0,
        c.WM_NCDESTROY => self.clearControl(hwnd),
        else => {},
    }
    return c.DefSubclassProc(hwnd, message, wparam, lparam);
}

fn clearControl(self: *TitleEditor, hwnd: c.HWND) void {
    if (self.edit == hwnd) self.edit = null;
    if (self.ok_button == hwnd) self.ok_button = null;
    if (self.cancel_button == hwnd) self.cancel_button = null;
}

fn controls(self: *const TitleEditor) [4]c.HWND {
    return .{ self.label, self.edit, self.ok_button, self.cancel_button };
}

fn interactiveControls(self: *const TitleEditor) [3]c.HWND {
    return .{ self.edit, self.ok_button, self.cancel_button };
}

fn metrics(dpi: c.UINT) Metrics {
    return .{
        .padding = @max(1, control_font.scale(dpi, 12)),
        .spacing = @max(1, control_font.scale(dpi, 8)),
        .control_height = @max(1, control_font.scale(dpi, 30)),
        .label_width = @max(1, control_font.scale(dpi, 96)),
        .button_width = @max(1, control_font.scale(dpi, 84)),
        .popup_width = @max(1, control_font.scale(dpi, 520)),
        .popup_height = @max(1, control_font.scale(dpi, 108)),
        .work_margin = @max(1, control_font.scale(dpi, 8)),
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
        c.SWP_NOACTIVATE | c.SWP_NOZORDER,
    );
}

fn setControlText(
    alloc: std.mem.Allocator,
    hwnd: c.HWND,
    text: []const u8,
) !void {
    const utf16 = try std.unicode.utf8ToUtf16LeAllocZ(alloc, text);
    defer alloc.free(utf16);
    if (c.SetWindowTextW(hwnd, utf16.ptr) == 0)
        return error.SetTitleEditorLabelFailed;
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

test "Win32 title editor owns controls commits exact targets and tears down" {
    const testing = std.testing;
    const Test = struct {
        commits: usize = 0,
        target: ?Target = null,
        text: [128]u8 = undefined,
        text_len: usize = 0,
        editor: ?*TitleEditor = null,
        destroy_on_commit: bool = false,

        fn commit(userdata: *anyopaque, target: Target, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.commits += 1;
            self.target = target;
            self.text_len = @min(text.len, self.text.len);
            @memcpy(self.text[0..self.text_len], text[0..self.text_len]);
            if (self.destroy_on_commit) self.editor.?.deinit();
        }

        fn ownerProc(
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
    const owner_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttyTitleEditorOwnerTest",
    );
    const editor_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttyTitleEditorTest",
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
    const editor_wc: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = c.CS_HREDRAW | c.CS_VREDRAW,
        .lpfnWndProc = windowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = c.GetSysColorBrush(c.COLOR_WINDOW),
        .lpszMenuName = null,
        .lpszClassName = editor_class,
        .hIconSm = null,
    };
    try testing.expect(c.RegisterClassExW(&editor_wc) != 0);
    defer _ = c.UnregisterClassW(editor_class, instance);
    const owner = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW | c.WS_EX_NOACTIVATE,
        owner_class,
        std.unicode.utf8ToUtf16LeStringLiteral("Owner"),
        c.WS_OVERLAPPEDWINDOW,
        -32_000,
        -32_000,
        800,
        600,
        null,
        null,
        instance,
        null,
    ) orelse return error.CreateTestOwnerFailed;
    defer _ = c.DestroyWindow(owner);
    _ = c.ShowWindow(owner, c.SW_SHOWNA);

    const anchor: c.RECT = .{
        .left = -32_000,
        .top = -32_000,
        .right = -31_200,
        .bottom = -31_400,
    };
    var state: Test = .{};
    var editor: TitleEditor = .{};
    editor.init(testing.allocator, instance, owner, editor_class, .{
        .userdata = &state,
        .commit = Test.commit,
    });
    state.editor = &editor;
    defer editor.deinit();

    try editor.showWithMode(
        41,
        .{ .surface = 41 },
        "shell 日本語",
        anchor,
        .offscreen_no_activate,
    );
    try testing.expect(editor.isVisible());
    try testing.expectEqual(owner, c.GetWindow(editor.hwnd, c.GW_OWNER));
    try testing.expectEqual(@as(usize, 41), editor.currentTarget().?.surface);
    _ = c.SendMessageW(editor.ok_button, c.BM_CLICK, 0, 0);
    try testing.expect(!editor.isVisible());
    try testing.expectEqual(@as(usize, 1), state.commits);
    try testing.expectEqual(@as(usize, 41), state.target.?.surface);
    try testing.expectEqualStrings(
        "shell 日本語",
        state.text[0..state.text_len],
    );

    try editor.showWithMode(
        42,
        .{ .surface = 42 },
        "replace",
        anchor,
        .offscreen_no_activate,
    );
    const whitespace = std.unicode.utf8ToUtf16LeStringLiteral("   ");
    try testing.expect(c.SetWindowTextW(editor.edit, whitespace) != 0);
    _ = c.SendMessageW(editor.ok_button, c.BM_CLICK, 0, 0);
    try testing.expect(!editor.isVisible());
    try testing.expectEqual(@as(usize, 2), state.commits);
    try testing.expectEqual(@as(usize, 42), state.target.?.surface);
    try testing.expectEqualStrings("   ", state.text[0..state.text_len]);

    try editor.showWithMode(
        73,
        .{ .tab = 73 },
        "tab",
        anchor,
        .offscreen_no_activate,
    );
    try testing.expect(c.SetWindowTextW(editor.edit, null) != 0);
    _ = c.SendMessageW(editor.edit, c.WM_KEYDOWN, c.VK_RETURN, 0);
    try testing.expectEqual(@as(usize, 3), state.commits);
    try testing.expectEqual(@as(usize, 73), state.target.?.tab);
    try testing.expectEqualStrings("", state.text[0..state.text_len]);

    try editor.showWithMode(
        99,
        .{ .surface = 99 },
        "cancel",
        anchor,
        .offscreen_no_activate,
    );
    _ = c.SendMessageW(editor.edit, c.WM_KEYDOWN, c.VK_ESCAPE, 0);
    try testing.expect(!editor.isVisible());
    try testing.expectEqual(@as(usize, 3), state.commits);

    try editor.showWithMode(
        100,
        .{ .surface = 100 },
        "hidden",
        anchor,
        .offscreen_no_activate,
    );
    editor.ownerHidden();
    try testing.expect(!editor.isVisible());
    try testing.expectEqual(@as(usize, 3), state.commits);

    try editor.showWithMode(
        101,
        .{ .tab = 101 },
        "font",
        anchor,
        .offscreen_no_activate,
    );
    try editor.updateDpi(96);
    const normal_font = try control_font.logFont(editor.font.handle);
    try editor.updateDpi(192);
    const scaled_font = try control_font.logFont(editor.font.handle);
    try testing.expect(@abs(scaled_font.lfHeight) > @abs(normal_font.lfHeight));

    state.destroy_on_commit = true;
    _ = c.SendMessageW(editor.ok_button, c.BM_CLICK, 0, 0);
    try testing.expect(!editor.initialized);
    try testing.expectEqual(@as(usize, 4), state.commits);
    editor.deinit();
}

test "Win32 title editor unwinds invalid native class" {
    const testing = std.testing;
    const Test = struct {
        fn commit(_: *anyopaque, _: Target, _: []const u8) void {}
    };
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const static_class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const owner = c.CreateWindowExW(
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
    ) orelse return error.CreateTestOwnerFailed;
    defer _ = c.DestroyWindow(owner);

    var userdata: u8 = 0;
    var editor: TitleEditor = .{};
    editor.init(
        testing.allocator,
        instance,
        owner,
        std.unicode.utf8ToUtf16LeStringLiteral("MissingTitleEditorClass"),
        .{ .userdata = &userdata, .commit = Test.commit },
    );
    defer editor.deinit();
    try testing.expectError(error.CreateTitleEditorFailed, editor.showWithMode(
        1,
        .{ .surface = 1 },
        "value",
        .{ .left = -32_000, .top = -32_000, .right = -31_800, .bottom = -31_900 },
        .offscreen_no_activate,
    ));
    try testing.expect(!editor.created);
    try testing.expect(editor.hwnd == null);
}
