//! App-owned Text Services Framework thread-manager lifecycle.

const TsfManager = @This();

const std = @import("std");
const c = @import("../../os/windows/c.zig").c;
const TsfTextStore = @import("TsfTextStore.zig");

// msctf.h declares these COM identifiers as externs. Keeping the authoritative
// SDK values here avoids requiring uuid.lib or a C INITGUID translation unit.
const clsid_thread_manager: c.GUID = .{
    .Data1 = 0x529a9e6b,
    .Data2 = 0x6587,
    .Data3 = 0x4f23,
    .Data4 = .{ 0xab, 0x9e, 0x9c, 0x7d, 0x68, 0x3e, 0x3c, 0x50 },
};
const iid_thread_manager: c.GUID = .{
    .Data1 = 0xaa80e801,
    .Data2 = 0x2021,
    .Data3 = 0x11d2,
    .Data4 = .{ 0x93, 0xe0, 0x00, 0x60, 0xb0, 0x67, 0xb8, 0x6e },
};
const iid_keystroke_manager: c.GUID = .{
    .Data1 = 0xaa80e7f0,
    .Data2 = 0x2021,
    .Data3 = 0x11d2,
    .Data4 = .{ 0x93, 0xe0, 0x00, 0x60, 0xb0, 0x67, 0xb8, 0x6e },
};
const iid_context_owner_composition_services: c.GUID = .{
    .Data1 = 0x86462810,
    .Data2 = 0x593b,
    .Data3 = 0x4916,
    .Data4 = .{ 0x97, 0x64, 0x19, 0xc0, 0x8e, 0x9c, 0xe1, 0x10 },
};

thread_manager: ?*c.ITfThreadMgr = null,
keystroke_manager: ?*c.ITfKeystrokeMgr = null,
client_id: c.TfClientId = c.TF_CLIENTID_NULL,
ui_thread_id: c.DWORD = 0,

pub fn init(self: *TsfManager) !void {
    std.debug.assert(self.thread_manager == null);
    std.debug.assert(self.keystroke_manager == null);

    var raw: ?*anyopaque = null;
    const create_hr = c.CoCreateInstance(
        &clsid_thread_manager,
        null,
        c.CLSCTX_INPROC_SERVER,
        &iid_thread_manager,
        &raw,
    );
    if (create_hr < 0 or raw == null) return error.CreateThreadManagerFailed;
    const manager: *c.ITfThreadMgr = @ptrCast(@alignCast(raw.?));
    errdefer _ = call(manager, "Release", .{});

    var client_id: c.TfClientId = c.TF_CLIENTID_NULL;
    const activate_hr = call(manager, "Activate", .{&client_id});
    if (activate_hr < 0 or client_id == c.TF_CLIENTID_NULL)
        return error.ActivateThreadManagerFailed;
    errdefer _ = call(manager, "Deactivate", .{});

    raw = null;
    const query_hr = call(manager, "QueryInterface", .{
        &iid_keystroke_manager,
        &raw,
    });
    if (query_hr < 0 or raw == null) return error.QueryKeystrokeManagerFailed;

    self.* = .{
        .thread_manager = manager,
        .keystroke_manager = @ptrCast(@alignCast(raw.?)),
        .client_id = client_id,
        .ui_thread_id = c.GetCurrentThreadId(),
    };
}

pub fn deinit(self: *TsfManager) void {
    if (self.thread_manager == null) {
        self.* = .{};
        return;
    }
    std.debug.assert(c.GetCurrentThreadId() == self.ui_thread_id);

    if (self.keystroke_manager) |manager| {
        _ = call(manager, "Release", .{});
    }
    if (self.thread_manager) |manager| {
        if (call(manager, "Deactivate", .{}) < 0) {
            // There is no recovery during App teardown, but still release the
            // manager so COM ownership remains balanced.
        }
        _ = call(manager, "Release", .{});
    }
    self.* = .{};
}

pub fn available(self: *const TsfManager) bool {
    return self.thread_manager != null;
}

pub fn threadManager(self: *TsfManager) ?*c.ITfThreadMgr {
    if (self.thread_manager != null)
        std.debug.assert(c.GetCurrentThreadId() == self.ui_thread_id);
    return self.thread_manager;
}

pub fn keystrokeManager(self: *TsfManager) ?*c.ITfKeystrokeMgr {
    if (self.keystroke_manager != null)
        std.debug.assert(c.GetCurrentThreadId() == self.ui_thread_id);
    return self.keystroke_manager;
}

pub fn clientId(self: *const TsfManager) c.TfClientId {
    return self.client_id;
}

/// Offer one renderer key message to the active TSF text service. Returning
/// true means neither DispatchMessage nor Ghostty's direct ToUnicodeEx path may
/// process the message again.
pub fn handleKey(
    self: *TsfManager,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) bool {
    const manager = self.keystrokeManager() orelse return false;
    var eaten: c.BOOL = c.FALSE;
    const test_hr = switch (message) {
        c.WM_KEYDOWN => call(manager, "TestKeyDown", .{ wparam, lparam, &eaten }),
        c.WM_KEYUP => call(manager, "TestKeyUp", .{ wparam, lparam, &eaten }),
        else => return false,
    };
    if (test_hr < 0 or eaten == c.FALSE) return false;

    eaten = c.FALSE;
    const key_hr = switch (message) {
        c.WM_KEYDOWN => call(manager, "KeyDown", .{ wparam, lparam, &eaten }),
        c.WM_KEYUP => call(manager, "KeyUp", .{ wparam, lparam, &eaten }),
        else => unreachable,
    };
    return key_hr >= 0 and eaten != c.FALSE;
}

/// Per-Surface document/context association. This value is owned by the
/// Surface and must be deinitialized on the same STA thread that initialized
/// it, before the renderer HWND and App thread manager are destroyed.
pub const Document = struct {
    manager: ?*TsfManager = null,
    store: ?*TsfTextStore = null,
    document_manager: ?*c.ITfDocumentMgr = null,
    context: ?*c.ITfContext = null,
    previous_document_manager: ?*c.ITfDocumentMgr = null,
    edit_cookie: c.TfEditCookie = 0,
    hwnd: c.HWND = null,
    active: bool = false,

    pub fn init(
        alloc: std.mem.Allocator,
        manager: *TsfManager,
        hwnd: c.HWND,
        callbacks: TsfTextStore.Callbacks,
    ) !Document {
        const thread_manager = manager.threadManager() orelse
            return error.ThreadManagerUnavailable;
        if (hwnd == null or c.IsWindow(hwnd) == 0) return error.InvalidDocumentWindow;

        const store = try TsfTextStore.create(alloc, hwnd, callbacks);
        errdefer store.release();

        var document_manager: ?*c.ITfDocumentMgr = null;
        if (call(thread_manager, "CreateDocumentMgr", .{&document_manager}) < 0 or
            document_manager == null) return error.CreateDocumentManagerFailed;
        errdefer _ = call(document_manager.?, "Release", .{});

        var context: ?*c.ITfContext = null;
        var edit_cookie: c.TfEditCookie = 0;
        if (call(document_manager.?, "CreateContext", .{
            manager.clientId(),
            @as(c.DWORD, 0),
            store.unknown(),
            &context,
            &edit_cookie,
        }) < 0 or context == null) return error.CreateContextFailed;
        errdefer _ = call(context.?, "Release", .{});

        if (call(document_manager.?, "Push", .{context.?}) < 0)
            return error.PushContextFailed;
        errdefer _ = call(document_manager.?, "Pop", .{c.TF_POPF_ALL});

        var previous: ?*c.ITfDocumentMgr = null;
        if (call(thread_manager, "AssociateFocus", .{
            hwnd,
            document_manager.?,
            &previous,
        }) < 0) return error.AssociateFocusFailed;
        errdefer {
            var displaced: ?*c.ITfDocumentMgr = null;
            _ = call(thread_manager, "AssociateFocus", .{ hwnd, previous, &displaced });
            if (displaced) |value| _ = call(value, "Release", .{});
            if (previous) |value| _ = call(value, "Release", .{});
        }

        return .{
            .manager = manager,
            .store = store,
            .document_manager = document_manager,
            .context = context,
            .previous_document_manager = previous,
            .edit_cookie = edit_cookie,
            .hwnd = hwnd,
            .active = true,
        };
    }

    pub fn deinit(self: *Document) void {
        if (!self.active) {
            self.* = .{};
            return;
        }
        const manager = self.manager orelse unreachable;
        std.debug.assert(c.GetCurrentThreadId() == manager.ui_thread_id);

        // Detach Zig ownership first. TSF can retain the COM store until the
        // context is popped, but no callback may reach the closing Surface.
        if (self.store) |store| store.detach();

        if (manager.threadManager()) |thread_manager| {
            if (self.hwnd != null and c.IsWindow(self.hwnd) != 0) {
                var displaced: ?*c.ITfDocumentMgr = null;
                _ = call(thread_manager, "AssociateFocus", .{
                    self.hwnd,
                    self.previous_document_manager,
                    &displaced,
                });
                if (displaced) |value| _ = call(value, "Release", .{});
            }
        }
        if (self.previous_document_manager) |previous|
            _ = call(previous, "Release", .{});
        if (self.document_manager) |document_manager| {
            _ = call(document_manager, "Pop", .{c.TF_POPF_ALL});
        }
        if (self.context) |context| _ = call(context, "Release", .{});
        if (self.document_manager) |document_manager|
            _ = call(document_manager, "Release", .{});
        if (self.store) |store| store.release();
        self.* = .{};
    }

    pub fn textStore(self: *Document) ?*TsfTextStore {
        return self.store;
    }

    /// Cancel Ghostty's transient composition and ask TSF to terminate its
    /// matching composition object so later updates cannot revive stale state.
    pub fn cancelComposition(self: *Document) void {
        if (!self.active) return;
        if (self.store) |store| store.cancelComposition();
        const context = self.context orelse return;
        var raw: ?*anyopaque = null;
        if (call(context, "QueryInterface", .{
            &iid_context_owner_composition_services,
            &raw,
        }) < 0 or raw == null) return;
        const services: *c.ITfContextOwnerCompositionServices = @ptrCast(@alignCast(raw.?));
        defer _ = call(services, "Release", .{});
        _ = call(services, "TerminateComposition", .{@as(?*c.ITfCompositionView, null)});
    }
};

inline fn call(
    object: anytype,
    comptime method: []const u8,
    args: anytype,
) @TypeOf(@call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args)) {
    return @call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args);
}

test "Win32 TSF manager activates and deactivates in an STA" {
    const testing = std.testing;
    const initialized = c.CoInitializeEx(
        null,
        c.COINIT_APARTMENTTHREADED | c.COINIT_DISABLE_OLE1DDE,
    );
    if (initialized < 0 and initialized != c.RPC_E_CHANGED_MODE)
        return error.CoInitializeFailed;
    defer if (initialized >= 0) c.CoUninitialize();

    var manager: TsfManager = .{};
    try manager.init();
    try testing.expect(manager.available());
    try testing.expect(manager.threadManager() != null);
    try testing.expect(manager.keystrokeManager() != null);
    try testing.expect(manager.clientId() != c.TF_CLIENTID_NULL);
    manager.deinit();
    try testing.expect(!manager.available());

    // Repeated teardown is intentionally harmless for partial App unwind.
    manager.deinit();
}

test "Win32 TSF document associates a hidden nonactivating HWND" {
    const testing = std.testing;
    const initialized = c.CoInitializeEx(
        null,
        c.COINIT_APARTMENTTHREADED | c.COINIT_DISABLE_OLE1DDE,
    );
    if (initialized < 0 and initialized != c.RPC_E_CHANGED_MODE)
        return error.CoInitializeFailed;
    defer if (initialized >= 0) c.CoUninitialize();

    const foreground_before = c.GetForegroundWindow();
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const static_class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const hwnd = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW | c.WS_EX_NOACTIVATE,
        static_class,
        null,
        c.WS_OVERLAPPED,
        -32_000,
        -32_000,
        100,
        50,
        null,
        null,
        instance,
        null,
    ) orelse return error.CreateTestWindowFailed;
    defer _ = c.DestroyWindow(hwnd);

    var manager: TsfManager = .{};
    try manager.init();
    defer manager.deinit();
    var document = try Document.init(testing.allocator, &manager, hwnd, .{});
    try testing.expect(document.active);
    try testing.expect(document.textStore() != null);
    document.cancelComposition();
    try testing.expectEqual(foreground_before, c.GetForegroundWindow());
    document.deinit();
    document.deinit();
    try testing.expectEqual(foreground_before, c.GetForegroundWindow());
}
