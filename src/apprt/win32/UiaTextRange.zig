//! COM `ITextRangeProvider` over an immutable UI Automation terminal snapshot.

const UiaTextRange = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Snapshot = @import("UiaTextSnapshot.zig");
const Model = @import("UiaTextRangeModel.zig");
const c = @import("../../os/windows/c.zig").c;

const iid_unknown: c.GUID = .{
    .Data1 = 0x00000000,
    .Data2 = 0x0000,
    .Data3 = 0x0000,
    .Data4 = .{ 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
};
const iid_text_range_provider: c.GUID = .{
    .Data1 = 0x5347ad7b,
    .Data2 = 0xc355,
    .Data3 = 0x46f8,
    .Data4 = .{ 0xaf, 0xf5, 0x90, 0x90, 0x33, 0x58, 0x2f, 0x63 },
};
const is_read_only_attribute_id: c.TEXTATTRIBUTEID = 40015;
const uia_e_invalid_operation: c.HRESULT = @bitCast(@as(u32, 0x80131509));

pub const Callbacks = struct {
    userdata: ?*anyopaque,
    /// Stable identity of the provider which created the range.
    identity: *anyopaque,
    add_ref: *const fn (?*anyopaque) void,
    release: *const fn (?*anyopaque) void,
    get_enclosing: *const fn (?*anyopaque, [*c]?*c.IRawElementProviderSimple) c.HRESULT,
    geometry: *const fn (?*anyopaque, u64, *Snapshot.Geometry) c.HRESULT,
    select: *const fn (?*anyopaque, *Snapshot.Shared, Snapshot.Range, bool) c.HRESULT,
    scroll_into_view: *const fn (?*anyopaque, *Snapshot.Shared, Snapshot.Range, ?u32, bool) c.HRESULT,
};

interface: c.ITextRangeProvider = .{ .lpVtbl = @constCast(&vtable) },
ref_count: std.atomic.Value(c.ULONG) = .init(1),
alloc: Allocator,
shared: *Snapshot.Shared,
model: Model,
callbacks: Callbacks,
degenerate_row: ?u32 = null,

pub fn create(
    alloc: Allocator,
    shared: *Snapshot.Shared,
    range: Snapshot.Range,
    rectangle: bool,
    callbacks: Callbacks,
) (Allocator.Error || Model.Error)!*UiaTextRange {
    return createAtRow(alloc, shared, range, rectangle, null, callbacks);
}

pub fn createAtRow(
    alloc: Allocator,
    shared: *Snapshot.Shared,
    range: Snapshot.Range,
    rectangle: bool,
    degenerate_row: ?u32,
    callbacks: Callbacks,
) (Allocator.Error || Model.Error)!*UiaTextRange {
    const model = try Model.init(&shared.value, range, rectangle);
    const self = try alloc.create(UiaTextRange);
    callbacks.add_ref(callbacks.userdata);
    shared.addRef();
    self.* = .{
        .alloc = alloc,
        .shared = shared,
        .model = model,
        .callbacks = callbacks,
        .degenerate_row = if (model.range.start == model.range.end)
            degenerate_row
        else
            null,
    };
    return self;
}

pub fn textRange(self: *UiaTextRange) *c.ITextRangeProvider {
    return &self.interface;
}

pub fn addRef(self: *UiaTextRange) void {
    _ = rangeAddRef(&self.interface);
}

pub fn release(self: *UiaTextRange) void {
    _ = rangeRelease(&self.interface);
}

fn destroy(self: *UiaTextRange) void {
    std.debug.assert(self.ref_count.load(.acquire) == 0);
    self.callbacks.release(self.callbacks.userdata);
    self.shared.release();
    const alloc = self.alloc;
    self.* = undefined;
    alloc.destroy(self);
}

fn rangeQueryInterface(
    this: [*c]c.ITextRangeProvider,
    riid: [*c]const c.GUID,
    output: [*c]?*anyopaque,
) callconv(.c) c.HRESULT {
    if (riid == null or output == null) return c.E_POINTER;
    output[0] = null;
    if (!guidEqual(riid, &iid_unknown) and
        !guidEqual(riid, &iid_text_range_provider))
    {
        return c.E_NOINTERFACE;
    }
    output[0] = &fromInterface(this).interface;
    _ = rangeAddRef(this);
    return c.S_OK;
}

fn rangeAddRef(this: [*c]c.ITextRangeProvider) callconv(.c) c.ULONG {
    return fromInterface(this).ref_count.fetchAdd(1, .monotonic) + 1;
}

fn rangeRelease(this: [*c]c.ITextRangeProvider) callconv(.c) c.ULONG {
    const self = fromInterface(this);
    const previous = self.ref_count.fetchSub(1, .release);
    std.debug.assert(previous > 0);
    if (previous != 1) return previous - 1;
    _ = self.ref_count.load(.acquire);
    self.destroy();
    return 0;
}

fn rangeClone(
    this: [*c]c.ITextRangeProvider,
    output: [*c]?*c.ITextRangeProvider,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromInterface(this);
    const clone = createAtRow(
        self.alloc,
        self.shared,
        self.model.range,
        self.model.rectangle,
        self.degenerate_row,
        self.callbacks,
    ) catch |err| return errorHresult(err);
    output[0] = &clone.interface;
    return c.S_OK;
}

fn rangeCompare(
    this: [*c]c.ITextRangeProvider,
    target: [*c]c.ITextRangeProvider,
    output: [*c]c.BOOL,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = c.FALSE;
    const self = fromInterface(this);
    const other = compatibleTarget(self, target) orelse return c.E_INVALIDARG;
    output[0] = if (self.model.compare(other.model) catch return c.E_INVALIDARG)
        c.TRUE
    else
        c.FALSE;
    return c.S_OK;
}

fn rangeCompareEndpoints(
    this: [*c]c.ITextRangeProvider,
    endpoint: c.TextPatternRangeEndpoint,
    target: [*c]c.ITextRangeProvider,
    target_endpoint: c.TextPatternRangeEndpoint,
    output: [*c]c_int,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = 0;
    const self = fromInterface(this);
    const other = compatibleTarget(self, target) orelse return c.E_INVALIDARG;
    output[0] = self.model.compareEndpoints(
        modelEndpoint(endpoint) orelse return c.E_INVALIDARG,
        other.model,
        modelEndpoint(target_endpoint) orelse return c.E_INVALIDARG,
    ) catch return c.E_INVALIDARG;
    return c.S_OK;
}

fn rangeExpandToEnclosingUnit(
    this: [*c]c.ITextRangeProvider,
    unit: c.TextUnit,
) callconv(.c) c.HRESULT {
    const requested = modelUnit(unit) orelse return c.E_INVALIDARG;
    const self = fromInterface(this);
    self.model.expandToEnclosingUnit(requested);
    self.degenerate_row = null;
    return c.S_OK;
}

fn rangeFindAttribute(
    this: [*c]c.ITextRangeProvider,
    attribute_id: c.TEXTATTRIBUTEID,
    value: c.VARIANT,
    _: c.BOOL,
    output: [*c]?*c.ITextRangeProvider,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    if (attribute_id != is_read_only_attribute_id or
        value.unnamed_0.unnamed_0.vt != c.VT_BOOL or
        value.unnamed_0.unnamed_0.unnamed_0.boolVal == c.VARIANT_FALSE)
    {
        return c.S_OK;
    }
    return rangeClone(this, output);
}

fn rangeFindText(
    this: [*c]c.ITextRangeProvider,
    text: c.BSTR,
    backward: c.BOOL,
    ignore_case: c.BOOL,
    output: [*c]?*c.ITextRangeProvider,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    if (text == null) return c.E_INVALIDARG;
    const needle_len: usize = c.SysStringLen(text);
    if (needle_len == 0 or needle_len > std.math.maxInt(c_int))
        return c.E_INVALIDARG;

    const self = fromInterface(this);
    const found = findTextModel(self.model, text[0..needle_len], backward != 0, ignore_case != 0) orelse
        return c.S_OK;
    const result = create(
        self.alloc,
        self.shared,
        found.range,
        false,
        self.callbacks,
    ) catch |err| return errorHresult(err);
    output[0] = &result.interface;
    return c.S_OK;
}

fn rangeGetAttributeValue(
    _: [*c]c.ITextRangeProvider,
    attribute_id: c.TEXTATTRIBUTEID,
    output: [*c]c.VARIANT,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = std.mem.zeroes(c.VARIANT);
    if (attribute_id == is_read_only_attribute_id) {
        output[0].unnamed_0.unnamed_0.vt = c.VT_BOOL;
        output[0].unnamed_0.unnamed_0.unnamed_0.boolVal = c.VARIANT_TRUE;
        return c.S_OK;
    }

    var unsupported: ?*c.IUnknown = null;
    const hr = c.UiaGetReservedNotSupportedValue(&unsupported);
    if (hr < 0) return hr;
    output[0].unnamed_0.unnamed_0.vt = c.VT_UNKNOWN;
    output[0].unnamed_0.unnamed_0.unnamed_0.punkVal = unsupported;
    return c.S_OK;
}

fn rangeGetBoundingRectangles(
    this: [*c]c.ITextRangeProvider,
    output: [*c]?*c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromInterface(this);
    var geometry = self.shared.value.geometry;
    const geometry_hr = self.callbacks.geometry(
        self.callbacks.userdata,
        self.shared.value.generation,
        &geometry,
    );
    if (geometry_hr < 0) return geometry_hr;
    const rectangles = self.model.boundingRectanglesWithGeometry(
        self.alloc,
        geometry,
    ) catch |err|
        return errorHresult(err);
    defer self.alloc.free(rectangles);
    const value_count = std.math.mul(usize, rectangles.len, 4) catch
        return c.E_OUTOFMEMORY;
    if (value_count > std.math.maxInt(c.ULONG)) return c.E_OUTOFMEMORY;
    const array = c.SafeArrayCreateVector(c.VT_R8, 0, @intCast(value_count)) orelse
        return c.E_OUTOFMEMORY;
    errdefer _ = c.SafeArrayDestroy(array);
    if (value_count > 0) {
        var raw: ?*anyopaque = null;
        const access_hr = c.SafeArrayAccessData(array, &raw);
        if (access_hr < 0 or raw == null) return if (access_hr < 0) access_hr else c.E_UNEXPECTED;
        const values: [*]f64 = @ptrCast(@alignCast(raw.?));
        for (rectangles, 0..) |rect, index| {
            const base = index * 4;
            values[base] = rect.left;
            values[base + 1] = rect.top;
            values[base + 2] = rect.width;
            values[base + 3] = rect.height;
        }
        const unaccess_hr = c.SafeArrayUnaccessData(array);
        if (unaccess_hr < 0) return unaccess_hr;
    }
    output[0] = array;
    return c.S_OK;
}

fn rangeGetEnclosingElement(
    this: [*c]c.ITextRangeProvider,
    output: [*c]?*c.IRawElementProviderSimple,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const self = fromInterface(this);
    return self.callbacks.get_enclosing(self.callbacks.userdata, output);
}

fn rangeGetText(
    this: [*c]c.ITextRangeProvider,
    max_length: c_int,
    output: [*c]c.BSTR,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = null;
    const value = fromInterface(this).model.text(max_length) catch |err|
        return errorHresult(err);
    output[0] = c.SysAllocStringLen(
        if (value.len == 0) null else value.ptr,
        @intCast(value.len),
    );
    if (output[0] == null) return c.E_OUTOFMEMORY;
    return c.S_OK;
}

fn rangeMove(
    this: [*c]c.ITextRangeProvider,
    unit: c.TextUnit,
    count: c_int,
    output: [*c]c_int,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = 0;
    const requested = modelUnit(unit) orelse return c.E_INVALIDARG;
    const self = fromInterface(this);
    output[0] = self.model.move(requested, count);
    if (count != 0) self.degenerate_row = null;
    return c.S_OK;
}

fn rangeMoveEndpointByUnit(
    this: [*c]c.ITextRangeProvider,
    endpoint: c.TextPatternRangeEndpoint,
    unit: c.TextUnit,
    count: c_int,
    output: [*c]c_int,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = 0;
    const requested_endpoint = modelEndpoint(endpoint) orelse return c.E_INVALIDARG;
    const requested_unit = modelUnit(unit) orelse return c.E_INVALIDARG;
    const self = fromInterface(this);
    output[0] = self.model.moveEndpointByUnit(
        requested_endpoint,
        requested_unit,
        count,
    );
    if (count != 0) self.degenerate_row = null;
    return c.S_OK;
}

fn rangeMoveEndpointByRange(
    this: [*c]c.ITextRangeProvider,
    endpoint: c.TextPatternRangeEndpoint,
    target: [*c]c.ITextRangeProvider,
    target_endpoint: c.TextPatternRangeEndpoint,
) callconv(.c) c.HRESULT {
    const self = fromInterface(this);
    const other = compatibleTarget(self, target) orelse return c.E_INVALIDARG;
    self.model.moveEndpointByRange(
        modelEndpoint(endpoint) orelse return c.E_INVALIDARG,
        other.model,
        modelEndpoint(target_endpoint) orelse return c.E_INVALIDARG,
    ) catch return c.E_INVALIDARG;
    self.degenerate_row = null;
    return c.S_OK;
}

fn rangeSelect(this: [*c]c.ITextRangeProvider) callconv(.c) c.HRESULT {
    const self = fromInterface(this);
    return self.callbacks.select(
        self.callbacks.userdata,
        self.shared,
        self.model.range,
        self.model.rectangle,
    );
}

fn rangeAddToSelection(_: [*c]c.ITextRangeProvider) callconv(.c) c.HRESULT {
    return uia_e_invalid_operation;
}

fn rangeRemoveFromSelection(_: [*c]c.ITextRangeProvider) callconv(.c) c.HRESULT {
    return uia_e_invalid_operation;
}

fn rangeScrollIntoView(
    this: [*c]c.ITextRangeProvider,
    align_to_top: c.BOOL,
) callconv(.c) c.HRESULT {
    const self = fromInterface(this);
    return self.callbacks.scroll_into_view(
        self.callbacks.userdata,
        self.shared,
        self.model.range,
        self.degenerate_row,
        align_to_top != 0,
    );
}

fn rangeGetChildren(
    _: [*c]c.ITextRangeProvider,
    output: [*c]?*c.SAFEARRAY,
) callconv(.c) c.HRESULT {
    if (output == null) return c.E_POINTER;
    output[0] = c.SafeArrayCreateVector(c.VT_UNKNOWN, 0, 0) orelse
        return c.E_OUTOFMEMORY;
    return c.S_OK;
}

fn compatibleTarget(
    self: *const UiaTextRange,
    target: [*c]c.ITextRangeProvider,
) ?*UiaTextRange {
    if (target == null or target[0].lpVtbl != @as([*c]c.ITextRangeProviderVtbl, @ptrCast(@constCast(&vtable))))
        return null;
    const other = fromInterface(target);
    if (self.callbacks.identity != other.callbacks.identity) return null;
    return other;
}

fn findTextModel(
    model: Model,
    needle: []const u16,
    backward: bool,
    ignore_case: bool,
) ?Model {
    const spans = model.snapshot.spans;
    var remaining = spans.len;
    var forward_index: usize = 0;
    while (remaining > 0) : (remaining -= 1) {
        const index = if (backward) remaining - 1 else forward_index;
        forward_index += 1;
        const start = spans[index].range.start;
        if (start < model.range.start or start >= model.range.end) continue;
        const end = std.math.add(u32, start, @intCast(needle.len)) catch continue;
        if (end > model.range.end or !isBoundary(model.snapshot, end)) continue;
        const candidate = model.snapshot.text[start..end];
        if (c.CompareStringOrdinal(
            candidate.ptr,
            @intCast(candidate.len),
            needle.ptr,
            @intCast(needle.len),
            if (ignore_case) c.TRUE else c.FALSE,
        ) != c.CSTR_EQUAL) continue;
        return Model.init(model.snapshot, .{ .start = start, .end = end }, false) catch
            return null;
    }
    return null;
}

fn isBoundary(snapshot: *const Snapshot, offset: u32) bool {
    if (offset == 0 or offset == snapshot.text.len) return true;
    for (snapshot.spans) |span| {
        if (offset == span.range.start or offset == span.range.end) return true;
    }
    return false;
}

fn modelUnit(unit: c.TextUnit) ?Model.Unit {
    return switch (unit) {
        c.TextUnit_Character => .character,
        c.TextUnit_Format => .format,
        c.TextUnit_Word => .word,
        c.TextUnit_Line => .line,
        c.TextUnit_Paragraph => .paragraph,
        c.TextUnit_Page => .page,
        c.TextUnit_Document => .document,
        else => null,
    };
}

fn modelEndpoint(endpoint: c.TextPatternRangeEndpoint) ?Model.Endpoint {
    return switch (endpoint) {
        c.TextPatternRangeEndpoint_Start => .start,
        c.TextPatternRangeEndpoint_End => .end,
        else => null,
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

fn guidEqual(a: [*c]const c.GUID, b: *const c.GUID) bool {
    return std.mem.eql(u8, std.mem.asBytes(&a[0]), std.mem.asBytes(b));
}

fn fromInterface(this: [*c]c.ITextRangeProvider) *UiaTextRange {
    return @fieldParentPtr("interface", @as(*c.ITextRangeProvider, @ptrCast(this)));
}

inline fn call(
    object: anytype,
    comptime method: []const u8,
    args: anytype,
) @TypeOf(@call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args)) {
    return @call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args);
}

const vtable: c.ITextRangeProviderVtbl = .{
    .QueryInterface = rangeQueryInterface,
    .AddRef = rangeAddRef,
    .Release = rangeRelease,
    .Clone = rangeClone,
    .Compare = rangeCompare,
    .CompareEndpoints = rangeCompareEndpoints,
    .ExpandToEnclosingUnit = rangeExpandToEnclosingUnit,
    .FindAttribute = rangeFindAttribute,
    .FindText = rangeFindText,
    .GetAttributeValue = rangeGetAttributeValue,
    .GetBoundingRectangles = rangeGetBoundingRectangles,
    .GetEnclosingElement = rangeGetEnclosingElement,
    .GetText = rangeGetText,
    .Move = rangeMove,
    .MoveEndpointByUnit = rangeMoveEndpointByUnit,
    .MoveEndpointByRange = rangeMoveEndpointByRange,
    .Select = rangeSelect,
    .AddToSelection = rangeAddToSelection,
    .RemoveFromSelection = rangeRemoveFromSelection,
    .ScrollIntoView = rangeScrollIntoView,
    .GetChildren = rangeGetChildren,
};

const TestOwner = struct {
    refs: usize = 1,
    selected: ?Snapshot.Range = null,
    scrolled: ?Snapshot.Range = null,
    scrolled_row: ?u32 = null,
    detached: bool = false,

    fn addRef(userdata: ?*anyopaque) void {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        self.refs += 1;
    }

    fn release(userdata: ?*anyopaque) void {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
    }

    fn getEnclosing(
        userdata: ?*anyopaque,
        output: [*c]?*c.IRawElementProviderSimple,
    ) c.HRESULT {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        output[0] = null;
        return if (self.detached)
            @bitCast(@as(u32, 0x80040201))
        else
            c.S_FALSE;
    }

    fn select(
        userdata: ?*anyopaque,
        _: *Snapshot.Shared,
        range: Snapshot.Range,
        _: bool,
    ) c.HRESULT {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        if (self.detached) return @bitCast(@as(u32, 0x80040201));
        self.selected = range;
        return c.S_OK;
    }

    fn geometry(
        _: ?*anyopaque,
        _: u64,
        output: *Snapshot.Geometry,
    ) c.HRESULT {
        output.screen_x += 5;
        return c.S_OK;
    }

    fn scroll(
        userdata: ?*anyopaque,
        _: *Snapshot.Shared,
        range: Snapshot.Range,
        row: ?u32,
        _: bool,
    ) c.HRESULT {
        const self: *TestOwner = @ptrCast(@alignCast(userdata.?));
        if (self.detached) return @bitCast(@as(u32, 0x80040201));
        self.scrolled = range;
        self.scrolled_row = row;
        return c.S_OK;
    }

    fn callbacks(self: *TestOwner) Callbacks {
        return .{
            .userdata = self,
            .identity = self,
            .add_ref = TestOwner.addRef,
            .release = TestOwner.release,
            .get_enclosing = TestOwner.getEnclosing,
            .geometry = TestOwner.geometry,
            .select = TestOwner.select,
            .scroll_into_view = TestOwner.scroll,
        };
    }
};

fn testShared(alloc: Allocator) !*Snapshot.Shared {
    return .create(alloc, .{
        .generation = 17,
        .utf8 = "hello 🙂\rworld",
        .rows = &.{ .{ .columns = 8 }, .{ .columns = 8 } },
        .cells = &.{
            .{ .text_start = 0, .text_len = 1, .row = 0, .column = 0 },
            .{ .text_start = 1, .text_len = 1, .row = 0, .column = 1 },
            .{ .text_start = 2, .text_len = 1, .row = 0, .column = 2 },
            .{ .text_start = 3, .text_len = 1, .row = 0, .column = 3 },
            .{ .text_start = 4, .text_len = 1, .row = 0, .column = 4 },
            .{ .text_start = 5, .text_len = 1, .row = 0, .column = 5, .word_boundary = true },
            .{ .text_start = 6, .text_len = 4, .row = 0, .column = 6, .width = 2 },
            .{ .text_start = 11, .text_len = 1, .row = 1, .column = 0 },
            .{ .text_start = 12, .text_len = 1, .row = 1, .column = 1 },
            .{ .text_start = 13, .text_len = 1, .row = 1, .column = 2 },
            .{ .text_start = 14, .text_len = 1, .row = 1, .column = 3 },
            .{ .text_start = 15, .text_len = 1, .row = 1, .column = 4 },
        },
        .viewport = .{ .first = 0, .last = 1 },
        .geometry = .{
            .screen_x = 10,
            .screen_y = 20,
            .client_width = 80,
            .client_height = 40,
            .cell_width = 8,
            .cell_height = 16,
            .visible = true,
        },
    });
}

test "UIA COM text range owns snapshot and implements identity clone and text" {
    const testing = std.testing;
    const shared = try testShared(testing.allocator);
    defer shared.release();
    var owner: TestOwner = .{};
    const range = try UiaTextRange.create(
        testing.allocator,
        shared,
        shared.value.documentRange(),
        false,
        owner.callbacks(),
    );
    defer range.release();
    try testing.expectEqual(@as(usize, 2), owner.refs);

    var raw: ?*anyopaque = null;
    try testing.expectEqual(c.S_OK, call(range.textRange(), "QueryInterface", .{
        &iid_unknown,
        &raw,
    }));
    try testing.expect(raw.? == @as(*anyopaque, @ptrCast(range.textRange())));
    _ = call(@as(*c.ITextRangeProvider, @ptrCast(@alignCast(raw.?))), "Release", .{});

    var clone: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(range.textRange(), "Clone", .{&clone}));
    defer _ = call(clone.?, "Release", .{});
    var equal: c.BOOL = c.FALSE;
    try testing.expectEqual(c.S_OK, call(range.textRange(), "Compare", .{ clone, &equal }));
    try testing.expectEqual(c.TRUE, equal);

    var text: c.BSTR = null;
    try testing.expectEqual(c.S_OK, call(range.textRange(), "GetText", .{ -1, &text }));
    defer c.SysFreeString(text);
    try testing.expectEqualSlices(u16, shared.value.text, text[0..c.SysStringLen(text)]);
}

test "UIA COM text range marshals arrays attributes find and actions" {
    const testing = std.testing;
    const shared = try testShared(testing.allocator);
    defer shared.release();
    var owner: TestOwner = .{};
    const range = try UiaTextRange.create(
        testing.allocator,
        shared,
        shared.value.documentRange(),
        false,
        owner.callbacks(),
    );
    defer range.release();

    const needle = c.SysAllocString(std.unicode.utf8ToUtf16LeStringLiteral("WORLD"));
    try testing.expect(needle != null);
    defer c.SysFreeString(needle);
    var found: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(range.textRange(), "FindText", .{
        needle,
        c.FALSE,
        c.TRUE,
        &found,
    }));
    try testing.expect(found != null);
    defer _ = call(found.?, "Release", .{});

    var value: c.VARIANT = std.mem.zeroes(c.VARIANT);
    try testing.expectEqual(c.S_OK, call(range.textRange(), "GetAttributeValue", .{
        is_read_only_attribute_id,
        &value,
    }));
    defer _ = c.VariantClear(&value);
    try testing.expectEqual(@as(c.VARTYPE, c.VT_BOOL), value.unnamed_0.unnamed_0.vt);
    try testing.expect(value.unnamed_0.unnamed_0.unnamed_0.boolVal != c.VARIANT_FALSE);

    var rectangles: ?*c.SAFEARRAY = null;
    try testing.expectEqual(c.S_OK, call(range.textRange(), "GetBoundingRectangles", .{&rectangles}));
    try testing.expect(rectangles != null);
    defer _ = c.SafeArrayDestroy(rectangles.?);
    try testing.expectEqual(@as(c.ULONG, 8), rectangles.?.rgsabound[0].cElements);

    var children: ?*c.SAFEARRAY = null;
    try testing.expectEqual(c.S_OK, call(range.textRange(), "GetChildren", .{&children}));
    try testing.expect(children != null);
    defer _ = c.SafeArrayDestroy(children.?);
    try testing.expectEqual(@as(c.ULONG, 0), children.?.rgsabound[0].cElements);

    try testing.expectEqual(c.S_OK, call(range.textRange(), "Select", .{}));
    try testing.expectEqual(shared.value.documentRange(), owner.selected.?);
    try testing.expectEqual(c.S_OK, call(range.textRange(), "ScrollIntoView", .{c.TRUE}));
    try testing.expectEqual(shared.value.documentRange(), owner.scrolled.?);
    try testing.expect(owner.scrolled_row == null);

    const row_anchored = try UiaTextRange.createAtRow(
        testing.allocator,
        shared,
        .{ .start = 0, .end = 0 },
        false,
        1,
        owner.callbacks(),
    );
    defer row_anchored.release();
    try testing.expectEqual(c.S_OK, call(row_anchored.textRange(), "ScrollIntoView", .{c.TRUE}));
    try testing.expectEqual(@as(?u32, 1), owner.scrolled_row);
    try testing.expectEqual(uia_e_invalid_operation, call(range.textRange(), "AddToSelection", .{}));
    try testing.expectEqual(uia_e_invalid_operation, call(range.textRange(), "RemoveFromSelection", .{}));

    owner.detached = true;
    try testing.expect(call(range.textRange(), "Select", .{}) < 0);
    var enclosing: ?*c.IRawElementProviderSimple = null;
    try testing.expect(call(range.textRange(), "GetEnclosingElement", .{&enclosing}) < 0);
    try testing.expect(enclosing == null);
}

test "UIA COM text range covers endpoint methods attributes and provider identity" {
    const testing = std.testing;
    const shared = try testShared(testing.allocator);
    defer shared.release();
    var owner: TestOwner = .{};
    var foreign_owner: TestOwner = .{};
    const range = try UiaTextRange.create(
        testing.allocator,
        shared,
        .{ .start = 0, .end = 5 },
        false,
        owner.callbacks(),
    );
    defer range.release();
    const target = try UiaTextRange.create(
        testing.allocator,
        shared,
        .{ .start = 9, .end = 14 },
        false,
        owner.callbacks(),
    );
    defer target.release();
    const foreign = try UiaTextRange.create(
        testing.allocator,
        shared,
        shared.value.documentRange(),
        false,
        foreign_owner.callbacks(),
    );
    defer foreign.release();

    var comparison: c_int = 0;
    try testing.expectEqual(c.S_OK, call(range.textRange(), "CompareEndpoints", .{
        c.TextPatternRangeEndpoint_End,
        target.textRange(),
        c.TextPatternRangeEndpoint_Start,
        &comparison,
    }));
    try testing.expectEqual(@as(c_int, -1), comparison);
    try testing.expectEqual(c.E_INVALIDARG, call(range.textRange(), "CompareEndpoints", .{
        c.TextPatternRangeEndpoint_Start,
        foreign.textRange(),
        c.TextPatternRangeEndpoint_Start,
        &comparison,
    }));

    try testing.expectEqual(c.S_OK, call(range.textRange(), "MoveEndpointByRange", .{
        c.TextPatternRangeEndpoint_Start,
        target.textRange(),
        c.TextPatternRangeEndpoint_End,
    }));
    var equal: c.BOOL = c.FALSE;
    try testing.expectEqual(c.S_OK, call(range.textRange(), "Compare", .{ target.textRange(), &equal }));
    try testing.expectEqual(c.FALSE, equal);

    var moved: c_int = 0;
    try testing.expectEqual(c.S_OK, call(range.textRange(), "MoveEndpointByUnit", .{
        c.TextPatternRangeEndpoint_Start,
        c.TextUnit_Character,
        -1,
        &moved,
    }));
    try testing.expectEqual(@as(c_int, -1), moved);
    try testing.expectEqual(c.S_OK, call(range.textRange(), "ExpandToEnclosingUnit", .{
        c.TextUnit_Format,
    }));

    var query: c.VARIANT = std.mem.zeroes(c.VARIANT);
    query.unnamed_0.unnamed_0.vt = c.VT_BOOL;
    query.unnamed_0.unnamed_0.unnamed_0.boolVal = c.VARIANT_TRUE;
    var found_attribute: ?*c.ITextRangeProvider = null;
    try testing.expectEqual(c.S_OK, call(range.textRange(), "FindAttribute", .{
        is_read_only_attribute_id,
        query,
        c.FALSE,
        &found_attribute,
    }));
    try testing.expect(found_attribute != null);
    defer _ = call(found_attribute.?, "Release", .{});

    var unsupported: c.VARIANT = std.mem.zeroes(c.VARIANT);
    try testing.expectEqual(c.S_OK, call(range.textRange(), "GetAttributeValue", .{
        @as(c.TEXTATTRIBUTEID, 49999),
        &unsupported,
    }));
    defer _ = c.VariantClear(&unsupported);
    try testing.expectEqual(@as(c.VARTYPE, c.VT_UNKNOWN), unsupported.unnamed_0.unnamed_0.vt);
    try testing.expect(unsupported.unnamed_0.unnamed_0.unnamed_0.punkVal != null);
}

test "UIA COM text range allocation failure leaves owner and snapshot references balanced" {
    const testing = std.testing;
    const shared = try testShared(testing.allocator);
    defer shared.release();
    var owner: TestOwner = .{};
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, UiaTextRange.create(
        failing.allocator(),
        shared,
        shared.value.documentRange(),
        false,
        owner.callbacks(),
    ));
    try testing.expectEqual(@as(usize, 1), owner.refs);
    try testing.expectEqual(@as(usize, 1), shared.ref_count.load(.acquire));
}
