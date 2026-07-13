//! A stable Win32 tab and split-pane content boundary.

const Tab = @This();

const std = @import("std");
const apprt = @import("../../apprt.zig");
const CoreSurface = @import("../../Surface.zig");
const App = @import("App.zig");
const Surface = @import("Surface.zig");
const Window = @import("Window.zig");
const Accessibility = @import("Accessibility.zig");
const SplitLayout = @import("SplitLayout.zig");
const UiaChromeModel = @import("UiaChromeModel.zig");
const UiaChromeProvider = @import("UiaChromeProvider.zig");
const c = @import("../../os/windows/c.zig").c;
const native = @import("native.zig");

const log = std.log.scoped(.win32);
const Tree = Surface.Tree;
const LayoutResult = SplitLayout.Result(Tree);
const LayoutDivider = SplitLayout.Divider(Tree);
const uia_e_element_not_available: c.HRESULT = @bitCast(@as(
    u32,
    c.UIA_E_ELEMENTNOTAVAILABLE,
));
const uia_chrome_retry_message: c.UINT = c.WM_APP + 1;
const uia_chrome_event_message: c.UINT = c.WM_APP + 2;

const root_automation_id_prefix = "ghostty-tab-page";
const pane_automation_id_prefix = "ghostty-terminal-pane";
const group_automation_id_prefix = "ghostty-split-group";
const divider_automation_id_prefix = "ghostty-split-divider";
const divider_name: []const u16 = &.{};

/// The split-tree orientation associated with an accessibility divider key.
/// Horizontal splits divide left/right; vertical splits divide top/bottom.
pub const DividerOrientation = enum {
    horizontal,
    vertical,

    fn treeLayout(self: DividerOrientation) Tree.Split.Layout {
        return switch (self) {
            .horizontal => .horizontal,
            .vertical => .vertical,
        };
    }
};

/// Exact-divider action failures are deliberately narrow so the future UIA
/// callback adapter can translate them without retaining a live tree pointer.
pub const ExactDividerError = error{
    ElementUnavailable,
    InvalidArgument,
    SystemFailure,
};

const SplitDrag = struct {
    handle: Tree.Node.Handle,
    layout: Tree.Split.Layout,
    bounds: SplitLayout.Rect,
    divider_size: i32,
};

/// Stable identities for the two provider nodes projected from one exact split
/// handle. Entries are indexed by the current SplitTree backing array; leaf
/// entries remain zero. The whole table is replaced when structure generation
/// changes so an old group or divider ID can never retarget a compacted handle.
const ChromeSplitIdentity = struct {
    group_id: u64 = 0,
    divider_id: u64 = 0,
};

const AccessibleDividerTarget = struct {
    handle: Tree.Node.Handle,
    orientation: DividerOrientation,
};

window: *Window,
title_alloc: std.mem.Allocator,
title_override: ?[:0]u8 = null,
hwnd: c.HWND = null,
tree: Tree = .empty,
active_surface: *Surface = undefined,
split_layout: ?LayoutResult = null,
split_drag: ?SplitDrag = null,
uia_chrome_provider_id: u64 = 0,
uia_chrome_revision: u64 = 0,
uia_chrome_provider: ?*UiaChromeProvider = null,
/// One coalesced UI-turn retry is queued after a complete snapshot cannot be
/// built or published. A failed retry waits for the next ordinary commit so a
/// persistent allocation failure cannot spin the message queue.
uia_chrome_retry_posted: bool = false,
/// A stale provider was detached after a committed mutation could not publish.
/// Only a later committed refresh may recreate it; ordinary pre-init null
/// provider states must remain inert.
uia_chrome_recovery_pending: bool = false,
uia_chrome_split_generation: u64 = 0,
uia_chrome_split_identities: []ChromeSplitIdentity = &.{},
/// Split and divider handles are valid only within this nonzero generation.
/// It advances for topology or zoom-membership changes, but not for validated
/// same-topology replacements or in-place divider-ratio updates.
structure_generation: u64 = 1,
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
    self.* = .{
        .window = window,
        .title_alloc = alloc,
        .uia_chrome_provider_id = Accessibility.allocateStableId(),
    };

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
    errdefer if (self.hwnd == hwnd) {
        _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
        _ = c.DestroyWindow(hwnd);
        self.hwnd = null;
    };

    const surface = try alloc.create(Surface);
    var creator_owns_surface = true;
    var surface_initialized = false;
    errdefer if (creator_owns_surface) {
        if (surface_initialized) surface.deinit();
        alloc.destroy(surface);
    };
    try surface.init(window.app, window, hwnd, context);
    surface_initialized = true;

    if (window.app.config.@"window-inherit-font-size") {
        if (parent) |source| try surface.core().setFontSize(source.font_size);
    }

    var tree = try Tree.init(alloc, surface);
    // Transfer the creator reference to the tree. From here onward the tree
    // is the sole owner of this initial surface.
    surface.unref(alloc);
    creator_owns_surface = false;

    self.tree = tree;
    tree = .empty;
    self.active_surface = surface;
    self.initialized = true;
    errdefer self.deinit();
    self.layout();
    try self.initUiaChromeProvider();
}

pub fn deinit(self: *Tab) void {
    if (!self.initialized and self.hwnd == null) return;
    if (self.initialized) self.hideAllSurfaces();
    self.initialized = false;
    self.parent_visible = false;
    self.cancelSplitDrag(true);
    self.detachUiaChromeProvider();
    if (self.hwnd != null) self.window.app.accessibility.clear(self.hwnd);

    if (self.title_override) |title| self.title_alloc.free(title);
    self.title_override = null;

    if (self.split_layout) |*layout_| layout_.deinit(self.window.app.core_app.alloc);
    self.split_layout = null;
    if (self.uia_chrome_split_identities.len > 0) {
        self.window.app.core_app.alloc.free(self.uia_chrome_split_identities);
    }
    self.uia_chrome_split_identities = &.{};
    self.uia_chrome_split_generation = 0;
    self.tree.deinit();

    if (self.hwnd != null and c.IsWindow(self.hwnd) != 0) {
        _ = c.SetWindowLongPtrW(self.hwnd, c.GWLP_USERDATA, 0);
        if (c.DestroyWindow(self.hwnd) == 0) {
            log.warn("unable to destroy tab content host error={d}", .{c.GetLastError()});
        }
    }
    self.hwnd = null;
}

fn initUiaChromeProvider(self: *Tab) !void {
    return self.initUiaChromeProviderWithAllocator(
        self.window.app.core_app.alloc,
    );
}

fn initUiaChromeProviderWithAllocator(
    self: *Tab,
    alloc: std.mem.Allocator,
) !void {
    std.debug.assert(self.initialized);
    std.debug.assert(self.hwnd != null);
    std.debug.assert(self.uia_chrome_provider_id != 0);
    std.debug.assert(self.uia_chrome_provider == null);

    const revision = self.nextUiaChromeRevision();
    const initial = try self.buildUiaChromeSnapshotWithAllocator(alloc, revision);
    defer initial.release();
    const provider = try UiaChromeProvider.create(
        alloc,
        initial,
        .{
            .userdata = self,
            .focus_pane = uiaFocusPane,
            .move_divider = uiaMoveDivider,
        },
    );
    self.uia_chrome_revision = revision;
    self.uia_chrome_provider = provider;
}

/// The page provider pointer used only while establishing a native TabItem's
/// ControllerFor relation. The caller must not retain it without a COM AddRef.
pub fn uiaChromeSimpleProvider(
    self: *Tab,
) ?*c.IRawElementProviderSimple {
    if (!self.initialized or self.hwnd == null) return null;
    const provider = self.uia_chrome_provider orelse return null;
    return provider.simpleProvider();
}

/// Disconnect the page provider before any live owner, split tree, Surface, or
/// page HWND can be destroyed. Clearing the owning TabItem relation is delegated
/// to Window first; the provider field is already null so reentrant teardown is
/// an equality no-op and action adapters cannot reacquire this Tab through it.
pub fn detachUiaChromeProvider(self: *Tab) void {
    self.uia_chrome_retry_posted = false;
    self.uia_chrome_recovery_pending = false;
    const provider = self.uia_chrome_provider orelse return;
    self.uia_chrome_provider = null;
    self.window.tabPageProviderWillDetach(self);
    provider.detach();
    provider.release();
}

/// Disconnect a stale provider without treating a live Tab as permanently
/// inaccessible. A later post-commit refresh retries from the current tree;
/// page/window teardown clears the pending flag before its ordinary detach.
pub fn failUiaChromeProviderRecoverably(self: *Tab) void {
    self.detachUiaChromeProvider();
    self.uia_chrome_recovery_pending = self.initialized and
        self.hwnd != null and c.IsWindow(self.hwnd) != 0;
}

/// Publish one complete post-commit snapshot. Allocation, native geometry, or
/// validation failure leaves the last immutable provider value untouched.
pub fn refreshUiaChromeSnapshot(self: *Tab) void {
    if (!self.initialized or self.hwnd == null or
        (self.uia_chrome_provider == null and
            !self.uia_chrome_recovery_pending))
    {
        return;
    }
    self.refreshUiaChromeSnapshotWithAllocator(
        self.window.app.core_app.alloc,
        true,
    );
}

fn refreshUiaChromeSnapshotWithAllocator(
    self: *Tab,
    alloc: std.mem.Allocator,
    schedule_retry: bool,
) void {
    if (!self.initialized or self.hwnd == null) return;
    const provider = self.uia_chrome_provider orelse {
        if (!self.uia_chrome_recovery_pending) return;
        self.recoverUiaChromeProviderWithAllocator(alloc) catch |err| {
            log.warn("unable to recover UIA chrome provider error={}", .{err});
            if (schedule_retry) self.scheduleUiaChromeRefreshRetry();
            return;
        };
        self.uia_chrome_retry_posted = false;
        return;
    };
    const revision = self.nextUiaChromeRevision();
    const next = self.buildUiaChromeSnapshotWithAllocator(
        alloc,
        revision,
    ) catch |err| {
        log.warn("unable to build UIA chrome snapshot error={}", .{err});
        if (schedule_retry) self.scheduleUiaChromeRefreshRetry();
        return;
    };
    defer next.release();
    const hr = provider.publish(next);
    self.finishUiaChromePublication(hr, revision, schedule_retry);
}

fn finishUiaChromePublication(
    self: *Tab,
    hr: c.HRESULT,
    revision: u64,
    schedule_retry: bool,
) void {
    if (hr == c.S_OK) {
        self.uia_chrome_revision = revision;
        self.uia_chrome_retry_posted = false;
        self.scheduleUiaChromeEventTurn();
    } else if (hr < 0) {
        log.warn("unable to publish UIA chrome snapshot hr=0x{x}", .{
            @as(u32, @bitCast(hr)),
        });
        if (schedule_retry) self.scheduleUiaChromeRefreshRetry();
    }
}

pub fn scheduleUiaChromeEventTurn(self: *Tab) void {
    if (!self.initialized) return;
    const provider = self.uia_chrome_provider orelse return;
    _ = provider.schedulePublishedEventTurn(uia_chrome_event_message);
}

fn scheduleUiaChromeRefreshRetry(self: *Tab) void {
    if (self.uia_chrome_retry_posted or !self.initialized or
        self.hwnd == null or c.IsWindow(self.hwnd) == 0)
    {
        return;
    }
    if (c.PostMessageW(self.hwnd, uia_chrome_retry_message, 0, 0) == 0) {
        log.warn("unable to schedule UIA chrome snapshot retry error={d}", .{
            c.GetLastError(),
        });
        return;
    }
    self.uia_chrome_retry_posted = true;
}

fn recoverUiaChromeProviderWithAllocator(
    self: *Tab,
    alloc: std.mem.Allocator,
) !void {
    std.debug.assert(self.uia_chrome_recovery_pending);
    try self.initUiaChromeProviderWithAllocator(alloc);
    self.uia_chrome_recovery_pending = false;
    self.window.tabPageProviderDidRecover(self);
}

fn nextUiaChromeRevision(self: *const Tab) u64 {
    return std.math.add(u64, self.uia_chrome_revision, 1) catch
        @panic("Win32 UIA chrome revision exhausted");
}

/// Resolve a process-stable pane identity against the current live tree.
pub fn surfaceByAccessibilityId(
    self: *const Tab,
    pane_id: u64,
) ?*Surface {
    if (pane_id == 0 or !self.initialized) return null;
    var it = self.tree.iterator();
    while (it.next()) |entry| {
        if (entry.view.accessibility_id == pane_id and !entry.view.closing)
            return entry.view;
    }
    return null;
}

/// Retarget an existing zoom to an exact pane without laying out or publishing
/// an intermediate selection state. Window completes canonical selection and
/// invokes layout once all active-pane bookkeeping has committed.
pub fn retargetZoomForAccessibility(
    self: *Tab,
    surface: *Surface,
) bool {
    const handle = self.handleForSurface(surface) orelse return false;
    if (self.tree.zoomed == null or self.tree.zoomed == handle) return false;
    self.clearSplitLayout();
    self.setZoomMembership(handle);
    return true;
}

/// Re-resolve every scalar divider field before entering the exact movement
/// seam. An ID from another generation can never become a different handle.
pub fn moveAccessibleDivider(
    self: *Tab,
    key: UiaChromeProvider.DividerActionKey,
    x: f64,
    y: f64,
) ExactDividerError!void {
    if (self.uia_chrome_provider == null)
        return error.ElementUnavailable;
    const target = self.resolveAccessibleDivider(key) orelse
        return error.ElementUnavailable;
    try self.moveDividerExact(
        key.generation,
        key.handle_index,
        target.orientation,
        x,
        y,
    );
}

fn resolveAccessibleDivider(
    self: *const Tab,
    key: UiaChromeProvider.DividerActionKey,
) ?AccessibleDividerTarget {
    if (key.generation == 0 or
        key.generation != self.structure_generation or
        self.uia_chrome_split_generation != key.generation)
    {
        return null;
    }
    const handle_value = std.math.cast(
        Tree.Node.Handle.Backing,
        key.handle_index,
    ) orelse return null;
    const handle: Tree.Node.Handle = @enumFromInt(handle_value);
    if (handle.idx() >= self.tree.nodes.len or
        handle.idx() >= self.uia_chrome_split_identities.len)
    {
        return null;
    }
    const identity = self.uia_chrome_split_identities[handle.idx()];
    if (identity.divider_id == 0 or identity.divider_id != key.divider_id)
        return null;
    const split = switch (self.tree.nodes[handle.idx()]) {
        .split => |value| value,
        .leaf => return null,
    };
    const orientation: DividerOrientation = switch (key.structural_orientation) {
        .horizontal => .horizontal,
        .vertical => .vertical,
    };
    if (split.layout != orientation.treeLayout())
        return null;
    return .{ .handle = handle, .orientation = orientation };
}

fn uiaFocusPane(userdata: ?*anyopaque, pane_id: u64) c.HRESULT {
    const self: *Tab = @ptrCast(@alignCast(
        userdata orelse return uia_e_element_not_available,
    ));
    return self.window.uiaFocusPane(self, pane_id);
}

fn uiaMoveDivider(
    userdata: ?*anyopaque,
    key: UiaChromeProvider.DividerActionKey,
    x: f64,
    y: f64,
) c.HRESULT {
    const self: *Tab = @ptrCast(@alignCast(
        userdata orelse return uia_e_element_not_available,
    ));
    return self.window.uiaMoveDivider(self, key, x, y);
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
    self.replaceTree(&replacement, .topology);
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
            self.setZoomMembership(destination);
        } else {
            self.setZoomMembership(null);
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
    self.replaceTree(&replacement, .geometry);
    self.layout();
    return true;
}

/// Move one exact live divider to an absolute physical-screen top-left
/// coordinate. The generation and scalar handle are re-resolved at the action
/// boundary; no retained split-tree identity crosses this call.
pub fn moveDividerExact(
    self: *Tab,
    expected_generation: u64,
    handle_index: u32,
    orientation: DividerOrientation,
    screen_x: f64,
    screen_y: f64,
) ExactDividerError!void {
    if (!self.initialized or self.hwnd == null or
        expected_generation != self.structure_generation)
    {
        return error.ElementUnavailable;
    }
    const window_state = self.queryDividerWindowState();
    if (!self.parent_visible or !window_state.movable() or
        self.tree.zoomed != null or self.split_layout == null)
    {
        return error.ElementUnavailable;
    }
    if (!std.math.isFinite(screen_x) or !std.math.isFinite(screen_y)) {
        return error.InvalidArgument;
    }

    var client: c.RECT = undefined;
    if (c.GetClientRect(self.hwnd, &client) == 0) return error.SystemFailure;
    const client_bounds = clientRectBounds(client) orelse
        return error.SystemFailure;

    var screen_origin: c.POINT = .{ .x = 0, .y = 0 };
    if (c.ClientToScreen(self.hwnd, &screen_origin) == 0) {
        return error.SystemFailure;
    }

    try self.applyExactDividerMove(
        expected_generation,
        handle_index,
        orientation,
        screen_x,
        screen_y,
        window_state,
        screen_origin,
        client_bounds,
    );
    self.layoutAfterRatioChange();
}

pub fn equalize(self: *Tab) !bool {
    if (!self.tree.isSplit()) return false;
    var replacement = try self.tree.equalize(self.window.app.core_app.alloc);
    self.replaceTree(&replacement, .geometry);
    self.layout();
    return true;
}

pub fn toggleZoom(self: *Tab) bool {
    if (!self.tree.isSplit()) return false;
    self.clearSplitLayout();
    if (self.tree.zoomed != null) {
        self.setZoomMembership(null);
    } else {
        self.setZoomMembership(self.handleForSurface(self.active_surface).?);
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
    const removal_hold = surface.ref();
    defer removal_hold.unref(alloc);
    const next_surface = if (surface == self.active_surface) next: {
        const next_handle = (try self.tree.goto(alloc, handle, .previous)) orelse
            (try self.tree.goto(alloc, handle, .next)) orelse unreachable;
        break :next self.tree.nodes[next_handle.idx()].leaf;
    } else self.active_surface;

    var replacement = try self.tree.remove(alloc, handle);
    self.active_surface = next_surface;
    self.window.surfaceWillDestroy(surface);
    // Focus teardown can itself publish while `surface` is still in the old
    // tree. Establish the removal commit point only after that reentrant work,
    // so a failed post-replacement publication cannot be mistaken for success.
    const provider_before = self.uia_chrome_provider;
    const revision_before = self.uia_chrome_revision;
    self.replaceTree(&replacement, .topology);
    self.layout();
    if (uiaChromeRemovalMustDetach(
        provider_before != null,
        self.uia_chrome_provider == provider_before,
        revision_before,
        self.uia_chrome_revision,
    )) {
        // Replacing the tree releases its ownership of `surface`. Keep our
        // explicit hold until a new snapshot no longer exposes that Surface's
        // HWND. If capture or publication failed, disconnect the stale provider
        // before the hold is released and native teardown can reuse the HWND.
        self.failUiaChromeProviderRecoverably();
        self.scheduleUiaChromeRefreshRetry();
    }
    return next_surface;
}

fn uiaChromeRemovalMustDetach(
    provider_was_attached: bool,
    same_provider_still_attached: bool,
    revision_before: u64,
    revision_after: u64,
) bool {
    return provider_was_attached and
        same_provider_still_attached and
        revision_after == revision_before;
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
    self.refreshUiaChromeSnapshot();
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

const ChromeLayoutIndex = struct {
    leaves: []?SplitLayout.Rect,
    dividers: []?LayoutDivider,
};

/// Validate and index the one complete SplitLayout commit used by a snapshot.
/// Normal mode requires exactly one record for every tree node of the matching
/// kind. Zoom requires exactly its one emitted leaf and no divider records;
/// omitted nodes are still represented in the source with zero/offscreen
/// geometry so pane identities remain resolvable.
fn indexCommittedChromeLayout(
    self: *const Tab,
    alloc: std.mem.Allocator,
    client_bounds: SplitLayout.Rect,
) !ChromeLayoutIndex {
    const layout_ = self.split_layout orelse return error.InvalidCommittedLayout;
    if (self.tree.isEmpty() or !rectIsValid(client_bounds))
        return error.InvalidCommittedLayout;

    const leaves = try alloc.alloc(?SplitLayout.Rect, self.tree.nodes.len);
    errdefer alloc.free(leaves);
    @memset(leaves, null);
    const dividers = try alloc.alloc(?LayoutDivider, self.tree.nodes.len);
    errdefer alloc.free(dividers);
    @memset(dividers, null);

    for (layout_.leaves) |leaf| {
        if (leaf.handle.idx() >= self.tree.nodes.len or
            leaves[leaf.handle.idx()] != null or
            !rectIsValid(leaf.rect) or
            !rectContains(client_bounds, leaf.rect))
        {
            return error.InvalidCommittedLayout;
        }
        switch (self.tree.nodes[leaf.handle.idx()]) {
            .leaf => {},
            .split => return error.InvalidCommittedLayout,
        }
        leaves[leaf.handle.idx()] = leaf.rect;
    }

    for (layout_.dividers) |divider| {
        if (divider.handle.idx() >= self.tree.nodes.len or
            dividers[divider.handle.idx()] != null or
            !rectIsValid(divider.bounds) or
            !rectIsValid(divider.rect) or
            !rectContains(client_bounds, divider.bounds) or
            !rectContains(divider.bounds, divider.rect))
        {
            return error.InvalidCommittedLayout;
        }
        const split = switch (self.tree.nodes[divider.handle.idx()]) {
            .split => |value| value,
            .leaf => return error.InvalidCommittedLayout,
        };
        if (split.layout != divider.layout) return error.InvalidCommittedLayout;
        dividers[divider.handle.idx()] = divider;
    }

    if (self.tree.zoomed) |zoomed| {
        if (layout_.leaves.len != 1 or layout_.dividers.len != 0 or
            zoomed.idx() >= self.tree.nodes.len or
            leaves[zoomed.idx()] == null or
            !rectEql(leaves[zoomed.idx()].?, client_bounds))
        {
            return error.InvalidCommittedLayout;
        }
        switch (self.tree.nodes[zoomed.idx()]) {
            .leaf => {},
            .split => return error.InvalidCommittedLayout,
        }
        for (self.tree.nodes, 0..) |node, index| switch (node) {
            .leaf => if ((index == zoomed.idx()) != (leaves[index] != null))
                return error.InvalidCommittedLayout,
            .split => if (dividers[index] != null)
                return error.InvalidCommittedLayout,
        };
    } else {
        for (self.tree.nodes, 0..) |node, index| switch (node) {
            .leaf => if (leaves[index] == null)
                return error.InvalidCommittedLayout,
            .split => if (dividers[index] == null)
                return error.InvalidCommittedLayout,
        };
        if (!self.validateIndexedChromeGeometry(
            &.{ .leaves = leaves, .dividers = dividers },
            .root,
            client_bounds,
        )) return error.InvalidCommittedLayout;
    }

    return .{ .leaves = leaves, .dividers = dividers };
}

/// Prove that the indexed records are one coherent recursive partition, not
/// merely a complete set of individually in-bounds rectangles.
fn validateIndexedChromeGeometry(
    self: *const Tab,
    indexed: *const ChromeLayoutIndex,
    handle: Tree.Node.Handle,
    expected: SplitLayout.Rect,
) bool {
    if (handle.idx() >= self.tree.nodes.len or !rectIsValid(expected))
        return false;
    return switch (self.tree.nodes[handle.idx()]) {
        .leaf => if (indexed.leaves[handle.idx()]) |actual|
            rectEql(actual, expected)
        else
            false,
        .split => |split| split: {
            const divider = indexed.dividers[handle.idx()] orelse break :split false;
            if (divider.layout != split.layout or
                !rectEql(divider.bounds, expected))
            {
                break :split false;
            }

            const expected_right = @as(i64, expected.x) + expected.width;
            const expected_bottom = @as(i64, expected.y) + expected.height;
            const divider_right = @as(i64, divider.rect.x) + divider.rect.width;
            const divider_bottom = @as(i64, divider.rect.y) + divider.rect.height;
            const left_bounds: SplitLayout.Rect, const right_bounds: SplitLayout.Rect =
                switch (split.layout) {
                    .horizontal => horizontal: {
                        if (divider.rect.y != expected.y or
                            divider.rect.height != expected.height)
                        {
                            break :split false;
                        }
                        const right_x = std.math.cast(i32, divider_right) orelse
                            break :split false;
                        break :horizontal .{
                            .{
                                .x = expected.x,
                                .y = expected.y,
                                .width = std.math.cast(
                                    i32,
                                    @as(i64, divider.rect.x) - expected.x,
                                ) orelse break :split false,
                                .height = expected.height,
                            },
                            .{
                                .x = right_x,
                                .y = expected.y,
                                .width = std.math.cast(
                                    i32,
                                    expected_right - divider_right,
                                ) orelse break :split false,
                                .height = expected.height,
                            },
                        };
                    },
                    .vertical => vertical: {
                        if (divider.rect.x != expected.x or
                            divider.rect.width != expected.width)
                        {
                            break :split false;
                        }
                        const bottom_y = std.math.cast(i32, divider_bottom) orelse
                            break :split false;
                        break :vertical .{
                            .{
                                .x = expected.x,
                                .y = expected.y,
                                .width = expected.width,
                                .height = std.math.cast(
                                    i32,
                                    @as(i64, divider.rect.y) - expected.y,
                                ) orelse break :split false,
                            },
                            .{
                                .x = expected.x,
                                .y = bottom_y,
                                .width = expected.width,
                                .height = std.math.cast(
                                    i32,
                                    expected_bottom - divider_bottom,
                                ) orelse break :split false,
                            },
                        };
                    },
                };
            break :split self.validateIndexedChromeGeometry(
                indexed,
                split.left,
                left_bounds,
            ) and self.validateIndexedChromeGeometry(
                indexed,
                split.right,
                right_bounds,
            );
        },
    };
}

fn ensureUiaChromeSplitIdentities(
    self: *Tab,
    alloc: std.mem.Allocator,
) !void {
    if (self.uia_chrome_split_generation == self.structure_generation and
        self.uia_chrome_split_identities.len == self.tree.nodes.len)
    {
        return;
    }

    const replacement = try alloc.alloc(ChromeSplitIdentity, self.tree.nodes.len);
    errdefer alloc.free(replacement);
    @memset(replacement, .{});
    for (self.tree.nodes, 0..) |node, index| switch (node) {
        .leaf => {},
        .split => {
            replacement[index] = .{
                .group_id = Accessibility.allocateStableId(),
                .divider_id = Accessibility.allocateStableId(),
            };
        },
    };

    if (self.uia_chrome_split_identities.len > 0)
        alloc.free(self.uia_chrome_split_identities);
    self.uia_chrome_split_identities = replacement;
    self.uia_chrome_split_generation = self.structure_generation;
}

/// Allocator-injected production capture seam used by hidden native tests.
/// All native/tree/model behavior remains identical to the live wrapper.
fn buildUiaChromeSnapshotWithAllocator(
    self: *Tab,
    alloc: std.mem.Allocator,
    revision: u64,
) !*UiaChromeModel.Shared {
    if (!self.initialized or self.hwnd == null or
        self.uia_chrome_provider_id == 0 or revision == 0)
    {
        return error.InvalidLiveChromeState;
    }
    try self.ensureUiaChromeSplitIdentities(alloc);

    var client: c.RECT = undefined;
    if (c.GetClientRect(self.hwnd, &client) == 0)
        return error.QueryChromeClientRectFailed;
    const client_bounds = clientRectBounds(client) orelse
        return error.InvalidCommittedLayout;
    var screen_origin: c.POINT = .{ .x = 0, .y = 0 };
    if (c.ClientToScreen(self.hwnd, &screen_origin) == 0)
        return error.QueryChromeScreenOriginFailed;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();
    const indexed = try self.indexCommittedChromeLayout(scratch, client_bounds);

    const visual_numbers = try scratch.alloc(u32, self.tree.nodes.len);
    const pane_count = try self.paneVisualNumbers(visual_numbers);
    if (pane_count == 0) return error.InvalidLiveChromeState;

    const nodes = try scratch.alloc(UiaChromeModel.SourceNode, self.tree.nodes.len);
    const owner_hwnd = self.window.hwnd;
    const root_positive = client_bounds.width > 0 and client_bounds.height > 0;
    const page_live = c.IsWindow(self.hwnd) != 0 and
        c.IsWindow(owner_hwnd) != 0;
    const root_offscreen = !page_live or !self.parent_visible or !root_positive or
        c.IsWindowVisible(self.hwnd) == 0 or
        c.IsWindowVisible(owner_hwnd) == 0 or
        c.IsIconic(owner_hwnd) != 0;

    for (self.tree.nodes, 0..) |node, index| switch (node) {
        .leaf => |surface| {
            if (surface.accessibility_id == 0 or surface.host_hwnd == null or
                c.IsWindow(surface.host_hwnd) == 0)
            {
                return error.InvalidLiveChromeState;
            }
            const local_bounds: SplitLayout.Rect = indexed.leaves[index] orelse .{
                .x = client_bounds.x,
                .y = client_bounds.y,
                .width = 0,
                .height = 0,
            };
            const emitted_positive = indexed.leaves[index] != null and
                local_bounds.width > 0 and local_bounds.height > 0;
            const offscreen = root_offscreen or !emitted_positive or
                c.IsWindowVisible(surface.host_hwnd) == 0;
            const active = surface == self.active_surface;
            const focused = active and emitted_positive and !root_offscreen and
                !offscreen and self.window.canFocusSurface(surface) and
                self.window.isSurfaceFocused(surface);
            if (visual_numbers[index] == 0)
                return error.InvalidCommittedLayout;
            const pane_name_utf8 = try Accessibility.paneName(
                scratch,
                visual_numbers[index] - 1,
                pane_count,
                self.effectiveTitleForSurface(surface),
            );
            nodes[index] = .{ .pane = .{
                .pane_id = surface.accessibility_id,
                .name = try std.unicode.utf8ToUtf16LeAlloc(
                    scratch,
                    pane_name_utf8,
                ),
                .automation_id = try chromeAutomationId(
                    scratch,
                    pane_automation_id_prefix,
                    surface.accessibility_id,
                ),
                .host_hwnd = @intFromPtr(surface.host_hwnd),
                .bounds = chromeScreenRect(screen_origin, local_bounds),
                .offscreen = offscreen,
                .enabled = page_live and !surface.closing,
                .active = active,
                .focused = focused,
            } };
        },
        .split => |split| {
            if (index >= self.uia_chrome_split_identities.len)
                return error.InvalidLiveChromeState;
            const identity = self.uia_chrome_split_identities[index];
            if (identity.group_id == 0 or identity.divider_id == 0)
                return error.InvalidLiveChromeState;
            const projected = indexed.dividers[index];
            const group_local: SplitLayout.Rect = if (projected) |value| value.bounds else .{
                .x = client_bounds.x,
                .y = client_bounds.y,
                .width = 0,
                .height = 0,
            };
            const divider_local: SplitLayout.Rect = if (projected) |value| value.rect else .{
                .x = client_bounds.x,
                .y = client_bounds.y,
                .width = 0,
                .height = 0,
            };
            const orientation: UiaChromeModel.Orientation = switch (split.layout) {
                .horizontal => .horizontal,
                .vertical => .vertical,
            };
            const projected_positive = projected != null and
                group_local.width > 0 and group_local.height > 0 and
                divider_local.width > 0 and divider_local.height > 0;
            const orientation_name = switch (split.layout) {
                .horizontal => "Horizontal terminal split",
                .vertical => "Vertical terminal split",
            };
            nodes[index] = .{ .split = .{
                .group_id = identity.group_id,
                .divider_id = identity.divider_id,
                .handle_index = @intCast(index),
                .orientation = orientation,
                .left = @intFromEnum(split.left),
                .right = @intFromEnum(split.right),
                .group_name = try std.unicode.utf8ToUtf16LeAlloc(
                    scratch,
                    orientation_name,
                ),
                .group_automation_id = try chromeAutomationId(
                    scratch,
                    group_automation_id_prefix,
                    identity.group_id,
                ),
                .divider_name = divider_name,
                .divider_automation_id = try chromeAutomationId(
                    scratch,
                    divider_automation_id_prefix,
                    identity.divider_id,
                ),
                .bounds = chromeScreenRect(screen_origin, group_local),
                .divider_bounds = chromeScreenRect(screen_origin, divider_local),
                .containing_bounds = chromeScreenRect(screen_origin, group_local),
                .divider_thickness = if (projected) |value| @floatFromInt(
                    switch (value.layout) {
                        .horizontal => value.rect.width,
                        .vertical => value.rect.height,
                    },
                ) else 0,
                .offscreen = root_offscreen or !projected_positive,
                .enabled = page_live,
            } };
        },
    };

    const root_name_utf8 = try std.fmt.allocPrint(
        scratch,
        "Terminal tab: {s}",
        .{self.effectiveTitle()},
    );
    const zoomed_pane_id: ?u64 = if (self.tree.zoomed) |handle| zoomed: {
        const surface = switch (self.tree.nodes[handle.idx()]) {
            .leaf => |value| value,
            .split => return error.InvalidLiveChromeState,
        };
        if (surface.accessibility_id == 0) return error.InvalidLiveChromeState;
        break :zoomed surface.accessibility_id;
    } else null;
    return UiaChromeModel.Shared.create(alloc, .{
        .provider_id = self.uia_chrome_provider_id,
        .revision = revision,
        .structure_generation = self.structure_generation,
        .root = .{
            .name = try std.unicode.utf8ToUtf16LeAlloc(scratch, root_name_utf8),
            .automation_id = try chromeAutomationId(
                scratch,
                root_automation_id_prefix,
                self.uia_chrome_provider_id,
            ),
            .hwnd = @intFromPtr(self.hwnd),
            .bounds = chromeScreenRect(screen_origin, client_bounds),
            .offscreen = root_offscreen,
        },
        .nodes = nodes,
        .root_node = 0,
        .zoomed_pane_id = zoomed_pane_id,
    });
}

/// Fill one-based pane ordinals in recursive visual order, indexed by the
/// tree's replacement-local node storage. All accessibility surfaces use this
/// single ordering seam so host annotations and page fragments cannot diverge.
pub fn paneVisualNumbers(self: *const Tab, output: []u32) !u32 {
    if (output.len < self.tree.nodes.len)
        return error.InvalidCommittedLayout;
    @memset(output, 0);
    var pane_count: u32 = 0;
    try assignPaneVisualNumbersFrom(
        &self.tree,
        .root,
        output,
        &pane_count,
    );
    return pane_count;
}

fn assignPaneVisualNumbersFrom(
    tree: *const Tree,
    handle: Tree.Node.Handle,
    output: []u32,
    pane_count: *u32,
) !void {
    if (handle.idx() >= tree.nodes.len or handle.idx() >= output.len)
        return error.InvalidCommittedLayout;
    switch (tree.nodes[handle.idx()]) {
        .leaf => {
            pane_count.* = std.math.add(u32, pane_count.*, 1) catch
                return error.Overflow;
            output[handle.idx()] = pane_count.*;
        },
        .split => |split| {
            try assignPaneVisualNumbersFrom(tree, split.left, output, pane_count);
            try assignPaneVisualNumbersFrom(tree, split.right, output, pane_count);
        },
    }
}

fn chromeAutomationId(
    alloc: std.mem.Allocator,
    prefix: []const u8,
    id: u64,
) ![]u16 {
    const utf8 = try std.fmt.allocPrint(alloc, "{s}-{d}", .{ prefix, id });
    return std.unicode.utf8ToUtf16LeAlloc(alloc, utf8);
}

fn chromeScreenRect(
    origin: c.POINT,
    rect: SplitLayout.Rect,
) UiaChromeModel.Rect {
    return .{
        .x = @as(f64, @floatFromInt(origin.x)) + @as(f64, @floatFromInt(rect.x)),
        .y = @as(f64, @floatFromInt(origin.y)) + @as(f64, @floatFromInt(rect.y)),
        .width = @floatFromInt(@max(0, rect.width)),
        .height = @floatFromInt(@max(0, rect.height)),
    };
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
        self.refreshUiaChromeSnapshot();
        return;
    };
    if (self.split_layout) |*old| old.deinit(self.window.app.core_app.alloc);
    self.split_layout = replacement;
    replacement = undefined;
    _ = c.InvalidateRect(self.hwnd, null, 0);
    self.applyLayout();
    self.refreshUiaChromeSnapshot();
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

const TreeReplacement = enum {
    topology,
    geometry,
};

fn treeTopologyEql(a: *const Tree, b: *const Tree) bool {
    if (a.nodes.len != b.nodes.len or a.zoomed != b.zoomed) return false;
    for (a.nodes, b.nodes) |a_node, b_node| switch (a_node) {
        .leaf => |a_leaf| switch (b_node) {
            .leaf => |b_leaf| if (a_leaf != b_leaf) return false,
            .split => return false,
        },
        .split => |a_split| switch (b_node) {
            .leaf => return false,
            .split => |b_split| if (a_split.layout != b_split.layout or
                a_split.left != b_split.left or
                a_split.right != b_split.right) return false,
        },
    };
    return true;
}

fn replaceTree(
    self: *Tab,
    replacement: *Tree,
    kind: TreeReplacement,
) void {
    self.cancelSplitDrag(true);
    self.clearSplitLayout();
    switch (kind) {
        .topology => self.advanceStructureGeneration(),
        .geometry => if (!treeTopologyEql(&self.tree, replacement)) {
            // A same-topology SplitTree operation must preserve every numeric
            // handle, child edge, leaf identity, orientation, and zoom state.
            // If that contract ever changes, expire divider keys rather than
            // allowing an old key to target a different split.
            log.err("geometry-only split replacement changed topology", .{});
            self.advanceStructureGeneration();
        },
    }
    // `replacement` already owns survivor references, so releasing the old
    // tree after the copy cannot invalidate any retained surface identity.
    var old = self.tree;
    self.tree = replacement.*;
    replacement.* = .empty;
    old.deinit();
}

fn setZoomMembership(self: *Tab, handle: ?Tree.Node.Handle) void {
    if (self.tree.zoomed == handle) return;
    self.advanceStructureGeneration();
    self.tree.zoom(handle);
}

fn advanceStructureGeneration(self: *Tab) void {
    self.structure_generation = std.math.add(
        u64,
        self.structure_generation,
        1,
    ) catch @panic("Win32 Tab structure generation exhausted");
    std.debug.assert(self.structure_generation != 0);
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
    self.refreshUiaChromeSnapshot();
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

const PreparedDividerMove = struct {
    handle: Tree.Node.Handle,
    ratio: f16,
};

/// Results of the live Win32 window checks required immediately before an
/// exact divider mutation. Tests inject this scalar state and never create,
/// show, minimize, focus, or activate a real window.
const DividerWindowState = struct {
    tab_live: bool = true,
    tab_visible: bool = true,
    owner_live: bool = true,
    owner_visible: bool = true,
    owner_minimized: bool = false,

    fn movable(self: DividerWindowState) bool {
        return self.tab_live and self.tab_visible and
            self.owner_live and self.owner_visible and
            !self.owner_minimized;
    }
};

fn queryDividerWindowState(self: *const Tab) DividerWindowState {
    const owner_hwnd = self.window.hwnd;
    return .{
        .tab_live = c.IsWindow(self.hwnd) != 0,
        .tab_visible = c.IsWindowVisible(self.hwnd) != 0,
        .owner_live = c.IsWindow(owner_hwnd) != 0,
        .owner_visible = c.IsWindowVisible(owner_hwnd) != 0,
        .owner_minimized = c.IsIconic(owner_hwnd) != 0,
    };
}

fn clientRectBounds(rect: c.RECT) ?SplitLayout.Rect {
    const width = @as(i64, rect.right) - @as(i64, rect.left);
    const height = @as(i64, rect.bottom) - @as(i64, rect.top);
    if (width < 0 or width > std.math.maxInt(i32) or
        height < 0 or height > std.math.maxInt(i32))
    {
        return null;
    }

    return .{
        .x = rect.left,
        .y = rect.top,
        .width = @intCast(width),
        .height = @intCast(height),
    };
}

fn rectIsValid(rect: SplitLayout.Rect) bool {
    return rect.width >= 0 and rect.height >= 0;
}

fn rectEql(a: SplitLayout.Rect, b: SplitLayout.Rect) bool {
    return a.x == b.x and a.y == b.y and
        a.width == b.width and a.height == b.height;
}

fn rectContains(outer: SplitLayout.Rect, inner: SplitLayout.Rect) bool {
    if (!rectIsValid(outer) or !rectIsValid(inner)) return false;
    const outer_left: i64 = outer.x;
    const outer_top: i64 = outer.y;
    const outer_right = outer_left + @as(i64, outer.width);
    const outer_bottom = outer_top + @as(i64, outer.height);
    const inner_left: i64 = inner.x;
    const inner_top: i64 = inner.y;
    const inner_right = inner_left + @as(i64, inner.width);
    const inner_bottom = inner_top + @as(i64, inner.height);
    return inner_left >= outer_left and inner_top >= outer_top and
        inner_right <= outer_right and inner_bottom <= outer_bottom;
}

/// Return the existing mouse-drag ratio for a centered divider coordinate.
/// Both pointer drag and UIA top-left movement feed this exact clamp seam.
fn dividerRatioForCenteredCoordinate(
    tree_layout: Tree.Split.Layout,
    bounds: SplitLayout.Rect,
    divider_size: i32,
    coordinate: f64,
) ?f16 {
    const axis_size = switch (tree_layout) {
        .horizontal => bounds.width,
        .vertical => bounds.height,
    };
    const available = axis_size - @min(axis_size, divider_size);
    if (available <= 0) return null;
    const bounds_origin = switch (tree_layout) {
        .horizontal => bounds.x,
        .vertical => bounds.y,
    };
    const ratio = std.math.clamp(
        (coordinate -
            @as(f64, @floatFromInt(bounds_origin)) -
            @as(f64, @floatFromInt(@divTrunc(divider_size, 2)))) /
            @as(f64, @floatFromInt(available)),
        0.0,
        1.0,
    );
    return @floatCast(ratio);
}

fn centeredCoordinateFromScreenTopLeft(
    orientation: DividerOrientation,
    divider_size: i32,
    screen_origin: c.POINT,
    screen_x: f64,
    screen_y: f64,
) ExactDividerError!f64 {
    if (!std.math.isFinite(screen_x) or !std.math.isFinite(screen_y)) {
        return error.InvalidArgument;
    }
    std.debug.assert(divider_size >= 0);

    const screen_coordinate, const origin_coordinate = switch (orientation) {
        .horizontal => .{ screen_x, screen_origin.x },
        .vertical => .{ screen_y, screen_origin.y },
    };
    const centered = screen_coordinate -
        @as(f64, @floatFromInt(origin_coordinate)) +
        @as(f64, @floatFromInt(@divTrunc(divider_size, 2)));
    if (!std.math.isFinite(centered)) return error.InvalidArgument;
    return centered;
}

fn prepareExactDividerMove(
    self: *const Tab,
    expected_generation: u64,
    handle_index: u32,
    orientation: DividerOrientation,
    screen_x: f64,
    screen_y: f64,
    window_state: DividerWindowState,
    screen_origin: c.POINT,
    client_bounds: SplitLayout.Rect,
) ExactDividerError!PreparedDividerMove {
    if (!self.initialized or expected_generation == 0 or
        expected_generation != self.structure_generation or
        !self.parent_visible or !window_state.movable() or
        self.tree.zoomed != null)
    {
        return error.ElementUnavailable;
    }
    if (!std.math.isFinite(screen_x) or !std.math.isFinite(screen_y)) {
        return error.InvalidArgument;
    }
    if (!rectIsValid(client_bounds)) return error.SystemFailure;

    const layout_ = self.split_layout orelse return error.ElementUnavailable;
    if (layout_.dividers.len == 0 or
        layout_.dividers[0].handle != .root or
        !rectEql(layout_.dividers[0].bounds, client_bounds))
    {
        return error.ElementUnavailable;
    }

    const handle_value = std.math.cast(
        Tree.Node.Handle.Backing,
        handle_index,
    ) orelse return error.ElementUnavailable;
    const handle: Tree.Node.Handle = @enumFromInt(handle_value);
    if (handle.idx() >= self.tree.nodes.len) return error.ElementUnavailable;

    const requested_layout = orientation.treeLayout();
    const split = switch (self.tree.nodes[handle.idx()]) {
        .split => |value| value,
        .leaf => return error.ElementUnavailable,
    };
    if (split.layout != requested_layout) return error.ElementUnavailable;

    var match: ?LayoutDivider = null;
    var match_count: usize = 0;
    for (layout_.dividers) |divider| {
        if (divider.handle != handle) continue;
        match_count += 1;
        match = divider;
    }
    if (match_count != 1) return error.ElementUnavailable;
    const divider = match.?;
    if (divider.layout != requested_layout or
        !rectContains(client_bounds, divider.bounds) or
        !rectContains(divider.bounds, divider.rect))
    {
        return error.ElementUnavailable;
    }

    const divider_size = switch (requested_layout) {
        .horizontal => divider.rect.width,
        .vertical => divider.rect.height,
    };
    if (divider_size < 0) return error.ElementUnavailable;
    const centered = try centeredCoordinateFromScreenTopLeft(
        orientation,
        divider_size,
        screen_origin,
        screen_x,
        screen_y,
    );
    const ratio = dividerRatioForCenteredCoordinate(
        requested_layout,
        divider.bounds,
        divider_size,
        centered,
    ) orelse return error.ElementUnavailable;
    return .{ .handle = handle, .ratio = ratio };
}

fn applyExactDividerMove(
    self: *Tab,
    expected_generation: u64,
    handle_index: u32,
    orientation: DividerOrientation,
    screen_x: f64,
    screen_y: f64,
    window_state: DividerWindowState,
    screen_origin: c.POINT,
    client_bounds: SplitLayout.Rect,
) ExactDividerError!void {
    const prepared = try self.prepareExactDividerMove(
        expected_generation,
        handle_index,
        orientation,
        screen_x,
        screen_y,
        window_state,
        screen_origin,
        client_bounds,
    );
    self.tree.resizeInPlace(prepared.handle, prepared.ratio);
}

fn updateSplitDrag(self: *Tab, x: i32, y: i32) void {
    const drag = self.split_drag orelse return;
    const coordinate = switch (drag.layout) {
        .horizontal => x,
        .vertical => y,
    };
    const ratio = dividerRatioForCenteredCoordinate(
        drag.layout,
        drag.bounds,
        drag.divider_size,
        @floatFromInt(coordinate),
    ) orelse return;
    self.tree.resizeInPlace(drag.handle, ratio);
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
    if (message == uia_chrome_retry_message) {
        if (tab.uia_chrome_retry_posted) {
            tab.uia_chrome_retry_posted = false;
            tab.refreshUiaChromeSnapshotWithAllocator(
                tab.window.app.core_app.alloc,
                false,
            );
        }
        return 0;
    }
    if (message == uia_chrome_event_message) {
        const provider = tab.uia_chrome_provider orelse return 0;
        provider.addRef();
        defer provider.release();
        switch (provider.claimPublishedEventTurn(wparam)) {
            .stale, .busy => return 0,
            .ready => {},
        }
        // Accessibility composition can enter COM before its complete native
        // and UIA state has committed. The provider token was consumed above;
        // the outermost Window boundary schedules the still-dirty replacement.
        if (tab.window.uiaChromeEventDeliveryDeferred()) return 0;
        // From this external boundary onward the sink may synchronously close
        // the page and free Tab. Use only the independently retained provider.
        const hr = provider.flushPublishedEvents();
        if (hr >= 0) {
            _ = provider.schedulePublishedEventTurn(
                uia_chrome_event_message,
            );
        } else log.warn("unable to flush UIA chrome events hr=0x{x}", .{
            @as(u32, @bitCast(hr)),
        });
        return 0;
    }
    if (message == c.WM_GETOBJECT) {
        if (tab.uia_chrome_provider) |provider| {
            if (provider.wmGetObject(wparam, lparam)) |result| return result;
        }
    }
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
            tab.parent_visible = false;
            tab.detachUiaChromeProvider();
            _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            tab.hwnd = null;
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, message, wparam, lparam);
}

fn dividerThickness(hwnd: c.HWND) i32 {
    return dividerThicknessForDpi(c.GetDpiForWindow(hwnd));
}

fn dividerThicknessForDpi(dpi: c.UINT) i32 {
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

const native_production_page_class = std.unicode.utf8ToUtf16LeStringLiteral(
    "GhosttyTestUiaProductionTabPage",
);
const native_production_host_class = std.unicode.utf8ToUtf16LeStringLiteral(
    "GhosttyTestUiaProductionSurfaceHost",
);

const NativeProductionChromeClasses = struct {
    instance: c.HINSTANCE,

    fn init() !NativeProductionChromeClasses {
        const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
            return error.GetModuleHandleFailed);
        const arrow_cursor = native.cursor(native.cursor_arrow) orelse
            return error.LoadCursorFailed;
        const text_cursor = native.cursor(native.cursor_ibeam) orelse
            return error.LoadCursorFailed;
        const page_class: c.WNDCLASSEXW = .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = c.CS_HREDRAW | c.CS_VREDRAW | c.CS_DBLCLKS,
            .lpfnWndProc = windowProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = instance,
            .hIcon = null,
            .hCursor = arrow_cursor,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = native_production_page_class,
            .hIconSm = null,
        };
        if (c.RegisterClassExW(&page_class) == 0)
            return error.RegisterTestTabPageClassFailed;
        errdefer _ = c.UnregisterClassW(native_production_page_class, instance);

        const host_class: c.WNDCLASSEXW = .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = c.CS_HREDRAW | c.CS_VREDRAW,
            .lpfnWndProc = Surface.hostWindowProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = instance,
            .hIcon = null,
            .hCursor = text_cursor,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = native_production_host_class,
            .hIconSm = null,
        };
        if (c.RegisterClassExW(&host_class) == 0)
            return error.RegisterTestSurfaceHostClassFailed;
        return .{ .instance = instance };
    }

    fn deinit(self: *NativeProductionChromeClasses) void {
        _ = c.UnregisterClassW(native_production_host_class, self.instance);
        _ = c.UnregisterClassW(native_production_page_class, self.instance);
        self.* = undefined;
    }

    fn createPage(
        self: *const NativeProductionChromeClasses,
        parent: c.HWND,
        tab: *Tab,
    ) !c.HWND {
        return c.CreateWindowExW(
            c.WS_EX_NOACTIVATE,
            native_production_page_class,
            null,
            c.WS_CHILD | c.WS_VISIBLE | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN,
            0,
            0,
            80,
            20,
            parent,
            null,
            self.instance,
            tab,
        ) orelse error.CreateTestTabPageFailed;
    }

    fn createHost(
        self: *const NativeProductionChromeClasses,
        parent: c.HWND,
        surface: *Surface,
    ) !c.HWND {
        return c.CreateWindowExW(
            c.WS_EX_NOACTIVATE,
            native_production_host_class,
            null,
            c.WS_CHILD | c.WS_VISIBLE | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN,
            0,
            0,
            40,
            20,
            parent,
            null,
            self.instance,
            surface,
        ) orelse error.CreateTestSurfaceHostFailed;
    }
};

inline fn tabTestComCall(
    object: anytype,
    comptime method: []const u8,
    args: anytype,
) @TypeOf(@call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args)) {
    @setEvalBranchQuota(10_000);
    return @call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args);
}

/// Dispatch only the private retry message, with a hard bound so a regression
/// that accidentally reposts forever fails the test instead of hanging it.
fn dispatchUiaChromeRetryMessages(hwnd: c.HWND) usize {
    const dispatch_limit = 16;
    var message: c.MSG = undefined;
    var dispatched: usize = 0;
    while (dispatched < dispatch_limit and c.PeekMessageW(
        &message,
        hwnd,
        uia_chrome_retry_message,
        uia_chrome_retry_message,
        c.PM_REMOVE,
    ) != 0) : (dispatched += 1) {
        _ = c.DispatchMessageW(&message);
    }
    return dispatched;
}

/// Remove exactly one deferred chrome-event turn for deterministic tests.
/// Reentrant publication is expected to post a second message only after the
/// first one enters the injected sink, so draining the whole queue would hide
/// that ordering boundary.
fn takeUiaChromeEventMessage(hwnd: c.HWND) ?c.MSG {
    var message: c.MSG = undefined;
    if (c.PeekMessageW(
        &message,
        hwnd,
        uia_chrome_event_message,
        uia_chrome_event_message,
        c.PM_REMOVE,
    ) == 0) return null;
    return message;
}

fn hasUiaChromeEventMessage(hwnd: c.HWND) bool {
    var message: c.MSG = undefined;
    return c.PeekMessageW(
        &message,
        hwnd,
        uia_chrome_event_message,
        uia_chrome_event_message,
        c.PM_NOREMOVE,
    ) != 0;
}

fn createChromeEventNamePropertyArray() !*c.SAFEARRAY {
    const array = c.SafeArrayCreateVector(c.VT_I4, 0, 1) orelse
        return error.OutOfMemory;
    errdefer _ = c.SafeArrayDestroy(array);
    var index: c.LONG = 0;
    var property_id: c.PROPERTYID = 30005;
    if (c.SafeArrayPutElement(array, &index, &property_id) < 0)
        return error.SafeArrayPutFailed;
    return array;
}

const ChromeEventTestSink = struct {
    tab: *Tab,
    provider: *UiaChromeProvider,
    expected_name: []const u16,
    reentrant_next: ?*UiaChromeModel.Shared = null,
    reentrant_publish_hr: c.HRESULT = c.S_FALSE,
    clients_queries: usize = 0,
    structure_raises: usize = 0,
    property_raises: usize = 0,
    automation_raises: usize = 0,
    bstr_allocation_attempts: usize = 0,
    bstr_frees: usize = 0,
    fail_bstr_allocation: bool = false,
    observations: usize = 0,
    observed_revisions: [4]u64 = [_]u64{0} ** 4,
    observed_names: [4]bool = [_]bool{false} ** 4,
    query_hr: c.HRESULT = c.S_OK,

    fn eventSink(self: *ChromeEventTestSink) UiaChromeProvider.EventSink {
        return .{
            .userdata = self,
            .clients_are_listening = clientsAreListening,
            .raise_structure = raiseStructure,
            .raise_property = raiseProperty,
            .raise_automation = raiseAutomation,
            .alloc_bstr = allocBstr,
            .free_bstr = freeBstr,
        };
    }

    fn fromUserdata(userdata: ?*anyopaque) *ChromeEventTestSink {
        return @ptrCast(@alignCast(userdata.?));
    }

    fn clientsAreListening(userdata: ?*anyopaque) bool {
        const self = fromUserdata(userdata);
        self.clients_queries += 1;
        return true;
    }

    fn raiseStructure(
        userdata: ?*anyopaque,
        sender: *c.IRawElementProviderSimple,
        _: c.StructureChangeType,
        _: [*c]c.INT,
        _: c.INT,
    ) c.HRESULT {
        const self = fromUserdata(userdata);
        self.structure_raises += 1;
        self.observe(sender);
        return c.S_OK;
    }

    fn raiseProperty(
        userdata: ?*anyopaque,
        sender: *c.IRawElementProviderSimple,
        _: c.PROPERTYID,
        _: c.VARIANT,
        _: c.VARIANT,
    ) c.HRESULT {
        const self = fromUserdata(userdata);
        self.property_raises += 1;
        self.observe(sender);
        return c.S_OK;
    }

    fn raiseAutomation(
        userdata: ?*anyopaque,
        sender: *c.IRawElementProviderSimple,
        _: c.EVENTID,
    ) c.HRESULT {
        const self = fromUserdata(userdata);
        self.automation_raises += 1;
        self.observe(sender);
        return c.S_OK;
    }

    fn allocBstr(
        userdata: ?*anyopaque,
        value: []const u16,
    ) ?c.BSTR {
        const self = fromUserdata(userdata);
        self.bstr_allocation_attempts += 1;
        if (self.fail_bstr_allocation) return null;
        return c.SysAllocStringLen(
            if (value.len == 0) null else value.ptr,
            @intCast(value.len),
        );
    }

    fn freeBstr(userdata: ?*anyopaque, value: c.BSTR) void {
        const self = fromUserdata(userdata);
        self.bstr_frees += 1;
        c.SysFreeString(value);
    }

    fn observe(
        self: *ChromeEventTestSink,
        sender: *c.IRawElementProviderSimple,
    ) void {
        const index = self.observations;
        self.observations += 1;
        if (index < self.observed_revisions.len) {
            self.observed_revisions[index] = self.tab.uia_chrome_revision;

            var value: c.VARIANT = std.mem.zeroes(c.VARIANT);
            const hr = tabTestComCall(
                sender,
                "GetPropertyValue",
                .{ @as(c.PROPERTYID, 30005), &value },
            );
            self.query_hr = hr;
            if (hr >= 0 and value.unnamed_0.unnamed_0.vt == c.VT_BSTR) {
                const name = value.unnamed_0.unnamed_0.unnamed_0.bstrVal;
                if (name != null) {
                    const len: usize = @intCast(c.SysStringLen(name));
                    self.observed_names[index] = std.mem.eql(
                        u16,
                        name[0..len],
                        self.expected_name,
                    );
                }
            }
            _ = c.VariantClear(&value);
        }

        const next = self.reentrant_next orelse return;
        self.reentrant_next = null;
        const revision = next.value.revision;
        const hr = self.provider.publish(next);
        self.reentrant_publish_hr = hr;
        self.tab.finishUiaChromePublication(hr, revision, false);
    }
};

/// A stronger reentrancy fixture for the page WndProc boundary. The sink owns
/// no storage inside Tab, so it can destroy the page and poison/free the exact
/// heap allocation that the outer message dispatch originally resolved.
const DestroyingChromeEventTestSink = struct {
    alloc: std.mem.Allocator,
    tab: ?*Tab = null,
    provider: ?*UiaChromeProvider = null,
    page: c.HWND = null,
    reentrant_next: ?*UiaChromeModel.Shared = null,
    reentrant_publish_hr: c.HRESULT = c.S_FALSE,
    nested_dispatches: usize = 0,
    nested_turn_consumed: bool = false,
    structure_raises: usize = 0,
    unexpected_raises: usize = 0,
    destroy_succeeded: bool = false,
    detached_before_free: bool = false,
    tab_freed: bool = false,

    fn eventSink(
        self: *DestroyingChromeEventTestSink,
    ) UiaChromeProvider.EventSink {
        return .{
            .userdata = self,
            .clients_are_listening = clientsAreListening,
            .raise_structure = raiseStructure,
            .raise_property = raiseProperty,
            .raise_automation = raiseAutomation,
        };
    }

    fn fromUserdata(userdata: ?*anyopaque) *DestroyingChromeEventTestSink {
        return @ptrCast(@alignCast(userdata.?));
    }

    fn clientsAreListening(_: ?*anyopaque) bool {
        return true;
    }

    fn raiseStructure(
        userdata: ?*anyopaque,
        _: *c.IRawElementProviderSimple,
        _: c.StructureChangeType,
        _: [*c]c.INT,
        _: c.INT,
    ) c.HRESULT {
        const self = fromUserdata(userdata);
        self.structure_raises += 1;
        const tab = self.tab orelse return c.E_UNEXPECTED;
        if (self.reentrant_next) |next| {
            self.reentrant_next = null;
            const provider = self.provider orelse return c.E_UNEXPECTED;
            const revision = next.value.revision;
            const hr = provider.publish(next);
            self.reentrant_publish_hr = hr;
            tab.finishUiaChromePublication(hr, revision, false);
            var nested = takeUiaChromeEventMessage(self.page) orelse
                return c.E_UNEXPECTED;
            self.nested_dispatches += 1;
            _ = c.DispatchMessageW(&nested);
            self.nested_turn_consumed =
                !hasUiaChromeEventMessage(self.page) and
                !provider.publishedEventTurnQueued();
            return c.S_OK;
        }
        if (self.page == null or c.DestroyWindow(self.page) == 0)
            return c.E_FAIL;
        self.destroy_succeeded = true;
        self.detached_before_free = tab.hwnd == null and
            tab.uia_chrome_provider == null;

        // WM_NCDESTROY has returned and cleared GWLP_USERDATA, so no native
        // owner can legally reacquire this pointer. Poisoning before free makes
        // any post-flush WndProc dereference fail deterministically in Debug.
        tab.initialized = false;
        tab.* = undefined;
        self.tab = null;
        self.alloc.destroy(tab);
        self.tab_freed = true;
        return c.S_OK;
    }

    fn raiseProperty(
        userdata: ?*anyopaque,
        _: *c.IRawElementProviderSimple,
        _: c.PROPERTYID,
        _: c.VARIANT,
        _: c.VARIANT,
    ) c.HRESULT {
        fromUserdata(userdata).unexpected_raises += 1;
        return c.E_UNEXPECTED;
    }

    fn raiseAutomation(
        userdata: ?*anyopaque,
        _: *c.IRawElementProviderSimple,
        _: c.EVENTID,
    ) c.HRESULT {
        fromUserdata(userdata).unexpected_raises += 1;
        return c.E_UNEXPECTED;
    }
};

fn chromeEventTestFocusPane(_: ?*anyopaque, _: u64) c.HRESULT {
    return c.S_OK;
}

fn chromeEventTestMoveDivider(
    _: ?*anyopaque,
    _: UiaChromeProvider.DividerActionKey,
    _: f64,
    _: f64,
) c.HRESULT {
    return c.S_OK;
}

fn createChromeEventTestSnapshot(
    alloc: std.mem.Allocator,
    page: c.HWND,
    host: c.HWND,
    provider_id: u64,
    revision: u64,
    pane_id: u64,
    name: []const u16,
) !*UiaChromeModel.Shared {
    const nodes = [_]UiaChromeModel.SourceNode{
        .{ .pane = .{
            .pane_id = pane_id,
            .name = std.unicode.utf8ToUtf16LeStringLiteral("Terminal pane"),
            .automation_id = std.unicode.utf8ToUtf16LeStringLiteral(
                "event-terminal-pane",
            ),
            .host_hwnd = @intFromPtr(host),
            .bounds = .{ .x = -32_000, .y = -32_000, .width = 80, .height = 20 },
            .offscreen = true,
            .active = true,
        } },
    };
    return UiaChromeModel.Shared.create(alloc, .{
        .provider_id = provider_id,
        .revision = revision,
        .structure_generation = 1,
        .root = .{
            .name = name,
            .automation_id = std.unicode.utf8ToUtf16LeStringLiteral(
                "event-tab-page",
            ),
            .hwnd = @intFromPtr(page),
            .bounds = .{ .x = -32_000, .y = -32_000, .width = 80, .height = 20 },
            .offscreen = true,
        },
        .nodes = &nodes,
        .root_node = 0,
    });
}

const ChromeEventTabFixture = struct {
    alloc: std.mem.Allocator,
    apartment: @import("UiaTestFixtures.zig").ComApartment,
    owner: @import("UiaTestFixtures.zig").HiddenWindow,
    classes: NativeProductionChromeClasses,
    core_app: @import("../../App.zig"),
    app: App,
    window: Window,
    tab: Tab,
    page: c.HWND,
    sink: ChromeEventTestSink,

    fn init(
        alloc: std.mem.Allocator,
        initial_name: []const u16,
        initial_pane_id: u64,
    ) !*ChromeEventTabFixture {
        const self = try alloc.create(ChromeEventTabFixture);
        errdefer alloc.destroy(self);
        self.alloc = alloc;
        self.apartment = try @import("UiaTestFixtures.zig").ComApartment.init(
            .require_sta,
        );
        errdefer self.apartment.deinit();
        self.owner = try @import("UiaTestFixtures.zig").HiddenWindow.init();
        errdefer self.owner.deinit();
        self.classes = try NativeProductionChromeClasses.init();
        errdefer self.classes.deinit();

        self.core_app = undefined;
        self.core_app.alloc = alloc;
        self.app = undefined;
        self.app.core_app = &self.core_app;
        self.window = .{
            .app = &self.app,
            .hwnd = self.owner.hwnd,
        };
        self.tab = .{
            .window = &self.window,
            .title_alloc = alloc,
            .uia_chrome_provider_id = Accessibility.allocateStableId(),
        };
        self.page = try self.classes.createPage(self.owner.hwnd, &self.tab);
        errdefer if (c.IsWindow(self.page) != 0) {
            _ = c.DestroyWindow(self.page);
        };
        self.tab.initialized = true;

        const initial = try createChromeEventTestSnapshot(
            alloc,
            self.page,
            self.owner.hwnd,
            self.tab.uia_chrome_provider_id,
            1,
            initial_pane_id,
            initial_name,
        );
        defer initial.release();
        self.sink = .{
            .tab = &self.tab,
            .provider = undefined,
            .expected_name = initial_name,
        };
        const provider = try UiaChromeProvider.createWithEventSink(
            alloc,
            initial,
            .{
                .userdata = null,
                .focus_pane = chromeEventTestFocusPane,
                .move_divider = chromeEventTestMoveDivider,
            },
            self.sink.eventSink(),
        );
        self.sink.provider = provider;
        self.tab.uia_chrome_provider = provider;
        self.tab.uia_chrome_revision = 1;

        const subscribe_hr = tabTestComCall(
            provider.adviseEventsProvider(),
            "AdviseEventAdded",
            .{ @as(c.EVENTID, 20002), @as([*c]c.SAFEARRAY, null) },
        );
        if (subscribe_hr < 0) return error.SubscribeChromeStructureEventFailed;
        return self;
    }

    fn deinit(self: *ChromeEventTabFixture) void {
        while (takeUiaChromeEventMessage(self.page)) |_| {}
        if (self.page != null and c.IsWindow(self.page) != 0)
            _ = c.DestroyWindow(self.page);
        if (self.tab.uia_chrome_provider != null)
            self.tab.detachUiaChromeProvider();
        self.tab.initialized = false;
        self.window.tabs.deinit(self.alloc);
        self.classes.deinit();
        self.owner.deinit();
        self.apartment.deinit();
        const alloc = self.alloc;
        self.* = undefined;
        alloc.destroy(self);
    }

    fn snapshot(
        self: *ChromeEventTabFixture,
        revision: u64,
        pane_id: u64,
        name: []const u16,
    ) !*UiaChromeModel.Shared {
        return createChromeEventTestSnapshot(
            self.alloc,
            self.page,
            self.owner.hwnd,
            self.tab.uia_chrome_provider_id,
            revision,
            pane_id,
            name,
        );
    }

    fn publish(
        self: *ChromeEventTabFixture,
        next: *UiaChromeModel.Shared,
    ) c.HRESULT {
        const hr = self.sink.provider.publish(next);
        self.tab.finishUiaChromePublication(
            hr,
            next.value.revision,
            false,
        );
        return hr;
    }
};

fn initNativeProductionTestSurface(
    alloc: std.mem.Allocator,
    app: *App,
    window: *Window,
    title: []const u8,
) !*Surface {
    const cursor = native.cursor(native.cursor_ibeam) orelse
        return error.LoadCursorFailed;
    const surface = try alloc.create(Surface);
    surface.* = .{
        .app = app,
        .window = window,
        .host_hwnd = null,
        .hwnd = null,
        .ui_thread_id = c.GetCurrentThreadId(),
        .title_state = .init(alloc),
        .cursor = cursor,
        .accessibility_id = Accessibility.allocateStableId(),
    };
    errdefer surface.unref(alloc);
    try surface.title_state.setRaw(title);
    return surface;
}

const ChromeSnapshotTestWindow = struct {
    hwnd: c.HWND,

    fn init(width: i32, height: i32) !ChromeSnapshotTestWindow {
        const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
            return error.GetModuleHandleFailed);
        const hwnd = c.CreateWindowExW(
            c.WS_EX_TOOLWINDOW | c.WS_EX_NOACTIVATE,
            std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
            null,
            c.WS_POPUP,
            -32_000,
            -32_000,
            width,
            height,
            null,
            null,
            instance,
            null,
        ) orelse return error.CreateTestWindowFailed;
        return .{ .hwnd = hwnd };
    }

    fn deinit(self: *ChromeSnapshotTestWindow) void {
        if (self.hwnd != null and c.IsWindow(self.hwnd) != 0)
            _ = c.DestroyWindow(self.hwnd);
        self.* = undefined;
    }
};

fn initReferenceOnlyTestSurface(alloc: std.mem.Allocator) !*Surface {
    const cursor = native.cursor(native.cursor_ibeam) orelse
        return error.LoadCursorFailed;
    const surface = try alloc.create(Surface);
    surface.* = .{
        .app = undefined,
        .window = undefined,
        .host_hwnd = null,
        .hwnd = null,
        .ui_thread_id = c.GetCurrentThreadId(),
        .title_state = .init(alloc),
        .cursor = cursor,
        .accessibility_id = 0,
    };
    return surface;
}

const ReferenceNestedTree = struct {
    tree: Tree,
    first: *Surface,
};

fn initReferenceNestedTree(alloc: std.mem.Allocator) !ReferenceNestedTree {
    const first = try initReferenceOnlyTestSurface(alloc);
    var first_creator_owned = true;
    errdefer if (first_creator_owned) first.unref(alloc);
    const second = try initReferenceOnlyTestSurface(alloc);
    var second_creator_owned = true;
    errdefer if (second_creator_owned) second.unref(alloc);
    const third = try initReferenceOnlyTestSurface(alloc);
    var third_creator_owned = true;
    errdefer if (third_creator_owned) third.unref(alloc);

    var first_tree = try Tree.init(alloc, first);
    defer first_tree.deinit();
    first.unref(alloc);
    first_creator_owned = false;
    var second_tree = try Tree.init(alloc, second);
    defer second_tree.deinit();
    second.unref(alloc);
    second_creator_owned = false;
    var third_tree = try Tree.init(alloc, third);
    defer third_tree.deinit();
    third.unref(alloc);
    third_creator_owned = false;

    var side_by_side = try first_tree.split(
        alloc,
        .root,
        .right,
        0.5,
        &second_tree,
    );
    defer side_by_side.deinit();
    const second_handle = handle: {
        var it = side_by_side.iterator();
        while (it.next()) |entry| {
            if (entry.view == second) break :handle entry.handle;
        }
        unreachable;
    };
    return .{
        .tree = try side_by_side.split(
            alloc,
            second_handle,
            .down,
            0.5,
            &third_tree,
        ),
        .first = first,
    };
}

fn splitRatio(tree: *const Tree, handle: Tree.Node.Handle) f16 {
    return switch (tree.nodes[handle.idx()]) {
        .split => |split| split.ratio,
        .leaf => unreachable,
    };
}

test "Win32 Tab shared divider ratio matches mouse and exact screen movement" {
    const testing = std.testing;

    const horizontal_bounds: SplitLayout.Rect = .{
        .x = 10,
        .y = 20,
        .width = 100,
        .height = 70,
    };
    const negative_origin: c.POINT = .{ .x = -200, .y = -90 };
    const mouse_even = dividerRatioForCenteredCoordinate(
        .horizontal,
        horizontal_bounds,
        4,
        60,
    ).?;
    const exact_even_coordinate = try centeredCoordinateFromScreenTopLeft(
        .horizontal,
        4,
        negative_origin,
        -142,
        -70,
    );
    const exact_even = dividerRatioForCenteredCoordinate(
        .horizontal,
        horizontal_bounds,
        4,
        exact_even_coordinate,
    ).?;
    try testing.expectEqual(mouse_even, exact_even);
    try testing.expectApproxEqAbs(
        @as(f64, 0.5),
        @as(f64, @floatCast(exact_even)),
        0.001,
    );

    const vertical_bounds: SplitLayout.Rect = .{
        .x = 7,
        .y = 20,
        .width = 90,
        .height = 80,
    };
    const nonzero_origin: c.POINT = .{ .x = 300, .y = 400 };
    const mouse_odd = dividerRatioForCenteredCoordinate(
        .vertical,
        vertical_bounds,
        3,
        59,
    ).?;
    const exact_odd_coordinate = try centeredCoordinateFromScreenTopLeft(
        .vertical,
        3,
        nonzero_origin,
        307,
        458,
    );
    const exact_odd = dividerRatioForCenteredCoordinate(
        .vertical,
        vertical_bounds,
        3,
        exact_odd_coordinate,
    ).?;
    try testing.expectEqual(mouse_odd, exact_odd);

    const fractional_coordinate = try centeredCoordinateFromScreenTopLeft(
        .vertical,
        3,
        nonzero_origin,
        307.25,
        458.5,
    );
    const fractional = dividerRatioForCenteredCoordinate(
        .vertical,
        vertical_bounds,
        3,
        fractional_coordinate,
    ).?;
    try testing.expectApproxEqAbs(
        @as(f64, 38.5 / 77.0),
        @as(f64, @floatCast(fractional)),
        0.001,
    );

    try testing.expectEqual(
        @as(f16, 0),
        dividerRatioForCenteredCoordinate(
            .horizontal,
            horizontal_bounds,
            4,
            -10_000,
        ).?,
    );
    try testing.expectEqual(
        @as(f16, 1),
        dividerRatioForCenteredCoordinate(
            .horizontal,
            horizontal_bounds,
            4,
            10_000,
        ).?,
    );
    try testing.expectEqual(
        @as(?f16, null),
        dividerRatioForCenteredCoordinate(
            .horizontal,
            .{ .width = 4, .height = 10 },
            4,
            2,
        ),
    );
    try testing.expectError(
        error.InvalidArgument,
        centeredCoordinateFromScreenTopLeft(
            .horizontal,
            4,
            .{ .x = 0, .y = 0 },
            std.math.nan(f64),
            0,
        ),
    );
    try testing.expectError(
        error.InvalidArgument,
        centeredCoordinateFromScreenTopLeft(
            .vertical,
            4,
            .{ .x = 0, .y = 0 },
            0,
            std.math.inf(f64),
        ),
    );
}

test "Win32 Tab exact divider action validates one nested live handle" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var nested = try initReferenceNestedTree(alloc);
    var layout_ = try SplitLayout.project(
        Tree,
        alloc,
        &nested.tree,
        .{ .width = 200, .height = 120 },
        4,
    );
    var tab: Tab = .{
        .window = undefined,
        .title_alloc = alloc,
        .tree = nested.tree,
        .active_surface = nested.first,
        .split_layout = layout_,
        .structure_generation = 9,
        .parent_visible = true,
        .initialized = true,
    };
    nested.tree = .empty;
    layout_ = undefined;
    defer {
        if (tab.split_layout) |*value| value.deinit(alloc);
        tab.split_layout = null;
        tab.tree.deinit();
        tab.tree = .empty;
        tab.initialized = false;
    }

    try testing.expectEqual(@as(usize, 2), tab.split_layout.?.dividers.len);
    const root_divider = tab.split_layout.?.dividers[0];
    const nested_divider = tab.split_layout.?.dividers[1];
    try testing.expectEqual(Tree.Node.Handle.root, root_divider.handle);
    try testing.expectEqual(Tree.Split.Layout.vertical, nested_divider.layout);
    const root_before = splitRatio(&tab.tree, root_divider.handle);

    const origin: c.POINT = .{ .x = -320, .y = 240 };
    const nested_available = nested_divider.bounds.height -
        nested_divider.rect.height;
    const requested_top = @as(f64, @floatFromInt(nested_divider.bounds.y)) +
        @as(f64, @floatFromInt(nested_available)) * 0.25;
    try tab.applyExactDividerMove(
        9,
        @intFromEnum(nested_divider.handle),
        .vertical,
        -219.75,
        @as(f64, @floatFromInt(origin.y)) + requested_top,
        .{},
        origin,
        .{ .width = 200, .height = 120 },
    );
    try testing.expectEqual(root_before, splitRatio(&tab.tree, root_divider.handle));
    try testing.expectApproxEqAbs(
        @as(f64, 0.25),
        @as(f64, @floatCast(splitRatio(&tab.tree, nested_divider.handle))),
        0.001,
    );

    if (tab.split_layout) |*current| {
        SplitLayout.reproject(
            Tree,
            &tab.tree,
            .{ .width = 200, .height = 120 },
            4,
            current,
        );
    }
    const nested_after_vertical = splitRatio(&tab.tree, nested_divider.handle);
    const root_available = root_divider.bounds.width - root_divider.rect.width;
    const requested_left = @as(f64, @floatFromInt(root_divider.bounds.x)) +
        @as(f64, @floatFromInt(root_available)) * 0.75;
    try tab.applyExactDividerMove(
        9,
        @intFromEnum(root_divider.handle),
        .horizontal,
        @as(f64, @floatFromInt(origin.x)) + requested_left,
        271.5,
        .{},
        origin,
        .{ .width = 200, .height = 120 },
    );
    try testing.expectApproxEqAbs(
        @as(f64, 0.75),
        @as(f64, @floatCast(splitRatio(&tab.tree, root_divider.handle))),
        0.001,
    );
    try testing.expectEqual(
        nested_after_vertical,
        splitRatio(&tab.tree, nested_divider.handle),
    );
    if (tab.split_layout) |*current| {
        SplitLayout.reproject(
            Tree,
            &tab.tree,
            .{ .width = 200, .height = 120 },
            4,
            current,
        );
    }

    const nested_before_invalid = splitRatio(&tab.tree, nested_divider.handle);
    const root_before_invalid = splitRatio(&tab.tree, root_divider.handle);
    const valid_x = @as(f64, @floatFromInt(origin.x));
    const valid_y = @as(f64, @floatFromInt(origin.y));

    try testing.expectError(error.ElementUnavailable, tab.applyExactDividerMove(
        8,
        @intFromEnum(nested_divider.handle),
        .vertical,
        valid_x,
        valid_y,
        .{},
        origin,
        .{ .width = 200, .height = 120 },
    ));
    try testing.expectError(error.ElementUnavailable, tab.applyExactDividerMove(
        9,
        @intFromEnum(nested_divider.handle),
        .horizontal,
        valid_x,
        valid_y,
        .{},
        origin,
        .{ .width = 200, .height = 120 },
    ));
    const leaf_handle = tab.handleForSurface(nested.first).?;
    try testing.expectError(error.ElementUnavailable, tab.applyExactDividerMove(
        9,
        @intFromEnum(leaf_handle),
        .horizontal,
        valid_x,
        valid_y,
        .{},
        origin,
        .{ .width = 200, .height = 120 },
    ));
    try testing.expectError(error.ElementUnavailable, tab.applyExactDividerMove(
        9,
        @as(u32, std.math.maxInt(Tree.Node.Handle.Backing)) + 1,
        .horizontal,
        valid_x,
        valid_y,
        .{},
        origin,
        .{ .width = 200, .height = 120 },
    ));
    try testing.expectError(error.InvalidArgument, tab.applyExactDividerMove(
        9,
        @intFromEnum(nested_divider.handle),
        .vertical,
        std.math.nan(f64),
        valid_y,
        .{},
        origin,
        .{ .width = 200, .height = 120 },
    ));
    try testing.expectError(error.InvalidArgument, tab.applyExactDividerMove(
        9,
        @intFromEnum(nested_divider.handle),
        .vertical,
        valid_x,
        std.math.inf(f64),
        .{},
        origin,
        .{ .width = 200, .height = 120 },
    ));

    const unavailable_window_states = [_]DividerWindowState{
        .{ .tab_live = false },
        .{ .tab_visible = false },
        .{ .owner_live = false },
        .{ .owner_visible = false },
        .{ .owner_minimized = true },
    };
    for (unavailable_window_states) |window_state| {
        try testing.expectError(error.ElementUnavailable, tab.applyExactDividerMove(
            9,
            @intFromEnum(nested_divider.handle),
            .vertical,
            valid_x,
            valid_y,
            window_state,
            origin,
            .{ .width = 200, .height = 120 },
        ));
    }
    {
        tab.parent_visible = false;
        defer tab.parent_visible = true;
        try testing.expectError(error.ElementUnavailable, tab.applyExactDividerMove(
            9,
            @intFromEnum(nested_divider.handle),
            .vertical,
            valid_x,
            valid_y,
            .{},
            origin,
            .{ .width = 200, .height = 120 },
        ));
    }
    {
        const saved_layout = tab.split_layout.?;
        tab.split_layout = null;
        defer tab.split_layout = saved_layout;
        try testing.expectError(error.ElementUnavailable, tab.applyExactDividerMove(
            9,
            @intFromEnum(nested_divider.handle),
            .vertical,
            valid_x,
            valid_y,
            .{},
            origin,
            .{ .width = 200, .height = 120 },
        ));
    }

    tab.tree.zoomed = leaf_handle;
    try testing.expectError(error.ElementUnavailable, tab.applyExactDividerMove(
        9,
        @intFromEnum(nested_divider.handle),
        .vertical,
        valid_x,
        valid_y,
        .{},
        origin,
        .{ .width = 200, .height = 120 },
    ));
    tab.tree.zoomed = null;

    const saved_nested_handle = tab.split_layout.?.dividers[1].handle;
    tab.split_layout.?.dividers[1].handle = .root;
    try testing.expectError(error.ElementUnavailable, tab.applyExactDividerMove(
        9,
        @intFromEnum(root_divider.handle),
        .horizontal,
        valid_x,
        valid_y,
        .{},
        origin,
        .{ .width = 200, .height = 120 },
    ));
    tab.split_layout.?.dividers[1].handle = saved_nested_handle;

    try testing.expectEqual(
        root_before_invalid,
        splitRatio(&tab.tree, root_divider.handle),
    );
    try testing.expectEqual(
        nested_before_invalid,
        splitRatio(&tab.tree, nested_divider.handle),
    );
}

test "Win32 Tab UIA split identities persist only within one structure generation" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var nested = try initReferenceNestedTree(alloc);
    var tab: Tab = .{
        .window = undefined,
        .title_alloc = alloc,
        .tree = nested.tree,
        .active_surface = nested.first,
        .structure_generation = 27,
        .initialized = false,
    };
    nested.tree = .empty;
    defer {
        if (tab.uia_chrome_split_identities.len > 0)
            alloc.free(tab.uia_chrome_split_identities);
        tab.uia_chrome_split_identities = &.{};
        tab.tree.deinit();
    }

    try tab.ensureUiaChromeSplitIdentities(alloc);
    try testing.expectEqual(
        tab.structure_generation,
        tab.uia_chrome_split_generation,
    );
    const original = try alloc.dupe(
        ChromeSplitIdentity,
        tab.uia_chrome_split_identities,
    );
    defer alloc.free(original);

    for (tab.tree.nodes, original) |node, identity| switch (node) {
        .leaf => try testing.expectEqual(ChromeSplitIdentity{}, identity),
        .split => {
            try testing.expect(identity.group_id != 0);
            try testing.expect(identity.divider_id != 0);
            try testing.expect(identity.group_id != identity.divider_id);
        },
    };

    // Geometry-only changes and repeated publication reuse the exact IDs.
    tab.tree.resizeInPlace(.root, 0.25);
    try tab.ensureUiaChromeSplitIdentities(alloc);
    try testing.expectEqualSlices(
        ChromeSplitIdentity,
        original,
        tab.uia_chrome_split_identities,
    );

    // Zoom membership changes the source structure generation even though the
    // backing node array is unchanged, so every split identity must expire.
    const zoomed = tab.handleForSurface(nested.first).?;
    tab.setZoomMembership(zoomed);
    try testing.expectEqual(@as(u64, 28), tab.structure_generation);
    try tab.ensureUiaChromeSplitIdentities(alloc);
    try testing.expectEqual(
        tab.structure_generation,
        tab.uia_chrome_split_generation,
    );
    for (tab.tree.nodes, original, tab.uia_chrome_split_identities) |
        node,
        before,
        after,
    | switch (node) {
        .leaf => try testing.expectEqual(ChromeSplitIdentity{}, after),
        .split => {
            try testing.expect(after.group_id != 0);
            try testing.expect(after.divider_id != 0);
            try testing.expect(before.group_id != after.group_id);
            try testing.expect(before.divider_id != after.divider_id);
        },
    };
}

test "Win32 Tab UIA pane identities resolve only against the current tree" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var nested = try initReferenceNestedTree(alloc);
    var tab: Tab = .{
        .window = undefined,
        .title_alloc = alloc,
        .tree = nested.tree,
        .active_surface = nested.first,
        .initialized = true,
    };
    nested.tree = .empty;
    defer {
        tab.initialized = false;
        tab.tree.deinit();
    }

    var next_id: u64 = 700;
    var removed_handle: ?Tree.Node.Handle = null;
    var removed_id: u64 = 0;
    var it = tab.tree.iterator();
    while (it.next()) |entry| {
        entry.view.accessibility_id = next_id;
        try testing.expectEqual(
            entry.view,
            tab.surfaceByAccessibilityId(next_id).?,
        );
        if (entry.view != nested.first and removed_handle == null) {
            removed_handle = entry.handle;
            removed_id = next_id;
        }
        next_id += 1;
    }
    try testing.expectEqual(null, tab.surfaceByAccessibilityId(0));
    try testing.expectEqual(null, tab.surfaceByAccessibilityId(99_999));

    var replacement = try tab.tree.remove(alloc, removed_handle.?);
    defer replacement.deinit();
    tab.replaceTree(&replacement, .topology);
    try testing.expect(replacement.isEmpty());
    try testing.expectEqual(null, tab.surfaceByAccessibilityId(removed_id));
    try testing.expectEqual(
        nested.first,
        tab.surfaceByAccessibilityId(nested.first.accessibility_id).?,
    );
}

test "Win32 Tab UIA divider keys revalidate every scalar identity" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var nested = try initReferenceNestedTree(alloc);
    var tab: Tab = .{
        .window = undefined,
        .title_alloc = alloc,
        .tree = nested.tree,
        .active_surface = nested.first,
        .structure_generation = 33,
        .initialized = false,
    };
    nested.tree = .empty;
    defer {
        if (tab.uia_chrome_split_identities.len > 0)
            alloc.free(tab.uia_chrome_split_identities);
        tab.uia_chrome_split_identities = &.{};
        tab.tree.deinit();
    }
    try tab.ensureUiaChromeSplitIdentities(alloc);

    const root_split = tab.tree.nodes[Tree.Node.Handle.root.idx()].split;
    const key: UiaChromeProvider.DividerActionKey = .{
        .generation = tab.structure_generation,
        .divider_id = tab.uia_chrome_split_identities[0].divider_id,
        .handle_index = @intFromEnum(Tree.Node.Handle.root),
        .structural_orientation = switch (root_split.layout) {
            .horizontal => .horizontal,
            .vertical => .vertical,
        },
    };
    const resolved = tab.resolveAccessibleDivider(key);
    try testing.expect(resolved != null);
    try testing.expectEqual(Tree.Node.Handle.root, resolved.?.handle);
    try testing.expectEqual(root_split.layout, resolved.?.orientation.treeLayout());

    var invalid = key;
    invalid.generation = 0;
    try testing.expectEqual(null, tab.resolveAccessibleDivider(invalid));
    invalid = key;
    invalid.generation -= 1;
    try testing.expectEqual(null, tab.resolveAccessibleDivider(invalid));

    tab.uia_chrome_split_generation -= 1;
    try testing.expectEqual(null, tab.resolveAccessibleDivider(key));
    tab.uia_chrome_split_generation += 1;

    var wrong_divider_id = key;
    wrong_divider_id.divider_id += 1;
    try testing.expectEqual(null, tab.resolveAccessibleDivider(wrong_divider_id));

    invalid = key;
    invalid.handle_index = @intCast(tab.tree.nodes.len);
    try testing.expectEqual(null, tab.resolveAccessibleDivider(invalid));

    invalid = key;
    invalid.handle_index = @intFromEnum(tab.handleForSurface(nested.first).?);
    try testing.expectEqual(null, tab.resolveAccessibleDivider(invalid));

    invalid = key;
    invalid.structural_orientation = switch (key.structural_orientation) {
        .horizontal => .vertical,
        .vertical => .horizontal,
    };
    try testing.expectEqual(null, tab.resolveAccessibleDivider(invalid));
}

test "Win32 Tab UIA committed layout is strict and preserves zoom source slots" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const bounds: SplitLayout.Rect = .{
        .x = 7,
        .y = 11,
        .width = 320,
        .height = 180,
    };
    var nested = try initReferenceNestedTree(alloc);
    var layout_ = try SplitLayout.project(Tree, alloc, &nested.tree, bounds, 4);
    var tab: Tab = .{
        .window = undefined,
        .title_alloc = alloc,
        .tree = nested.tree,
        .active_surface = nested.first,
        .split_layout = layout_,
        .initialized = false,
    };
    nested.tree = .empty;
    layout_ = undefined;
    defer {
        if (tab.split_layout) |*value| value.deinit(alloc);
        tab.split_layout = null;
        tab.tree.deinit();
    }

    const normal = try tab.indexCommittedChromeLayout(alloc, bounds);
    defer {
        alloc.free(normal.leaves);
        alloc.free(normal.dividers);
    }
    for (tab.tree.nodes, 0..) |node, index| switch (node) {
        .leaf => {
            try testing.expect(normal.leaves[index] != null);
            try testing.expect(normal.dividers[index] == null);
        },
        .split => {
            try testing.expect(normal.leaves[index] == null);
            try testing.expect(normal.dividers[index] != null);
        },
    };

    {
        const original_leaves = tab.split_layout.?.leaves;
        tab.split_layout.?.leaves = original_leaves[0 .. original_leaves.len - 1];
        defer tab.split_layout.?.leaves = original_leaves;
        try testing.expectError(
            error.InvalidCommittedLayout,
            tab.indexCommittedChromeLayout(alloc, bounds),
        );
    }
    {
        const saved_leaf_handle = tab.split_layout.?.leaves[1].handle;
        tab.split_layout.?.leaves[1].handle = tab.split_layout.?.leaves[0].handle;
        defer tab.split_layout.?.leaves[1].handle = saved_leaf_handle;
        try testing.expectError(
            error.InvalidCommittedLayout,
            tab.indexCommittedChromeLayout(alloc, bounds),
        );
    }
    {
        const saved_leaf_handle = tab.split_layout.?.leaves[0].handle;
        const foreign_index = std.math.cast(
            Tree.Node.Handle.Backing,
            tab.tree.nodes.len,
        ) orelse unreachable;
        tab.split_layout.?.leaves[0].handle = @enumFromInt(foreign_index);
        defer tab.split_layout.?.leaves[0].handle = saved_leaf_handle;
        try testing.expectError(
            error.InvalidCommittedLayout,
            tab.indexCommittedChromeLayout(alloc, bounds),
        );
    }
    {
        const saved_rect = tab.split_layout.?.leaves[0].rect;
        tab.split_layout.?.leaves[0].rect.x = bounds.x - 1;
        defer tab.split_layout.?.leaves[0].rect = saved_rect;
        try testing.expectError(
            error.InvalidCommittedLayout,
            tab.indexCommittedChromeLayout(alloc, bounds),
        );
    }
    {
        const saved_divider_handle = tab.split_layout.?.dividers[1].handle;
        tab.split_layout.?.dividers[1].handle = tab.split_layout.?.dividers[0].handle;
        defer tab.split_layout.?.dividers[1].handle = saved_divider_handle;
        try testing.expectError(
            error.InvalidCommittedLayout,
            tab.indexCommittedChromeLayout(alloc, bounds),
        );
    }
    {
        const saved_divider_layout = tab.split_layout.?.dividers[0].layout;
        tab.split_layout.?.dividers[0].layout = switch (saved_divider_layout) {
            .horizontal => .vertical,
            .vertical => .horizontal,
        };
        defer tab.split_layout.?.dividers[0].layout = saved_divider_layout;
        try testing.expectError(
            error.InvalidCommittedLayout,
            tab.indexCommittedChromeLayout(alloc, bounds),
        );
    }
    {
        const saved_bounds = tab.split_layout.?.dividers[0].bounds;
        tab.split_layout.?.dividers[0].bounds.width -= 1;
        defer tab.split_layout.?.dividers[0].bounds = saved_bounds;
        try testing.expectError(
            error.InvalidCommittedLayout,
            tab.indexCommittedChromeLayout(alloc, bounds),
        );
    }

    const zoomed = tab.handleForSurface(nested.first).?;
    const saved_root_divider = tab.split_layout.?.dividers[0];
    tab.setZoomMembership(zoomed);
    tab.split_layout.?.deinit(alloc);
    tab.split_layout = try SplitLayout.project(Tree, alloc, &tab.tree, bounds, 4);
    try testing.expectEqual(@as(usize, 1), tab.split_layout.?.leaves.len);
    try testing.expectEqual(@as(usize, 0), tab.split_layout.?.dividers.len);

    const zoom = try tab.indexCommittedChromeLayout(alloc, bounds);
    defer {
        alloc.free(zoom.leaves);
        alloc.free(zoom.dividers);
    }
    try testing.expectEqual(bounds, zoom.leaves[zoomed.idx()].?);
    for (tab.tree.nodes, 0..) |node, index| switch (node) {
        .leaf => try testing.expectEqual(index == zoomed.idx(), zoom.leaves[index] != null),
        .split => try testing.expect(zoom.dividers[index] == null),
    };

    // A zoom projection must never smuggle a divider into the retained source.
    {
        var bogus_dividers = [_]LayoutDivider{saved_root_divider};
        const empty_dividers = tab.split_layout.?.dividers;
        tab.split_layout.?.dividers = bogus_dividers[0..];
        defer tab.split_layout.?.dividers = empty_dividers;
        try testing.expectError(
            error.InvalidCommittedLayout,
            tab.indexCommittedChromeLayout(alloc, bounds),
        );
    }
}

test "Win32 Tab builds hidden zoom chrome from production tree and HWND geometry" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const Fixtures = @import("UiaTestFixtures.zig");
    var apartment = try Fixtures.ComApartment.init(.allow_changed_mode);
    defer apartment.deinit();
    var owner = try ChromeSnapshotTestWindow.init(640, 360);
    defer owner.deinit();
    var page = try ChromeSnapshotTestWindow.init(320, 180);
    defer page.deinit();
    var first_host = try ChromeSnapshotTestWindow.init(100, 60);
    defer first_host.deinit();
    var second_host = try ChromeSnapshotTestWindow.init(100, 60);
    defer second_host.deinit();
    var third_host = try ChromeSnapshotTestWindow.init(100, 60);
    defer third_host.deinit();
    const foreground = c.GetForegroundWindow();
    for ([_]c.HWND{
        owner.hwnd,
        page.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        third_host.hwnd,
    }) |hwnd| {
        try testing.expect(c.IsWindow(hwnd) != 0);
        try testing.expect(c.IsWindowVisible(hwnd) == 0);
        try testing.expect(hwnd != foreground);
    }

    var window: Window = .{ .app = undefined, .hwnd = owner.hwnd };

    var nested = try initReferenceNestedTree(alloc);
    var tab: Tab = .{
        .window = &window,
        .title_alloc = alloc,
        .hwnd = page.hwnd,
        .tree = nested.tree,
        .active_surface = nested.first,
        .uia_chrome_provider_id = Accessibility.allocateStableId(),
        .structure_generation = 18,
        .parent_visible = false,
        .initialized = true,
    };
    nested.tree = .empty;
    defer {
        var clear_hosts = tab.tree.iterator();
        while (clear_hosts.next()) |entry| entry.view.host_hwnd = null;
        if (tab.split_layout) |*value| value.deinit(alloc);
        tab.split_layout = null;
        if (tab.uia_chrome_split_identities.len > 0)
            alloc.free(tab.uia_chrome_split_identities);
        tab.uia_chrome_split_identities = &.{};
        tab.initialized = false;
        tab.hwnd = null;
        tab.tree.deinit();
    }

    const host_hwnds = [_]c.HWND{
        first_host.hwnd,
        second_host.hwnd,
        third_host.hwnd,
    };
    const original_titles = [_][]const u8{
        "Alpha α",
        "Japanese 日本語",
        "Rocket 🚀",
    };
    var pane_ids: [3]u64 = undefined;
    var pane_handles: [3]Tree.Node.Handle = undefined;
    var pane_index: usize = 0;
    var active_storage_index: usize = 0;
    var surfaces = tab.tree.iterator();
    while (surfaces.next()) |entry| : (pane_index += 1) {
        try testing.expect(pane_index < host_hwnds.len);
        entry.view.window = &window;
        entry.view.host_hwnd = host_hwnds[pane_index];
        entry.view.accessibility_id = Accessibility.allocateStableId();
        try entry.view.title_state.setRaw(original_titles[pane_index]);
        pane_ids[pane_index] = entry.view.accessibility_id;
        pane_handles[pane_index] = entry.handle;
        if (entry.view == tab.active_surface) active_storage_index = pane_index;
    }
    try testing.expectEqual(host_hwnds.len, pane_index);

    const visual_numbers = try alloc.alloc(u32, tab.tree.nodes.len);
    defer alloc.free(visual_numbers);
    const visual_pane_count = try tab.paneVisualNumbers(visual_numbers);
    try testing.expectEqual(@as(u32, pane_ids.len), visual_pane_count);
    var pane_visual_numbers: [3]u32 = undefined;
    for (pane_handles, 0..) |handle, index| {
        pane_visual_numbers[index] = visual_numbers[handle.idx()];
        try testing.expect(pane_visual_numbers[index] != 0);
    }
    // This adversarial topology stores leaves as first/third/second while its
    // recursive visual order is first/second/third.
    try testing.expectEqualSlices(
        u32,
        &.{ 1, 3, 2 },
        &pane_visual_numbers,
    );

    var client: c.RECT = undefined;
    try testing.expect(c.GetClientRect(page.hwnd, &client) != 0);
    const client_bounds = clientRectBounds(client) orelse
        return error.InvalidTestClientBounds;
    try testing.expectEqual(@as(i32, 320), client_bounds.width);
    try testing.expectEqual(@as(i32, 180), client_bounds.height);
    tab.split_layout = try SplitLayout.project(
        Tree,
        alloc,
        &tab.tree,
        client_bounds,
        4,
    );
    _ = window.focus_model.reconcile(
        true,
        @intFromPtr(tab.active_surface),
    );
    try testing.expect(window.isSurfaceFocused(tab.active_surface));

    var screen_origin: c.POINT = .{ .x = 0, .y = 0 };
    try testing.expect(c.ClientToScreen(page.hwnd, &screen_origin) != 0);
    const expected_bounds = chromeScreenRect(screen_origin, client_bounds);
    try testing.expect(expected_bounds.x < 0 and expected_bounds.y < 0);

    const normal_generation = tab.structure_generation;
    const normal_shared = try tab.buildUiaChromeSnapshotWithAllocator(alloc, 1);
    defer normal_shared.release();
    const normal = &normal_shared.value;
    try testing.expectEqual(@as(u64, 1), normal.revision);
    try testing.expectEqual(normal_generation, normal.structure_generation);
    try testing.expect(normal.root.offscreen);
    try testing.expect(normal.root.bounds.eql(expected_bounds));
    try testing.expectEqual(@as(u32, 1), normal.root.children.len);
    try testing.expectEqual(@as(usize, 7), normal.nodes.len);
    try testing.expectEqual(null, normal.focusedPane());
    try testing.expectEqualSlices(
        u16,
        std.unicode.utf8ToUtf16LeStringLiteral("Terminal tab: Alpha α"),
        normal.root.name,
    );

    var pane_nodes: [3]u32 = undefined;
    var pane_runtime_ids: [3]UiaChromeModel.RuntimeId = undefined;
    var visual_pane_nodes: [3]u32 = undefined;
    for (pane_ids, 0..) |pane_id, index| {
        const node_index = normal.resolve(.{
            .kind = .pane,
            .id = pane_id,
            .generation = null,
        }) orelse return error.MissingTestPane;
        pane_nodes[index] = node_index;
        visual_pane_nodes[pane_visual_numbers[index] - 1] = node_index;
        pane_runtime_ids[index] = normal.runtimeId(node_index).?;
        const node = normal.nodes[node_index];
        const pane = switch (node.target) {
            .pane => |value| value,
            else => return error.UnexpectedTestNode,
        };
        try testing.expect(node.offscreen);
        try testing.expect(node.enabled);
        try testing.expect(!pane.focused);
        try testing.expectEqual(index == active_storage_index, pane.active);
        try testing.expectEqual(pane_visual_numbers[index], pane.visual_number);
        try testing.expectEqual(@intFromPtr(host_hwnds[index]), pane.host_hwnd);
        const leaf_rect = for (tab.split_layout.?.leaves) |leaf| {
            if (leaf.handle == pane_handles[index]) break leaf.rect;
        } else return error.MissingTestLeaf;
        try testing.expect(node.bounds.eql(chromeScreenRect(screen_origin, leaf_rect)));

        const expected_name_utf8 = try std.fmt.allocPrint(
            alloc,
            "Terminal pane {d} of 3: {s}",
            .{ pane_visual_numbers[index], original_titles[index] },
        );
        defer alloc.free(expected_name_utf8);
        const expected_name = try std.unicode.utf8ToUtf16LeAlloc(
            alloc,
            expected_name_utf8,
        );
        defer alloc.free(expected_name);
        try testing.expectEqualSlices(u16, expected_name, node.name);
    }

    const normal_identities = try alloc.dupe(
        ChromeSplitIdentity,
        tab.uia_chrome_split_identities,
    );
    defer alloc.free(normal_identities);
    try testing.expectEqual(@as(usize, 2), tab.split_layout.?.dividers.len);
    var group_nodes: [2]u32 = undefined;
    var divider_nodes: [2]u32 = undefined;
    for (tab.split_layout.?.dividers, 0..) |divider, index| {
        const identity = normal_identities[divider.handle.idx()];
        const group_node = normal.resolve(.{
            .kind = .split_group,
            .id = identity.group_id,
            .generation = normal_generation,
        }) orelse return error.MissingTestSplitGroup;
        const divider_node = normal.resolve(.{
            .kind = .divider,
            .id = identity.divider_id,
            .generation = normal_generation,
        }) orelse return error.MissingTestDivider;
        group_nodes[index] = group_node;
        divider_nodes[index] = divider_node;

        const group = normal.nodes[group_node];
        const separator = normal.nodes[divider_node];
        try testing.expect(group.offscreen and separator.offscreen);
        try testing.expect(group.enabled and separator.enabled);
        try testing.expect(group.bounds.eql(chromeScreenRect(
            screen_origin,
            divider.bounds,
        )));
        try testing.expect(separator.bounds.eql(chromeScreenRect(
            screen_origin,
            divider.rect,
        )));
        const group_target = switch (group.target) {
            .split_group => |value| value,
            else => return error.UnexpectedTestNode,
        };
        const divider_target = switch (separator.target) {
            .divider => |value| value,
            else => return error.UnexpectedTestNode,
        };
        try testing.expectEqual(normal_generation, group_target.generation);
        try testing.expectEqual(normal_generation, divider_target.generation);
        try testing.expectEqual(@as(u32, @intCast(divider.handle.idx())), group_target.handle_index);
        try testing.expectEqual(group_target.handle_index, divider_target.handle_index);
        try testing.expect(divider_target.containing_bounds.eql(chromeScreenRect(
            screen_origin,
            divider.bounds,
        )));
        const expected_thickness: f64 = @floatFromInt(switch (divider.layout) {
            .horizontal => divider.rect.width,
            .vertical => divider.rect.height,
        });
        const expected_orientation: UiaChromeModel.Orientation = switch (divider.layout) {
            .horizontal => .horizontal,
            .vertical => .vertical,
        };
        try testing.expectEqual(expected_orientation, group_target.orientation);
        try testing.expectEqual(expected_orientation, divider_target.orientation);
        try testing.expectEqual(expected_thickness, divider_target.thickness);
        const expected_group_name = switch (divider.layout) {
            .horizontal => std.unicode.utf8ToUtf16LeStringLiteral(
                "Horizontal terminal split",
            ),
            .vertical => std.unicode.utf8ToUtf16LeStringLiteral(
                "Vertical terminal split",
            ),
        };
        try testing.expectEqualSlices(u16, expected_group_name, group.name);
        try testing.expectEqual(@as(usize, 0), separator.name.len);
    }

    // The projected nested tree is root group -> pane 1, divider, nested group
    // and nested group -> pane 2, divider, pane 3.
    try testing.expect(std.meta.eql(
        UiaChromeModel.Element{ .node = group_nodes[0] },
        normal.navigate(.root, .first_child).?,
    ));
    try testing.expect(std.meta.eql(
        UiaChromeModel.Element{ .node = visual_pane_nodes[0] },
        normal.navigate(.{ .node = group_nodes[0] }, .first_child).?,
    ));
    try testing.expect(std.meta.eql(
        UiaChromeModel.Element{ .node = divider_nodes[0] },
        normal.navigate(.{ .node = visual_pane_nodes[0] }, .next_sibling).?,
    ));
    try testing.expect(std.meta.eql(
        UiaChromeModel.Element{ .node = group_nodes[1] },
        normal.navigate(.{ .node = divider_nodes[0] }, .next_sibling).?,
    ));
    try testing.expect(std.meta.eql(
        UiaChromeModel.Element{ .node = visual_pane_nodes[1] },
        normal.navigate(.{ .node = group_nodes[1] }, .first_child).?,
    ));
    try testing.expect(std.meta.eql(
        UiaChromeModel.Element{ .node = divider_nodes[1] },
        normal.navigate(.{ .node = visual_pane_nodes[1] }, .next_sibling).?,
    ));
    try testing.expect(std.meta.eql(
        UiaChromeModel.Element{ .node = visual_pane_nodes[2] },
        normal.navigate(.{ .node = divider_nodes[1] }, .next_sibling).?,
    ));

    // Immutable model strings must outlive replacement of every source title.
    var mutate_titles = tab.tree.iterator();
    while (mutate_titles.next()) |entry|
        try entry.view.title_state.setRaw("Mutated after capture 🚧");
    try testing.expectEqualSlices(
        u16,
        std.unicode.utf8ToUtf16LeStringLiteral("Terminal tab: Alpha α"),
        normal.root.name,
    );
    for (pane_nodes, 0..) |node_index, index| {
        const expected_name_utf8 = try std.fmt.allocPrint(
            alloc,
            "Terminal pane {d} of 3: {s}",
            .{ pane_visual_numbers[index], original_titles[index] },
        );
        defer alloc.free(expected_name_utf8);
        const expected_name = try std.unicode.utf8ToUtf16LeAlloc(
            alloc,
            expected_name_utf8,
        );
        defer alloc.free(expected_name);
        try testing.expectEqualSlices(u16, expected_name, normal.nodes[node_index].name);
    }

    const zoomed = tab.handleForSurface(tab.active_surface).?;
    tab.split_layout.?.deinit(alloc);
    tab.split_layout = null;
    tab.setZoomMembership(zoomed);
    tab.split_layout = try SplitLayout.project(
        Tree,
        alloc,
        &tab.tree,
        client_bounds,
        4,
    );
    const zoom_shared = try tab.buildUiaChromeSnapshotWithAllocator(alloc, 2);
    defer zoom_shared.release();
    const zoom = &zoom_shared.value;
    try testing.expectEqual(@as(u64, 2), zoom.revision);
    try testing.expectEqual(tab.structure_generation, zoom.structure_generation);
    try testing.expect(zoom.root.offscreen);
    try testing.expect(zoom.root.bounds.eql(expected_bounds));
    try testing.expectEqual(@as(u32, 1), zoom.root.children.len);
    try testing.expectEqual(@as(usize, 3), zoom.nodes.len);
    try testing.expectEqual(null, zoom.focusedPane());
    try testing.expectEqualSlices(
        u16,
        std.unicode.utf8ToUtf16LeStringLiteral(
            "Terminal tab: Mutated after capture 🚧",
        ),
        zoom.root.name,
    );

    for (pane_ids, 0..) |pane_id, index| {
        const node_index = zoom.resolve(.{
            .kind = .pane,
            .id = pane_id,
            .generation = null,
        }) orelse return error.MissingTestPane;
        try testing.expectEqual(
            pane_runtime_ids[index],
            zoom.runtimeId(node_index).?,
        );
        const node = zoom.nodes[node_index];
        const pane = switch (node.target) {
            .pane => |value| value,
            else => return error.UnexpectedTestNode,
        };
        try testing.expect(node.offscreen and node.enabled);
        try testing.expect(!pane.focused);
        try testing.expectEqual(index == active_storage_index, pane.active);
        try testing.expectEqual(pane_visual_numbers[index], pane.visual_number);
        try testing.expectEqual(@intFromPtr(host_hwnds[index]), pane.host_hwnd);
        if (index == active_storage_index) {
            try testing.expect(node.bounds.eql(expected_bounds));
            try testing.expect(std.meta.eql(
                UiaChromeModel.Element.root,
                zoom.navigate(.{ .node = node_index }, .parent).?,
            ));
        } else {
            try testing.expectEqual(expected_bounds.x, node.bounds.x);
            try testing.expectEqual(expected_bounds.y, node.bounds.y);
            try testing.expectEqual(@as(f64, 0), node.bounds.width);
            try testing.expectEqual(@as(f64, 0), node.bounds.height);
            try testing.expectEqual(
                null,
                zoom.navigate(.{ .node = node_index }, .parent),
            );
        }
    }
    const zoomed_active = zoom.resolve(.{
        .kind = .pane,
        .id = pane_ids[active_storage_index],
        .generation = null,
    }).?;
    const zoomed_name_utf8 = try std.fmt.allocPrint(
        alloc,
        "Terminal pane {d} of 3: Mutated after capture 🚧",
        .{pane_visual_numbers[active_storage_index]},
    );
    defer alloc.free(zoomed_name_utf8);
    const zoomed_name = try std.unicode.utf8ToUtf16LeAlloc(
        alloc,
        zoomed_name_utf8,
    );
    defer alloc.free(zoomed_name);
    try testing.expectEqualSlices(
        u16,
        zoomed_name,
        zoom.nodes[zoomed_active].name,
    );

    for (normal_identities, 0..) |identity, index| {
        if (identity.group_id == 0) continue;
        try testing.expectEqual(null, zoom.resolve(.{
            .kind = .split_group,
            .id = identity.group_id,
            .generation = normal_generation,
        }));
        try testing.expectEqual(null, zoom.resolve(.{
            .kind = .divider,
            .id = identity.divider_id,
            .generation = normal_generation,
        }));
        try testing.expect(identity.group_id !=
            tab.uia_chrome_split_identities[index].group_id);
        try testing.expect(identity.divider_id !=
            tab.uia_chrome_split_identities[index].divider_id);
    }

    // Null before initial creation is inert. Only the explicit recoverable
    // state may recreate a provider from a later committed snapshot.
    tab.refreshUiaChromeSnapshot();
    try testing.expectEqual(null, tab.uia_chrome_provider);
    tab.uia_chrome_revision = 2;
    tab.uia_chrome_recovery_pending = true;
    try tab.recoverUiaChromeProviderWithAllocator(alloc);
    try testing.expect(tab.uia_chrome_provider != null);
    try testing.expect(!tab.uia_chrome_recovery_pending);
    try testing.expectEqual(@as(u64, 3), tab.uia_chrome_revision);
    tab.detachUiaChromeProvider();
    try testing.expectEqual(null, tab.uia_chrome_provider);
    try testing.expect(!tab.uia_chrome_recovery_pending);
    try testing.expect(c.GetForegroundWindow() != owner.hwnd);
    try testing.expect(c.GetForegroundWindow() != page.hwnd);
}

test "Win32 Tab UIA chrome uses physical geometry at 96 144 and 192 DPI" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const Fixtures = @import("UiaTestFixtures.zig");
    const Case = struct {
        dpi: c.UINT,
        client: SplitLayout.Rect,
        divider_thickness: i32,
        panes: [3]SplitLayout.Rect,
        root_divider: SplitLayout.Rect,
        nested_group: SplitLayout.Rect,
        nested_divider: SplitLayout.Rect,
    };
    const cases = [_]Case{
        .{
            .dpi = 96,
            .client = .{ .width = 320, .height = 180 },
            .divider_thickness = 4,
            .panes = .{
                .{ .width = 158, .height = 180 },
                .{ .x = 162, .width = 158, .height = 88 },
                .{ .x = 162, .y = 92, .width = 158, .height = 88 },
            },
            .root_divider = .{ .x = 158, .width = 4, .height = 180 },
            .nested_group = .{ .x = 162, .width = 158, .height = 180 },
            .nested_divider = .{
                .x = 162,
                .y = 88,
                .width = 158,
                .height = 4,
            },
        },
        .{
            .dpi = 144,
            .client = .{ .width = 480, .height = 270 },
            .divider_thickness = 6,
            .panes = .{
                .{ .width = 237, .height = 270 },
                .{ .x = 243, .width = 237, .height = 132 },
                .{ .x = 243, .y = 138, .width = 237, .height = 132 },
            },
            .root_divider = .{ .x = 237, .width = 6, .height = 270 },
            .nested_group = .{ .x = 243, .width = 237, .height = 270 },
            .nested_divider = .{
                .x = 243,
                .y = 132,
                .width = 237,
                .height = 6,
            },
        },
        .{
            .dpi = 192,
            .client = .{ .width = 640, .height = 360 },
            .divider_thickness = 8,
            .panes = .{
                .{ .width = 316, .height = 360 },
                .{ .x = 324, .width = 316, .height = 176 },
                .{ .x = 324, .y = 184, .width = 316, .height = 176 },
            },
            .root_divider = .{ .x = 316, .width = 8, .height = 360 },
            .nested_group = .{ .x = 324, .width = 316, .height = 360 },
            .nested_divider = .{
                .x = 324,
                .y = 176,
                .width = 316,
                .height = 8,
            },
        },
    };
    const Helpers = struct {
        fn leafRect(
            layout_: *const LayoutResult,
            handle: Tree.Node.Handle,
        ) ?SplitLayout.Rect {
            for (layout_.leaves) |leaf| {
                if (leaf.handle == handle) return leaf.rect;
            }
            return null;
        }

        fn divider(
            layout_: *const LayoutResult,
            handle: Tree.Node.Handle,
        ) ?LayoutDivider {
            for (layout_.dividers) |value| {
                if (value.handle == handle) return value;
            }
            return null;
        }

        fn expectScreenRect(
            actual: UiaChromeModel.Rect,
            origin: c.POINT,
            local: SplitLayout.Rect,
        ) !void {
            try testing.expect(actual.eql(chromeScreenRect(origin, local)));
        }

        fn expectNotForeground(hwnds: []const c.HWND) !void {
            const foreground = c.GetForegroundWindow();
            for (hwnds) |hwnd| try testing.expect(hwnd != foreground);
        }

        fn expectCompleteBoundsDiff(
            old: *const UiaChromeModel,
            new: *const UiaChromeModel,
        ) !void {
            var changes = try UiaChromeModel.diff(alloc, old, new, .{
                .structure = true,
                .bounds = true,
            });
            defer changes.deinit();
            try testing.expect(!changes.structure_changed);
            try testing.expectEqual(old.nodes.len + 1, changes.properties.len);
            for (changes.properties, 0..) |change, index| {
                try testing.expectEqual(UiaChromeModel.Property.bounds, change.property);
                if (index == 0) {
                    switch (change.subject) {
                        .root => {},
                        .node => return error.UnexpectedBoundsDiffSubject,
                    }
                    continue;
                }
                const key = switch (change.subject) {
                    .root => return error.UnexpectedBoundsDiffSubject,
                    .node => |value| value,
                };
                try testing.expect(key.eql(old.nodeKey(@intCast(index - 1))));
            }
        }
    };

    var apartment = try Fixtures.ComApartment.init(.allow_changed_mode);
    defer apartment.deinit();
    var owner = try ChromeSnapshotTestWindow.init(640, 360);
    defer owner.deinit();
    var page = try ChromeSnapshotTestWindow.init(320, 180);
    defer page.deinit();
    var first_host = try ChromeSnapshotTestWindow.init(100, 60);
    defer first_host.deinit();
    var second_host = try ChromeSnapshotTestWindow.init(100, 60);
    defer second_host.deinit();
    var third_host = try ChromeSnapshotTestWindow.init(100, 60);
    defer third_host.deinit();

    const hwnds = [_]c.HWND{
        owner.hwnd,
        page.hwnd,
        first_host.hwnd,
        second_host.hwnd,
        third_host.hwnd,
    };
    for (hwnds) |hwnd| {
        try testing.expect(c.IsWindow(hwnd) != 0);
        try testing.expect(c.IsWindowVisible(hwnd) == 0);
        try testing.expect(c.MonitorFromWindow(
            hwnd,
            c.MONITOR_DEFAULTTONULL,
        ) == null);
    }
    try Helpers.expectNotForeground(&hwnds);

    var window: Window = .{ .app = undefined, .hwnd = owner.hwnd };
    var nested = try initReferenceNestedTree(alloc);
    var tab: Tab = .{
        .window = &window,
        .title_alloc = alloc,
        .hwnd = page.hwnd,
        .tree = nested.tree,
        .active_surface = nested.first,
        .uia_chrome_provider_id = Accessibility.allocateStableId(),
        .structure_generation = 24,
        .parent_visible = true,
        .initialized = true,
    };
    nested.tree = .empty;
    defer {
        var clear_hosts = tab.tree.iterator();
        while (clear_hosts.next()) |entry| entry.view.host_hwnd = null;
        if (tab.split_layout) |*value| value.deinit(alloc);
        if (tab.uia_chrome_split_identities.len > 0)
            alloc.free(tab.uia_chrome_split_identities);
        tab.tree.deinit();
    }

    const root_split = switch (tab.tree.nodes[Tree.Node.Handle.root.idx()]) {
        .split => |value| value,
        .leaf => return error.UnexpectedDpiTestTopology,
    };
    try testing.expectEqual(Tree.Split.Layout.horizontal, root_split.layout);
    const nested_handle = root_split.right;
    const nested_split = switch (tab.tree.nodes[nested_handle.idx()]) {
        .split => |value| value,
        .leaf => return error.UnexpectedDpiTestTopology,
    };
    try testing.expectEqual(Tree.Split.Layout.vertical, nested_split.layout);
    const pane_handles = [_]Tree.Node.Handle{
        root_split.left,
        nested_split.left,
        nested_split.right,
    };
    var panes: [3]*Surface = undefined;
    for (pane_handles, 0..) |handle, index| {
        panes[index] = switch (tab.tree.nodes[handle.idx()]) {
            .leaf => |surface| surface,
            .split => return error.UnexpectedDpiTestTopology,
        };
    }
    try testing.expectEqual(nested.first, panes[0]);

    const host_hwnds = [_]c.HWND{
        first_host.hwnd,
        second_host.hwnd,
        third_host.hwnd,
    };
    var pane_ids: [3]u64 = undefined;
    for (panes, host_hwnds, 0..) |surface, host, index| {
        surface.window = &window;
        surface.host_hwnd = host;
        surface.accessibility_id = Accessibility.allocateStableId();
        try surface.title_state.setRaw(switch (index) {
            0 => "DPI alpha",
            1 => "DPI beta",
            2 => "DPI gamma",
            else => unreachable,
        });
        pane_ids[index] = surface.accessibility_id;
    }

    var previous: ?*UiaChromeModel.Shared = null;
    defer if (previous) |value| value.release();
    for (cases, 0..) |case, case_index| {
        try testing.expectEqual(
            case.divider_thickness,
            dividerThicknessForDpi(case.dpi),
        );
        try testing.expect(c.SetWindowPos(
            page.hwnd,
            null,
            0,
            0,
            case.client.width,
            case.client.height,
            c.SWP_NOMOVE | c.SWP_NOACTIVATE | c.SWP_NOZORDER,
        ) != 0);
        try Helpers.expectNotForeground(&hwnds);
        try testing.expect(c.IsWindowVisible(page.hwnd) == 0);
        try testing.expect(c.MonitorFromWindow(
            page.hwnd,
            c.MONITOR_DEFAULTTONULL,
        ) == null);

        var client: c.RECT = undefined;
        try testing.expect(c.GetClientRect(page.hwnd, &client) != 0);
        const client_bounds = clientRectBounds(client) orelse
            return error.InvalidDpiTestClientBounds;
        try testing.expectEqual(case.client, client_bounds);
        if (tab.split_layout) |*value| value.deinit(alloc);
        tab.split_layout = try SplitLayout.project(
            Tree,
            alloc,
            &tab.tree,
            client_bounds,
            case.divider_thickness,
        );
        try testing.expectEqual(@as(usize, 3), tab.split_layout.?.leaves.len);
        try testing.expectEqual(@as(usize, 2), tab.split_layout.?.dividers.len);
        for (pane_handles, case.panes) |handle, expected| {
            try testing.expectEqual(
                expected,
                Helpers.leafRect(&tab.split_layout.?, handle) orelse
                    return error.MissingDpiTestLeaf,
            );
        }
        const root_commit = Helpers.divider(
            &tab.split_layout.?,
            Tree.Node.Handle.root,
        ) orelse return error.MissingDpiTestDivider;
        const nested_commit = Helpers.divider(
            &tab.split_layout.?,
            nested_handle,
        ) orelse return error.MissingDpiTestDivider;
        try testing.expectEqual(case.client, root_commit.bounds);
        try testing.expectEqual(case.root_divider, root_commit.rect);
        try testing.expectEqual(case.nested_group, nested_commit.bounds);
        try testing.expectEqual(case.nested_divider, nested_commit.rect);

        var screen_origin: c.POINT = .{ .x = 0, .y = 0 };
        try testing.expect(c.ClientToScreen(page.hwnd, &screen_origin) != 0);
        try testing.expect(screen_origin.x < 0 and screen_origin.y < 0);
        const shared = try tab.buildUiaChromeSnapshotWithAllocator(
            alloc,
            @intCast(case_index + 1),
        );
        var shared_owned = true;
        errdefer if (shared_owned) shared.release();
        const snapshot = &shared.value;
        try testing.expect(snapshot.root.offscreen);
        try Helpers.expectScreenRect(snapshot.root.bounds, screen_origin, case.client);
        try testing.expectEqual(@as(usize, 7), snapshot.nodes.len);

        var pane_nodes: [3]u32 = undefined;
        for (pane_ids, case.panes, 0..) |pane_id, expected, index| {
            const node_index = snapshot.resolve(.{
                .kind = .pane,
                .id = pane_id,
                .generation = null,
            }) orelse return error.MissingDpiTestPane;
            pane_nodes[index] = node_index;
            try testing.expect(snapshot.nodes[node_index].offscreen);
            try Helpers.expectScreenRect(
                snapshot.nodes[node_index].bounds,
                screen_origin,
                expected,
            );
        }

        const root_identity = tab.uia_chrome_split_identities[
            Tree.Node.Handle.root.idx()
        ];
        const nested_identity = tab.uia_chrome_split_identities[nested_handle.idx()];
        const root_group_node = snapshot.resolve(.{
            .kind = .split_group,
            .id = root_identity.group_id,
            .generation = tab.structure_generation,
        }) orelse return error.MissingDpiTestSplitGroup;
        const root_divider_node = snapshot.resolve(.{
            .kind = .divider,
            .id = root_identity.divider_id,
            .generation = tab.structure_generation,
        }) orelse return error.MissingDpiTestDivider;
        const nested_group_node = snapshot.resolve(.{
            .kind = .split_group,
            .id = nested_identity.group_id,
            .generation = tab.structure_generation,
        }) orelse return error.MissingDpiTestSplitGroup;
        const nested_divider_node = snapshot.resolve(.{
            .kind = .divider,
            .id = nested_identity.divider_id,
            .generation = tab.structure_generation,
        }) orelse return error.MissingDpiTestDivider;
        try Helpers.expectScreenRect(
            snapshot.nodes[root_group_node].bounds,
            screen_origin,
            case.client,
        );
        try Helpers.expectScreenRect(
            snapshot.nodes[root_divider_node].bounds,
            screen_origin,
            case.root_divider,
        );
        try Helpers.expectScreenRect(
            snapshot.nodes[nested_group_node].bounds,
            screen_origin,
            case.nested_group,
        );
        try Helpers.expectScreenRect(
            snapshot.nodes[nested_divider_node].bounds,
            screen_origin,
            case.nested_divider,
        );
        const root_target = snapshot.nodes[root_divider_node].target.divider;
        const nested_target = snapshot.nodes[nested_divider_node].target.divider;
        try testing.expectEqual(
            @as(f64, @floatFromInt(case.divider_thickness)),
            root_target.thickness,
        );
        try testing.expectEqual(root_target.thickness, nested_target.thickness);
        try Helpers.expectScreenRect(
            root_target.containing_bounds,
            screen_origin,
            case.client,
        );
        try Helpers.expectScreenRect(
            nested_target.containing_bounds,
            screen_origin,
            case.nested_group,
        );

        const pane_one = snapshot.nodes[pane_nodes[0]].bounds;
        const pane_two = snapshot.nodes[pane_nodes[1]].bounds;
        const pane_three = snapshot.nodes[pane_nodes[2]].bounds;
        const root_thumb = snapshot.nodes[root_divider_node].bounds;
        const nested_thumb = snapshot.nodes[nested_divider_node].bounds;
        const nested_bounds = snapshot.nodes[nested_group_node].bounds;
        try testing.expectEqual(pane_one.x + pane_one.width, root_thumb.x);
        try testing.expectEqual(root_thumb.x + root_thumb.width, nested_bounds.x);
        try testing.expectEqual(pane_two.y + pane_two.height, nested_thumb.y);
        try testing.expectEqual(nested_thumb.y + nested_thumb.height, pane_three.y);

        if (previous) |old| {
            try testing.expect(old.value.root.bounds.width != snapshot.root.bounds.width);
            try testing.expect(old.value.root.bounds.height != snapshot.root.bounds.height);
            try Helpers.expectCompleteBoundsDiff(&old.value, snapshot);
            old.release();
        }
        previous = shared;
        shared_owned = false;
        try Helpers.expectNotForeground(&hwnds);
    }
    try Helpers.expectNotForeground(&hwnds);
    for (hwnds) |hwnd| try testing.expect(c.IsWindowVisible(hwnd) == 0);
}

test "UIA chrome event publication commits the Tab revision before page flush" {
    const testing = std.testing;
    const initial_name = std.unicode.utf8ToUtf16LeStringLiteral("Initial page");
    const published_name = std.unicode.utf8ToUtf16LeStringLiteral(
        "Published page",
    );
    const fixture = try ChromeEventTabFixture.init(
        testing.allocator,
        initial_name,
        101,
    );
    defer fixture.deinit();
    const published = try fixture.snapshot(2, 202, published_name);
    defer published.release();
    fixture.sink.expected_name = published_name;

    try testing.expectEqual(c.S_OK, fixture.publish(published));
    try testing.expectEqual(@as(u64, 2), fixture.tab.uia_chrome_revision);
    try testing.expect(fixture.sink.provider.publishedEventTurnQueued());
    try testing.expectEqual(@as(usize, 0), fixture.sink.structure_raises);

    var message = takeUiaChromeEventMessage(fixture.page) orelse
        return error.MissingChromeEventMessage;
    try testing.expect(!hasUiaChromeEventMessage(fixture.page));
    _ = c.DispatchMessageW(&message);

    try testing.expectEqual(@as(usize, 1), fixture.sink.structure_raises);
    try testing.expectEqual(@as(usize, 1), fixture.sink.observations);
    try testing.expectEqual(@as(u64, 2), fixture.sink.observed_revisions[0]);
    try testing.expect(fixture.sink.observed_names[0]);
    try testing.expectEqual(c.S_OK, fixture.sink.query_hr);
    try testing.expectEqual(@as(usize, 0), fixture.sink.clients_queries);
    try testing.expectEqual(@as(usize, 0), fixture.sink.property_raises);
    try testing.expectEqual(@as(usize, 0), fixture.sink.automation_raises);
    try testing.expect(!fixture.sink.provider.publishedEventTurnQueued());
    try testing.expect(!fixture.sink.provider.eventDeliveryPending());
    try fixture.owner.expectNotForeground();
}

test "UIA chrome event same-turn publications coalesce to the final delta" {
    const testing = std.testing;
    const initial_name = std.unicode.utf8ToUtf16LeStringLiteral("Initial page");
    const intermediate_name = std.unicode.utf8ToUtf16LeStringLiteral(
        "Intermediate page",
    );
    const final_name = std.unicode.utf8ToUtf16LeStringLiteral("Final page");
    const fixture = try ChromeEventTabFixture.init(
        testing.allocator,
        initial_name,
        101,
    );
    defer fixture.deinit();
    const intermediate = try fixture.snapshot(2, 202, intermediate_name);
    defer intermediate.release();
    const final = try fixture.snapshot(3, 303, final_name);
    defer final.release();
    fixture.sink.expected_name = final_name;

    try testing.expectEqual(c.S_OK, fixture.publish(intermediate));
    try testing.expectEqual(c.S_OK, fixture.publish(final));
    try testing.expectEqual(@as(u64, 3), fixture.tab.uia_chrome_revision);
    try testing.expect(fixture.sink.provider.publishedEventTurnQueued());

    var message = takeUiaChromeEventMessage(fixture.page) orelse
        return error.MissingChromeEventMessage;
    try testing.expect(!hasUiaChromeEventMessage(fixture.page));
    _ = c.DispatchMessageW(&message);

    try testing.expectEqual(@as(usize, 1), fixture.sink.structure_raises);
    try testing.expectEqual(@as(usize, 1), fixture.sink.observations);
    try testing.expectEqual(@as(u64, 3), fixture.sink.observed_revisions[0]);
    try testing.expect(fixture.sink.observed_names[0]);
    try testing.expect(!fixture.sink.provider.publishedEventTurnQueued());
    try testing.expect(!hasUiaChromeEventMessage(fixture.page));
    try fixture.owner.expectNotForeground();
}

test "UIA chrome event Window composition defers nested page dispatch" {
    const testing = std.testing;
    const initial_name = std.unicode.utf8ToUtf16LeStringLiteral("Initial page");
    const published_name = std.unicode.utf8ToUtf16LeStringLiteral(
        "Composed page",
    );
    const fixture = try ChromeEventTabFixture.init(
        testing.allocator,
        initial_name,
        101,
    );
    defer fixture.deinit();
    _ = try fixture.window.tabs.insert(
        testing.allocator,
        0,
        &fixture.tab,
        true,
    );
    const published = try fixture.snapshot(2, 202, published_name);
    defer published.release();
    fixture.sink.expected_name = published_name;

    var outer = fixture.window.deferUiaChromeEventDelivery();
    defer outer.deinit();
    var inner = fixture.window.deferUiaChromeEventDelivery();
    defer inner.deinit();
    try testing.expect(fixture.window.uiaChromeEventDeliveryDeferred());
    try testing.expectEqual(c.S_OK, fixture.publish(published));
    try testing.expect(fixture.sink.provider.publishedEventTurnQueued());

    // This dispatch stands in for an STA message pump entered by a native
    // accessibility composition callback. It consumes the provider token but
    // cannot expose the partially composed transaction.
    var nested = takeUiaChromeEventMessage(fixture.page) orelse
        return error.MissingNestedChromeEventMessage;
    _ = c.DispatchMessageW(&nested);
    try testing.expectEqual(@as(usize, 0), fixture.sink.structure_raises);
    try testing.expect(!fixture.sink.provider.publishedEventTurnQueued());
    try testing.expect(fixture.sink.provider.eventDeliveryPending());
    try testing.expect(!hasUiaChromeEventMessage(fixture.page));

    inner.deinit();
    try testing.expect(fixture.window.uiaChromeEventDeliveryDeferred());
    try testing.expect(!hasUiaChromeEventMessage(fixture.page));
    outer.deinit();
    try testing.expect(!fixture.window.uiaChromeEventDeliveryDeferred());
    try testing.expect(fixture.sink.provider.publishedEventTurnQueued());

    var committed = takeUiaChromeEventMessage(fixture.page) orelse
        return error.MissingCommittedChromeEventMessage;
    try testing.expect(!hasUiaChromeEventMessage(fixture.page));
    _ = c.DispatchMessageW(&committed);
    try testing.expectEqual(@as(usize, 1), fixture.sink.structure_raises);
    try testing.expectEqual(@as(u64, 2), fixture.sink.observed_revisions[0]);
    try testing.expect(fixture.sink.observed_names[0]);
    try testing.expect(!fixture.sink.provider.eventDeliveryPending());
    try testing.expect(!fixture.sink.provider.publishedEventTurnQueued());
    try fixture.owner.expectNotForeground();
}

test "UIA chrome event failed turn waits for an ordinary publication" {
    const testing = std.testing;
    const initial_name = std.unicode.utf8ToUtf16LeStringLiteral("Initial page");
    const failed_name = std.unicode.utf8ToUtf16LeStringLiteral("Failed turn");
    const recovered_name = std.unicode.utf8ToUtf16LeStringLiteral(
        "Recovered turn",
    );
    const fixture = try ChromeEventTabFixture.init(
        testing.allocator,
        initial_name,
        101,
    );
    defer fixture.deinit();
    const name_ids = try createChromeEventNamePropertyArray();
    defer _ = c.SafeArrayDestroy(name_ids);
    try testing.expectEqual(c.S_OK, tabTestComCall(
        fixture.sink.provider.adviseEventsProvider(),
        "AdviseEventAdded",
        .{ @as(c.EVENTID, 20004), name_ids },
    ));
    const failed = try fixture.snapshot(2, 202, failed_name);
    defer failed.release();
    fixture.sink.fail_bstr_allocation = true;
    try testing.expectEqual(c.S_OK, fixture.publish(failed));
    var failed_turn = takeUiaChromeEventMessage(fixture.page) orelse
        return error.MissingFailedChromeEventMessage;
    _ = c.DispatchMessageW(&failed_turn);

    try testing.expectEqual(@as(usize, 0), fixture.sink.structure_raises);
    try testing.expectEqual(@as(usize, 0), fixture.sink.property_raises);
    try testing.expectEqual(@as(usize, 1), fixture.sink.bstr_allocation_attempts);
    try testing.expectEqual(@as(usize, 0), fixture.sink.bstr_frees);
    try testing.expect(fixture.sink.provider.eventDeliveryPending());
    try testing.expect(!fixture.sink.provider.publishedEventTurnQueued());
    try testing.expect(!hasUiaChromeEventMessage(fixture.page));

    const recovered = try fixture.snapshot(3, 303, recovered_name);
    defer recovered.release();
    fixture.sink.fail_bstr_allocation = false;
    fixture.sink.expected_name = recovered_name;
    try testing.expectEqual(c.S_OK, fixture.publish(recovered));
    try testing.expect(fixture.sink.provider.publishedEventTurnQueued());
    var recovered_turn = takeUiaChromeEventMessage(fixture.page) orelse
        return error.MissingRecoveredChromeEventMessage;
    try testing.expect(!hasUiaChromeEventMessage(fixture.page));
    _ = c.DispatchMessageW(&recovered_turn);

    try testing.expectEqual(@as(usize, 1), fixture.sink.structure_raises);
    try testing.expectEqual(@as(usize, 1), fixture.sink.property_raises);
    try testing.expectEqual(@as(usize, 3), fixture.sink.bstr_allocation_attempts);
    try testing.expectEqual(@as(usize, 2), fixture.sink.bstr_frees);
    try testing.expectEqual(@as(usize, 2), fixture.sink.observations);
    try testing.expect(fixture.sink.observed_names[0]);
    try testing.expect(fixture.sink.observed_names[1]);
    try testing.expect(!fixture.sink.provider.eventDeliveryPending());
    try testing.expect(!fixture.sink.provider.publishedEventTurnQueued());
    try testing.expect(!hasUiaChromeEventMessage(fixture.page));
    try fixture.owner.expectNotForeground();
}

test "UIA chrome event reentrant publication queues a distinct next turn" {
    const testing = std.testing;
    const initial_name = std.unicode.utf8ToUtf16LeStringLiteral("Initial page");
    const first_name = std.unicode.utf8ToUtf16LeStringLiteral("First turn");
    const second_name = std.unicode.utf8ToUtf16LeStringLiteral("Second turn");
    const fixture = try ChromeEventTabFixture.init(
        testing.allocator,
        initial_name,
        101,
    );
    defer fixture.deinit();
    const first = try fixture.snapshot(2, 202, first_name);
    defer first.release();
    const second = try fixture.snapshot(3, 303, second_name);
    defer second.release();
    fixture.sink.expected_name = first_name;
    fixture.sink.reentrant_next = second;

    try testing.expectEqual(c.S_OK, fixture.publish(first));
    var first_message = takeUiaChromeEventMessage(fixture.page) orelse
        return error.MissingFirstChromeEventMessage;
    try testing.expect(!hasUiaChromeEventMessage(fixture.page));
    _ = c.DispatchMessageW(&first_message);

    try testing.expectEqual(c.S_OK, fixture.sink.reentrant_publish_hr);
    try testing.expectEqual(@as(u64, 3), fixture.tab.uia_chrome_revision);
    try testing.expectEqual(@as(usize, 1), fixture.sink.structure_raises);
    try testing.expectEqual(@as(u64, 2), fixture.sink.observed_revisions[0]);
    try testing.expect(fixture.sink.observed_names[0]);
    try testing.expect(fixture.sink.provider.publishedEventTurnQueued());

    var second_message = takeUiaChromeEventMessage(fixture.page) orelse
        return error.MissingSecondChromeEventMessage;
    try testing.expect(!hasUiaChromeEventMessage(fixture.page));
    fixture.sink.expected_name = second_name;
    _ = c.DispatchMessageW(&second_message);

    try testing.expectEqual(@as(usize, 2), fixture.sink.structure_raises);
    try testing.expectEqual(@as(usize, 2), fixture.sink.observations);
    try testing.expectEqual(@as(u64, 3), fixture.sink.observed_revisions[1]);
    try testing.expect(fixture.sink.observed_names[1]);
    try testing.expect(!fixture.sink.provider.publishedEventTurnQueued());
    try testing.expect(!hasUiaChromeEventMessage(fixture.page));
    try fixture.owner.expectNotForeground();
}

test "UIA chrome event page teardown cancels a stale queued flush" {
    const testing = std.testing;
    const initial_name = std.unicode.utf8ToUtf16LeStringLiteral("Initial page");
    const published_name = std.unicode.utf8ToUtf16LeStringLiteral(
        "Never delivered page",
    );
    const fixture = try ChromeEventTabFixture.init(
        testing.allocator,
        initial_name,
        101,
    );
    defer fixture.deinit();
    const published = try fixture.snapshot(2, 202, published_name);
    defer published.release();
    fixture.sink.expected_name = published_name;

    try testing.expectEqual(c.S_OK, fixture.publish(published));
    var stale_message = takeUiaChromeEventMessage(fixture.page) orelse
        return error.MissingChromeEventMessage;
    try testing.expect(fixture.sink.provider.publishedEventTurnQueued());
    try testing.expect(c.DestroyWindow(fixture.page) != 0);
    try testing.expect(fixture.tab.hwnd == null);
    try testing.expect(fixture.tab.uia_chrome_provider == null);

    _ = c.DispatchMessageW(&stale_message);
    try testing.expectEqual(@as(usize, 0), fixture.sink.structure_raises);
    try testing.expectEqual(@as(usize, 0), fixture.sink.observations);
    try fixture.owner.expectNotForeground();
}

test "UIA chrome event nested pump replaces busy turn before safe Tab free" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const CoreApp = @import("../../App.zig");
    const Fixtures = @import("UiaTestFixtures.zig");
    const initial_name = std.unicode.utf8ToUtf16LeStringLiteral("Initial page");
    const published_name = std.unicode.utf8ToUtf16LeStringLiteral(
        "Outer turn",
    );
    const closing_name = std.unicode.utf8ToUtf16LeStringLiteral(
        "Nested final turn",
    );

    var apartment = try Fixtures.ComApartment.init(.require_sta);
    defer apartment.deinit();
    var owner = try Fixtures.HiddenWindow.init();
    defer owner.deinit();
    var classes = try NativeProductionChromeClasses.init();
    defer classes.deinit();

    var core_app: CoreApp = undefined;
    core_app.alloc = alloc;
    var app: App = undefined;
    app.core_app = &core_app;
    var window: Window = .{
        .app = &app,
        .hwnd = owner.hwnd,
    };
    defer window.tabs.deinit(alloc);

    var sink: DestroyingChromeEventTestSink = .{ .alloc = alloc };
    defer if (sink.tab) |tab| {
        if (sink.page != null and c.IsWindow(sink.page) != 0)
            _ = c.DestroyWindow(sink.page);
        if (tab.uia_chrome_provider != null)
            tab.detachUiaChromeProvider();
        tab.initialized = false;
        tab.* = undefined;
        alloc.destroy(tab);
        sink.tab = null;
    };

    const tab = try alloc.create(Tab);
    sink.tab = tab;
    tab.* = .{
        .window = &window,
        .title_alloc = alloc,
        .uia_chrome_provider_id = Accessibility.allocateStableId(),
    };
    const page = try classes.createPage(owner.hwnd, tab);
    sink.page = page;
    tab.initialized = true;

    const initial = try createChromeEventTestSnapshot(
        alloc,
        page,
        owner.hwnd,
        tab.uia_chrome_provider_id,
        1,
        101,
        initial_name,
    );
    defer initial.release();
    const provider = try UiaChromeProvider.createWithEventSink(
        alloc,
        initial,
        .{
            .userdata = null,
            .focus_pane = chromeEventTestFocusPane,
            .move_divider = chromeEventTestMoveDivider,
        },
        sink.eventSink(),
    );
    tab.uia_chrome_provider = provider;
    tab.uia_chrome_revision = 1;
    sink.provider = provider;
    try testing.expectEqual(c.S_OK, tabTestComCall(
        provider.adviseEventsProvider(),
        "AdviseEventAdded",
        .{ @as(c.EVENTID, 20002), @as([*c]c.SAFEARRAY, null) },
    ));

    const simple = provider.simpleProvider();
    try testing.expectEqual(
        @as(c.ULONG, 2),
        tabTestComCall(simple, "AddRef", .{}),
    );
    var provider_hold = true;
    defer if (provider_hold) {
        _ = tabTestComCall(simple, "Release", .{});
    };

    const published = try createChromeEventTestSnapshot(
        alloc,
        page,
        owner.hwnd,
        tab.uia_chrome_provider_id,
        2,
        202,
        published_name,
    );
    defer published.release();
    const closing = try createChromeEventTestSnapshot(
        alloc,
        page,
        owner.hwnd,
        tab.uia_chrome_provider_id,
        3,
        303,
        closing_name,
    );
    defer closing.release();
    sink.reentrant_next = closing;
    const publish_hr = provider.publish(published);
    try testing.expectEqual(c.S_OK, publish_hr);
    tab.finishUiaChromePublication(publish_hr, 2, false);
    try testing.expect(provider.publishedEventTurnQueued());

    var message = takeUiaChromeEventMessage(page) orelse
        return error.MissingChromeEventMessage;
    _ = c.DispatchMessageW(&message);

    try testing.expectEqual(@as(usize, 1), sink.structure_raises);
    try testing.expectEqual(c.S_OK, sink.reentrant_publish_hr);
    try testing.expectEqual(@as(usize, 1), sink.nested_dispatches);
    try testing.expect(sink.nested_turn_consumed);
    try testing.expect(!sink.tab_freed);
    try testing.expect(sink.tab != null);
    try testing.expect(provider.publishedEventTurnQueued());
    var replacement = takeUiaChromeEventMessage(page) orelse
        return error.MissingReplacementChromeEventMessage;
    try testing.expect(!hasUiaChromeEventMessage(page));
    _ = c.DispatchMessageW(&replacement);

    try testing.expectEqual(@as(usize, 2), sink.structure_raises);
    try testing.expectEqual(@as(usize, 0), sink.unexpected_raises);
    try testing.expect(sink.destroy_succeeded);
    try testing.expect(sink.detached_before_free);
    try testing.expect(sink.tab_freed);
    try testing.expect(sink.tab == null);
    try testing.expect(c.IsWindow(page) == 0);
    try testing.expect(!hasUiaChromeEventMessage(page));
    try testing.expect(!provider.publishedEventTurnQueued());
    try testing.expect(provider.wmGetObject(0, c.UiaRootObjectId) == null);
    try testing.expectEqual(
        @as(c.ULONG, 0),
        tabTestComCall(simple, "Release", .{}),
    );
    provider_hold = false;
    try owner.expectNotForeground();
}

test "Win32 Tab UIA chrome native production lifecycle composes and detaches" {
    @setEvalBranchQuota(20_000);
    const testing = std.testing;
    const alloc = testing.allocator;
    const CoreApp = @import("../../App.zig");
    const Fixtures = @import("UiaTestFixtures.zig");

    var apartment = try Fixtures.ComApartment.init(.require_sta);
    defer apartment.deinit();
    var owner = try Fixtures.HiddenWindow.init();
    defer owner.deinit();
    var classes = try NativeProductionChromeClasses.init();
    defer classes.deinit();

    var controls: c.INITCOMMONCONTROLSEX = .{
        .dwSize = @sizeOf(c.INITCOMMONCONTROLSEX),
        .dwICC = c.ICC_TAB_CLASSES,
    };
    try testing.expect(c.InitCommonControlsEx(&controls) != 0);
    const tab_control = c.CreateWindowExW(
        c.WS_EX_NOACTIVATE,
        native.tab_control_class_name,
        null,
        c.WS_CHILD | c.WS_VISIBLE | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN |
            c.TCS_FOCUSNEVER,
        0,
        0,
        80,
        20,
        owner.hwnd,
        null,
        classes.instance,
        null,
    ) orelse return error.CreateTestTabControlFailed;
    defer _ = c.DestroyWindow(tab_control);
    const tab_title = std.unicode.utf8ToUtf16LeStringLiteral("Production tab");
    var native_item: c.TCITEMW = std.mem.zeroes(c.TCITEMW);
    native_item.mask = c.TCIF_TEXT;
    native_item.pszText = @constCast(tab_title);
    try testing.expect(c.SendMessageW(
        tab_control,
        c.TCM_INSERTITEMW,
        0,
        @bitCast(@intFromPtr(&native_item)),
    ) >= 0);

    var core_app: CoreApp = undefined;
    core_app.alloc = alloc;
    var app: App = undefined;
    app.core_app = &core_app;
    app.accessibility = .{};
    try app.accessibility.init();
    defer app.accessibility.deinit();
    var window: Window = .{
        .app = &app,
        .hwnd = owner.hwnd,
        .tab_control = tab_control,
    };
    defer window.tabs.deinit(alloc);
    var tab: Tab = .{
        .window = &window,
        .title_alloc = alloc,
        .uia_chrome_provider_id = Accessibility.allocateStableId(),
    };
    const page = try classes.createPage(owner.hwnd, &tab);
    var page_owned_by_tab = false;
    errdefer if (!page_owned_by_tab and c.IsWindow(page) != 0) {
        _ = c.DestroyWindow(page);
    };
    try testing.expectEqual(page, tab.hwnd);

    const first = try initNativeProductionTestSurface(
        alloc,
        &app,
        &window,
        "production alpha",
    );
    var first_creator_owned = true;
    errdefer if (first_creator_owned) first.unref(alloc);
    const first_host = try classes.createHost(page, first);
    try testing.expectEqual(first_host, first.host_hwnd);
    var first_renderer = try UiaChromeProvider.NativeTextWindow.init(
        alloc,
        first_host,
        401,
        "Production renderer alpha",
    );
    var first_renderer_live = true;
    errdefer if (first_renderer_live) first_renderer.deinit();
    first.hwnd = first_renderer.hwnd();

    const second = try initNativeProductionTestSurface(
        alloc,
        &app,
        &window,
        "production beta",
    );
    var second_creator_owned = true;
    errdefer if (second_creator_owned) second.unref(alloc);
    const second_host = try classes.createHost(page, second);
    try testing.expectEqual(second_host, second.host_hwnd);
    var second_renderer = try UiaChromeProvider.NativeTextWindow.init(
        alloc,
        second_host,
        402,
        "Production renderer beta",
    );
    var second_renderer_live = true;
    errdefer if (second_renderer_live) second_renderer.deinit();
    second.hwnd = second_renderer.hwnd();

    var first_tree = try Tree.init(alloc, first);
    defer first_tree.deinit();
    first.unref(alloc);
    first_creator_owned = false;
    var second_tree = try Tree.init(alloc, second);
    defer second_tree.deinit();
    second.unref(alloc);
    second_creator_owned = false;
    var combined = try first_tree.split(
        alloc,
        .root,
        .right,
        0.5,
        &second_tree,
    );
    defer combined.deinit();
    // The combined tree owns its own references. Retire the two source trees
    // before transferring it to the Tab so native teardown observes the same
    // sole-owner lifetime as the production split replacement path.
    first_tree.deinit();
    first_tree = .empty;
    second_tree.deinit();
    second_tree = .empty;
    tab.tree = combined;
    combined = .empty;
    tab.active_surface = first;
    tab.parent_visible = true;
    tab.initialized = true;
    page_owned_by_tab = true;
    var tab_live = true;
    var tab_registered = false;
    defer {
        if (tab_registered) _ = window.tabs.remove(&tab);
        if (tab_live) tab.deinit();
    }
    _ = try window.tabs.insert(alloc, 0, &tab, true);
    tab_registered = true;

    // Native child enumeration requires visible styles all the way to the
    // owner. The nonactivating tool window is proven to intersect no monitor
    // before it is shown at the fixture's offscreen coordinates.
    try testing.expect(c.MonitorFromWindow(
        owner.hwnd,
        c.MONITOR_DEFAULTTONULL,
    ) == null);
    _ = c.ShowWindow(owner.hwnd, c.SW_SHOWNA);
    defer _ = c.ShowWindow(owner.hwnd, c.SW_HIDE);
    try owner.expectNotForeground();

    tab.layout();
    try testing.expect(tab.split_layout != null);
    try testing.expectEqual(@as(usize, 2), tab.split_layout.?.leaves.len);
    try testing.expectEqual(@as(usize, 1), tab.split_layout.?.dividers.len);
    try tab.initUiaChromeProviderWithAllocator(alloc);
    window.tabPageProviderDidRecover(&tab);
    try testing.expect(window.tab_relations_current);

    // Complete capture and publication failures retain the current provider
    // value and coalesce onto exactly one later UI turn. The posted retry uses
    // the ordinary allocator, publishes the next revision, and leaves no
    // pending work behind.
    const revision_before_retry = tab.uia_chrome_revision;
    const provider_before_retry = tab.uia_chrome_provider;
    var failing = testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    tab.refreshUiaChromeSnapshotWithAllocator(
        failing.allocator(),
        true,
    );
    try testing.expect(tab.uia_chrome_retry_posted);
    try testing.expectEqual(revision_before_retry, tab.uia_chrome_revision);
    try testing.expectEqual(provider_before_retry, tab.uia_chrome_provider);
    tab.finishUiaChromePublication(
        c.E_FAIL,
        revision_before_retry + 1,
        true,
    );
    try testing.expect(tab.uia_chrome_retry_posted);
    try testing.expectEqual(
        @as(usize, 1),
        dispatchUiaChromeRetryMessages(page),
    );
    try testing.expect(!tab.uia_chrome_retry_posted);
    try testing.expectEqual(
        revision_before_retry + 1,
        tab.uia_chrome_revision,
    );
    try testing.expectEqual(provider_before_retry, tab.uia_chrome_provider);

    // If the one queued retry also fails, it must not repost itself or advance
    // the revision. A later ordinary commit remains free to try again.
    const revision_before_failed_retry = tab.uia_chrome_revision;
    tab.scheduleUiaChromeRefreshRetry();
    try testing.expect(tab.uia_chrome_retry_posted);
    var retry_failing = testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    const working_alloc = core_app.alloc;
    core_app.alloc = retry_failing.allocator();
    const failed_retry_messages = dispatchUiaChromeRetryMessages(page);
    core_app.alloc = working_alloc;
    try testing.expectEqual(@as(usize, 1), failed_retry_messages);
    try testing.expect(!tab.uia_chrome_retry_posted);
    try testing.expectEqual(
        @as(usize, 0),
        dispatchUiaChromeRetryMessages(page),
    );
    try testing.expectEqual(
        revision_before_failed_retry,
        tab.uia_chrome_revision,
    );
    tab.refreshUiaChromeSnapshot();
    try testing.expectEqual(
        revision_before_failed_retry + 1,
        tab.uia_chrome_revision,
    );
    try testing.expectEqual(provider_before_retry, tab.uia_chrome_provider);

    const provider = tab.uia_chrome_provider.?;
    const simple = provider.simpleProvider();
    try testing.expectEqual(
        @as(c.ULONG, 3),
        tabTestComCall(simple, "AddRef", .{}),
    );
    var provider_hold = true;
    defer if (provider_hold) {
        _ = tabTestComCall(simple, "Release", .{});
    };

    // Prove the real native TabItem relation resolves to this production page.
    {
        var automation_client = try Fixtures.AutomationClient.init();
        defer automation_client.deinit();
        const automation = automation_client.interface;
        var tab_element: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, tabTestComCall(
            automation,
            "ElementFromHandle",
            .{ tab_control, &tab_element },
        ));
        try testing.expect(tab_element != null);
        defer _ = tabTestComCall(tab_element.?, "Release", .{});
        var page_element: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, tabTestComCall(
            automation,
            "ElementFromHandle",
            .{ page, &page_element },
        ));
        try testing.expect(page_element != null);
        defer _ = tabTestComCall(page_element.?, "Release", .{});
        var walker: ?*c.IUIAutomationTreeWalker = null;
        try testing.expectEqual(c.S_OK, tabTestComCall(
            automation,
            "get_ControlViewWalker",
            .{&walker},
        ));
        try testing.expect(walker != null);
        defer _ = tabTestComCall(walker.?, "Release", .{});
        var tab_item: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, tabTestComCall(
            walker.?,
            "GetFirstChildElement",
            .{ tab_element.?, &tab_item },
        ));
        try testing.expect(tab_item != null);
        defer _ = tabTestComCall(tab_item.?, "Release", .{});
        var relation: ?*c.IUIAutomationElementArray = null;
        try testing.expectEqual(c.S_OK, tabTestComCall(
            tab_item.?,
            "get_CurrentControllerFor",
            .{&relation},
        ));
        try testing.expect(relation != null);
        defer _ = tabTestComCall(relation.?, "Release", .{});
        var relation_count: c.INT = 0;
        try testing.expectEqual(c.S_OK, tabTestComCall(
            relation.?,
            "get_Length",
            .{&relation_count},
        ));
        try testing.expectEqual(@as(c.INT, 1), relation_count);
        var related_page: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, tabTestComCall(
            relation.?,
            "GetElement",
            .{ 0, &related_page },
        ));
        try testing.expect(related_page != null);
        defer _ = tabTestComCall(related_page.?, "Release", .{});
        var equal: c.BOOL = c.FALSE;
        try testing.expectEqual(c.S_OK, tabTestComCall(
            automation,
            "CompareElements",
            .{ related_page.?, page_element.?, &equal },
        ));
        try testing.expectEqual(c.TRUE, equal);
    }

    // This walk rejects unknown or duplicate Text nodes and requires Text and
    // Text2 on both production renderer HWNDs in both Raw and Control views.
    try UiaChromeProvider.expectNativePageTextProviders(
        page,
        &.{ first_renderer.hwnd(), second_renderer.hwnd() },
    );

    // The public Tab and Window action seams must both consume the full scalar
    // key while a real production provider is attached.
    const divider = tab.split_layout.?.dividers[0];
    const identity = tab.uia_chrome_split_identities[divider.handle.idx()];
    var wrong_divider_id: UiaChromeProvider.DividerActionKey = .{
        .generation = tab.structure_generation,
        .divider_id = identity.divider_id + 1,
        .handle_index = @intCast(divider.handle.idx()),
        .structural_orientation = switch (divider.layout) {
            .horizontal => .horizontal,
            .vertical => .vertical,
        },
    };
    try testing.expectError(
        error.ElementUnavailable,
        tab.moveAccessibleDivider(wrong_divider_id, 0, 0),
    );
    try testing.expectEqual(
        uia_e_element_not_available,
        window.uiaMoveDivider(&tab, wrong_divider_id, 0, 0),
    );
    wrong_divider_id.divider_id = identity.divider_id;
    try testing.expect(tab.resolveAccessibleDivider(wrong_divider_id) != null);

    // Destroying a live host sends the actual production WM_NCDESTROY path.
    // It must clear ControllerFor before detaching the page provider and retain
    // only this test's explicit COM reference.
    try testing.expect(c.DestroyWindow(second_host) != 0);
    try testing.expect(second.host_hwnd == null);
    try testing.expect(tab.uia_chrome_provider == null);
    try testing.expect(tab.uia_chrome_recovery_pending);
    try testing.expect(!window.tab_relations_current);
    try testing.expect(provider.wmGetObject(0, c.UiaRootObjectId) == null);

    second_renderer.deinit();
    second_renderer_live = false;
    second.hwnd = null;

    // Restoring a complete host/renderer hierarchy lets the next committed
    // layout recover the page provider and native relation without changing
    // stable page or pane identities.
    const restored_second_host = try classes.createHost(page, second);
    try testing.expectEqual(restored_second_host, second.host_hwnd);
    var restored_second_renderer = try UiaChromeProvider.NativeTextWindow.init(
        alloc,
        restored_second_host,
        403,
        "Production renderer beta restored",
    );
    var restored_second_renderer_live = true;
    defer if (restored_second_renderer_live) restored_second_renderer.deinit();
    second.hwnd = restored_second_renderer.hwnd();
    tab.layout();
    try testing.expect(tab.uia_chrome_provider != null);
    try testing.expect(!tab.uia_chrome_recovery_pending);
    try testing.expect(window.tab_relations_current);
    const recovered_provider = tab.uia_chrome_provider.?;
    try testing.expect(recovered_provider != provider);
    const recovered_simple = recovered_provider.simpleProvider();
    try testing.expectEqual(
        @as(c.ULONG, 3),
        tabTestComCall(recovered_simple, "AddRef", .{}),
    );
    var recovered_provider_hold = true;
    defer if (recovered_provider_hold) {
        _ = tabTestComCall(recovered_simple, "Release", .{});
    };
    try UiaChromeProvider.expectNativePageTextProviders(
        page,
        &.{ first_renderer.hwnd(), restored_second_renderer.hwnd() },
    );
    try testing.expectEqual(
        @as(c.ULONG, 0),
        tabTestComCall(simple, "Release", .{}),
    );
    provider_hold = false;

    first_renderer.deinit();
    first_renderer_live = false;
    first.hwnd = null;
    restored_second_renderer.deinit();
    restored_second_renderer_live = false;
    second.hwnd = null;

    // Isolate the page's own defensive WM_NCDESTROY path from the separately
    // proven host callback by keeping both real hosts alive under the fixture
    // owner. Actual page destruction must clear ControllerFor before releasing
    // the attached recovered provider.
    tab.scheduleUiaChromeRefreshRetry();
    try testing.expect(tab.uia_chrome_retry_posted);
    var teardown_retry_message: c.MSG = undefined;
    try testing.expect(c.PeekMessageW(
        &teardown_retry_message,
        page,
        uia_chrome_retry_message,
        uia_chrome_retry_message,
        c.PM_REMOVE,
    ) != 0);
    try testing.expectEqual(page, teardown_retry_message.hwnd);
    var duplicate_retry_message: c.MSG = undefined;
    try testing.expect(c.PeekMessageW(
        &duplicate_retry_message,
        page,
        uia_chrome_retry_message,
        uia_chrome_retry_message,
        c.PM_NOREMOVE,
    ) == 0);
    try testing.expectEqual(page, c.SetParent(first_host, owner.hwnd));
    try testing.expectEqual(
        page,
        c.SetParent(restored_second_host, owner.hwnd),
    );
    try testing.expectEqual(owner.hwnd, c.GetParent(first_host));
    try testing.expectEqual(owner.hwnd, c.GetParent(restored_second_host));
    try testing.expect(c.DestroyWindow(page) != 0);
    _ = c.DispatchMessageW(&teardown_retry_message);
    try testing.expect(tab.hwnd == null);
    try testing.expect(tab.uia_chrome_provider == null);
    try testing.expect(!tab.uia_chrome_recovery_pending);
    try testing.expect(!tab.uia_chrome_retry_posted);
    try testing.expect(!window.tab_relations_current);
    try testing.expect(recovered_provider.wmGetObject(0, c.UiaRootObjectId) == null);
    try testing.expectEqual(
        @as(c.ULONG, 0),
        tabTestComCall(recovered_simple, "Release", .{}),
    );
    recovered_provider_hold = false;

    // Match the ordinary Window teardown order after the defensive page loss.
    // Removing model membership first must destroy both remaining production
    // hosts and release both Surfaces exactly once; repeated deinit is inert.
    _ = window.tabs.remove(&tab);
    tab_registered = false;
    tab.deinit();
    tab_live = false;
    tab.deinit();
    try testing.expect(!tab.initialized);
    try testing.expect(tab.hwnd == null);
    try testing.expect(tab.uia_chrome_provider == null);
    try testing.expect(!tab.uia_chrome_recovery_pending);
    try testing.expect(!tab.uia_chrome_retry_posted);
    try testing.expect(c.IsWindow(first_host) == 0);
    try testing.expect(c.IsWindow(restored_second_host) == 0);

    try owner.expectNotForeground();
}

test "Win32 Tab UIA removal publication fails closed before final host release" {
    const testing = std.testing;

    try testing.expect(!uiaChromeRemovalMustDetach(false, true, 10, 10));
    try testing.expect(uiaChromeRemovalMustDetach(true, true, 10, 10));
    try testing.expect(!uiaChromeRemovalMustDetach(true, true, 10, 11));
    try testing.expect(!uiaChromeRemovalMustDetach(true, false, 10, 10));
}

test "Win32 Tab structure generation advances only for handle membership changes" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var nested = try initReferenceNestedTree(alloc);
    var tab: Tab = .{
        .window = undefined,
        .title_alloc = alloc,
        .tree = nested.tree,
        .active_surface = nested.first,
        .structure_generation = 41,
        .initialized = false,
    };
    nested.tree = .empty;
    defer tab.tree.deinit();

    try testing.expect(tab.toggleZoom());
    try testing.expect(tab.tree.zoomed != null);
    try testing.expectEqual(@as(u64, 42), tab.structure_generation);
    tab.setZoomMembership(tab.tree.zoomed);
    try testing.expectEqual(@as(u64, 42), tab.structure_generation);

    try testing.expect(tab.toggleZoom());
    try testing.expectEqual(@as(?Tree.Node.Handle, null), tab.tree.zoomed);
    try testing.expectEqual(@as(u64, 43), tab.structure_generation);

    tab.tree.resizeInPlace(.root, 0.25);
    try testing.expectEqual(@as(u64, 43), tab.structure_generation);

    var equalized = try tab.tree.equalize(alloc);
    defer equalized.deinit();
    try testing.expect(treeTopologyEql(&tab.tree, &equalized));
    tab.replaceTree(&equalized, .geometry);
    try testing.expectEqual(@as(u64, 43), tab.structure_generation);
    try testing.expect(equalized.isEmpty());

    const active_handle = tab.handleForSurface(tab.active_surface).?;
    var resized = try tab.tree.resize(
        alloc,
        active_handle,
        .horizontal,
        0.1,
    );
    defer resized.deinit();
    try testing.expect(treeTopologyEql(&tab.tree, &resized));
    tab.replaceTree(&resized, .geometry);
    try testing.expectEqual(@as(u64, 43), tab.structure_generation);
    try testing.expect(resized.isEmpty());

    const removed_handle = removed: {
        var it = tab.tree.iterator();
        while (it.next()) |entry| {
            if (entry.view != tab.active_surface) break :removed entry.handle;
        }
        unreachable;
    };
    var topology_change = try tab.tree.remove(alloc, removed_handle);
    defer topology_change.deinit();
    try testing.expect(!treeTopologyEql(&tab.tree, &topology_change));
    tab.replaceTree(&topology_change, .topology);
    try testing.expectEqual(@as(u64, 44), tab.structure_generation);
    try testing.expect(topology_change.isEmpty());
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
