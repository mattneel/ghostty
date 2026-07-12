//! Native Window-owned command palette popup for the Win32 runtime.

const CommandPalette = @This();

const std = @import("std");
const input = @import("../../input.zig");
const c = @import("../../os/windows/c.zig").c;
const CommandPaletteModel = @import("CommandPaletteModel.zig");
const control_font = @import("ControlFont.zig");
const native = @import("native.zig");
const Accessibility = @import("Accessibility.zig");

const log = std.log.scoped(.win32);
const control_subclass_id: c.UINT_PTR = 1;

const query_label_id: u16 = 2000;
const query_id: u16 = 2008;
const close_id: u16 = 2016;
const results_id: u16 = 2024;
const description_id: u16 = 2032;

const nm_click: c.UINT = @bitCast(@as(c.INT, -2));
const nm_return: c.UINT = @bitCast(@as(c.INT, -4));
const lvn_itemchanged: c.UINT = @bitCast(@as(c.INT, -101));

const ShowMode = enum { activate, offscreen_no_activate };

pub const Callbacks = struct {
    userdata: *anyopaque,
    accessibility: ?*Accessibility = null,
    populate: *const fn (*anyopaque, *CommandPalette) anyerror!void,
    activate: *const fn (
        *anyopaque,
        usize,
        *const CommandPaletteModel.Payload,
    ) void,
    restore_focus: ?*const fn (*anyopaque, usize, usize) void = null,
};

const Metrics = struct {
    padding: i32,
    spacing: i32,
    query_height: i32,
    query_label_width: i32,
    close_width: i32,
    description_height: i32,
    popup_width: i32,
    popup_height: i32,
    work_margin: i32,
};

alloc: std.mem.Allocator = undefined,
instance: c.HINSTANCE = null,
owner: c.HWND = null,
class_name: [*:0]const u16 = undefined,
callbacks: Callbacks = undefined,
model: CommandPaletteModel = .{},
hwnd: c.HWND = null,
query_label: c.HWND = null,
query: c.HWND = null,
close_button: c.HWND = null,
results: c.HWND = null,
description: c.HWND = null,
font: control_font.Message = .{},
dpi: c.UINT = c.USER_DEFAULT_SCREEN_DPI,
invoking_surface: usize = 0,
restore_focus: c.HWND = null,
setting_query: bool = false,
setting_results: bool = false,
visible: bool = false,
created: bool = false,
initialized: bool = false,

pub fn init(
    self: *CommandPalette,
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
    self.model.init(alloc);
}

pub fn deinit(self: *CommandPalette) void {
    if (!self.initialized) return;
    self.visible = false;
    self.destroyNative();
    self.model.deinit();
    self.* = .{};
}

pub fn toggle(
    self: *CommandPalette,
    invoking_surface: usize,
    anchor: c.RECT,
) !void {
    if (self.visible) {
        self.hide(true);
        return;
    }
    try self.show(invoking_surface, anchor);
}

pub fn show(
    self: *CommandPalette,
    invoking_surface: usize,
    anchor: c.RECT,
) !void {
    try self.showWithMode(invoking_surface, anchor, .activate);
}

fn showWithMode(
    self: *CommandPalette,
    invoking_surface: usize,
    anchor: c.RECT,
    mode: ShowMode,
) !void {
    try self.ensureCreated();
    self.model.reset();
    try self.callbacks.populate(self.callbacks.userdata, self);
    try self.model.finish();
    self.invoking_surface = invoking_surface;
    self.restore_focus = c.GetFocus();
    self.setting_query = true;
    _ = c.SetWindowTextW(self.query, null);
    self.setting_query = false;
    try self.rebuildRows();
    self.place(anchor, mode == .activate);

    self.visible = true;
    _ = c.ShowWindow(self.hwnd, switch (mode) {
        .activate => c.SW_SHOW,
        .offscreen_no_activate => c.SW_SHOWNA,
    });
    if (mode == .activate) {
        _ = c.SetActiveWindow(self.hwnd);
        _ = c.SetFocus(self.query);
        _ = c.SendMessageW(self.query, c.EM_SETSEL, 0, -1);
    }
}

pub fn hide(self: *CommandPalette, restore: bool) void {
    if (!self.visible) return;
    self.visible = false;
    const foreground = c.GetForegroundWindow();
    const may_restore = restore and
        (foreground == self.hwnd or foreground == self.owner);
    _ = c.ShowWindow(self.hwnd, c.SW_HIDE);
    if (may_restore) if (self.callbacks.restore_focus) |callback| callback(
        self.callbacks.userdata,
        self.invoking_surface,
        if (self.restore_focus) |hwnd| @intFromPtr(hwnd) else 0,
    );
    self.restore_focus = null;
}

pub fn ownerHidden(self: *CommandPalette) void {
    self.hide(false);
}

pub fn refreshSystemSettings(self: *CommandPalette) void {
    if (!self.created) return;
    self.updateDpi(c.GetDpiForWindow(self.hwnd)) catch |err| {
        log.warn("unable to refresh command-palette font error={}", .{err});
    };
}

pub fn addCommand(
    self: *CommandPalette,
    command: input.Command,
    shortcut: []const u8,
) !void {
    try self.model.addCommand(command, shortcut);
}

pub fn addJump(
    self: *CommandPalette,
    title: []const u8,
    description: []const u8,
    surface_address: usize,
) !void {
    try self.model.addJump(title, description, surface_address);
}

pub fn isVisible(self: *const CommandPalette) bool {
    return self.visible;
}

fn ensureCreated(self: *CommandPalette) !void {
    if (self.created) return;
    errdefer self.destroyNative();

    self.hwnd = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW | c.WS_EX_CONTROLPARENT,
        self.class_name,
        std.unicode.utf8ToUtf16LeStringLiteral("Ghostty Command Palette"),
        c.WS_POPUP | c.WS_BORDER | c.WS_CLIPCHILDREN | c.WS_CLIPSIBLINGS,
        -32_000,
        -32_000,
        1,
        1,
        self.owner,
        null,
        self.instance,
        self,
    ) orelse return error.CreateCommandPaletteFailed;

    self.query_label = try self.createControl(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        std.unicode.utf8ToUtf16LeStringLiteral("Command:"),
        c.WS_CHILD | c.WS_VISIBLE | c.SS_LEFT | c.SS_CENTERIMAGE | c.SS_NOPREFIX,
        query_label_id,
    );
    self.query = try self.createControl(
        c.WS_EX_CLIENTEDGE,
        std.unicode.utf8ToUtf16LeStringLiteral("EDIT"),
        null,
        c.WS_CHILD | c.WS_VISIBLE | c.WS_TABSTOP | c.ES_AUTOHSCROLL,
        query_id,
    );
    self.close_button = try self.createControl(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("BUTTON"),
        std.unicode.utf8ToUtf16LeStringLiteral("×"),
        c.WS_CHILD | c.WS_VISIBLE | c.WS_TABSTOP | c.BS_PUSHBUTTON,
        close_id,
    );
    self.results = try self.createControl(
        0,
        native.list_view_class_name,
        null,
        c.WS_CHILD | c.WS_VISIBLE | c.WS_TABSTOP | c.WS_BORDER |
            c.WS_VSCROLL | c.LVS_REPORT | c.LVS_SINGLESEL |
            c.LVS_SHOWSELALWAYS | c.LVS_NOCOLUMNHEADER,
        results_id,
    );
    self.description = try self.createControl(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        null,
        c.WS_CHILD | c.WS_VISIBLE | c.SS_LEFT | c.SS_CENTERIMAGE |
            c.SS_ENDELLIPSIS | c.SS_NOPREFIX,
        description_id,
    );

    for (self.interactiveControls()) |control| {
        if (c.SetWindowSubclass(
            control,
            controlProc,
            control_subclass_id,
            @intFromPtr(self),
        ) == 0) return error.SetCommandPaletteSubclassFailed;
    }

    const cue = std.unicode.utf8ToUtf16LeStringLiteral("Execute a command…");
    _ = c.SendMessageW(self.query, c.EM_SETCUEBANNER, 1, ptrLParam(cue.ptr));
    const extended: c.DWORD = c.LVS_EX_FULLROWSELECT | c.LVS_EX_DOUBLEBUFFER |
        c.LVS_EX_LABELTIP;
    _ = c.SendMessageW(
        self.results,
        c.LVM_SETEXTENDEDLISTVIEWSTYLE,
        extended,
        extended,
    );
    try self.insertColumn(0, "Command");
    try self.insertColumn(1, "Action");
    try self.insertColumn(2, "Shortcut");

    self.dpi = control_font.normalizeDpi(c.GetDpiForWindow(self.hwnd));
    try self.font.update(self.dpi, &self.controls());
    self.created = true;
    self.annotateAccessibility();
    self.layoutChildren();
}

fn destroyNative(self: *CommandPalette) void {
    self.visible = false;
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
            log.warn("unable to destroy command palette error={d}", .{
                c.GetLastError(),
            });
        }
    }
    self.font.deinit();
    self.hwnd = null;
    self.query_label = null;
    self.query = null;
    self.close_button = null;
    self.results = null;
    self.description = null;
    self.created = false;
}

fn annotateAccessibility(self: *CommandPalette) void {
    const accessibility = self.callbacks.accessibility orelse return;
    const named_controls = [_]struct { hwnd: c.HWND, name: []const u8 }{
        .{ .hwnd = self.hwnd, .name = "Command palette" },
        .{ .hwnd = self.query, .name = "Search commands" },
        .{ .hwnd = self.close_button, .name = "Close command palette" },
        .{ .hwnd = self.results, .name = "Command results" },
    };
    for (named_controls) |control| accessibility.setName(
        self.alloc,
        control.hwnd,
        control.name,
    ) catch |err| log.warn("unable to name command-palette control error={}", .{err});
}

fn clearAccessibility(self: *CommandPalette) void {
    const accessibility = self.callbacks.accessibility orelse return;
    for (self.controls()) |control| accessibility.clear(control);
    accessibility.clear(self.hwnd);
}

fn createControl(
    self: *CommandPalette,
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
    ) orelse error.CreateCommandPaletteControlFailed;
}

fn insertColumn(self: *CommandPalette, index: c_int, title: []const u8) !void {
    const utf16 = try std.unicode.utf8ToUtf16LeAllocZ(self.alloc, title);
    defer self.alloc.free(utf16);
    var column: c.LVCOLUMNW = std.mem.zeroes(c.LVCOLUMNW);
    column.mask = c.LVCF_FMT | c.LVCF_TEXT | c.LVCF_WIDTH | c.LVCF_SUBITEM;
    column.fmt = c.LVCFMT_LEFT;
    column.cx = 100;
    column.pszText = utf16.ptr;
    column.iSubItem = index;
    if (c.SendMessageW(
        self.results,
        c.LVM_INSERTCOLUMNW,
        @intCast(index),
        ptrLParam(&column),
    ) < 0) return error.InsertCommandPaletteColumnFailed;
}

fn rebuildRows(self: *CommandPalette) !void {
    self.setting_results = true;
    defer self.setting_results = false;
    _ = c.SendMessageW(self.results, c.LVM_DELETEALLITEMS, 0, 0);

    for (0..self.model.count()) |row| {
        const entry = self.model.entryAt(row).?;
        const title = try std.unicode.utf8ToUtf16LeAllocZ(self.alloc, entry.title);
        defer self.alloc.free(title);
        const action = try std.unicode.utf8ToUtf16LeAllocZ(self.alloc, entry.action_key);
        defer self.alloc.free(action);
        const shortcut = try std.unicode.utf8ToUtf16LeAllocZ(self.alloc, entry.shortcut);
        defer self.alloc.free(shortcut);

        var item: c.LVITEMW = std.mem.zeroes(c.LVITEMW);
        item.mask = c.LVIF_TEXT | c.LVIF_PARAM;
        item.iItem = @intCast(row);
        item.iSubItem = 0;
        item.pszText = title.ptr;
        item.lParam = @intCast(row);
        if (c.SendMessageW(
            self.results,
            c.LVM_INSERTITEMW,
            0,
            ptrLParam(&item),
        ) < 0) return error.InsertCommandPaletteItemFailed;
        try self.setSubitem(@intCast(row), 1, action.ptr);
        try self.setSubitem(@intCast(row), 2, shortcut.ptr);
    }

    if (self.model.selected) |selected| self.selectRow(selected);
    try self.updateDescription();
}

fn setSubitem(
    self: *CommandPalette,
    row: c_int,
    column: c_int,
    text: [*:0]u16,
) !void {
    var item: c.LVITEMW = std.mem.zeroes(c.LVITEMW);
    item.iSubItem = column;
    item.pszText = text;
    if (c.SendMessageW(
        self.results,
        c.LVM_SETITEMTEXTW,
        @intCast(row),
        ptrLParam(&item),
    ) == 0) return error.SetCommandPaletteSubitemFailed;
}

fn filterFromQuery(self: *CommandPalette) void {
    if (self.setting_query) return;
    const text = self.readQuery() catch |err| {
        log.warn("unable to read command-palette query error={}", .{err});
        return;
    };
    defer self.alloc.free(text);
    self.model.filter(text) catch |err| {
        log.warn("unable to filter command palette error={}", .{err});
        return;
    };
    self.rebuildRows() catch |err| {
        log.warn("unable to rebuild command-palette rows error={}", .{err});
    };
}

fn readQuery(self: *CommandPalette) ![]u8 {
    const length = c.GetWindowTextLengthW(self.query);
    if (length < 0) return error.GetCommandPaletteTextLengthFailed;
    const units = try self.alloc.alloc(u16, @as(usize, @intCast(length)) + 1);
    defer self.alloc.free(units);
    const copied = c.GetWindowTextW(self.query, units.ptr, @intCast(units.len));
    if (copied < 0) return error.GetCommandPaletteTextFailed;
    return try std.unicode.utf16LeToUtf8Alloc(
        self.alloc,
        units[0..@intCast(copied)],
    );
}

fn selectRow(self: *CommandPalette, row: usize) void {
    if (!self.model.select(row)) return;
    var clear: c.LVITEMW = std.mem.zeroes(c.LVITEMW);
    clear.stateMask = c.LVIS_SELECTED | c.LVIS_FOCUSED;
    _ = c.SendMessageW(
        self.results,
        c.LVM_SETITEMSTATE,
        @bitCast(@as(isize, -1)),
        ptrLParam(&clear),
    );
    var select_: c.LVITEMW = std.mem.zeroes(c.LVITEMW);
    select_.stateMask = c.LVIS_SELECTED | c.LVIS_FOCUSED;
    select_.state = select_.stateMask;
    _ = c.SendMessageW(
        self.results,
        c.LVM_SETITEMSTATE,
        row,
        ptrLParam(&select_),
    );
    _ = c.SendMessageW(self.results, c.LVM_ENSUREVISIBLE, row, 0);
    self.updateDescription() catch {};
}

fn syncSelectionFromControl(self: *CommandPalette) void {
    if (self.setting_results) return;
    const row = c.SendMessageW(
        self.results,
        c.LVM_GETNEXTITEM,
        @bitCast(@as(isize, -1)),
        c.LVNI_SELECTED,
    );
    if (row < 0) return;
    if (self.model.select(@intCast(row))) {
        self.updateDescription() catch {};
    }
}

fn moveSelection(self: *CommandPalette, direction: CommandPaletteModel.Direction) void {
    if (!self.model.move(direction)) return;
    self.selectRow(self.model.selected.?);
}

fn updateDescription(self: *CommandPalette) !void {
    const text = if (self.model.selectedEntry()) |entry|
        (if (entry.description.len > 0) entry.description else entry.action_key)
    else
        "No matching commands";
    try self.setControlText(self.description, text);
}

fn setControlText(self: *CommandPalette, hwnd: c.HWND, text: []const u8) !void {
    const utf16 = try std.unicode.utf8ToUtf16LeAllocZ(self.alloc, text);
    defer self.alloc.free(utf16);
    if (c.SetWindowTextW(hwnd, utf16.ptr) == 0)
        return error.SetCommandPaletteTextFailed;
}

fn activateSelected(self: *CommandPalette) void {
    const entry = self.model.selectedEntry() orelse return;
    const payload = &entry.payload;
    const invoking_surface = self.invoking_surface;
    self.hide(true);
    // The callback may synchronously destroy this palette and its owner. It is
    // deliberately the final operation in this function.
    self.callbacks.activate(
        self.callbacks.userdata,
        invoking_surface,
        payload,
    );
}

fn place(self: *CommandPalette, anchor: c.RECT, clamp_to_work_area: bool) void {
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
        anchor.top + @max(m.work_margin, @divTrunc(anchor.bottom - anchor.top, 20)),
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
    ) == 0) log.warn("unable to position command palette error={d}", .{
        c.GetLastError(),
    });
    self.layoutChildren();
}

fn updateDpi(self: *CommandPalette, dpi_: c.UINT) !void {
    const dpi = control_font.normalizeDpi(dpi_);
    try self.font.update(dpi, &self.controls());
    self.dpi = dpi;
    self.layoutChildren();
}

fn layoutChildren(self: *CommandPalette) void {
    if (!self.created and self.hwnd == null) return;
    var rect: c.RECT = undefined;
    if (c.GetClientRect(self.hwnd, &rect) == 0) return;
    const width = @max(0, rect.right - rect.left);
    const height = @max(0, rect.bottom - rect.top);
    const m = metrics(self.dpi);
    const inner_width = @max(0, width - m.padding * 2);
    const query_width = @max(
        0,
        inner_width - m.query_label_width - m.close_width - m.spacing * 2,
    );
    setChildRect(
        self.query_label,
        m.padding,
        m.padding,
        m.query_label_width,
        m.query_height,
    );
    setChildRect(
        self.query,
        m.padding + m.query_label_width + m.spacing,
        m.padding,
        query_width,
        m.query_height,
    );
    setChildRect(
        self.close_button,
        width - m.padding - m.close_width,
        m.padding,
        m.close_width,
        m.query_height,
    );
    const results_y = m.padding + m.query_height + m.spacing;
    const description_y = @max(results_y, height - m.padding - m.description_height);
    setChildRect(
        self.results,
        m.padding,
        results_y,
        inner_width,
        @max(0, description_y - m.spacing - results_y),
    );
    setChildRect(
        self.description,
        m.padding,
        description_y,
        inner_width,
        m.description_height,
    );

    const command_width = @divTrunc(inner_width * 55, 100);
    const action_width = @divTrunc(inner_width * 28, 100);
    const shortcut_width = @max(0, inner_width - command_width - action_width);
    setColumnWidth(self.results, 0, command_width);
    setColumnWidth(self.results, 1, action_width);
    setColumnWidth(self.results, 2, shortcut_width);
}

fn cycleFocus(self: *CommandPalette, current: c.HWND, backwards: bool) void {
    const focus_controls = [_]c.HWND{ self.query, self.results, self.close_button };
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

fn handleControlKey(self: *CommandPalette, hwnd: c.HWND, key: c.WPARAM) bool {
    const ctrl = c.GetKeyState(c.VK_CONTROL) < 0;
    const shift = c.GetKeyState(c.VK_SHIFT) < 0;
    if (key == c.VK_ESCAPE) {
        self.hide(true);
        return true;
    }
    if (key == c.VK_RETURN) {
        self.activateSelected();
        return true;
    }
    if (key == c.VK_UP or (ctrl and key == 'P')) {
        self.moveSelection(.up);
        return true;
    }
    if (key == c.VK_DOWN or (ctrl and key == 'N')) {
        self.moveSelection(.down);
        return true;
    }
    if (key == c.VK_TAB) {
        self.cycleFocus(hwnd, shift);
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
    const self: ?*CommandPalette = if (message == c.WM_NCCREATE) create: {
        const create_struct: *const c.CREATESTRUCTW = @ptrFromInt(
            @as(usize, @bitCast(lparam)),
        );
        const parameter = create_struct.lpCreateParams orelse return 0;
        const ptr: *CommandPalette = @ptrCast(@alignCast(parameter));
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
    const palette = self orelse return c.DefWindowProcW(hwnd, message, wparam, lparam);

    switch (message) {
        c.WM_CLOSE => {
            palette.hide(true);
            return 0;
        },
        c.WM_ACTIVATE => {
            if (lowWord(wparam) == c.WA_INACTIVE and palette.visible) {
                palette.hide(true);
            }
            return 0;
        },
        c.WM_SIZE => {
            palette.layoutChildren();
            return 0;
        },
        c.WM_COMMAND => {
            const id = lowWord(wparam);
            const notification = highWord(wparam);
            if (id == query_id and notification == c.EN_CHANGE) {
                palette.filterFromQuery();
                return 0;
            }
            if (id == close_id and notification == c.BN_CLICKED) {
                palette.hide(true);
                return 0;
            }
        },
        c.WM_NOTIFY => {
            const header: *const c.NMHDR = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (header.hwndFrom == palette.results) {
                if (header.code == lvn_itemchanged) {
                    palette.syncSelectionFromControl();
                    return 0;
                }
                if (header.code == nm_return) {
                    palette.activateSelected();
                    return 0;
                }
                if (header.code == nm_click) {
                    const activation: *const c.NMITEMACTIVATE = @ptrCast(@alignCast(header));
                    if (activation.iItem >= 0 and
                        palette.model.select(@intCast(activation.iItem)))
                    {
                        palette.activateSelected();
                    }
                    return 0;
                }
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
            ) == 0) log.warn("unable to apply command-palette DPI rect error={d}", .{
                c.GetLastError(),
            });
            palette.updateDpi(dpi) catch |err| {
                log.warn("unable to update command-palette DPI error={}", .{err});
            };
            return 0;
        },
        c.WM_SETTINGCHANGE => {
            palette.refreshSystemSettings();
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
            palette.hwnd = null;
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
    const self: *CommandPalette = @ptrFromInt(ref_data);
    switch (message) {
        c.WM_KEYDOWN => if (self.handleControlKey(hwnd, wparam)) return 0,
        c.WM_CHAR => if (wparam == '\r' or wparam == '\t' or wparam == 0x1b or
            wparam == 0x10 or wparam == 0x0e) return 0,
        c.WM_NCDESTROY => self.clearControl(hwnd),
        else => {},
    }
    return c.DefSubclassProc(hwnd, message, wparam, lparam);
}

fn clearControl(self: *CommandPalette, hwnd: c.HWND) void {
    if (self.query == hwnd) self.query = null;
    if (self.close_button == hwnd) self.close_button = null;
    if (self.results == hwnd) self.results = null;
}

fn controls(self: *const CommandPalette) [5]c.HWND {
    return .{
        self.query_label,
        self.query,
        self.close_button,
        self.results,
        self.description,
    };
}

fn interactiveControls(self: *const CommandPalette) [3]c.HWND {
    return .{ self.query, self.close_button, self.results };
}

fn metrics(dpi: c.UINT) Metrics {
    return .{
        .padding = @max(1, control_font.scale(dpi, 10)),
        .spacing = @max(1, control_font.scale(dpi, 6)),
        .query_height = @max(1, control_font.scale(dpi, 30)),
        .query_label_width = @max(1, control_font.scale(dpi, 72)),
        .close_width = @max(1, control_font.scale(dpi, 34)),
        .description_height = @max(1, control_font.scale(dpi, 28)),
        .popup_width = @max(1, control_font.scale(dpi, 700)),
        .popup_height = @max(1, control_font.scale(dpi, 380)),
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

fn setColumnWidth(hwnd: c.HWND, column: usize, width: i32) void {
    if (hwnd == null) return;
    _ = c.SendMessageW(
        hwnd,
        c.LVM_SETCOLUMNWIDTH,
        column,
        @bitCast(@as(isize, width)),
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

test "Win32 command palette owns native controls, filters, and activates" {
    const testing = std.testing;
    const Test = struct {
        activations: usize = 0,
        invocation: usize = 0,
        action: ?input.Binding.Action.Key = null,
        palette: ?*CommandPalette = null,
        destroy_on_activate: bool = false,

        fn populate(userdata: *anyopaque, palette: *CommandPalette) anyerror!void {
            _ = userdata;
            try palette.addCommand(.{
                .title = "New Tab",
                .description = "Open a new tab.",
                .action = .new_tab,
            }, "Ctrl+Shift+T");
            try palette.addCommand(.{
                .title = "Straße öffnen",
                .description = "Unicode command.",
                .action = .open_config,
            }, "");
            try palette.addJump("Focus: shell", "C:\\src", 42);
        }

        fn activate(
            userdata: *anyopaque,
            invocation: usize,
            payload: *const CommandPaletteModel.Payload,
        ) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.activations += 1;
            self.invocation = invocation;
            self.action = switch (payload.*) {
                .command => |action| action,
                .jump => null,
            };
            if (self.destroy_on_activate) self.palette.?.deinit();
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
        .dwICC = c.ICC_STANDARD_CLASSES | c.ICC_LISTVIEW_CLASSES,
    };
    try testing.expect(c.InitCommonControlsEx(&common_controls) != 0);
    const com_initialized = c.CoInitializeEx(
        null,
        c.COINIT_APARTMENTTHREADED | c.COINIT_DISABLE_OLE1DDE,
    );
    if (com_initialized < 0 and com_initialized != c.RPC_E_CHANGED_MODE)
        return error.CoInitializeFailed;
    defer if (com_initialized >= 0) c.CoUninitialize();
    var accessibility: Accessibility = .{};
    try accessibility.init();
    defer accessibility.deinit();
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const owner_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttyCommandPaletteOwnerTest",
    );
    const palette_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttyCommandPaletteTest",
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
    const palette_wc: c.WNDCLASSEXW = .{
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
        .lpszClassName = palette_class,
        .hIconSm = null,
    };
    try testing.expect(c.RegisterClassExW(&palette_wc) != 0);
    defer _ = c.UnregisterClassW(palette_class, instance);
    const owner = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW,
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

    var state: Test = .{};
    var palette: CommandPalette = .{};
    palette.init(testing.allocator, instance, owner, palette_class, .{
        .userdata = &state,
        .accessibility = &accessibility,
        .populate = Test.populate,
        .activate = Test.activate,
    });
    state.palette = &palette;
    defer palette.deinit();
    try palette.showWithMode(99, .{
        .left = -32_000,
        .top = -32_000,
        .right = -31_200,
        .bottom = -31_400,
    }, .offscreen_no_activate);
    try testing.expect(palette.isVisible());
    try testing.expectEqual(@as(c.LRESULT, 3), c.SendMessageW(
        palette.results,
        c.LVM_GETITEMCOUNT,
        0,
        0,
    ));
    try testing.expectEqual(owner, c.GetWindow(palette.hwnd, c.GW_OWNER));
    const query_name = try Accessibility.readName(testing.allocator, palette.query);
    defer testing.allocator.free(query_name);
    try testing.expectEqualStrings("Search commands", query_name);
    const close_name = try Accessibility.readName(testing.allocator, palette.close_button);
    defer testing.allocator.free(close_name);
    try testing.expectEqualStrings("Close command palette", close_name);

    const query = std.unicode.utf8ToUtf16LeStringLiteral("STRASSE");
    try testing.expect(c.SetWindowTextW(palette.query, query) != 0);
    try testing.expectEqual(@as(c.LRESULT, 1), c.SendMessageW(
        palette.results,
        c.LVM_GETITEMCOUNT,
        0,
        0,
    ));
    _ = c.SendMessageW(palette.query, c.WM_KEYDOWN, c.VK_RETURN, 0);
    try testing.expect(!palette.isVisible());
    try testing.expectEqual(@as(usize, 1), state.activations);
    try testing.expectEqual(@as(usize, 99), state.invocation);
    try testing.expectEqual(input.Binding.Action.Key.open_config, state.action.?);

    try palette.showWithMode(100, .{
        .left = -32_000,
        .top = -32_000,
        .right = -31_200,
        .bottom = -31_400,
    }, .offscreen_no_activate);
    try testing.expectEqual(@as(c_int, 0), c.GetWindowTextLengthW(palette.query));
    try testing.expectEqual(@as(?usize, 0), palette.model.selected);
    _ = c.SendMessageW(palette.query, c.WM_KEYDOWN, c.VK_DOWN, 0);
    try testing.expectEqual(@as(?usize, 1), palette.model.selected);
    _ = c.SendMessageW(palette.query, c.WM_KEYDOWN, c.VK_UP, 0);
    try testing.expectEqual(@as(?usize, 0), palette.model.selected);

    try palette.updateDpi(96);
    const normal_font = try control_font.logFont(palette.font.handle);
    try palette.updateDpi(192);
    const scaled_font = try control_font.logFont(palette.font.handle);
    try testing.expect(@abs(scaled_font.lfHeight) > @abs(normal_font.lfHeight));

    const missing = std.unicode.utf8ToUtf16LeStringLiteral("not present");
    try testing.expect(c.SetWindowTextW(palette.query, missing) != 0);
    try testing.expectEqual(@as(c.LRESULT, 0), c.SendMessageW(
        palette.results,
        c.LVM_GETITEMCOUNT,
        0,
        0,
    ));
    _ = c.SendMessageW(palette.query, c.WM_KEYDOWN, c.VK_RETURN, 0);
    try testing.expect(palette.isVisible());
    try testing.expectEqual(@as(usize, 1), state.activations);
    _ = c.SendMessageW(palette.query, c.WM_KEYDOWN, c.VK_ESCAPE, 0);
    try testing.expect(!palette.isVisible());

    try palette.showWithMode(101, .{
        .left = -32_000,
        .top = -32_000,
        .right = -31_200,
        .bottom = -31_400,
    }, .offscreen_no_activate);
    var click: c.NMITEMACTIVATE = std.mem.zeroes(c.NMITEMACTIVATE);
    click.hdr.hwndFrom = palette.results;
    click.hdr.idFrom = results_id;
    click.hdr.code = nm_click;
    click.iItem = 0;
    _ = c.SendMessageW(
        palette.hwnd,
        c.WM_NOTIFY,
        results_id,
        ptrLParam(&click),
    );
    try testing.expect(!palette.isVisible());
    try testing.expectEqual(@as(usize, 2), state.activations);
    try testing.expectEqual(@as(usize, 101), state.invocation);
    try testing.expectEqual(@as(?input.Binding.Action.Key, null), state.action);

    try palette.showWithMode(102, .{
        .left = -32_000,
        .top = -32_000,
        .right = -31_200,
        .bottom = -31_400,
    }, .offscreen_no_activate);
    _ = c.SendMessageW(palette.hwnd, c.WM_ACTIVATE, c.WA_INACTIVE, 0);
    try testing.expect(!palette.isVisible());
    try testing.expectEqual(@as(usize, 2), state.activations);

    try palette.showWithMode(103, .{
        .left = -32_000,
        .top = -32_000,
        .right = -31_200,
        .bottom = -31_400,
    }, .offscreen_no_activate);
    state.destroy_on_activate = true;
    _ = c.SendMessageW(palette.query, c.WM_KEYDOWN, c.VK_RETURN, 0);
    try testing.expect(!palette.initialized);
    try testing.expectEqual(@as(usize, 3), state.activations);
}
