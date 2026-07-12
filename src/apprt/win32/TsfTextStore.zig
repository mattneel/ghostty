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
pending_commit: std.ArrayListUnmanaged(u16) = .empty,
pending_direct_commit: ?[]u16 = null,
last_text_rect: ?c.RECT = null,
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
    const selection = self.model.getSelection().range;
    if (std.mem.eql(u16, self.model.slice(), value) and
        selection.start == 0 and selection.end == value.len) return;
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

pub fn hasComposition(self: *const TsfTextStore) bool {
    return self.model.compositionRange() != null;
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
    self.last_text_rect = null;
    self.detached = true;
}

pub fn notifyLayoutChanged(self: *TsfTextStore) void {
    self.assertUiThread();
    if (self.lock_flags != 0) return;
    const sink = self.sink orelse return;
    if (self.sink_mask & c.TS_AS_LAYOUT_CHANGE == 0) return;
    const next = self.textRect();
    if (optionalRectEqual(self.last_text_rect, next)) return;
    self.last_text_rect = next;
    _ = call(sink, "OnLayoutChange", .{ c.TS_LC_CHANGE, view_cookie });
}

fn destroy(self: *TsfTextStore) void {
    std.debug.assert(self.ref_count.load(.acquire) == 0);
    if (self.sink) |sink| _ = call(sink, "Release", .{});
    if (self.sink_identity) |identity| _ = call(identity, "Release", .{});
    self.pending_commit.deinit(self.alloc);
    if (self.pending_direct_commit) |value| self.alloc.free(value);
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

fn queueMutationPublication(self: *TsfTextStore) void {
    // TSF initiated this change and already knows its exact result from the
    // method outputs. Echoing it through OnTextChange/OnSelectionChange is
    // explicitly forbidden; only publish composition state to Ghostty core.
    if (self.model.compositionRange() != null) self.pending_preedit = true;
}

fn replacePendingDirectCommit(self: *TsfTextStore, value: ?[]u16) void {
    if (self.pending_direct_commit) |previous| self.alloc.free(previous);
    self.pending_direct_commit = value;
}

fn flushAfterLock(self: *TsfTextStore) void {
    if (self.lock_flags != 0) return;

    if (self.pending_direct_commit) |direct| {
        self.pending_direct_commit = null;
        if (self.model.compositionRange() != null) {
            // A text service may write first and start composition later in the
            // same lock. That text is preedit, not a premature direct commit.
            self.alloc.free(direct);
            self.pending_preedit = true;
        } else {
            self.model.clear();
            if (self.callbacks.preedit) |callback|
                callback(self.callbacks.userdata, null);
            if (direct.len > 0) {
                if (self.callbacks.commit) |callback|
                    callback(self.callbacks.userdata, direct);
            }
            self.alloc.free(direct);
        }
    }
    if (self.pending_preedit) {
        self.pending_preedit = false;
        if (self.callbacks.preedit) |callback| {
            callback(self.callbacks.userdata, self.model.compositionText());
        }
        self.notifyLayoutChanged();
    }
    if (self.pending_commit.items.len > 0) {
        if (self.callbacks.commit) |callback|
            callback(self.callbacks.userdata, self.pending_commit.items);
        self.pending_commit.clearRetainingCapacity();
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
    const range_ = self.model.validateRange(start, end) catch |err|
        return modelHresult(err);
    const plain_units: u32 = @min(range_.len(), @as(u32, @intCast(plain_capacity)));
    if (plain_units > 0) {
        @memcpy(plain[0..plain_units], self.model.slice()[range_.start..][0..plain_units]);
    }
    plain_count[0] = plain_units;

    // Plain and run buffers are independently optional. If both are present,
    // describe the returned plain span; if only runs were requested, one run
    // can describe the complete requested range.
    const referenced: u32 = if (plain_capacity > 0)
        plain_units
    else if (run_capacity > 0)
        range_.len()
    else
        0;
    next[0] = @intCast(range_.start + referenced);
    if (referenced > 0 and run_capacity > 0) {
        runs[0] = .{ .uCount = referenced, .type = c.TS_RT_PLAIN };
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
    const direct = if (self.model.compositionRange() == null)
        self.alloc.dupe(u16, replacement) catch return c.E_OUTOFMEMORY
    else
        null;
    const change = self.model.replace(start, end, replacement) catch |err|
        {
            if (direct) |pending| self.alloc.free(pending);
            return modelHresult(err);
        };
    output[0] = textChange(change);
    if (direct != null) self.replacePendingDirectCommit(direct);
    self.queueMutationPublication();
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
    const no_query = flags & c.TS_IAS_NOQUERY != 0;
    const query_only = flags & c.TS_IAS_QUERYONLY != 0;
    const allowed_flags: c.DWORD = c.TS_IAS_NOQUERY | c.TS_IAS_QUERYONLY;
    if ((no_query and query_only) or
        flags & ~allowed_flags != 0 or
        (!no_query and (output_start == null or output_end == null)) or
        (!query_only and output_change == null) or
        (count > 0 and value == null)) return c.E_INVALIDARG;
    const self = fromText(this);
    if (!self.hasWriteLock()) return c.TS_E_NOLOCK;
    const selection = self.model.getSelection().range;
    const query = self.model.queryInsert(
        @intCast(selection.start),
        @intCast(selection.end),
        count,
    ) catch |err| return modelHresult(err);
    // The model leaves the insertion point after inserted text, so both ACP
    // outputs describe that predicted/resulting collapsed selection.
    if (output_start != null) output_start[0] = @intCast(query.end);
    if (output_end != null) output_end[0] = @intCast(query.end);
    if (output_change != null) output_change[0] = .{
        .acpStart = @intCast(query.start),
        .acpOldEnd = @intCast(selection.end),
        .acpNewEnd = @intCast(query.end),
    };
    if (flags & c.TS_IAS_QUERYONLY != 0) return c.S_OK;

    const replacement = if (count == 0) &.{} else value[0..count];
    const direct = if (self.model.compositionRange() == null)
        self.alloc.dupe(u16, replacement) catch return c.E_OUTOFMEMORY
    else
        null;
    const change = self.model.replace(
        @intCast(selection.start),
        @intCast(selection.end),
        replacement,
    ) catch |err| {
        if (direct) |pending| self.alloc.free(pending);
        return modelHresult(err);
    };
    if (output_change != null) output_change[0] = textChange(change);
    if (direct != null) self.replacePendingDirectCommit(direct);
    self.queueMutationPublication();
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
    self.last_text_rect = rect[0];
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
    const previous = self.model.compositionRange() orelse return c.E_UNEXPECTED;
    self.pending_commit.ensureUnusedCapacity(self.alloc, previous.len()) catch
        return c.E_OUTOFMEMORY;
    const committed = self.model.updateComposition(
        @intCast(range_.start),
        @intCast(range_.end),
    ) catch |err| return modelHresult(err);
    if (committed) |value| {
        self.pending_commit.appendSliceAssumeCapacity(value);
        self.alloc.free(value);
    }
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
    const range_ = self.model.compositionRange() orelse return c.E_UNEXPECTED;
    self.pending_commit.ensureUnusedCapacity(self.alloc, range_.len()) catch
        return c.E_OUTOFMEMORY;
    const committed = self.model.finishComposition() catch |err|
        return modelHresult(err);
    self.pending_preedit = true;
    if (committed) |value| {
        self.pending_commit.appendSliceAssumeCapacity(value);
        self.alloc.free(value);
    }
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

fn optionalRectEqual(a: ?c.RECT, b: ?c.RECT) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    return left.left == right.left and left.top == right.top and
        left.right == right.right and left.bottom == right.bottom;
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

const TestSink = struct {
    interface: c.ITextStoreACPSink = .{ .lpVtbl = @constCast(&test_sink_vtable) },
    refs: c.ULONG = 1,
    store: *TsfTextStore,
    grants: [4]c.DWORD = .{0} ** 4,
    grant_count: usize = 0,
    depth: usize = 0,
    max_depth: usize = 0,
    nested_flags: c.DWORD = 0,
    nested_result: c.HRESULT = c.S_OK,
    operation: enum { none, replace_selection } = .none,
    operation_result: c.HRESULT = c.S_OK,
    query_start: c.LONG = -1,
    query_end: c.LONG = -1,
    change: c.TS_TEXTCHANGE = .{ .acpStart = 0, .acpOldEnd = 0, .acpNewEnd = 0 },
    text_changes: usize = 0,
    selection_changes: usize = 0,
    layout_changes: usize = 0,

    fn init(store: *TsfTextStore) TestSink {
        return .{ .store = store };
    }

    fn fromInterface(this: [*c]c.ITextStoreACPSink) *TestSink {
        const interface_: *c.ITextStoreACPSink = @ptrCast(this);
        return @fieldParentPtr("interface", interface_);
    }

    fn queryInterface(
        this: [*c]c.ITextStoreACPSink,
        iid: [*c]const c.GUID,
        output: [*c]?*anyopaque,
    ) callconv(.c) c.HRESULT {
        if (iid == null or output == null) return c.E_POINTER;
        output[0] = null;
        if (!guidEqual(iid, &iid_unknown) and
            !guidEqual(iid, &iid_text_store_acp_sink)) return c.E_NOINTERFACE;
        const self = fromInterface(this);
        output[0] = &self.interface;
        _ = TestSink.addRef(this);
        return c.S_OK;
    }

    fn addRef(this: [*c]c.ITextStoreACPSink) callconv(.c) c.ULONG {
        const self = fromInterface(this);
        self.refs += 1;
        return self.refs;
    }

    fn release(this: [*c]c.ITextStoreACPSink) callconv(.c) c.ULONG {
        const self = fromInterface(this);
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
        return self.refs;
    }

    fn onTextChange(
        this: [*c]c.ITextStoreACPSink,
        _: c.DWORD,
        change: [*c]const c.TS_TEXTCHANGE,
    ) callconv(.c) c.HRESULT {
        const self = fromInterface(this);
        self.text_changes += 1;
        if (change != null) self.change = change[0];
        return c.S_OK;
    }

    fn onSelectionChange(this: [*c]c.ITextStoreACPSink) callconv(.c) c.HRESULT {
        fromInterface(this).selection_changes += 1;
        return c.S_OK;
    }

    fn onLayoutChange(
        this: [*c]c.ITextStoreACPSink,
        _: c.TsLayoutCode,
        _: c.TsViewCookie,
    ) callconv(.c) c.HRESULT {
        fromInterface(this).layout_changes += 1;
        return c.S_OK;
    }

    fn onStatusChange(_: [*c]c.ITextStoreACPSink, _: c.DWORD) callconv(.c) c.HRESULT {
        return c.S_OK;
    }

    fn onAttrsChange(
        _: [*c]c.ITextStoreACPSink,
        _: c.LONG,
        _: c.LONG,
        _: c.ULONG,
        _: [*c]const c.TS_ATTRID,
    ) callconv(.c) c.HRESULT {
        return c.S_OK;
    }

    fn onLockGranted(
        this: [*c]c.ITextStoreACPSink,
        flags: c.DWORD,
    ) callconv(.c) c.HRESULT {
        const self = fromInterface(this);
        self.depth += 1;
        defer self.depth -= 1;
        self.max_depth = @max(self.max_depth, self.depth);
        if (self.grant_count < self.grants.len) {
            self.grants[self.grant_count] = flags;
            self.grant_count += 1;
        }

        if (self.nested_flags != 0 and self.grant_count == 1) {
            self.nested_result = c.E_UNEXPECTED;
            _ = textRequestLock(
                self.store.textStore(),
                self.nested_flags,
                &self.nested_result,
            );
        }
        if (self.operation == .replace_selection and
            flags & c.TS_LF_READWRITE == c.TS_LF_READWRITE)
        {
            const replacement = [_]u16{ 'X', 'Y' };
            self.operation_result = textInsertTextAtSelection(
                self.store.textStore(),
                c.TS_IAS_QUERYONLY,
                &replacement,
                replacement.len,
                &self.query_start,
                &self.query_end,
                &self.change,
            );
            if (self.operation_result >= 0) {
                self.operation_result = textInsertTextAtSelection(
                    self.store.textStore(),
                    0,
                    &replacement,
                    replacement.len,
                    &self.query_start,
                    &self.query_end,
                    &self.change,
                );
            }
        }
        return c.S_OK;
    }

    fn onStartEditTransaction(_: [*c]c.ITextStoreACPSink) callconv(.c) c.HRESULT {
        return c.S_OK;
    }

    fn onEndEditTransaction(_: [*c]c.ITextStoreACPSink) callconv(.c) c.HRESULT {
        return c.S_OK;
    }
};

const test_sink_vtable: c.ITextStoreACPSinkVtbl = .{
    .QueryInterface = TestSink.queryInterface,
    .AddRef = TestSink.addRef,
    .Release = TestSink.release,
    .OnTextChange = TestSink.onTextChange,
    .OnSelectionChange = TestSink.onSelectionChange,
    .OnLayoutChange = TestSink.onLayoutChange,
    .OnStatusChange = TestSink.onStatusChange,
    .OnAttrsChange = TestSink.onAttrsChange,
    .OnLockGranted = TestSink.onLockGranted,
    .OnStartEditTransaction = TestSink.onStartEditTransaction,
    .OnEndEditTransaction = TestSink.onEndEditTransaction,
};

const PublicationRecorder = struct {
    const Kind = enum { clear, preedit, commit };
    const Event = struct {
        kind: Kind,
        text: [16]u16 = .{0} ** 16,
        len: usize = 0,
    };

    events: [16]Event = undefined,
    count: usize = 0,

    fn preedit(userdata: ?*anyopaque, value: ?[]const u16) void {
        const self: *@This() = @ptrCast(@alignCast(userdata.?));
        self.record(if (value == null or value.?.len == 0) .clear else .preedit, value orelse &.{});
    }

    fn commit(userdata: ?*anyopaque, value: []const u16) void {
        const self: *@This() = @ptrCast(@alignCast(userdata.?));
        self.record(.commit, value);
    }

    fn record(self: *@This(), kind: Kind, value: []const u16) void {
        if (self.count >= self.events.len) return;
        var event: Event = .{ .kind = kind };
        event.len = @min(value.len, event.text.len);
        @memcpy(event.text[0..event.len], value[0..event.len]);
        self.events[self.count] = event;
        self.count += 1;
    }

    fn reset(self: *@This()) void {
        self.count = 0;
    }
};

fn createRecordingStore(
    alloc: Allocator,
    recorder: *PublicationRecorder,
) !*TsfTextStore {
    return TsfTextStore.create(alloc, null, .{
        .userdata = recorder,
        .preedit = PublicationRecorder.preedit,
        .commit = PublicationRecorder.commit,
    });
}

fn adviseTestSink(store: *TsfTextStore, sink: *TestSink, mask: c.DWORD) !void {
    const result = textAdviseSink(
        store.textStore(),
        &iid_text_store_acp_sink,
        @ptrCast(&sink.interface),
        mask,
    );
    if (result < 0) return error.AdviseTestSinkFailed;
}

fn unadviseTestSink(store: *TsfTextStore, sink: *TestSink) !void {
    const result = textUnadviseSink(store.textStore(), @ptrCast(&sink.interface));
    if (result < 0) return error.UnadviseTestSinkFailed;
}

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

test "Win32 TSF text store queues reentrant asynchronous lock upgrade" {
    const testing = std.testing;
    const store = try TsfTextStore.create(testing.allocator, null, .{});
    defer store.release();
    var sink = TestSink.init(store);
    try adviseTestSink(store, &sink, c.TS_AS_ALL_SINKS);
    defer unadviseTestSink(store, &sink) catch {};
    try testing.expectEqual(@as(c.ULONG, 3), sink.refs);

    sink.nested_flags = c.TS_LF_READWRITE;
    var result: c.HRESULT = c.E_UNEXPECTED;
    try testing.expectEqual(
        c.S_OK,
        textRequestLock(store.textStore(), c.TS_LF_READ, &result),
    );
    try testing.expectEqual(c.S_OK, result);
    try testing.expectEqual(c.TS_S_ASYNC, sink.nested_result);
    try testing.expectEqual(@as(usize, 2), sink.grant_count);
    try testing.expectEqual(@as(c.DWORD, c.TS_LF_READ), sink.grants[0]);
    try testing.expectEqual(@as(c.DWORD, c.TS_LF_READWRITE), sink.grants[1]);
    try testing.expectEqual(@as(usize, 1), sink.max_depth);

    try unadviseTestSink(store, &sink);
    try testing.expectEqual(@as(c.ULONG, 1), sink.refs);
}

test "Win32 TSF text store rejects reentrant synchronous lock" {
    const testing = std.testing;
    const store = try TsfTextStore.create(testing.allocator, null, .{});
    defer store.release();
    var sink = TestSink.init(store);
    try adviseTestSink(store, &sink, c.TS_AS_ALL_SINKS);
    defer unadviseTestSink(store, &sink) catch {};

    sink.nested_flags = c.TS_LF_SYNC | c.TS_LF_READWRITE;
    var result: c.HRESULT = c.E_UNEXPECTED;
    try testing.expectEqual(
        c.S_OK,
        textRequestLock(store.textStore(), c.TS_LF_READ, &result),
    );
    try testing.expectEqual(c.TS_E_SYNCHRONOUS, sink.nested_result);
    try testing.expectEqual(@as(usize, 1), sink.grant_count);
    try testing.expectEqual(@as(usize, 1), sink.max_depth);
}

test "Win32 TSF text insertion reports exact change after lock" {
    const testing = std.testing;
    const store = try TsfTextStore.create(testing.allocator, null, .{});
    defer store.release();
    try store.setSnapshot(&.{ 'a', 'b' });
    var sink = TestSink.init(store);
    try adviseTestSink(store, &sink, c.TS_AS_TEXT_CHANGE | c.TS_AS_SEL_CHANGE);
    defer unadviseTestSink(store, &sink) catch {};

    sink.operation = .replace_selection;
    var result: c.HRESULT = c.E_UNEXPECTED;
    try testing.expectEqual(
        c.S_OK,
        textRequestLock(store.textStore(), c.TS_LF_READWRITE, &result),
    );
    try testing.expectEqual(c.S_OK, result);
    try testing.expectEqual(c.S_OK, sink.operation_result);
    try testing.expectEqual(@as(c.LONG, 2), sink.query_start);
    try testing.expectEqual(@as(c.LONG, 2), sink.query_end);
    try testing.expectEqual(@as(u32, 0), store.model.endACP());
    try testing.expectEqual(@as(usize, 0), sink.text_changes);
    try testing.expectEqual(@as(usize, 0), sink.selection_changes);
    try testing.expectEqual(@as(c.LONG, 0), sink.change.acpStart);
    try testing.expectEqual(@as(c.LONG, 2), sink.change.acpOldEnd);
    try testing.expectEqual(@as(c.LONG, 2), sink.change.acpNewEnd);
}

test "Win32 TSF layout notification is geometry edge triggered" {
    const testing = std.testing;
    const Geometry = struct {
        rect: c.RECT,

        fn read(userdata: ?*anyopaque) ?c.RECT {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            return self.rect;
        }
    };
    var geometry: Geometry = .{ .rect = .{
        .left = 10,
        .top = 20,
        .right = 30,
        .bottom = 40,
    } };
    const store = try TsfTextStore.create(testing.allocator, null, .{
        .userdata = &geometry,
        .text_rect = Geometry.read,
    });
    defer store.release();
    var sink = TestSink.init(store);
    try adviseTestSink(store, &sink, c.TS_AS_LAYOUT_CHANGE);
    defer unadviseTestSink(store, &sink) catch {};

    store.notifyLayoutChanged();
    store.notifyLayoutChanged();
    try testing.expectEqual(@as(usize, 1), sink.layout_changes);
    geometry.rect.right = 31;
    store.notifyLayoutChanged();
    try testing.expectEqual(@as(usize, 2), sink.layout_changes);

    store.lock_flags = c.TS_LF_READ;
    var extent: c.RECT = undefined;
    var clipped: c.BOOL = c.TRUE;
    try testing.expectEqual(c.S_OK, textGetTextExt(
        store.textStore(),
        view_cookie,
        0,
        0,
        &extent,
        &clipped,
    ));
    try testing.expectEqual(geometry.rect, extent);
    try testing.expectEqual(c.FALSE, clipped);
    store.lock_flags = 0;
}

test "Win32 TSF text store honors independent query buffers and insert flags" {
    const testing = std.testing;
    const store = try TsfTextStore.create(testing.allocator, null, .{});
    defer store.release();
    try store.setSnapshot(&.{ 'a', 'b', 'c' });

    store.lock_flags = c.TS_LF_READ;
    var plain_count: c.ULONG = 99;
    var run: c.TS_RUNINFO = undefined;
    var run_count: c.ULONG = 0;
    var next: c.LONG = -1;
    try testing.expectEqual(c.S_OK, textGetText(
        store.textStore(),
        0,
        -1,
        null,
        0,
        &plain_count,
        &run,
        1,
        &run_count,
        &next,
    ));
    try testing.expectEqual(@as(c.ULONG, 0), plain_count);
    try testing.expectEqual(@as(c.ULONG, 1), run_count);
    try testing.expectEqual(@as(c.ULONG, 3), run.uCount);
    try testing.expectEqual(@as(c.LONG, 3), next);

    store.lock_flags = c.TS_LF_READWRITE;
    const replacement = [_]u16{'Z'};
    var change: c.TS_TEXTCHANGE = undefined;
    try testing.expectEqual(c.S_OK, textInsertTextAtSelection(
        store.textStore(),
        c.TS_IAS_NOQUERY,
        &replacement,
        replacement.len,
        null,
        null,
        &change,
    ));
    try testing.expectEqualSlices(u16, &.{'Z'}, store.model.slice());

    var predicted_start: c.LONG = -1;
    var predicted_end: c.LONG = -1;
    try testing.expectEqual(c.S_OK, textInsertTextAtSelection(
        store.textStore(),
        c.TS_IAS_QUERYONLY,
        &replacement,
        replacement.len,
        &predicted_start,
        &predicted_end,
        null,
    ));
    try testing.expectEqual(@as(c.LONG, 2), predicted_start);
    try testing.expectEqual(@as(c.LONG, 2), predicted_end);
    try testing.expectEqualSlices(u16, &.{'Z'}, store.model.slice());
    store.lock_flags = 0;
}

test "Win32 TSF sink identity updates masks for application changes" {
    const testing = std.testing;
    const store = try TsfTextStore.create(testing.allocator, null, .{});
    defer store.release();
    var sink = TestSink.init(store);
    try adviseTestSink(store, &sink, c.TS_AS_TEXT_CHANGE);
    defer unadviseTestSink(store, &sink) catch {};

    try store.setSnapshot(&.{'a'});
    try testing.expectEqual(@as(usize, 1), sink.text_changes);
    try testing.expectEqual(@as(usize, 0), sink.selection_changes);
    try testing.expectEqual(@as(c.ULONG, 3), sink.refs);

    // Advising the same COM identity updates the mask without retaining a
    // second connection or leaking the temporary QI references.
    try adviseTestSink(store, &sink, c.TS_AS_TEXT_CHANGE | c.TS_AS_SEL_CHANGE);
    try testing.expectEqual(@as(c.ULONG, 3), sink.refs);
    try store.setSnapshot(&.{ 'b', 'c' });
    try testing.expectEqual(@as(usize, 2), sink.text_changes);
    try testing.expectEqual(@as(usize, 1), sink.selection_changes);
    try testing.expectEqual(@as(c.LONG, 1), sink.change.acpOldEnd);
    try testing.expectEqual(@as(c.LONG, 2), sink.change.acpNewEnd);
}

test "Win32 TSF screen extent uses hidden nonactivating renderer window" {
    const testing = std.testing;
    const foreground_before = c.GetForegroundWindow();
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    const static_class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const hwnd = c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW | c.WS_EX_NOACTIVATE,
        static_class,
        null,
        c.WS_POPUP,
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
    _ = c.ShowWindow(hwnd, c.SW_SHOWNA);

    const store = try TsfTextStore.create(testing.allocator, hwnd, .{});
    defer store.release();
    var result_hwnd: c.HWND = null;
    try testing.expectEqual(
        c.S_OK,
        textGetWnd(store.textStore(), view_cookie, &result_hwnd),
    );
    try testing.expectEqual(hwnd, result_hwnd);
    var screen: c.RECT = undefined;
    try testing.expectEqual(
        c.S_OK,
        textGetScreenExt(store.textStore(), view_cookie, &screen),
    );
    try testing.expect(screen.right > screen.left);
    try testing.expect(screen.bottom > screen.top);
    try testing.expectEqual(foreground_before, c.GetForegroundWindow());

    _ = c.ShowWindow(hwnd, c.SW_HIDE);
    try testing.expectEqual(
        c.TS_E_NOLAYOUT,
        textGetScreenExt(store.textStore(), view_cookie, &screen),
    );
    try testing.expectEqual(foreground_before, c.GetForegroundWindow());
}

test "Win32 TSF composition publishes preedit clear then one commit" {
    const testing = std.testing;
    var recorder: PublicationRecorder = .{};
    const store = try createRecordingStore(testing.allocator, &recorder);
    defer store.release();
    try store.setSnapshot(&.{});

    var accepted: c.BOOL = c.FALSE;
    try testing.expectEqual(
        c.S_OK,
        compositionStart(&store.composition_sink, null, &accepted),
    );
    try testing.expectEqual(c.TRUE, accepted);
    recorder.reset();

    store.lock_flags = c.TS_LF_READWRITE;
    const korean = [_]u16{ 0xD55C, 0xAE00 };
    var change: c.TS_TEXTCHANGE = undefined;
    try testing.expectEqual(c.S_OK, textSetText(
        store.textStore(),
        0,
        0,
        0,
        &korean,
        korean.len,
        &change,
    ));
    try testing.expectEqual(@as(usize, 0), recorder.count);
    store.lock_flags = 0;
    store.flushAfterLock();
    try testing.expectEqual(@as(usize, 1), recorder.count);
    try testing.expectEqual(PublicationRecorder.Kind.preedit, recorder.events[0].kind);
    try testing.expectEqualSlices(u16, &korean, recorder.events[0].text[0..recorder.events[0].len]);

    recorder.reset();
    try testing.expectEqual(c.S_OK, compositionEnd(&store.composition_sink, null));
    try testing.expectEqual(@as(usize, 2), recorder.count);
    try testing.expectEqual(PublicationRecorder.Kind.clear, recorder.events[0].kind);
    try testing.expectEqual(PublicationRecorder.Kind.commit, recorder.events[1].kind);
    try testing.expectEqualSlices(u16, &korean, recorder.events[1].text[0..recorder.events[1].len]);
    try testing.expectEqual(c.E_UNEXPECTED, compositionEnd(&store.composition_sink, null));
    try testing.expectEqual(@as(usize, 2), recorder.count);
}

test "Win32 TSF write before composition start does not commit early" {
    const testing = std.testing;
    var recorder: PublicationRecorder = .{};
    const store = try createRecordingStore(testing.allocator, &recorder);
    defer store.release();
    try store.setSnapshot(&.{});

    store.lock_flags = c.TS_LF_READWRITE;
    const value = [_]u16{'x'};
    var change: c.TS_TEXTCHANGE = undefined;
    try testing.expectEqual(c.S_OK, textSetText(
        store.textStore(),
        0,
        0,
        0,
        &value,
        value.len,
        &change,
    ));
    try store.model.setSelection(0, 1, .end);
    var accepted: c.BOOL = c.FALSE;
    try testing.expectEqual(
        c.S_OK,
        compositionStart(&store.composition_sink, null, &accepted),
    );
    try testing.expectEqual(@as(usize, 0), recorder.count);
    store.lock_flags = 0;
    store.flushAfterLock();
    try testing.expectEqual(@as(usize, 1), recorder.count);
    try testing.expectEqual(PublicationRecorder.Kind.preedit, recorder.events[0].kind);
    try testing.expectEqualSlices(u16, &value, recorder.events[0].text[0..recorder.events[0].len]);
}

test "Win32 TSF direct write commits when composition start is omitted" {
    const testing = std.testing;
    var recorder: PublicationRecorder = .{};
    const store = try createRecordingStore(testing.allocator, &recorder);
    defer store.release();
    try store.setSnapshot(&.{});
    recorder.reset();

    store.lock_flags = c.TS_LF_READWRITE;
    const value = [_]u16{ 0xD83D, 0xDE00 };
    var change: c.TS_TEXTCHANGE = undefined;
    try testing.expectEqual(c.S_OK, textSetText(
        store.textStore(),
        0,
        0,
        0,
        &value,
        value.len,
        &change,
    ));
    try testing.expectEqual(@as(usize, 0), recorder.count);
    store.lock_flags = 0;
    store.flushAfterLock();
    try testing.expectEqual(@as(usize, 2), recorder.count);
    try testing.expectEqual(PublicationRecorder.Kind.clear, recorder.events[0].kind);
    try testing.expectEqual(PublicationRecorder.Kind.commit, recorder.events[1].kind);
    try testing.expectEqualSlices(u16, &value, recorder.events[1].text[0..recorder.events[1].len]);
}

test "Win32 TSF partial composition commits text leaving the range" {
    const testing = std.testing;
    var recorder: PublicationRecorder = .{};
    const store = try createRecordingStore(testing.allocator, &recorder);
    defer store.release();
    try store.setSnapshot(&.{ 'a', 'b', 'c', 'd' });
    var accepted: c.BOOL = c.FALSE;
    try testing.expectEqual(
        c.S_OK,
        compositionStart(&store.composition_sink, null, &accepted),
    );
    recorder.reset();

    const committed = (try store.model.updateComposition(2, 4)).?;
    try store.pending_commit.appendSlice(store.alloc, committed);
    store.alloc.free(committed);
    store.pending_preedit = true;
    store.flushAfterLock();
    try testing.expectEqual(@as(usize, 2), recorder.count);
    try testing.expectEqual(PublicationRecorder.Kind.preedit, recorder.events[0].kind);
    try testing.expectEqualSlices(u16, &.{ 'c', 'd' }, recorder.events[0].text[0..recorder.events[0].len]);
    try testing.expectEqual(PublicationRecorder.Kind.commit, recorder.events[1].kind);
    try testing.expectEqualSlices(u16, &.{ 'a', 'b' }, recorder.events[1].text[0..recorder.events[1].len]);

    recorder.reset();
    store.cancelComposition();
    try testing.expectEqual(@as(usize, 1), recorder.count);
    try testing.expectEqual(PublicationRecorder.Kind.clear, recorder.events[0].kind);
}
