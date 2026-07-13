//! A stable Win32 tab and split-pane content boundary.

const Tab = @This();

const std = @import("std");
const apprt = @import("../../apprt.zig");
const CoreSurface = @import("../../Surface.zig");
const Surface = @import("Surface.zig");
const Window = @import("Window.zig");
const SplitLayout = @import("SplitLayout.zig");
const c = @import("../../os/windows/c.zig").c;
const native = @import("native.zig");

const log = std.log.scoped(.win32);
const Tree = Surface.Tree;
const LayoutResult = SplitLayout.Result(Tree);
const LayoutDivider = SplitLayout.Divider(Tree);

const SplitDrag = struct {
    handle: Tree.Node.Handle,
    layout: Tree.Split.Layout,
    bounds: SplitLayout.Rect,
    divider_size: i32,
};

window: *Window,
title_alloc: std.mem.Allocator,
title_override: ?[:0]u8 = null,
hwnd: c.HWND = null,
tree: Tree = .empty,
active_surface: *Surface = undefined,
split_layout: ?LayoutResult = null,
split_drag: ?SplitDrag = null,
parent_visible: bool = false,
close_requested: bool = false,
initialized: bool = false,

pub fn init(
    self: *Tab,
    window: *Window,
    parent: ?*CoreSurface,
    context: apprt.surface.NewSurfaceContext,
) !void {
    const alloc = window.app.core_app.alloc;
    self.* = .{ .window = window, .title_alloc = alloc };

    const hwnd = c.CreateWindowExW(
        0,
        native.tab_content_class_name,
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN,
        0,
        0,
        0,
        0,
        window.hwnd,
        null,
        window.app.instance,
        self,
    ) orelse return error.CreateTabContentFailed;
    self.hwnd = hwnd;
    errdefer {
        _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
        _ = c.DestroyWindow(hwnd);
        self.hwnd = null;
    }

    const surface = try alloc.create(Surface);
    errdefer alloc.destroy(surface);
    try surface.init(window.app, window, hwnd, context);
    errdefer surface.deinit();

    if (window.app.config.@"window-inherit-font-size") {
        if (parent) |source| try surface.core().setFontSize(source.font_size);
    }

    var tree = try Tree.init(alloc, surface);
    // Transfer the creator reference to the tree. From here onward the tree
    // is the sole owner of this initial surface.
    surface.unref(alloc);

    self.tree = tree;
    tree = .empty;
    self.active_surface = surface;
    self.initialized = true;
    self.layout();
}

pub fn deinit(self: *Tab) void {
    if (!self.initialized and self.hwnd == null) return;
    if (self.initialized) self.hideAllSurfaces();
    self.initialized = false;
    self.parent_visible = false;
    self.cancelSplitDrag(true);
    if (self.hwnd != null) self.window.app.accessibility.clear(self.hwnd);

    if (self.title_override) |title| self.title_alloc.free(title);
    self.title_override = null;

    if (self.split_layout) |*layout_| layout_.deinit(self.window.app.core_app.alloc);
    self.split_layout = null;
    self.tree.deinit();

    if (self.hwnd != null and c.IsWindow(self.hwnd) != 0) {
        _ = c.SetWindowLongPtrW(self.hwnd, c.GWLP_USERDATA, 0);
        if (c.DestroyWindow(self.hwnd) == 0) {
            log.warn("unable to destroy tab content host error={d}", .{c.GetLastError()});
        }
    }
    self.hwnd = null;
}

pub fn activeSurface(self: *const Tab) *Surface {
    std.debug.assert(self.initialized);
    std.debug.assert(self.contains(self.active_surface));
    return self.active_surface;
}

pub fn titleOverride(self: *const Tab) ?[:0]const u8 {
    return self.title_override;
}

pub fn effectiveTitle(self: *const Tab) []const u8 {
    return self.effectiveTitleForSurface(self.activeSurface());
}

pub fn effectiveTitleForSurface(
    self: *const Tab,
    surface: *const Surface,
) []const u8 {
    std.debug.assert(self.contains(surface));
    return self.title_override orelse surface.effectiveTitle() orelse "Ghostty";
}

pub fn setTitleOverride(self: *Tab, title: []const u8) !void {
    try self.replaceTitleOverride(title);
    self.window.tabTitleChanged(self);
}

fn replaceTitleOverride(self: *Tab, title: []const u8) !void {
    if (title.len == 0) {
        if (self.title_override) |previous| self.title_alloc.free(previous);
        self.title_override = null;
        return;
    }

    const replacement = try self.title_alloc.dupeZ(u8, title);
    errdefer self.title_alloc.free(replacement);
    if (self.title_override) |previous| self.title_alloc.free(previous);
    self.title_override = replacement;
}

pub fn isZoomed(self: *const Tab) bool {
    return self.tree.zoomed != null;
}

pub fn count(self: *const Tab) usize {
    var result: usize = 0;
    var it = self.tree.iterator();
    while (it.next() != null) result += 1;
    return result;
}

pub fn contains(self: *const Tab, surface: *const Surface) bool {
    return self.handleForSurface(surface) != null;
}

pub fn handleForSurface(
    self: *const Tab,
    surface: *const Surface,
) ?Tree.Node.Handle {
    var it = self.tree.iterator();
    while (it.next()) |entry| {
        if (entry.view == surface) return entry.handle;
    }
    return null;
}

pub fn surfaceByAddress(self: *const Tab, address: usize) ?*Surface {
    var it = self.tree.iterator();
    while (it.next()) |entry| {
        if (@intFromPtr(entry.view) == address) return entry.view;
    }
    return null;
}

pub fn isRendererHwnd(self: *const Tab, hwnd: c.HWND) bool {
    var it = self.tree.iterator();
    while (it.next()) |entry| {
        if (entry.view.hwnd == hwnd) return true;
    }
    return false;
}

pub fn setActiveSurface(self: *Tab, surface: *Surface) bool {
    if (!self.contains(surface) or self.active_surface == surface) return false;
    self.active_surface = surface;
    return true;
}

pub fn newSplit(
    self: *Tab,
    parent: *Surface,
    direction: apprt.action.SplitDirection,
) !*Surface {
    const alloc = self.window.app.core_app.alloc;
    const handle = self.handleForSurface(parent) orelse return error.SurfaceNotInTab;

    const surface = try alloc.create(Surface);
    var creator_owned = true;
    var surface_initialized = false;
    errdefer if (creator_owned) {
        if (surface_initialized) surface.deinit();
        alloc.destroy(surface);
    };
    try surface.init(self.window.app, self.window, self.hwnd, .split);
    surface_initialized = true;

    // Split panes always inherit the parent font size. The working-directory
    // policy is applied by apprt.surface.newConfig for the `.split` context.
    try surface.core().setFontSize(parent.core().font_size);

    var single = try Tree.init(alloc, surface);
    surface.unref(alloc);
    creator_owned = false;
    defer single.deinit();

    var replacement = try self.tree.split(
        alloc,
        handle,
        switch (direction) {
            .left => .left,
            .right => .right,
            .up => .up,
            .down => .down,
        },
        0.5,
        &single,
    );
    self.replaceTree(&replacement);
    self.active_surface = surface;
    self.layout();
    return surface;
}

pub fn goto(self: *Tab, target: Tree.Goto) !bool {
    const active = self.handleForSurface(self.active_surface) orelse return false;
    const destination = (try self.tree.goto(
        self.window.app.core_app.alloc,
        active,
        target,
    )) orelse return false;
    if (destination == active) return false;

    self.active_surface = self.tree.nodes[destination.idx()].leaf;
    if (self.tree.zoomed != null) {
        self.clearSplitLayout();
        if (self.window.app.config.@"split-preserve-zoom".navigation) {
            self.tree.zoom(destination);
        } else {
            self.tree.zoom(null);
        }
    }
    self.layout();
    return true;
}

pub fn resize(
    self: *Tab,
    direction: apprt.action.ResizeSplit.Direction,
    amount: u16,
) !bool {
    if (!self.tree.isSplit() or amount == 0) return false;

    var rect: c.RECT = undefined;
    if (c.GetClientRect(self.hwnd, &rect) == 0) return false;
    const width = @max(0, rect.right - rect.left);
    const height = @max(0, rect.bottom - rect.top);
    if (width == 0 or height == 0) return false;

    const amount_f64: f64 = @floatFromInt(amount);
    const ratio: f64 = switch (direction) {
        .right => amount_f64 / @as(f64, @floatFromInt(width)),
        .left => -(amount_f64 / @as(f64, @floatFromInt(width))),
        .down => amount_f64 / @as(f64, @floatFromInt(height)),
        .up => -(amount_f64 / @as(f64, @floatFromInt(height))),
    };
    const layout_: Tree.Split.Layout = switch (direction) {
        .left, .right => .horizontal,
        .up, .down => .vertical,
    };
    const active = self.handleForSurface(self.active_surface) orelse return false;
    var replacement = try self.tree.resize(
        self.window.app.core_app.alloc,
        active,
        layout_,
        @floatCast(ratio),
    );
    self.replaceTree(&replacement);
    self.layout();
    return true;
}

pub fn equalize(self: *Tab) !bool {
    if (!self.tree.isSplit()) return false;
    var replacement = try self.tree.equalize(self.window.app.core_app.alloc);
    self.replaceTree(&replacement);
    self.layout();
    return true;
}

pub fn toggleZoom(self: *Tab) bool {
    if (!self.tree.isSplit()) return false;
    self.clearSplitLayout();
    if (self.tree.zoomed != null) {
        self.tree.zoom(null);
    } else {
        self.tree.zoom(self.handleForSurface(self.active_surface).?);
    }
    self.layout();
    return true;
}

/// Remove one pane from a multi-pane tab. The caller handles the one-pane case
/// as whole-tab destruction. On success, the returned surface is the focus
/// successor and the removed surface has already been released.
pub fn removeSurface(self: *Tab, surface: *Surface) !*Surface {
    std.debug.assert(self.tree.isSplit());
    const alloc = self.window.app.core_app.alloc;
    const handle = self.handleForSurface(surface) orelse return error.SurfaceNotInTab;
    const next_surface = if (surface == self.active_surface) next: {
        const next_handle = (try self.tree.goto(alloc, handle, .previous)) orelse
            (try self.tree.goto(alloc, handle, .next)) orelse unreachable;
        break :next self.tree.nodes[next_handle.idx()].leaf;
    } else self.active_surface;

    var replacement = try self.tree.remove(alloc, handle);
    self.active_surface = next_surface;
    self.window.surfaceWillDestroy(surface);
    self.replaceTree(&replacement);
    self.layout();
    return next_surface;
}

pub fn needsConfirmQuit(self: *const Tab) bool {
    var it = self.tree.iterator();
    while (it.next()) |entry| {
        if (entry.view.core().needsConfirmQuit()) return true;
    }
    return false;
}

pub fn requestRender(self: *Tab) void {
    var it = self.tree.iterator();
    while (it.next()) |entry| entry.view.requestRender();
}

pub fn notifyContentScale(self: *Tab, dpi_x: u16, dpi_y: u16) void {
    var it = self.tree.iterator();
    while (it.next()) |entry| entry.view.notifyContentScale(dpi_x, dpi_y);
}

pub fn refreshSystemSettings(self: *Tab) void {
    var it = self.tree.iterator();
    while (it.next()) |entry| entry.view.refreshSystemSettings();
}

pub fn setParentVisible(self: *Tab, visible: bool) void {
    self.parent_visible = visible;
    self.applyLayout();
}

pub fn isSurfaceStructurallyVisible(
    self: *const Tab,
    surface: *const Surface,
) bool {
    const layout_ = self.split_layout orelse return false;
    for (layout_.leaves) |leaf| {
        if (self.tree.nodes[leaf.handle.idx()].leaf == surface) {
            return leaf.rect.width > 0 and leaf.rect.height > 0;
        }
    }
    return false;
}

pub fn layout(self: *Tab) void {
    if (!self.initialized or self.hwnd == null) return;
    var client: c.RECT = undefined;
    if (c.GetClientRect(self.hwnd, &client) == 0) return;

    var replacement = SplitLayout.project(
        Tree,
        self.window.app.core_app.alloc,
        &self.tree,
        .{
            .x = client.left,
            .y = client.top,
            .width = @max(0, client.right - client.left),
            .height = @max(0, client.bottom - client.top),
        },
        dividerThickness(self.hwnd),
    ) catch |err| {
        log.warn("unable to project split layout error={}", .{err});
        if (self.split_layout == null) {
            self.hideAllSurfaces();
        } else {
            self.applyLayout();
        }
        return;
    };
    if (self.split_layout) |*old| old.deinit(self.window.app.core_app.alloc);
    self.split_layout = replacement;
    replacement = undefined;
    _ = c.InvalidateRect(self.hwnd, null, 0);
    self.applyLayout();
}

fn applyLayout(self: *Tab) void {
    if (!self.initialized) return;
    const layout_ = self.split_layout orelse return;
    const host_visible = self.parent_visible and
        self.hwnd != null and c.IsWindowVisible(self.hwnd) != 0;

    // Occlude and hide excluded leaves before exposing any included leaf. This
    // ordering keeps the renderer frame pacer from waiting on a hidden pane.
    var all = self.tree.iterator();
    while (all.next()) |entry| {
        const rect = for (layout_.leaves) |leaf| {
            if (leaf.handle == entry.handle) break leaf.rect;
        } else null;
        const visible = rect != null and rect.?.width > 0 and rect.?.height > 0;
        if (!visible or !host_visible) {
            entry.view.setRendererVisible(false);
            entry.view.layoutInactiveOverlay(0, 0, 0, 0, false);
            _ = c.ShowWindow(entry.view.host_hwnd, c.SW_HIDE);
        }
    }

    for (layout_.leaves) |leaf| {
        const surface = self.tree.nodes[leaf.handle.idx()].leaf;
        if (leaf.rect.width <= 0 or leaf.rect.height <= 0) continue;
        var flags: c.UINT = c.SWP_NOACTIVATE;
        if (host_visible) flags |= c.SWP_SHOWWINDOW;
        if (c.SetWindowPos(
            surface.host_hwnd,
            c.HWND_TOP,
            leaf.rect.x,
            leaf.rect.y,
            leaf.rect.width,
            leaf.rect.height,
            flags,
        ) == 0) log.warn("unable to lay out split surface error={d}", .{
            c.GetLastError(),
        });
        surface.setRendererVisible(host_visible);
        surface.layoutInactiveOverlay(
            leaf.rect.x,
            leaf.rect.y,
            leaf.rect.width,
            leaf.rect.height,
            host_visible and self.tree.isSplit() and surface != self.active_surface,
        );
    }
}

fn replaceTree(self: *Tab, replacement: *Tree) void {
    self.cancelSplitDrag(true);
    self.clearSplitLayout();
    // `replacement` already owns survivor references, so releasing the old
    // tree after the copy cannot invalidate any retained surface identity.
    var old = self.tree;
    self.tree = replacement.*;
    replacement.* = .empty;
    old.deinit();
}

fn clearSplitLayout(self: *Tab) void {
    if (self.split_layout) |*layout_| layout_.deinit(self.window.app.core_app.alloc);
    self.split_layout = null;
}

fn hideAllSurfaces(self: *Tab) void {
    var it = self.tree.iterator();
    while (it.next()) |entry| {
        entry.view.setRendererVisible(false);
        entry.view.layoutInactiveOverlay(0, 0, 0, 0, false);
        _ = c.ShowWindow(entry.view.host_hwnd, c.SW_HIDE);
    }
}

fn layoutAfterRatioChange(self: *Tab) void {
    if (!self.initialized or self.hwnd == null) return;
    var client: c.RECT = undefined;
    if (c.GetClientRect(self.hwnd, &client) == 0) return;
    const layout_: *LayoutResult = if (self.split_layout) |*value| value else return;
    SplitLayout.reproject(Tree, &self.tree, .{
        .x = client.left,
        .y = client.top,
        .width = @max(0, client.right - client.left),
        .height = @max(0, client.bottom - client.top),
    }, dividerThickness(self.hwnd), layout_);
    _ = c.InvalidateRect(self.hwnd, null, 0);
    self.applyLayout();
}

fn dividerAtPoint(self: *const Tab, x: i32, y: i32) ?LayoutDivider {
    const layout_ = self.split_layout orelse return null;
    for (layout_.dividers) |divider| {
        if (x >= divider.rect.x and x < divider.rect.x + divider.rect.width and
            y >= divider.rect.y and y < divider.rect.y + divider.rect.height)
        {
            return divider;
        }
    }
    return null;
}

fn beginSplitDrag(self: *Tab, divider: LayoutDivider) void {
    self.cancelSplitDrag(true);
    self.split_drag = .{
        .handle = divider.handle,
        .layout = divider.layout,
        .bounds = divider.bounds,
        .divider_size = switch (divider.layout) {
            .horizontal => divider.rect.width,
            .vertical => divider.rect.height,
        },
    };
    _ = c.SetCapture(self.hwnd);
}

fn updateSplitDrag(self: *Tab, x: i32, y: i32) void {
    const drag = self.split_drag orelse return;
    const axis_size = switch (drag.layout) {
        .horizontal => drag.bounds.width,
        .vertical => drag.bounds.height,
    };
    const available = axis_size - @min(axis_size, drag.divider_size);
    if (available <= 0) return;
    const coordinate = switch (drag.layout) {
        .horizontal => x - drag.bounds.x,
        .vertical => y - drag.bounds.y,
    };
    const ratio = std.math.clamp(
        @as(f64, @floatFromInt(coordinate - @divTrunc(drag.divider_size, 2))) /
            @as(f64, @floatFromInt(available)),
        0.0,
        1.0,
    );
    self.tree.resizeInPlace(drag.handle, @floatCast(ratio));
    self.layoutAfterRatioChange();
}

fn cancelSplitDrag(self: *Tab, release_capture: bool) void {
    self.split_drag = null;
    if (release_capture and self.hwnd != null and c.GetCapture() == self.hwnd) {
        _ = c.ReleaseCapture();
    }
}

fn paintDividers(self: *Tab, dc: c.HDC) void {
    const layout_ = self.split_layout orelse return;
    if (layout_.dividers.len == 0) return;
    const brush = if (self.window.app.config.@"split-divider-color") |color|
        c.CreateSolidBrush(native.colorRef(color))
    else
        c.CreateSolidBrush(c.GetSysColor(c.COLOR_3DSHADOW));
    if (brush == null) return;
    defer _ = c.DeleteObject(@ptrCast(brush));

    for (layout_.dividers) |divider| {
        const rect: c.RECT = .{
            .left = divider.rect.x,
            .top = divider.rect.y,
            .right = divider.rect.x + divider.rect.width,
            .bottom = divider.rect.y + divider.rect.height,
        };
        _ = c.FillRect(dc, &rect, brush);
    }
}

pub fn windowProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) callconv(.winapi) c.LRESULT {
    const self: ?*Tab = if (message == c.WM_NCCREATE) create: {
        const create_struct: *const c.CREATESTRUCTW = @ptrFromInt(
            @as(usize, @bitCast(lparam)),
        );
        const parameter = create_struct.lpCreateParams orelse return 0;
        const ptr: *Tab = @ptrCast(@alignCast(parameter));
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

    const tab = self orelse return c.DefWindowProcW(hwnd, message, wparam, lparam);
    switch (message) {
        c.WM_ERASEBKGND => return 1,
        c.WM_PAINT => {
            var paint: c.PAINTSTRUCT = undefined;
            const dc = c.BeginPaint(hwnd, &paint);
            if (dc != null) tab.paintDividers(dc);
            _ = c.EndPaint(hwnd, &paint);
            return 0;
        },
        c.WM_SIZE => {
            tab.layout();
            return 0;
        },
        c.WM_SETCURSOR => if ((@as(usize, @bitCast(lparam)) & 0xffff) == c.HTCLIENT) {
            var point: c.POINT = undefined;
            if (c.GetCursorPos(&point) != 0 and c.ScreenToClient(hwnd, &point) != 0) {
                if (tab.dividerAtPoint(point.x, point.y)) |divider| {
                    _ = c.SetCursor(native.cursor(switch (divider.layout) {
                        .horizontal => native.cursor_size_we,
                        .vertical => native.cursor_size_ns,
                    }));
                    return 1;
                }
            }
        },
        c.WM_LBUTTONDOWN => {
            if (tab.dividerAtPoint(signedLowWord(lparam), signedHighWord(lparam))) |divider| {
                tab.window.focusActive();
                tab.beginSplitDrag(divider);
                return 0;
            }
        },
        c.WM_MOUSEMOVE => if (tab.split_drag != null) {
            if (wparam & c.MK_LBUTTON == 0) {
                tab.cancelSplitDrag(true);
            } else {
                tab.updateSplitDrag(signedLowWord(lparam), signedHighWord(lparam));
            }
            return 0;
        },
        c.WM_LBUTTONUP => if (tab.split_drag != null) {
            tab.cancelSplitDrag(true);
            return 0;
        },
        c.WM_LBUTTONDBLCLK => {
            if (tab.dividerAtPoint(signedLowWord(lparam), signedHighWord(lparam)) != null) {
                _ = tab.equalize() catch |err| {
                    log.warn("unable to equalize splits from divider error={}", .{err});
                    return 0;
                };
                return 0;
            }
        },
        c.WM_CAPTURECHANGED, c.WM_CANCELMODE => {
            tab.cancelSplitDrag(false);
            return 0;
        },
        c.WM_NCDESTROY => {
            tab.cancelSplitDrag(false);
            _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            tab.hwnd = null;
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, message, wparam, lparam);
}

fn dividerThickness(hwnd: c.HWND) i32 {
    const dpi = c.GetDpiForWindow(hwnd);
    if (dpi == 0) return 4;
    return @max(1, c.MulDiv(4, @intCast(dpi), c.USER_DEFAULT_SCREEN_DPI));
}

fn signedLowWord(value: c.LPARAM) i16 {
    const bits: usize = @bitCast(value);
    return @bitCast(@as(u16, @truncate(bits)));
}

fn signedHighWord(value: c.LPARAM) i16 {
    const bits: usize = @bitCast(value);
    return @bitCast(@as(u16, @truncate(bits >> 16)));
}

fn initReferenceOnlyTestSurface(alloc: std.mem.Allocator) !*Surface {
    const surface = try alloc.create(Surface);
    surface.* = undefined;
    surface.host_hwnd = null;
    surface.hwnd = null;
    surface.overlay_hwnd = null;
    surface.scrollbar = .{};
    surface.progress_overlay = .{};
    surface.search_overlay = .{};
    surface.key_state_overlay = .{};
    surface.readonly_overlay = .{};
    surface.child_exited_overlay = .{};
    surface.progress_enabled = true;
    surface.ref_count = 1;
    surface.ui_thread_id = c.GetCurrentThreadId();
    surface.core_initialized = false;
    surface.uia_text_provider = null;
    surface.closing = false;
    surface.inactive_overlay_visible = false;
    surface.title_state = .init(alloc);
    surface.pending_clipboard_read = null;
    surface.pending_clipboard_write = null;
    return surface;
}

test "Win32 Tab split ownership is transactional and deinitializes every leaf" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const first = try initReferenceOnlyTestSurface(alloc);
    const second = try initReferenceOnlyTestSurface(alloc);

    var first_tree = try Tree.init(alloc, first);
    defer first_tree.deinit();
    first.unref(alloc);
    var second_tree = try Tree.init(alloc, second);
    defer second_tree.deinit();
    second.unref(alloc);

    var failing = testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    try testing.expectError(error.OutOfMemory, first_tree.split(
        failing.allocator(),
        .root,
        .right,
        0.5,
        &second_tree,
    ));
    try testing.expectEqual(@as(usize, 1), first.ref_count);
    try testing.expectEqual(@as(usize, 1), second.ref_count);
    try testing.expectEqual(first, first_tree.nodes[0].leaf);

    var combined = try first_tree.split(alloc, .root, .right, 0.5, &second_tree);
    first_tree.deinit();
    first_tree = .empty;
    second_tree.deinit();
    second_tree = .empty;

    var tab: Tab = .{
        .window = undefined,
        .title_alloc = alloc,
        .tree = combined,
        .active_surface = first,
        .initialized = true,
    };
    combined = .empty;
    tab.deinit();
    // TestingAllocator reports any missing final unref or double destruction.
}

test "Win32 Tab one-pane split actions are unperformable" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const surface = try initReferenceOnlyTestSurface(alloc);
    var tree = try Tree.init(alloc, surface);
    surface.unref(alloc);

    var tab: Tab = .{
        .window = undefined,
        .title_alloc = alloc,
        .tree = tree,
        .active_surface = surface,
        .initialized = true,
    };
    tree = .empty;
    defer tab.deinit();

    try testing.expect(!tab.toggleZoom());
    try testing.expect(!try tab.equalize());
    try testing.expect(!try tab.resize(.left, 10));
}

test "Win32 Tab title override is transactional and precedes surface title" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const surface = try initReferenceOnlyTestSurface(alloc);
    try surface.title_state.setRaw("terminal");
    var tree = try Tree.init(alloc, surface);
    surface.unref(alloc);

    var tab: Tab = .{
        .window = undefined,
        .title_alloc = alloc,
        .tree = tree,
        .active_surface = surface,
        .initialized = true,
    };
    tree = .empty;
    defer tab.deinit();

    try testing.expectEqualStrings("terminal", tab.effectiveTitle());
    try tab.replaceTitleOverride("   ");
    try testing.expectEqualStrings("   ", tab.effectiveTitle());
    try tab.replaceTitleOverride("build");
    try testing.expectEqualStrings("build", tab.effectiveTitle());

    var failing = testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    tab.title_alloc = failing.allocator();
    try testing.expectError(
        error.OutOfMemory,
        tab.replaceTitleOverride("replacement"),
    );
    try testing.expectEqualStrings("build", tab.effectiveTitle());
    tab.title_alloc = alloc;

    try tab.replaceTitleOverride("");
    try testing.expectEqual(@as(?[:0]const u8, null), tab.titleOverride());
    try testing.expectEqualStrings("terminal", tab.effectiveTitle());
}
