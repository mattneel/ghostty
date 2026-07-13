//! Native Win32 top-level window and tab container.

const Window = @This();

const std = @import("std");
const apprt = @import("../../apprt.zig");
const CoreSurface = @import("../../Surface.zig");
const App = @import("App.zig");
const Surface = @import("Surface.zig");
const Tab = @import("Tab.zig");
const tab_model = @import("TabModel.zig");
const control_font = @import("ControlFont.zig");
const FocusModel = @import("FocusModel.zig");
const FocusRestore = @import("FocusRestore.zig");
const Accessibility = @import("Accessibility.zig");
const UiaChromeProvider = @import("UiaChromeProvider.zig");
const CommandPalette = @import("CommandPalette.zig");
const CommandPaletteModel = @import("CommandPaletteModel.zig");
const TitleEditor = @import("TitleEditor.zig");
const TabOverview = @import("TabOverview.zig");
const TabOverviewModel = @import("TabOverviewModel.zig");
const KeyLabel = @import("KeyLabel.zig");
const c = @import("../../os/windows/c.zig").c;
const native = @import("native.zig");

const log = std.log.scoped(.win32);
const tabs_subclass_id: c.UINT_PTR = 1;
// commctrl.h defines this as TCN_FIRST - 1, but Zig's translated header
// evaluates TCN_FIRST as unsigned and rejects the intentional underflow.
const tcn_selchange: c.UINT = @bitCast(@as(c.INT, -551));
const uia_e_element_not_available: c.HRESULT = @bitCast(
    @as(u32, c.UIA_E_ELEMENTNOTAVAILABLE),
);

const Tabs = tab_model.Model(*Tab);
const AccessibilityEvent = enum { none, name, reorder, selection, pane, state };
const NativeTabAccessibilitySignal = enum { selection, state };

fn nativeTabAccessibilitySignal(
    event: AccessibilityEvent,
) ?NativeTabAccessibilitySignal {
    return switch (event) {
        .selection => .selection,
        .state => .state,
        .none, .name, .reorder, .pane => null,
    };
}
const NamedControl = struct {
    hwnd: c.HWND,
    name: []const u8,
    description: ?[]const u8 = null,
};

app: *App,
hwnd: c.HWND = null,
tab_control: c.HWND = null,
tab_font: control_font.Message = .{},
command_palette: CommandPalette = .{},
title_editor: TitleEditor = .{},
tab_overview: TabOverview = .{},
tabs: Tabs = .{},
focus_model: FocusModel = .{},
closing: bool = false,
tab_bar_visible: bool = false,
drag_tab: ?*Tab = null,
/// ControllerFor is rebuilt only after native child order or provider
/// ownership changes, never for ordinary pane/name/geometry refreshes.
tab_relations_current: bool = false,
/// Nestable native/MSAA/UIA composition transaction. Chrome snapshots may be
/// published inside this boundary, but their externally reentrant event turns
/// cannot run until the outermost transaction has committed every layer.
uia_chrome_event_deferral_depth: usize = 0,
fullscreen: bool = false,
windowed_style: c.DWORD = 0,
windowed_ex_style: c.DWORD = 0,
windowed_placement: c.WINDOWPLACEMENT = std.mem.zeroes(c.WINDOWPLACEMENT),

pub fn init(self: *Window, app: *App) !void {
    self.* = .{ .app = app };

    const style: c.DWORD = c.WS_OVERLAPPEDWINDOW | c.WS_CLIPCHILDREN;
    const ex_style: c.DWORD = c.WS_EX_APPWINDOW;
    var rect: c.RECT = .{ .left = 0, .top = 0, .right = 960, .bottom = 640 };
    if (c.AdjustWindowRectExForDpi(
        &rect,
        style,
        0,
        ex_style,
        c.GetDpiForSystem(),
    ) == 0) return error.AdjustWindowRectFailed;

    const hwnd = c.CreateWindowExW(
        ex_style,
        native.window_class_name,
        native.default_window_title,
        style,
        app.config.@"window-position-x" orelse c.CW_USEDEFAULT,
        app.config.@"window-position-y" orelse c.CW_USEDEFAULT,
        rect.right - rect.left,
        rect.bottom - rect.top,
        null,
        null,
        app.instance,
        self,
    ) orelse return error.CreateWindowFailed;
    self.hwnd = hwnd;
    errdefer {
        _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
        _ = c.DestroyWindow(hwnd);
        self.hwnd = null;
    }

    const tab_control = c.CreateWindowExW(
        0,
        native.tab_control_class_name,
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN |
            c.TCS_FOCUSNEVER,
        0,
        0,
        0,
        0,
        hwnd,
        null,
        app.instance,
        null,
    ) orelse return error.CreateTabControlFailed;
    self.tab_control = tab_control;
    errdefer {
        _ = c.DestroyWindow(tab_control);
        self.tab_control = null;
    }

    self.updateTabFont(c.GetDpiForWindow(hwnd)) catch |err| {
        log.warn("unable to create DPI-aware tab font error={}", .{err});
    };
    errdefer self.destroyTabFont();

    if (c.SetWindowSubclass(
        tab_control,
        tabControlProc,
        tabs_subclass_id,
        @intFromPtr(self),
    ) == 0) return error.SetWindowSubclassFailed;

    self.command_palette.init(
        app.core_app.alloc,
        app.instance,
        hwnd,
        native.command_palette_class_name,
        .{
            .userdata = self,
            .accessibility = &app.accessibility,
            .populate = populateCommandPalette,
            .activate = activateCommandPalette,
            .restore_focus = restorePopupFocus,
        },
    );
    self.title_editor.init(
        app.core_app.alloc,
        app.instance,
        hwnd,
        native.title_editor_class_name,
        .{
            .userdata = self,
            .accessibility = &app.accessibility,
            .commit = commitTitleEdit,
            .restore_focus = restorePopupFocus,
        },
    );
    self.tab_overview.init(
        app.core_app.alloc,
        app.instance,
        hwnd,
        native.tab_overview_class_name,
        .{
            .userdata = self,
            .accessibility = &app.accessibility,
            .populate = populateTabOverview,
            .activate = activateTabOverview,
            .new_tab = newTabFromOverview,
            .close_tab = closeTabFromOverview,
            .restore_focus = restorePopupFocus,
        },
    );
    self.refreshAccessibility(.none);
}

pub fn deinit(self: *Window) void {
    if (self.closing) return;
    self.closing = true;

    self.applyFocusTransition(self.focus_model.reconcile(false, null));

    self.drag_tab = null;
    self.tab_overview.deinit();
    self.title_editor.deinit();
    self.command_palette.deinit();
    self.clearTabItemAnnotations();
    for (self.tabs.slice()) |tab| tab.detachUiaChromeProvider();
    self.app.accessibility.clear(self.tab_control);
    self.app.accessibility.clear(self.hwnd);
    if (self.tab_control != null and c.IsWindow(self.tab_control) != 0) {
        _ = c.RemoveWindowSubclass(
            self.tab_control,
            tabControlProc,
            tabs_subclass_id,
        );
    }

    while (self.tabs.count() > 0) {
        const tab = self.tabs.slice()[self.tabs.count() - 1];
        _ = self.tabs.remove(tab);
        tab.deinit();
        self.app.core_app.alloc.destroy(tab);
    }
    self.tabs.deinit(self.app.core_app.alloc);

    if (self.tab_control != null and c.IsWindow(self.tab_control) != 0) {
        _ = c.DestroyWindow(self.tab_control);
    }
    self.tab_control = null;
    self.destroyTabFont();

    if (self.hwnd != null and c.IsWindow(self.hwnd) != 0) {
        _ = c.SetWindowLongPtrW(self.hwnd, c.GWLP_USERDATA, 0);
        if (c.DestroyWindow(self.hwnd) == 0) {
            log.warn("DestroyWindow failed error={d}", .{c.GetLastError()});
        }
    }
    self.hwnd = null;
}

pub fn newTab(
    self: *Window,
    parent: ?*CoreSurface,
    context: apprt.surface.NewSurfaceContext,
) !*Surface {
    const alloc = self.app.core_app.alloc;
    const previous = self.tabs.active();
    const tab = try alloc.create(Tab);
    errdefer alloc.destroy(tab);
    try tab.init(self, parent, context);
    errdefer tab.deinit();

    const insertion = switch (self.app.config.@"window-new-tab-position") {
        .current => current: {
            if (parent) |source| {
                if (self.findTab(source.rt_surface)) |source_tab| {
                    break :current self.tabs.indexOf(source_tab).? + 1;
                }
            }
            break :current if (self.tabs.activeIndex()) |index|
                index + 1
            else
                self.tabs.count();
        },
        .end => self.tabs.count(),
    };
    // Inserting shifts the one-based child IDs owned by the native proxy, so
    // remove every annotation before changing the common control.
    self.clearTabItemAnnotations();
    self.insertControlItem(insertion, tab) catch |err| {
        // The old native/model order is still intact. Restore its annotations
        // before propagating the insertion failure.
        self.refreshAccessibility(.none);
        return err;
    };
    errdefer {
        if (c.SendMessageW(
            self.tab_control,
            c.TCM_DELETEITEM,
            insertion,
            0,
        ) == 0) {
            log.warn("unable to roll back native tab insertion index={d}", .{
                insertion,
            });
            self.rebuildControlItems();
        } else {
            self.refreshAccessibility(.none);
        }
    }

    _ = try self.tabs.insert(alloc, insertion, tab, true);
    errdefer _ = self.tabs.remove(tab);

    self.refreshTabBarVisibility();
    self.activateChange(previous, tab, true);
    self.refreshAccessibility(.reorder);
    return tab.activeSurface();
}

pub fn finishInitialWindow(self: *Window) void {
    if (self.app.config.fullscreen != .false) self.setFullscreen(true);
}

pub fn activeSurface(self: *const Window) ?*Surface {
    const tab = self.tabs.active() orelse return null;
    return tab.activeSurface();
}

pub fn findTab(self: *const Window, surface: *const Surface) ?*Tab {
    for (self.tabs.slice()) |tab| {
        if (tab.contains(surface)) return tab;
    }
    return null;
}

pub fn surfaceByAddress(self: *const Window, address: usize) ?*Surface {
    for (self.tabs.slice()) |tab| {
        if (tab.surfaceByAddress(address)) |surface| return surface;
    }
    return null;
}

pub fn isRendererHwnd(self: *const Window, hwnd: c.HWND) bool {
    return self.rendererSurface(hwnd) != null;
}

pub fn rendererSurface(self: *const Window, hwnd: c.HWND) ?*Surface {
    if (hwnd == null) return null;
    for (self.tabs.slice()) |tab| {
        var it = tab.tree.iterator();
        while (it.next()) |entry| {
            if (entry.view.hwnd == hwnd) return entry.view;
        }
    }
    return null;
}

fn surfaceForHwnd(self: *const Window, hwnd: c.HWND) ?*Surface {
    if (hwnd == null or c.IsWindow(hwnd) == 0) return null;
    for (self.tabs.slice()) |tab| {
        var it = tab.tree.iterator();
        while (it.next()) |entry| {
            if (entry.view.containsHwnd(hwnd)) return entry.view;
        }
    }
    return null;
}

fn focusOwnerEligible(self: *const Window) bool {
    if (self.hwnd == null or c.IsWindow(self.hwnd) == 0) return false;
    return (FocusModel.OwnerState{
        .visible = c.IsWindowVisible(self.hwnd) != 0,
        .minimized = c.IsIconic(self.hwnd) != 0,
        .foreground = c.GetForegroundWindow() == self.hwnd,
        .closing = self.closing,
    }).eligible();
}

pub fn canFocusSurface(self: *const Window, surface: *const Surface) bool {
    if (!self.focusOwnerEligible()) return false;
    const tab = self.findTab(surface) orelse return false;
    return self.tabs.active() == tab and
        tab.activeSurface() == surface and
        tab.isSurfaceStructurallyVisible(surface);
}

pub const UiaChromeEventDeferral = struct {
    window: *Window,
    active: bool = true,

    pub fn deinit(self: *UiaChromeEventDeferral) void {
        if (!self.active) return;
        self.active = false;
        self.window.endUiaChromeEventDeferral();
    }
};

/// Hold exact chrome events behind a complete accessibility composition turn.
/// The explicit guard keeps future sibling composition sites on the same
/// nestable transaction boundary instead of duplicating depth bookkeeping.
pub fn deferUiaChromeEventDelivery(self: *Window) UiaChromeEventDeferral {
    self.uia_chrome_event_deferral_depth = std.math.add(
        usize,
        self.uia_chrome_event_deferral_depth,
        1,
    ) catch @panic("Win32 UIA chrome event deferral depth exhausted");
    return .{ .window = self };
}

pub fn uiaChromeEventDeliveryDeferred(self: *const Window) bool {
    return self.uia_chrome_event_deferral_depth > 0;
}

fn endUiaChromeEventDeferral(self: *Window) void {
    std.debug.assert(self.uia_chrome_event_deferral_depth > 0);
    self.uia_chrome_event_deferral_depth -= 1;
    if (self.uia_chrome_event_deferral_depth != 0) return;
    for (self.tabs.slice()) |tab| tab.scheduleUiaChromeEventTurn();
}

fn invalidateAccessibilityGeometry(self: *Window) void {
    var event_deferral = self.deferUiaChromeEventDelivery();
    defer event_deferral.deinit();
    for (self.tabs.slice()) |tab| {
        tab.refreshUiaChromeSnapshot();
        var it = tab.tree.iterator();
        while (it.next()) |entry| entry.view.accessibilityGeometryChanged();
    }
}

fn refreshUiaTextNames(self: *Window) void {
    const alloc = self.app.core_app.alloc;
    for (self.tabs.slice()) |tab| {
        var it = tab.tree.iterator();
        while (it.next()) |entry| {
            const surface = entry.view;
            const name = Accessibility.terminalName(
                alloc,
                tab.effectiveTitleForSurface(surface),
            ) catch |err| {
                log.warn("unable to allocate UIA terminal name error={}", .{err});
                continue;
            };
            defer alloc.free(name);
            surface.setAccessibilityName(name) catch |err|
                log.warn("unable to update UIA terminal name error={}", .{err});
        }
    }
}

fn refreshAccessibility(self: *Window, event: AccessibilityEvent) void {
    if (self.hwnd == null or c.IsWindow(self.hwnd) == 0) return;
    var event_deferral = self.deferUiaChromeEventDelivery();
    defer event_deferral.deinit();
    switch (event) {
        .none, .name, .reorder => self.refreshUiaTextNames(),
        .selection, .pane, .state => {},
    }
    for (self.tabs.slice()) |tab| tab.refreshUiaChromeSnapshot();
    if (!self.app.accessibility.available()) return;
    const alloc = self.app.core_app.alloc;
    self.app.accessibility.setDescription(
        alloc,
        self.hwnd,
        "Ghostty terminal window",
    ) catch |err| log.warn("unable to annotate terminal window error={}", .{err});
    self.app.accessibility.setName(
        alloc,
        self.tab_control,
        "Terminal tabs",
    ) catch |err| log.warn("unable to name terminal tabs error={}", .{err});
    self.app.accessibility.setDescription(
        alloc,
        self.tab_control,
        "Selects the active terminal tab",
    ) catch |err| log.warn("unable to describe terminal tabs error={}", .{err});

    const native_tab_count = self.nativeTabCount();
    for (self.tabs.slice(), 0..) |tab, tab_index| {
        const tab_selected = self.tabs.active() == tab;
        if (tab_index < native_tab_count) annotate_tab: {
            const tab_target = Accessibility.Target.tabItem(
                self.tab_control,
                tab_index,
            ) catch |err| {
                log.warn("unable to target native tab item error={}", .{err});
                break :annotate_tab;
            };
            const tab_name = Accessibility.tabName(
                alloc,
                tab_index,
                self.tabs.count(),
                tab.effectiveTitle(),
            ) catch |err| {
                log.warn("unable to allocate accessible tab name error={}", .{err});
                break :annotate_tab;
            };
            defer alloc.free(tab_name);
            self.app.accessibility.setNameTarget(alloc, tab_target, tab_name) catch |err|
                log.warn("unable to name terminal tab error={}", .{err});
            // The system TabItem proxy derives SelectionItem.IsSelected from
            // TCM_GETCURSEL. A static state annotation would freeze that value.
        }

        const visual_numbers = alloc.alloc(u32, tab.tree.nodes.len) catch |err| {
            log.warn("unable to allocate accessible pane ordering error={}", .{err});
            continue;
        };
        defer alloc.free(visual_numbers);
        const pane_count = tab.paneVisualNumbers(visual_numbers) catch |err| {
            log.warn("unable to derive accessible pane ordering error={}", .{err});
            continue;
        };
        var it = tab.tree.iterator();
        while (it.next()) |entry| {
            const surface = entry.view;
            const visual_number = visual_numbers[entry.handle.idx()];
            if (visual_number == 0) {
                log.warn("missing visual number for accessible pane", .{});
                continue;
            }
            const title = tab.effectiveTitleForSurface(surface);
            const pane_name = Accessibility.paneName(
                alloc,
                @intCast(visual_number - 1),
                @intCast(pane_count),
                title,
            ) catch |err| {
                log.warn("unable to allocate accessible pane name error={}", .{err});
                continue;
            };
            defer alloc.free(pane_name);
            const terminal_name = Accessibility.terminalName(alloc, title) catch |err| {
                log.warn("unable to allocate accessible terminal name error={}", .{err});
                continue;
            };
            defer alloc.free(terminal_name);

            self.app.accessibility.setName(alloc, surface.host_hwnd, pane_name) catch |err|
                log.warn("unable to name terminal pane error={}", .{err});
            self.app.accessibility.setDescription(
                alloc,
                surface.host_hwnd,
                "Contains one terminal renderer and its native controls",
            ) catch |err| log.warn("unable to describe terminal pane error={}", .{err});
            self.app.accessibility.setRole(
                surface.host_hwnd,
                c.ROLE_SYSTEM_GROUPING,
            ) catch |err| log.warn("unable to set terminal pane role error={}", .{err});

            const renderer_live = surface.hwnd != null and
                c.IsWindow(surface.hwnd) != 0;
            if (renderer_live) {
                self.app.accessibility.setName(alloc, surface.hwnd, terminal_name) catch |err|
                    log.warn("unable to name terminal content error={}", .{err});
                self.app.accessibility.setDescription(
                    alloc,
                    surface.hwnd,
                    "Terminal text content",
                ) catch |err| log.warn("unable to describe terminal content error={}", .{err});
                self.app.accessibility.setRole(surface.hwnd, c.ROLE_SYSTEM_DOCUMENT) catch |err|
                    log.warn("unable to set terminal content role error={}", .{err});
            }

            const structurally_visible = tab_selected and
                tab.isSurfaceStructurallyVisible(surface);
            const selected = tab.activeSurface() == surface;
            const focused = self.focus_model.focused() == @intFromPtr(surface);
            const pane_state = Accessibility.paneState(
                selected,
                focused,
                structurally_visible,
            );
            self.app.accessibility.setState(surface.host_hwnd, pane_state) catch |err|
                log.warn("unable to set terminal pane state error={}", .{err});
            if (renderer_live) {
                self.app.accessibility.setState(surface.hwnd, pane_state) catch |err|
                    log.warn("unable to set terminal content state error={}", .{err});
            }

            if (surface.overlay_hwnd != null and c.IsWindow(surface.overlay_hwnd) != 0) {
                self.app.accessibility.setRole(
                    surface.overlay_hwnd,
                    c.ROLE_SYSTEM_CLIENT,
                ) catch |err| log.warn("unable to set decorative overlay role error={}", .{err});
                self.app.accessibility.setState(
                    surface.overlay_hwnd,
                    Accessibility.decorativeState(),
                ) catch |err| log.warn("unable to hide decorative overlay from accessibility error={}", .{err});
            }
            self.annotateSurfaceControls(surface);
        }
    }

    self.refreshTabItemRelations();

    if (nativeTabAccessibilitySignal(event)) |signal| {
        switch (signal) {
            .selection => if (self.tabs.activeIndex()) |tab_index| {
                if (tab_index < native_tab_count) {
                    if (Accessibility.Target.tabItem(self.tab_control, tab_index)) |target|
                        Accessibility.notifySelectionTarget(target)
                    else |err|
                        log.warn("unable to target native tab item error={}", .{err});
                }
            },
            .state => {
                for (0..@min(self.tabs.count(), native_tab_count)) |tab_index| {
                    if (Accessibility.Target.tabItem(self.tab_control, tab_index)) |target|
                        Accessibility.notifyStateChangedTarget(target)
                    else |err| {
                        log.warn("unable to target native tab item error={}", .{err});
                        break;
                    }
                }
            },
        }
    }

    switch (event) {
        .none => {},
        .name => {
            for (self.tabs.slice(), 0..) |tab, tab_index| {
                if (tab_index < native_tab_count) {
                    if (Accessibility.Target.tabItem(self.tab_control, tab_index)) |target|
                        Accessibility.notifyNameChangedTarget(target)
                    else |err|
                        log.warn("unable to target native tab item error={}", .{err});
                }
                var it = tab.tree.iterator();
                while (it.next()) |entry| {
                    // HwndOverride maps the host HWND to the page fragment's
                    // Pane. Its exact UIA Name event is published from the
                    // immutable chrome diff; forwarding the legacy host event
                    // would make UIAutomationCore report the same sender twice.
                    Accessibility.notifyNameChanged(entry.view.hwnd);
                }
            }
        },
        .reorder => Accessibility.notifyReorder(self.tab_control),
        .selection => {},
        .pane, .state => {
            for (self.tabs.slice()) |tab| {
                var it = tab.tree.iterator();
                while (it.next()) |entry| {
                    // The overridden host is represented by the custom Pane
                    // and receives exact Offscreen/HasKeyboardFocus changes
                    // from its page provider. The renderer HWND remains a
                    // native child and keeps its own legacy state signal.
                    Accessibility.notifyStateChanged(entry.view.hwnd);
                }
            }
        },
    }
}

fn annotateSurfaceControls(self: *Window, surface: *Surface) void {
    const alloc = self.app.core_app.alloc;
    if (surface.search_overlay.hwnd != null and
        c.IsWindow(surface.search_overlay.hwnd) != 0)
    {
        self.app.accessibility.setRole(
            surface.search_overlay.hwnd,
            c.ROLE_SYSTEM_GROUPING,
        ) catch |err| log.warn("unable to set terminal search role error={}", .{err});
    }
    const controls = [_]NamedControl{
        .{
            .hwnd = surface.search_overlay.hwnd,
            .name = "Find in terminal",
            .description = "Search controls for this terminal pane",
        },
        .{ .hwnd = surface.search_overlay.edit, .name = "Find text" },
        .{ .hwnd = surface.search_overlay.counter, .name = "Search match count" },
        .{ .hwnd = surface.search_overlay.previous_button, .name = "Previous match" },
        .{ .hwnd = surface.search_overlay.next_button, .name = "Next match" },
        .{ .hwnd = surface.search_overlay.close_button, .name = "Close search" },
        .{
            .hwnd = surface.scrollbar.hwnd,
            .name = "Terminal scrollback",
            .description = "Scroll through this terminal pane's history",
        },
        .{ .hwnd = surface.progress_overlay.hwnd, .name = "Terminal progress" },
        .{
            .hwnd = surface.readonly_overlay.button,
            .name = "Disable read-only mode",
            .description = "Allows keyboard and mouse input to reach the terminal again",
        },
        .{ .hwnd = surface.child_exited_overlay.close_button, .name = "Close terminal" },
    };
    for (controls) |control| {
        if (control.hwnd == null or c.IsWindow(control.hwnd) == 0) continue;
        self.app.accessibility.setName(alloc, control.hwnd, control.name) catch |err|
            log.warn("unable to name native terminal control error={}", .{err});
        if (control.description) |description| {
            self.app.accessibility.setDescription(
                alloc,
                control.hwnd,
                description,
            ) catch |err| log.warn("unable to describe native terminal control error={}", .{err});
        }
    }
    if (surface.progress_overlay.hwnd != null and
        c.IsWindow(surface.progress_overlay.hwnd) != 0)
    {
        var progress_buffer: [64]u8 = undefined;
        const progress = surface.progress_overlay.model.summary(&progress_buffer);
        self.app.accessibility.setDescription(
            alloc,
            surface.progress_overlay.hwnd,
            if (progress.len > 0) progress else "No terminal task progress",
        ) catch |err| log.warn("unable to describe terminal progress error={}", .{err});
    }
}

fn restorePopupFocus(
    userdata: *anyopaque,
    invoking_surface: usize,
    preferred_hwnd: usize,
) void {
    const self: *Window = @ptrCast(@alignCast(userdata));
    if (self.closing or self.hwnd == null or c.IsWindow(self.hwnd) == 0) return;

    // Popup `hide` calls this only when foreground ownership was still ours.
    // Re-activating an owner on the same UI thread cannot steal focus from a
    // different foreground application.
    _ = c.SetActiveWindow(self.hwnd);
    const surface = self.surfaceByAddress(invoking_surface);
    const preferred: c.HWND = if (preferred_hwnd == 0)
        null
    else
        @ptrFromInt(preferred_hwnd);
    const preferred_live = preferred != null and c.IsWindow(preferred) != 0;
    const target = FocusRestore.choose(.{
        .owner_eligible = self.focusOwnerEligible(),
        .invoking_surface_live = surface != null,
        .invoking_surface_selected = if (surface) |value|
            self.canFocusSurface(value)
        else
            false,
        .preferred_child_live = preferred_live,
        .preferred_child_visible = preferred_live and
            c.IsWindowVisible(preferred) != 0,
        .preferred_child_within_surface = if (surface) |value|
            preferred_live and value.containsHwnd(preferred)
        else
            false,
    });
    switch (target) {
        .none => {},
        .preferred_child => _ = c.SetFocus(preferred),
        .surface_default => surface.?.focusTarget(),
    }
}

/// Reconcile focus reported by any renderer or focusable native child. The
/// caller supplies the destination of a focus loss so internal moves remain a
/// single logical focus interval.
pub fn nativeFocusChanged(
    self: *Window,
    surface: *Surface,
    focused: bool,
    destination: c.HWND,
) void {
    if (self.closing or surface.closing or self.findTab(surface) == null) return;

    const native_surface = if (focused) surface else self.surfaceForHwnd(destination);
    if (native_surface) |target| self.surfaceFocused(target);
    const address = if (native_surface) |target| @intFromPtr(target) else null;
    self.applyFocusTransition(self.focus_model.reconcile(
        self.focusOwnerEligible(),
        address,
    ));
}

fn reconcileOwnerFocus(self: *Window, eligible: bool) void {
    const native_surface = if (eligible) self.surfaceForHwnd(c.GetFocus()) else null;
    self.applyFocusTransition(self.focus_model.reconcile(
        eligible and self.focusOwnerEligible(),
        if (native_surface) |surface| @intFromPtr(surface) else null,
    ));
}

pub fn surfaceWillDestroy(self: *Window, surface: *Surface) void {
    if (self.focus_model.focused() != @intFromPtr(surface)) return;
    self.applyFocusTransition(self.focus_model.reconcile(
        self.focusOwnerEligible(),
        null,
    ));
}

fn applyFocusTransition(
    self: *Window,
    transition: FocusModel.Transition,
) void {
    if (transition.blur) |address| {
        if (self.surfaceByAddress(address)) |surface| {
            if (surface.core_initialized and !surface.closing) {
                surface.core_surface.focusCallback(false) catch |err|
                    log.warn("focus callback failed error={}", .{err});
            }
        }
    }
    if (transition.focus) |address| {
        if (self.surfaceByAddress(address)) |surface| {
            if (surface.core_initialized and !surface.closing and
                self.canFocusSurface(surface))
            {
                surface.core_surface.focusCallback(true) catch |err| {
                    log.warn("focus callback failed error={}", .{err});
                    return;
                };
                surface.app.core_app.focusSurface(&surface.core_surface);
            }
        }
    }
    if (!transition.empty()) self.refreshAccessibility(.state);
}

pub fn tabByAddress(self: *const Window, address: usize) ?*Tab {
    for (self.tabs.slice()) |tab| {
        if (@intFromPtr(tab) == address) return tab;
    }
    return null;
}

pub fn selectSurface(self: *Window, surface: *Surface) bool {
    const tab = self.findTab(surface) orelse return false;
    const index = self.tabs.indexOf(tab).?;
    const previous = self.tabs.active();
    const pane_changed = tab.setActiveSurface(surface);
    if (self.tabs.selectIndex(index)) {
        self.activateChange(previous, tab, true);
        return true;
    }
    if (pane_changed) self.activePaneChanged(tab, true) else self.focusActive();
    return pane_changed;
}

/// UIA pane actions resolve a durable pane ID before entering the canonical
/// selection path. A false return from selectSurface is still success after
/// resolution because the exact pane may already be selected.
pub fn uiaFocusPane(self: *Window, tab: *Tab, pane_id: u64) c.HRESULT {
    return switch (self.planUiaFocusPane(tab, pane_id)) {
        .unavailable => uia_e_element_not_available,
        .select => |surface| select: {
            _ = self.selectSurface(surface);
            break :select c.S_OK;
        },
        .commit_active_zoom => |surface| commit: {
            std.debug.assert(self.tabs.active() == tab);
            std.debug.assert(tab.activeSurface() == surface);
            self.activePaneChanged(tab, true);
            break :commit c.S_OK;
        },
    };
}

const UiaFocusPanePlan = union(enum) {
    unavailable,
    select: *Surface,
    commit_active_zoom: *Surface,
};

fn planUiaFocusPane(
    self: *Window,
    tab: *Tab,
    pane_id: u64,
) UiaFocusPanePlan {
    if (self.closing or self.tabs.indexOf(tab) == null) {
        return .unavailable;
    }
    const surface = tab.surfaceByAccessibilityId(pane_id) orelse
        return .unavailable;
    if (surface.closing or surface.host_hwnd == null or
        c.IsWindow(surface.host_hwnd) == 0)
    {
        return .unavailable;
    }

    const already_active = tab.activeSurface() == surface;
    const zoom_changed = tab.retargetZoomForAccessibility(surface);
    if (zoom_changed and already_active and self.tabs.active() == tab) {
        // selectSurface deliberately short-circuits an already-active pane.
        // On the selected tab, complete the zoom transfer through the same
        // layout/publication path used by ordinary active-pane changes. An
        // inactive tab must fall through so selectSurface activates it too.
        return .{ .commit_active_zoom = surface };
    }
    return .{ .select = surface };
}

/// Resolve the complete generation-scoped divider key before the existing
/// exact-divider movement seam sees any coordinates.
pub fn uiaMoveDivider(
    self: *Window,
    tab: *Tab,
    key: UiaChromeProvider.DividerActionKey,
    x: f64,
    y: f64,
) c.HRESULT {
    if (self.closing or self.tabs.indexOf(tab) == null) {
        return uia_e_element_not_available;
    }
    tab.moveAccessibleDivider(key, x, y) catch |err|
        return uiaDividerErrorResult(err);
    return c.S_OK;
}

fn uiaDividerErrorResult(err: Tab.ExactDividerError) c.HRESULT {
    return switch (err) {
        error.ElementUnavailable => uia_e_element_not_available,
        error.InvalidArgument => c.E_INVALIDARG,
        error.SystemFailure => c.E_FAIL,
    };
}

pub fn select(self: *Window, selection: tab_model.Selection) bool {
    const previous = self.tabs.active();
    if (!self.tabs.select(selection)) {
        self.focusActive();
        return false;
    }
    self.activateChange(previous, self.tabs.active().?, true);
    return true;
}

pub fn moveSurface(self: *Window, surface: *Surface, amount: isize) bool {
    const tab = self.findTab(surface) orelse return false;
    if (!self.tabs.move(tab, amount)) return false;
    self.rebuildControlItems();
    self.refreshTabOverview();
    self.refreshAccessibility(.reorder);
    self.focusActive();
    return true;
}

pub fn newSplit(
    self: *Window,
    source: *Surface,
    direction: apprt.action.SplitDirection,
) !*Surface {
    const tab = self.findTab(source) orelse return error.SurfaceNotInWindow;
    _ = tab.setActiveSurface(source);
    const surface = try tab.newSplit(source, direction);
    tab.setParentVisible(self.tabs.active() == tab and
        c.IsWindowVisible(self.hwnd) != 0 and c.IsIconic(self.hwnd) == 0);
    self.activePaneChanged(tab, false);
    if (self.tabs.active() == tab) surface.focusTarget();
    return surface;
}

pub fn gotoSplit(
    self: *Window,
    source: *Surface,
    target: apprt.action.GotoSplit,
) !bool {
    const tab = self.findTab(source) orelse return false;
    _ = tab.setActiveSurface(source);
    if (!try tab.goto(switch (target) {
        .previous => .previous_wrapped,
        .next => .next_wrapped,
        .up => .{ .spatial = .up },
        .down => .{ .spatial = .down },
        .left => .{ .spatial = .left },
        .right => .{ .spatial = .right },
    })) return false;
    self.activePaneChanged(tab, self.tabs.active() == tab);
    return true;
}

pub fn resizeSplit(
    self: *Window,
    source: *Surface,
    value: apprt.action.ResizeSplit,
) !bool {
    const tab = self.findTab(source) orelse return false;
    _ = tab.setActiveSurface(source);
    return tab.resize(value.direction, value.amount);
}

pub fn equalizeSplits(self: *Window, source: *Surface) !bool {
    const tab = self.findTab(source) orelse return false;
    return tab.equalize();
}

pub fn toggleSplitZoom(self: *Window, source: *Surface) bool {
    const tab = self.findTab(source) orelse return false;
    _ = tab.setActiveSurface(source);
    if (!tab.toggleZoom()) return false;
    self.activePaneChanged(tab, self.tabs.active() == tab);
    return true;
}

fn moveTabToIndex(self: *Window, tab: *Tab, destination: usize) bool {
    const source = self.tabs.indexOf(tab) orelse return false;
    if (destination >= self.tabs.count() or destination == source) return false;
    const amount = @as(isize, @intCast(destination)) -
        @as(isize, @intCast(source));
    if (!self.tabs.move(tab, amount)) return false;
    self.rebuildControlItems();
    self.refreshTabOverview();
    self.refreshAccessibility(.reorder);
    return true;
}

pub fn closeTargets(
    self: *Window,
    surface: *Surface,
    mode: apprt.action.CloseTabMode,
) !void {
    const target = self.findTab(surface) orelse return;
    // Match the GTK behavior: the target of other/right becomes and remains
    // the selected tab while sibling closes are processed asynchronously.
    _ = self.selectSurface(surface);
    const targets = try self.tabs.closeTargets(
        self.app.core_app.alloc,
        target,
        switch (mode) {
            .this => .this,
            .other => .other,
            .right => .right,
        },
    );
    defer self.app.core_app.alloc.free(targets);
    for (targets) |tab| {
        self.app.requestCloseTab(tab, tab.needsConfirmQuit());
    }
}

pub fn destroySurface(self: *Window, surface: *Surface) void {
    const tab = self.findTab(surface) orelse return;
    if (tab.count() > 1) {
        if (self.title_editor.currentTarget()) |target| switch (target) {
            .surface => |address| if (address == @intFromPtr(surface))
                self.title_editor.ownerHidden(),
            .tab => {},
        };
        surface.setRendererVisible(false);
        const successor = tab.removeSurface(surface) catch |err| {
            // The surface remains valid and registered if immutable tree
            // replacement fails, so allow a future close attempt.
            surface.close_requested = false;
            log.warn("unable to remove split surface error={}", .{err});
            return;
        };
        tab.setParentVisible(self.tabs.active() == tab and
            c.IsWindowVisible(self.hwnd) != 0 and c.IsIconic(self.hwnd) == 0);
        self.activePaneChanged(tab, false);
        if (self.tabs.active() == tab) successor.focusTarget();
        return;
    }
    self.destroyTab(tab);
}

fn destroyTab(self: *Window, tab: *Tab) void {
    if (self.title_editor.currentTarget()) |target| switch (target) {
        .surface => |address| if (tab.surfaceByAddress(address) != null)
            self.title_editor.ownerHidden(),
        .tab => |address| if (address == @intFromPtr(tab))
            self.title_editor.ownerHidden(),
    };
    const index = self.tabs.indexOf(tab).?;
    const previous = self.tabs.active();
    if (previous == tab) tab.setParentVisible(false);
    var surface_it = tab.tree.iterator();
    while (surface_it.next()) |entry| self.surfaceWillDestroy(entry.view);

    self.clearTabItemAnnotations();
    tab.detachUiaChromeProvider();
    _ = self.tabs.remove(tab);
    if (self.tab_control != null) {
        if (c.SendMessageW(self.tab_control, c.TCM_DELETEITEM, index, 0) == 0) {
            log.warn("unable to remove native tab item index={d}", .{index});
            self.rebuildControlItems();
        }
    }
    tab.deinit();
    self.app.core_app.alloc.destroy(tab);

    if (self.tabs.count() == 0) {
        self.app.closeWindow(self);
        return;
    }
    self.refreshTabBarVisibility();
    self.activateChange(
        if (previous == tab) null else previous,
        self.tabs.active().?,
        true,
    );
    self.refreshAccessibility(.reorder);
}

pub fn closeTab(self: *Window, tab: *Tab, process_active: bool) void {
    if (self.closing or self.tabs.indexOf(tab) == null) return;
    if (process_active and !self.confirmTabClose()) return;
    self.destroyTab(tab);
}

pub fn needsConfirmQuit(self: *const Window) bool {
    for (self.tabs.slice()) |tab| {
        if (tab.needsConfirmQuit()) return true;
    }
    return false;
}

pub fn close(self: *Window, process_active: bool) void {
    if (self.closing) return;
    if (process_active) {
        const result = c.MessageBoxW(
            self.hwnd,
            std.unicode.utf8ToUtf16LeStringLiteral(
                "A terminal process is still running. Close this window?",
            ),
            native.default_window_title,
            c.MB_ICONWARNING | c.MB_YESNO | c.MB_DEFBUTTON2,
        );
        if (result != c.IDYES) return;
    }
    self.app.closeWindow(self);
}

fn confirmTabClose(self: *Window) bool {
    return c.MessageBoxW(
        self.hwnd,
        std.unicode.utf8ToUtf16LeStringLiteral(
            "One or more terminal processes are still running. Close this tab?",
        ),
        native.default_window_title,
        c.MB_ICONWARNING | c.MB_YESNO | c.MB_DEFBUTTON2,
    ) == c.IDYES;
}

pub fn surfaceTitleChanged(self: *Window, surface: *Surface) void {
    const tab = self.findTab(surface) orelse return;
    if (tab.activeSurface() == surface) {
        const index = self.tabs.indexOf(tab).?;
        self.updateControlItem(index, tab);
        if (self.tabs.active() == tab) self.updateWindowTitle();
        self.refreshTabOverview();
    }
    self.refreshAccessibility(.name);
}

pub fn tabTitleChanged(self: *Window, tab: *Tab) void {
    const index = self.tabs.indexOf(tab) orelse return;
    self.updateControlItem(index, tab);
    if (self.tabs.active() == tab) self.updateWindowTitle();
    self.refreshTabOverview();
    self.refreshAccessibility(.name);
}

pub fn surfaceProgressChanged(self: *Window, surface: *Surface) void {
    const tab = self.findTab(surface) orelse return;
    if (tab.activeSurface() == surface) self.refreshTabOverview();
    self.refreshAccessibility(.state);
    Accessibility.notifyDescriptionChanged(surface.progress_overlay.hwnd);
}

pub fn surfacePwdChanged(self: *Window, surface: *Surface) void {
    const tab = self.findTab(surface) orelse return;
    if (tab.activeSurface() == surface) self.refreshTabOverview();
}

pub fn setTabTitle(
    self: *Window,
    surface: *Surface,
    title: []const u8,
) !bool {
    const tab = self.findTab(surface) orelse return false;
    try tab.setTitleOverride(title);
    return true;
}

pub fn refreshConfiguration(self: *Window) void {
    self.tab_overview.ownerHidden();
    self.title_editor.ownerHidden();
    self.command_palette.ownerHidden();
    self.refreshTabBarVisibility();
    self.rebuildControlItems();
    for (self.tabs.slice()) |tab| tab.layout();
    self.updateWindowTitle();
}

pub fn requestRender(self: *Window) void {
    for (self.tabs.slice()) |tab| tab.requestRender();
}

pub fn present(self: *Window) void {
    _ = c.ShowWindow(self.hwnd, c.SW_SHOW);
    self.layout();
    self.updateSurfaceVisibility();
    _ = c.UpdateWindow(self.hwnd);
    _ = c.SetForegroundWindow(self.hwnd);
    self.focusActive();
}

pub fn toggleCommandPalette(self: *Window, source: *Surface) !void {
    if (self.findTab(source) == null) return error.SurfaceNotInWindow;
    self.tab_overview.ownerHidden();
    self.title_editor.ownerHidden();
    _ = self.selectSurface(source);
    var anchor: c.RECT = undefined;
    if (c.GetWindowRect(source.host_hwnd, &anchor) == 0)
        return error.GetCommandPaletteAnchorFailed;
    try self.command_palette.toggle(@intFromPtr(source), anchor);
}

pub fn promptTitle(
    self: *Window,
    source: *Surface,
    kind: apprt.action.PromptTitle,
) !bool {
    const tab = self.findTab(source) orelse return false;
    const target: TitleEditor.Target = switch (kind) {
        .surface => .{ .surface = @intFromPtr(source) },
        .tab => .{ .tab = @intFromPtr(tab) },
    };
    const initial = switch (kind) {
        .surface => source.titleOverride() orelse "",
        .tab => tab.titleOverride() orelse "",
    };
    var anchor: c.RECT = undefined;
    if (c.GetWindowRect(source.host_hwnd, &anchor) == 0)
        return error.GetTitleEditorAnchorFailed;
    self.tab_overview.ownerHidden();
    self.command_palette.ownerHidden();
    try self.title_editor.show(@intFromPtr(source), target, initial, anchor);
    return true;
}

pub fn toggleTabOverview(self: *Window, source: *Surface) !bool {
    if (self.findTab(source) == null) return false;
    if (self.tab_overview.isVisible()) {
        self.tab_overview.hide(true);
        return true;
    }
    self.title_editor.ownerHidden();
    self.command_palette.ownerHidden();
    _ = self.selectSurface(source);
    var anchor: c.RECT = undefined;
    if (c.GetWindowRect(source.host_hwnd, &anchor) == 0)
        return error.GetTabOverviewAnchorFailed;
    try self.tab_overview.show(@intFromPtr(source), anchor);
    return true;
}

fn populateTabOverview(
    userdata: *anyopaque,
    model: *TabOverviewModel,
) anyerror!void {
    const self: *Window = @ptrCast(@alignCast(userdata));
    for (self.tabs.slice()) |tab| {
        const surface = tab.activeSurface();
        const pwd = if (surface.core_initialized)
            try surface.core().pwd(self.app.core_app.alloc)
        else
            null;
        defer if (pwd) |value| self.app.core_app.alloc.free(value);
        var summary_buffer: [64]u8 = undefined;
        const detail = surface.progress_overlay.model.summary(&summary_buffer);
        const effective_title = tab.effectiveTitle();
        try model.add(.{
            .address = @intFromPtr(tab),
            .title = if (effective_title.len > 0) effective_title else "Untitled",
            .location = pwd orelse "",
            .detail = detail,
            .active = self.tabs.active() == tab,
        });
    }
}

fn activateTabOverview(userdata: *anyopaque, address: usize) void {
    const self: *Window = @ptrCast(@alignCast(userdata));
    const tab = self.tabByAddress(address) orelse {
        self.refreshTabOverview();
        return;
    };
    const index = self.tabs.indexOf(tab).?;
    const previous = self.tabs.active();
    if (self.tabs.selectIndex(index)) {
        self.activateChange(previous, tab, true);
    } else self.focusActive();
}

fn newTabFromOverview(userdata: *anyopaque, invoking_surface: usize) void {
    const self: *Window = @ptrCast(@alignCast(userdata));
    const surface = self.surfaceByAddress(invoking_surface) orelse return;
    if (surface.closing or !surface.core_initialized) return;
    _ = self.newTab(surface.core(), .tab) catch |err| {
        log.warn("unable to create tab from overview error={}", .{err});
    };
}

fn closeTabFromOverview(userdata: *anyopaque, address: usize) void {
    const self: *Window = @ptrCast(@alignCast(userdata));
    const tab = self.tabByAddress(address) orelse {
        self.refreshTabOverview();
        return;
    };
    // Queue exact destruction outside the ListView/BUTTON notification stack.
    // This is deliberately the final operation.
    self.app.requestCloseTab(tab, tab.needsConfirmQuit());
}

fn refreshTabOverview(self: *Window) void {
    if (!self.tab_overview.isVisible()) return;
    self.tab_overview.refresh() catch |err| {
        log.warn("unable to refresh tab overview error={}", .{err});
    };
}

fn commitTitleEdit(
    userdata: *anyopaque,
    target: TitleEditor.Target,
    text: []const u8,
) void {
    const self: *Window = @ptrCast(@alignCast(userdata));
    switch (target) {
        .surface => |address| {
            const surface = self.surfaceByAddress(address) orelse return;
            surface.setTitleOverride(if (text.len == 0) null else text) catch |err| {
                log.warn("unable to set surface title override error={}", .{err});
            };
        },
        .tab => |address| {
            const tab = self.tabByAddress(address) orelse return;
            tab.setTitleOverride(text) catch |err| {
                log.warn("unable to set tab title override error={}", .{err});
            };
        },
    }
}

fn populateCommandPalette(
    userdata: *anyopaque,
    palette: *CommandPalette,
) anyerror!void {
    const self: *Window = @ptrCast(@alignCast(userdata));
    const alloc = self.app.core_app.alloc;

    for (self.app.config.@"command-palette-entry".value.items) |command| {
        if (!App.commandPaletteActionSupported(command.action)) continue;

        var shortcut: std.Io.Writer.Allocating = .init(alloc);
        defer shortcut.deinit();
        if (self.app.config.keybind.set.getTrigger(command.action)) |trigger| {
            if (!try KeyLabel.format(&shortcut.writer, trigger)) {
                shortcut.clearRetainingCapacity();
            }
        }
        try palette.addCommand(command, shortcut.written());
    }

    for (self.app.windows.items) |window| {
        for (window.tabs.slice()) |tab| {
            var iterator = tab.tree.iterator();
            while (iterator.next()) |entry| {
                const surface = entry.view;
                const effective_title = tab.effectiveTitleForSurface(surface);
                const title = if (effective_title.len > 0)
                    effective_title
                else
                    "Untitled";
                const jump_title = try std.fmt.allocPrint(
                    alloc,
                    "Focus: {s}",
                    .{title},
                );
                defer alloc.free(jump_title);
                const pwd = try surface.core().pwd(alloc);
                defer if (pwd) |value| alloc.free(value);
                const description = if (pwd) |value|
                    (if (std.mem.indexOf(u8, title, value) == null) value else "")
                else
                    "";
                try palette.addJump(
                    jump_title,
                    description,
                    @intFromPtr(surface),
                );
            }
        }
    }
}

fn activateCommandPalette(
    userdata: *anyopaque,
    invoking_surface: usize,
    payload: *const CommandPaletteModel.Payload,
) void {
    const self: *Window = @ptrCast(@alignCast(userdata));
    const app = self.app;
    const alloc = app.core_app.alloc;
    switch (payload.*) {
        .jump => |address| {
            const destination = app.surfaceByAddress(address) orelse return;
            destination.present();
        },
        .command => |borrowed| {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const action = borrowed.clone(arena.allocator()) catch |err| {
                log.warn("unable to clone command-palette action error={}", .{err});
                return;
            };
            const surface = app.surfaceByAddress(invoking_surface) orelse return;
            _ = surface.core().performBindingAction(action) catch |err| {
                log.warn("unable to perform command-palette action error={}", .{err});
                return;
            };
            // The action may synchronously close Surface/Tab/Window ownership.
            // Do not access self, app, or surface after this point.
        },
    }
}

pub fn toggleMaximize(self: *Window) void {
    _ = c.ShowWindow(self.hwnd, if (c.IsZoomed(self.hwnd) != 0)
        c.SW_RESTORE
    else
        c.SW_MAXIMIZE);
}

pub fn toggleFullscreen(self: *Window, mode: apprt.action.Fullscreen) void {
    _ = mode;
    self.setFullscreen(!self.fullscreen);
}

pub fn toggleVisibility(self: *Window) void {
    _ = c.ShowWindow(self.hwnd, if (c.IsWindowVisible(self.hwnd) != 0)
        c.SW_HIDE
    else
        c.SW_SHOW);
    self.updateSurfaceVisibility();
}

pub fn setFloating(self: *Window, floating: bool) void {
    if (native.setWindowPosAfter(
        self.hwnd,
        if (floating) -1 else -2,
        0,
        0,
        0,
        0,
        c.SWP_NOMOVE | c.SWP_NOSIZE | c.SWP_NOACTIVATE,
    ) == 0) log.warn("unable to change floating state error={d}", .{
        c.GetLastError(),
    });
}

pub fn isFloating(self: *const Window) bool {
    const ex_style: c.DWORD = @truncate(@as(usize, @bitCast(c.GetWindowLongPtrW(
        self.hwnd,
        c.GWL_EXSTYLE,
    ))));
    return ex_style & c.WS_EX_TOPMOST != 0;
}

pub fn setInitialContentSize(self: *Window, width: u32, height: u32) !void {
    if (self.fullscreen or c.IsZoomed(self.hwnd) != 0) return;

    var rect = self.outerRectForContent(width, height);
    var info: c.MONITORINFO = .{
        .cbSize = @sizeOf(c.MONITORINFO),
        .rcMonitor = undefined,
        .rcWork = undefined,
        .dwFlags = 0,
    };
    const monitor = c.MonitorFromWindow(self.hwnd, c.MONITOR_DEFAULTTONEAREST);
    if (monitor != null and c.GetMonitorInfoW(monitor, &info) != 0) {
        rect.right = @min(rect.right, rect.left + info.rcWork.right - info.rcWork.left);
        rect.bottom = @min(rect.bottom, rect.top + info.rcWork.bottom - info.rcWork.top);
    }

    if (c.SetWindowPos(
        self.hwnd,
        null,
        0,
        0,
        rect.right - rect.left,
        rect.bottom - rect.top,
        c.SWP_NOMOVE | c.SWP_NOZORDER | c.SWP_NOACTIVATE,
    ) == 0) return error.SetWindowPosFailed;
}

pub fn isSurfaceEffectivelyVisible(
    self: *const Window,
    surface: *const Surface,
) bool {
    const tab = self.findTab(surface) orelse return false;
    return self.tabs.active() == tab and
        tab.isSurfaceStructurallyVisible(surface) and
        c.IsWindowVisible(self.hwnd) != 0 and
        c.IsIconic(self.hwnd) == 0;
}

pub fn surfaceFocused(self: *Window, surface: *Surface) void {
    const tab = self.findTab(surface) orelse return;
    const index = self.tabs.indexOf(tab).?;
    const previous = self.tabs.active();
    const pane_changed = tab.setActiveSurface(surface);
    if (self.tabs.selectIndex(index)) {
        self.activateChange(previous, tab, false);
    } else if (pane_changed) {
        self.activePaneChanged(tab, false);
    }
}

pub fn surfaceHovered(self: *Window, surface: *Surface) void {
    if (!self.app.config.@"focus-follows-mouse") return;
    if (c.GetForegroundWindow() != self.hwnd) return;
    if (self.activeSurface() == surface) return;
    _ = self.selectSurface(surface);
}

pub fn focusActive(self: *Window) void {
    const surface = self.activeSurface() orelse return;
    if (self.canFocusSurface(surface)) surface.focusTarget();
}

fn updateTabFont(self: *Window, dpi_: c.UINT) !void {
    const dpi = control_font.normalizeDpi(dpi_);
    try self.tab_font.update(dpi, &.{self.tab_control});
    applyTabPadding(self.tab_control, dpi);
}

fn destroyTabFont(self: *Window) void {
    self.tab_font.deinit();
}

fn activateChange(
    self: *Window,
    previous: ?*Tab,
    active: *Tab,
    focus: bool,
) void {
    if (previous) |old| {
        if (old != active) {
            old.setParentVisible(false);
            _ = c.ShowWindow(old.hwnd, c.SW_HIDE);
        }
    }
    _ = c.SendMessageW(
        self.tab_control,
        c.TCM_SETCURSEL,
        self.tabs.activeIndex().?,
        0,
    );
    self.layout();
    _ = c.ShowWindow(active.hwnd, c.SW_SHOW);
    active.layout();
    active.setParentVisible(
        c.IsWindowVisible(self.hwnd) != 0 and c.IsIconic(self.hwnd) == 0,
    );
    self.updateWindowTitle();
    self.refreshTabOverview();
    self.refreshAccessibility(.selection);
    if (focus) self.focusActive();
}

fn activePaneChanged(self: *Window, tab: *Tab, focus: bool) void {
    const index = self.tabs.indexOf(tab) orelse return;
    self.updateControlItem(index, tab);
    tab.layout();
    self.updateWindowTitle();
    self.refreshTabOverview();
    // The native TabItem selection did not change. Refresh pane annotations
    // and chrome events without emitting a spurious native selection signal.
    self.refreshAccessibility(.pane);
    if (focus) self.focusActive();
}

fn refreshTabBarVisibility(self: *Window) void {
    const visible = switch (self.app.config.@"window-show-tab-bar") {
        .always => true,
        .auto => self.tabs.count() >= 2,
        .never => false,
    };
    if (visible == self.tab_bar_visible) {
        self.layout();
        return;
    }
    self.tab_bar_visible = visible;
    _ = c.ShowWindow(self.tab_control, if (visible) c.SW_SHOW else c.SW_HIDE);
    self.layout();
}

fn layout(self: *Window) void {
    if (self.hwnd == null or self.tab_control == null or self.closing) return;
    var client: c.RECT = undefined;
    if (c.GetClientRect(self.hwnd, &client) == 0) return;
    var content = client;

    if (self.tab_bar_visible) {
        _ = c.MoveWindow(
            self.tab_control,
            client.left,
            client.top,
            @max(0, client.right - client.left),
            @max(0, client.bottom - client.top),
            1,
        );
        _ = c.SendMessageW(
            self.tab_control,
            c.TCM_ADJUSTRECT,
            0,
            ptrLParam(&content),
        );
    }

    const active = self.tabs.active();
    for (self.tabs.slice()) |tab| {
        if (tab == active) {
            if (c.SetWindowPos(
                tab.hwnd,
                c.HWND_TOP,
                content.left,
                content.top,
                @max(0, content.right - content.left),
                @max(0, content.bottom - content.top),
                c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW,
            ) == 0) log.warn("unable to lay out active tab content error={d}", .{
                c.GetLastError(),
            });
            tab.layout();
        } else {
            tab.setParentVisible(false);
            _ = c.ShowWindow(tab.hwnd, c.SW_HIDE);
        }
    }
}

fn updateSurfaceVisibility(self: *Window) void {
    self.updateSurfaceVisibilityForParent(
        c.IsWindowVisible(self.hwnd) != 0 and c.IsIconic(self.hwnd) == 0,
    );
}

fn updateSurfaceVisibilityForParent(
    self: *Window,
    parent_visible: bool,
) void {
    const active = self.tabs.active();
    for (self.tabs.slice()) |tab| {
        tab.setParentVisible(tab == active and parent_visible);
    }
}

fn insertControlItem(self: *Window, index: usize, tab: *Tab) !void {
    const alloc = self.app.core_app.alloc;
    const utf16 = try allocTabTitleUtf16(alloc, tab);
    defer alloc.free(utf16);
    var item: c.TCITEMW = std.mem.zeroes(c.TCITEMW);
    item.mask = c.TCIF_TEXT | c.TCIF_PARAM;
    item.pszText = utf16.ptr;
    item.lParam = ptrLParam(tab);
    const result = c.SendMessageW(
        self.tab_control,
        c.TCM_INSERTITEMW,
        index,
        ptrLParam(&item),
    );
    if (result < 0) return error.InsertTabItemFailed;
}

fn updateControlItem(self: *Window, index: usize, tab: *Tab) void {
    if (self.tab_control == null) return;
    const alloc = self.app.core_app.alloc;
    const utf16 = allocTabTitleUtf16(alloc, tab) catch |err| {
        log.warn("unable to encode native tab title error={}", .{err});
        return;
    };
    defer alloc.free(utf16);
    var item: c.TCITEMW = std.mem.zeroes(c.TCITEMW);
    item.mask = c.TCIF_TEXT | c.TCIF_PARAM;
    item.pszText = utf16.ptr;
    item.lParam = ptrLParam(tab);
    if (c.SendMessageW(
        self.tab_control,
        c.TCM_SETITEMW,
        index,
        ptrLParam(&item),
    ) == 0) log.warn("unable to update native tab item index={d}", .{index});
}

fn allocTabTitleUtf16(alloc: std.mem.Allocator, tab: *const Tab) ![:0]u16 {
    const title = tab.effectiveTitle();
    if (!tab.isZoomed()) return std.unicode.utf8ToUtf16LeAllocZ(alloc, title);
    const zoomed = try std.fmt.allocPrint(alloc, "🔍 {s}", .{title});
    defer alloc.free(zoomed);
    return std.unicode.utf8ToUtf16LeAllocZ(alloc, zoomed);
}

fn rebuildControlItems(self: *Window) void {
    if (self.tab_control == null) return;
    self.clearTabItemAnnotations();
    _ = c.SendMessageW(self.tab_control, c.WM_SETREDRAW, 0, 0);
    _ = c.SendMessageW(self.tab_control, c.TCM_DELETEALLITEMS, 0, 0);
    for (self.tabs.slice(), 0..) |tab, index| {
        self.insertControlItem(index, tab) catch |err| {
            log.warn("unable to rebuild native tab item error={}", .{err});
            break;
        };
    }
    if (self.tabs.activeIndex()) |index| {
        _ = c.SendMessageW(self.tab_control, c.TCM_SETCURSEL, index, 0);
    }
    _ = c.SendMessageW(self.tab_control, c.WM_SETREDRAW, 1, 0);
    _ = c.InvalidateRect(self.tab_control, null, 1);
    // This function is non-fallible and may have rebuilt only a prefix. Always
    // restore metadata for every native child that survived the operation.
    self.refreshAccessibility(.none);
}

fn clearTabItemAnnotations(self: *Window) void {
    self.tab_relations_current = false;
    const native_count = self.nativeTabCount();
    if (native_count == 0) return;
    for (0..native_count) |index| {
        const target = Accessibility.Target.tabItem(self.tab_control, index) catch |err| {
            log.warn("unable to target native tab item error={}", .{err});
            break;
        };
        self.app.accessibility.clearTarget(target);
    }
}

fn refreshTabItemRelations(self: *Window) void {
    if (self.tab_relations_current) return;
    const native_count = self.nativeTabCount();
    if (native_count != self.tabs.count()) return;

    const alloc = self.app.core_app.alloc;
    for (self.tabs.slice(), 0..) |tab, index| {
        const provider = tab.uiaChromeSimpleProvider() orelse return;
        const target = Accessibility.Target.tabItem(self.tab_control, index) catch |err| {
            log.warn("unable to target native tab relation error={}", .{err});
            return;
        };
        _ = self.app.accessibility.setControllerFor(
            alloc,
            target,
            provider,
        ) catch |err| {
            log.warn("unable to relate native tab item to page error={}", .{err});
            return;
        };
    }
    self.tab_relations_current = true;
}

/// Clear the native child relation while its page provider is still attached.
/// This is used by defensive page-HWND teardown outside the ordinary tab path.
pub fn tabPageProviderWillDetach(self: *Window, tab: *Tab) void {
    // Provider ownership changed even when partial native teardown prevents us
    // from addressing the old child. Never leave the relation cache current.
    self.tab_relations_current = false;
    const index = self.tabs.indexOf(tab) orelse return;
    if (index >= self.nativeTabCount()) return;
    const target = Accessibility.Target.tabItem(self.tab_control, index) catch |err| {
        log.warn("unable to target detaching tab relation error={}", .{err});
        return;
    };
    self.app.accessibility.clearControllerFor(target);
}

/// A fail-closed page provider may be recreated after a later complete layout
/// commit. Re-establish its native relation immediately when the tab/item pair
/// is already stable; otherwise leave the cache dirty for the normal rebuild.
pub fn tabPageProviderDidRecover(self: *Window, tab: *Tab) void {
    if (self.closing or self.tabs.indexOf(tab) == null) return;
    self.tab_relations_current = false;
    self.refreshTabItemRelations();
}

/// A live tree must never publish an HWND override for a destroyed pane host.
/// Planned pane removal swaps the tree before the old Surface is released, so
/// only an unexpected live-host loss reaches this fail-closed path.
pub fn surfaceHostDestroyed(self: *Window, surface: *Surface) void {
    const tab = self.findTab(surface) orelse return;
    tab.failUiaChromeProviderRecoverably();
}

pub fn isSurfaceFocused(self: *const Window, surface: *const Surface) bool {
    return self.focus_model.focused() == @intFromPtr(surface);
}

fn nativeTabCount(self: *const Window) usize {
    if (self.tab_control == null or c.IsWindow(self.tab_control) == 0) return 0;
    const native_count = c.SendMessageW(
        self.tab_control,
        c.TCM_GETITEMCOUNT,
        0,
        0,
    );
    return if (native_count <= 0) 0 else @intCast(native_count);
}

fn updateWindowTitle(self: *Window) void {
    if (self.hwnd == null) return;
    const title = if (self.tabs.active()) |tab| tab.effectiveTitle() else "Ghostty";
    const utf16 = std.unicode.utf8ToUtf16LeAllocZ(
        self.app.core_app.alloc,
        title,
    ) catch |err| {
        log.warn("unable to encode native window title error={}", .{err});
        return;
    };
    defer self.app.core_app.alloc.free(utf16);
    if (c.SetWindowTextW(self.hwnd, utf16.ptr) == 0) {
        log.warn("unable to update window title error={d}", .{c.GetLastError()});
    }
}

fn outerRectForContent(self: *Window, width: u32, height: u32) c.RECT {
    var rect: c.RECT = .{
        .left = 0,
        .top = 0,
        .right = win32Extent(width),
        .bottom = win32Extent(height),
    };
    if (self.tab_bar_visible) {
        _ = c.SendMessageW(
            self.tab_control,
            c.TCM_ADJUSTRECT,
            1,
            ptrLParam(&rect),
        );
    }
    const style: c.DWORD = @truncate(@as(usize, @bitCast(c.GetWindowLongPtrW(
        self.hwnd,
        c.GWL_STYLE,
    ))));
    const ex_style: c.DWORD = @truncate(@as(usize, @bitCast(c.GetWindowLongPtrW(
        self.hwnd,
        c.GWL_EXSTYLE,
    ))));
    _ = c.AdjustWindowRectExForDpi(
        &rect,
        style,
        0,
        ex_style,
        c.GetDpiForWindow(self.hwnd),
    );
    return rect;
}

fn applySizeLimits(self: *Window, info: *c.MINMAXINFO) void {
    if (self.fullscreen) return;
    const surface = self.activeSurface() orelse return;
    if (surface.minimumSize()) |size| {
        const rect = self.outerRectForContent(size.width, size.height);
        info.ptMinTrackSize = .{
            .x = rect.right - rect.left,
            .y = rect.bottom - rect.top,
        };
    }
    if (surface.maximumSize()) |size| {
        const rect = self.outerRectForContent(size.width, size.height);
        info.ptMaxTrackSize = .{
            .x = rect.right - rect.left,
            .y = rect.bottom - rect.top,
        };
    }
}

fn setFullscreen(self: *Window, enabled: bool) void {
    if (enabled == self.fullscreen) return;
    if (enabled) {
        self.windowed_style = @truncate(@as(usize, @bitCast(c.GetWindowLongPtrW(
            self.hwnd,
            c.GWL_STYLE,
        ))));
        self.windowed_ex_style = @truncate(@as(usize, @bitCast(c.GetWindowLongPtrW(
            self.hwnd,
            c.GWL_EXSTYLE,
        ))));
        self.windowed_placement = std.mem.zeroes(c.WINDOWPLACEMENT);
        self.windowed_placement.length = @sizeOf(c.WINDOWPLACEMENT);
        if (c.GetWindowPlacement(self.hwnd, &self.windowed_placement) == 0) {
            log.warn("unable to save window placement error={d}", .{c.GetLastError()});
            return;
        }

        const monitor = c.MonitorFromWindow(self.hwnd, c.MONITOR_DEFAULTTONEAREST);
        var info: c.MONITORINFO = .{
            .cbSize = @sizeOf(c.MONITORINFO),
            .rcMonitor = undefined,
            .rcWork = undefined,
            .dwFlags = 0,
        };
        if (monitor == null or c.GetMonitorInfoW(monitor, &info) == 0) {
            log.warn("unable to query fullscreen monitor error={d}", .{c.GetLastError()});
            return;
        }

        self.fullscreen = true;
        _ = c.SetWindowLongPtrW(
            self.hwnd,
            c.GWL_STYLE,
            @bitCast(@as(usize, c.WS_POPUP | c.WS_VISIBLE)),
        );
        if (c.SetWindowPos(
            self.hwnd,
            c.HWND_TOP,
            info.rcMonitor.left,
            info.rcMonitor.top,
            info.rcMonitor.right - info.rcMonitor.left,
            info.rcMonitor.bottom - info.rcMonitor.top,
            c.SWP_FRAMECHANGED | c.SWP_NOOWNERZORDER,
        ) == 0) {
            log.warn("unable to enter fullscreen error={d}", .{c.GetLastError()});
            _ = c.SetWindowLongPtrW(
                self.hwnd,
                c.GWL_STYLE,
                @bitCast(@as(usize, self.windowed_style)),
            );
            _ = c.SetWindowPlacement(self.hwnd, &self.windowed_placement);
            self.fullscreen = false;
        }
    } else {
        self.fullscreen = false;
        _ = c.SetWindowLongPtrW(
            self.hwnd,
            c.GWL_STYLE,
            @bitCast(@as(usize, self.windowed_style)),
        );
        _ = c.SetWindowLongPtrW(
            self.hwnd,
            c.GWL_EXSTYLE,
            @bitCast(@as(usize, self.windowed_ex_style)),
        );
        if (c.SetWindowPlacement(self.hwnd, &self.windowed_placement) == 0) {
            log.warn("unable to restore window placement error={d}", .{c.GetLastError()});
        }
        if (c.SetWindowPos(
            self.hwnd,
            null,
            0,
            0,
            0,
            0,
            c.SWP_FRAMECHANGED | c.SWP_NOMOVE | c.SWP_NOSIZE |
                c.SWP_NOZORDER | c.SWP_NOOWNERZORDER,
        ) == 0) log.warn("unable to leave fullscreen error={d}", .{c.GetLastError()});
    }
}

pub fn windowProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) callconv(.winapi) c.LRESULT {
    const self: ?*Window = if (message == c.WM_NCCREATE) create: {
        const create_struct: *const c.CREATESTRUCTW = @ptrFromInt(
            @as(usize, @bitCast(lparam)),
        );
        const parameter = create_struct.lpCreateParams orelse return 0;
        const ptr: *Window = @ptrCast(@alignCast(parameter));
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

    const window = self orelse return c.DefWindowProcW(hwnd, message, wparam, lparam);
    switch (message) {
        c.WM_CLOSE => {
            window.close(window.needsConfirmQuit());
            return 0;
        },
        c.WM_NCDESTROY => {
            window.clearTabItemAnnotations();
            for (window.tabs.slice()) |tab| tab.detachUiaChromeProvider();
            _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            window.hwnd = null;
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        c.WM_SIZE => {
            if (wparam == c.SIZE_MINIMIZED) {
                window.reconcileOwnerFocus(false);
                window.tab_overview.ownerHidden();
                window.title_editor.ownerHidden();
                window.command_palette.ownerHidden();
                for (window.tabs.slice()) |tab| {
                    tab.setParentVisible(false);
                }
            } else {
                window.layout();
                window.updateSurfaceVisibility();
            }
            return 0;
        },
        c.WM_SHOWWINDOW => {
            if (wparam == 0) {
                window.reconcileOwnerFocus(false);
                window.tab_overview.ownerHidden();
                window.title_editor.ownerHidden();
                window.command_palette.ownerHidden();
            }
            window.updateSurfaceVisibilityForParent(
                wparam != 0 and c.IsIconic(hwnd) == 0,
            );
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        c.WM_WINDOWPOSCHANGED => {
            const result = c.DefWindowProcW(hwnd, message, wparam, lparam);
            window.invalidateAccessibilityGeometry();
            return result;
        },
        c.WM_NOTIFY => {
            const header: *const c.NMHDR = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (header.hwndFrom == window.tab_control and
                header.code == tcn_selchange)
            {
                const result = c.SendMessageW(
                    window.tab_control,
                    c.TCM_GETCURSEL,
                    0,
                    0,
                );
                if (result >= 0) {
                    const index: usize = @intCast(result);
                    const previous = window.tabs.active();
                    if (window.tabs.selectIndex(index)) {
                        window.activateChange(previous, window.tabs.active().?, true);
                    } else window.focusActive();
                }
                return 0;
            }
        },
        c.WM_DPICHANGED => {
            const suggested: *const c.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (c.SetWindowPos(
                hwnd,
                null,
                suggested.left,
                suggested.top,
                suggested.right - suggested.left,
                suggested.bottom - suggested.top,
                c.SWP_NOZORDER | c.SWP_NOACTIVATE,
            ) == 0) log.warn("unable to apply suggested DPI bounds error={d}", .{
                c.GetLastError(),
            });
            const dpi_x: u16 = @truncate(wparam);
            const dpi_y: u16 = @truncate(wparam >> 16);
            window.updateTabFont(dpi_y) catch |err| {
                log.warn("unable to update tab font for DPI error={}", .{err});
            };
            for (window.tabs.slice()) |tab| {
                tab.notifyContentScale(dpi_x, dpi_y);
            }
            window.layout();
            return 0;
        },
        c.WM_SETTINGCHANGE => {
            window.updateTabFont(c.GetDpiForWindow(hwnd)) catch |err| {
                log.warn("unable to refresh tab font for settings change error={}", .{err});
            };
            for (window.tabs.slice()) |tab| tab.refreshSystemSettings();
            window.tab_overview.refreshSystemSettings();
            window.title_editor.refreshSystemSettings();
            window.command_palette.refreshSystemSettings();
            window.layout();
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        c.WM_GETMINMAXINFO => {
            window.applySizeLimits(@ptrFromInt(@as(usize, @bitCast(lparam))));
            return 0;
        },
        c.WM_SETFOCUS => {
            window.focusActive();
            return 0;
        },
        c.WM_ACTIVATE => {
            const active = @as(u16, @truncate(wparam)) != c.WA_INACTIVE;
            window.reconcileOwnerFocus(active);
            if (active) window.focusActive();
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        c.WM_ACTIVATEAPP => {
            window.app.core_app.focusEvent(wparam != 0);
            return 0;
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, message, wparam, lparam);
}

fn tabControlProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
    _: c.UINT_PTR,
    ref_data: c.DWORD_PTR,
) callconv(.winapi) c.LRESULT {
    const window: *Window = @ptrFromInt(ref_data);
    switch (message) {
        c.WM_LBUTTONDOWN => {
            if (window.tabAtPoint(lparam)) |tab| {
                window.drag_tab = tab;
                _ = c.SetCapture(hwnd);
            }
        },
        c.WM_MOUSEMOVE => if (window.drag_tab) |tab| {
            if (wparam & c.MK_LBUTTON != 0) {
                if (window.tabIndexAtPoint(lparam)) |destination| {
                    _ = window.moveTabToIndex(tab, destination);
                }
            }
        },
        c.WM_LBUTTONUP => {
            window.drag_tab = null;
            if (c.GetCapture() == hwnd) _ = c.ReleaseCapture();
        },
        c.WM_CANCELMODE, c.WM_CAPTURECHANGED => window.drag_tab = null,
        c.WM_NCDESTROY => {
            window.drag_tab = null;
            window.clearTabItemAnnotations();
            window.tab_control = null;
        },
        else => {},
    }
    const result = c.DefSubclassProc(hwnd, message, wparam, lparam);
    // The native UIA SelectionItem proxy may set the common-control selection
    // without emitting TCN_SELCHANGE. Reconcile only after the control commits
    // the message; ordinary application selection is an equality no-op here.
    if (message == c.TCM_SETCURSEL) window.reconcileNativeTabSelection();
    if (message == c.WM_LBUTTONDOWN or message == c.WM_LBUTTONUP) {
        window.focusActive();
    }
    return result;
}

fn reconcileNativeTabSelection(self: *Window) void {
    if (self.tab_control == null or self.closing) return;
    const native_index = c.SendMessageW(
        self.tab_control,
        c.TCM_GETCURSEL,
        0,
        0,
    );
    const previous = self.tabs.active();
    if (!selectNativeTabIndex(*Tab, &self.tabs, native_index)) return;
    self.activateChange(previous, self.tabs.active().?, true);
}

fn selectNativeTabIndex(
    comptime Item: type,
    tabs: *tab_model.Model(Item),
    native_index: c.LRESULT,
) bool {
    if (native_index < 0) return false;
    const index = std.math.cast(usize, native_index) orelse return false;
    if (index >= tabs.count() or tabs.activeIndex() == index) return false;
    return tabs.selectIndex(index);
}

fn tabAtPoint(self: *Window, lparam: c.LPARAM) ?*Tab {
    const index = self.tabIndexAtPoint(lparam) orelse return null;
    if (index >= self.tabs.count()) return null;
    return self.tabs.slice()[index];
}

fn tabIndexAtPoint(self: *Window, lparam: c.LPARAM) ?usize {
    var hit: c.TCHITTESTINFO = .{
        .pt = .{
            .x = signedLowWord(lparam),
            .y = signedHighWord(lparam),
        },
        .flags = 0,
    };
    const result = c.SendMessageW(
        self.tab_control,
        c.TCM_HITTEST,
        0,
        ptrLParam(&hit),
    );
    if (result < 0) return null;
    return @intCast(result);
}

fn applyTabPadding(tab_control: c.HWND, dpi: c.UINT) void {
    const padding_x: u16 = @intCast(@max(1, c.MulDiv(
        6,
        @intCast(dpi),
        c.USER_DEFAULT_SCREEN_DPI,
    )));
    const padding_y: u16 = @intCast(@max(1, c.MulDiv(
        3,
        @intCast(dpi),
        c.USER_DEFAULT_SCREEN_DPI,
    )));
    const padding: u32 = @as(u32, padding_x) | (@as(u32, padding_y) << 16);
    _ = c.SendMessageW(tab_control, c.TCM_SETPADDING, 0, @intCast(padding));
}

fn ptrLParam(pointer: anytype) c.LPARAM {
    return @bitCast(@intFromPtr(pointer));
}

fn signedLowWord(value: c.LPARAM) i16 {
    const bits: usize = @bitCast(value);
    return @bitCast(@as(u16, @truncate(bits)));
}

fn signedHighWord(value: c.LPARAM) i16 {
    const bits: usize = @bitCast(value);
    return @bitCast(@as(u16, @truncate(bits >> 16)));
}

fn win32Extent(value: u32) c.LONG {
    const maximum: u32 = std.math.maxInt(c.LONG) - 65_536;
    return @intCast(@min(value, maximum));
}

const UiaWindowNestedTree = struct {
    tree: Surface.Tree,
    first: *Surface,
    second: *Surface,
    third: *Surface,

    fn init(
        alloc: std.mem.Allocator,
        app: *App,
        window: *Window,
        host_hwnds: [3]c.HWND,
    ) !UiaWindowNestedTree {
        const first = try initUiaWindowTestSurface(
            alloc,
            app,
            window,
            host_hwnds[0],
            "alpha",
        );
        var first_creator_owned = true;
        errdefer if (first_creator_owned) first.unref(alloc);
        const second = try initUiaWindowTestSurface(
            alloc,
            app,
            window,
            host_hwnds[1],
            "beta",
        );
        var second_creator_owned = true;
        errdefer if (second_creator_owned) second.unref(alloc);
        const third = try initUiaWindowTestSurface(
            alloc,
            app,
            window,
            host_hwnds[2],
            "gamma",
        );
        var third_creator_owned = true;
        errdefer if (third_creator_owned) third.unref(alloc);

        var first_tree = try Surface.Tree.init(alloc, first);
        defer first_tree.deinit();
        first.unref(alloc);
        first_creator_owned = false;
        var second_tree = try Surface.Tree.init(alloc, second);
        defer second_tree.deinit();
        second.unref(alloc);
        second_creator_owned = false;
        var third_tree = try Surface.Tree.init(alloc, third);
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
            .second = second,
            .third = third,
        };
    }
};

fn initUiaWindowTestSurface(
    alloc: std.mem.Allocator,
    app: *App,
    window: *Window,
    host_hwnd: c.HWND,
    title: []const u8,
) !*Surface {
    const cursor = native.cursor(native.cursor_ibeam) orelse
        return error.LoadCursorFailed;
    const surface = try alloc.create(Surface);
    surface.* = .{
        .app = app,
        .window = window,
        .host_hwnd = host_hwnd,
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

const NativeTabTestPageProvider = struct {
    const iid_unknown: c.GUID = .{
        .Data1 = 0x00000000,
        .Data2 = 0x0000,
        .Data3 = 0x0000,
        .Data4 = .{ 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
    };
    const iid_simple: c.GUID = .{
        .Data1 = 0xd6dd68d1,
        .Data2 = 0x86fd,
        .Data3 = 0x4332,
        .Data4 = .{ 0x86, 0x66, 0x9a, 0xbe, 0xde, 0xa2, 0xd2, 0x4c },
    };

    simple: c.IRawElementProviderSimple = .{
        .lpVtbl = @constCast(&vtable),
    },
    ref_count: std.atomic.Value(c.ULONG) = .init(1),
    hwnd: c.HWND,
    name: []const u16,

    fn simpleProvider(self: *NativeTabTestPageProvider) *c.IRawElementProviderSimple {
        return &self.simple;
    }

    fn fromInterface(
        this: [*c]c.IRawElementProviderSimple,
    ) *NativeTabTestPageProvider {
        return @fieldParentPtr(
            "simple",
            @as(*c.IRawElementProviderSimple, @ptrCast(this)),
        );
    }

    fn queryInterface(
        this: [*c]c.IRawElementProviderSimple,
        riid: [*c]const c.GUID,
        output: [*c]?*anyopaque,
    ) callconv(.c) c.HRESULT {
        if (output == null) return c.E_POINTER;
        output[0] = null;
        if (riid == null) return c.E_POINTER;
        if (!testGuidEqual(riid, &iid_unknown) and
            !testGuidEqual(riid, &iid_simple)) return c.E_NOINTERFACE;
        output[0] = @ptrCast(this);
        _ = addRef(this);
        return c.S_OK;
    }

    fn addRef(this: [*c]c.IRawElementProviderSimple) callconv(.c) c.ULONG {
        const self = fromInterface(this);
        return self.ref_count.fetchAdd(1, .monotonic) + 1;
    }

    fn release(this: [*c]c.IRawElementProviderSimple) callconv(.c) c.ULONG {
        const self = fromInterface(this);
        const previous = self.ref_count.fetchSub(1, .release);
        std.debug.assert(previous > 0);
        if (previous == 1) _ = self.ref_count.load(.acquire);
        return previous - 1;
    }

    fn getProviderOptions(
        _: [*c]c.IRawElementProviderSimple,
        output: [*c]c.ProviderOptions,
    ) callconv(.c) c.HRESULT {
        if (output == null) return c.E_POINTER;
        output[0] = c.ProviderOptions_ServerSideProvider |
            c.ProviderOptions_UseComThreading;
        return c.S_OK;
    }

    fn getPatternProvider(
        _: [*c]c.IRawElementProviderSimple,
        _: c.PATTERNID,
        output: [*c]?*c.IUnknown,
    ) callconv(.c) c.HRESULT {
        if (output == null) return c.E_POINTER;
        output[0] = null;
        return c.S_OK;
    }

    fn getPropertyValue(
        this: [*c]c.IRawElementProviderSimple,
        property_id: c.PROPERTYID,
        output: [*c]c.VARIANT,
    ) callconv(.c) c.HRESULT {
        if (output == null) return c.E_POINTER;
        output[0] = std.mem.zeroes(c.VARIANT);
        const self = fromInterface(this);
        switch (property_id) {
            c.UIA_ControlTypePropertyId => testSetI4(output, c.UIA_PaneControlTypeId),
            c.UIA_NamePropertyId => return testSetBstr(output, self.name),
            c.UIA_IsControlElementPropertyId,
            c.UIA_IsContentElementPropertyId,
            c.UIA_IsEnabledPropertyId,
            => testSetBool(output, true),
            c.UIA_IsKeyboardFocusablePropertyId,
            c.UIA_HasKeyboardFocusPropertyId,
            => testSetBool(output, false),
            c.UIA_IsOffscreenPropertyId => testSetBool(output, true),
            c.UIA_NativeWindowHandlePropertyId => testSetI4(
                output,
                @bitCast(@as(u32, @truncate(@intFromPtr(self.hwnd)))),
            ),
            else => {},
        }
        return c.S_OK;
    }

    fn getHostProvider(
        this: [*c]c.IRawElementProviderSimple,
        output: [*c]?*c.IRawElementProviderSimple,
    ) callconv(.c) c.HRESULT {
        if (output == null) return c.E_POINTER;
        output[0] = null;
        return c.UiaHostProviderFromHwnd(fromInterface(this).hwnd, output);
    }

    fn wmGetObject(
        self: *NativeTabTestPageProvider,
        wparam: c.WPARAM,
        lparam: c.LPARAM,
    ) ?c.LRESULT {
        if (lparam != c.UiaRootObjectId) return null;
        return c.UiaReturnRawElementProvider(
            self.hwnd,
            wparam,
            lparam,
            &self.simple,
        );
    }

    const vtable: c.IRawElementProviderSimpleVtbl = .{
        .QueryInterface = queryInterface,
        .AddRef = addRef,
        .Release = release,
        .get_ProviderOptions = getProviderOptions,
        .GetPatternProvider = getPatternProvider,
        .GetPropertyValue = getPropertyValue,
        .get_HostRawElementProvider = getHostProvider,
    };
};

fn nativeTabTestPageProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
    subclass_id: c.UINT_PTR,
    ref_data: c.DWORD_PTR,
) callconv(.winapi) c.LRESULT {
    const provider: *NativeTabTestPageProvider = @ptrFromInt(ref_data);
    if (message == c.WM_GETOBJECT) {
        if (provider.wmGetObject(wparam, lparam)) |result| return result;
    } else if (message == c.WM_NCDESTROY) {
        _ = c.UiaReturnRawElementProvider(hwnd, 0, 0, null);
        _ = c.RemoveWindowSubclass(hwnd, nativeTabTestPageProc, subclass_id);
    }
    return c.DefSubclassProc(hwnd, message, wparam, lparam);
}

fn testSetBool(output: [*c]c.VARIANT, value: bool) void {
    output[0].unnamed_0.unnamed_0.vt = c.VT_BOOL;
    output[0].unnamed_0.unnamed_0.unnamed_0.boolVal = if (value)
        c.VARIANT_TRUE
    else
        c.VARIANT_FALSE;
}

fn testSetI4(output: [*c]c.VARIANT, value: c.LONG) void {
    output[0].unnamed_0.unnamed_0.vt = c.VT_I4;
    output[0].unnamed_0.unnamed_0.unnamed_0.lVal = value;
}

fn testSetBstr(output: [*c]c.VARIANT, value: []const u16) c.HRESULT {
    const result = c.SysAllocStringLen(
        if (value.len == 0) null else value.ptr,
        @intCast(value.len),
    );
    if (result == null) return c.E_OUTOFMEMORY;
    output[0].unnamed_0.unnamed_0.vt = c.VT_BSTR;
    output[0].unnamed_0.unnamed_0.unnamed_0.bstrVal = result;
    return c.S_OK;
}

fn testGuidEqual(a: [*c]const c.GUID, b: *const c.GUID) bool {
    return std.mem.eql(u8, std.mem.asBytes(&a[0]), std.mem.asBytes(b));
}

const NativeTabSelectionProbe = struct {
    tabs: tab_model.Model(*const u8) = .{},
    selected_page: usize = 0,
    transitions: usize = 0,
};

fn nativeTabSelectionProbeProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
    subclass_id: c.UINT_PTR,
    ref_data: c.DWORD_PTR,
) callconv(.winapi) c.LRESULT {
    const probe: *NativeTabSelectionProbe = @ptrFromInt(ref_data);
    const result = c.DefSubclassProc(hwnd, message, wparam, lparam);
    if (message == c.TCM_SETCURSEL) {
        const native_index = c.SendMessageW(hwnd, c.TCM_GETCURSEL, 0, 0);
        if (selectNativeTabIndex(*const u8, &probe.tabs, native_index)) {
            probe.selected_page = probe.tabs.activeIndex().?;
            probe.transitions += 1;
        }
    } else if (message == c.WM_NCDESTROY) {
        _ = c.RemoveWindowSubclass(
            hwnd,
            nativeTabSelectionProbeProc,
            subclass_id,
        );
    }
    return result;
}

inline fn uiaCall(
    object: anytype,
    comptime method: []const u8,
    args: anytype,
) @TypeOf(@call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args)) {
    @setEvalBranchQuota(10_000);
    return @call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args);
}

fn expectUiaElementsEqual(
    automation: *c.IUIAutomation,
    actual: *c.IUIAutomationElement,
    expected: *c.IUIAutomationElement,
    equal: bool,
) !void {
    var result: c.BOOL = 0;
    try std.testing.expectEqual(c.S_OK, uiaCall(automation, "CompareElements", .{
        actual,
        expected,
        &result,
    }));
    try std.testing.expectEqual(equal, result != 0);
}

fn expectUiaControllerFor(
    automation: *c.IUIAutomation,
    item: *c.IUIAutomationElement,
    expected_page: *c.IUIAutomationElement,
) !void {
    var relation: ?*c.IUIAutomationElementArray = null;
    try std.testing.expectEqual(c.S_OK, uiaCall(
        item,
        "get_CurrentControllerFor",
        .{&relation},
    ));
    try std.testing.expect(relation != null);
    defer _ = uiaCall(relation.?, "Release", .{});

    var length: c.INT = 0;
    try std.testing.expectEqual(c.S_OK, uiaCall(
        relation.?,
        "get_Length",
        .{&length},
    ));
    try std.testing.expectEqual(@as(c.INT, 1), length);

    var page: ?*c.IUIAutomationElement = null;
    try std.testing.expectEqual(c.S_OK, uiaCall(
        relation.?,
        "GetElement",
        .{ 0, &page },
    ));
    try std.testing.expect(page != null);
    defer _ = uiaCall(page.?, "Release", .{});
    try expectUiaElementsEqual(automation, page.?, expected_page, true);
}

fn expectUiaRawParent(
    automation: *c.IUIAutomation,
    walker: *c.IUIAutomationTreeWalker,
    child: *c.IUIAutomationElement,
    expected_parent: *c.IUIAutomationElement,
) !void {
    var parent: ?*c.IUIAutomationElement = null;
    try std.testing.expectEqual(c.S_OK, uiaCall(
        walker,
        "GetParentElement",
        .{ child, &parent },
    ));
    try std.testing.expect(parent != null);
    defer _ = uiaCall(parent.?, "Release", .{});
    try expectUiaElementsEqual(automation, parent.?, expected_parent, true);
}

const NativeTabWinEventRecord = struct {
    count: usize = 0,
    hwnd: c.HWND = null,
    object_id: c.LONG = 0,
    child_id: c.LONG = 0,
};

threadlocal var native_tab_win_event_record: ?*NativeTabWinEventRecord = null;

fn nativeTabWinEventProc(
    _: c.HWINEVENTHOOK,
    event: c.DWORD,
    hwnd: c.HWND,
    object_id: c.LONG,
    child_id: c.LONG,
    _: c.DWORD,
    _: c.DWORD,
) callconv(.winapi) void {
    if (event != c.EVENT_OBJECT_SELECTION) return;
    const record = native_tab_win_event_record orelse return;
    record.count += 1;
    record.hwnd = hwnd;
    record.object_id = object_id;
    record.child_id = child_id;
}

fn pumpNativeTabWinEvent(
    record: *const NativeTabWinEventRecord,
    pending_quit: *?c.INT,
    timeout_ms: c.DWORD,
) bool {
    const Fixtures = @import("UiaTestFixtures.zig");
    const deadline = c.GetTickCount64() + timeout_ms;
    while (record.count == 0) {
        if (!Fixtures.pumpMessageBatch(deadline, pending_quit)) return false;
        if (record.count != 0) break;
        const now = c.GetTickCount64();
        if (now > deadline) return false;
        _ = c.MsgWaitForMultipleObjectsEx(
            0,
            null,
            @intCast(@min(deadline - now, 50)),
            c.QS_ALLINPUT,
            c.MWMO_INPUTAVAILABLE,
        );
    }
    return c.GetTickCount64() <= deadline;
}

test "UIA chrome event pane refresh never signals native tab selection" {
    const testing = std.testing;

    try testing.expectEqual(
        NativeTabAccessibilitySignal.selection,
        nativeTabAccessibilitySignal(.selection).?,
    );
    try testing.expectEqual(
        NativeTabAccessibilitySignal.state,
        nativeTabAccessibilitySignal(.state).?,
    );
    try testing.expectEqual(null, nativeTabAccessibilitySignal(.pane));
}

test "SysTabControl32 UIA preserves native selection and page relations" {
    @setEvalBranchQuota(10_000);
    const testing = std.testing;
    const Fixtures = @import("UiaTestFixtures.zig");

    var apartment = try Fixtures.ComApartment.init(.require_sta);
    defer apartment.deinit();
    var pending_quit: Fixtures.PendingQuit = .{};
    defer pending_quit.deinit();
    var parent = try Fixtures.HiddenWindow.init();
    defer parent.deinit();
    try parent.expectNotForeground();

    var controls: c.INITCOMMONCONTROLSEX = .{
        .dwSize = @sizeOf(c.INITCOMMONCONTROLSEX),
        .dwICC = c.ICC_TAB_CLASSES,
    };
    try testing.expect(c.InitCommonControlsEx(&controls) != 0);

    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const tab_control = c.CreateWindowExW(
        0,
        native.tab_control_class_name,
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN |
            c.TCS_FOCUSNEVER,
        0,
        0,
        480,
        240,
        parent.hwnd,
        null,
        instance,
        null,
    ) orelse return error.CreateTestTabControlFailed;
    defer _ = c.DestroyWindow(tab_control);

    const static_class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const first_page = c.CreateWindowExW(
        c.WS_EX_NOACTIVATE,
        static_class,
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN,
        0,
        24,
        480,
        216,
        parent.hwnd,
        null,
        instance,
        null,
    ) orelse return error.CreateFirstTestTabPageFailed;
    defer _ = c.DestroyWindow(first_page);
    const second_page = c.CreateWindowExW(
        c.WS_EX_NOACTIVATE,
        static_class,
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN,
        0,
        24,
        480,
        216,
        parent.hwnd,
        null,
        instance,
        null,
    ) orelse return error.CreateSecondTestTabPageFailed;
    defer _ = c.DestroyWindow(second_page);

    const first_title = std.unicode.utf8ToUtf16LeStringLiteral("alpha 日本語");
    const second_title = std.unicode.utf8ToUtf16LeStringLiteral("beta Ελληνικά");
    var first_item: c.TCITEMW = std.mem.zeroes(c.TCITEMW);
    first_item.mask = c.TCIF_TEXT;
    first_item.pszText = @constCast(first_title);
    var second_item: c.TCITEMW = std.mem.zeroes(c.TCITEMW);
    second_item.mask = c.TCIF_TEXT;
    second_item.pszText = @constCast(second_title);
    try testing.expect(c.SendMessageW(
        tab_control,
        c.TCM_INSERTITEMW,
        0,
        ptrLParam(&first_item),
    ) >= 0);
    try testing.expect(c.SendMessageW(
        tab_control,
        c.TCM_INSERTITEMW,
        1,
        ptrLParam(&second_item),
    ) >= 0);
    try testing.expectEqual(
        @as(c.LRESULT, 0),
        c.SendMessageW(tab_control, c.TCM_SETCURSEL, 0, 0),
    );

    const model_items = [_]u8{ 1, 2 };
    var selection_probe: NativeTabSelectionProbe = .{};
    defer selection_probe.tabs.deinit(testing.allocator);
    _ = try selection_probe.tabs.insert(
        testing.allocator,
        0,
        &model_items[0],
        true,
    );
    _ = try selection_probe.tabs.insert(
        testing.allocator,
        1,
        &model_items[1],
        false,
    );
    try testing.expect(c.SetWindowSubclass(
        tab_control,
        nativeTabSelectionProbeProc,
        701,
        @intFromPtr(&selection_probe),
    ) != 0);
    defer _ = c.RemoveWindowSubclass(
        tab_control,
        nativeTabSelectionProbeProc,
        701,
    );

    var first_provider: NativeTabTestPageProvider = .{
        .hwnd = first_page,
        .name = std.unicode.utf8ToUtf16LeStringLiteral("First terminal page"),
    };
    var second_provider: NativeTabTestPageProvider = .{
        .hwnd = second_page,
        .name = std.unicode.utf8ToUtf16LeStringLiteral("Second terminal page"),
    };
    try testing.expect(c.SetWindowSubclass(
        first_page,
        nativeTabTestPageProc,
        702,
        @intFromPtr(&first_provider),
    ) != 0);
    defer _ = c.RemoveWindowSubclass(first_page, nativeTabTestPageProc, 702);
    try testing.expect(c.SetWindowSubclass(
        second_page,
        nativeTabTestPageProc,
        703,
        @intFromPtr(&second_provider),
    ) != 0);
    defer _ = c.RemoveWindowSubclass(second_page, nativeTabTestPageProc, 703);

    var accessibility: Accessibility = .{};
    try accessibility.init();
    defer accessibility.deinit();
    const first_target = try Accessibility.Target.tabItem(tab_control, 0);
    const second_target = try Accessibility.Target.tabItem(tab_control, 1);
    var providers_cleaned = false;
    defer if (!providers_cleaned) {
        accessibility.clearTarget(first_target);
        accessibility.clearTarget(second_target);
        _ = c.UiaDisconnectProvider(first_provider.simpleProvider());
        _ = c.UiaDisconnectProvider(second_provider.simpleProvider());
        _ = NativeTabTestPageProvider.release(first_provider.simpleProvider());
        _ = NativeTabTestPageProvider.release(second_provider.simpleProvider());
    };

    const first_accessible_name = "Tab 1 of 2: alpha 日本語";
    const second_accessible_name = "Tab 2 of 2: beta Ελληνικά";
    try accessibility.setNameTarget(
        testing.allocator,
        first_target,
        first_accessible_name,
    );
    try accessibility.setNameTarget(
        testing.allocator,
        second_target,
        second_accessible_name,
    );
    const controller_for_mode = try accessibility.setControllerFor(
        testing.allocator,
        first_target,
        first_provider.simpleProvider(),
    );
    try testing.expect(controller_for_mode != .unavailable);
    try testing.expectEqual(
        controller_for_mode,
        try accessibility.setControllerFor(
            testing.allocator,
            second_target,
            second_provider.simpleProvider(),
        ),
    );
    try testing.expectEqual(
        @as(c.ULONG, 2),
        first_provider.ref_count.load(.acquire),
    );
    try testing.expectEqual(
        @as(c.ULONG, 2),
        second_provider.ref_count.load(.acquire),
    );

    // The legacy event behind UIA must identify the actual second native
    // TabItem child. A zero/self ID would incorrectly report the tab control.
    {
        var selection_event: NativeTabWinEventRecord = .{};
        native_tab_win_event_record = &selection_event;
        defer native_tab_win_event_record = null;
        const selection_hook = c.SetWinEventHook(
            c.EVENT_OBJECT_SELECTION,
            c.EVENT_OBJECT_SELECTION,
            null,
            nativeTabWinEventProc,
            c.GetCurrentProcessId(),
            c.GetCurrentThreadId(),
            c.WINEVENT_OUTOFCONTEXT,
        ) orelse return error.SetNativeTabWinEventHookFailed;
        defer _ = c.UnhookWinEvent(selection_hook);
        Accessibility.notifySelectionTarget(second_target);
        try parent.expectNotForeground();
        try testing.expect(pumpNativeTabWinEvent(
            &selection_event,
            &pending_quit.code,
            1_000,
        ));
        try testing.expectEqual(@as(usize, 1), selection_event.count);
        try testing.expectEqual(tab_control, selection_event.hwnd);
        try testing.expectEqual(c.OBJID_CLIENT, selection_event.object_id);
        try testing.expectEqual(@as(c.LONG, 2), selection_event.child_id);
    }

    {
        var automation_client = try Fixtures.AutomationClient.init();
        defer automation_client.deinit();
        const automation = automation_client.interface;

        var parent_element: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, uiaCall(automation, "ElementFromHandle", .{
            parent.hwnd,
            &parent_element,
        }));
        try testing.expect(parent_element != null);
        defer _ = uiaCall(parent_element.?, "Release", .{});
        var tab_element: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, uiaCall(automation, "ElementFromHandle", .{
            tab_control,
            &tab_element,
        }));
        try testing.expect(tab_element != null);
        defer _ = uiaCall(tab_element.?, "Release", .{});
        var first_page_element: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, uiaCall(automation, "ElementFromHandle", .{
            first_page,
            &first_page_element,
        }));
        try testing.expect(first_page_element != null);
        defer _ = uiaCall(first_page_element.?, "Release", .{});
        var second_page_element: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, uiaCall(automation, "ElementFromHandle", .{
            second_page,
            &second_page_element,
        }));
        try testing.expect(second_page_element != null);
        defer _ = uiaCall(second_page_element.?, "Release", .{});

        var tab_type: c.CONTROLTYPEID = 0;
        try testing.expectEqual(c.S_OK, uiaCall(
            tab_element.?,
            "get_CurrentControlType",
            .{&tab_type},
        ));
        try testing.expectEqual(c.UIA_TabControlTypeId, tab_type);

        var control_walker: ?*c.IUIAutomationTreeWalker = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            automation,
            "get_ControlViewWalker",
            .{&control_walker},
        ));
        try testing.expect(control_walker != null);
        defer _ = uiaCall(control_walker.?, "Release", .{});
        var first_tab_item: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            control_walker.?,
            "GetFirstChildElement",
            .{ tab_element.?, &first_tab_item },
        ));
        try testing.expect(first_tab_item != null);
        defer _ = uiaCall(first_tab_item.?, "Release", .{});
        var second_tab_item: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            control_walker.?,
            "GetNextSiblingElement",
            .{ first_tab_item.?, &second_tab_item },
        ));
        try testing.expect(second_tab_item != null);
        defer _ = uiaCall(second_tab_item.?, "Release", .{});
        var no_third_item: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            control_walker.?,
            "GetNextSiblingElement",
            .{ second_tab_item.?, &no_third_item },
        ));
        try testing.expect(no_third_item == null);

        for ([_]*c.IUIAutomationElement{
            first_tab_item.?,
            second_tab_item.?,
        }) |item| {
            var item_type: c.CONTROLTYPEID = 0;
            try testing.expectEqual(c.S_OK, uiaCall(
                item,
                "get_CurrentControlType",
                .{&item_type},
            ));
            try testing.expectEqual(c.UIA_TabItemControlTypeId, item_type);
            var invoke: ?*c.IUnknown = null;
            const invoke_hr = uiaCall(item, "GetCurrentPattern", .{
                c.UIA_InvokePatternId,
                &invoke,
            });
            try testing.expect(invoke_hr >= 0);
            try testing.expect(invoke == null);
        }

        var first_name: c.BSTR = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            first_tab_item.?,
            "get_CurrentName",
            .{&first_name},
        ));
        defer c.SysFreeString(first_name);
        try testing.expectEqualSlices(
            u16,
            std.unicode.utf8ToUtf16LeStringLiteral(first_accessible_name),
            first_name[0..c.SysStringLen(first_name)],
        );
        var second_name: c.BSTR = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            second_tab_item.?,
            "get_CurrentName",
            .{&second_name},
        ));
        defer c.SysFreeString(second_name);
        try testing.expectEqualSlices(
            u16,
            std.unicode.utf8ToUtf16LeStringLiteral(second_accessible_name),
            second_name[0..c.SysStringLen(second_name)],
        );

        var selection_unknown: ?*c.IUnknown = null;
        try testing.expectEqual(c.S_OK, uiaCall(tab_element.?, "GetCurrentPattern", .{
            c.UIA_SelectionPatternId,
            &selection_unknown,
        }));
        try testing.expect(selection_unknown != null);
        const selection: *c.IUIAutomationSelectionPattern = @ptrCast(
            @alignCast(selection_unknown.?),
        );
        defer _ = uiaCall(selection, "Release", .{});
        var can_select_multiple: c.BOOL = 1;
        var selection_required: c.BOOL = 0;
        try testing.expectEqual(c.S_OK, uiaCall(
            selection,
            "get_CurrentCanSelectMultiple",
            .{&can_select_multiple},
        ));
        try testing.expectEqual(@as(c.BOOL, 0), can_select_multiple);
        try testing.expectEqual(c.S_OK, uiaCall(
            selection,
            "get_CurrentIsSelectionRequired",
            .{&selection_required},
        ));
        try testing.expect(selection_required != 0);

        var first_item_unknown: ?*c.IUnknown = null;
        var second_item_unknown: ?*c.IUnknown = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            first_tab_item.?,
            "GetCurrentPattern",
            .{ c.UIA_SelectionItemPatternId, &first_item_unknown },
        ));
        try testing.expectEqual(c.S_OK, uiaCall(
            second_tab_item.?,
            "GetCurrentPattern",
            .{ c.UIA_SelectionItemPatternId, &second_item_unknown },
        ));
        try testing.expect(first_item_unknown != null);
        try testing.expect(second_item_unknown != null);
        const first_selection_item: *c.IUIAutomationSelectionItemPattern =
            @ptrCast(@alignCast(first_item_unknown.?));
        defer _ = uiaCall(first_selection_item, "Release", .{});
        const second_selection_item: *c.IUIAutomationSelectionItemPattern =
            @ptrCast(@alignCast(second_item_unknown.?));
        defer _ = uiaCall(second_selection_item, "Release", .{});

        var first_selected: c.BOOL = 0;
        var second_selected: c.BOOL = 1;
        try testing.expectEqual(c.S_OK, uiaCall(
            first_selection_item,
            "get_CurrentIsSelected",
            .{&first_selected},
        ));
        try testing.expectEqual(c.S_OK, uiaCall(
            second_selection_item,
            "get_CurrentIsSelected",
            .{&second_selected},
        ));
        try testing.expect(first_selected != 0);
        try testing.expectEqual(@as(c.BOOL, 0), second_selected);

        var selection_container: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            second_selection_item,
            "get_CurrentSelectionContainer",
            .{&selection_container},
        ));
        try testing.expect(selection_container != null);
        defer _ = uiaCall(selection_container.?, "Release", .{});
        var elements_equal: c.BOOL = 0;
        try testing.expectEqual(c.S_OK, uiaCall(automation, "CompareElements", .{
            selection_container.?,
            tab_element.?,
            &elements_equal,
        }));
        try testing.expect(elements_equal != 0);

        var selected_items: ?*c.IUIAutomationElementArray = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            selection,
            "GetCurrentSelection",
            .{&selected_items},
        ));
        try testing.expect(selected_items != null);
        var selected_length: c.INT = 0;
        try testing.expectEqual(c.S_OK, uiaCall(
            selected_items.?,
            "get_Length",
            .{&selected_length},
        ));
        try testing.expectEqual(@as(c.INT, 1), selected_length);
        var selected_element: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            selected_items.?,
            "GetElement",
            .{ 0, &selected_element },
        ));
        try testing.expect(selected_element != null);
        elements_equal = 0;
        try testing.expectEqual(c.S_OK, uiaCall(automation, "CompareElements", .{
            selected_element.?,
            first_tab_item.?,
            &elements_equal,
        }));
        try testing.expect(elements_equal != 0);
        _ = uiaCall(selected_element.?, "Release", .{});
        _ = uiaCall(selected_items.?, "Release", .{});

        try expectUiaControllerFor(
            automation,
            first_tab_item.?,
            first_page_element.?,
        );
        try expectUiaControllerFor(
            automation,
            second_tab_item.?,
            second_page_element.?,
        );

        var raw_walker: ?*c.IUIAutomationTreeWalker = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            automation,
            "get_RawViewWalker",
            .{&raw_walker},
        ));
        try testing.expect(raw_walker != null);
        defer _ = uiaCall(raw_walker.?, "Release", .{});
        try expectUiaRawParent(
            automation,
            raw_walker.?,
            tab_element.?,
            parent_element.?,
        );
        try expectUiaRawParent(
            automation,
            raw_walker.?,
            first_page_element.?,
            parent_element.?,
        );
        try expectUiaRawParent(
            automation,
            raw_walker.?,
            second_page_element.?,
            parent_element.?,
        );
        try expectUiaRawParent(
            automation,
            raw_walker.?,
            first_tab_item.?,
            tab_element.?,
        );
        try expectUiaRawParent(
            automation,
            raw_walker.?,
            second_tab_item.?,
            tab_element.?,
        );
        try expectUiaElementsEqual(
            automation,
            first_page_element.?,
            first_tab_item.?,
            false,
        );
        try expectUiaElementsEqual(
            automation,
            second_page_element.?,
            second_tab_item.?,
            false,
        );

        try testing.expectEqual(c.S_OK, uiaCall(second_selection_item, "Select", .{}));
        try parent.expectNotForeground();
        try testing.expectEqual(@as(c.LRESULT, 1), c.SendMessageW(
            tab_control,
            c.TCM_GETCURSEL,
            0,
            0,
        ));
        try testing.expectEqual(@as(usize, 1), selection_probe.selected_page);
        try testing.expectEqual(@as(usize, 1), selection_probe.transitions);

        first_selected = 1;
        second_selected = 0;
        try testing.expectEqual(c.S_OK, uiaCall(
            first_selection_item,
            "get_CurrentIsSelected",
            .{&first_selected},
        ));
        try testing.expectEqual(c.S_OK, uiaCall(
            second_selection_item,
            "get_CurrentIsSelected",
            .{&second_selected},
        ));
        try testing.expectEqual(@as(c.BOOL, 0), first_selected);
        try testing.expect(second_selected != 0);

        selected_items = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            selection,
            "GetCurrentSelection",
            .{&selected_items},
        ));
        try testing.expect(selected_items != null);
        selected_element = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            selected_items.?,
            "GetElement",
            .{ 0, &selected_element },
        ));
        try testing.expect(selected_element != null);
        elements_equal = 0;
        try testing.expectEqual(c.S_OK, uiaCall(automation, "CompareElements", .{
            selected_element.?,
            second_tab_item.?,
            &elements_equal,
        }));
        try testing.expect(elements_equal != 0);
        _ = uiaCall(selected_element.?, "Release", .{});
        _ = uiaCall(selected_items.?, "Release", .{});

        try testing.expectEqual(c.S_OK, uiaCall(second_selection_item, "Select", .{}));
        try parent.expectNotForeground();
        try testing.expectEqual(@as(usize, 1), selection_probe.transitions);
        _ = c.SendMessageW(tab_control, c.TCM_SETCURSEL, 1, 0);
        try testing.expectEqual(@as(usize, 1), selection_probe.transitions);
    }

    // Clear every child annotation before native indices shift. The server
    // registration owns exactly one page-provider reference and releases it
    // independently of the local SAFEARRAY/VARIANT data already destroyed by
    // setControllerFor.
    const first_before_reorder_clear = first_provider.ref_count.load(.acquire);
    const second_before_reorder_clear = second_provider.ref_count.load(.acquire);
    accessibility.clearControllerFor(first_target);
    accessibility.clearControllerFor(second_target);
    try testing.expectEqual(
        first_before_reorder_clear - 1,
        first_provider.ref_count.load(.acquire),
    );
    try testing.expectEqual(
        second_before_reorder_clear - 1,
        second_provider.ref_count.load(.acquire),
    );
    accessibility.clearTarget(first_target);
    accessibility.clearTarget(second_target);
    try testing.expect(c.SendMessageW(
        tab_control,
        c.TCM_DELETEALLITEMS,
        0,
        0,
    ) != 0);
    try testing.expect(c.SendMessageW(
        tab_control,
        c.TCM_INSERTITEMW,
        0,
        ptrLParam(&second_item),
    ) >= 0);
    try testing.expect(c.SendMessageW(
        tab_control,
        c.TCM_INSERTITEMW,
        1,
        ptrLParam(&first_item),
    ) >= 0);
    try testing.expect(selection_probe.tabs.move(&model_items[1], -1));
    _ = c.SendMessageW(tab_control, c.TCM_SETCURSEL, 0, 0);
    try testing.expectEqual(@as(usize, 0), selection_probe.tabs.activeIndex().?);
    try testing.expectEqual(@as(usize, 1), selection_probe.transitions);

    const reordered_first_name = "Tab 1 of 2: beta Ελληνικά";
    const reordered_second_name = "Tab 2 of 2: alpha 日本語";
    try accessibility.setNameTarget(
        testing.allocator,
        first_target,
        reordered_first_name,
    );
    try accessibility.setNameTarget(
        testing.allocator,
        second_target,
        reordered_second_name,
    );
    try testing.expectEqual(
        controller_for_mode,
        try accessibility.setControllerFor(
            testing.allocator,
            first_target,
            second_provider.simpleProvider(),
        ),
    );
    try testing.expectEqual(
        controller_for_mode,
        try accessibility.setControllerFor(
            testing.allocator,
            second_target,
            first_provider.simpleProvider(),
        ),
    );
    try testing.expectEqual(
        @as(c.ULONG, 2),
        first_provider.ref_count.load(.acquire),
    );
    try testing.expectEqual(
        @as(c.ULONG, 2),
        second_provider.ref_count.load(.acquire),
    );

    // A fresh client must observe the new index-to-page mapping, never a stale
    // relation retained from the pre-reorder child identity.
    {
        var automation_client = try Fixtures.AutomationClient.init();
        defer automation_client.deinit();
        const automation = automation_client.interface;
        var tab_element: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, uiaCall(automation, "ElementFromHandle", .{
            tab_control,
            &tab_element,
        }));
        try testing.expect(tab_element != null);
        defer _ = uiaCall(tab_element.?, "Release", .{});
        var first_page_element: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, uiaCall(automation, "ElementFromHandle", .{
            first_page,
            &first_page_element,
        }));
        try testing.expect(first_page_element != null);
        defer _ = uiaCall(first_page_element.?, "Release", .{});
        var second_page_element: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, uiaCall(automation, "ElementFromHandle", .{
            second_page,
            &second_page_element,
        }));
        try testing.expect(second_page_element != null);
        defer _ = uiaCall(second_page_element.?, "Release", .{});
        var walker: ?*c.IUIAutomationTreeWalker = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            automation,
            "get_ControlViewWalker",
            .{&walker},
        ));
        try testing.expect(walker != null);
        defer _ = uiaCall(walker.?, "Release", .{});
        var reordered_first_item: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            walker.?,
            "GetFirstChildElement",
            .{ tab_element.?, &reordered_first_item },
        ));
        try testing.expect(reordered_first_item != null);
        defer _ = uiaCall(reordered_first_item.?, "Release", .{});
        var reordered_second_item: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            walker.?,
            "GetNextSiblingElement",
            .{ reordered_first_item.?, &reordered_second_item },
        ));
        try testing.expect(reordered_second_item != null);
        defer _ = uiaCall(reordered_second_item.?, "Release", .{});

        var first_name: c.BSTR = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            reordered_first_item.?,
            "get_CurrentName",
            .{&first_name},
        ));
        defer c.SysFreeString(first_name);
        try testing.expectEqualSlices(
            u16,
            std.unicode.utf8ToUtf16LeStringLiteral(reordered_first_name),
            first_name[0..c.SysStringLen(first_name)],
        );
        var second_name: c.BSTR = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            reordered_second_item.?,
            "get_CurrentName",
            .{&second_name},
        ));
        defer c.SysFreeString(second_name);
        try testing.expectEqualSlices(
            u16,
            std.unicode.utf8ToUtf16LeStringLiteral(reordered_second_name),
            second_name[0..c.SysStringLen(second_name)],
        );

        try expectUiaControllerFor(
            automation,
            reordered_first_item.?,
            second_page_element.?,
        );
        try expectUiaControllerFor(
            automation,
            reordered_second_item.?,
            first_page_element.?,
        );
        try parent.expectNotForeground();
    }

    const first_before_clear = first_provider.ref_count.load(.acquire);
    const second_before_clear = second_provider.ref_count.load(.acquire);
    accessibility.clearControllerFor(first_target);
    accessibility.clearControllerFor(second_target);
    try testing.expectEqual(
        first_before_clear - 1,
        first_provider.ref_count.load(.acquire),
    );
    try testing.expectEqual(
        second_before_clear - 1,
        second_provider.ref_count.load(.acquire),
    );
    accessibility.clearTarget(first_target);
    accessibility.clearTarget(second_target);
    try testing.expectEqual(
        c.S_OK,
        c.UiaDisconnectProvider(first_provider.simpleProvider()),
    );
    try testing.expectEqual(
        c.S_OK,
        c.UiaDisconnectProvider(second_provider.simpleProvider()),
    );
    try testing.expectEqual(
        @as(c.ULONG, 1),
        first_provider.ref_count.load(.acquire),
    );
    try testing.expectEqual(
        @as(c.ULONG, 1),
        second_provider.ref_count.load(.acquire),
    );
    try testing.expectEqual(
        @as(c.ULONG, 0),
        NativeTabTestPageProvider.release(first_provider.simpleProvider()),
    );
    try testing.expectEqual(
        @as(c.ULONG, 0),
        NativeTabTestPageProvider.release(second_provider.simpleProvider()),
    );
    providers_cleaned = true;
    try parent.expectNotForeground();
}

test "Win32 UIA production adapters validate focus divider and recovery state" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const CoreApp = @import("../../App.zig");
    const SplitLayout = @import("SplitLayout.zig");
    const Fixtures = @import("UiaTestFixtures.zig");

    var page = try Fixtures.HiddenWindow.init();
    defer page.deinit();
    var first_host = try Fixtures.HiddenWindow.init();
    defer first_host.deinit();
    var second_host = try Fixtures.HiddenWindow.init();
    defer second_host.deinit();
    var third_host = try Fixtures.HiddenWindow.init();
    defer third_host.deinit();

    var core_app: CoreApp = undefined;
    core_app.alloc = alloc;
    var app: App = undefined;
    app.core_app = &core_app;
    app.accessibility = .{};
    var window: Window = .{ .app = &app };
    var nested = try UiaWindowNestedTree.init(
        alloc,
        &app,
        &window,
        .{ first_host.hwnd, second_host.hwnd, third_host.hwnd },
    );
    var tab: Tab = .{
        .window = &window,
        .title_alloc = alloc,
        .hwnd = page.hwnd,
        .tree = nested.tree,
        .active_surface = nested.first,
        .structure_generation = 10,
        .initialized = true,
    };
    nested.tree = .empty;
    defer {
        if (tab.split_layout) |*layout_| layout_.deinit(alloc);
        tab.split_layout = null;
        tab.initialized = false;
        tab.hwnd = null;
        tab.tree.deinit();
        tab.tree = .empty;
    }
    var selected_dummy: Tab = .{
        .window = &window,
        .title_alloc = alloc,
    };
    var foreign_tab: Tab = undefined;
    _ = try window.tabs.insert(alloc, 0, &selected_dummy, true);
    _ = try window.tabs.insert(alloc, 1, &tab, false);
    defer window.tabs.deinit(alloc);

    try testing.expectEqual(
        uia_e_element_not_available,
        window.uiaFocusPane(&tab, 0),
    );
    try testing.expectEqual(
        uia_e_element_not_available,
        window.uiaFocusPane(&foreign_tab, nested.first.accessibility_id),
    );
    nested.first.closing = true;
    try testing.expectEqual(
        uia_e_element_not_available,
        window.uiaFocusPane(&tab, nested.first.accessibility_id),
    );
    nested.first.closing = false;
    const first_host_hwnd = nested.first.host_hwnd;
    nested.first.host_hwnd = null;
    try testing.expectEqual(
        uia_e_element_not_available,
        window.uiaFocusPane(&tab, nested.first.accessibility_id),
    );
    nested.first.host_hwnd = first_host_hwnd;
    window.closing = true;
    try testing.expectEqual(
        uia_e_element_not_available,
        window.uiaFocusPane(&tab, nested.first.accessibility_id),
    );
    window.closing = false;

    const second_handle = tab.handleForSurface(nested.second).?;
    const first_handle = tab.handleForSurface(nested.first).?;
    tab.tree.zoomed = second_handle;
    tab.split_layout = try SplitLayout.project(
        Surface.Tree,
        alloc,
        &tab.tree,
        .{ .width = 320, .height = 180 },
        4,
    );
    const inactive_generation = tab.structure_generation;
    switch (window.planUiaFocusPane(&tab, nested.first.accessibility_id)) {
        .select => |surface| try testing.expectEqual(nested.first, surface),
        else => return error.UnexpectedInactivePaneFocusPlan,
    }
    try testing.expectEqual(null, tab.split_layout);
    try testing.expectEqual(first_handle, tab.tree.zoomed.?);
    try testing.expectEqual(inactive_generation + 1, tab.structure_generation);

    try testing.expect(window.tabs.selectIndex(1));
    tab.tree.zoomed = second_handle;
    tab.split_layout = try SplitLayout.project(
        Surface.Tree,
        alloc,
        &tab.tree,
        .{ .width = 320, .height = 180 },
        4,
    );
    const active_generation = tab.structure_generation;
    switch (window.planUiaFocusPane(&tab, nested.first.accessibility_id)) {
        .commit_active_zoom => |surface| try testing.expectEqual(nested.first, surface),
        else => return error.UnexpectedActivePaneFocusPlan,
    }
    try testing.expectEqual(null, tab.split_layout);
    try testing.expectEqual(first_handle, tab.tree.zoomed.?);
    try testing.expectEqual(active_generation + 1, tab.structure_generation);

    const stale_divider_key: UiaChromeProvider.DividerActionKey = .{
        .generation = 99,
        .divider_id = 88,
        .handle_index = 77,
        .structural_orientation = .horizontal,
    };
    try testing.expectEqual(
        uia_e_element_not_available,
        window.uiaMoveDivider(&tab, stale_divider_key, 10, 20),
    );
    try testing.expectEqual(
        uia_e_element_not_available,
        uiaDividerErrorResult(error.ElementUnavailable),
    );
    try testing.expectEqual(
        c.E_INVALIDARG,
        uiaDividerErrorResult(error.InvalidArgument),
    );
    try testing.expectEqual(c.E_FAIL, uiaDividerErrorResult(error.SystemFailure));

    window.tab_relations_current = true;
    window.tabPageProviderWillDetach(&tab);
    try testing.expect(!window.tab_relations_current);
    window.tab_relations_current = true;
    window.tabPageProviderDidRecover(&foreign_tab);
    try testing.expect(window.tab_relations_current);
    window.tabPageProviderDidRecover(&tab);
    try testing.expect(!window.tab_relations_current);

    var unknown_surface: Surface = undefined;
    tab.uia_chrome_recovery_pending = false;
    window.surfaceHostDestroyed(&unknown_surface);
    try testing.expect(!tab.uia_chrome_recovery_pending);
    window.surfaceHostDestroyed(nested.first);
    try testing.expect(tab.uia_chrome_recovery_pending);
    tab.detachUiaChromeProvider();
    try testing.expect(!tab.uia_chrome_recovery_pending);

    try page.expectNotForeground();
    try first_host.expectNotForeground();
    try second_host.expectNotForeground();
    try third_host.expectNotForeground();
}

test "Win32 UIA production host annotations follow recursive pane order" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const CoreApp = @import("../../App.zig");
    const Fixtures = @import("UiaTestFixtures.zig");

    var apartment = try Fixtures.ComApartment.init(.require_sta);
    defer apartment.deinit();
    var owner = try Fixtures.HiddenWindow.init();
    defer owner.deinit();
    var tab_control = try Fixtures.HiddenWindow.init();
    defer tab_control.deinit();
    var page = try Fixtures.HiddenWindow.init();
    defer page.deinit();
    var first_host = try Fixtures.HiddenWindow.init();
    defer first_host.deinit();
    var second_host = try Fixtures.HiddenWindow.init();
    defer second_host.deinit();
    var third_host = try Fixtures.HiddenWindow.init();
    defer third_host.deinit();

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
        .tab_control = tab_control.hwnd,
    };
    defer {
        app.accessibility.clear(tab_control.hwnd);
        app.accessibility.clear(owner.hwnd);
    }
    var nested = try UiaWindowNestedTree.init(
        alloc,
        &app,
        &window,
        .{ first_host.hwnd, second_host.hwnd, third_host.hwnd },
    );
    var tab: Tab = .{
        .window = &window,
        .title_alloc = alloc,
        .hwnd = page.hwnd,
        .tree = nested.tree,
        .active_surface = nested.first,
        .initialized = true,
    };
    nested.tree = .empty;
    defer {
        app.accessibility.clear(tab.hwnd);
        tab.initialized = false;
        tab.hwnd = null;
        tab.tree.deinit();
        tab.tree = .empty;
    }
    _ = try window.tabs.insert(alloc, 0, &tab, true);
    defer window.tabs.deinit(alloc);

    const expected_storage_order = [_]*Surface{
        nested.first,
        nested.third,
        nested.second,
    };
    var storage_index: usize = 0;
    var storage_it = tab.tree.iterator();
    while (storage_it.next()) |entry| : (storage_index += 1) {
        try testing.expect(storage_index < expected_storage_order.len);
        try testing.expectEqual(expected_storage_order[storage_index], entry.view);
    }
    try testing.expectEqual(expected_storage_order.len, storage_index);

    window.refreshAccessibility(.none);

    var automation_client = try Fixtures.AutomationClient.init();
    defer automation_client.deinit();
    const surfaces = [_]*Surface{ nested.first, nested.second, nested.third };
    const expected_names = [_][]const u16{
        std.unicode.utf8ToUtf16LeStringLiteral("Terminal pane 1 of 3: alpha"),
        std.unicode.utf8ToUtf16LeStringLiteral("Terminal pane 2 of 3: beta"),
        std.unicode.utf8ToUtf16LeStringLiteral("Terminal pane 3 of 3: gamma"),
    };
    for (surfaces, expected_names) |surface, expected_name| {
        var element: ?*c.IUIAutomationElement = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            automation_client.interface,
            "ElementFromHandle",
            .{ surface.host_hwnd, &element },
        ));
        try testing.expect(element != null);
        defer _ = uiaCall(element.?, "Release", .{});

        var name: c.BSTR = null;
        try testing.expectEqual(c.S_OK, uiaCall(
            element.?,
            "get_CurrentName",
            .{&name},
        ));
        defer c.SysFreeString(name);
        try testing.expect(name != null);
        try testing.expectEqualSlices(
            u16,
            expected_name,
            name[0..c.SysStringLen(name)],
        );
    }

    try owner.expectNotForeground();
    try tab_control.expectNotForeground();
    try page.expectNotForeground();
    try first_host.expectNotForeground();
    try second_host.expectNotForeground();
    try third_host.expectNotForeground();
}

test "Win32 title editor commit re-resolves exact live surface and tab" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var app: App = undefined;
    var window: Window = .{ .app = &app };
    const surface = try alloc.create(Surface);
    surface.* = undefined;
    surface.app = &app;
    surface.window = &window;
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
    surface.accessibility_id = 0;
    surface.closing = false;
    surface.inactive_overlay_visible = false;
    surface.title_state = .init(alloc);
    surface.pending_clipboard_read = null;
    surface.pending_clipboard_write = null;

    var tree = try Surface.Tree.init(alloc, surface);
    surface.unref(alloc);
    var tab: Tab = .{
        .window = &window,
        .title_alloc = alloc,
        .tree = tree,
        .active_surface = surface,
        .initialized = true,
    };
    tree = .empty;
    _ = try window.tabs.insert(alloc, 0, &tab, false);
    defer {
        _ = window.tabs.remove(&tab);
        window.tabs.deinit(alloc);
        tab.deinit();
    }

    try surface.title_state.setRaw("terminal");
    surface.progress_overlay.model.apply(.{
        .state = .@"error",
        .progress = 42,
    });
    var overview_model: TabOverviewModel = .{};
    overview_model.init(alloc);
    defer overview_model.deinit();
    try populateTabOverview(&window, &overview_model);
    try overview_model.finish("", null);
    const overview_entry = overview_model.selectedEntry().?;
    try testing.expectEqual(@intFromPtr(&tab), overview_entry.address);
    try testing.expectEqualStrings("terminal", overview_entry.title);
    try testing.expectEqualStrings("", overview_entry.location);
    try testing.expectEqualStrings("Progress failed: 42%", overview_entry.detail);
    try testing.expect(overview_entry.active);

    commitTitleEdit(
        &window,
        .{ .surface = @intFromPtr(surface) },
        "surface 日本語",
    );
    try testing.expectEqualStrings("surface 日本語", surface.titleOverride().?);
    commitTitleEdit(&window, .{ .surface = 1 }, "stale");
    try testing.expectEqualStrings("surface 日本語", surface.titleOverride().?);
    commitTitleEdit(&window, .{ .surface = @intFromPtr(surface) }, "");
    try testing.expectEqual(@as(?[:0]const u8, null), surface.titleOverride());

    commitTitleEdit(&window, .{ .tab = @intFromPtr(&tab) }, "tab");
    try testing.expectEqualStrings("tab", tab.titleOverride().?);
    commitTitleEdit(&window, .{ .tab = 1 }, "stale");
    try testing.expectEqualStrings("tab", tab.titleOverride().?);
    commitTitleEdit(&window, .{ .tab = @intFromPtr(&tab) }, "");
    try testing.expectEqual(@as(?[:0]const u8, null), tab.titleOverride());
}

test "Win32 tab container keeps stable nested split children visible" {
    const testing = std.testing;
    const TestWindow = struct {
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
        .dwICC = c.ICC_TAB_CLASSES,
    };
    try testing.expect(c.InitCommonControlsEx(&controls) != 0);

    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const class_name = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttyTabContainerTest",
    );
    const static_class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const wc: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = TestWindow.windowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = c.GetSysColorBrush(c.COLOR_WINDOW),
        .lpszMenuName = null,
        .lpszClassName = class_name,
        .hIconSm = null,
    };
    try testing.expect(c.RegisterClassExW(&wc) != 0);
    defer _ = c.UnregisterClassW(class_name, instance);

    const parent = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW,
        class_name,
        native.default_window_title,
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

    const control = c.CreateWindowExW(
        0,
        native.tab_control_class_name,
        null,
        c.WS_CHILD | c.WS_VISIBLE | c.WS_CLIPSIBLINGS,
        0,
        0,
        640,
        480,
        parent,
        null,
        instance,
        null,
    ) orelse return error.CreateTestTabControlFailed;

    const first_host = c.CreateWindowExW(
        0,
        static_class,
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN,
        0,
        24,
        640,
        456,
        parent,
        null,
        instance,
        null,
    ) orelse return error.CreateFirstTestTabHostFailed;
    const second_host = c.CreateWindowExW(
        0,
        static_class,
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN,
        0,
        24,
        640,
        456,
        parent,
        null,
        instance,
        null,
    ) orelse return error.CreateSecondTestTabHostFailed;
    const first = c.CreateWindowExW(
        0,
        static_class,
        null,
        c.WS_CHILD | c.WS_VISIBLE | c.WS_CLIPSIBLINGS,
        0,
        0,
        318,
        456,
        first_host,
        null,
        instance,
        null,
    ) orelse return error.CreateFirstTestSurfaceFailed;
    const first_split = c.CreateWindowExW(
        0,
        static_class,
        null,
        c.WS_CHILD | c.WS_VISIBLE | c.WS_CLIPSIBLINGS,
        322,
        0,
        318,
        456,
        first_host,
        null,
        instance,
        null,
    ) orelse return error.CreateFirstTestSplitFailed;
    const second = c.CreateWindowExW(
        0,
        static_class,
        null,
        c.WS_CHILD | c.WS_VISIBLE | c.WS_CLIPSIBLINGS,
        0,
        0,
        640,
        456,
        second_host,
        null,
        instance,
        null,
    ) orelse return error.CreateSecondTestSurfaceFailed;

    try testing.expectEqual(parent, c.GetParent(first_host));
    try testing.expectEqual(parent, c.GetParent(second_host));
    try testing.expectEqual(first_host, c.GetParent(first));
    try testing.expectEqual(first_host, c.GetParent(first_split));
    try testing.expectEqual(second_host, c.GetParent(second));

    var first_item: c.TCITEMW = std.mem.zeroes(c.TCITEMW);
    first_item.mask = c.TCIF_TEXT;
    first_item.pszText = @constCast(std.unicode.utf8ToUtf16LeStringLiteral("first"));
    var second_item: c.TCITEMW = std.mem.zeroes(c.TCITEMW);
    second_item.mask = c.TCIF_TEXT;
    second_item.pszText = @constCast(std.unicode.utf8ToUtf16LeStringLiteral("second"));
    try testing.expect(c.SendMessageW(
        control,
        c.TCM_INSERTITEMW,
        0,
        ptrLParam(&first_item),
    ) >= 0);
    try testing.expect(c.SendMessageW(
        control,
        c.TCM_INSERTITEMW,
        1,
        ptrLParam(&second_item),
    ) >= 0);

    var default_content: c.RECT = .{ .left = 0, .top = 0, .right = 640, .bottom = 480 };
    _ = c.SendMessageW(control, c.TCM_ADJUSTRECT, 0, ptrLParam(&default_content));
    var scaled_tab_font: control_font.Message = .{};
    defer scaled_tab_font.deinit();
    try scaled_tab_font.update(192, &.{control});
    applyTabPadding(control, 192);
    try testing.expectEqual(
        @as(c.LRESULT, @bitCast(@intFromPtr(scaled_tab_font.handle))),
        c.SendMessageW(control, c.WM_GETFONT, 0, 0),
    );
    var scaled_content: c.RECT = .{ .left = 0, .top = 0, .right = 640, .bottom = 480 };
    _ = c.SendMessageW(control, c.TCM_ADJUSTRECT, 0, ptrLParam(&scaled_content));
    try testing.expect(scaled_content.top > default_content.top);
    var first_item_rect: c.RECT = undefined;
    try testing.expect(c.SendMessageW(
        control,
        c.TCM_GETITEMRECT,
        0,
        ptrLParam(&first_item_rect),
    ) != 0);
    try testing.expect(first_item_rect.right > first_item_rect.left);

    _ = c.ShowWindow(first_host, c.SW_SHOW);
    _ = c.ShowWindow(second_host, c.SW_HIDE);
    _ = c.SendMessageW(control, c.TCM_SETCURSEL, 0, 0);
    try testing.expect(TestWindow.visibleStyle(first_host));
    try testing.expect(!TestWindow.visibleStyle(second_host));

    // Switching changes host visibility without recreating any nested pane.
    _ = c.ShowWindow(first_host, c.SW_HIDE);
    _ = c.SetWindowPos(
        second_host,
        c.HWND_TOP,
        0,
        24,
        640,
        456,
        c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW,
    );
    _ = c.SendMessageW(control, c.TCM_SETCURSEL, 1, 0);
    try testing.expect(!TestWindow.visibleStyle(first_host));
    try testing.expect(TestWindow.visibleStyle(second_host));
    try testing.expectEqual(@as(c.LRESULT, 1), c.SendMessageW(
        control,
        c.TCM_GETCURSEL,
        0,
        0,
    ));

    // Hiding and restoring the parent must not make the inactive child visible.
    _ = c.ShowWindow(parent, c.SW_SHOWNA);
    try testing.expect(c.IsWindowVisible(second) != 0);
    try testing.expect(c.IsWindowVisible(first) == 0);
    try testing.expect(c.IsWindowVisible(first_split) == 0);
    _ = c.ShowWindow(parent, c.SW_HIDE);
    try testing.expect(c.IsWindowVisible(first) == 0);
    _ = c.ShowWindow(parent, c.SW_SHOWNA);
    try testing.expect(c.IsWindowVisible(first) == 0);
    try testing.expect(c.IsWindowVisible(first_split) == 0);
    try testing.expect(c.IsWindowVisible(second) != 0);

    // Restoring the split tab exposes both structurally visible nested panes.
    _ = c.ShowWindow(second_host, c.SW_HIDE);
    _ = c.ShowWindow(first_host, c.SW_SHOW);
    try testing.expect(c.IsWindowVisible(first) != 0);
    try testing.expect(c.IsWindowVisible(first_split) != 0);
    try testing.expect(c.IsWindowVisible(second) == 0);
    _ = c.ShowWindow(parent, c.SW_HIDE);
    _ = c.ShowWindow(parent, c.SW_SHOWNA);
    try testing.expect(c.IsWindowVisible(first) != 0);
    try testing.expect(c.IsWindowVisible(first_split) != 0);
    try testing.expect(c.IsWindowVisible(second) == 0);
}
