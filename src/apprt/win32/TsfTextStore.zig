//! Refcounted TSF ACP text store for one terminal Surface.

const TsfTextStore = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const TsfModel = @import("TsfModel.zig");
const c = @import("../../os/windows/c.zig").c;

const iid_unknown: c.GUID = .{
    .Data1 = 0x00000000,
    .Data2 = 0x0000,
    .Data3 = 0x0000,
    .Data4 = .{ 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
};
const iid_text_store_acp: c.GUID = .{
    .Data1 = 0x28888fe3,
    .Data2 = 0xc2a0,
    .Data3 = 0x483a,
    .Data4 = .{ 0xa3, 0xea, 0x8c, 0xb1, 0xce, 0x51, 0xff, 0x3d },
};
const iid_text_store_acp_sink: c.GUID = .{
    .Data1 = 0x22d44c94,
    .Data2 = 0xa419,
    .Data3 = 0x4542,
    .Data4 = .{ 0xa2, 0x72, 0xae, 0x26, 0x09, 0x3e, 0xce, 0xcf },
};
const iid_composition_sink: c.GUID = .{
    .Data1 = 0x5f20aa40,
    .Data2 = 0xb57a,
    .Data3 = 0x4f34,
    .Data4 = .{ 0x96, 0xab, 0x35, 0x76, 0xf3, 0x77, 0xcc, 0x79 },
};
const iid_range_acp: c.GUID = .{
    .Data1 = 0x057a6296,
    .Data2 = 0x029b,
    .Data3 = 0x4154,
    .Data4 = .{ 0xb7, 0x9a, 0x0d, 0x46, 0x1d, 0x4e, 0xa9, 0x4c },
};
const connect_e_no_connection: c.HRESULT = @bitCast(@as(u32, 0x80040200));
const connect_e_advise_limit: c.HRESULT = @bitCast(@as(u32, 0x80040201));

pub const view_cookie: c.TsViewCookie = 0;

pub const Callbacks = struct {
    userdata: ?*anyopaque = null,
    preedit: ?*const fn (?*anyopaque, ?[]const u16) void = null,
    commit: ?*const fn (?*anyopaque, []const u16) void = null,
    text_rect: ?*const fn (?*anyopaque) ?c.RECT = null,
};

text_store: c.ITextStoreACP = .{ .lpVtbl = @constCast(&text_vtable) },
composition_sink: c.ITfContextOwnerCompositionSink = .{
    .lpVtbl = @constCast(&composition_vtable),
},
ref_count: std.atomic.Value(c.ULONG) = .init(1),
alloc: Allocator,
model: TsfModel,
ui_thread_id: c.DWORD,
hwnd: c.HWND,
callbacks: Callbacks,
sink: ?*c.ITextStoreACPSink = null,
sink_identity: ?*c.IUnknown = null,
sink_mask: c.DWORD = 0,
lock_flags: c.DWORD = 0,
pending_lock_flags: c.DWORD = 0,
pending_text_change: ?c.TS_TEXTCHANGE = null,
pending_selection_change: bool = false,
pending_preedit: bool = false,
pending_commit: ?[]u16 = null,
detached: bool = false,

pub fn create(
    alloc: Allocator,
    hwnd: c.HWND,
    callbacks: Callbacks,
) Allocator.Error!*TsfTextStore {
    const self = try alloc.create(TsfTextStore);
    self.* = .{
        .alloc = alloc,
        .model = .init(alloc),
        .ui_thread_id = c.GetCurrentThreadId(),
        .hwnd = hwnd,
        .callbacks = callbacks,
    };
    return self;
}

pub fn textStore(self: *TsfTextStore) *c.ITextStoreACP {
    return &self.text_store;
}

pub fn unknown(self: *TsfTextStore) *c.IUnknown {
    return @ptrCast(&self.text_store);
}

pub fn addRef(self: *TsfTextStore) void {
    _ = textAddRef(&self.text_store);
}

pub fn release(self: *TsfTextStore) void {
    _ = textRelease(&self.text_store);
}

pub fn setSnapshot(self: *TsfTextStore, value: []const u16) !void {
    self.assertUiThread();
    if (self.detached or self.model.compositionRange() != null) return;
    const previous_end = self.model.endACP();
    try self.model.setSnapshot(value);
    self.pending_text_change = .{
        .acpStart = 0,
        .acpOldEnd = @intCast(previous_end),
        .acpNewEnd = @intCast(value.len),
    };
    self.pending_selection_change = true;
    self.flushAfterLock();
}

pub fn cancelComposition(self: *TsfTextStore) void {
    self.assertUiThread();
    if (!self.model.cancelComposition()) return;
    self.pending_preedit = true;
    self.flushAfterLock();
}

/// Disconnect all Zig/Surface callbacks before document and HWND teardown.
/// The COM allocation may remain alive until TSF releases its last reference.
pub fn detach(self: *TsfTextStore) void {
    self.assertUiThread();
    if (self.detached) return;
    self.cancelComposition();
    self.callbacks = .{};
    self.hwnd = null;
    self.detached = true;
}

pub fn notifyLayoutChanged(self: *TsfTextStore) void {
    self.assertUiThread();
    if (self.lock_flags != 0) return;
    const sink = self.sink orelse return;
    if (self.sink_mask & c.TS_AS_LAYOUT_CHANGE == 0) return;
    _ = call(sink, "OnLayoutChange", .{ c.TS_LC_CHANGE, view_cookie });
}

fn destroy(self: *TsfTextStore) void {
    std.debug.assert(self.ref_count.load(.acquire) == 0);
    if (self.sink) |sink| _ = call(sink, "Release", .{});
    if (self.sink_identity) |identity| _ = call(identity, "Release", .{});
    if (self.pending_commit) |value| self.alloc.free(value);
    self.model.deinit();
    const alloc = self.alloc;
    self.* = undefined;
    alloc.destroy(self);
}

fn assertUiThread(self: *const TsfTextStore) void {
    std.debug.assert(c.GetCurrentThreadId() == self.ui_thread_id);
}

fn hasReadLock(self: *const TsfTextStore) bool {
    return self.lock_flags & c.TS_LF_READ != 0;
}

fn hasWriteLock(self: *const TsfTextStore) bool {
    return self.lock_flags & c.TS_LF_READWRITE == c.TS_LF_READWRITE;
}

fn queueTextChange(self: *TsfTextStore, change: TsfModel.TextChange) void {
    const value: c.TS_TEXTCHANGE = .{
        .acpStart = @intCast(change.start),
        .acpOldEnd = @intCast(change.old_end),
        .acpNewEnd = @intCast(change.new_end),
    };
    if (self.pending_text_change) |*pending| {
        pending.acpStart = @min(pending.acpStart, value.acpStart);
        pending.acpOldEnd = @max(pending.acpOldEnd, value.acpOldEnd);
        pending.acpNewEnd = value.acpNewEnd;
    } else {
        self.pending_text_change = value;
    }
    self.pending_selection_change = true;
    if (self.model.compositionRange() != null) self.pending_preedit = true;
}

fn flushAfterLock(self: *TsfTextStore) void {
    if (self.lock_flags != 0) return;

    if (self.pending_preedit) {
        self.pending_preedit = false;
        if (self.callbacks.preedit) |callback| {
            callback(self.callbacks.userdata, self.model.compositionText());
        }
    }
    if (self.pending_commit) |committed| {
        self.pending_commit = null;
        if (self.callbacks.commit) |callback|
            callback(self.callbacks.userdata, committed);
        self.alloc.free(committed);
    }

    const sink = self.sink orelse {
        self.pending_text_change = null;
        self.pending_selection_change = false;
        return;
    };
    if (self.pending_text_change) |change| {
        self.pending_text_change = null;
        if (self.sink_mask & c.TS_AS_TEXT_CHANGE != 0)
            _ = call(sink, "OnTextChange", .{ 0, &change });
    }
    if (self.pending_selection_change) {
        self.pending_selection_change = false;
        if (self.sink_mask & c.TS_AS_SEL_CHANGE != 0)
            _ = call(sink, "OnSelectionChange", .{});
    }
}

fn grantLock(self: *TsfTextStore, flags: c.DWORD) c.HRESULT {
    const sink = self.sink orelse return c.E_UNEXPECTED;
    std.debug.assert(self.lock_flags == 0);
    self.lock_flags = flags & (c.TS_LF_READWRITE | c.TS_LF_SYNC);
    const result = call(sink, "OnLockGranted", .{self.lock_flags});
    self.lock_flags = 0;
    self.flushAfterLock();
    return result;
}

fn drainPendingLock(self: *TsfTextStore) void {
    while (self.lock_flags == 0 and self.pending_lock_flags != 0) {
        const flags = self.pending_lock_flags;
        self.pending_lock_flags = 0;
        _ = self.grantLock(flags & ~@as(c.DWORD, c.TS_LF_SYNC));
    }
}

fn mergePendingLock(self: *TsfTextStore, flags: c.DWORD) void {
    const requested = flags & c.TS_LF_READWRITE;
    if (requested & c.TS_LF_READWRITE == c.TS_LF_READWRITE) {
        self.pending_lock_flags = c.TS_LF_READWRITE;
    } else if (self.pending_lock_flags == 0) {
        self.pending_lock_flags = c.TS_LF_READ;
    }
}

fn textQueryInterface(
    this: [*c]c.ITextStoreACP,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    if (riid == null or output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromText(this);
    if (guidEqual(riid, &iid_unknown) or guidEqual(riid, &iid_text_store_acp)) {
        output[0] = &self.text_store;
    } else if (guidEqual(riid, &iid_composition_sink)) {
        output[0] = &self.composition_sink;
    } else {
        return c.E_NOINTERFACE;
    }
    _ = textAddRef(&self.text_store);
    return c.S_OK;
}

fn textAddRef(this: [*c]c.ITextStoreACP) callconv(.c) c.ULONG {
    return fromText(this).ref_count.fetchAdd(1, .monotonic) + 1;
}

fn textRelease(this: [*c]c.ITextStoreACP) callconv(.c) c.ULONG {
    const self = fromText(this);
    const previous = self.ref_count.fetchSub(1, .release);
    std.debug.assert(previous > 0);
    if (previous != 1) return previous - 1;
    _ = self.ref_count.load(.acquire);
    self.destroy();
    return 0;
}

fn textAdviseSink(
    this: [*c]c.ITextStoreACP,
    riid: [*c]const c.GUID,
    unknown_: [*c]c.IUnknown,
    mask: c.DWORD,
) callconv(.c) c.HRESULT {
    if (riid == null or unknown_ == null) return c.E_INVALIDARG;
    if (!guidEqual(riid, &iid_text_store_acp_sink)) return c.E_INVALIDARG;
    const self = fromText(this);
    self.assertUiThread();

    var raw_sink: ?*anyopaque = null;
    const unknown_ptr: *c.IUnknown = @ptrCast(unknown_);
    if (call(unknown_ptr, "QueryInterface", .{ &iid_text_store_acp_sink, &raw_sink }) < 0 or
        raw_sink == null) return c.E_NOINTERFACE;
    const new_sink: *c.ITextStoreACPSink = @ptrCast(@alignCast(raw_sink.?));
    errdefer _ = call(new_sink, "Release", .{});

    var raw_identity: ?*anyopaque = null;
    if (call(unknown_ptr, "QueryInterface", .{ &iid_unknown, &raw_identity }) < 0 or
        raw_identity == null) return c.E_NOINTERFACE;
    const new_identity: *c.IUnknown = @ptrCast(@alignCast(raw_identity.?));
    errdefer _ = call(new_identity, "Release", .{});

    if (self.sink_identity) |identity| {
        if (identity != new_identity) return connect_e_advise_limit;
        self.sink_mask = mask;
        _ = call(new_identity, "Release", .{});
        _ = call(new_sink, "Release", .{});
        return c.S_OK;
    }
    self.sink = new_sink;
    self.sink_identity = new_identity;
    self.sink_mask = mask;
    return c.S_OK;
}

fn textUnadviseSink(
    this: [*c]c.ITextStoreACP,
    unknown_: [*c]c.IUnknown,
) callconv(.c) c.HRESULT {
    if (unknown_ == null) return c.E_INVALIDARG;
    const self = fromText(this);
    self.assertUiThread();
    const current = self.sink_identity orelse return connect_e_no_connection;

    var raw_identity: ?*anyopaque = null;
    const unknown_ptr: *c.IUnknown = @ptrCast(unknown_);
    if (call(unknown_ptr, "QueryInterface", .{ &iid_unknown, &raw_identity }) < 0 or
        raw_identity == null) return connect_e_no_connection;
    const identity: *c.IUnknown = @ptrCast(@alignCast(raw_identity.?));
    defer _ = call(identity, "Release", .{});
    if (identity != current) return connect_e_no_connection;

    if (self.sink) |sink| _ = call(sink, "Release", .{});
    _ = call(current, "Release", .{});
    self.sink = null;
    self.sink_identity = null;
    self.sink_mask = 0;
    return c.S_OK;
}

fn textRequestLock(
    this: [*c]c.ITextStoreACP,
    flags: c.DWORD,
    session_result: [*c]c.HRESULT,
) callconv(.c) c.HRESULT {
    if (session_result == null) return c.E_INVALIDARG;
    const self = fromText(this);
    self.assertUiThread();
    if (self.sink == null) return c.E_UNEXPECTED;
    const access = flags & c.TS_LF_READWRITE;
    if (access != c.TS_LF_READ and access != c.TS_LF_READWRITE)
        return c.E_INVALIDARG;

    if (self.lock_flags != 0) {
        if (flags & c.TS_LF_SYNC != 0) {
            session_result[0] = c.TS_E_SYNCHRONOUS;
        } else {
            self.mergePendingLock(flags);
            session_result[0] = c.TS_S_ASYNC;
        }
        return c.S_OK;
    }

    session_result[0] = self.grantLock(flags);
    self.drainPendingLock();
    return c.S_OK;
}

fn textGetStatus(
    this: [*c]c.ITextStoreACP,
    status: [*c]c.TS_STATUS,
) callconv(.c) c.HRESULT {
    if (status == null) return c.E_INVALIDARG;
    const self = fromText(this);
    self.assertUiThread();
    status[0] = .{ .dwDynamicFlags = 0, .dwStaticFlags = c.TS_SS_TRANSITORY };
    return c.S_OK;
}

fn textQueryInsert(
    this: [*c]c.ITextStoreACP,
    start: c.LONG,
    end: c.LONG,
    count: c.ULONG,
    result_start: [*c]c.LONG,
    result_end: [*c]c.LONG,
) callconv(.c) c.HRESULT {
    if (result_start == null or result_end == null) return c.E_INVALIDARG;
    const self = fromText(this);
    if (!self.hasReadLock()) return c.TS_E_NOLOCK;
    const range_ = self.model.queryInsert(start, end, count) catch |err|
        return modelHresult(err);
    result_start[0] = @intCast(range_.start);
    result_end[0] = @intCast(range_.end);
    return c.S_OK;
}

fn textGetSelection(
    this: [*c]c.ITextStoreACP,
    index: c.ULONG,
    count: c.ULONG,
    output: [*c]c.TS_SELECTION_ACP,
    fetched: [*c]c.ULONG,
) callconv(.c) c.HRESULT {
    if (fetched == null or (count > 0 and output == null)) return c.E_INVALIDARG;
    fetched[0] = 0;
    const self = fromText(this);
    if (!self.hasReadLock()) return c.TS_E_NOLOCK;
    if (count == 0) return c.S_OK;
    if (index != 0 and index != c.TS_DEFAULT_SELECTION) return c.TS_E_NOSELECTION;
    const selection = self.model.getSelection();
    output[0] = .{
        .acpStart = @intCast(selection.range.start),
        .acpEnd = @intCast(selection.range.end),
        .style = .{
            .ase = switch (selection.active_end) {
                .start => c.TS_AE_START,
                .end => c.TS_AE_END,
            },
            .fInterimChar = c.FALSE,
        },
    };
    fetched[0] = 1;
    return c.S_OK;
}

fn textSetSelection(
    this: [*c]c.ITextStoreACP,
    count: c.ULONG,
    selection: [*c]const c.TS_SELECTION_ACP,
) callconv(.c) c.HRESULT {
    if (count != 1 or selection == null) return c.E_INVALIDARG;
    const self = fromText(this);
    if (!self.hasWriteLock()) return c.TS_E_NOLOCK;
    self.model.setSelection(
        selection[0].acpStart,
        selection[0].acpEnd,
        if (selection[0].style.ase == c.TS_AE_START) .start else .end,
    ) catch |err| return modelHresult(err);
    self.pending_selection_change = true;
    return c.S_OK;
}

fn textGetText(
    this: [*c]c.ITextStoreACP,
    start: c.LONG,
    end: c.LONG,
    plain: [*c]c.WCHAR,
    plain_capacity: c.ULONG,
    plain_count: [*c]c.ULONG,
    runs: [*c]c.TS_RUNINFO,
    run_capacity: c.ULONG,
    run_count: [*c]c.ULONG,
    next: [*c]c.LONG,
) callconv(.c) c.HRESULT {
    if (plain_count == null or run_count == null or next == null or
        (plain_capacity > 0 and plain == null) or
        (run_capacity > 0 and runs == null)) return c.E_INVALIDARG;
    plain_count[0] = 0;
    run_count[0] = 0;
    next[0] = start;
    const self = fromText(this);
    if (!self.hasReadLock()) return c.TS_E_NOLOCK;
    var empty: [0]u16 = .{};
    const output = if (plain_capacity == 0) empty[0..] else plain[0..plain_capacity];
    const result = self.model.getText(start, end, output) catch |err|
        return modelHresult(err);
    plain_count[0] = result.copied;
    next[0] = @intCast(result.next);
    if (result.copied > 0 and run_capacity > 0) {
        runs[0] = .{ .uCount = result.copied, .type = c.TS_RT_PLAIN };
        run_count[0] = 1;
    }
    return c.S_OK;
}

fn textSetText(
    this: [*c]c.ITextStoreACP,
    _: c.DWORD,
    start: c.LONG,
    end: c.LONG,
    value: [*c]const c.WCHAR,
    count: c.ULONG,
    output: [*c]c.TS_TEXTCHANGE,
) callconv(.c) c.HRESULT {
    if (output == null or (count > 0 and value == null)) return c.E_INVALIDARG;
    const self = fromText(this);
    if (!self.hasWriteLock()) return c.TS_E_NOLOCK;
    const replacement = if (count == 0) &.{} else value[0..count];
    const change = self.model.replace(start, end, replacement) catch |err|
        return modelHresult(err);
    output[0] = textChange(change);
    self.queueTextChange(change);
    return c.S_OK;
}

fn textGetFormattedText(
    _: [*c]c.ITextStoreACP,
    _: c.LONG,
    _: c.LONG,
    output: [*c][*c]c.IDataObject,
) callconv(.c) c.HRESULT {
    if (output != null) output[0] = null;
    return c.E_NOTIMPL;
}

fn textGetEmbedded(
    _: [*c]c.ITextStoreACP,
    _: c.LONG,
    _: [*c]const c.GUID,
    _: [*c]const c.GUID,
    output: [*c][*c]c.IUnknown,
) callconv(.c) c.HRESULT {
    if (output != null) output[0] = null;
    return c.TS_E_NOOBJECT;
}

fn textQueryInsertEmbedded(
    _: [*c]c.ITextStoreACP,
    _: [*c]const c.GUID,
    _: [*c]const c.FORMATETC,
    insertable: [*c]c.BOOL,
) callconv(.c) c.HRESULT {
    if (insertable == null) return c.E_INVALIDARG;
    insertable[0] = c.FALSE;
    return c.S_OK;
}

fn textInsertEmbedded(
    _: [*c]c.ITextStoreACP,
    _: c.DWORD,
    _: c.LONG,
    _: c.LONG,
    _: [*c]c.IDataObject,
    _: [*c]c.TS_TEXTCHANGE,
) callconv(.c) c.HRESULT {
    return c.TS_E_FORMAT;
}

fn textInsertTextAtSelection(
    this: [*c]c.ITextStoreACP,
    flags: c.DWORD,
    value: [*c]const c.WCHAR,
    count: c.ULONG,
    output_start: [*c]c.LONG,
    output_end: [*c]c.LONG,
    output_change: [*c]c.TS_TEXTCHANGE,
) callconv(.c) c.HRESULT {
    if (output_start == null or output_end == null or output_change == null or
        (count > 0 and value == null)) return c.E_INVALIDARG;
    const self = fromText(this);
    if (!self.hasWriteLock()) return c.TS_E_NOLOCK;
    const selection = self.model.getSelection().range;
    const query = self.model.queryInsert(
        @intCast(selection.start),
        @intCast(selection.end),
        count,
    ) catch |err| return modelHresult(err);
    output_start[0] = @intCast(query.start);
    output_end[0] = @intCast(query.end);
    output_change[0] = .{
        .acpStart = @intCast(query.start),
        .acpOldEnd = @intCast(selection.end),
        .acpNewEnd = @intCast(query.end),
    };
    if (flags & c.TS_IAS_QUERYONLY != 0) return c.S_OK;

    const replacement = if (count == 0) &.{} else value[0..count];
    const change = self.model.replace(
        @intCast(selection.start),
        @intCast(selection.end),
        replacement,
    ) catch |err| return modelHresult(err);
    output_change[0] = textChange(change);
    self.queueTextChange(change);
    return c.S_OK;
}

fn textInsertEmbeddedAtSelection(
    _: [*c]c.ITextStoreACP,
    _: c.DWORD,
    _: [*c]c.IDataObject,
    _: [*c]c.LONG,
    _: [*c]c.LONG,
    _: [*c]c.TS_TEXTCHANGE,
) callconv(.c) c.HRESULT {
    return c.TS_E_FORMAT;
}

fn textRequestSupportedAttrs(
    _: [*c]c.ITextStoreACP,
    _: c.DWORD,
    _: c.ULONG,
    _: [*c]const c.TS_ATTRID,
) callconv(.c) c.HRESULT {
    return c.S_OK;
}

fn textRequestAttrsAtPosition(
    _: [*c]c.ITextStoreACP,
    _: c.LONG,
    _: c.ULONG,
    _: [*c]const c.TS_ATTRID,
    _: c.DWORD,
) callconv(.c) c.HRESULT {
    return c.S_OK;
}

fn textRequestAttrsTransitioningAtPosition(
    _: [*c]c.ITextStoreACP,
    _: c.LONG,
    _: c.ULONG,
    _: [*c]const c.TS_ATTRID,
    _: c.DWORD,
) callconv(.c) c.HRESULT {
    return c.S_OK;
}

fn textFindNextAttrTransition(
    _: [*c]c.ITextStoreACP,
    _: c.LONG,
    halt: c.LONG,
    _: c.ULONG,
    _: [*c]const c.TS_ATTRID,
    _: c.DWORD,
    next: [*c]c.LONG,
    found: [*c]c.BOOL,
    offset: [*c]c.LONG,
) callconv(.c) c.HRESULT {
    if (next == null or found == null or offset == null) return c.E_INVALIDARG;
    next[0] = halt;
    found[0] = c.FALSE;
    offset[0] = 0;
    return c.S_OK;
}

fn textRetrieveRequestedAttrs(
    _: [*c]c.ITextStoreACP,
    _: c.ULONG,
    _: [*c]c.TS_ATTRVAL,
    fetched: [*c]c.ULONG,
) callconv(.c) c.HRESULT {
    if (fetched == null) return c.E_INVALIDARG;
    fetched[0] = 0;
    return c.S_OK;
}

fn textGetEndACP(
    this: [*c]c.ITextStoreACP,
    output: [*c]c.LONG,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_INVALIDARG;
    const self = fromText(this);
    if (!self.hasReadLock()) return c.TS_E_NOLOCK;
    output[0] = @intCast(self.model.endACP());
    return c.S_OK;
}

fn textGetActiveView(
    _: [*c]c.ITextStoreACP,
    output: [*c]c.TsViewCookie,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_INVALIDARG;
    output[0] = view_cookie;
    return c.S_OK;
}

fn textGetACPFromPoint(
    this: [*c]c.ITextStoreACP,
    view: c.TsViewCookie,
    _: [*c]const c.POINT,
    _: c.DWORD,
    output: [*c]c.LONG,
) callconv(.c) c.HRESULT {
    if (view != view_cookie or output == null) return c.E_INVALIDARG;
    const self = fromText(this);
    if (!self.hasReadLock()) return c.TS_E_NOLOCK;
    output[0] = @intCast(self.model.getSelection().range.end);
    return c.S_OK;
}

fn textGetTextExt(
    this: [*c]c.ITextStoreACP,
    view: c.TsViewCookie,
    start: c.LONG,
    end: c.LONG,
    rect: [*c]c.RECT,
    clipped: [*c]c.BOOL,
) callconv(.c) c.HRESULT {
    if (view != view_cookie or rect == null or clipped == null) return c.E_INVALIDARG;
    const self = fromText(this);
    if (!self.hasReadLock()) return c.TS_E_NOLOCK;
    _ = self.model.getText(start, end, &.{}) catch |err| return modelHresult(err);
    rect[0] = self.textRect() orelse return c.TS_E_NOLAYOUT;
    clipped[0] = c.FALSE;
    return c.S_OK;
}

fn textGetScreenExt(
    this: [*c]c.ITextStoreACP,
    view: c.TsViewCookie,
    rect: [*c]c.RECT,
) callconv(.c) c.HRESULT {
    if (view != view_cookie or rect == null) return c.E_INVALIDARG;
    const self = fromText(this);
    const hwnd = self.hwnd orelse return c.TS_E_NOLAYOUT;
    if (c.IsWindow(hwnd) == 0 or c.IsWindowVisible(hwnd) == 0) return c.TS_E_NOLAYOUT;
    var client: c.RECT = undefined;
    if (c.GetClientRect(hwnd, &client) == 0) return c.TS_E_NOLAYOUT;
    var top_left: c.POINT = .{ .x = client.left, .y = client.top };
    var bottom_right: c.POINT = .{ .x = client.right, .y = client.bottom };
    if (c.ClientToScreen(hwnd, &top_left) == 0 or
        c.ClientToScreen(hwnd, &bottom_right) == 0) return c.TS_E_NOLAYOUT;
    rect[0] = .{
        .left = top_left.x,
        .top = top_left.y,
        .right = bottom_right.x,
        .bottom = bottom_right.y,
    };
    return c.S_OK;
}

fn textGetWnd(
    this: [*c]c.ITextStoreACP,
    view: c.TsViewCookie,
    output: [*c]c.HWND,
) callconv(.c) c.HRESULT {
    if (view != view_cookie or output == null) return c.E_INVALIDARG;
    const self = fromText(this);
    output[0] = self.hwnd;
    return if (self.hwnd == null) c.TS_E_NOLAYOUT else c.S_OK;
}

fn compositionQueryInterface(
    this: [*c]c.ITfContextOwnerCompositionSink,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    return textQueryInterface(&fromComposition(this).text_store, riid, output);
}

fn compositionAddRef(this: [*c]c.ITfContextOwnerCompositionSink) callconv(.c) c.ULONG {
    return textAddRef(&fromComposition(this).text_store);
}

fn compositionRelease(this: [*c]c.ITfContextOwnerCompositionSink) callconv(.c) c.ULONG {
    return textRelease(&fromComposition(this).text_store);
}

fn compositionStart(
    this: [*c]c.ITfContextOwnerCompositionSink,
    composition: [*c]c.ITfCompositionView,
    accepted: [*c]c.BOOL,
) callconv(.c) c.HRESULT {
    if (accepted == null) return c.E_INVALIDARG;
    accepted[0] = c.FALSE;
    const self = fromComposition(this);
    self.assertUiThread();
    if (self.detached or self.model.compositionRange() != null) return c.S_OK;
    const range_ = compositionRange(composition) orelse self.model.getSelection().range;
    self.model.startComposition(@intCast(range_.start), @intCast(range_.end)) catch |err|
        return modelHresult(err);
    accepted[0] = c.TRUE;
    self.pending_preedit = true;
    self.flushAfterLock();
    return c.S_OK;
}

fn compositionUpdate(
    this: [*c]c.ITfContextOwnerCompositionSink,
    _: [*c]c.ITfCompositionView,
    range: [*c]c.ITfRange,
) callconv(.c) c.HRESULT {
    const self = fromComposition(this);
    self.assertUiThread();
    const range_ = compositionRangeFromRange(range) orelse return c.E_INVALIDARG;
    self.model.updateComposition(@intCast(range_.start), @intCast(range_.end)) catch |err|
        return modelHresult(err);
    self.pending_preedit = true;
    self.flushAfterLock();
    return c.S_OK;
}

fn compositionEnd(
    this: [*c]c.ITfContextOwnerCompositionSink,
    _: [*c]c.ITfCompositionView,
) callconv(.c) c.HRESULT {
    const self = fromComposition(this);
    self.assertUiThread();
    const committed = self.model.finishComposition() catch |err|
        return modelHresult(err);
    self.pending_preedit = true;
    self.pending_commit = committed;
    self.flushAfterLock();
    return c.S_OK;
}

fn compositionRange(composition: [*c]c.ITfCompositionView) ?TsfModel.Range {
    if (composition == null) return null;
    const composition_: *c.ITfCompositionView = @ptrCast(composition);
    var range: [*c]c.ITfRange = null;
    if (call(composition_, "GetRange", .{&range}) < 0 or range == null) return null;
    const range_: *c.ITfRange = @ptrCast(range);
    defer _ = call(range_, "Release", .{});
    return compositionRangeFromRange(range);
}

fn compositionRangeFromRange(range: [*c]c.ITfRange) ?TsfModel.Range {
    if (range == null) return null;
    const range_: *c.ITfRange = @ptrCast(range);
    var raw: ?*anyopaque = null;
    if (call(range_, "QueryInterface", .{ &iid_range_acp, &raw }) < 0 or raw == null)
        return null;
    const acp: *c.ITfRangeACP = @ptrCast(@alignCast(raw.?));
    defer _ = call(acp, "Release", .{});
    var start: c.LONG = 0;
    var length: c.LONG = 0;
    if (call(acp, "GetExtent", .{ &start, &length }) < 0 or start < 0 or length < 0)
        return null;
    const end = std.math.add(u32, @intCast(start), @intCast(length)) catch return null;
    return .{ .start = @intCast(start), .end = end };
}

fn textRect(self: *TsfTextStore) ?c.RECT {
    if (self.detached) return null;
    if (self.callbacks.text_rect) |callback|
        return callback(self.callbacks.userdata);
    return null;
}

fn fromText(this: [*c]c.ITextStoreACP) *TsfTextStore {
    const interface_: *c.ITextStoreACP = @ptrCast(this);
    return @fieldParentPtr("text_store", interface_);
}

fn fromComposition(this: [*c]c.ITfContextOwnerCompositionSink) *TsfTextStore {
    const interface_: *c.ITfContextOwnerCompositionSink = @ptrCast(this);
    return @fieldParentPtr("composition_sink", interface_);
}

fn guidEqual(a: [*c]const c.GUID, b: *const c.GUID) bool {
    if (a == null) return false;
    return std.mem.eql(u8, std.mem.asBytes(&a[0]), std.mem.asBytes(b));
}

fn textChange(change: TsfModel.TextChange) c.TS_TEXTCHANGE {
    return .{
        .acpStart = @intCast(change.start),
        .acpOldEnd = @intCast(change.old_end),
        .acpNewEnd = @intCast(change.new_end),
    };
}

fn modelHresult(err: TsfModel.Error) c.HRESULT {
    return switch (err) {
        error.OutOfMemory => c.E_OUTOFMEMORY,
        error.InvalidRange,
        error.InvalidUtf16,
        error.InvalidUtf16Boundary,
        => c.TS_E_INVALIDPOS,
        error.CompositionActive, error.NoComposition => c.E_UNEXPECTED,
    };
}

inline fn call(
    object: anytype,
    comptime method: []const u8,
    args: anytype,
) @TypeOf(@call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args)) {
    return @call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args);
}

const text_vtable: c.ITextStoreACPVtbl = .{
    .QueryInterface = textQueryInterface,
    .AddRef = textAddRef,
    .Release = textRelease,
    .AdviseSink = textAdviseSink,
    .UnadviseSink = textUnadviseSink,
    .RequestLock = textRequestLock,
    .GetStatus = textGetStatus,
    .QueryInsert = textQueryInsert,
    .GetSelection = textGetSelection,
    .SetSelection = textSetSelection,
    .GetText = textGetText,
    .SetText = textSetText,
    .GetFormattedText = textGetFormattedText,
    .GetEmbedded = textGetEmbedded,
    .QueryInsertEmbedded = textQueryInsertEmbedded,
    .InsertEmbedded = textInsertEmbedded,
    .InsertTextAtSelection = textInsertTextAtSelection,
    .InsertEmbeddedAtSelection = textInsertEmbeddedAtSelection,
    .RequestSupportedAttrs = textRequestSupportedAttrs,
    .RequestAttrsAtPosition = textRequestAttrsAtPosition,
    .RequestAttrsTransitioningAtPosition = textRequestAttrsTransitioningAtPosition,
    .FindNextAttrTransition = textFindNextAttrTransition,
    .RetrieveRequestedAttrs = textRetrieveRequestedAttrs,
    .GetEndACP = textGetEndACP,
    .GetActiveView = textGetActiveView,
    .GetACPFromPoint = textGetACPFromPoint,
    .GetTextExt = textGetTextExt,
    .GetScreenExt = textGetScreenExt,
    .GetWnd = textGetWnd,
};

const composition_vtable: c.ITfContextOwnerCompositionSinkVtbl = .{
    .QueryInterface = compositionQueryInterface,
    .AddRef = compositionAddRef,
    .Release = compositionRelease,
    .OnStartComposition = compositionStart,
    .OnUpdateComposition = compositionUpdate,
    .OnEndComposition = compositionEnd,
};

test "Win32 TSF text store exposes both COM interfaces" {
    const testing = std.testing;
    const store = try TsfTextStore.create(testing.allocator, null, .{});
    defer store.release();

    var raw: ?*anyopaque = null;
    try testing.expectEqual(
        c.S_OK,
        textQueryInterface(store.textStore(), &iid_text_store_acp, &raw),
    );
    try testing.expect(raw != null);
    _ = call(@as(*c.ITextStoreACP, @ptrCast(@alignCast(raw.?))), "Release", .{});

    raw = null;
    try testing.expectEqual(
        c.S_OK,
        textQueryInterface(store.textStore(), &iid_composition_sink, &raw),
    );
    try testing.expect(raw != null);
    _ = call(
        @as(*c.ITfContextOwnerCompositionSink, @ptrCast(@alignCast(raw.?))),
        "Release",
        .{},
    );
}

test "Win32 TSF text store rejects document access without a lock" {
    const testing = std.testing;
    const store = try TsfTextStore.create(testing.allocator, null, .{});
    defer store.release();

    var end: c.LONG = -1;
    try testing.expectEqual(c.TS_E_NOLOCK, textGetEndACP(store.textStore(), &end));
    var selection: c.TS_SELECTION_ACP = undefined;
    var fetched: c.ULONG = 0;
    try testing.expectEqual(
        c.TS_E_NOLOCK,
        textGetSelection(store.textStore(), 0, 1, &selection, &fetched),
    );
}
