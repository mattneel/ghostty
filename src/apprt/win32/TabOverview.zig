//! Native Window-owned tab overview popup for the Win32 runtime.

const TabOverview = @This();

const std = @import("std");
const c = @import("../../os/windows/c.zig").c;
const control_font = @import("ControlFont.zig");
const native = @import("native.zig");
const TabOverviewModel = @import("TabOverviewModel.zig");
const Accessibility = @import("Accessibility.zig");

const log = std.log.scoped(.win32);
const control_subclass_id: c.UINT_PTR = 1;

const query_label_id: u16 = 2300;
const query_id: u16 = 2308;
const close_id: u16 = 2316;
const results_id: u16 = 2324;
const status_id: u16 = 2332;
const new_tab_id: u16 = 2340;
const close_tab_id: u16 = 2348;

const nm_dblclk: c.UINT = @bitCast(@as(c.INT, -3));
const nm_return: c.UINT = @bitCast(@as(c.INT, -4));
const lvn_itemchanged: c.UINT = @bitCast(@as(c.INT, -101));

const ShowMode = enum { activate, offscreen_no_activate };

pub const Callbacks = struct {
    userdata: *anyopaque,
    accessibility: ?*Accessibility = null,
    populate: *const fn (*anyopaque, *TabOverviewModel) anyerror!void,
    activate: *const fn (*anyopaque, usize) void,
    new_tab: *const fn (*anyopaque, usize) void,
    close_tab: *const fn (*anyopaque, usize) void,
    restore_focus: ?*const fn (*anyopaque, usize, usize) void = null,
};

const Metrics = struct {
    padding: i32,
    spacing: i32,
    query_height: i32,
    query_label_width: i32,
    close_width: i32,
    status_height: i32,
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
model: TabOverviewModel = .{},
hwnd: c.HWND = null,
query_label: c.HWND = null,
query: c.HWND = null,
close_button: c.HWND = null,
results: c.HWND = null,
status: c.HWND = null,
new_tab_button: c.HWND = null,
close_tab_button: c.HWND = null,
font: control_font.Message = .{},
dpi: c.UINT = c.USER_DEFAULT_SCREEN_DPI,
invoking_surface: usize = 0,
restore_focus: c.HWND = null,
setting_query: bool = false,
setting_results: bool = false,
close_pending: bool = false,
visible: bool = false,
created: bool = false,
initialized: bool = false,

pub fn init(
    self: *TabOverview,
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

pub fn deinit(self: *TabOverview) void {
    if (!self.initialized) return;
    self.visible = false;
    self.destroyNative();
    self.model.deinit();
    self.* = .{};
}

pub fn toggle(
    self: *TabOverview,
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
    self: *TabOverview,
    invoking_surface: usize,
    anchor: c.RECT,
) !void {
    try self.showWithMode(invoking_surface, anchor, .activate);
}

fn showWithMode(
    self: *TabOverview,
    invoking_surface: usize,
    anchor: c.RECT,
    mode: ShowMode,
) !void {
    if (!self.initialized) return error.TabOverviewNotInitialized;
    try self.ensureCreated();
    self.invoking_surface = invoking_surface;
    self.restore_focus = if (mode == .activate) c.GetFocus() else null;
    self.setting_query = true;
    _ = c.SetWindowTextW(self.query, null);
    self.setting_query = false;
    self.close_pending = false;
    try self.refreshModel("", null);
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

pub fn hide(self: *TabOverview, restore: bool) void {
    if (!self.visible) {
        self.restore_focus = null;
        return;
    }
    self.visible = false;
    self.close_pending = false;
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

pub fn ownerHidden(self: *TabOverview) void {
    self.hide(false);
}

pub fn isVisible(self: *const TabOverview) bool {
    return self.visible;
}

pub fn refresh(self: *TabOverview) !void {
    if (!self.visible) return;
    const query = try self.readQuery();
    defer self.alloc.free(query);
    const preferred = self.model.selectedAddress();
    try self.refreshModel(query, preferred);
    self.close_pending = false;
    try self.rebuildRows();
}

pub fn refreshSystemSettings(self: *TabOverview) void {
    if (!self.created) return;
    self.updateDpi(c.GetDpiForWindow(self.hwnd)) catch |err| {
        log.warn("unable to refresh tab-overview font error={}", .{err});
    };
}

fn ensureCreated(self: *TabOverview) !void {
    if (self.created) return;
    errdefer self.destroyNative();

    self.hwnd = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW | c.WS_EX_CONTROLPARENT,
        self.class_name,
        std.unicode.utf8ToUtf16LeStringLiteral("Ghostty Tab Overview"),
        c.WS_POPUP | c.WS_BORDER | c.WS_CLIPCHILDREN | c.WS_CLIPSIBLINGS,
        -32_000,
        -32_000,
        1,
        1,
        self.owner,
        null,
        self.instance,
        self,
    ) orelse return error.CreateTabOverviewFailed;

    self.query_label = try self.createControl(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        std.unicode.utf8ToUtf16LeStringLiteral("Filter:"),
        c.WS_CHILD | c.WS_VISIBLE | c.SS_LEFT | c.SS_CENTERIMAGE |
            c.SS_NOPREFIX,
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
            c.LVS_SHOWSELALWAYS,
        results_id,
    );
    self.status = try self.createControl(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        std.unicode.utf8ToUtf16LeStringLiteral("Select a tab"),
        c.WS_CHILD | c.WS_VISIBLE | c.SS_LEFT | c.SS_CENTERIMAGE |
            c.SS_ENDELLIPSIS | c.SS_NOPREFIX,
        status_id,
    );
    self.new_tab_button = try self.createControl(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("BUTTON"),
        std.unicode.utf8ToUtf16LeStringLiteral("New Tab"),
        c.WS_CHILD | c.WS_VISIBLE | c.WS_TABSTOP | c.BS_PUSHBUTTON,
        new_tab_id,
    );
    self.close_tab_button = try self.createControl(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("BUTTON"),
        std.unicode.utf8ToUtf16LeStringLiteral("Close Tab"),
        c.WS_CHILD | c.WS_VISIBLE | c.WS_TABSTOP | c.BS_PUSHBUTTON,
        close_tab_id,
    );

    for (self.interactiveControls()) |control| {
        if (c.SetWindowSubclass(
            control,
            controlProc,
            control_subclass_id,
            @intFromPtr(self),
        ) == 0) return error.SetTabOverviewSubclassFailed;
    }
    const cue = std.unicode.utf8ToUtf16LeStringLiteral("Filter tabs…");
    _ = c.SendMessageW(self.query, c.EM_SETCUEBANNER, 1, ptrLParam(cue.ptr));
    const extended: c.DWORD = c.LVS_EX_FULLROWSELECT | c.LVS_EX_DOUBLEBUFFER |
        c.LVS_EX_LABELTIP;
    _ = c.SendMessageW(
        self.results,
        c.LVM_SETEXTENDEDLISTVIEWSTYLE,
        extended,
        extended,
    );
    try self.insertColumn(0, "Title");
    try self.insertColumn(1, "Location");

    self.dpi = control_font.normalizeDpi(c.GetDpiForWindow(self.hwnd));
    try self.font.update(self.dpi, &self.controls());
    self.created = true;
    self.annotateAccessibility();
    self.layoutChildren();
}

fn destroyNative(self: *TabOverview) void {
    self.visible = false;
    self.close_pending = false;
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
            log.warn("unable to destroy tab overview error={d}", .{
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
    self.status = null;
    self.new_tab_button = null;
    self.close_tab_button = null;
    self.created = false;
}

fn annotateAccessibility(self: *TabOverview) void {
    const accessibility = self.callbacks.accessibility orelse return;
    const named_controls = [_]struct { hwnd: c.HWND, name: []const u8 }{
        .{ .hwnd = self.hwnd, .name = "Tab overview" },
        .{ .hwnd = self.query, .name = "Filter tabs" },
        .{ .hwnd = self.close_button, .name = "Close tab overview" },
        .{ .hwnd = self.results, .name = "Tabs" },
        .{ .hwnd = self.new_tab_button, .name = "New tab" },
        .{ .hwnd = self.close_tab_button, .name = "Close selected tab" },
    };
    for (named_controls) |control| accessibility.setName(
        self.alloc,
        control.hwnd,
        control.name,
    ) catch |err| log.warn("unable to name tab-overview control error={}", .{err});
}

fn clearAccessibility(self: *TabOverview) void {
    const accessibility = self.callbacks.accessibility orelse return;
    for (self.controls()) |control| accessibility.clear(control);
    accessibility.clear(self.hwnd);
}

fn createControl(
    self: *TabOverview,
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
    ) orelse error.CreateTabOverviewControlFailed;
}

fn insertColumn(self: *TabOverview, index: c_int, title: []const u8) !void {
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
    ) < 0) return error.InsertTabOverviewColumnFailed;
}

fn refreshModel(
    self: *TabOverview,
    query: []const u8,
    preferred: ?usize,
) !void {
    var replacement: TabOverviewModel = .{};
    replacement.init(self.alloc);
    errdefer replacement.deinit();
    try self.callbacks.populate(self.callbacks.userdata, &replacement);
    try replacement.finish(query, preferred);

    const previous = self.model;
    self.model = replacement;
    replacement = previous;
    replacement.deinit();
}

fn rebuildRows(self: *TabOverview) !void {
    self.setting_results = true;
    defer self.setting_results = false;
    _ = c.SendMessageW(self.results, c.LVM_DELETEALLITEMS, 0, 0);

    for (0..self.model.count()) |row| {
        const entry = self.model.entryAt(row).?;
        const display_title = if (entry.active)
            try std.fmt.allocPrint(self.alloc, "Active — {s}", .{entry.title})
        else
            try self.alloc.dupe(u8, entry.title);
        defer self.alloc.free(display_title);
        const title = try std.unicode.utf8ToUtf16LeAllocZ(
            self.alloc,
            display_title,
        );
        defer self.alloc.free(title);
        const location = try std.unicode.utf8ToUtf16LeAllocZ(
            self.alloc,
            entry.location,
        );
        defer self.alloc.free(location);

        var item: c.LVITEMW = std.mem.zeroes(c.LVITEMW);
        item.mask = c.LVIF_TEXT | c.LVIF_PARAM;
        item.iItem = @intCast(row);
        item.iSubItem = 0;
        item.pszText = title.ptr;
        item.lParam = @bitCast(entry.address);
        if (c.SendMessageW(
            self.results,
            c.LVM_INSERTITEMW,
            0,
            ptrLParam(&item),
        ) < 0) return error.InsertTabOverviewItemFailed;
        try self.setSubitem(@intCast(row), 1, location.ptr);
    }

    if (self.model.selected) |selected| self.selectRow(selected);
    try self.updateStatus();
}

fn setSubitem(
    self: *TabOverview,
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
    ) == 0) return error.SetTabOverviewSubitemFailed;
}

fn filterFromQuery(self: *TabOverview) void {
    if (self.setting_query) return;
    const query = self.readQuery() catch |err| {
        log.warn("unable to read tab-overview query error={}", .{err});
        return;
    };
    defer self.alloc.free(query);
    const preferred = self.model.selectedAddress();
    self.model.filter(query, preferred) catch |err| {
        log.warn("unable to filter tab overview error={}", .{err});
        return;
    };
    self.rebuildRows() catch |err| {
        log.warn("unable to rebuild tab-overview rows error={}", .{err});
    };
}

fn readQuery(self: *TabOverview) ![]u8 {
    const length = c.GetWindowTextLengthW(self.query);
    if (length < 0) return error.GetTabOverviewTextLengthFailed;
    const units = try self.alloc.alloc(u16, @as(usize, @intCast(length)) + 1);
    defer self.alloc.free(units);
    const copied = c.GetWindowTextW(self.query, units.ptr, @intCast(units.len));
    if (copied < 0) return error.GetTabOverviewTextFailed;
    return try std.unicode.utf16LeToUtf8Alloc(
        self.alloc,
        units[0..@intCast(copied)],
    );
}

fn selectRow(self: *TabOverview, row: usize) void {
    if (!self.model.select(row)) return;
    var clear: c.LVITEMW = std.mem.zeroes(c.LVITEMW);
    clear.stateMask = c.LVIS_SELECTED | c.LVIS_FOCUSED;
    _ = c.SendMessageW(
        self.results,
        c.LVM_SETITEMSTATE,
        @bitCast(@as(isize, -1)),
        ptrLParam(&clear),
    );
    var selected: c.LVITEMW = std.mem.zeroes(c.LVITEMW);
    selected.stateMask = c.LVIS_SELECTED | c.LVIS_FOCUSED;
    selected.state = selected.stateMask;
    _ = c.SendMessageW(
        self.results,
        c.LVM_SETITEMSTATE,
        row,
        ptrLParam(&selected),
    );
    _ = c.SendMessageW(self.results, c.LVM_ENSUREVISIBLE, row, 0);
    self.updateStatus() catch {};
}

fn syncSelectionFromControl(self: *TabOverview) void {
    if (self.setting_results) return;
    const row = c.SendMessageW(
        self.results,
        c.LVM_GETNEXTITEM,
        @bitCast(@as(isize, -1)),
        c.LVNI_SELECTED,
    );
    if (row < 0) return;
    if (self.model.select(@intCast(row))) self.updateStatus() catch {};
}

fn moveSelection(self: *TabOverview, direction: TabOverviewModel.Direction) void {
    if (!self.model.move(direction)) return;
    self.selectRow(self.model.selected.?);
}

fn updateStatus(self: *TabOverview) !void {
    const entry = self.model.selectedEntry();
    const text = if (entry) |value| status: {
        if (value.active and value.detail.len > 0) {
            break :status try std.fmt.allocPrint(
                self.alloc,
                "Active tab. {s}",
                .{value.detail},
            );
        }
        if (value.active) break :status try self.alloc.dupe(u8, "Active tab");
        if (value.detail.len > 0) break :status try self.alloc.dupe(u8, value.detail);
        break :status try self.alloc.dupe(u8, "Select a tab");
    } else try self.alloc.dupe(u8, "No matching tabs");
    defer self.alloc.free(text);
    try setControlText(self.alloc, self.status, text);
    _ = c.EnableWindow(
        self.close_tab_button,
        @intFromBool(entry != null and !self.close_pending),
    );
}

fn activateSelected(self: *TabOverview) void {
    const address = self.model.selectedAddress() orelse return;
    const callbacks = self.callbacks;
    self.hide(true);
    callbacks.activate(callbacks.userdata, address);
}

fn createTab(self: *TabOverview) void {
    const invoking_surface = self.invoking_surface;
    const callbacks = self.callbacks;
    self.hide(true);
    callbacks.new_tab(callbacks.userdata, invoking_surface);
}

fn closeSelected(self: *TabOverview) void {
    if (self.close_pending) return;
    const address = self.model.selectedAddress() orelse return;
    self.close_pending = true;
    _ = c.EnableWindow(self.close_tab_button, 0);
    setControlText(self.alloc, self.status, "Closing tab…") catch {};
    const callbacks = self.callbacks;
    // The close path may destroy the selected Tab, this popup, or its Window.
    // It is deliberately the final operation.
    callbacks.close_tab(callbacks.userdata, address);
}

fn place(self: *TabOverview, anchor: c.RECT, clamp_to_work_area: bool) void {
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
    ) == 0) log.warn("unable to position tab overview error={d}", .{
        c.GetLastError(),
    });
    self.layoutChildren();
}

fn updateDpi(self: *TabOverview, dpi_: c.UINT) !void {
    const dpi = control_font.normalizeDpi(dpi_);
    try self.font.update(dpi, &self.controls());
    self.dpi = dpi;
    self.layoutChildren();
}

fn layoutChildren(self: *TabOverview) void {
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

    const footer_y = @max(
        m.padding + m.query_height + m.spacing,
        height - m.padding - m.status_height,
    );
    const results_y = m.padding + m.query_height + m.spacing;
    setChildRect(
        self.results,
        m.padding,
        results_y,
        inner_width,
        @max(0, footer_y - m.spacing - results_y),
    );
    setChildRect(
        self.new_tab_button,
        m.padding,
        footer_y,
        m.button_width,
        m.status_height,
    );
    setChildRect(
        self.close_tab_button,
        m.padding + m.button_width + m.spacing,
        footer_y,
        m.button_width,
        m.status_height,
    );
    const status_x = m.padding + (m.button_width + m.spacing) * 2;
    setChildRect(
        self.status,
        status_x,
        footer_y,
        @max(0, width - m.padding - status_x),
        m.status_height,
    );

    const title_width = @divTrunc(inner_width * 58, 100);
    setColumnWidth(self.results, 0, title_width);
    setColumnWidth(self.results, 1, @max(0, inner_width - title_width));
}

fn cycleFocus(self: *TabOverview, current: c.HWND, backwards: bool) void {
    const focus_controls = [_]c.HWND{
        self.query,
        self.results,
        self.new_tab_button,
        self.close_tab_button,
        self.close_button,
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

fn handleControlKey(self: *TabOverview, hwnd: c.HWND, key: c.WPARAM) bool {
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
    if (key == c.VK_DELETE or (ctrl and key == 'W')) {
        self.closeSelected();
        return true;
    }
    if (ctrl and key == 'T') {
        self.createTab();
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
    const self: ?*TabOverview = if (message == c.WM_NCCREATE) create: {
        const create_struct: *const c.CREATESTRUCTW = @ptrFromInt(
            @as(usize, @bitCast(lparam)),
        );
        const parameter = create_struct.lpCreateParams orelse return 0;
        const ptr: *TabOverview = @ptrCast(@alignCast(parameter));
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
    const overview = self orelse return c.DefWindowProcW(hwnd, message, wparam, lparam);
    switch (message) {
        c.WM_CLOSE => {
            overview.hide(true);
            return 0;
        },
        c.WM_ACTIVATE => {
            if (lowWord(wparam) == c.WA_INACTIVE and overview.visible) {
                overview.hide(true);
            }
            return 0;
        },
        c.WM_SIZE => {
            overview.layoutChildren();
            return 0;
        },
        c.WM_COMMAND => {
            const id = lowWord(wparam);
            const notification = highWord(wparam);
            if (id == query_id and notification == c.EN_CHANGE) {
                overview.filterFromQuery();
                return 0;
            }
            if (id == close_id and notification == c.BN_CLICKED) {
                overview.hide(true);
                return 0;
            }
            if (id == new_tab_id and notification == c.BN_CLICKED) {
                overview.createTab();
                return 0;
            }
            if (id == close_tab_id and notification == c.BN_CLICKED) {
                overview.closeSelected();
                return 0;
            }
        },
        c.WM_NOTIFY => {
            const header: *const c.NMHDR = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (header.hwndFrom == overview.results) {
                if (header.code == lvn_itemchanged) {
                    overview.syncSelectionFromControl();
                    return 0;
                }
                if (header.code == nm_return) {
                    overview.activateSelected();
                    return 0;
                }
                if (header.code == nm_dblclk) {
                    const activation: *const c.NMITEMACTIVATE = @ptrCast(@alignCast(header));
                    if (activation.iItem >= 0 and
                        overview.model.select(@intCast(activation.iItem)))
                    {
                        overview.activateSelected();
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
            ) == 0) log.warn("unable to apply tab-overview DPI rect error={d}", .{
                c.GetLastError(),
            });
            overview.updateDpi(dpi) catch |err| {
                log.warn("unable to update tab-overview DPI error={}", .{err});
            };
            return 0;
        },
        c.WM_SETTINGCHANGE => {
            overview.refreshSystemSettings();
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
            overview.hwnd = null;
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
    const self: *TabOverview = @ptrFromInt(ref_data);
    switch (message) {
        c.WM_KEYDOWN => if (self.handleControlKey(hwnd, wparam)) return 0,
        c.WM_CHAR => if (wparam == '\r' or wparam == '\t' or wparam == 0x1b or
            wparam == 0x10 or wparam == 0x0e) return 0,
        c.WM_NCDESTROY => self.clearControl(hwnd),
        else => {},
    }
    return c.DefSubclassProc(hwnd, message, wparam, lparam);
}

fn clearControl(self: *TabOverview, hwnd: c.HWND) void {
    if (self.query == hwnd) self.query = null;
    if (self.close_button == hwnd) self.close_button = null;
    if (self.results == hwnd) self.results = null;
    if (self.new_tab_button == hwnd) self.new_tab_button = null;
    if (self.close_tab_button == hwnd) self.close_tab_button = null;
}

fn controls(self: *const TabOverview) [7]c.HWND {
    return .{
        self.query_label,
        self.query,
        self.close_button,
        self.results,
        self.status,
        self.new_tab_button,
        self.close_tab_button,
    };
}

fn interactiveControls(self: *const TabOverview) [5]c.HWND {
    return .{
        self.query,
        self.close_button,
        self.results,
        self.new_tab_button,
        self.close_tab_button,
    };
}

fn metrics(dpi: c.UINT) Metrics {
    return .{
        .padding = @max(1, control_font.scale(dpi, 10)),
        .spacing = @max(1, control_font.scale(dpi, 6)),
        .query_height = @max(1, control_font.scale(dpi, 30)),
        .query_label_width = @max(1, control_font.scale(dpi, 58)),
        .close_width = @max(1, control_font.scale(dpi, 34)),
        .status_height = @max(1, control_font.scale(dpi, 30)),
        .button_width = @max(1, control_font.scale(dpi, 92)),
        .popup_width = @max(1, control_font.scale(dpi, 720)),
        .popup_height = @max(1, control_font.scale(dpi, 420)),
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

fn setControlText(
    alloc: std.mem.Allocator,
    hwnd: c.HWND,
    text: []const u8,
) !void {
    const utf16 = try std.unicode.utf8ToUtf16LeAllocZ(alloc, text);
    defer alloc.free(utf16);
    if (c.SetWindowTextW(hwnd, utf16.ptr) == 0)
        return error.SetTabOverviewTextFailed;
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

test "Win32 tab overview owns controls filters refreshes and dispatches exact tabs" {
    const testing = std.testing;
    const Test = struct {
        revision: usize = 0,
        activations: usize = 0,
        activated: usize = 0,
        new_tabs: usize = 0,
        invocation: usize = 0,
        closes: usize = 0,
        closed: usize = 0,
        overview: ?*TabOverview = null,
        destroy_on_activate: bool = false,
        fail_populate: bool = false,

        fn populate(userdata: *anyopaque, model: *TabOverviewModel) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            if (self.fail_populate) return error.TestPopulateFailed;
            if (self.revision == 0) {
                try model.add(.{
                    .address = 1,
                    .title = "Straße",
                    .location = "C:\\src",
                });
                try model.add(.{
                    .address = 2,
                    .title = "Build",
                    .location = "Program Files",
                    .detail = "Progress: 50%",
                    .active = true,
                });
                try model.add(.{
                    .address = 3,
                    .title = "Build",
                    .location = "D:\\work",
                });
            } else {
                try model.add(.{
                    .address = 2,
                    .title = "Build complete",
                    .location = "Program Files",
                    .active = true,
                });
                try model.add(.{
                    .address = 1,
                    .title = "Straße",
                    .location = "C:\\src",
                });
            }
        }

        fn activate(userdata: *anyopaque, address: usize) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.activations += 1;
            self.activated = address;
            if (self.destroy_on_activate) self.overview.?.deinit();
        }

        fn newTab(userdata: *anyopaque, invocation: usize) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.new_tabs += 1;
            self.invocation = invocation;
        }

        fn closeTab(userdata: *anyopaque, address: usize) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.closes += 1;
            self.closed = address;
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
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const owner_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttyTabOverviewOwnerTest",
    );
    const overview_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttyTabOverviewTest",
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
    const overview_wc: c.WNDCLASSEXW = .{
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
        .lpszClassName = overview_class,
        .hIconSm = null,
    };
    try testing.expect(c.RegisterClassExW(&overview_wc) != 0);
    defer _ = c.UnregisterClassW(overview_class, instance);
    const owner = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW | c.WS_EX_NOACTIVATE,
        owner_class,
        null,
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
    var overview: TabOverview = .{};
    overview.init(testing.allocator, instance, owner, overview_class, .{
        .userdata = &state,
        .populate = Test.populate,
        .activate = Test.activate,
        .new_tab = Test.newTab,
        .close_tab = Test.closeTab,
    });
    state.overview = &overview;
    defer overview.deinit();

    try overview.showWithMode(77, anchor, .offscreen_no_activate);
    try testing.expect(overview.isVisible());
    try testing.expectEqual(owner, c.GetWindow(overview.hwnd, c.GW_OWNER));
    try testing.expectEqual(@as(c.LRESULT, 3), c.SendMessageW(
        overview.results,
        c.LVM_GETITEMCOUNT,
        0,
        0,
    ));
    try testing.expectEqual(@as(usize, 2), overview.model.selectedAddress().?);

    const unicode_query = std.unicode.utf8ToUtf16LeStringLiteral("STRASSE");
    try testing.expect(c.SetWindowTextW(overview.query, unicode_query) != 0);
    try testing.expectEqual(@as(c.LRESULT, 1), c.SendMessageW(
        overview.results,
        c.LVM_GETITEMCOUNT,
        0,
        0,
    ));
    try testing.expectEqual(@as(usize, 1), overview.model.selectedAddress().?);

    try testing.expect(c.SetWindowTextW(overview.query, null) != 0);
    _ = c.SendMessageW(overview.query, c.WM_KEYDOWN, c.VK_DOWN, 0);
    _ = c.SendMessageW(overview.query, c.WM_KEYDOWN, c.VK_DOWN, 0);
    try testing.expectEqual(@as(usize, 3), overview.model.selectedAddress().?);
    _ = c.SendMessageW(overview.query, c.WM_KEYDOWN, c.VK_DELETE, 0);
    try testing.expectEqual(@as(usize, 1), state.closes);
    try testing.expectEqual(@as(usize, 3), state.closed);
    try testing.expect(overview.isVisible());
    try testing.expect(overview.close_pending);

    state.fail_populate = true;
    try testing.expectError(error.TestPopulateFailed, overview.refresh());
    try testing.expectEqual(@as(usize, 3), overview.model.totalCount());
    try testing.expect(overview.close_pending);
    state.fail_populate = false;
    state.revision = 1;
    try overview.refresh();
    try testing.expectEqual(@as(c.LRESULT, 2), c.SendMessageW(
        overview.results,
        c.LVM_GETITEMCOUNT,
        0,
        0,
    ));
    try testing.expectEqual(@as(usize, 2), overview.model.selectedAddress().?);
    try testing.expect(!overview.close_pending);

    _ = c.SendMessageW(overview.new_tab_button, c.BM_CLICK, 0, 0);
    try testing.expect(!overview.isVisible());
    try testing.expectEqual(@as(usize, 1), state.new_tabs);
    try testing.expectEqual(@as(usize, 77), state.invocation);

    state.revision = 0;
    try overview.showWithMode(88, anchor, .offscreen_no_activate);
    var activation: c.NMITEMACTIVATE = std.mem.zeroes(c.NMITEMACTIVATE);
    activation.hdr.hwndFrom = overview.results;
    activation.hdr.idFrom = results_id;
    activation.hdr.code = nm_dblclk;
    activation.iItem = 0;
    _ = c.SendMessageW(
        overview.hwnd,
        c.WM_NOTIFY,
        results_id,
        ptrLParam(&activation),
    );
    try testing.expect(!overview.isVisible());
    try testing.expectEqual(@as(usize, 1), state.activations);
    try testing.expectEqual(@as(usize, 1), state.activated);

    try overview.showWithMode(89, anchor, .offscreen_no_activate);
    try overview.updateDpi(96);
    const normal_font = try control_font.logFont(overview.font.handle);
    try overview.updateDpi(192);
    const scaled_font = try control_font.logFont(overview.font.handle);
    try testing.expect(@abs(scaled_font.lfHeight) > @abs(normal_font.lfHeight));
    overview.ownerHidden();
    try testing.expect(!overview.isVisible());

    try overview.showWithMode(90, anchor, .offscreen_no_activate);
    _ = c.SendMessageW(overview.query, c.WM_KEYDOWN, c.VK_ESCAPE, 0);
    try testing.expect(!overview.isVisible());

    try overview.showWithMode(91, anchor, .offscreen_no_activate);
    state.destroy_on_activate = true;
    _ = c.SendMessageW(overview.query, c.WM_KEYDOWN, c.VK_RETURN, 0);
    try testing.expect(!overview.initialized);
    try testing.expectEqual(@as(usize, 2), state.activations);
}

test "Win32 tab overview unwinds invalid native class" {
    const testing = std.testing;
    const Test = struct {
        fn populate(_: *anyopaque, _: *TabOverviewModel) anyerror!void {}
        fn activate(_: *anyopaque, _: usize) void {}
        fn newTab(_: *anyopaque, _: usize) void {}
        fn closeTab(_: *anyopaque, _: usize) void {}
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
    var overview: TabOverview = .{};
    overview.init(
        testing.allocator,
        instance,
        owner,
        std.unicode.utf8ToUtf16LeStringLiteral("MissingTabOverviewClass"),
        .{
            .userdata = &userdata,
            .populate = Test.populate,
            .activate = Test.activate,
            .new_tab = Test.newTab,
            .close_tab = Test.closeTab,
        },
    );
    defer overview.deinit();
    try testing.expectError(error.CreateTabOverviewFailed, overview.showWithMode(
        1,
        .{ .left = -32_000, .top = -32_000, .right = -31_800, .bottom = -31_900 },
        .offscreen_no_activate,
    ));
    try testing.expect(!overview.created);
    try testing.expect(overview.hwnd == null);
}
