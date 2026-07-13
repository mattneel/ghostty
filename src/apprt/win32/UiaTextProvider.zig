//! Refcounted UI Automation Simple/Text/Text2 provider for one renderer HWND.

const UiaTextProvider = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Snapshot = @import("UiaTextSnapshot.zig");
const UiaTextRange = @import("UiaTextRange.zig");
const c = @import("../../os/windows/c.zig").c;

const iid_unknown: c.GUID = .{
    .Data1 = 0x00000000,
    .Data2 = 0x0000,
    .Data3 = 0x0000,
    .Data4 = .{ 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
};
const iid_raw_element_provider_simple: c.GUID = .{
    .Data1 = 0xd6dd68d1,
    .Data2 = 0x86fd,
    .Data3 = 0x4332,
    .Data4 = .{ 0x86, 0x66, 0x9a, 0xbe, 0xde, 0xa2, 0xd2, 0x4c },
};
const iid_text_provider: c.GUID = .{
    .Data1 = 0x3589c92c,
    .Data2 = 0x63f3,
    .Data3 = 0x4367,
    .Data4 = .{ 0x99, 0xbb, 0xad, 0xa6, 0x53, 0xb7, 0x7c, 0xf2 },
};
const iid_text_provider_2: c.GUID = .{
    .Data1 = 0x0dc5e6ed,
    .Data2 = 0x3e16,
    .Data3 = 0x4bf1,
    .Data4 = .{ 0x8f, 0x9a, 0xa9, 0x79, 0x87, 0x8b, 0xc1, 0x95 },
};

const text_pattern_id: c.PATTERNID = 10014;
const text_pattern_2_id: c.PATTERNID = 10024;
const control_type_property_id: c.PROPERTYID = 30003;
const name_property_id: c.PROPERTYID = 30005;
const has_keyboard_focus_property_id: c.PROPERTYID = 30008;
const is_keyboard_focusable_property_id: c.PROPERTYID = 30009;
const is_enabled_property_id: c.PROPERTYID = 30010;
const automation_id_property_id: c.PROPERTYID = 30011;
const class_name_property_id: c.PROPERTYID = 30012;
const is_control_element_property_id: c.PROPERTYID = 30016;
const is_content_element_property_id: c.PROPERTYID = 30017;
const native_window_handle_property_id: c.PROPERTYID = 30020;
const is_offscreen_property_id: c.PROPERTYID = 30022;
const provider_description_property_id: c.PROPERTYID = 30107;
const document_control_type_id: c.LONG = 50030;
const uia_e_element_not_available: c.HRESULT = @bitCast(@as(u32, 0x80040201));
const uia_e_invalid_operation: c.HRESULT = @bitCast(@as(u32, 0x80131509));

const class_name = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyTerminal");
const provider_description = std.unicode.utf8ToUtf16LeStringLiteral(
    "Ghostty Win32 UI Automation terminal text provider",
);

pub const State = struct {
    focused: bool = false,
    focusable: bool = true,
    enabled: bool = true,
    offscreen: bool = false,
};

pub const Callbacks = struct {
    userdata: ?*anyopaque,
    generation: *const fn (?*anyopaque, *u64) c.HRESULT,
    build_snapshot: *const fn (?*anyopaque, *?*Snapshot.Shared) c.HRESULT,
    state: *const fn (?*anyopaque, *State) c.HRESULT,
    geometry: *const fn (?*anyopaque, *Snapshot.Geometry) c.HRESULT,
    select: *const fn (?*anyopaque, u64, ?Snapshot.PointRange, bool) c.HRESULT,
    scroll_into_view: *const fn (?*anyopaque, u64, Snapshot.RowRange, bool) c.HRESULT,
};

simple: c.IRawElementProviderSimple = .{ .lpVtbl = @constCast(&simple_vtable) },
text_2: c.ITextProvider2 = .{ .lpVtbl = @constCast(&text_vtable) },
ref_count: std.atomic.Value(c.ULONG) = .init(1),
alloc: Allocator,
ui_thread_id: c.DWORD,
hwnd: c.HWND,
name: []u16,
automation_id: []u16,
callbacks: Callbacks,
cached_snapshot: ?*Snapshot.Shared = null,
detached: bool = false,

pub fn create(
    alloc: Allocator,
    hwnd: c.HWND,
    name_utf8: []const u8,
    callbacks: Callbacks,
) !*UiaTextProvider {
    if (hwnd == null) return error.InvalidWindow;
    const name = try std.unicode.utf8ToUtf16LeAlloc(alloc, name_utf8);
    errdefer alloc.free(name);
    const automation_id_utf8 = try std.fmt.allocPrint(
        alloc,
        "ghostty-terminal-{X}",
        .{@intFromPtr(hwnd)},
    );
    defer alloc.free(automation_id_utf8);
    const automation_id = try std.unicode.utf8ToUtf16LeAlloc(alloc, automation_id_utf8);
    errdefer alloc.free(automation_id);
    const self = try alloc.create(UiaTextProvider);
    self.* = .{
        .alloc = alloc,
        .ui_thread_id = c.GetCurrentThreadId(),
        .hwnd = hwnd,
        .name = name,
        .automation_id = automation_id,
        .callbacks = callbacks,
    };
    return self;
}

pub fn simpleProvider(self: *UiaTextProvider) *c.IRawElementProviderSimple {
    return &self.simple;
}

pub fn textProvider2(self: *UiaTextProvider) *c.ITextProvider2 {
    return &self.text_2;
}

pub fn addRef(self: *UiaTextProvider) void {
    _ = simpleAddRef(&self.simple);
}

pub fn release(self: *UiaTextProvider) void {
    _ = simpleRelease(&self.simple);
}

pub fn setName(self: *UiaTextProvider, name_utf8: []const u8) !void {
    self.assertUiThread();
    if (self.detached) return;
    const next = try std.unicode.utf8ToUtf16LeAlloc(self.alloc, name_utf8);
    self.alloc.free(self.name);
    self.name = next;
}

/// Return a handled result only for the UIA root object id. Every other
/// `WM_GETOBJECT` request must continue through the existing MSAA/default path.
pub fn wmGetObject(
    self: *UiaTextProvider,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) ?c.LRESULT {
    self.assertUiThread();
    if (self.detached or lparam != c.UiaRootObjectId) return null;
    return c.UiaReturnRawElementProvider(self.hwnd, wparam, lparam, &self.simple);
}

/// Disconnect Surface ownership before HWND/core teardown. Retained ranges
/// continue to own immutable snapshots, but all live provider actions fail.
pub fn detach(self: *UiaTextProvider) void {
    self.assertUiThread();
    if (self.detached) return;
    self.detached = true;
    const hwnd = self.hwnd;
    self.hwnd = null;
    if (self.cached_snapshot) |snapshot| {
        self.cached_snapshot = null;
        snapshot.release();
    }
    if (hwnd != null) {
        _ = c.UiaReturnRawElementProvider(hwnd, 0, 0, null);
        _ = c.UiaDisconnectProvider(&self.simple);
    }
}

fn destroy(self: *UiaTextProvider) void {
    std.debug.assert(self.ref_count.load(.acquire) == 0);
    // Surface ownership must disconnect while its final provider reference is
    // still alive. Calling UiaDisconnectProvider after the count reaches zero
    // would allow re-entrant COM AddRef/Release against an object being freed.
    std.debug.assert(self.detached);
    self.alloc.free(self.name);
    self.alloc.free(self.automation_id);
    const alloc = self.alloc;
    self.* = undefined;
    alloc.destroy(self);
}

fn assertUiThread(self: *const UiaTextProvider) void {
    std.debug.assert(c.GetCurrentThreadId() == self.ui_thread_id);
}

/// Acquire one caller-owned reference to a coherent immutable snapshot. Cache
/// publication is generation-checked after unlocked construction; a final
/// raced candidate may satisfy the initiating query but is not mislabeled as
/// current or installed in the cache.
fn acquireSnapshot(
    self: *UiaTextProvider,
    output: *?*Snapshot.Shared,
) c.HRESULT {
    self.assertUiThread();
    output.* = null;
    if (self.detached) return uia_e_element_not_available;

    var attempt: usize = 0;
    while (attempt < 2) : (attempt += 1) {
        var generation: u64 = 0;
        const generation_hr = self.callbacks.generation(
            self.callbacks.userdata,
            &generation,
        );
        if (generation_hr < 0) return generation_hr;
        if (self.cached_snapshot) |cached| {
            if (cached.value.generation == generation) {
                cached.addRef();
                output.* = cached;
                return c.S_OK;
            }
        }

        var built: ?*Snapshot.Shared = null;
        const build_hr = self.callbacks.build_snapshot(
            self.callbacks.userdata,
            &built,
        );
        if (build_hr == c.S_FALSE and built == null) {
            if (attempt + 1 < 2) continue;
            return uia_e_invalid_operation;
        }
        if (build_hr < 0) return build_hr;
        const candidate = built orelse return c.E_UNEXPECTED;

        var current_generation: u64 = 0;
        const current_hr = self.callbacks.generation(
            self.callbacks.userdata,
            &current_generation,
        );
        if (current_hr < 0) {
            candidate.release();
            return current_hr;
        }
        if (candidate.value.generation == current_generation) {
            if (self.cached_snapshot) |previous| previous.release();
            self.cached_snapshot = candidate;
            candidate.addRef();
            output.* = candidate;
            return c.S_OK;
        }

        if (attempt + 1 < 2) {
            candidate.release();
            continue;
        }

        // The copied candidate is internally coherent and can answer this
        // read, but a later query must retry rather than receive it as current.
        output.* = candidate;
        return c.S_OK;
    }
    unreachable;
}

fn rangeCallbacks(self: *UiaTextProvider) UiaTextRange.Callbacks {
    return .{
        .userdata = self,
        .identity = self,
        .add_ref = rangeOwnerAddRef,
        .release = rangeOwnerRelease,
        .get_enclosing = rangeGetEnclosing,
        .geometry = rangeGeometry,
        .select = rangeSelect,
        .scroll_into_view = rangeScrollIntoView,
    };
}

fn rangeGeometry(
    userdata: ?*anyopaque,
    generation: u64,
    output: *Snapshot.Geometry,
) c.HRESULT {
    const self: *UiaTextProvider = @ptrCast(@alignCast(userdata.?));
    if (self.detached) return uia_e_element_not_available;
    var current: u64 = 0;
    const generation_hr = self.callbacks.generation(
        self.callbacks.userdata,
        &current,
    );
    if (generation_hr < 0) return generation_hr;
    if (generation != current) return uia_e_invalid_operation;
    return self.callbacks.geometry(self.callbacks.userdata, output);
}

fn rangeOwnerAddRef(userdata: ?*anyopaque) void {
    _ = providerAddRef(@ptrCast(@alignCast(userdata.?)));
}

fn rangeOwnerRelease(userdata: ?*anyopaque) void {
    _ = providerRelease(@ptrCast(@alignCast(userdata.?)));
}

fn rangeGetEnclosing(
    userdata: ?*anyopaque,
    output: [*c]?*c.IRawElementProviderSimple,
) c.HRESULT {
    const self: *UiaTextProvider = @ptrCast(@alignCast(userdata.?));
    if (output == null) return c.E_POINTER;
    output[0] = null;
    if (self.detached) return uia_e_element_not_available;
    output[0] = &self.simple;
    _ = providerAddRef(self);
    return c.S_OK;
}

fn rangeSelect(
    userdata: ?*anyopaque,
    shared: *Snapshot.Shared,
    range: Snapshot.Range,
    rectangle: bool,
) c.HRESULT {
    const self: *UiaTextProvider = @ptrCast(@alignCast(userdata.?));
    if (self.detached) return uia_e_element_not_available;
    var current: u64 = 0;
    const generation_hr = self.callbacks.generation(self.callbacks.userdata, &current);
    if (generation_hr < 0) return generation_hr;
    const generation = shared.value.generation;
    if (generation != current) return uia_e_invalid_operation;
    return self.callbacks.select(
        self.callbacks.userdata,
        generation,
        shared.value.pointRange(range),
        rectangle,
    );
}

fn rangeScrollIntoView(
    userdata: ?*anyopaque,
    shared: *Snapshot.Shared,
    range: Snapshot.Range,
    degenerate_row: ?u32,
    align_to_top: bool,
) c.HRESULT {
    const self: *UiaTextProvider = @ptrCast(@alignCast(userdata.?));
    if (self.detached) return uia_e_element_not_available;
    var current: u64 = 0;
    const generation_hr = self.callbacks.generation(self.callbacks.userdata, &current);
    if (generation_hr < 0) return generation_hr;
    const generation = shared.value.generation;
    if (generation != current) return uia_e_invalid_operation;
    const rows: Snapshot.RowRange = if (range.start == range.end and
        degenerate_row != null)
        .{ .first = degenerate_row.?, .last = degenerate_row.? }
    else
        shared.value.rowRange(range) orelse return uia_e_invalid_operation;
    return self.callbacks.scroll_into_view(
        self.callbacks.userdata,
        generation,
        rows,
        align_to_top,
    );
}

fn simpleQueryInterface(
    this: [*c]c.IRawElementProviderSimple,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    return queryInterface(fromSimple(this), riid, output);
}

fn simpleAddRef(this: [*c]c.IRawElementProviderSimple) callconv(.c) c.ULONG {
    return providerAddRef(fromSimple(this));
}

fn simpleRelease(this: [*c]c.IRawElementProviderSimple) callconv(.c) c.ULONG {
    return providerRelease(fromSimple(this));
}

fn textQueryInterface(
    this: [*c]c.ITextProvider2,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    return queryInterface(fromText(this), riid, output);
}

fn textAddRef(this: [*c]c.ITextProvider2) callconv(.c) c.ULONG {
    return providerAddRef(fromText(this));
}

fn textRelease(this: [*c]c.ITextProvider2) callconv(.c) c.ULONG {
    return providerRelease(fromText(this));
}

fn queryInterface(
    self: *UiaTextProvider,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) c.HRESULT {
    if (riid == null or output == null) return c.E_POINTER;
    output[0] = null;
    if (guidEqual(riid, &iid_unknown) or
        guidEqual(riid, &iid_raw_element_provider_simple))
    {
        output[0] = &self.simple;
    } else if (guidEqual(riid, &iid_text_provider) or
        guidEqual(riid, &iid_text_provider_2))
    {
        output[0] = &self.text_2;
    } else {
        return c.E_NOINTERFACE;
    }
    _ = providerAddRef(self);
    return c.S_OK;
}

fn providerAddRef(self: *UiaTextProvider) c.ULONG {
    return self.ref_count.fetchAdd(1, .monotonic) + 1;
}

fn providerRelease(self: *UiaTextProvider) c.ULONG {
    const previous = self.ref_count.fetchSub(1, .release);
    std.debug.assert(previous > 0);
    if (previous != 1) return previous - 1;
    _ = self.ref_count.load(.acquire);
    self.destroy();
    return 0;
}

fn simpleGetProviderOptions(
    _: [*c]c.IRawElementProviderSimple,
    output: [*c]c.ProviderOptions,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = c.ProviderOptions_ServerSideProvider;
    return c.S_OK;
}

fn simpleGetPatternProvider(
    this: [*c]c.IRawElementProviderSimple,
    pattern_id: c.PATTERNID,
    output: [*c]?*c.IUnknown,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromSimple(this);
    if (self.detached) return uia_e_element_not_available;
    if (pattern_id != text_pattern_id and pattern_id != text_pattern_2_id)
        return c.S_OK;
    output[0] = @ptrCast(&self.text_2);
    _ = providerAddRef(self);
    return c.S_OK;
}

fn simpleGetPropertyValue(
    this: [*c]c.IRawElementProviderSimple,
    property_id: c.PROPERTYID,
    output: [*c]c.VARIANT,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = std.mem.zeroes(c.VARIANT);
    const self = fromSimple(this);
    if (self.detached) return uia_e_element_not_available;

    var state: State = .{};
    const state_hr = self.callbacks.state(self.callbacks.userdata, &state);
    if (state_hr < 0) return state_hr;
    switch (property_id) {
        control_type_property_id => setI4(output, document_control_type_id),
        name_property_id => return setBstr(output, self.name),
        has_keyboard_focus_property_id => setBool(output, state.focused),
        is_keyboard_focusable_property_id => setBool(output, state.focusable),
        is_enabled_property_id => setBool(output, state.enabled),
        automation_id_property_id => return setBstr(output, self.automation_id),
        class_name_property_id => return setBstr(output, class_name),
        is_control_element_property_id,
        is_content_element_property_id,
        => setBool(output, true),
        native_window_handle_property_id => setI4(
            output,
            @bitCast(@as(u32, @truncate(@intFromPtr(self.hwnd)))),
        ),
        is_offscreen_property_id => setBool(output, state.offscreen),
        provider_description_property_id => return setBstr(output, provider_description),
        else => {},
    }
    return c.S_OK;
}

fn simpleGetHostRawElementProvider(
    this: [*c]c.IRawElementProviderSimple,
    output: [*c]?*c.IRawElementProviderSimple,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromSimple(this);
    if (self.detached) return uia_e_element_not_available;
    return c.UiaHostProviderFromHwnd(self.hwnd, output);
}

fn textGetSelection(
    this: [*c]c.ITextProvider2,
    output: [*c]?*c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromText(this);
    var shared: ?*Snapshot.Shared = null;
    const snapshot_hr = self.acquireSnapshot(&shared);
    if (snapshot_hr < 0) return snapshot_hr;
    defer shared.?.release();
    const snapshot = &shared.?.value;
    const selection = snapshot.selection;
    const range = if (selection) |value|
        value.range
    else if (snapshot.caret) |caret|
        Snapshot.Range{ .start = caret, .end = caret }
    else
        Snapshot.Range{ .start = @intCast(snapshot.text.len), .end = @intCast(snapshot.text.len) };
    return self.createRangeArray(
        shared.?,
        range,
        if (selection) |value| value.rectangle else false,
        if (selection == null) snapshot.caret_row else null,
        output,
    );
}

fn textGetVisibleRanges(
    this: [*c]c.ITextProvider2,
    output: [*c]?*c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromText(this);
    var shared: ?*Snapshot.Shared = null;
    const snapshot_hr = self.acquireSnapshot(&shared);
    if (snapshot_hr < 0) return snapshot_hr;
    defer shared.?.release();
    const snapshot = &shared.?.value;
    if (!snapshot.geometry.visible or snapshot.visible_range == null)
        return emptyRangeArray(output);
    return self.createRangeArray(shared.?, snapshot.visible_range.?, false, null, output);
}

fn textRangeFromChild(
    _: [*c]c.ITextProvider2,
    _: [*c]c.IRawElementProviderSimple,
    output: [*c]?*c.ITextRangeProvider,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    return c.E_INVALIDARG;
}

fn textRangeFromPoint(
    this: [*c]c.ITextProvider2,
    point: c.UiaPoint,
    output: [*c]?*c.ITextRangeProvider,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromText(this);
    var shared: ?*Snapshot.Shared = null;
    const snapshot_hr = self.acquireSnapshot(&shared);
    if (snapshot_hr < 0) return snapshot_hr;
    defer shared.?.release();
    const snapshot = &shared.?.value;
    const mapped = offsetFromScreenPoint(snapshot, point);
    return self.createRange(
        shared.?,
        .{ .start = mapped.offset, .end = mapped.offset },
        false,
        mapped.row,
        output,
    );
}

fn textGetDocumentRange(
    this: [*c]c.ITextProvider2,
    output: [*c]?*c.ITextRangeProvider,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromText(this);
    var shared: ?*Snapshot.Shared = null;
    const snapshot_hr = self.acquireSnapshot(&shared);
    if (snapshot_hr < 0) return snapshot_hr;
    defer shared.?.release();
    return self.createRange(shared.?, shared.?.value.documentRange(), false, null, output);
}

fn textGetSupportedTextSelection(
    _: [*c]c.ITextProvider2,
    output: [*c]c.SupportedTextSelection,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = c.SupportedTextSelection_Single;
    return c.S_OK;
}

fn textRangeFromAnnotation(
    _: [*c]c.ITextProvider2,
    _: [*c]c.IRawElementProviderSimple,
    output: [*c]?*c.ITextRangeProvider,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    return c.S_OK;
}

fn textGetCaretRange(
    this: [*c]c.ITextProvider2,
    active: [*c]c.BOOL,
    output: [*c]?*c.ITextRangeProvider,
) callconv(.c) c.HRESULT {
    if (active == null or output == null) return c.E_POINTER;
    active[0] = c.FALSE;
    output[0] = null;
    const self = fromText(this);
    var shared: ?*Snapshot.Shared = null;
    const snapshot_hr = self.acquireSnapshot(&shared);
    if (snapshot_hr < 0) return snapshot_hr;
    defer shared.?.release();
    var state: State = .{};
    const state_hr = self.callbacks.state(self.callbacks.userdata, &state);
    if (state_hr < 0) return state_hr;
    const snapshot = &shared.?.value;
    const snapshot_caret = snapshot.caret;
    const caret = snapshot_caret orelse @as(u32, @intCast(snapshot.text.len));
    active[0] = if (state.focused and !state.offscreen and snapshot_caret != null)
        c.TRUE
    else
        c.FALSE;
    return self.createRange(
        shared.?,
        .{ .start = caret, .end = caret },
        false,
        snapshot.caret_row,
        output,
    );
}

fn createRange(
    self: *UiaTextProvider,
    shared: *Snapshot.Shared,
    range: Snapshot.Range,
    rectangle: bool,
    degenerate_row: ?u32,
    output: [*c]?*c.ITextRangeProvider,
) c.HRESULT {
    const result = UiaTextRange.createAtRow(
        self.alloc,
        shared,
        range,
        rectangle,
        degenerate_row,
        self.rangeCallbacks(),
    ) catch |err| return errorHresult(err);
    output[0] = result.textRange();
    return c.S_OK;
}

fn createRangeArray(
    self: *UiaTextProvider,
    shared: *Snapshot.Shared,
    range: Snapshot.Range,
    rectangle: bool,
    degenerate_row: ?u32,
    output: [*c]?*c.SAFEARRAY,
) c.HRESULT {
    var text_range: ?*c.ITextRangeProvider = null;
    const range_hr = self.createRange(
        shared,
        range,
        rectangle,
        degenerate_row,
        &text_range,
    );
    if (range_hr < 0) return range_hr;
    defer _ = call(text_range.?, "Release", .{});
    const array = c.SafeArrayCreateVector(c.VT_UNKNOWN, 0, 1) orelse
        return c.E_OUTOFMEMORY;
    errdefer _ = c.SafeArrayDestroy(array);
    var index: c.LONG = 0;
    const put_hr = c.SafeArrayPutElement(array, &index, text_range.?);
    if (put_hr < 0) return put_hr;
    output[0] = array;
    return c.S_OK;
}

fn emptyRangeArray(output: [*c]?*c.SAFEARRAY) c.HRESULT {
    output[0] = c.SafeArrayCreateVector(c.VT_UNKNOWN, 0, 0) orelse
        return c.E_OUTOFMEMORY;
    return c.S_OK;
}

const PointOffset = struct {
    offset: u32,
    row: ?u32,
};

fn offsetFromScreenPoint(snapshot: *const Snapshot, point: c.UiaPoint) PointOffset {
    const document_end: u32 = @intCast(snapshot.text.len);
    const visible = snapshot.visible_rows orelse return .{
        .offset = document_end,
        .row = null,
    };
    if (snapshot.rows.len == 0 or
        snapshot.geometry.cell_width <= 0 or
        snapshot.geometry.cell_height <= 0 or
        !std.math.isFinite(point.x) or
        !std.math.isFinite(point.y))
    {
        return .{ .offset = document_end, .row = null };
    }

    const geometry = snapshot.geometry;
    const relative_y = point.y - @as(f64, @floatFromInt(geometry.screen_y)) - geometry.padding_y;
    const row_float = @floor(relative_y / geometry.cell_height);
    const max_row_offset: u32 = visible.last - visible.first;
    const row_offset: u32 = if (row_float <= 0)
        0
    else if (row_float >= @as(f64, @floatFromInt(max_row_offset)))
        max_row_offset
    else
        @intFromFloat(row_float);
    const row_index = visible.first + row_offset;
    const columns = snapshot.rows[row_index].columns;

    const relative_x = point.x - @as(f64, @floatFromInt(geometry.screen_x)) - geometry.padding_x;
    const cell_float = relative_x / geometry.cell_width;
    const column_floor = @floor(cell_float);
    const column: u32 = if (column_floor <= 0)
        0
    else if (column_floor >= @as(f64, @floatFromInt(columns - 1)))
        columns - 1
    else
        @intFromFloat(column_floor);
    const affinity: Snapshot.Affinity = if (cell_float >= @as(f64, @floatFromInt(column)) + 0.5)
        .trailing
    else
        .leading;
    return .{
        .offset = snapshot.offsetForPoint(
            .{ .row = row_index, .column = column },
            affinity,
        ) orelse document_end,
        .row = row_index,
    };
}

fn errorHresult(err: anyerror) c.HRESULT {
    return switch (err) {
        error.OutOfMemory => c.E_OUTOFMEMORY,
        error.InvalidArgument,
        error.InvalidRange,
        error.DifferentSnapshot,
        => c.E_INVALIDARG,
        else => c.E_UNEXPECTED,
    };
}

fn setBool(output: [*c]c.VARIANT, value: bool) void {
    output[0].unnamed_0.unnamed_0.vt = c.VT_BOOL;
    output[0].unnamed_0.unnamed_0.unnamed_0.boolVal = if (value)
        c.VARIANT_TRUE
    else
        c.VARIANT_FALSE;
}

fn setI4(output: [*c]c.VARIANT, value: c.LONG) void {
    output[0].unnamed_0.unnamed_0.vt = c.VT_I4;
    output[0].unnamed_0.unnamed_0.unnamed_0.lVal = value;
}

fn setBstr(output: [*c]c.VARIANT, value: []const u16) c.HRESULT {
    const result = c.SysAllocStringLen(
        if (value.len == 0) null else value.ptr,
        @intCast(value.len),
    );
    if (result == null) return c.E_OUTOFMEMORY;
    output[0].unnamed_0.unnamed_0.vt = c.VT_BSTR;
    output[0].unnamed_0.unnamed_0.unnamed_0.bstrVal = result;
    return c.S_OK;
}

fn fromSimple(this: [*c]c.IRawElementProviderSimple) *UiaTextProvider {
    return @fieldParentPtr("simple", @as(*c.IRawElementProviderSimple, @ptrCast(this)));
}

fn fromText(this: [*c]c.ITextProvider2) *UiaTextProvider {
    return @fieldParentPtr("text_2", @as(*c.ITextProvider2, @ptrCast(this)));
}

fn guidEqual(a: [*c]const c.GUID, b: *const c.GUID) bool {
    return std.mem.eql(u8, std.mem.asBytes(&a[0]), std.mem.asBytes(b));
}

const simple_vtable: c.IRawElementProviderSimpleVtbl = .{
    .QueryInterface = simpleQueryInterface,
    .AddRef = simpleAddRef,
    .Release = simpleRelease,
    .get_ProviderOptions = simpleGetProviderOptions,
    .GetPatternProvider = simpleGetPatternProvider,
    .GetPropertyValue = simpleGetPropertyValue,
    .get_HostRawElementProvider = simpleGetHostRawElementProvider,
};

const text_vtable: c.ITextProvider2Vtbl = .{
    .QueryInterface = textQueryInterface,
    .AddRef = textAddRef,
    .Release = textRelease,
    .GetSelection = textGetSelection,
    .GetVisibleRanges = textGetVisibleRanges,
    .RangeFromChild = textRangeFromChild,
    .RangeFromPoint = textRangeFromPoint,
    .get_DocumentRange = textGetDocumentRange,
    .get_SupportedTextSelection = textGetSupportedTextSelection,
    .RangeFromAnnotation = textRangeFromAnnotation,
    .GetCaretRange = textGetCaretRange,
};

inline fn call(
    object: anytype,
    comptime method: []const u8,
    args: anytype,
) @TypeOf(@call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args)) {
    return @call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args);
}

const TestOwner = struct {
    alloc: Allocator,
    generation_value: u64 = 1,
    build_count: usize = 0,
    race_once: bool = false,
    retry_once: bool = false,
    state_value: State = .{ .focused = true },
    geometry_visible: bool = true,
    geometry_x: i32 = 100,
    caret_present: bool = true,
    selected: ?Snapshot.PointRange = null,
    scrolled: ?Snapshot.RowRange = null,

    fn generation(userdata: ?*anyopaque, output: *u64) c.HRESULT {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        output.* = self.generation_value;
        return c.S_OK;
    }

    fn buildSnapshot(
        userdata: ?*anyopaque,
        output: *?*Snapshot.Shared,
    ) c.HRESULT {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        if (self.retry_once) {
            self.retry_once = false;
            output.* = null;
            return c.S_FALSE;
        }
        output.* = Snapshot.Shared.create(self.alloc, .{
            .generation = self.generation_value,
            .utf8 = "hello",
            .rows = &.{.{ .columns = 8 }},
            .cells = &.{
                .{ .text_start = 0, .text_len = 1, .row = 0, .column = 0 },
                .{ .text_start = 1, .text_len = 1, .row = 0, .column = 1 },
                .{ .text_start = 2, .text_len = 1, .row = 0, .column = 2 },
                .{ .text_start = 3, .text_len = 1, .row = 0, .column = 3 },
                .{ .text_start = 4, .text_len = 1, .row = 0, .column = 4 },
            },
            .viewport = .{ .first = 0, .last = 0 },
            .selection = .{
                .start = .{ .row = 0, .column = 0 },
                .end = .{ .row = 0, .column = 1 },
            },
            .caret = if (self.caret_present) .{ .row = 0, .column = 2 } else null,
            .geometry = .{
                .screen_x = self.geometry_x,
                .screen_y = 200,
                .client_width = 80,
                .client_height = 20,
                .cell_width = 10,
                .cell_height = 20,
                .visible = self.geometry_visible,
                .focused = true,
            },
        }) catch return c.E_OUTOFMEMORY;
        self.build_count += 1;
        if (self.race_once) {
            self.race_once = false;
            self.generation_value += 1;
        }
        return c.S_OK;
    }

    fn state(userdata: ?*anyopaque, output: *State) c.HRESULT {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        output.* = self.state_value;
        return c.S_OK;
    }

    fn geometry(userdata: ?*anyopaque, output: *Snapshot.Geometry) c.HRESULT {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        output.* = .{
            .screen_x = self.geometry_x,
            .screen_y = 200,
            .client_width = 80,
            .client_height = 20,
            .cell_width = 10,
            .cell_height = 20,
            .visible = self.geometry_visible,
            .focused = self.state_value.focused,
        };
        return c.S_OK;
    }

    fn select(
        userdata: ?*anyopaque,
        _: u64,
        range: ?Snapshot.PointRange,
        _: bool,
    ) c.HRESULT {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        self.selected = range;
        return c.S_OK;
    }

    fn scroll(
        userdata: ?*anyopaque,
        _: u64,
        range: Snapshot.RowRange,
        _: bool,
    ) c.HRESULT {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        self.scrolled = range;
        return c.S_OK;
    }

    fn callbacks(self: *TestOwner) Callbacks {
        return .{
            .userdata = self,
            .generation = TestOwner.generation,
            .build_snapshot = TestOwner.buildSnapshot,
            .state = TestOwner.state,
            .geometry = TestOwner.geometry,
            .select = TestOwner.select,
            .scroll_into_view = TestOwner.scroll,
        };
    }
};

fn testWindow() !c.HWND {
    const instance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed);
    return c.CreateWindowExW(
        c.WS_EX_TOOLWINDOW | c.WS_EX_NOACTIVATE,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        null,
        c.WS_OVERLAPPED,
        -32_000,
        -32_000,
        80,
        20,
        null,
        null,
        instance,
        null,
    ) orelse error.CreateTestWindowFailed;
}

fn providerTestSubclassProc(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
    subclass_id: c.UINT_PTR,
    ref_data: c.DWORD_PTR,
) callconv(.winapi) c.LRESULT {
    const provider: *UiaTextProvider = @ptrFromInt(ref_data);
    if (message == c.WM_GETOBJECT) {
        if (provider.wmGetObject(wparam, lparam)) |result| return result;
    } else if (message == c.WM_NCDESTROY) {
        _ = c.RemoveWindowSubclass(hwnd, providerTestSubclassProc, subclass_id);
    }
    return c.DefSubclassProc(hwnd, message, wparam, lparam);
}

fn rangeFromArray(array: *c.SAFEARRAY) !*c.ITextRangeProvider {
    var index: c.LONG = 0;
    var unknown: ?*c.IUnknown = null;
    if (c.SafeArrayGetElement(array, &index, @ptrCast(&unknown)) < 0 or unknown == null)
        return error.SafeArrayGetElementFailed;
    return @ptrCast(unknown.?);
}

test "UIA point mapping retains trailing blank-row provenance" {
    const testing = std.testing;
    var snapshot = try Snapshot.init(testing.allocator, .{
        .generation = 1,
        .utf8 = "",
        .rows = &.{
            .{ .columns = 4 },
            .{ .columns = 4 },
            .{ .columns = 4 },
        },
        .cells = &.{},
        .viewport = .{ .first = 0, .last = 2 },
        .geometry = .{
            .client_width = 40,
            .client_height = 30,
            .cell_width = 10,
            .cell_height = 10,
            .visible = true,
        },
    });
    defer snapshot.deinit();
    const mapped = offsetFromScreenPoint(&snapshot, .{ .x = 5, .y = 15 });
    try testing.expectEqual(@as(u32, 0), mapped.offset);
    try testing.expectEqual(@as(?u32, 1), mapped.row);
}

test "UIA text provider exposes canonical Simple Text and Text2 identity" {
    const testing = std.testing;
    const initialized = c.CoInitializeEx(
        null,
        c.COINIT_APARTMENTTHREADED | c.COINIT_DISABLE_OLE1DDE,
    );
    if (initialized < 0 and initialized != c.RPC_E_CHANGED_MODE)
        return error.CoInitializeFailed;
    defer if (initialized >= 0) c.CoUninitialize();
    const foreground_before = c.GetForegroundWindow();
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: TestOwner = .{ .alloc = testing.allocator };
    const provider = try UiaTextProvider.create(
        testing.allocator,
        hwnd,
        "Terminal content: 日本語",
        owner.callbacks(),
    );
    defer provider.release();
    defer provider.detach();

    var text_raw: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "QueryInterface", .{
        &iid_text_provider,
        &text_raw,
    }));
    try testing.expect(text_raw.? == @as(*anyopaque, @ptrCast(provider.textProvider2())));
    const text: *c.ITextProvider2 = @ptrCast(@alignCast(text_raw.?));
    defer _ = call(text, "Release", .{});
    var identity: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, call(text, "QueryInterface", .{ &iid_unknown, &identity }));
    try testing.expect(identity.? == @as(*anyopaque, @ptrCast(provider.simpleProvider())));
    _ = call(@as(*c.IRawElementProviderSimple, @ptrCast(@alignCast(identity.?))), "Release", .{});

    var options: c.ProviderOptions = c.ProviderOptions_ClientSideProvider;
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "get_ProviderOptions", .{&options}));
    try testing.expectEqual(c.ProviderOptions_ServerSideProvider, options);
    for ([_]c.PATTERNID{ text_pattern_id, text_pattern_2_id }) |pattern| {
        var pattern_provider: ?*c.IUnknown = null;
        try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "GetPatternProvider", .{
            pattern,
            &pattern_provider,
        }));
        try testing.expect(pattern_provider != null);
        _ = call(pattern_provider.?, "Release", .{});
    }

    var name: c.VARIANT = std.mem.zeroes(c.VARIANT);
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "GetPropertyValue", .{
        name_property_id,
        &name,
    }));
    defer _ = c.VariantClear(&name);
    try testing.expectEqual(@as(c.VARTYPE, c.VT_BSTR), name.unnamed_0.unnamed_0.vt);
    const expected = std.unicode.utf8ToUtf16LeStringLiteral("Terminal content: 日本語");
    try testing.expectEqualSlices(
        u16,
        expected,
        name.unnamed_0.unnamed_0.unnamed_0.bstrVal[0..c.SysStringLen(
            name.unnamed_0.unnamed_0.unnamed_0.bstrVal,
        )],
    );
    var control_type: c.VARIANT = std.mem.zeroes(c.VARIANT);
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "GetPropertyValue", .{
        control_type_property_id,
        &control_type,
    }));
    try testing.expectEqual(document_control_type_id, control_type.unnamed_0.unnamed_0.unnamed_0.lVal);

    var host: ?*c.IRawElementProviderSimple = null;
    try testing.expectEqual(c.S_OK, call(provider.simpleProvider(), "get_HostRawElementProvider", .{&host}));
    try testing.expect(host != null);
    _ = call(host.?, "Release", .{});
    try testing.expect(provider.wmGetObject(0, 0) == null);
    provider.detach();
    provider.detach();
    try testing.expectEqual(foreground_before, c.GetForegroundWindow());
}

test "UIA text provider creation rolls back every allocation failure" {
    const testing = std.testing;
    const initialized = c.CoInitializeEx(
        null,
        c.COINIT_APARTMENTTHREADED | c.COINIT_DISABLE_OLE1DDE,
    );
    if (initialized < 0 and initialized != c.RPC_E_CHANGED_MODE)
        return error.CoInitializeFailed;
    defer if (initialized >= 0) c.CoUninitialize();
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    const Harness = struct {
        fn run(alloc: Allocator, window: c.HWND) !void {
            var owner: TestOwner = .{ .alloc = alloc };
            const provider = try UiaTextProvider.create(
                alloc,
                window,
                "Terminal content: allocation",
                owner.callbacks(),
            );
            provider.detach();
            provider.release();
        }
    };
    try testing.checkAllAllocationFailures(
        testing.allocator,
        Harness.run,
        .{hwnd},
    );
}

test "UIA text provider is discovered through a consumed WM_GETOBJECT request" {
    const testing = std.testing;
    const initialized = c.CoInitializeEx(
        null,
        c.COINIT_APARTMENTTHREADED | c.COINIT_DISABLE_OLE1DDE,
    );
    if (initialized < 0 and initialized != c.RPC_E_CHANGED_MODE)
        return error.CoInitializeFailed;
    defer if (initialized >= 0) c.CoUninitialize();
    const foreground_before = c.GetForegroundWindow();
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: TestOwner = .{ .alloc = testing.allocator };
    const provider = try UiaTextProvider.create(
        testing.allocator,
        hwnd,
        "Terminal content: discovery",
        owner.callbacks(),
    );
    defer provider.release();
    defer provider.detach();
    try testing.expect(c.SetWindowSubclass(
        hwnd,
        providerTestSubclassProc,
        1,
        @intFromPtr(provider),
    ) != 0);
    defer _ = c.RemoveWindowSubclass(hwnd, providerTestSubclassProc, 1);

    var automation_raw: ?*anyopaque = null;
    const create_hr = c.CoCreateInstance(
        &c.CLSID_CUIAutomation,
        null,
        c.CLSCTX_INPROC_SERVER,
        &c.IID_IUIAutomation,
        &automation_raw,
    );
    if (create_hr < 0 or automation_raw == null)
        return error.CreateUiAutomationFailed;
    const automation: *c.IUIAutomation = @ptrCast(@alignCast(automation_raw.?));
    defer _ = call(automation, "Release", .{});

    var element: ?*c.IUIAutomationElement = null;
    try testing.expectEqual(c.S_OK, call(automation, "ElementFromHandle", .{
        hwnd,
        &element,
    }));
    try testing.expect(element != null);
    defer _ = call(element.?, "Release", .{});
    var name: c.VARIANT = std.mem.zeroes(c.VARIANT);
    try testing.expectEqual(c.S_OK, call(element.?, "GetCurrentPropertyValue", .{
        name_property_id,
        &name,
    }));
    defer _ = c.VariantClear(&name);
    try testing.expectEqual(@as(c.VARTYPE, c.VT_BSTR), name.unnamed_0.unnamed_0.vt);
    try testing.expectEqual(foreground_before, c.GetForegroundWindow());
}

test "UIA text provider caches coherent snapshots and returns truthful ranges" {
    const testing = std.testing;
    const initialized = c.CoInitializeEx(
        null,
        c.COINIT_APARTMENTTHREADED | c.COINIT_DISABLE_OLE1DDE,
    );
    if (initialized < 0 and initialized != c.RPC_E_CHANGED_MODE)
        return error.CoInitializeFailed;
    defer if (initialized >= 0) c.CoUninitialize();
    const foreground_before = c.GetForegroundWindow();
    const hwnd = try testWindow();
    defer _ = c.DestroyWindow(hwnd);
    var owner: TestOwner = .{ .alloc = testing.allocator };
    const provider = try UiaTextProvider.create(
        testing.allocator,
        hwnd,
        "Terminal",
        owner.callbacks(),
    );
    defer provider.release();
    const text = provider.textProvider2();

    var document_range: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(text, "get_DocumentRange", .{&document_range}));
    try testing.expect(document_range != null);
    defer _ = call(document_range.?, "Release", .{});
    var document_text: c.BSTR = null;
    try testing.expectEqual(c.S_OK, call(document_range.?, "GetText", .{ -1, &document_text }));
    defer c.SysFreeString(document_text);
    try testing.expectEqualSlices(
        u16,
        std.unicode.utf8ToUtf16LeStringLiteral("hello"),
        document_text[0..c.SysStringLen(document_text)],
    );

    var selection_array: ?*c.SAFEARRAY = null;
    try testing.expectEqual(c.S_OK, call(text, "GetSelection", .{&selection_array}));
    defer _ = c.SafeArrayDestroy(selection_array.?);
    const selected = try rangeFromArray(selection_array.?);
    defer _ = call(selected, "Release", .{});
    var selected_text: c.BSTR = null;
    try testing.expectEqual(c.S_OK, call(selected, "GetText", .{ -1, &selected_text }));
    defer c.SysFreeString(selected_text);
    try testing.expectEqualSlices(u16, &.{ 'h', 'e' }, selected_text[0..c.SysStringLen(selected_text)]);

    var visible_array: ?*c.SAFEARRAY = null;
    try testing.expectEqual(c.S_OK, call(text, "GetVisibleRanges", .{&visible_array}));
    defer _ = c.SafeArrayDestroy(visible_array.?);
    try testing.expectEqual(@as(c.ULONG, 1), visible_array.?.rgsabound[0].cElements);
    var active: c.BOOL = c.FALSE;
    var caret: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(text, "GetCaretRange", .{ &active, &caret }));
    try testing.expectEqual(c.TRUE, active);
    defer _ = call(caret.?, "Release", .{});
    var point_range: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(text, "RangeFromPoint", .{
        c.UiaPoint{ .x = 126, .y = 205 },
        &point_range,
    }));
    defer _ = call(point_range.?, "Release", .{});

    try testing.expectEqual(c.S_OK, call(document_range.?, "Select", .{}));
    try testing.expectEqual(Snapshot.PointRange{
        .start = .{ .row = 0, .column = 0 },
        .end = .{ .row = 0, .column = 4 },
    }, owner.selected.?);
    try testing.expectEqual(c.S_OK, call(document_range.?, "ScrollIntoView", .{c.TRUE}));
    try testing.expectEqual(Snapshot.RowRange{ .first = 0, .last = 0 }, owner.scrolled.?);

    owner.geometry_x = 140;
    var rectangles: ?*c.SAFEARRAY = null;
    try testing.expectEqual(c.S_OK, call(document_range.?, "GetBoundingRectangles", .{&rectangles}));
    defer _ = c.SafeArrayDestroy(rectangles.?);
    var rectangle_data: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, c.SafeArrayAccessData(rectangles.?, &rectangle_data));
    defer _ = c.SafeArrayUnaccessData(rectangles.?);
    const rectangle_values: [*]const f64 = @ptrCast(@alignCast(rectangle_data.?));
    try testing.expectEqual(@as(f64, 140), rectangle_values[0]);

    try testing.expectEqual(@as(usize, 1), owner.build_count);
    owner.generation_value += 1;
    owner.retry_once = true;
    try testing.expectEqual(
        uia_e_invalid_operation,
        call(document_range.?, "Select", .{}),
    );
    var stale_rectangles: ?*c.SAFEARRAY = null;
    try testing.expectEqual(
        uia_e_invalid_operation,
        call(document_range.?, "GetBoundingRectangles", .{&stale_rectangles}),
    );
    try testing.expect(stale_rectangles == null);
    var retried_document: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(text, "get_DocumentRange", .{&retried_document}));
    _ = call(retried_document.?, "Release", .{});
    try testing.expectEqual(@as(usize, 2), owner.build_count);

    owner.generation_value += 1;
    owner.race_once = true;
    var next_document: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(text, "get_DocumentRange", .{&next_document}));
    const next_document_range = next_document.?;
    defer _ = call(next_document_range, "Release", .{});
    try testing.expectEqual(@as(usize, 4), owner.build_count);

    owner.generation_value += 1;
    owner.geometry_visible = false;
    owner.state_value.offscreen = true;
    var hidden_active: c.BOOL = c.FALSE;
    var hidden_caret: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(text, "GetCaretRange", .{ &hidden_active, &hidden_caret }));
    try testing.expectEqual(c.FALSE, hidden_active);
    _ = call(hidden_caret.?, "Release", .{});

    owner.generation_value += 1;
    owner.caret_present = false;
    var absent_active: c.BOOL = c.TRUE;
    var absent_caret: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(text, "GetCaretRange", .{ &absent_active, &absent_caret }));
    try testing.expectEqual(c.FALSE, absent_active);
    _ = call(absent_caret.?, "Release", .{});

    provider.detach();
    try testing.expectEqual(uia_e_element_not_available, call(text, "get_DocumentRange", .{&next_document}));
    try testing.expectEqual(uia_e_element_not_available, call(document_range.?, "Select", .{}));
    var retained_text: c.BSTR = null;
    try testing.expectEqual(c.S_OK, call(document_range.?, "GetText", .{ -1, &retained_text }));
    defer c.SysFreeString(retained_text);
    try testing.expectEqual(foreground_before, c.GetForegroundWindow());
}
