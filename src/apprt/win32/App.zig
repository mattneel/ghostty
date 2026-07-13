//! Native Win32 application lifecycle and message loop.

const App = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const apprt = @import("../../apprt.zig");
const input = @import("../../input.zig");
const CoreApp = @import("../../App.zig");
const CoreSurface = @import("../../Surface.zig");
const configpkg = @import("../../config.zig");
const Config = configpkg.Config;
const Surface = @import("Surface.zig");
const Tab = @import("Tab.zig");
const Window = @import("Window.zig");
const SearchOverlay = @import("SearchOverlay.zig");
const CommandPalette = @import("CommandPalette.zig");
const TitleEditor = @import("TitleEditor.zig");
const TabOverview = @import("TabOverview.zig");
const Accessibility = @import("Accessibility.zig");
const TsfManager = @import("TsfManager.zig");
const c = @import("../../os/windows/c.zig").c;
const native = @import("native.zig");

const log = std.log.scoped(.win32);
const wakeup_message: c.UINT = c.WM_APP + 1;
const close_surface_message: c.UINT = c.WM_APP + 2;
const close_tab_message: c.UINT = c.WM_APP + 3;
const message_batch_limit = 64;

core_app: *CoreApp,
config: Config,
instance: c.HINSTANCE,
thread_id: c.DWORD,
windows: std.ArrayListUnmanaged(*Window) = .empty,
window_class_registered: bool = false,
tab_content_class_registered: bool = false,
surface_host_class_registered: bool = false,
search_overlay_class_registered: bool = false,
command_palette_class_registered: bool = false,
title_editor_class_registered: bool = false,
tab_overview_class_registered: bool = false,
split_overlay_class_registered: bool = false,
surface_class_registered: bool = false,
com_initialized: bool = false,
accessibility: Accessibility = .{},
tsf: TsfManager = .{},
accessibility_flush_pending: bool = false,
accessibility_flush_active: bool = false,
quitting: bool = false,

pub const Options = struct {};

pub fn init(self: *App, core_app: *CoreApp, _: Options) !void {
    // The manifest also declares per-monitor-v2 awareness. Calling the API
    // handles unpackaged/debug launches where the manifest may be absent.
    if (c.SetProcessDpiAwarenessContext(
        c.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
    ) == 0) {
        const err = c.GetLastError();
        if (err != c.ERROR_ACCESS_DENIED) {
            log.warn("unable to enable per-monitor DPI awareness error={d}", .{err});
        }
    }

    const com_hr = c.CoInitializeEx(
        null,
        c.COINIT_APARTMENTTHREADED | c.COINIT_DISABLE_OLE1DDE,
    );
    if (com_hr < 0) {
        log.err("unable to initialize the Win32 UI COM apartment hresult=0x{x}", .{
            @as(u32, @bitCast(@as(i32, @intCast(com_hr)))),
        });
        return error.CoInitializeFailed;
    }
    errdefer c.CoUninitialize();

    var config = try Config.load(core_app.alloc);
    errdefer config.deinit();
    logConfigDiagnostics(core_app.alloc, &config);

    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    self.* = .{
        .core_app = core_app,
        .config = config,
        .instance = instance,
        .thread_id = c.GetCurrentThreadId(),
        .com_initialized = true,
    };
    self.accessibility.init() catch |err| {
        log.warn("unable to initialize Windows accessibility annotations error={}", .{err});
    };
    errdefer self.accessibility.deinit();
    self.tsf.init() catch |err| {
        log.warn("unable to initialize Windows text services error={}", .{err});
    };
    errdefer self.tsf.deinit();

    // Create the thread message queue before any worker can call wakeup().
    var msg: c.MSG = std.mem.zeroes(c.MSG);
    _ = c.PeekMessageW(&msg, null, 0, 0, c.PM_NOREMOVE);

    // Startup follows the same mailbox path as subsequent new-window actions.
    _ = core_app.mailbox.push(.{ .new_window = .{} }, .{ .forever = {} });
    self.wakeup();
}

pub fn terminate(self: *App) void {
    while (self.windows.items.len > 0) {
        self.destroyWindow(self.windows.items[self.windows.items.len - 1]);
    }
    self.windows.deinit(self.core_app.alloc);

    if (self.surface_class_registered) {
        if (c.UnregisterClassW(native.surface_class_name, self.instance) == 0) {
            log.warn("unable to unregister Win32 surface class error={d}", .{c.GetLastError()});
        }
        self.surface_class_registered = false;
    }
    if (self.split_overlay_class_registered) {
        if (c.UnregisterClassW(native.split_overlay_class_name, self.instance) == 0) {
            log.warn("unable to unregister Win32 split overlay class error={d}", .{c.GetLastError()});
        }
        self.split_overlay_class_registered = false;
    }
    if (self.tab_overview_class_registered) {
        if (c.UnregisterClassW(native.tab_overview_class_name, self.instance) == 0) {
            log.warn("unable to unregister Win32 tab-overview class error={d}", .{
                c.GetLastError(),
            });
        }
        self.tab_overview_class_registered = false;
    }
    if (self.title_editor_class_registered) {
        if (c.UnregisterClassW(native.title_editor_class_name, self.instance) == 0) {
            log.warn("unable to unregister Win32 title-editor class error={d}", .{
                c.GetLastError(),
            });
        }
        self.title_editor_class_registered = false;
    }
    if (self.command_palette_class_registered) {
        if (c.UnregisterClassW(native.command_palette_class_name, self.instance) == 0) {
            log.warn("unable to unregister Win32 command-palette class error={d}", .{
                c.GetLastError(),
            });
        }
        self.command_palette_class_registered = false;
    }
    if (self.search_overlay_class_registered) {
        if (c.UnregisterClassW(native.search_overlay_class_name, self.instance) == 0) {
            log.warn("unable to unregister Win32 search overlay class error={d}", .{c.GetLastError()});
        }
        self.search_overlay_class_registered = false;
    }
    if (self.surface_host_class_registered) {
        if (c.UnregisterClassW(native.surface_host_class_name, self.instance) == 0) {
            log.warn("unable to unregister Win32 surface host class error={d}", .{c.GetLastError()});
        }
        self.surface_host_class_registered = false;
    }
    if (self.tab_content_class_registered) {
        if (c.UnregisterClassW(native.tab_content_class_name, self.instance) == 0) {
            log.warn("unable to unregister Win32 tab content class error={d}", .{c.GetLastError()});
        }
        self.tab_content_class_registered = false;
    }
    if (self.window_class_registered) {
        if (c.UnregisterClassW(native.window_class_name, self.instance) == 0) {
            log.warn("unable to unregister Win32 window class error={d}", .{c.GetLastError()});
        }
        self.window_class_registered = false;
    }
    self.tsf.deinit();
    self.accessibility.deinit();
    self.config.deinit();
    if (self.com_initialized) {
        c.CoUninitialize();
        self.com_initialized = false;
    }
}

pub fn run(self: *App) !void {
    try self.registerWindowClass();

    // Process the startup new-window message before entering GetMessage.
    try self.core_app.tick(self);
    self.flushScheduledAccessibility();

    while (!self.quitting) {
        var msg: c.MSG = std.mem.zeroes(c.MSG);
        const result = c.GetMessageW(&msg, null, 0, 0);
        if (result == -1) return error.GetMessageFailed;
        if (result == 0) break;

        self.dispatchMessage(&msg);

        // Amortize event-loop wakeups without letting a continuously busy
        // Win32 queue starve the core mailbox.
        var batch_count: usize = 1;
        while (!self.quitting and batch_count < message_batch_limit and
            c.PeekMessageW(&msg, null, 0, 0, c.PM_REMOVE) != 0)
        {
            if (msg.message == c.WM_QUIT) {
                self.quitting = true;
                break;
            }
            self.dispatchMessage(&msg);
            batch_count += 1;
        }

        if (!self.quitting) {
            try self.core_app.tick(self);
            self.flushScheduledAccessibility();
        }
    }
}

fn dispatchMessage(self: *App, msg: *const c.MSG) void {
    if (msg.hwnd == null and msg.message == wakeup_message) return;
    if (msg.hwnd == null and msg.message == close_surface_message) {
        const address = msg.wParam;
        if (self.surfaceByAddress(address)) |surface| {
            surface.close(msg.lParam != 0);
            // close() destroys the surface on acceptance. Only touch the flag
            // if the address is still registered, which means confirmation
            // was declined and a future close request should be accepted.
            if (self.surfaceByAddress(address)) |remaining| {
                remaining.close_requested = false;
            }
        }
        return;
    }
    if (msg.hwnd == null and msg.message == close_tab_message) {
        const address = msg.wParam;
        if (self.tabByAddress(address)) |tab| {
            tab.window.closeTab(tab, msg.lParam != 0);
            // A surviving address means confirmation was declined.
            if (self.tabByAddress(address)) |remaining| {
                remaining.close_requested = false;
            }
        }
        return;
    }

    // Give TSF first refusal on terminal key messages. A consumed message must
    // bypass both DispatchMessage and the direct ToUnicodeEx path.
    if (self.rendererSurface(msg.hwnd)) |surface| {
        if (shouldOfferTsf(true, msg.message) and
            surface.handleTsfKey(msg.message, msg.wParam, msg.lParam)) return;
    }

    // Renderer surfaces handle remaining key translation with ToUnicodeEx so
    // physical and textual data reach core in one event; translating their
    // key-downs would generate duplicate WM_CHAR input. Native controls still
    // require the standard TranslateMessage path for EDIT/IME behavior.
    if (shouldTranslateMessage(
        self.isRendererHwnd(msg.hwnd),
        msg.message,
        msg.wParam,
    )) {
        _ = c.TranslateMessage(msg);
    }
    _ = c.DispatchMessageW(msg);
}

pub fn wakeup(self: *const App) void {
    if (c.PostThreadMessageW(self.thread_id, wakeup_message, 0, 0) == 0) {
        log.warn("unable to wake Win32 application thread error={d}", .{c.GetLastError()});
    }
}

/// Schedule native accessibility snapshot work for the end of the current
/// application turn. Surface owns the per-provider pending bit; this app-wide
/// gate prevents the normal no-client path from scanning every Surface after
/// every Win32 message batch.
pub fn scheduleAccessibilityFlush(self: *App) void {
    if (self.quitting or self.accessibility_flush_pending) return;
    self.accessibility_flush_pending = true;

    // A flush can raise UIA events, and those callbacks may synchronously
    // move, hide, or focus a Surface. Delay that next generation until a new
    // turn and post only after the nested callback has unwound.
    if (!self.accessibility_flush_active) self.wakeup();
}

fn flushScheduledAccessibility(self: *App) void {
    if (!self.accessibility_flush_pending or self.accessibility_flush_active)
        return;

    // Clear before calling providers. Reentrant geometry changes can now arm
    // exactly one future turn instead of being erased by this flush.
    self.accessibility_flush_pending = false;
    self.accessibility_flush_active = true;
    defer {
        self.accessibility_flush_active = false;
        if (!self.quitting and self.accessibility_flush_pending) self.wakeup();
    }

    var index: usize = 0;
    var visits_remaining = self.core_app.surfaces.items.len;
    while (visits_remaining > 0 and index < self.core_app.surfaces.items.len) {
        visits_remaining -= 1;
        const surface = self.core_app.surfaces.items[index];
        const address = @intFromPtr(surface);
        const alloc = self.core_app.alloc;

        // UIA raises are reentrant. Keep the native/core pair alive until the
        // call returns even if a client closes its Window from an event.
        _ = surface.ref();
        surface.flushPendingAccessibility();
        surface.unref(alloc);

        // unref may have removed this Surface with swapRemove. Reload the
        // list, and advance only when the same address still occupies this
        // slot; never dereference the possibly stale local pointer again.
        const items = self.core_app.surfaces.items;
        if (index < items.len and @intFromPtr(items[index]) == address) index += 1;
    }

    // Reentrant removal can reorder more entries than the bounded pass visits.
    // Preserve a skipped Surface's pending bit and arrange another turn.
    if (!self.accessibility_flush_pending) {
        for (self.core_app.surfaces.items) |surface| {
            if (!surface.accessibilityFlushPending()) continue;
            self.accessibility_flush_pending = true;
            break;
        }
    }

    // scheduleAccessibilityFlush normally posts from an active dispatch, so a
    // PostThreadMessage failure cannot strand that first request: this same
    // batch reaches the gate above. A reentrant request is posted here, after
    // UIA's nested message pumping has unwound. Queue-quota failure likewise
    // implies queued work that will drive another gated application turn.
}

pub fn requestCloseSurface(
    self: *const App,
    surface: *Surface,
    confirm: bool,
) void {
    if (surface.close_requested or surface.closing) return;
    surface.close_requested = true;
    if (c.PostThreadMessageW(
        self.thread_id,
        close_surface_message,
        @intFromPtr(surface),
        @intFromBool(confirm),
    ) == 0) {
        surface.close_requested = false;
        log.warn("unable to queue surface close error={d}", .{c.GetLastError()});
    }
}

pub fn requestCloseTab(self: *const App, tab: *Tab, confirm: bool) void {
    if (tab.close_requested or !tab.initialized) return;
    tab.close_requested = true;
    if (c.PostThreadMessageW(
        self.thread_id,
        close_tab_message,
        @intFromPtr(tab),
        @intFromBool(confirm),
    ) == 0) {
        tab.close_requested = false;
        log.warn("unable to queue tab close error={d}", .{c.GetLastError()});
    }
}

pub fn performAction(
    self: *App,
    target: apprt.Target,
    comptime action: apprt.Action.Key,
    value: apprt.Action.Value(action),
) !bool {
    switch (action) {
        .quit => self.quit(true),
        .new_window => {
            const source = self.targetSurface(target);
            _ = try self.newWindow(if (source) |surface| surface.core() else null);
        },
        .new_tab => {
            if (self.targetSurface(target)) |source| {
                _ = try source.window.newTab(source.core(), .tab);
            } else {
                _ = try self.newWindow(null);
            }
        },
        .close_window => {
            const surface = self.targetSurface(target) orelse return false;
            surface.window.close(surface.window.needsConfirmQuit());
        },
        .close_tab => {
            const surface = self.targetSurface(target) orelse return false;
            try surface.window.closeTargets(surface, value);
        },
        .new_split => {
            const surface = self.targetSurface(target) orelse return false;
            _ = try surface.window.newSplit(surface, value);
        },
        .goto_split => {
            const surface = self.targetSurface(target) orelse return false;
            return try surface.window.gotoSplit(surface, value);
        },
        .resize_split => {
            const surface = self.targetSurface(target) orelse return false;
            return try surface.window.resizeSplit(surface, value);
        },
        .equalize_splits => {
            const surface = self.targetSurface(target) orelse return false;
            return try surface.window.equalizeSplits(surface);
        },
        .toggle_split_zoom => {
            const surface = self.targetSurface(target) orelse return false;
            return surface.window.toggleSplitZoom(surface);
        },
        .close_all_windows => self.quit(true),
        .size_limit => {
            const surface = self.targetSurface(target) orelse return false;
            surface.setSizeLimits(.{
                .width = value.min_width,
                .height = value.min_height,
            }, if (value.max_width > 0 and value.max_height > 0) .{
                .width = value.max_width,
                .height = value.max_height,
            } else null);
        },
        .initial_size => {
            const surface = self.targetSurface(target) orelse return false;
            try surface.setInitialWindowSize(value.width, value.height);
        },
        .set_title => switch (target) {
            .app => return false,
            .surface => {
                const surface = self.exactTargetSurface(target) orelse return false;
                try surface.setTitle(value.title);
            },
        },
        .set_tab_title => switch (target) {
            .app => return false,
            .surface => {
                const surface = self.exactTargetSurface(target) orelse return false;
                return try surface.window.setTabTitle(surface, value.title);
            },
        },
        .prompt_title => switch (target) {
            .app => return false,
            .surface => {
                const surface = self.exactTargetSurface(target) orelse return false;
                return try surface.window.promptTitle(surface, value);
            },
        },
        .toggle_tab_overview => switch (target) {
            .app => return false,
            .surface => {
                const surface = self.exactTargetSurface(target) orelse return false;
                return try surface.window.toggleTabOverview(surface);
            },
        },
        .mouse_shape => {
            const surface = self.targetSurface(target) orelse return false;
            surface.setMouseShape(value);
        },
        .mouse_visibility => {
            const surface = self.targetSurface(target) orelse return false;
            surface.setMouseVisibility(value == .visible);
        },
        .render => switch (target) {
            .app => for (self.windows.items) |window| window.requestRender(),
            .surface => |surface| surface.rt_surface.requestRender(),
        },
        .present_terminal => {
            const surface = self.targetSurface(target) orelse return false;
            surface.present();
        },
        .toggle_maximize => {
            const surface = self.targetSurface(target) orelse return false;
            surface.toggleMaximize();
        },
        .toggle_fullscreen => {
            const surface = self.targetSurface(target) orelse return false;
            surface.toggleFullscreen(value);
        },
        .toggle_visibility => {
            for (self.windows.items) |window| window.toggleVisibility();
        },
        .toggle_command_palette => {
            const surface = self.targetSurface(target) orelse return false;
            try surface.window.toggleCommandPalette(surface);
        },
        .float_window => {
            const surface = self.targetSurface(target) orelse return false;
            surface.setFloating(switch (value) {
                .on => true,
                .off => false,
                .toggle => !surface.isFloating(),
            });
        },
        .open_config => {
            const path = try configpkg.edit.openPath(self.core_app.alloc);
            defer self.core_app.alloc.free(path);
            try self.openExternal(path);
        },
        .open_url => try self.openExternal(value.url),
        .reload_config => try self.reloadConfig(target, value),
        .config_change => {
            switch (target) {
                .app => {
                    const replacement = try value.config.clone(self.core_app.alloc);
                    self.config.deinit();
                    self.config = replacement;
                    for (self.windows.items) |window| window.refreshConfiguration();
                },
                .surface => |surface| surface.rt_surface.refreshConfiguration(value.config),
            }
        },
        .renderer_health => {
            const surface = self.targetSurface(target) orelse return false;
            switch (value) {
                // Recovery is intentionally a once-per-surface budget. A
                // healthy state after the rebuild does not replenish it.
                .healthy => if (surface.renderer_recovery_started) {
                    // Rebuild state that was CPU-derived before the old GPU
                    // resources were discarded, then pace the replacement
                    // swap chain's first frame normally.
                    surface.requestRender();
                },
                .unhealthy => {
                    if (!surface.renderer_recovery_started) {
                        surface.renderer_recovery_started = true;
                        // A paint request wakes the renderer thread so it can
                        // perform its single queued device rebuild.
                        surface.requestRender();
                    } else {
                        _ = c.MessageBoxW(
                            surface.window.hwnd,
                            std.unicode.utf8ToUtf16LeStringLiteral(
                                "The Direct3D device was lost and Ghostty could not rebuild it. " ++
                                    "This terminal will close.",
                            ),
                            native.default_window_title,
                            c.MB_OK | c.MB_ICONERROR,
                        );
                        self.requestCloseSurface(surface, false);
                    }
                },
            }
        },
        .ring_bell => _ = c.MessageBeep(c.MB_OK),
        .scrollbar => {
            const surface = self.targetSurface(target) orelse return false;
            surface.updateScrollbar(value);
        },
        .start_search => {
            const surface = self.targetSurface(target) orelse return false;
            try surface.startSearch(value.needle);
        },
        .end_search => {
            const surface = self.targetSurface(target) orelse return false;
            surface.endSearch();
        },
        .search_total => {
            const surface = self.targetSurface(target) orelse return false;
            surface.setSearchTotal(value.total);
        },
        .search_selected => {
            const surface = self.targetSurface(target) orelse return false;
            surface.setSearchSelected(value.selected);
        },
        .key_sequence => switch (target) {
            .app => return false,
            .surface => |surface| try surface.rt_surface.updateKeySequence(value),
        },
        .key_table => switch (target) {
            .app => return false,
            .surface => |surface| try surface.rt_surface.updateKeyTable(value),
        },
        .readonly => switch (target) {
            .app => return false,
            .surface => |surface| return surface.rt_surface.setReadonly(value),
        },
        .show_child_exited => switch (target) {
            .app => return false,
            .surface => |surface| return try surface.rt_surface.showChildExited(value),
        },
        .progress_report => switch (target) {
            .app => return false,
            .surface => {
                const surface = self.exactTargetSurface(target) orelse return false;
                return surface.setProgressReport(value);
            },
        },
        .pwd => switch (target) {
            .app => return false,
            .surface => {
                const surface = self.exactTargetSurface(target) orelse return false;
                surface.window.surfacePwdChanged(surface);
            },
        },
        .quit_timer => if (value == .start and self.windows.items.len == 0) {
            self.quit(false);
        },
        .copy_title_to_clipboard => switch (target) {
            .app => return false,
            .surface => {
                const surface = self.exactTargetSurface(target) orelse return false;
                const title = surface.effectiveTitle() orelse return false;
                try surface.setClipboard(.standard, &.{.{
                    .mime = "text/plain",
                    .data = title,
                }}, false);
            },
        },

        .selection_changed => switch (target) {
            .app => {},
            .surface => {
                const surface = self.exactTargetSurface(target) orelse return false;
                surface.refreshTsfSelection();
            },
        },

        // Notifications that require no additional Win32 state.
        .cell_size,
        .color_change,
        .command_finished,
        => {},

        // UI features that the native Windows runtime does not implement.
        // Returning false lets core bindings report that no action occurred.
        .toggle_window_decorations,
        .toggle_quick_terminal,
        .toggle_background_opacity,
        .goto_window,
        .reset_window_size,
        .inspector,
        .show_gtk_inspector,
        .render_inspector,
        .desktop_notification,
        .mouse_over_link,
        .secure_input,
        .undo,
        .redo,
        .check_for_updates,
        .show_on_screen_keyboard,
        => {
            log.debug("Win32 runtime does not implement action={s}", .{@tagName(action)});
            return false;
        },

        .move_tab => {
            const surface = self.targetSurface(target) orelse return false;
            return surface.window.moveSurface(surface, value.amount);
        },
        .goto_tab => {
            const surface = self.targetSurface(target) orelse return false;
            const raw = @intFromEnum(value);
            return surface.window.select(switch (value) {
                .previous => .previous,
                .next => .next,
                .last => .last,
                _ => .{ .number = std.math.cast(usize, raw) orelse return false },
            });
        },
    }
    return true;
}

pub fn performIpc(
    _: Allocator,
    _: apprt.ipc.Target,
    comptime action: apprt.ipc.Action.Key,
    _: apprt.ipc.Action.Value(action),
) !bool {
    return false;
}

pub fn keyboardLayout(_: *const App) input.KeyboardLayout {
    return .unknown;
}

pub fn closeSurface(self: *App, surface: *Surface) void {
    std.debug.assert(surface.window.app == self);
    surface.window.destroySurface(surface);
}

pub fn closeWindow(self: *App, window: *Window) void {
    self.destroyWindow(window);
    if (self.windows.items.len == 0) self.quit(false);
}

fn newWindow(self: *App, parent: ?*CoreSurface) !*Surface {
    const window = try self.core_app.alloc.create(Window);
    errdefer self.core_app.alloc.destroy(window);
    try window.init(self);
    errdefer window.deinit();

    try self.windows.append(self.core_app.alloc, window);
    errdefer _ = self.windows.pop();

    const surface = try window.newTab(parent, .window);
    window.finishInitialWindow();
    window.present();
    return surface;
}

fn destroyWindow(self: *App, window: *Window) void {
    for (self.windows.items, 0..) |candidate, index| {
        if (candidate != window) continue;
        _ = self.windows.swapRemove(index);
        window.deinit();
        self.core_app.alloc.destroy(window);
        return;
    }
}

fn targetSurface(self: *App, target: apprt.Target) ?*Surface {
    return switch (target) {
        .app => if (self.core_app.focusedSurface()) |surface|
            surface.rt_surface
        else if (self.windows.items.len > 0)
            self.windows.items[0].activeSurface()
        else
            null,
        .surface => |surface| surface.rt_surface,
    };
}

/// Resolve actions whose semantics require the caller's exact live Surface.
/// Unlike targetSurface, this never turns an app target into focused/default
/// state and never accepts an object owned by another App.
fn exactTargetSurface(self: *App, target: apprt.Target) ?*Surface {
    return switch (target) {
        .app => null,
        .surface => |core| exact: {
            const surface = core.rt_surface;
            if (surface.app != self or surface.closing) break :exact null;
            break :exact surface;
        },
    };
}

pub fn surfaceByAddress(self: *const App, address: usize) ?*Surface {
    for (self.windows.items) |window| {
        if (window.surfaceByAddress(address)) |surface| return surface;
    }
    return null;
}

/// Whether a binding action is meaningful in the current native Windows
/// runtime. Command-palette population uses this to avoid advertising actions
/// that the apprt would reject.
pub fn commandPaletteActionSupported(action: input.Binding.Action) bool {
    return switch (action) {
        .ignore,
        .unbind,
        .toggle_command_palette,
        .toggle_window_decorations,
        .toggle_quick_terminal,
        .toggle_background_opacity,
        .goto_window,
        .reset_window_size,
        .inspector,
        .show_gtk_inspector,
        .toggle_secure_input,
        .show_on_screen_keyboard,
        .check_for_updates,
        .undo,
        .redo,
        => false,

        else => true,
    };
}

fn isRendererHwnd(self: *const App, hwnd: c.HWND) bool {
    return self.rendererSurface(hwnd) != null;
}

fn rendererSurface(self: *const App, hwnd: c.HWND) ?*Surface {
    if (hwnd == null) return null;
    for (self.windows.items) |window| {
        if (window.rendererSurface(hwnd)) |surface| return surface;
    }
    return null;
}

fn shouldTranslateMessage(
    renderer_target: bool,
    message: c.UINT,
    wparam: c.WPARAM,
) bool {
    const key_down = message == c.WM_KEYDOWN or message == c.WM_SYSKEYDOWN;
    return !key_down or !renderer_target or
        wparam == c.VK_PACKET or wparam == c.VK_PROCESSKEY;
}

fn shouldOfferTsf(renderer_target: bool, message: c.UINT) bool {
    return renderer_target and (message == c.WM_KEYDOWN or message == c.WM_KEYUP);
}

fn tabByAddress(self: *const App, address: usize) ?*Tab {
    for (self.windows.items) |window| {
        if (window.tabByAddress(address)) |tab| return tab;
    }
    return null;
}

fn quit(self: *App, confirm: bool) void {
    if (self.quitting) return;
    if (confirm and self.core_app.needsConfirmQuit()) {
        const result = c.MessageBoxW(
            null,
            std.unicode.utf8ToUtf16LeStringLiteral(
                "A terminal process is still running. Quit Ghostty?",
            ),
            native.default_window_title,
            c.MB_ICONWARNING | c.MB_YESNO | c.MB_DEFBUTTON2,
        );
        if (result != c.IDYES) return;
    }

    self.quitting = true;
    c.PostQuitMessage(0);
}

fn reloadConfig(
    self: *App,
    target: apprt.Target,
    opts: apprt.action.ReloadConfig,
) !void {
    if (opts.soft) {
        switch (target) {
            .app => try self.core_app.updateConfig(self, &self.config),
            .surface => |surface| try surface.updateConfig(&self.config),
        }
        return;
    }

    var config = try Config.load(self.core_app.alloc);
    defer config.deinit();
    logConfigDiagnostics(self.core_app.alloc, &config);
    switch (target) {
        .app => try self.core_app.updateConfig(self, &config),
        .surface => |surface| try surface.updateConfig(&config),
    }
}

fn openExternal(self: *const App, target: []const u8) !void {
    const target_utf16 = try std.unicode.utf8ToUtf16LeAllocZ(
        self.core_app.alloc,
        target,
    );
    defer self.core_app.alloc.free(target_utf16);

    const result = c.ShellExecuteW(
        null,
        std.unicode.utf8ToUtf16LeStringLiteral("open"),
        target_utf16.ptr,
        null,
        null,
        c.SW_SHOWNORMAL,
    );
    const code = if (result) |handle| @intFromPtr(handle) else 0;
    if (code <= 32) {
        log.warn("ShellExecuteW failed code={d} target={s}", .{ code, target });
        return error.ShellExecuteFailed;
    }
}

fn registerWindowClass(self: *App) !void {
    var controls: c.INITCOMMONCONTROLSEX = .{
        .dwSize = @sizeOf(c.INITCOMMONCONTROLSEX),
        .dwICC = c.ICC_TAB_CLASSES | c.ICC_STANDARD_CLASSES |
            c.ICC_LISTVIEW_CLASSES | c.ICC_PROGRESS_CLASS,
    };
    if (c.InitCommonControlsEx(&controls) == 0)
        return error.InitCommonControlsFailed;

    const icon = native.icon(self.instance, native.icon_ghostty) orelse
        return error.LoadIconFailed;
    const arrow_cursor = native.cursor(native.cursor_arrow) orelse
        return error.LoadCursorFailed;
    const text_cursor = native.cursor(native.cursor_ibeam) orelse
        return error.LoadCursorFailed;
    const window_class: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = c.CS_HREDRAW | c.CS_VREDRAW,
        .lpfnWndProc = Window.windowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = self.instance,
        .hIcon = icon,
        .hCursor = arrow_cursor,
        .hbrBackground = c.GetSysColorBrush(c.COLOR_WINDOW),
        .lpszMenuName = null,
        .lpszClassName = native.window_class_name,
        .hIconSm = icon,
    };
    if (c.RegisterClassExW(&window_class) == 0)
        return error.RegisterWindowClassFailed;
    self.window_class_registered = true;
    errdefer {
        _ = c.UnregisterClassW(native.window_class_name, self.instance);
        self.window_class_registered = false;
    }

    const tab_content_class: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = c.CS_HREDRAW | c.CS_VREDRAW | c.CS_DBLCLKS,
        .lpfnWndProc = Tab.windowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = self.instance,
        .hIcon = null,
        .hCursor = arrow_cursor,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = native.tab_content_class_name,
        .hIconSm = null,
    };
    if (c.RegisterClassExW(&tab_content_class) == 0)
        return error.RegisterTabContentClassFailed;
    self.tab_content_class_registered = true;
    errdefer {
        _ = c.UnregisterClassW(native.tab_content_class_name, self.instance);
        self.tab_content_class_registered = false;
    }

    const surface_host_class: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = c.CS_HREDRAW | c.CS_VREDRAW,
        .lpfnWndProc = Surface.hostWindowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = self.instance,
        .hIcon = null,
        .hCursor = text_cursor,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = native.surface_host_class_name,
        .hIconSm = null,
    };
    if (c.RegisterClassExW(&surface_host_class) == 0)
        return error.RegisterSurfaceHostClassFailed;
    self.surface_host_class_registered = true;
    errdefer {
        _ = c.UnregisterClassW(native.surface_host_class_name, self.instance);
        self.surface_host_class_registered = false;
    }

    const search_overlay_class: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = c.CS_HREDRAW | c.CS_VREDRAW,
        .lpfnWndProc = SearchOverlay.windowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = self.instance,
        .hIcon = null,
        .hCursor = arrow_cursor,
        .hbrBackground = c.GetSysColorBrush(c.COLOR_WINDOW),
        .lpszMenuName = null,
        .lpszClassName = native.search_overlay_class_name,
        .hIconSm = null,
    };
    if (c.RegisterClassExW(&search_overlay_class) == 0)
        return error.RegisterSearchOverlayClassFailed;
    self.search_overlay_class_registered = true;
    errdefer {
        _ = c.UnregisterClassW(native.search_overlay_class_name, self.instance);
        self.search_overlay_class_registered = false;
    }

    const command_palette_class: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = c.CS_HREDRAW | c.CS_VREDRAW,
        .lpfnWndProc = CommandPalette.windowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = self.instance,
        .hIcon = null,
        .hCursor = arrow_cursor,
        .hbrBackground = c.GetSysColorBrush(c.COLOR_WINDOW),
        .lpszMenuName = null,
        .lpszClassName = native.command_palette_class_name,
        .hIconSm = null,
    };
    if (c.RegisterClassExW(&command_palette_class) == 0)
        return error.RegisterCommandPaletteClassFailed;
    self.command_palette_class_registered = true;
    errdefer {
        _ = c.UnregisterClassW(native.command_palette_class_name, self.instance);
        self.command_palette_class_registered = false;
    }

    const title_editor_class: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = c.CS_HREDRAW | c.CS_VREDRAW,
        .lpfnWndProc = TitleEditor.windowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = self.instance,
        .hIcon = null,
        .hCursor = arrow_cursor,
        .hbrBackground = c.GetSysColorBrush(c.COLOR_WINDOW),
        .lpszMenuName = null,
        .lpszClassName = native.title_editor_class_name,
        .hIconSm = null,
    };
    if (c.RegisterClassExW(&title_editor_class) == 0)
        return error.RegisterTitleEditorClassFailed;
    self.title_editor_class_registered = true;
    errdefer {
        _ = c.UnregisterClassW(native.title_editor_class_name, self.instance);
        self.title_editor_class_registered = false;
    }

    const tab_overview_class: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = c.CS_HREDRAW | c.CS_VREDRAW,
        .lpfnWndProc = TabOverview.windowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = self.instance,
        .hIcon = null,
        .hCursor = arrow_cursor,
        .hbrBackground = c.GetSysColorBrush(c.COLOR_WINDOW),
        .lpszMenuName = null,
        .lpszClassName = native.tab_overview_class_name,
        .hIconSm = null,
    };
    if (c.RegisterClassExW(&tab_overview_class) == 0)
        return error.RegisterTabOverviewClassFailed;
    self.tab_overview_class_registered = true;
    errdefer {
        _ = c.UnregisterClassW(native.tab_overview_class_name, self.instance);
        self.tab_overview_class_registered = false;
    }

    const split_overlay_class: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = Surface.overlayWindowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = self.instance,
        .hIcon = null,
        .hCursor = arrow_cursor,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = native.split_overlay_class_name,
        .hIconSm = null,
    };
    if (c.RegisterClassExW(&split_overlay_class) == 0)
        return error.RegisterSplitOverlayClassFailed;
    self.split_overlay_class_registered = true;
    errdefer {
        _ = c.UnregisterClassW(native.split_overlay_class_name, self.instance);
        self.split_overlay_class_registered = false;
    }

    const surface_class: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = c.CS_HREDRAW | c.CS_VREDRAW,
        .lpfnWndProc = Surface.windowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = self.instance,
        .hIcon = icon,
        .hCursor = text_cursor,
        // Direct3D owns every client-area pixel. A class brush would make
        // USER32 erase behind the swap chain and introduce resize flicker.
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = native.surface_class_name,
        .hIconSm = icon,
    };
    if (c.RegisterClassExW(&surface_class) == 0)
        return error.RegisterSurfaceClassFailed;
    self.surface_class_registered = true;
}

fn logConfigDiagnostics(alloc: Allocator, config: *const Config) void {
    if (config._diagnostics.empty()) return;
    var buffer: std.Io.Writer.Allocating = .init(alloc);
    defer buffer.deinit();
    for (config._diagnostics.items()) |diagnostic| {
        buffer.clearRetainingCapacity();
        diagnostic.format(&buffer.writer) catch continue;
        log.warn("configuration error: {s}", .{buffer.written()});
    }
}

test "Win32 native controls receive translated characters without changing terminal input" {
    const testing = std.testing;
    try testing.expect(!shouldTranslateMessage(true, c.WM_KEYDOWN, 'A'));
    try testing.expect(!shouldTranslateMessage(true, c.WM_SYSKEYDOWN, c.VK_MENU));
    try testing.expect(shouldTranslateMessage(false, c.WM_KEYDOWN, 'A'));
    try testing.expect(shouldTranslateMessage(false, c.WM_SYSKEYDOWN, c.VK_MENU));
    try testing.expect(shouldTranslateMessage(true, c.WM_KEYDOWN, c.VK_PACKET));
    try testing.expect(shouldTranslateMessage(true, c.WM_KEYDOWN, c.VK_PROCESSKEY));
    try testing.expect(shouldTranslateMessage(true, c.WM_CHAR, 'A'));
    try testing.expect(shouldOfferTsf(true, c.WM_KEYDOWN));
    try testing.expect(shouldOfferTsf(true, c.WM_KEYUP));
    try testing.expect(!shouldOfferTsf(true, c.WM_SYSKEYDOWN));
    try testing.expect(!shouldOfferTsf(true, c.WM_CHAR));
    try testing.expect(!shouldOfferTsf(false, c.WM_KEYDOWN));
}

test "Win32 surface close requests queue one exact address" {
    const testing = std.testing;
    var message: c.MSG = undefined;
    while (c.PeekMessageW(
        &message,
        null,
        close_surface_message,
        close_surface_message,
        c.PM_REMOVE,
    ) != 0) {}
    defer while (c.PeekMessageW(
        &message,
        null,
        close_surface_message,
        close_surface_message,
        c.PM_REMOVE,
    ) != 0) {};

    var app: App = undefined;
    app.thread_id = c.GetCurrentThreadId();
    var surface: Surface = undefined;
    surface.closing = false;
    surface.close_requested = false;

    app.requestCloseSurface(&surface, false);
    try testing.expect(surface.close_requested);
    try testing.expect(c.PeekMessageW(
        &message,
        null,
        close_surface_message,
        close_surface_message,
        c.PM_REMOVE,
    ) != 0);
    try testing.expectEqual(@as(c.HWND, null), message.hwnd);
    try testing.expectEqual(close_surface_message, message.message);
    try testing.expectEqual(@intFromPtr(&surface), message.wParam);
    try testing.expectEqual(@as(c.LPARAM, 0), message.lParam);

    app.requestCloseSurface(&surface, false);
    try testing.expect(c.PeekMessageW(
        &message,
        null,
        close_surface_message,
        close_surface_message,
        c.PM_REMOVE,
    ) == 0);

    surface.close_requested = false;
    app.requestCloseSurface(&surface, true);
    try testing.expect(c.PeekMessageW(
        &message,
        null,
        close_surface_message,
        close_surface_message,
        c.PM_REMOVE,
    ) != 0);
    try testing.expectEqual(@intFromPtr(&surface), message.wParam);
    try testing.expectEqual(@as(c.LPARAM, 1), message.lParam);
}

test "Win32 tab close requests queue one exact address" {
    const testing = std.testing;
    var message: c.MSG = undefined;
    while (c.PeekMessageW(
        &message,
        null,
        close_tab_message,
        close_tab_message,
        c.PM_REMOVE,
    ) != 0) {}
    defer while (c.PeekMessageW(
        &message,
        null,
        close_tab_message,
        close_tab_message,
        c.PM_REMOVE,
    ) != 0) {};

    var app: App = undefined;
    app.thread_id = c.GetCurrentThreadId();
    var tab: Tab = undefined;
    tab.initialized = true;
    tab.close_requested = false;
    app.requestCloseTab(&tab, true);
    app.requestCloseTab(&tab, false);
    try testing.expect(tab.close_requested);
    try testing.expect(c.PeekMessageW(
        &message,
        null,
        close_tab_message,
        close_tab_message,
        c.PM_REMOVE,
    ) != 0);
    try testing.expectEqual(@intFromPtr(&tab), message.wParam);
    try testing.expectEqual(@as(c.LPARAM, 1), message.lParam);
    try testing.expect(c.PeekMessageW(
        &message,
        null,
        close_tab_message,
        close_tab_message,
        c.PM_REMOVE,
    ) == 0);
}

test "Win32 command palette omits unsupported runtime actions" {
    const testing = std.testing;
    try testing.expect(commandPaletteActionSupported(.new_tab));
    try testing.expect(commandPaletteActionSupported(.{ .new_split = .right }));
    try testing.expect(commandPaletteActionSupported(.open_config));
    try testing.expect(commandPaletteActionSupported(.toggle_readonly));
    try testing.expect(commandPaletteActionSupported(.{ .set_tab_title = "build" }));
    try testing.expect(commandPaletteActionSupported(.prompt_surface_title));
    try testing.expect(commandPaletteActionSupported(.prompt_tab_title));
    try testing.expect(commandPaletteActionSupported(.toggle_tab_overview));
    try testing.expect(!commandPaletteActionSupported(.toggle_command_palette));
    try testing.expect(!commandPaletteActionSupported(.{ .goto_window = .next }));
    try testing.expect(!commandPaletteActionSupported(.{ .inspector = .toggle }));
    try testing.expect(!commandPaletteActionSupported(.undo));
}

test "Win32 exact title target policy rejects app stale and foreign targets" {
    const testing = std.testing;
    var app: App = undefined;
    var foreign: App = undefined;
    var surface: Surface = undefined;
    var core: CoreSurface = undefined;
    core.rt_surface = &surface;

    try testing.expect(app.exactTargetSurface(.app) == null);

    surface.app = &app;
    surface.closing = false;
    try testing.expectEqual(
        &surface,
        app.exactTargetSurface(.{ .surface = &core }).?,
    );

    surface.closing = true;
    try testing.expect(app.exactTargetSurface(.{ .surface = &core }) == null);

    surface.closing = false;
    surface.app = &foreign;
    try testing.expect(app.exactTargetSurface(.{ .surface = &core }) == null);
}

test "Win32 accessibility event mailbox drops a removed Surface" {
    const testing = std.testing;

    var core_app: CoreApp = undefined;
    try core_app.init(testing.allocator);
    defer core_app.deinit();

    // Model the lifetime boundary directly: the renderer queued a raw core
    // Surface address while it was registered, then native teardown removed
    // and freed the owning runtime Surface before the app thread drained the
    // mailbox. The stale address must only be compared, never dereferenced.
    const surface = try testing.allocator.create(Surface);
    var surface_owned = true;
    defer if (surface_owned) testing.allocator.destroy(surface);
    surface.* = undefined;
    surface.accessibility_id = 0;
    surface.core_initialized = true;
    try core_app.surfaces.append(testing.allocator, surface);
    const core_surface = &surface.core_surface;
    _ = core_app.mailbox.push(.{
        .surface_message = .{
            .surface = core_surface,
            .message = .accessibility_changed,
        },
    }, .{ .forever = {} });

    try testing.expectEqual(surface, core_app.surfaces.swapRemove(0));
    testing.allocator.destroy(surface);
    surface_owned = false;

    // This message variant never consults the runtime App after the registry
    // rejects its target, so an uninitialized value keeps this regression
    // entirely below the native window/message-loop layer.
    var rt_app: App = undefined;
    try core_app.tick(&rt_app);
    try testing.expect(core_app.mailbox.pop() == null);
}
