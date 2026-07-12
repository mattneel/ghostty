//! Pure UTF-16 document state for a Win32 TSF text store.
//!
//! Text Services Framework ACP positions are UTF-16 code-unit offsets. This
//! model deliberately has no Windows dependencies so range, replacement, and
//! composition behavior can be exhaustively tested without creating an HWND or
//! activating an input service.

const TsfModel = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const acp_end: i32 = -1;

pub const Error = Allocator.Error || error{
    CompositionActive,
    InvalidRange,
    InvalidUtf16,
    InvalidUtf16Boundary,
    NoComposition,
};

pub const Range = struct {
    start: u32 = 0,
    end: u32 = 0,

    pub fn len(self: Range) u32 {
        return self.end - self.start;
    }
};

pub const ActiveEnd = enum {
    start,
    end,
};

pub const Selection = struct {
    range: Range = .{},
    active_end: ActiveEnd = .end,
};

pub const TextChange = struct {
    start: u32,
    old_end: u32,
    new_end: u32,
};

pub const ReadResult = struct {
    copied: u32,
    next: u32,
};

alloc: Allocator,
text: []u16 = &.{},
selection: Selection = .{},
composition: ?Range = null,

pub fn init(alloc: Allocator) TsfModel {
    return .{ .alloc = alloc };
}

pub fn deinit(self: *TsfModel) void {
    self.freeText();
    self.* = undefined;
}

pub fn slice(self: *const TsfModel) []const u16 {
    return self.text;
}

pub fn endACP(self: *const TsfModel) u32 {
    return @intCast(self.text.len);
}

pub fn getSelection(self: *const TsfModel) Selection {
    return self.selection;
}

pub fn compositionRange(self: *const TsfModel) ?Range {
    return self.composition;
}

pub fn compositionText(self: *const TsfModel) ?[]const u16 {
    const range_ = self.composition orelse return null;
    return self.text[range_.start..range_.end];
}

/// Replace the idle document with a copied selection/reconversion snapshot.
/// The complete snapshot is selected so a text service can replace it.
pub fn setSnapshot(self: *TsfModel, value: []const u16) Error!void {
    if (self.composition != null) return error.CompositionActive;
    try validateUtf16(value);
    const replacement = try self.alloc.dupe(u16, value);
    errdefer self.alloc.free(replacement);

    self.freeText();
    self.text = replacement;
    self.selection = .{ .range = .{
        .start = 0,
        .end = @intCast(value.len),
    } };
}

pub fn setSelection(
    self: *TsfModel,
    start: i32,
    end: i32,
    active_end: ActiveEnd,
) Error!void {
    self.selection = .{
        .range = try self.resolveRange(start, end),
        .active_end = active_end,
    };
}

/// Validate an insertion query without mutating the document.
pub fn queryInsert(
    self: *const TsfModel,
    start: i32,
    end: i32,
    inserted_length: u32,
) Error!Range {
    const range_ = try self.resolveRange(start, end);
    return .{
        .start = range_.start,
        .end = std.math.add(u32, range_.start, inserted_length) catch
            return error.InvalidRange,
    };
}

/// Copy as much plain UTF-16 text as fits and report the next ACP. An empty
/// output is a query-only call and leaves `next` at the requested start.
pub fn getText(
    self: *const TsfModel,
    start: i32,
    end: i32,
    output: []u16,
) Error!ReadResult {
    const range_ = try self.resolveRange(start, end);
    const available = range_.len();
    const count: u32 = @min(available, @as(u32, @intCast(output.len)));
    @memcpy(
        output[0..count],
        self.text[range_.start..][0..count],
    );
    return .{
        .copied = count,
        .next = range_.start + count,
    };
}

pub fn validateRange(self: *const TsfModel, start: i32, end: i32) Error!Range {
    return self.resolveRange(start, end);
}

/// Replace a UTF-16 ACP range transactionally. The selection collapses after
/// the inserted text, matching `InsertTextAtSelection` behavior.
pub fn replace(
    self: *TsfModel,
    start: i32,
    end: i32,
    replacement: []const u16,
) Error!TextChange {
    const range_ = try self.resolveRange(start, end);
    try validateUtf16(replacement);

    const old_length: u32 = @intCast(self.text.len);
    const removed = range_.len();
    const without_removed = old_length - removed;
    const new_length = std.math.add(
        u32,
        without_removed,
        @intCast(replacement.len),
    ) catch return error.OutOfMemory;
    const new_text = try self.alloc.alloc(u16, new_length);
    errdefer self.alloc.free(new_text);

    const new_end = range_.start + @as(u32, @intCast(replacement.len));
    @memcpy(new_text[0..range_.start], self.text[0..range_.start]);
    @memcpy(new_text[range_.start..new_end], replacement);
    @memcpy(new_text[new_end..], self.text[range_.end..]);

    const next_composition = if (self.composition) |composition|
        adjustRangeForEdit(composition, range_, new_end)
    else
        null;

    self.freeText();
    self.text = new_text;
    self.selection = .{ .range = .{ .start = new_end, .end = new_end } };
    self.composition = next_composition;

    return .{
        .start = range_.start,
        .old_end = range_.end,
        .new_end = new_end,
    };
}

pub fn startComposition(self: *TsfModel, start: i32, end: i32) Error!void {
    if (self.composition != null) return error.CompositionActive;
    self.composition = try self.resolveRange(start, end);
}

/// Update the active composition range. Text that left the range is a partial
/// commit and is returned as one owned UTF-16 sequence in document order.
pub fn updateComposition(self: *TsfModel, start: i32, end: i32) Error!?[]u16 {
    const previous = self.composition orelse return error.NoComposition;
    const next = try self.resolveRange(start, end);

    const prefix_end = @min(previous.end, next.start);
    const prefix_length = if (prefix_end > previous.start)
        prefix_end - previous.start
    else
        0;
    const suffix_start = @max(previous.start, next.end);
    const suffix_length = if (previous.end > suffix_start)
        previous.end - suffix_start
    else
        0;
    const committed_length = prefix_length + suffix_length;
    if (committed_length == 0) {
        self.composition = next;
        return null;
    }

    const committed = try self.alloc.alloc(u16, committed_length);
    errdefer self.alloc.free(committed);
    @memcpy(
        committed[0..prefix_length],
        self.text[previous.start..prefix_end],
    );
    @memcpy(
        committed[prefix_length..],
        self.text[suffix_start..previous.end],
    );
    self.composition = next;
    return committed;
}

/// Finish composition and return an owned copy of the committed UTF-16. The
/// transient document is cleared only after the copy succeeds.
pub fn finishComposition(self: *TsfModel) Error!?[]u16 {
    const range_ = self.composition orelse return error.NoComposition;
    if (range_.len() == 0) {
        self.clear();
        return null;
    }

    const committed = try self.alloc.dupe(u16, self.text[range_.start..range_.end]);
    self.clear();
    return committed;
}

/// Cancel any composition and discard the transient document.
pub fn cancelComposition(self: *TsfModel) bool {
    if (self.composition == null) return false;
    self.clear();
    return true;
}

pub fn clear(self: *TsfModel) void {
    self.freeText();
    self.selection = .{};
    self.composition = null;
}

fn resolveRange(self: *const TsfModel, start: i32, end: i32) Error!Range {
    if (start < 0) return error.InvalidRange;
    const resolved_end: i32 = if (end == acp_end)
        @intCast(self.text.len)
    else
        end;
    if (resolved_end < start) return error.InvalidRange;

    const start_: u32 = @intCast(start);
    const end_: u32 = @intCast(resolved_end);
    if (end_ > self.text.len) return error.InvalidRange;
    if (!isUtf16Boundary(self.text, start_) or
        !isUtf16Boundary(self.text, end_))
    {
        return error.InvalidUtf16Boundary;
    }
    return .{ .start = start_, .end = end_ };
}

fn freeText(self: *TsfModel) void {
    if (self.text.len > 0) self.alloc.free(self.text);
    self.text = &.{};
}

fn adjustRangeForEdit(composition: Range, edit: Range, new_end: u32) Range {
    const inserted = new_end - edit.start;
    const removed = edit.len();

    // Insertion at either edge of an active composition belongs to it. This
    // affinity is what a TSF composition typing at its current caret expects.
    if (removed == 0 and
        edit.start >= composition.start and
        edit.start <= composition.end)
    {
        return .{
            .start = composition.start,
            .end = composition.end + inserted,
        };
    }

    const start = mapPosition(composition.start, edit, new_end, .left);
    const end = mapPosition(composition.end, edit, new_end, .right);
    return .{ .start = @min(start, end), .end = @max(start, end) };
}

const Affinity = enum { left, right };

fn mapPosition(position: u32, edit: Range, new_end: u32, affinity: Affinity) u32 {
    if (position < edit.start or
        (position == edit.start and affinity == .left)) return position;
    if (position > edit.end or
        (position == edit.end and affinity == .right))
    {
        return new_end + (position - edit.end);
    }
    return switch (affinity) {
        .left => edit.start,
        .right => new_end,
    };
}

fn validateUtf16(value: []const u16) Error!void {
    var index: usize = 0;
    while (index < value.len) : (index += 1) {
        const unit = value[index];
        if (isHighSurrogate(unit)) {
            if (index + 1 >= value.len or !isLowSurrogate(value[index + 1]))
                return error.InvalidUtf16;
            index += 1;
        } else if (isLowSurrogate(unit)) {
            return error.InvalidUtf16;
        }
    }
}

fn isUtf16Boundary(value: []const u16, index: u32) bool {
    if (index == 0 or index == value.len) return true;
    return !(isHighSurrogate(value[index - 1]) and isLowSurrogate(value[index]));
}

fn isHighSurrogate(unit: u16) bool {
    return unit >= 0xD800 and unit <= 0xDBFF;
}

fn isLowSurrogate(unit: u16) bool {
    return unit >= 0xDC00 and unit <= 0xDFFF;
}

test "TSF model selection snapshot and ACP text reads" {
    const testing = std.testing;
    var model = TsfModel.init(testing.allocator);
    defer model.deinit();

    try model.setSnapshot(&.{ 'a', 'b', 'c' });
    try testing.expectEqualSlices(u16, &.{ 'a', 'b', 'c' }, model.slice());
    try testing.expectEqual(Range{ .start = 0, .end = 3 }, model.getSelection().range);

    var short: [2]u16 = undefined;
    try testing.expectEqual(
        ReadResult{ .copied = 2, .next = 2 },
        try model.getText(0, acp_end, &short),
    );
    try testing.expectEqualSlices(u16, &.{ 'a', 'b' }, &short);
    try testing.expectEqual(
        ReadResult{ .copied = 0, .next = 1 },
        try model.getText(1, acp_end, &.{}),
    );
}

test "TSF model replaces transactionally and collapses selection" {
    const testing = std.testing;
    var model = TsfModel.init(testing.allocator);
    defer model.deinit();

    try model.setSnapshot(&.{ 'a', 'b', 'c' });
    try testing.expectEqual(
        TextChange{ .start = 1, .old_end = 2, .new_end = 3 },
        try model.replace(1, 2, &.{ 'X', 'Y' }),
    );
    try testing.expectEqualSlices(u16, &.{ 'a', 'X', 'Y', 'c' }, model.slice());
    try testing.expectEqual(Range{ .start = 3, .end = 3 }, model.getSelection().range);

    _ = try model.replace(1, 3, &.{});
    try testing.expectEqualSlices(u16, &.{ 'a', 'c' }, model.slice());
}

test "TSF model enforces UTF-16 ACP boundaries" {
    const testing = std.testing;
    var model = TsfModel.init(testing.allocator);
    defer model.deinit();

    const value = [_]u16{ 'A', 0xD83D, 0xDE00, 'e', 0x0301 };
    try model.setSnapshot(&value);
    try testing.expectError(error.InvalidUtf16Boundary, model.setSelection(2, 3, .end));
    try testing.expectError(error.InvalidUtf16Boundary, model.replace(1, 2, &.{}));
    try testing.expectError(error.InvalidUtf16, model.replace(0, 1, &.{0xD800}));
    try testing.expectError(error.InvalidRange, model.getText(4, 3, &.{}));

    _ = try model.replace(1, 3, &.{ 0xD83D, 0xDE03 });
    try testing.expectEqualSlices(u16, &.{ 'A', 0xD83D, 0xDE03, 'e', 0x0301 }, model.slice());
}

test "TSF model tracks composition edits and returns one commit" {
    const testing = std.testing;
    var model = TsfModel.init(testing.allocator);
    defer model.deinit();

    try model.setSnapshot(&.{});
    try model.startComposition(0, 0);
    _ = try model.replace(0, 0, &.{ 0xD55C, 0xAE00 });
    try testing.expectEqual(Range{ .start = 0, .end = 2 }, model.compositionRange().?);
    try testing.expectEqualSlices(u16, &.{ 0xD55C, 0xAE00 }, model.compositionText().?);

    const committed = (try model.finishComposition()).?;
    defer testing.allocator.free(committed);
    try testing.expectEqualSlices(u16, &.{ 0xD55C, 0xAE00 }, committed);
    try testing.expectEqual(@as(u32, 0), model.endACP());
    try testing.expect(model.compositionRange() == null);
    try testing.expectError(error.NoComposition, model.finishComposition());
}

test "TSF model returns text leaving a shrinking composition" {
    const testing = std.testing;
    var model = TsfModel.init(testing.allocator);
    defer model.deinit();

    try model.setSnapshot(&.{ 'a', 'b', 'c', 'd' });
    try model.startComposition(0, 4);
    const prefix = (try model.updateComposition(2, 4)).?;
    defer testing.allocator.free(prefix);
    try testing.expectEqualSlices(u16, &.{ 'a', 'b' }, prefix);
    try testing.expectEqualSlices(u16, &.{ 'c', 'd' }, model.compositionText().?);

    const suffix = (try model.updateComposition(2, 3)).?;
    defer testing.allocator.free(suffix);
    try testing.expectEqualSlices(u16, &.{'d'}, suffix);
    try testing.expectEqualSlices(u16, &.{'c'}, model.compositionText().?);
}

test "TSF model cancellation clears transient state" {
    const testing = std.testing;
    var model = TsfModel.init(testing.allocator);
    defer model.deinit();

    try model.setSnapshot(&.{'x'});
    try model.startComposition(0, 1);
    try testing.expect(model.cancelComposition());
    try testing.expect(!model.cancelComposition());
    try testing.expectEqual(@as(u32, 0), model.endACP());
    try testing.expectEqual(Selection{}, model.getSelection());
}

test "TSF model query insert validates without mutation" {
    const testing = std.testing;
    var model = TsfModel.init(testing.allocator);
    defer model.deinit();

    try model.setSnapshot(&.{ 'a', 'b' });
    try testing.expectEqual(
        Range{ .start = 1, .end = 4 },
        try model.queryInsert(1, acp_end, 3),
    );
    try testing.expectEqualSlices(u16, &.{ 'a', 'b' }, model.slice());
}

test "TSF model replacement is unchanged after allocation failure" {
    const testing = std.testing;
    var storage: [8]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var model = TsfModel.init(fixed.allocator());
    defer model.deinit();

    try model.setSnapshot(&.{ 'a', 'b' });
    try testing.expectError(
        error.OutOfMemory,
        model.replace(0, 2, &.{ 'a', 'b', 'c', 'd' }),
    );
    try testing.expectEqualSlices(u16, &.{ 'a', 'b' }, model.slice());
    try testing.expectEqual(Range{ .start = 0, .end = 2 }, model.getSelection().range);
}
