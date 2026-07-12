//! App-owned Text Services Framework thread-manager lifecycle.

const TsfManager = @This();

const std = @import("std");
const c = @import("../../os/windows/c.zig").c;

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
