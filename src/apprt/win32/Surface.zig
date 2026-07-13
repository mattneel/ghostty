//! Native Win32 terminal surface.

const Surface = @This();

const std = @import("std");
const apprt = @import("../../apprt.zig");
const datastruct = @import("../../datastruct/main.zig");
const inputpkg = @import("../../input.zig");
const internal_os = @import("../../os/main.zig");
const terminal = @import("../../terminal/main.zig");
const configpkg = @import("../../config.zig");
const CoreSurface = @import("../../Surface.zig");
const AccessibilityEvent = @import("../../AccessibilityEvent.zig");
const WindowsAccessibility = @import("Accessibility.zig");
const App = @import("App.zig");
const Window = @import("Window.zig");
const c = @import("../../os/windows/c.zig").c;
const native = @import("native.zig");
const NativeScrollbar = @import("Scrollbar.zig");
const NativeSearchOverlay = @import("SearchOverlay.zig");
const NativeKeyStateOverlay = @import("KeyStateOverlay.zig");
const NativeReadonlyOverlay = @import("ReadonlyOverlay.zig");
const NativeChildExitedOverlay = @import("ChildExitedOverlay.zig");
const NativeProgressOverlay = @import("ProgressOverlay.zig");
const TitleState = @import("TitleState.zig");
const TsfManager = @import("TsfManager.zig");
const TsfTextStore = @import("TsfTextStore.zig");
const UiaTextProvider = @import("UiaTextProvider.zig");
const UiaTextEvents = @import("UiaTextEvents.zig");
const UiaTextSnapshot = @import("UiaTextSnapshot.zig");
const win32_input = @import("input.zig");

const log = std.log.scoped(.win32);

const clipboard_read_timer: usize = 1;
const clipboard_write_timer: usize = 2;
const clipboard_retry_ms: c.UINT = 10;
const clipboard_max_attempts: u8 = 8;
const uia_e_element_not_available: c.HRESULT = @bitCast(@as(u32, 0x80040201));
const uia_e_invalid_operation: c.HRESULT = @bitCast(@as(u32, 0x80131509));

pub const Tree = datastruct.SplitTree(Surface);

app: *App,
window: *Window,
host_hwnd: c.HWND,
hwnd: c.HWND,
overlay_hwnd: c.HWND = null,
scrollbar: NativeScrollbar = .{},
progress_overlay: NativeProgressOverlay = .{},
search_overlay: NativeSearchOverlay = .{},
key_state_overlay: NativeKeyStateOverlay = .{},
readonly_overlay: NativeReadonlyOverlay = .{},
child_exited_overlay: NativeChildExitedOverlay = .{},
progress_enabled: bool = true,
ref_count: usize = 1,
ui_thread_id: c.DWORD,
core_surface: CoreSurface = undefined,
core_initialized: bool = false,
closing: bool = false,
close_requested: bool = false,
title_state: TitleState,
cursor: c.HCURSOR,
cursor_visible: bool = true,
min_client_size: ?apprt.SurfaceSize = null,
max_client_size: ?apprt.SurfaceSize = null,
pending_clipboard_read: ?PendingClipboardRead = null,
pending_clipboard_write: ?PendingClipboardWrite = null,
utf16_input: win32_input.Utf16Decoder = .{},
altgr_synthetic_ctrl_down: bool = false,
altgr_alt_up_time: ?c.DWORD = null,
tracking_mouse_leave: bool = false,
pressed_mouse_buttons: u8 = 0,
renderer_recovery_started: bool = false,
renderer_visible: bool = true,
inactive_overlay_visible: bool = false,
tsf_document: ?TsfManager.Document = null,
uia_text_provider: ?*UiaTextProvider = null,
/// Process-monotonic pane identity used by the enclosing tab-page provider.
/// It is never derived from this allocation's address or a replacement-local
/// split-tree handle.
accessibility_id: u64 = 0,
accessibility_flush: AccessibilityFlush = .{},

const PendingClipboardRead = struct {
    request: apprt.ClipboardRequest,
    attempts: u8,
};

const PendingClipboardWrite = struct {
    text: [:0]u16,
    attempts: u8,
};

/// UI-thread scheduling state for native geometry invalidations. Core's
/// atomic AccessibilityEvent.State remains authoritative for reasons and
/// generation; this only prevents redundant application-turn work.
const AccessibilityFlush = struct {
    armed: bool = false,
    pending: bool = false,

    fn setArmed(self: *AccessibilityFlush, armed: bool) void {
        self.armed = armed;
        if (!armed) self.pending = false;
    }

    /// Returns true only for the transition that must gate an App flush.
    fn schedule(self: *AccessibilityFlush) bool {
        if (!self.armed or self.pending) return false;
        self.pending = true;
        return true;
    }

    /// Clear before provider work so reentrant invalidation becomes a distinct
    /// next-turn request instead of being lost at flush completion.
    fn take(self: *AccessibilityFlush) bool {
        if (!self.pending) return false;
        self.pending = false;
        return true;
    }
};

pub fn init(
    self: *Surface,
    app: *App,
    window: *Window,
    parent_hwnd: c.HWND,
    context: apprt.surface.NewSurfaceContext,
) !void {
    const cursor = native.cursor(native.cursor_ibeam) orelse
        return error.LoadCursorFailed;
    const accessibility_id = WindowsAccessibility.allocateStableId();
    self.* = .{
        .app = app,
        .window = window,
        .host_hwnd = null,
        .hwnd = null,
        .overlay_hwnd = null,
        .scrollbar = .{},
        .progress_overlay = .{},
        .search_overlay = .{},
        .key_state_overlay = .{},
        .readonly_overlay = .{},
        .child_exited_overlay = .{},
        .title_state = .init(app.core_app.alloc),
        .cursor = cursor,
        .ui_thread_id = c.GetCurrentThreadId(),
        .accessibility_id = accessibility_id,
    };
    errdefer self.title_state.deinit();

    const host_hwnd = c.CreateWindowExW(
        0,
        native.surface_host_class_name,
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN,
        0,
        0,
        960,
        640,
        parent_hwnd,
        null,
        app.instance,
        self,
    ) orelse return error.CreateSurfaceHostFailed;
    self.host_hwnd = host_hwnd;
    errdefer {
        _ = c.SetWindowLongPtrW(host_hwnd, c.GWLP_USERDATA, 0);
        _ = c.DestroyWindow(host_hwnd);
        self.host_hwnd = null;
    }

    const hwnd = c.CreateWindowExW(
        0,
        native.surface_class_name,
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS | c.WS_CLIPCHILDREN,
        0,
        0,
        960,
        640,
        host_hwnd,
        null,
        app.instance,
        self,
    ) orelse return error.CreateWindowFailed;
    self.hwnd = hwnd;
    errdefer {
        _ = c.DestroyWindow(hwnd);
        self.hwnd = null;
    }

    const overlay_hwnd = c.CreateWindowExW(
        c.WS_EX_LAYERED | c.WS_EX_TRANSPARENT | c.WS_EX_NOACTIVATE,
        native.split_overlay_class_name,
        null,
        c.WS_CHILD | c.WS_CLIPSIBLINGS,
        0,
        0,
        0,
        0,
        host_hwnd,
        null,
        app.instance,
        self,
    ) orelse return error.CreateSplitOverlayFailed;
    self.overlay_hwnd = overlay_hwnd;
    errdefer {
        _ = c.SetWindowLongPtrW(overlay_hwnd, c.GWLP_USERDATA, 0);
        _ = c.DestroyWindow(overlay_hwnd);
        self.overlay_hwnd = null;
    }

    try app.core_app.addSurface(self);
    errdefer app.core_app.deleteSurface(self);

    var config = try apprt.surface.newConfig(app.core_app, &app.config, context);
    defer config.deinit();
    self.progress_enabled = config.@"progress-style";

    try self.core_surface.init(
        app.core_app.alloc,
        &config,
        app.core_app,
        app,
        self,
    );
    self.core_initialized = true;
    errdefer {
        self.core_surface.deinit();
        self.core_initialized = false;
    }

    self.uia_text_provider = try UiaTextProvider.create(
        app.core_app.alloc,
        hwnd,
        "Terminal content: Ghostty",
        .{
            .userdata = self,
            .generation = uiaGeneration,
            .build_snapshot = uiaBuildSnapshot,
            .state = uiaState,
            .geometry = uiaGeometry,
            .select = uiaSelect,
            .scroll_into_view = uiaScrollIntoView,
            .set_events_armed = uiaSetEventsArmed,
        },
    );
    errdefer self.detachUiaTextProvider();

    try self.scrollbar.init(
        app.instance,
        host_hwnd,
        config.scrollbar == .system,
        .{
            .userdata = self,
            .scroll_to_row = scrollbarScrollToRow,
            .focus_changed = chromeFocusChanged,
        },
    );
    errdefer self.scrollbar.deinit();

    try self.progress_overlay.init(
        app.instance,
        host_hwnd,
        .{
            .userdata = self,
            .changed = progressChanged,
        },
    );
    errdefer self.progress_overlay.deinit();

    try self.search_overlay.init(
        app.core_app.alloc,
        app.instance,
        host_hwnd,
        native.search_overlay_class_name,
        .{
            .userdata = self,
            .search = searchChanged,
            .navigate = searchNavigate,
            .end = searchEnd,
            .focus_changed = chromeFocusChanged,
            .layout_changed = chromeLayoutChanged,
        },
    );
    errdefer self.search_overlay.deinit();

    try self.key_state_overlay.init(
        app.core_app.alloc,
        app.instance,
        host_hwnd,
    );
    errdefer self.key_state_overlay.deinit();

    try self.readonly_overlay.init(
        app.instance,
        host_hwnd,
        .{
            .userdata = self,
            .disable = readonlyDisable,
            .focus_changed = chromeFocusChanged,
        },
    );
    errdefer self.readonly_overlay.deinit();

    try self.child_exited_overlay.init(
        app.core_app.alloc,
        app.instance,
        host_hwnd,
        .{
            .userdata = self,
            .close = childExitedClose,
            .focus_changed = chromeFocusChanged,
        },
    );
    errdefer self.child_exited_overlay.deinit();

    // CreateWindowEx starts hidden, while the renderer defaults to visible.
    // Synchronize that state before App presents the fully initialized window.
    self.layoutHost();
    self.setRendererVisible(false);

    if (app.tsf.available()) {
        self.tsf_document = TsfManager.Document.init(
            app.core_app.alloc,
            &app.tsf,
            hwnd,
            .{
                .userdata = self,
                .preedit = tsfPreedit,
                .commit = tsfCommit,
                .text_rect = tsfTextRect,
            },
        ) catch |err| tsf: {
            log.warn("unable to initialize Surface text services error={}", .{err});
            break :tsf null;
        };
    }
}

pub fn deinit(self: *Surface) void {
    if (self.closing) return;
    self.closing = true;

    self.detachUiaTextProvider();
    self.cancelClipboardOperations();
    if (self.tsf_document) |*document| document.deinit();
    self.tsf_document = null;
    // Pure split-tree ownership fixtures intentionally carry no live App/HWND
    // boundary. Only dereference App when native annotation can exist.
    if (self.overlay_hwnd != null or self.hwnd != null or self.host_hwnd != null) {
        const annotated_controls = [_]c.HWND{
            self.search_overlay.hwnd,
            self.search_overlay.edit,
            self.search_overlay.counter,
            self.search_overlay.previous_button,
            self.search_overlay.next_button,
            self.search_overlay.close_button,
            self.scrollbar.hwnd,
            self.progress_overlay.hwnd,
            self.readonly_overlay.button,
            self.child_exited_overlay.close_button,
        };
        for (annotated_controls) |control| self.app.accessibility.clear(control);
        self.app.accessibility.clear(self.overlay_hwnd);
        self.app.accessibility.clear(self.hwnd);
        self.app.accessibility.clear(self.host_hwnd);
    }
    self.child_exited_overlay.deinit();
    self.readonly_overlay.deinit();
    self.key_state_overlay.deinit();
    self.search_overlay.deinit();
    self.progress_overlay.deinit();
    self.scrollbar.deinit();

    if (self.core_initialized) {
        self.app.core_app.deleteSurface(self);
        self.core_surface.deinit();
        self.core_initialized = false;
    }

    self.title_state.deinit();

    if (self.overlay_hwnd != null and c.IsWindow(self.overlay_hwnd) != 0) {
        _ = c.SetWindowLongPtrW(self.overlay_hwnd, c.GWLP_USERDATA, 0);
        if (c.DestroyWindow(self.overlay_hwnd) == 0) {
            log.warn("unable to destroy split overlay error={d}", .{c.GetLastError()});
        }
    }
    self.overlay_hwnd = null;

    if (self.hwnd != null and c.IsWindow(self.hwnd) != 0) {
        // Never leave an HWND pointing at storage that App is about to free,
        // even in the unlikely event that DestroyWindow itself fails.
        _ = c.SetWindowLongPtrW(self.hwnd, c.GWLP_USERDATA, 0);
        if (c.DestroyWindow(self.hwnd) == 0) {
            log.warn("DestroyWindow failed error={d}", .{c.GetLastError()});
        }
    }
    self.hwnd = null;

    if (self.host_hwnd != null and c.IsWindow(self.host_hwnd) != 0) {
        _ = c.SetWindowLongPtrW(self.host_hwnd, c.GWLP_USERDATA, 0);
        if (c.DestroyWindow(self.host_hwnd) == 0) {
            log.warn("unable to destroy surface host error={d}", .{c.GetLastError()});
        }
    }
    self.host_hwnd = null;
}

/// Add one split-tree/creator reference. Surface ownership is confined to the
/// Win32 UI thread, so this intentionally does not use atomics.
pub fn ref(self: *Surface) *Surface {
    std.debug.assert(c.GetCurrentThreadId() == self.ui_thread_id);
    std.debug.assert(!self.closing);
    std.debug.assert(self.ref_count > 0);
    self.ref_count += 1;
    return self;
}

/// Release one split-tree/creator reference. The final reference owns the
/// existing native/core teardown and allocation destruction.
pub fn unref(self: *Surface, alloc: std.mem.Allocator) void {
    std.debug.assert(c.GetCurrentThreadId() == self.ui_thread_id);
    std.debug.assert(self.ref_count > 0);
    self.ref_count -= 1;
    if (self.ref_count != 0) return;
    self.deinit();
    alloc.destroy(self);
}

pub fn eql(self: *const Surface, other: *const Surface) bool {
    return self == other;
}

pub fn core(self: *Surface) *CoreSurface {
    std.debug.assert(self.core_initialized);
    return &self.core_surface;
}

pub fn rtApp(self: *Surface) *App {
    return self.app;
}

pub fn close(self: *Surface, process_active: bool) void {
    if (self.closing) return;
    if (process_active) {
        const result = c.MessageBoxW(
            self.window.hwnd,
            std.unicode.utf8ToUtf16LeStringLiteral(
                "A terminal process is still running. Close this terminal?",
            ),
            native.default_window_title,
            c.MB_ICONWARNING | c.MB_YESNO | c.MB_DEFBUTTON2,
        );
        if (result != c.IDYES) return;
    }
    self.app.closeSurface(self);
}

pub fn getTitle(self: *Surface) ?[:0]const u8 {
    return self.title_state.raw();
}

/// The title used by native presentation. This remains distinct from
/// getTitle so frontend-only overrides never affect terminal title reports.
pub fn effectiveTitle(self: *const Surface) ?[:0]const u8 {
    return self.title_state.effective();
}

pub fn getContentScale(self: *const Surface) !apprt.ContentScale {
    const dpi = c.GetDpiForWindow(self.hwnd);
    if (dpi == 0) {
        log.warn("unable to query window DPI error={d}", .{c.GetLastError()});
        return .{ .x = 1, .y = 1 };
    }
    const scale: f32 = @as(f32, @floatFromInt(dpi)) /
        @as(f32, @floatFromInt(c.USER_DEFAULT_SCREEN_DPI));
    return .{ .x = scale, .y = scale };
}

pub fn getSize(self: *const Surface) !apprt.SurfaceSize {
    var rect: c.RECT = undefined;
    if (c.GetClientRect(self.hwnd, &rect) == 0) return error.GetClientRectFailed;
    return .{
        .width = @intCast(@max(0, rect.right - rect.left)),
        .height = @intCast(@max(0, rect.bottom - rect.top)),
    };
}

pub fn getCursorPos(self: *const Surface) !apprt.CursorPos {
    var point: c.POINT = undefined;
    if (c.GetCursorPos(&point) == 0) return error.GetCursorPosFailed;
    if (c.ScreenToClient(self.hwnd, &point) == 0) return error.ScreenToClientFailed;
    return .{
        .x = @floatFromInt(point.x),
        .y = @floatFromInt(point.y),
    };
}

pub fn supportsClipboard(_: *const Surface, clipboard: apprt.Clipboard) bool {
    return clipboard == .standard;
}

pub fn clipboardRequest(
    self: *Surface,
    clipboard: apprt.Clipboard,
    request: apprt.ClipboardRequest,
) !bool {
    if (clipboard != .standard) return false;
    if (self.pending_clipboard_read != null) return false;
    if (c.IsClipboardFormatAvailable(c.CF_UNICODETEXT) == 0) return false;

    return switch (try self.readClipboard(request)) {
        .complete => true,
        .busy => try self.scheduleClipboardRead(request, 1),
    };
}

pub fn setClipboard(
    self: *Surface,
    clipboard: apprt.Clipboard,
    contents: []const apprt.ClipboardContent,
    confirm: bool,
) !void {
    if (clipboard != .standard) return;

    const content = for (contents) |item| {
        if (std.mem.eql(u8, item.mime, "text/plain")) break item.data;
    } else return;

    if (confirm) {
        const result = c.MessageBoxW(
            self.window.hwnd,
            std.unicode.utf8ToUtf16LeStringLiteral(
                "Allow the terminal application to write to the clipboard?",
            ),
            native.default_window_title,
            c.MB_ICONQUESTION | c.MB_OKCANCEL | c.MB_DEFBUTTON2,
        );
        if (result != c.IDOK) return;
    }

    const alloc = self.app.core_app.alloc;
    const text = try std.unicode.utf8ToUtf16LeAllocZ(alloc, content);
    errdefer alloc.free(text);
    if (self.pending_clipboard_write) |pending| {
        _ = c.KillTimer(self.hwnd, clipboard_write_timer);
        alloc.free(pending.text);
        self.pending_clipboard_write = null;
    }
    if (try self.writeClipboard(text)) {
        alloc.free(text);
        return;
    }

    self.pending_clipboard_write = .{ .text = text, .attempts = 1 };
    if (c.SetTimer(self.hwnd, clipboard_write_timer, clipboard_retry_ms, null) == 0) {
        self.pending_clipboard_write = null;
        return error.SetClipboardTimerFailed;
    }
}

pub fn defaultTermioEnv(self: *Surface) !std.process.EnvMap {
    return internal_os.getEnvMap(self.app.core_app.alloc);
}

pub fn setTitle(self: *Surface, title: [:0]const u8) !void {
    try self.title_state.setRaw(title);
    self.window.surfaceTitleChanged(self);
}

pub fn setTitleOverride(self: *Surface, title: ?[]const u8) !void {
    try self.title_state.setOverride(title);
    self.window.surfaceTitleChanged(self);
}

pub fn setAccessibilityName(self: *Surface, name: []const u8) !void {
    const provider = self.uia_text_provider orelse return;
    try provider.setName(name);
}

pub fn titleOverride(self: *const Surface) ?[:0]const u8 {
    return self.title_state.override();
}

pub fn setInitialWindowSize(self: *Surface, width: u32, height: u32) !void {
    try self.window.setInitialContentSize(width, height);
}

pub fn setSizeLimits(
    self: *Surface,
    minimum: apprt.SurfaceSize,
    maximum: ?apprt.SurfaceSize,
) void {
    self.min_client_size = minimum;
    self.max_client_size = maximum;
}

pub fn setMouseShape(self: *Surface, shape: terminal.MouseShape) void {
    const cursor_id: u16 = switch (shape) {
        .text, .vertical_text => native.cursor_ibeam,
        .pointer, .alias, .copy, .grab, .grabbing => native.cursor_hand,
        .context_menu, .default, .zoom_in, .zoom_out => native.cursor_arrow,
        .help => native.cursor_help,
        .crosshair, .cell => native.cursor_cross,
        .wait => native.cursor_wait,
        .progress => native.cursor_app_starting,
        .not_allowed, .no_drop => native.cursor_no,
        .move, .all_scroll => native.cursor_size_all,
        .col_resize, .e_resize, .w_resize, .ew_resize => native.cursor_size_we,
        .row_resize, .n_resize, .s_resize, .ns_resize => native.cursor_size_ns,
        .ne_resize, .sw_resize, .nesw_resize => native.cursor_size_nesw,
        .nw_resize, .se_resize, .nwse_resize => native.cursor_size_nwse,
    };
    const cursor = native.cursor(cursor_id);
    if (cursor != null) self.cursor = cursor;
    if (self.cursor_visible) _ = c.SetCursor(self.cursor);
}

pub fn setMouseVisibility(self: *Surface, visible: bool) void {
    self.cursor_visible = visible;
    _ = c.SetCursor(if (visible) self.cursor else null);
}

pub fn requestRender(self: *Surface) void {
    if (self.tsfStore()) |store| store.notifyLayoutChanged();
    if (self.hwnd != null) _ = c.InvalidateRect(self.hwnd, null, 0);
}

pub fn handleTsfKey(
    self: *Surface,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) bool {
    if (!self.core_initialized or self.closing) return false;
    if (message != c.WM_KEYDOWN and message != c.WM_KEYUP) return false;
    if (message == c.WM_KEYDOWN) self.refreshTsfSelection();
    return self.app.tsf.handleKey(message, wparam, lparam);
}

pub fn refreshTsfSelection(self: *Surface) void {
    const store = self.tsfStore() orelse return;
    if (!self.core_initialized or self.closing or store.hasComposition()) return;

    const selected = self.core_surface.selectionString(self.app.core_app.alloc) catch |err| {
        log.warn("unable to copy terminal selection for text services error={}", .{err});
        return;
    };
    defer if (selected) |value| self.app.core_app.alloc.free(value);
    const utf8: []const u8 = if (selected) |value| value else "";
    const utf16 = std.unicode.utf8ToUtf16LeAlloc(
        self.app.core_app.alloc,
        utf8,
    ) catch |err| {
        log.warn("unable to encode terminal selection for text services error={}", .{err});
        return;
    };
    defer self.app.core_app.alloc.free(utf16);
    store.setSnapshot(utf16) catch |err|
        log.warn("unable to refresh text-services selection error={}", .{err});
}

pub fn focusTarget(self: *Surface) void {
    if (self.host_hwnd == null or c.IsWindowVisible(self.host_hwnd) == 0 or
        !self.window.canFocusSurface(self)) return;
    if (self.search_overlay.focusPreferred()) return;
    if (self.hwnd != null) _ = c.SetFocus(self.hwnd);
}

pub fn containsHwnd(self: *const Surface, hwnd: c.HWND) bool {
    if (hwnd == null or self.host_hwnd == null) return false;
    return hwnd == self.host_hwnd or c.IsChild(self.host_hwnd, hwnd) != 0;
}

pub fn containsHwndAddress(self: *const Surface, hwnd: usize) bool {
    if (hwnd == 0 or self.host_hwnd == null) return false;
    return hwnd == @intFromPtr(self.host_hwnd) or
        native.isChildAddress(self.host_hwnd, hwnd);
}

fn layoutHost(self: *Surface) void {
    if (self.host_hwnd == null or self.hwnd == null) return;
    var rect: c.RECT = undefined;
    if (c.GetClientRect(self.host_hwnd, &rect) == 0) return;
    const width = @max(0, rect.right - rect.left);
    const height = @max(0, rect.bottom - rect.top);
    if (c.SetWindowPos(
        self.hwnd,
        null,
        0,
        0,
        width,
        height,
        c.SWP_NOACTIVATE | c.SWP_NOZORDER | c.SWP_SHOWWINDOW,
    ) == 0) log.warn("unable to lay out renderer in surface host error={d}", .{
        c.GetLastError(),
    });
    const dpi = c.GetDpiForWindow(self.host_hwnd);
    self.scrollbar.layout(width, height, dpi);
    const right_inset = self.scrollbar.gutterWidth(dpi);
    self.progress_overlay.layout(right_inset);
    self.child_exited_overlay.layout(width, height, dpi, right_inset);
    const bottom_inset = self.child_exited_overlay.reservedBottomHeight(dpi);
    self.search_overlay.layout(
        width,
        height,
        dpi,
        right_inset,
        bottom_inset,
    );
    self.readonly_overlay.layout(
        width,
        height,
        dpi,
        right_inset,
        self.search_overlay.topRightReservedHeight(dpi),
    );
    self.key_state_overlay.layout(width, height, dpi, bottom_inset);
    self.layoutInactiveOverlay(0, 0, width, height, self.inactive_overlay_visible);
}

pub fn layoutInactiveOverlay(
    self: *Surface,
    _: i32,
    _: i32,
    width: i32,
    height: i32,
    visible: bool,
) void {
    self.inactive_overlay_visible = visible;
    if (self.overlay_hwnd == null) return;
    const opacity = std.math.clamp(
        self.app.config.@"unfocused-split-opacity",
        0.0,
        1.0,
    );
    const alpha: u8 = @intFromFloat(@round((1.0 - opacity) * 255.0));
    if (!visible or alpha == 0 or width <= 0 or height <= 0) {
        _ = c.ShowWindow(self.overlay_hwnd, c.SW_HIDE);
        return;
    }

    if (c.SetLayeredWindowAttributes(
        self.overlay_hwnd,
        0,
        alpha,
        c.LWA_ALPHA,
    ) == 0) log.warn("unable to set split overlay opacity error={d}", .{
        c.GetLastError(),
    });
    _ = c.InvalidateRect(self.overlay_hwnd, null, 1);
    if (c.SetWindowPos(
        self.overlay_hwnd,
        c.HWND_TOP,
        0,
        0,
        width,
        height,
        c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW,
    ) == 0) log.warn("unable to position split overlay error={d}", .{
        c.GetLastError(),
    });
}

pub fn updateScrollbar(self: *Surface, value: terminal.Scrollbar) void {
    self.scrollbar.setState(value);
    self.layoutHost();
}

pub fn refreshConfiguration(self: *Surface, config: *const configpkg.Config) void {
    self.scrollbar.setEnabled(config.scrollbar == .system);
    self.progress_enabled = config.@"progress-style";
    if (!self.progress_enabled) self.progress_overlay.clear();
    self.layoutHost();
}

pub fn setProgressReport(
    self: *Surface,
    value: terminal.osc.Command.ProgressReport,
) bool {
    if (self.closing or self.host_hwnd == null or
        c.IsWindow(self.host_hwnd) == 0 or
        !self.progress_overlay.initialized) return false;
    self.progress_overlay.set(value, self.progress_enabled);
    self.layoutHost();
    return true;
}

pub fn startSearch(self: *Surface, needle: []const u8) !void {
    try self.search_overlay.show(needle);
    self.layoutHost();
}

pub fn endSearch(self: *Surface) void {
    self.search_overlay.hide();
}

pub fn setSearchTotal(self: *Surface, total: ?usize) void {
    self.search_overlay.setTotal(total);
}

pub fn setSearchSelected(self: *Surface, selected: ?usize) void {
    self.search_overlay.setSelected(selected);
}

pub fn updateKeySequence(
    self: *Surface,
    value: apprt.action.KeySequence,
) !void {
    try self.key_state_overlay.keySequence(value);
    self.layoutHost();
}

pub fn updateKeyTable(self: *Surface, value: apprt.action.KeyTable) !void {
    try self.key_state_overlay.keyTable(value);
    self.layoutHost();
}

pub fn setReadonly(self: *Surface, value: apprt.action.Readonly) bool {
    if (self.closing or self.host_hwnd == null or
        c.IsWindow(self.host_hwnd) == 0 or
        !self.readonly_overlay.initialized) return false;
    self.readonly_overlay.set(value);
    self.layoutHost();
    return true;
}

pub fn showChildExited(
    self: *Surface,
    value: apprt.surface.Message.ChildExited,
) !bool {
    // A zero runtime is the launch-failure path. Core's terminal fallback has
    // the attempted command and OS error, which this compact banner cannot
    // faithfully replace.
    if (value.runtime_ms == 0 or self.closing or self.host_hwnd == null or
        c.IsWindow(self.host_hwnd) == 0 or
        !self.child_exited_overlay.initialized) return false;
    try self.child_exited_overlay.show(value);
    self.layoutHost();
    return true;
}

fn searchChanged(userdata: *anyopaque, text: []const u8) void {
    const self: *Surface = @ptrCast(@alignCast(userdata));
    _ = self.core_surface.performBindingAction(.{ .search = text }) catch |err| {
        log.warn("unable to update native search query error={}", .{err});
        return;
    };
}

fn searchNavigate(userdata: *anyopaque, direction: NativeSearchOverlay.Direction) void {
    const self: *Surface = @ptrCast(@alignCast(userdata));
    _ = self.core_surface.performBindingAction(.{
        .navigate_search = switch (direction) {
            .next => .next,
            .previous => .previous,
        },
    }) catch |err| {
        log.warn("unable to navigate native search error={}", .{err});
        return;
    };
}

fn searchEnd(userdata: *anyopaque) void {
    const self: *Surface = @ptrCast(@alignCast(userdata));
    _ = self.core_surface.performBindingAction(.end_search) catch |err| {
        log.warn("unable to end native search error={}", .{err});
        self.search_overlay.hide();
        self.focusTarget();
        return;
    };
}

fn scrollbarScrollToRow(userdata: *anyopaque, row: usize) void {
    const self: *Surface = @ptrCast(@alignCast(userdata));
    chromeFocusChanged(userdata, true, 0);
    _ = self.core_surface.performBindingAction(.{ .scroll_to_row = row }) catch |err| {
        log.warn("unable to scroll from native scrollbar error={}", .{err});
        return;
    };
}

fn chromeFocusChanged(
    userdata: *anyopaque,
    focused: bool,
    destination: usize,
) void {
    const self: *Surface = @ptrCast(@alignCast(userdata));
    if (!self.core_initialized or self.closing) return;
    self.window.nativeFocusChanged(
        self,
        focused,
        if (destination == 0) null else @ptrFromInt(destination),
    );
}

fn chromeLayoutChanged(userdata: *anyopaque) void {
    const self: *Surface = @ptrCast(@alignCast(userdata));
    self.layoutHost();
}

fn progressChanged(userdata: *anyopaque) void {
    const self: *Surface = @ptrCast(@alignCast(userdata));
    if (self.closing) return;
    self.window.surfaceProgressChanged(self);
}

fn readonlyDisable(userdata: *anyopaque) void {
    const self: *Surface = @ptrCast(@alignCast(userdata));
    if (!self.core_initialized or self.closing) return;
    _ = self.window.selectSurface(self);
    _ = self.core_surface.performBindingAction(.toggle_readonly) catch |err| {
        log.warn("unable to disable read-only mode error={}", .{err});
        self.focusTarget();
        return;
    };
    if (!self.closing) self.focusTarget();
}

fn childExitedClose(userdata: *anyopaque) void {
    const self: *Surface = @ptrCast(@alignCast(userdata));
    if (self.closing) return;
    // Queue destruction out of the BUTTON notification stack. This must be
    // the final operation: a later App turn may destroy `self`.
    self.app.requestCloseSurface(self, false);
}

fn detachUiaTextProvider(self: *Surface) void {
    const provider = self.uia_text_provider orelse return;
    self.uia_text_provider = null;
    provider.detach();
    provider.release();
}

fn uiaSurface(userdata: ?*anyopaque) ?*Surface {
    const self: *Surface = @ptrCast(@alignCast(userdata orelse return null));
    if (self.closing or !self.core_initialized or self.hwnd == null or
        c.IsWindow(self.hwnd) == 0)
    {
        return null;
    }
    return self;
}

fn uiaSetEventsArmed(userdata: ?*anyopaque, armed: bool) void {
    const self: *Surface = @ptrCast(@alignCast(userdata orelse return));
    // Provider detach runs after `closing` is set but before core teardown, so
    // this lifecycle callback deliberately bypasses uiaSurface's live-HWND
    // gate and synchronously disarms the core coalescer.
    if (!self.core_initialized) return;
    if (armed) {
        self.core_surface.accessibilityEventsArm();
        self.accessibility_flush.setArmed(true);
    } else {
        self.accessibility_flush.setArmed(false);
        self.core_surface.accessibilityEventsDisarm();
    }
}

pub fn accessibilityChanged(self: *Surface, batch: AccessibilityEvent.Batch) void {
    if (self.closing or !self.core_initialized) return;
    // UIA event raises can synchronously close the owning split, tab, or
    // Window. Keep every callback target and the core restore seam alive until
    // the provider has completely unwound.
    const alloc = self.app.core_app.alloc;
    _ = self.ref();
    defer self.unref(alloc);

    const provider = self.uia_text_provider orelse return;
    const hr = provider.accessibilityChanged(batch);
    if (hr < 0 and !self.closing and self.core_initialized and
        self.uia_text_provider == provider)
    {
        self.core_surface.accessibilityEventsRestore(batch);
    }
}

/// An owned accessibility echo prepared before a PTY mailbox transfer. The
/// source request may be freed by the IO thread as soon as it is accepted, so
/// the commit side must never borrow from that request.
pub const AccessibilityInput = struct {
    units: [UiaTextEvents.max_echo_units]u16,
    len: usize,
};

/// Copy well-formed textual input without changing provider state. Encoded
/// control-key and escape-sequence bytes are deliberately excluded.
pub fn accessibilityInputPrepare(
    self: *Surface,
    data: []const u8,
) ?AccessibilityInput {
    if (self.closing) return null;
    const provider = self.uia_text_provider orelse return null;
    if (!provider.inputEchoEnabled()) return null;
    var result: AccessibilityInput = undefined;
    const input = accessibilityEchoUnits(data, &result.units) orelse return null;
    result.len = input.len;
    return result;
}

/// Commit a prepared echo only after the PTY mailbox accepted its matching
/// write. Provider teardown can race the preparation, so resolve it again.
pub fn accessibilityInputCommit(
    self: *Surface,
    input: *const AccessibilityInput,
) void {
    if (self.closing) return;
    const provider = self.uia_text_provider orelse return;
    provider.recordInputEcho(input.units[0..input.len]) catch |err|
        log.warn("unable to record accessibility input echo error={}", .{err});
}

fn accessibilityEchoUnits(
    data: []const u8,
    output: *[UiaTextEvents.max_echo_units]u16,
) ?[]const u16 {
    if (data.len == 0) return output[0..0];
    const view = std.unicode.Utf8View.init(data) catch return null;
    var iterator = view.iterator();
    var utf8_len: usize = 0;
    var utf16_len: usize = 0;
    while (iterator.nextCodepointSlice()) |slice| {
        const codepoint = std.unicode.utf8Decode(slice) catch return null;
        if ((codepoint < 0x20 and codepoint != '\t' and
            codepoint != '\n' and codepoint != '\r') or
            codepoint == 0x7f or (codepoint >= 0x80 and codepoint <= 0x9f))
        {
            return null;
        }
        const units: usize = if (codepoint >= 0x10000) 2 else 1;
        if (utf16_len + units > output.len) break;
        utf8_len += slice.len;
        utf16_len += units;
    }
    if (utf8_len == 0) return output[0..0];
    const written = std.unicode.utf8ToUtf16Le(output, data[0..utf8_len]) catch
        return null;
    return output[0..written];
}

pub fn accessibilityFlushPending(self: *const Surface) bool {
    return self.accessibility_flush.pending;
}

pub fn flushPendingAccessibility(self: *Surface) void {
    if (!self.accessibility_flush.take()) return;
    if (self.closing or !self.core_initialized or self.uia_text_provider == null)
        return;
    const batch = self.core_surface.accessibilityEventsConsume();
    if (!batch.isEmpty()) self.accessibilityChanged(batch);
}

fn uiaGeneration(userdata: ?*anyopaque, output: *u64) c.HRESULT {
    const self = uiaSurface(userdata) orelse return uia_e_element_not_available;
    output.* = self.core_surface.accessibilityTextGeneration();
    return c.S_OK;
}

fn uiaGeometry(
    userdata: ?*anyopaque,
    output: *UiaTextSnapshot.Geometry,
) c.HRESULT {
    const self = uiaSurface(userdata) orelse return uia_e_element_not_available;
    var client: c.RECT = undefined;
    if (c.GetClientRect(self.hwnd, &client) == 0)
        return uia_e_element_not_available;
    var origin: c.POINT = .{ .x = 0, .y = 0 };
    if (c.ClientToScreen(self.hwnd, &origin) == 0)
        return uia_e_element_not_available;

    const width = @max(client.right - client.left, 0);
    const height = @max(client.bottom - client.top, 0);
    const metrics = self.core_surface.accessibilityTextSize();
    const focused = c.GetFocus() == self.hwnd;
    const visible = self.renderer_visible and width > 0 and height > 0 and
        c.IsWindowVisible(self.hwnd) != 0 and
        c.IsWindowVisible(self.host_hwnd) != 0 and
        c.IsWindowVisible(self.window.hwnd) != 0 and
        c.IsIconic(self.window.hwnd) == 0;
    output.* = .{
        .screen_x = origin.x,
        .screen_y = origin.y,
        .client_width = @intCast(width),
        .client_height = @intCast(height),
        .padding_x = @floatFromInt(metrics.padding.left),
        .padding_y = @floatFromInt(metrics.padding.top),
        .cell_width = @floatFromInt(metrics.cell.width),
        .cell_height = @floatFromInt(metrics.cell.height),
        .visible = visible,
        .focused = focused,
    };
    return c.S_OK;
}

fn uiaState(userdata: ?*anyopaque, output: *UiaTextProvider.State) c.HRESULT {
    const self = uiaSurface(userdata) orelse return uia_e_element_not_available;
    var geometry: UiaTextSnapshot.Geometry = .{};
    const geometry_hr = uiaGeometry(userdata, &geometry);
    if (geometry_hr < 0) return geometry_hr;
    output.* = .{
        .focused = geometry.focused,
        .focusable = self.window.canFocusSurface(self),
        .enabled = !self.closing,
        .offscreen = !geometry.visible,
    };
    return c.S_OK;
}

fn uiaBuildSnapshot(
    userdata: ?*anyopaque,
    output: *?*UiaTextSnapshot.Shared,
) c.HRESULT {
    output.* = null;
    const self = uiaSurface(userdata) orelse return uia_e_element_not_available;
    var capture = self.core_surface.accessibilityTextCapture(
        self.app.core_app.alloc,
    ) catch |err| return switch (err) {
        error.OutOfMemory => c.E_OUTOFMEMORY,
        // A positive S_FALSE tells the provider cache to consume its one
        // bounded retry without publishing a mixed-generation candidate.
        error.TerminalChanged => c.S_FALSE,
    };
    defer capture.deinit();
    var geometry: UiaTextSnapshot.Geometry = .{};
    const geometry_hr = uiaGeometry(userdata, &geometry);
    if (geometry_hr < 0) return geometry_hr;
    output.* = UiaTextSnapshot.Shared.create(self.app.core_app.alloc, .{
        .generation = capture.generation,
        .utf8 = capture.utf8,
        .rows = capture.rows,
        .cells = capture.cells,
        .viewport = capture.viewport,
        .selection = capture.selection,
        .caret = capture.caret,
        .geometry = geometry,
    }) catch |err| return switch (err) {
        error.OutOfMemory => c.E_OUTOFMEMORY,
        else => c.E_UNEXPECTED,
    };
    return c.S_OK;
}

fn uiaSelect(
    userdata: ?*anyopaque,
    generation: u64,
    range: ?UiaTextSnapshot.PointRange,
    rectangle: bool,
) c.HRESULT {
    const self = uiaSurface(userdata) orelse return uia_e_element_not_available;
    const applied = self.core_surface.accessibilityTextSelect(
        generation,
        range,
        rectangle,
    ) catch |err| return uiaActionError(err);
    return if (applied) c.S_OK else uia_e_invalid_operation;
}

fn uiaScrollIntoView(
    userdata: ?*anyopaque,
    generation: u64,
    rows: UiaTextSnapshot.RowRange,
    align_to_top: bool,
) c.HRESULT {
    const self = uiaSurface(userdata) orelse return uia_e_element_not_available;
    const grid_rows = @max(
        self.core_surface.accessibilityTextSize().grid().rows,
        1,
    );
    const target = if (align_to_top)
        rows.first
    else
        rows.last -| @as(u32, grid_rows - 1);
    const applied = self.core_surface.accessibilityTextScroll(
        generation,
        target,
    ) catch |err| return uiaActionError(err);
    return if (applied) c.S_OK else uia_e_invalid_operation;
}

fn uiaActionError(err: anyerror) c.HRESULT {
    return switch (err) {
        error.OutOfMemory => c.E_OUTOFMEMORY,
        else => c.E_FAIL,
    };
}

pub fn present(self: *Surface) void {
    _ = self.window.selectSurface(self);
    self.window.present();
}

pub fn toggleMaximize(self: *Surface) void {
    self.window.toggleMaximize();
}

pub fn toggleFullscreen(self: *Surface, mode: apprt.action.Fullscreen) void {
    self.window.toggleFullscreen(mode);
}

pub fn toggleVisibility(self: *Surface) void {
    self.window.toggleVisibility();
}

pub fn setFloating(self: *Surface, floating: bool) void {
    self.window.setFloating(floating);
}

pub fn isFloating(self: *const Surface) bool {
    return self.window.isFloating();
}

pub fn hostWindowProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) callconv(.winapi) c.LRESULT {
    const self: ?*Surface = if (message == c.WM_NCCREATE) create: {
        const create_struct: *const c.CREATESTRUCTW = @ptrFromInt(
            @as(usize, @bitCast(lparam)),
        );
        const parameter = create_struct.lpCreateParams orelse return 0;
        const ptr: *Surface = @ptrCast(@alignCast(parameter));
        c.SetLastError(c.ERROR_SUCCESS);
        if (c.SetWindowLongPtrW(
            hwnd,
            c.GWLP_USERDATA,
            @bitCast(@intFromPtr(ptr)),
        ) == 0 and c.GetLastError() != c.ERROR_SUCCESS) return 0;
        ptr.host_hwnd = hwnd;
        break :create ptr;
    } else existing: {
        const value = c.GetWindowLongPtrW(hwnd, c.GWLP_USERDATA);
        if (value == 0) break :existing null;
        break :existing @ptrFromInt(@as(usize, @bitCast(value)));
    };

    const surface = self orelse return c.DefWindowProcW(hwnd, message, wparam, lparam);
    switch (message) {
        c.WM_ERASEBKGND => return 1,
        c.WM_SIZE => {
            surface.layoutHost();
            return 0;
        },
        c.WM_SHOWWINDOW => {
            surface.setRendererVisible(
                wparam != 0 and surface.window.isSurfaceEffectivelyVisible(surface),
            );
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        c.WM_WINDOWPOSCHANGED => {
            const result = c.DefWindowProcW(hwnd, message, wparam, lparam);
            surface.accessibilityGeometryChanged();
            return result;
        },
        c.WM_SETFOCUS => {
            surface.focusTarget();
            return 0;
        },
        c.WM_VSCROLL => {
            const control: usize = @bitCast(lparam);
            if (surface.scrollbar.handleScroll(wparam, control)) return 0;
        },
        c.WM_COMMAND => {
            if (surface.readonly_overlay.handleCommand(wparam, lparam)) return 0;
            if (surface.child_exited_overlay.handleCommand(wparam, lparam)) return 0;
        },
        c.WM_CTLCOLORSTATIC => {
            if (surface.child_exited_overlay.handleColor(
                message,
                wparam,
                lparam,
            )) |result| return result;
            if (surface.key_state_overlay.handleColor(
                wparam,
                lparam,
            )) |result| return result;
        },
        c.WM_CTLCOLORBTN => if (surface.readonly_overlay.handleColor(
            message,
            wparam,
            lparam,
        )) |result| return result,
        c.WM_NCDESTROY => {
            if (surface.accessibility_id != 0) {
                surface.window.surfaceHostDestroyed(surface);
            }
            _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            surface.host_hwnd = null;
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, message, wparam, lparam);
}

pub fn windowProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) callconv(.winapi) c.LRESULT {
    const self: ?*Surface = if (message == c.WM_NCCREATE) create: {
        const create_struct: *const c.CREATESTRUCTW = @ptrFromInt(
            @as(usize, @bitCast(lparam)),
        );
        const create_parameter = create_struct.lpCreateParams orelse return 0;
        const ptr: *Surface = @ptrCast(@alignCast(create_parameter));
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

    const surface = self orelse return c.DefWindowProcW(hwnd, message, wparam, lparam);
    if (message == c.WM_GETOBJECT) {
        if (surface.uia_text_provider) |provider| {
            if (provider.wmGetObject(wparam, lparam)) |result| return result;
        }
    }
    switch (message) {
        c.WM_ERASEBKGND => return 1,
        c.WM_CLOSE => {
            surface.app.requestCloseSurface(
                surface,
                surface.core_initialized and surface.core_surface.needsConfirmQuit(),
            );
            return 0;
        },
        c.WM_NCDESTROY => {
            surface.detachUiaTextProvider();
            _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            surface.hwnd = null;
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        c.WM_PAINT => {
            var paint: c.PAINTSTRUCT = undefined;
            _ = c.BeginPaint(hwnd, &paint);
            _ = c.EndPaint(hwnd, &paint);
            if (surface.core_initialized) surface.core_surface.refreshCallback() catch |err|
                log.warn("refresh callback failed error={}", .{err});
            return 0;
        },
        c.WM_SIZE => {
            surface.notifySize();
            surface.setRendererVisible(
                wparam != c.SIZE_MINIMIZED and
                    surface.window.isSurfaceEffectivelyVisible(surface),
            );
            surface.accessibilityGeometryChanged();
            return 0;
        },
        c.WM_SHOWWINDOW => {
            surface.setRendererVisible(
                wparam != 0 and
                    surface.window.isSurfaceEffectivelyVisible(surface),
            );
            surface.accessibilityGeometryChanged();
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        c.WM_SETFOCUS, c.WM_KILLFOCUS => {
            if (message == c.WM_KILLFOCUS) {
                surface.utf16_input.reset();
                win32_input.clearDeadKeyState();
                surface.altgr_synthetic_ctrl_down = false;
                surface.altgr_alt_up_time = null;
                surface.cancelTsfComposition();
            }
            if (surface.core_initialized) {
                const focused = message == c.WM_SETFOCUS;
                if (focused) surface.search_overlay.surfaceFocused();
                surface.window.nativeFocusChanged(
                    surface,
                    focused,
                    @ptrFromInt(wparam),
                );
                surface.accessibilityGeometryChanged();
            }
            return 0;
        },
        c.WM_INPUTLANGCHANGE => {
            surface.utf16_input.reset();
            win32_input.clearDeadKeyState();
            surface.altgr_synthetic_ctrl_down = false;
            surface.altgr_alt_up_time = null;
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        c.WM_SETCURSOR => if ((@as(usize, @bitCast(lparam)) & 0xffff) == c.HTCLIENT) {
            _ = c.SetCursor(if (surface.cursor_visible) surface.cursor else null);
            return 1;
        },
        c.WM_KEYDOWN, c.WM_SYSKEYDOWN, c.WM_KEYUP, c.WM_SYSKEYUP => {
            // KEYEVENTF_UNICODE arrives as VK_PACKET, while an active IME owns
            // VK_PROCESSKEY. The message loop translates both and committed
            // UTF-16 is delivered through WM_CHAR below.
            if (wparam == c.VK_PACKET or wparam == c.VK_PROCESSKEY)
                return c.DefWindowProcW(hwnd, message, wparam, lparam);
            // Preserve the standard top-level-window commands. DXGI's own
            // Alt+Enter handling is disabled, but Alt+F4 and Alt+Space remain
            // native close/system-menu gestures.
            if ((message == c.WM_SYSKEYDOWN or message == c.WM_SYSKEYUP) and
                wparam == c.VK_F4)
            {
                if (message == c.WM_SYSKEYDOWN) {
                    _ = c.PostMessageW(surface.window.hwnd, c.WM_CLOSE, 0, 0);
                }
                return 0;
            }
            if ((message == c.WM_SYSKEYDOWN or message == c.WM_SYSKEYUP) and
                wparam == c.VK_SPACE)
            {
                if (message == c.WM_SYSKEYDOWN) {
                    _ = c.PostMessageW(
                        surface.window.hwnd,
                        c.WM_SYSCOMMAND,
                        c.SC_KEYMENU,
                        ' ',
                    );
                }
                return 0;
            }
            if (surface.handleKey(message, wparam, lparam)) return 0;
        },
        c.WM_CHAR, c.WM_SYSCHAR => {
            surface.handleUtf16Character(@truncate(wparam));
            return 0;
        },
        c.WM_DEADCHAR, c.WM_SYSDEADCHAR => return 0,
        c.WM_UNICHAR => {
            if (wparam == c.UNICODE_NOCHAR) return 1;
            surface.utf16_input.reset();
            if (surface.core_initialized) {
                var utf8: [4]u8 = undefined;
                const codepoint = std.math.cast(u21, wparam) orelse return 0;
                const length = std.unicode.utf8Encode(codepoint, &utf8) catch return 0;
                surface.core_surface.textCallback(utf8[0..length]) catch |err|
                    log.warn("Unicode input failed error={}", .{err});
            }
            return 0;
        },
        c.WM_MOUSEMOVE => {
            surface.handleMouseMove(lparam);
            return 0;
        },
        c.WM_MOUSELEAVE => {
            surface.handleMouseLeave();
            return 0;
        },
        c.WM_CAPTURECHANGED, c.WM_CANCELMODE => {
            surface.cancelMouseCapture(message == c.WM_CANCELMODE);
            return 0;
        },
        c.WM_LBUTTONDOWN,
        c.WM_LBUTTONUP,
        c.WM_RBUTTONDOWN,
        c.WM_RBUTTONUP,
        c.WM_MBUTTONDOWN,
        c.WM_MBUTTONUP,
        c.WM_XBUTTONDOWN,
        c.WM_XBUTTONUP,
        => {
            surface.handleMouseButton(message, wparam, lparam);
            return if (message == c.WM_XBUTTONDOWN or message == c.WM_XBUTTONUP) 1 else 0;
        },
        c.WM_MOUSEWHEEL, c.WM_MOUSEHWHEEL => {
            surface.handleMouseWheel(message, wparam, lparam);
            return 0;
        },
        c.WM_TIMER => {
            surface.handleTimer(wparam);
            return 0;
        },
        c.WM_WINDOWPOSCHANGED => {
            const result = c.DefWindowProcW(hwnd, message, wparam, lparam);
            surface.accessibilityGeometryChanged();
            return result;
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, message, wparam, lparam);
}

pub fn overlayWindowProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) callconv(.winapi) c.LRESULT {
    // These input semantics do not depend on instance state and remain true
    // even during the narrow create/destroy windows where userdata is absent.
    switch (message) {
        c.WM_NCHITTEST => return c.HTTRANSPARENT,
        c.WM_MOUSEACTIVATE => return c.MA_NOACTIVATE,
        else => {},
    }

    const self: ?*Surface = if (message == c.WM_NCCREATE) create: {
        const create_struct: *const c.CREATESTRUCTW = @ptrFromInt(
            @as(usize, @bitCast(lparam)),
        );
        const parameter = create_struct.lpCreateParams orelse return 0;
        const ptr: *Surface = @ptrCast(@alignCast(parameter));
        c.SetLastError(c.ERROR_SUCCESS);
        if (c.SetWindowLongPtrW(
            hwnd,
            c.GWLP_USERDATA,
            @bitCast(@intFromPtr(ptr)),
        ) == 0 and c.GetLastError() != c.ERROR_SUCCESS) return 0;
        ptr.overlay_hwnd = hwnd;
        break :create ptr;
    } else existing: {
        const value = c.GetWindowLongPtrW(hwnd, c.GWLP_USERDATA);
        if (value == 0) break :existing null;
        break :existing @ptrFromInt(@as(usize, @bitCast(value)));
    };

    const surface = self orelse return c.DefWindowProcW(hwnd, message, wparam, lparam);
    switch (message) {
        c.WM_ERASEBKGND => return 1,
        c.WM_PAINT => {
            var paint: c.PAINTSTRUCT = undefined;
            const dc = c.BeginPaint(hwnd, &paint);
            if (dc != null) {
                var client: c.RECT = undefined;
                if (c.GetClientRect(hwnd, &client) != 0) {
                    const color = surface.app.config.@"unfocused-split-fill" orelse
                        surface.app.config.background;
                    const brush = c.CreateSolidBrush(native.colorRef(color));
                    if (brush != null) {
                        _ = c.FillRect(dc, &client, brush);
                        _ = c.DeleteObject(@ptrCast(brush));
                    }
                }
                _ = c.EndPaint(hwnd, &paint);
            }
            return 0;
        },
        c.WM_NCDESTROY => {
            _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            surface.overlay_hwnd = null;
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, message, wparam, lparam);
}

pub fn notifySize(self: *Surface) void {
    if (!self.core_initialized or self.closing) return;
    const size = self.getSize() catch |err| {
        log.warn("unable to query client size error={}", .{err});
        return;
    };
    self.core_surface.sizeCallback(size) catch |err|
        log.warn("size callback failed error={}", .{err});
    if (self.tsfStore()) |store| store.notifyLayoutChanged();
}

pub fn setRendererVisible(self: *Surface, visible: bool) void {
    if (!self.core_initialized or self.closing or
        self.renderer_visible == visible) return;
    self.renderer_visible = visible;
    if (!visible) {
        self.cancelTsfComposition();
    }
    self.core_surface.occlusionCallback(visible) catch |err|
        log.warn("occlusion callback failed error={}", .{err});
    if (self.tsfStore()) |store| store.notifyLayoutChanged();
    self.accessibilityGeometryChanged();
}

pub fn accessibilityGeometryChanged(self: *Surface) void {
    if (!self.core_initialized or self.closing) return;
    if (self.uia_text_provider) |provider| {
        // Provider construction alone does not mean an accessibility client
        // has discovered this Surface. Keep native geometry queries out of
        // that normal no-client path.
        if (provider.eventCollectionEnabled()) {
            var geometry: UiaTextSnapshot.Geometry = .{};
            if (uiaGeometry(self, &geometry) >= 0) {
                provider.setNotificationActivity(geometry.focused, geometry.visible);
            } else {
                // Geometry failure must fail closed for live speech. A later
                // coherent focused+visible baseline re-enables notifications.
                provider.setNotificationActivity(false, false);
            }
        }
    }
    // Generation remains truthful even while no client collects events.
    self.core_surface.accessibilityTextInvalidate();
    if (self.accessibility_flush.schedule()) {
        self.app.scheduleAccessibilityFlush();
    }
}

pub fn notifyContentScale(self: *Surface, dpi_x: u16, dpi_y: u16) void {
    if (!self.core_initialized or dpi_x == 0 or dpi_y == 0) return;
    self.search_overlay.updateDpi(dpi_y) catch |err| {
        log.warn("unable to update native search font for DPI error={}", .{err});
    };
    self.key_state_overlay.updateDpi(dpi_y) catch |err| {
        log.warn("unable to update key-state font for DPI error={}", .{err});
    };
    self.readonly_overlay.updateDpi(dpi_y) catch |err| {
        log.warn("unable to update read-only font for DPI error={}", .{err});
    };
    self.child_exited_overlay.updateDpi(dpi_y) catch |err| {
        log.warn("unable to update child-exit font for DPI error={}", .{err});
    };
    self.progress_overlay.updateDpi(dpi_y);
    self.layoutHost();
    const default_dpi: f32 = @floatFromInt(c.USER_DEFAULT_SCREEN_DPI);
    self.core_surface.contentScaleCallback(.{
        .x = @as(f32, @floatFromInt(dpi_x)) / default_dpi,
        .y = @as(f32, @floatFromInt(dpi_y)) / default_dpi,
    }) catch |err| log.warn("DPI callback failed error={}", .{err});
    if (self.tsfStore()) |store| store.notifyLayoutChanged();
    self.accessibilityGeometryChanged();
}

fn tsfStore(self: *Surface) ?*TsfTextStore {
    if (self.tsf_document) |*document| return document.textStore();
    return null;
}

fn cancelTsfComposition(self: *Surface) void {
    if (self.tsf_document) |*document| document.cancelComposition();
}

fn tsfTextRect(userdata: ?*anyopaque) ?c.RECT {
    const self: *Surface = @ptrCast(@alignCast(userdata orelse return null));
    if (self.closing or !self.core_initialized or !self.renderer_visible or
        self.hwnd == null or c.IsWindow(self.hwnd) == 0 or
        c.IsWindowVisible(self.hwnd) == 0 or c.IsIconic(self.window.hwnd) != 0)
    {
        return null;
    }

    const dpi = c.GetDpiForWindow(self.hwnd);
    if (dpi == 0) return null;
    var rect = imeClientRect(self.core_surface.imePoint(), dpi) orelse return null;
    var top_left: c.POINT = .{ .x = rect.left, .y = rect.top };
    var bottom_right: c.POINT = .{ .x = rect.right, .y = rect.bottom };
    if (c.ClientToScreen(self.hwnd, &top_left) == 0 or
        c.ClientToScreen(self.hwnd, &bottom_right) == 0) return null;
    rect = .{
        .left = top_left.x,
        .top = top_left.y,
        .right = bottom_right.x,
        .bottom = bottom_right.y,
    };
    return rect;
}

fn tsfPreedit(userdata: ?*anyopaque, value: ?[]const u16) void {
    const self: *Surface = @ptrCast(@alignCast(userdata orelse return));
    if (!self.core_initialized or self.closing) return;
    const utf16 = value orelse {
        self.core_surface.preeditCallback(null) catch |err|
            log.warn("unable to clear TSF preedit error={}", .{err});
        return;
    };
    const utf8 = std.unicode.utf16LeToUtf8Alloc(
        self.app.core_app.alloc,
        utf16,
    ) catch |err| {
        log.warn("unable to decode TSF preedit error={}", .{err});
        return;
    };
    defer self.app.core_app.alloc.free(utf8);
    self.core_surface.preeditCallback(if (utf8.len == 0) null else utf8) catch |err|
        log.warn("unable to update TSF preedit error={}", .{err});
}

fn tsfCommit(userdata: ?*anyopaque, value: []const u16) void {
    const self: *Surface = @ptrCast(@alignCast(userdata orelse return));
    if (!self.core_initialized or self.closing or value.len == 0) return;
    const utf8 = std.unicode.utf16LeToUtf8Alloc(
        self.app.core_app.alloc,
        value,
    ) catch |err| {
        log.warn("unable to decode TSF commit error={}", .{err});
        return;
    };
    defer self.app.core_app.alloc.free(utf8);
    _ = self.core_surface.keyCallback(.{
        .action = .press,
        .key = .unidentified,
        .mods = .{},
        .consumed_mods = .{},
        .composing = false,
        .utf8 = utf8,
    }) catch |err| log.warn("unable to commit TSF text error={}", .{err});
}

fn imeClientRect(point: apprt.IMEPos, dpi: c.UINT) ?c.RECT {
    if (dpi == 0) return null;
    const scale = @as(f64, @floatFromInt(dpi)) /
        @as(f64, @floatFromInt(c.USER_DEFAULT_SCREEN_DPI));
    const left = roundedLong(point.x * scale) orelse return null;
    const bottom = roundedLong(point.y * scale) orelse return null;
    const height = roundedLong(point.height * scale) orelse return null;

    // `imePoint` x/y/height are frontend-logical values. Its width is still in
    // renderer pixels for historical macOS reasons, so do not scale it twice.
    const width = roundedLong(point.width) orelse return null;
    return .{
        .left = left,
        .top = bottom - @max(1, height),
        .right = left + @max(1, width),
        .bottom = bottom,
    };
}

fn roundedLong(value: f64) ?c.LONG {
    if (!std.math.isFinite(value)) return null;
    const rounded = @round(value);
    if (rounded < @as(f64, @floatFromInt(std.math.minInt(c.LONG))) or
        rounded > @as(f64, @floatFromInt(std.math.maxInt(c.LONG)))) return null;
    return @intFromFloat(rounded);
}

pub fn refreshSystemSettings(self: *Surface) void {
    const dpi = c.GetDpiForWindow(self.host_hwnd);
    self.search_overlay.updateDpi(dpi) catch |err| {
        log.warn("unable to refresh native search font error={}", .{err});
    };
    self.key_state_overlay.updateDpi(dpi) catch |err| {
        log.warn("unable to refresh key-state font error={}", .{err});
    };
    self.readonly_overlay.updateDpi(dpi) catch |err| {
        log.warn("unable to refresh read-only font error={}", .{err});
    };
    self.child_exited_overlay.updateDpi(dpi) catch |err| {
        log.warn("unable to refresh child-exit font error={}", .{err});
    };
    self.progress_overlay.refreshSystemSettings();
    self.layoutHost();
}

pub fn minimumSize(self: *const Surface) ?apprt.SurfaceSize {
    return self.min_client_size;
}

pub fn maximumSize(self: *const Surface) ?apprt.SurfaceSize {
    return self.max_client_size;
}

fn handleKey(self: *Surface, message: c.UINT, wparam: c.WPARAM, lparam: c.LPARAM) bool {
    if (!self.core_initialized or self.closing) return false;
    if (win32_input.isSyntheticAltGrControlPress(
        self.hwnd,
        message,
        wparam,
        lparam,
    )) {
        self.altgr_synthetic_ctrl_down = true;
        self.altgr_alt_up_time = null;
        return true;
    }

    const release = message == c.WM_KEYUP or message == c.WM_SYSKEYUP;
    const physical_key = win32_input.keyFromScanCode(win32_input.messageScanCode(
        @intCast(wparam),
        lparam,
    ));
    const message_time: c.DWORD = @bitCast(c.GetMessageTime());
    if (self.altgr_synthetic_ctrl_down and release) {
        if (physical_key == .alt_right) {
            self.altgr_alt_up_time = message_time;
        } else if (physical_key == .control_left and
            win32_input.isSyntheticAltGrControlRelease(
                self.altgr_alt_up_time,
                message_time,
            ))
        {
            self.altgr_synthetic_ctrl_down = false;
            self.altgr_alt_up_time = null;
            return true;
        } else if (physical_key == .control_left and
            self.altgr_alt_up_time != null)
        {
            // The release was not the same-timestamp synthetic pair. Deliver
            // it as a real Control release and discard stale AltGr state.
            self.altgr_synthetic_ctrl_down = false;
            self.altgr_alt_up_time = null;
        }
    }

    var translated = win32_input.translateKey(message, wparam, lparam) catch |err| {
        log.warn("key translation failed error={}", .{err});
        return false;
    };
    const effect = self.core_surface.keyCallback(translated.finalize()) catch |err| {
        log.warn("key callback failed error={}", .{err});
        return false;
    };
    if (effect != .ignored) {
        self.cancelTsfComposition();
    }
    return effect != .ignored;
}

fn handleUtf16Character(self: *Surface, unit: u16) void {
    if (!self.core_initialized or self.closing) return;

    var utf8: [4]u8 = undefined;
    const text = self.utf16_input.push(unit, &utf8) catch |err| retry: {
        log.warn("invalid committed UTF-16 input error={}", .{err});
        // A non-low unit following an unmatched high surrogate is still the
        // start of valid new input. The decoder cleared the stale half before
        // returning the error, so preserve the current unit on one retry.
        break :retry self.utf16_input.push(unit, &utf8) catch return;
    } orelse return;
    self.core_surface.textCallback(text) catch |err|
        log.warn("committed text input failed error={}", .{err});
}

fn handleMouseMove(self: *Surface, lparam: c.LPARAM) void {
    if (!self.core_initialized or self.closing) return;
    self.trackMouseLeave();
    if (self.app.config.@"focus-follows-mouse") {
        self.window.surfaceHovered(self);
    }
    self.core_surface.cursorPosCallback(.{
        .x = @floatFromInt(signedLowWord(lparam)),
        .y = @floatFromInt(signedHighWord(lparam)),
    }, win32_input.currentModifiers()) catch |err|
        log.warn("cursor callback failed error={}", .{err});
}

fn handleMouseLeave(self: *Surface) void {
    self.tracking_mouse_leave = false;
    if (!self.core_initialized or self.closing) return;
    self.core_surface.cursorPosCallback(
        .{ .x = -1, .y = -1 },
        win32_input.currentModifiers(),
    ) catch |err| log.warn("mouse leave callback failed error={}", .{err});
}

fn trackMouseLeave(self: *Surface) void {
    if (self.tracking_mouse_leave) return;
    var event: c.TRACKMOUSEEVENT = .{
        .cbSize = @sizeOf(c.TRACKMOUSEEVENT),
        .dwFlags = c.TME_LEAVE,
        .hwndTrack = self.hwnd,
        .dwHoverTime = 0,
    };
    if (c.TrackMouseEvent(&event) != 0) {
        self.tracking_mouse_leave = true;
    } else {
        log.warn("unable to track mouse leave error={d}", .{c.GetLastError()});
    }
}

fn handleMouseButton(
    self: *Surface,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) void {
    if (!self.core_initialized or self.closing) return;
    self.core_surface.cursorPosCallback(.{
        .x = @floatFromInt(signedLowWord(lparam)),
        .y = @floatFromInt(signedHighWord(lparam)),
    }, win32_input.currentModifiers()) catch |err|
        log.warn("button cursor callback failed error={}", .{err});
    const pressed = switch (message) {
        c.WM_LBUTTONDOWN, c.WM_RBUTTONDOWN, c.WM_MBUTTONDOWN, c.WM_XBUTTONDOWN => true,
        else => false,
    };
    const button: inputpkg.MouseButton = switch (message) {
        c.WM_LBUTTONDOWN, c.WM_LBUTTONUP => .left,
        c.WM_RBUTTONDOWN, c.WM_RBUTTONUP => .right,
        c.WM_MBUTTONDOWN, c.WM_MBUTTONUP => .middle,
        c.WM_XBUTTONDOWN, c.WM_XBUTTONUP => if (((wparam >> 16) & 0xffff) == c.XBUTTON1)
            .four
        else
            .five,
        else => unreachable,
    };
    const button_mask: u8 = switch (button) {
        .left => 1 << 0,
        .right => 1 << 1,
        .middle => 1 << 2,
        .four => 1 << 3,
        .five => 1 << 4,
        else => unreachable,
    };
    if (pressed) {
        _ = c.SetFocus(self.hwnd);
        if (self.pressed_mouse_buttons == 0) _ = c.SetCapture(self.hwnd);
        self.pressed_mouse_buttons |= button_mask;
    } else {
        self.pressed_mouse_buttons &= ~button_mask;
        if (self.pressed_mouse_buttons == 0 and c.GetCapture() == self.hwnd) {
            _ = c.ReleaseCapture();
        }
    }
    _ = self.core_surface.mouseButtonCallback(
        if (pressed) .press else .release,
        button,
        win32_input.currentModifiers(),
    ) catch |err| log.warn("mouse button callback failed error={}", .{err});
}

fn cancelMouseCapture(self: *Surface, release_capture: bool) void {
    const pressed = self.pressed_mouse_buttons;
    self.pressed_mouse_buttons = 0;
    if (release_capture and c.GetCapture() == self.hwnd) _ = c.ReleaseCapture();
    if (!self.core_initialized or self.closing) return;

    const buttons = [_]struct { mask: u8, button: inputpkg.MouseButton }{
        .{ .mask = 1 << 0, .button = .left },
        .{ .mask = 1 << 1, .button = .right },
        .{ .mask = 1 << 2, .button = .middle },
        .{ .mask = 1 << 3, .button = .four },
        .{ .mask = 1 << 4, .button = .five },
    };
    for (buttons) |entry| {
        if (pressed & entry.mask == 0) continue;
        _ = self.core_surface.mouseButtonCallback(
            .release,
            entry.button,
            win32_input.currentModifiers(),
        ) catch |err| log.warn("mouse capture release failed error={}", .{err});
    }
}

fn handleMouseWheel(
    self: *Surface,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) void {
    if (!self.core_initialized or self.closing) return;
    var point: c.POINT = .{
        .x = signedLowWord(lparam),
        .y = signedHighWord(lparam),
    };
    if (c.ScreenToClient(self.hwnd, &point) != 0) {
        self.core_surface.cursorPosCallback(.{
            .x = @floatFromInt(point.x),
            .y = @floatFromInt(point.y),
        }, win32_input.currentModifiers()) catch |err|
            log.warn("wheel cursor callback failed error={}", .{err});
    }
    const raw: u16 = @truncate(wparam >> 16);
    const delta: i16 = @bitCast(raw);
    const ticks = @as(f64, @floatFromInt(delta)) / c.WHEEL_DELTA;
    self.core_surface.scrollCallback(
        if (message == c.WM_MOUSEHWHEEL) ticks else 0,
        if (message == c.WM_MOUSEWHEEL) ticks else 0,
        .{},
    ) catch |err| log.warn("mouse wheel callback failed error={}", .{err});
}

const ClipboardReadResult = enum { complete, busy };

fn readClipboard(self: *Surface, request: apprt.ClipboardRequest) !ClipboardReadResult {
    if (c.OpenClipboard(self.hwnd) == 0) return .busy;
    const alloc = self.app.core_app.alloc;
    const text = read: {
        defer _ = c.CloseClipboard();

        const handle = c.GetClipboardData(c.CF_UNICODETEXT) orelse
            break :read try alloc.dupeZ(u8, "");
        const byte_size = c.GlobalSize(handle);
        if (byte_size < @sizeOf(u16)) break :read try alloc.dupeZ(u8, "");

        const locked = c.GlobalLock(handle) orelse return error.GlobalLockFailed;
        defer _ = c.GlobalUnlock(handle);

        const units: [*]const u16 = @ptrCast(@alignCast(locked));
        const available = units[0 .. byte_size / @sizeOf(u16)];
        const length = std.mem.indexOfScalar(u16, available, 0) orelse
            available.len;
        break :read try std.unicode.utf16LeToUtf8AllocZ(
            alloc,
            available[0..length],
        );
    };
    defer alloc.free(text);

    try self.completeClipboardRead(request, text);
    return .complete;
}

fn completeClipboardRead(
    self: *Surface,
    request: apprt.ClipboardRequest,
    text: [:0]const u8,
) !void {
    self.core_surface.completeClipboardRequest(request, text, false) catch |err| switch (err) {
        error.UnsafePaste, error.UnauthorizedPaste => {
            const result = c.MessageBoxW(
                self.window.hwnd,
                std.unicode.utf8ToUtf16LeStringLiteral(
                    "The clipboard operation requires confirmation. Continue?",
                ),
                native.default_window_title,
                c.MB_ICONWARNING | c.MB_OKCANCEL | c.MB_DEFBUTTON2,
            );
            if (result == c.IDOK) try self.core_surface.completeClipboardRequest(
                request,
                text,
                true,
            );
        },
        else => return err,
    };
}

fn scheduleClipboardRead(
    self: *Surface,
    request: apprt.ClipboardRequest,
    attempts: u8,
) !bool {
    self.pending_clipboard_read = .{ .request = request, .attempts = attempts };
    if (c.SetTimer(self.hwnd, clipboard_read_timer, clipboard_retry_ms, null) == 0) {
        self.pending_clipboard_read = null;
        return error.SetClipboardTimerFailed;
    }
    return true;
}

fn writeClipboard(self: *Surface, text: [:0]const u16) !bool {
    const unit_count = std.math.add(usize, text.len, 1) catch
        return error.ClipboardTooLarge;
    const byte_size = std.math.mul(usize, unit_count, @sizeOf(u16)) catch
        return error.ClipboardTooLarge;
    const memory = c.GlobalAlloc(c.GMEM_MOVEABLE, byte_size) orelse
        return error.GlobalAllocFailed;
    var memory_owned = true;
    defer if (memory_owned) {
        _ = c.GlobalFree(memory);
    };
    const locked = c.GlobalLock(memory) orelse return error.GlobalLockFailed;
    const destination: [*]u16 = @ptrCast(@alignCast(locked));
    @memcpy(destination[0..unit_count], text.ptr[0..unit_count]);
    _ = c.GlobalUnlock(memory);

    if (c.OpenClipboard(self.hwnd) == 0) return false;
    defer _ = c.CloseClipboard();

    // Populate the replacement before clearing the existing clipboard so an
    // allocation failure never destroys the user's data.
    if (c.EmptyClipboard() == 0) return error.EmptyClipboardFailed;
    if (c.SetClipboardData(c.CF_UNICODETEXT, memory) == null)
        return error.SetClipboardDataFailed;
    // SetClipboardData owns the allocation after success.
    memory_owned = false;
    return true;
}

fn handleTimer(self: *Surface, timer: c.WPARAM) void {
    switch (timer) {
        clipboard_read_timer => {
            const pending = self.pending_clipboard_read orelse return;
            if (self.readClipboard(pending.request)) |result| switch (result) {
                .complete => {
                    _ = c.KillTimer(self.hwnd, clipboard_read_timer);
                    self.pending_clipboard_read = null;
                },
                .busy => {
                    if (pending.attempts >= clipboard_max_attempts) {
                        log.warn("clipboard remained locked after {d} attempts", .{pending.attempts});
                        _ = c.KillTimer(self.hwnd, clipboard_read_timer);
                        self.pending_clipboard_read = null;
                    } else {
                        self.pending_clipboard_read.?.attempts += 1;
                    }
                },
            } else |err| {
                log.warn("clipboard read failed error={}", .{err});
                _ = c.KillTimer(self.hwnd, clipboard_read_timer);
                self.pending_clipboard_read = null;
            }
        },
        clipboard_write_timer => {
            const pending = self.pending_clipboard_write orelse return;
            if (self.writeClipboard(pending.text)) |complete| {
                if (complete) {
                    _ = c.KillTimer(self.hwnd, clipboard_write_timer);
                    self.app.core_app.alloc.free(pending.text);
                    self.pending_clipboard_write = null;
                } else if (pending.attempts >= clipboard_max_attempts) {
                    log.warn("clipboard remained locked after {d} attempts", .{pending.attempts});
                    _ = c.KillTimer(self.hwnd, clipboard_write_timer);
                    self.app.core_app.alloc.free(pending.text);
                    self.pending_clipboard_write = null;
                } else self.pending_clipboard_write.?.attempts += 1;
            } else |err| {
                log.warn("clipboard write failed error={}", .{err});
                _ = c.KillTimer(self.hwnd, clipboard_write_timer);
                self.app.core_app.alloc.free(pending.text);
                self.pending_clipboard_write = null;
            }
        },
        else => {},
    }
}

fn cancelClipboardOperations(self: *Surface) void {
    if (self.hwnd != null) {
        _ = c.KillTimer(self.hwnd, clipboard_read_timer);
        _ = c.KillTimer(self.hwnd, clipboard_write_timer);
    }
    self.pending_clipboard_read = null;
    if (self.pending_clipboard_write) |pending| {
        self.app.core_app.alloc.free(pending.text);
        self.pending_clipboard_write = null;
    }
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
    surface.accessibility_id = 0;
    surface.accessibility_flush = .{};
    surface.closing = false;
    surface.inactive_overlay_visible = false;
    surface.title_state = .init(alloc);
    surface.pending_clipboard_read = null;
    surface.pending_clipboard_write = null;
    return surface;
}

test "Win32 surface host preserves renderer identity and child layout" {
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
    };

    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const parent_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttySurfaceHostParentTest",
    );
    const host_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttySurfaceHostTest",
    );
    const parent_wc: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = TestWindow.windowProc,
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
    const host_wc: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = hostWindowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = host_class,
        .hIconSm = null,
    };
    try testing.expect(c.RegisterClassExW(&host_wc) != 0);
    defer _ = c.UnregisterClassW(host_class, instance);

    const parent = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW,
        parent_class,
        null,
        c.WS_OVERLAPPEDWINDOW | c.WS_CLIPCHILDREN,
        -32_000,
        -32_000,
        400,
        300,
        null,
        null,
        instance,
        null,
    ) orelse return error.CreateTestWindowFailed;
    defer _ = c.DestroyWindow(parent);

    var surface: Surface = undefined;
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
    surface.core_initialized = false;
    surface.uia_text_provider = null;
    surface.accessibility_id = 0;
    surface.closing = false;
    surface.inactive_overlay_visible = false;
    const host = c.CreateWindowExW(
        0,
        host_class,
        null,
        c.WS_CHILD | c.WS_CLIPCHILDREN,
        0,
        0,
        320,
        200,
        parent,
        null,
        instance,
        &surface,
    ) orelse return error.CreateTestHostFailed;
    defer _ = c.DestroyWindow(host);

    const static_class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const renderer = c.CreateWindowExW(
        0,
        static_class,
        null,
        c.WS_CHILD,
        0,
        0,
        1,
        1,
        host,
        null,
        instance,
        null,
    ) orelse return error.CreateTestRendererFailed;
    surface.hwnd = renderer;
    try testing.expect(c.SetWindowPos(
        host,
        null,
        0,
        0,
        321,
        201,
        c.SWP_NOMOVE | c.SWP_NOZORDER | c.SWP_NOACTIVATE,
    ) != 0);

    const overlay = c.CreateWindowExW(
        0,
        static_class,
        null,
        c.WS_CHILD,
        0,
        0,
        321,
        201,
        host,
        null,
        instance,
        null,
    ) orelse return error.CreateTestOverlayFailed;
    surface.overlay_hwnd = overlay;

    var renderer_rect: c.RECT = undefined;
    try testing.expect(c.GetClientRect(renderer, &renderer_rect) != 0);
    try testing.expectEqual(@as(c.LONG, 321), renderer_rect.right);
    try testing.expectEqual(@as(c.LONG, 201), renderer_rect.bottom);
    try testing.expectEqual(host, c.GetParent(renderer));
    try testing.expectEqual(host, c.GetParent(overlay));
    try testing.expect(surface.containsHwnd(renderer));
    try testing.expect(surface.containsHwnd(overlay));
    try testing.expect(c.SetWindowPos(
        overlay,
        null,
        0,
        0,
        0,
        0,
        c.SWP_NOMOVE | c.SWP_NOSIZE | c.SWP_NOACTIVATE,
    ) != 0);
    try testing.expectEqual(@as(c.HWND, null), c.GetWindow(overlay, c.GW_HWNDPREV));
    try testing.expectEqual(overlay, c.GetWindow(renderer, c.GW_HWNDPREV));
}

test "Win32 surface status actions are exact and coordinate native chrome" {
    const testing = std.testing;
    const Test = struct {
        readonly_disables: usize = 0,
        child_closes: usize = 0,

        fn readonlyDisableTest(userdata: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.readonly_disables += 1;
        }

        fn childExitedCloseTest(userdata: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.child_closes += 1;
        }

        fn search(_: *anyopaque, _: []const u8) void {}
        fn navigate(_: *anyopaque, _: NativeSearchOverlay.Direction) void {}
        fn end(_: *anyopaque) void {}
        fn focusChanged(_: *anyopaque, _: bool, _: usize) void {}
        fn layoutChanged(_: *anyopaque) void {}

        fn parentWindowProc(
            hwnd: c.HWND,
            message: c.UINT,
            wparam: c.WPARAM,
            lparam: c.LPARAM,
        ) callconv(.winapi) c.LRESULT {
            return c.DefWindowProcW(hwnd, message, wparam, lparam);
        }

        fn hostTestWindowProc(
            hwnd: c.HWND,
            message: c.UINT,
            wparam: c.WPARAM,
            lparam: c.LPARAM,
        ) callconv(.winapi) c.LRESULT {
            // The production WM_SHOWWINDOW path queries Window/Tab ownership,
            // which this deliberately minimal Surface fixture does not own.
            if (message == c.WM_SHOWWINDOW)
                return c.DefWindowProcW(hwnd, message, wparam, lparam);
            return hostWindowProc(hwnd, message, wparam, lparam);
        }
    };

    var common_controls: c.INITCOMMONCONTROLSEX = .{
        .dwSize = @sizeOf(c.INITCOMMONCONTROLSEX),
        .dwICC = c.ICC_STANDARD_CLASSES | c.ICC_PROGRESS_CLASS,
    };
    try testing.expect(c.InitCommonControlsEx(&common_controls) != 0);
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const parent_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttySurfaceStatusParentTest",
    );
    const host_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttySurfaceStatusHostTest",
    );
    const search_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttySurfaceStatusSearchTest",
    );
    const parent_wc: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = Test.parentWindowProc,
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
    const host_wc: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = Test.hostTestWindowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = host_class,
        .hIconSm = null,
    };
    try testing.expect(c.RegisterClassExW(&host_wc) != 0);
    defer _ = c.UnregisterClassW(host_class, instance);
    const search_wc: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = NativeSearchOverlay.windowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = c.GetSysColorBrush(c.COLOR_WINDOW),
        .lpszMenuName = null,
        .lpszClassName = search_class,
        .hIconSm = null,
    };
    try testing.expect(c.RegisterClassExW(&search_wc) != 0);
    defer _ = c.UnregisterClassW(search_class, instance);

    const parent = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW | c.WS_EX_NOACTIVATE,
        parent_class,
        null,
        c.WS_OVERLAPPEDWINDOW | c.WS_CLIPCHILDREN,
        -32_000,
        -32_000,
        440,
        300,
        null,
        null,
        instance,
        null,
    ) orelse return error.CreateTestWindowFailed;
    defer _ = c.DestroyWindow(parent);

    var surface: Surface = undefined;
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
    surface.core_initialized = false;
    surface.uia_text_provider = null;
    surface.accessibility_id = 0;
    surface.closing = false;
    surface.inactive_overlay_visible = false;

    const host = c.CreateWindowExW(
        0,
        host_class,
        null,
        c.WS_CHILD | c.WS_VISIBLE | c.WS_CLIPCHILDREN,
        0,
        0,
        420,
        260,
        parent,
        null,
        instance,
        &surface,
    ) orelse return error.CreateTestHostFailed;
    const static_class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const renderer = c.CreateWindowExW(
        0,
        static_class,
        null,
        c.WS_CHILD | c.WS_VISIBLE,
        0,
        0,
        1,
        1,
        host,
        null,
        instance,
        null,
    ) orelse return error.CreateTestRendererFailed;
    surface.hwnd = renderer;

    var state: Test = .{};
    try surface.progress_overlay.init(instance, host, null);
    defer surface.progress_overlay.deinit();
    try surface.search_overlay.init(
        testing.allocator,
        instance,
        host,
        search_class,
        .{
            .userdata = &state,
            .search = Test.search,
            .navigate = Test.navigate,
            .end = Test.end,
            .focus_changed = Test.focusChanged,
            .layout_changed = Test.layoutChanged,
        },
    );
    defer surface.search_overlay.deinit();
    try surface.key_state_overlay.init(testing.allocator, instance, host);
    defer surface.key_state_overlay.deinit();
    try surface.readonly_overlay.init(instance, host, .{
        .userdata = &state,
        .disable = Test.readonlyDisableTest,
    });
    defer surface.readonly_overlay.deinit();
    try surface.child_exited_overlay.init(testing.allocator, instance, host, .{
        .userdata = &state,
        .close = Test.childExitedCloseTest,
    });
    defer surface.child_exited_overlay.deinit();

    _ = c.ShowWindow(parent, c.SW_SHOWNA);
    surface.layoutHost();

    var target_core: CoreSurface = undefined;
    target_core.rt_surface = &surface;
    var app: App = undefined;
    surface.app = &app;
    try testing.expect(!try app.performAction(.app, .progress_report, .{
        .state = .set,
        .progress = 1,
    }));
    try testing.expect(try app.performAction(
        .{ .surface = &target_core },
        .progress_report,
        .{ .state = .set, .progress = 37 },
    ));
    try testing.expect(surface.progress_overlay.isVisible());
    try testing.expectEqual(@as(u8, 37), surface.progress_overlay.model.position);
    surface.progress_enabled = false;
    try testing.expect(try app.performAction(
        .{ .surface = &target_core },
        .progress_report,
        .{ .state = .set, .progress = 99 },
    ));
    try testing.expect(!surface.progress_overlay.isVisible());
    surface.progress_enabled = true;
    try testing.expect(try app.performAction(
        .{ .surface = &target_core },
        .progress_report,
        .{ .state = .set, .progress = 37 },
    ));
    try testing.expect(!try app.performAction(.app, .readonly, .on));
    try testing.expect(!surface.readonly_overlay.isEnabled());
    try testing.expect(try app.performAction(
        .{ .surface = &target_core },
        .readonly,
        .on,
    ));
    try testing.expect(surface.readonly_overlay.isEnabled());
    try testing.expect(c.IsWindowVisible(surface.readonly_overlay.button) != 0);

    try testing.expect(!try app.performAction(.app, .show_child_exited, .{
        .exit_code = 1,
        .runtime_ms = 1,
    }));
    try testing.expect(!try app.performAction(
        .{ .surface = &target_core },
        .show_child_exited,
        .{ .exit_code = 1, .runtime_ms = 0 },
    ));
    try testing.expect(!surface.child_exited_overlay.isVisible());
    try testing.expect(try app.performAction(
        .{ .surface = &target_core },
        .show_child_exited,
        .{ .exit_code = 7, .runtime_ms = 1250 },
    ));
    try testing.expect(surface.child_exited_overlay.isVisible());
    try testing.expectEqual(
        @as(u32, 7),
        surface.child_exited_overlay.model.info.?.exit_code,
    );

    try surface.search_overlay.show("status");
    try surface.key_state_overlay.keyTable(.{ .activate = "resize" });
    surface.layoutHost();
    var search_rect: c.RECT = undefined;
    var readonly_rect: c.RECT = undefined;
    var child_rect: c.RECT = undefined;
    var key_rect: c.RECT = undefined;
    var progress_rect: c.RECT = undefined;
    try testing.expect(c.GetWindowRect(surface.search_overlay.hwnd, &search_rect) != 0);
    try testing.expect(c.GetWindowRect(
        surface.readonly_overlay.button,
        &readonly_rect,
    ) != 0);
    try testing.expect(c.GetWindowRect(
        surface.child_exited_overlay.message,
        &child_rect,
    ) != 0);
    try testing.expect(c.GetWindowRect(surface.key_state_overlay.hwnd, &key_rect) != 0);
    try testing.expect(c.GetWindowRect(surface.progress_overlay.hwnd, &progress_rect) != 0);
    try testing.expect(progress_rect.bottom <= search_rect.top);
    try testing.expect(readonly_rect.top >= search_rect.bottom);
    try testing.expect(key_rect.bottom <= child_rect.top);

    surface.search_overlay.corner = .bottom_right;
    surface.layoutHost();
    try testing.expect(c.GetWindowRect(surface.search_overlay.hwnd, &search_rect) != 0);
    try testing.expect(c.GetWindowRect(
        surface.child_exited_overlay.message,
        &child_rect,
    ) != 0);
    try testing.expect(search_rect.bottom <= child_rect.top);

    var renderer_rect: c.RECT = undefined;
    try testing.expect(c.GetClientRect(renderer, &renderer_rect) != 0);
    try testing.expectEqual(@as(c.LONG, 420), renderer_rect.right);
    try testing.expectEqual(@as(c.LONG, 260), renderer_rect.bottom);

    const dc = c.GetDC(host) orelse return error.GetTestDcFailed;
    defer _ = c.ReleaseDC(host, dc);
    try testing.expect(c.SendMessageW(
        host,
        c.WM_CTLCOLORBTN,
        @intFromPtr(dc),
        @bitCast(@intFromPtr(surface.readonly_overlay.button)),
    ) != 0);
    try testing.expect(c.SendMessageW(
        host,
        c.WM_CTLCOLORSTATIC,
        @intFromPtr(dc),
        @bitCast(@intFromPtr(surface.child_exited_overlay.message)),
    ) != 0);

    _ = c.SendMessageW(surface.readonly_overlay.button, c.BM_CLICK, 0, 0);
    try testing.expectEqual(@as(usize, 1), state.readonly_disables);
    _ = c.SendMessageW(surface.child_exited_overlay.close_button, c.BM_CLICK, 0, 0);
    _ = c.SendMessageW(surface.child_exited_overlay.close_button, c.BM_CLICK, 0, 0);
    try testing.expectEqual(@as(usize, 1), state.child_closes);

    _ = c.ShowWindow(parent, c.SW_HIDE);
    try testing.expect(c.IsWindowVisible(surface.progress_overlay.hwnd) == 0);
    try testing.expect(c.IsWindowVisible(surface.readonly_overlay.button) == 0);
    try testing.expect(surface.readonly_overlay.isEnabled());
    try testing.expect(surface.child_exited_overlay.isVisible());
    _ = c.ShowWindow(parent, c.SW_SHOWNA);
    try testing.expect(c.IsWindowVisible(surface.progress_overlay.hwnd) != 0);
    try testing.expect(c.IsWindowVisible(surface.readonly_overlay.button) != 0);

    surface.refreshSystemSettings();
    try testing.expect(surface.progress_overlay.isVisible());
    try testing.expect(surface.readonly_overlay.isEnabled());
    try testing.expect(surface.child_exited_overlay.isVisible());

    surface.closing = true;
    try testing.expect(!try app.performAction(
        .{ .surface = &target_core },
        .readonly,
        .off,
    ));
    try testing.expect(surface.readonly_overlay.isEnabled());
    try testing.expect(!try app.performAction(
        .{ .surface = &target_core },
        .show_child_exited,
        .{ .exit_code = 9, .runtime_ms = 2500 },
    ));
    try testing.expectEqual(
        @as(u32, 7),
        surface.child_exited_overlay.model.info.?.exit_code,
    );
    try testing.expect(!try app.performAction(
        .{ .surface = &target_core },
        .progress_report,
        .{ .state = .set, .progress = 99 },
    ));
    try testing.expectEqual(@as(u8, 37), surface.progress_overlay.model.position);
}

test "Win32 split Surface tree preserves stable ownership" {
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
    try testing.expectEqual(@as(usize, 1), first.ref_count);
    try testing.expectEqual(@as(usize, 1), second.ref_count);

    var combined = try first_tree.split(alloc, .root, .right, 0.5, &second_tree);
    defer combined.deinit();
    try testing.expectEqual(@as(usize, 2), first.ref_count);
    try testing.expectEqual(@as(usize, 2), second.ref_count);
    var it = combined.iterator();
    var found_first = false;
    var second_handle: ?Tree.Node.Handle = null;
    while (it.next()) |entry| {
        if (entry.view == first) found_first = true;
        if (entry.view == second) second_handle = entry.handle;
    }
    try testing.expect(found_first);
    try testing.expect(second_handle != null);

    // Releasing the source versions leaves the exact same pointers alive in
    // the replacement tree.
    first_tree.deinit();
    first_tree = .empty;
    second_tree.deinit();
    second_tree = .empty;
    try testing.expectEqual(@as(usize, 1), first.ref_count);
    try testing.expectEqual(@as(usize, 1), second.ref_count);

    var removed = try combined.remove(alloc, second_handle.?);
    defer removed.deinit();
    var removed_it = removed.iterator();
    try testing.expectEqual(first, removed_it.next().?.view);
    try testing.expectEqual(@as(usize, 2), first.ref_count);
    try testing.expectEqual(@as(usize, 1), second.ref_count);

    // Combined owns the removed pane until its version is released; removed
    // owns the survivor. TestingAllocator verifies both final unrefs destroy
    // their allocations exactly once.
    combined.deinit();
    combined = .empty;
    removed.deinit();
    removed = .empty;
}

test "Win32 split overlay is layered and input transparent" {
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

        fn hasStyle(hwnd: c.HWND, index: c_int, style: c.DWORD) bool {
            const value: c.DWORD = @truncate(@as(usize, @bitCast(
                c.GetWindowLongPtrW(hwnd, index),
            )));
            return value & style == style;
        }
    };

    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const parent_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttySplitOverlayParentTest",
    );
    const overlay_class = std.unicode.utf8ToUtf16LeStringLiteral(
        "GhosttySplitOverlayChildTest",
    );
    const static_class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const parent_wc: c.WNDCLASSEXW = .{
        .cbSize = @sizeOf(c.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = TestWindow.windowProc,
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
        .lpfnWndProc = overlayWindowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = null,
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
        320,
        240,
        null,
        null,
        instance,
        null,
    ) orelse return error.CreateTestWindowFailed;
    defer _ = c.DestroyWindow(parent);
    const base = c.CreateWindowExW(
        0,
        static_class,
        null,
        c.WS_CHILD | c.WS_VISIBLE,
        0,
        0,
        100,
        100,
        parent,
        null,
        instance,
        null,
    ) orelse return error.CreateTestBaseChildFailed;

    var surface: Surface = undefined;
    surface.uia_text_provider = null;
    surface.accessibility_id = 0;
    const overlay = c.CreateWindowExW(
        c.WS_EX_LAYERED | c.WS_EX_TRANSPARENT | c.WS_EX_NOACTIVATE,
        overlay_class,
        null,
        c.WS_CHILD,
        0,
        0,
        100,
        100,
        parent,
        null,
        instance,
        &surface,
    ) orelse return error.CreateTestOverlayFailed;

    try testing.expectEqual(parent, c.GetParent(overlay));
    try testing.expect(TestWindow.hasStyle(
        overlay,
        c.GWL_EXSTYLE,
        c.WS_EX_LAYERED | c.WS_EX_TRANSPARENT | c.WS_EX_NOACTIVATE,
    ));
    try testing.expect(c.SetLayeredWindowAttributes(overlay, 0, 128, c.LWA_ALPHA) != 0);
    try testing.expectEqual(@as(c.LRESULT, c.HTTRANSPARENT), c.SendMessageW(
        overlay,
        c.WM_NCHITTEST,
        0,
        0,
    ));
    try testing.expectEqual(@as(c.LRESULT, c.MA_NOACTIVATE), c.SendMessageW(
        overlay,
        c.WM_MOUSEACTIVATE,
        0,
        0,
    ));

    try testing.expect(c.SetWindowPos(
        overlay,
        c.HWND_TOP,
        0,
        0,
        100,
        100,
        c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW,
    ) != 0);
    try testing.expect(TestWindow.hasStyle(overlay, c.GWL_STYLE, c.WS_VISIBLE));
    try testing.expectEqual(@as(c.HWND, null), c.GetWindow(overlay, c.GW_HWNDPREV));
    try testing.expectEqual(overlay, c.GetWindow(base, c.GW_HWNDPREV));
    _ = c.ShowWindow(overlay, c.SW_HIDE);
    try testing.expect(!TestWindow.hasStyle(overlay, c.GWL_STYLE, c.WS_VISIBLE));
}

test "signed mouse coordinates" {
    const testing = std.testing;
    const value: usize = (@as(usize, @as(u16, @bitCast(@as(i16, -4)))) << 16) |
        @as(u16, @bitCast(@as(i16, -2)));
    try testing.expectEqual(@as(i16, -2), signedLowWord(@bitCast(value)));
    try testing.expectEqual(@as(i16, -4), signedHighWord(@bitCast(value)));
}

test "Win32 TSF IME client rectangle scales logical axes only" {
    const testing = std.testing;
    const point: apprt.IMEPos = .{
        .x = 10,
        .y = 20,
        .width = 8,
        .height = 4,
    };
    try testing.expectEqual(
        c.RECT{ .left = 10, .top = 16, .right = 18, .bottom = 20 },
        imeClientRect(point, 96).?,
    );
    try testing.expectEqual(
        c.RECT{ .left = 15, .top = 24, .right = 23, .bottom = 30 },
        imeClientRect(point, 144).?,
    );
    try testing.expectEqual(
        c.RECT{ .left = 20, .top = 32, .right = 28, .bottom = 40 },
        imeClientRect(point, 192).?,
    );
    try testing.expect(imeClientRect(point, 0) == null);
}

test "Win32 accessibility input echo is bounded Unicode text only" {
    const testing = std.testing;
    var output: [UiaTextEvents.max_echo_units]u16 = undefined;
    const input = "text 日本語 😀\n";
    const expected = std.unicode.utf8ToUtf16LeStringLiteral("text 日本語 😀\n");
    try testing.expectEqualSlices(
        u16,
        expected,
        accessibilityEchoUnits(input, &output).?,
    );
    try testing.expect(accessibilityEchoUnits("\x1b[A", &output) == null);
    try testing.expect(accessibilityEchoUnits("\x03", &output) == null);
    try testing.expect(accessibilityEchoUnits("\xc2\x80", &output) == null);

    const oversized = try testing.allocator.alloc(u8, UiaTextEvents.max_echo_units + 1);
    defer testing.allocator.free(oversized);
    @memset(oversized, 'a');
    try testing.expectEqual(
        UiaTextEvents.max_echo_units,
        accessibilityEchoUnits(oversized, &output).?.len,
    );
}

test "Win32 prepared accessibility input owns its Unicode units" {
    const testing = std.testing;
    var source = [_]u8{ 'a', 'b', 'c' };
    var result: AccessibilityInput = undefined;
    const input = accessibilityEchoUnits(&source, &result.units).?;
    result.len = input.len;
    @memset(source[0..], 'x');

    try testing.expectEqualSlices(
        u16,
        &.{ 'a', 'b', 'c' },
        result.units[0..result.len],
    );
}

test "Win32 accessibility native flush coalesces and preserves next turn" {
    const testing = std.testing;
    var state: AccessibilityFlush = .{};

    // No UIA client means geometry invalidation never gates an App scan.
    try testing.expect(!state.schedule());
    state.setArmed(true);

    // One pending bit represents an arbitrarily large native message burst.
    try testing.expect(state.schedule());
    try testing.expect(!state.schedule());
    try testing.expect(state.take());
    try testing.expect(!state.take());

    // The flush clears before provider work, so a reentrant geometry callback
    // owns a separate next-turn request rather than being overwritten.
    try testing.expect(state.schedule());
    try testing.expect(state.pending);
    state.setArmed(false);
    try testing.expect(!state.pending);
    try testing.expect(!state.schedule());
}
