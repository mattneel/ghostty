//! Pure UI Automation text-range semantics over an immutable terminal snapshot.
//!
//! This module mirrors the state transitions required by `ITextRangeProvider`
//! without depending on COM. Range endpoints are UTF-16 code-unit offsets but
//! every operation keeps them on terminal grapheme or CRLF span boundaries.

const UiaTextRangeModel = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Snapshot = @import("UiaTextSnapshot.zig");

pub const Error = Allocator.Error || error{
    DifferentSnapshot,
    InvalidArgument,
    InvalidRange,
};

pub const Unit = enum(i32) {
    character = 0,
    format = 1,
    word = 2,
    line = 3,
    paragraph = 4,
    page = 5,
    document = 6,
};

pub const Endpoint = enum(i32) {
    start = 0,
    end = 1,
};

pub const Rect = struct {
    left: f64,
    top: f64,
    width: f64,
    height: f64,
};

snapshot: *const Snapshot,
range: Snapshot.Range,
rectangle: bool = false,

pub fn init(
    snapshot: *const Snapshot,
    range: Snapshot.Range,
    rectangle: bool,
) Error!UiaTextRangeModel {
    if (range.start > range.end or range.end > snapshot.text.len)
        return error.InvalidRange;
    const normalized = if (range.start == range.end) normalized: {
        const boundary = snapBackward(snapshot, range.start);
        break :normalized Snapshot.Range{ .start = boundary, .end = boundary };
    } else Snapshot.Range{
        .start = snapBackward(snapshot, range.start),
        .end = snapForward(snapshot, range.end),
    };
    return .{
        .snapshot = snapshot,
        .range = normalized,
        .rectangle = rectangle,
    };
}

pub fn document(snapshot: *const Snapshot) UiaTextRangeModel {
    return .{
        .snapshot = snapshot,
        .range = snapshot.documentRange(),
    };
}

pub fn clone(self: UiaTextRangeModel) UiaTextRangeModel {
    return self;
}

pub fn compare(self: UiaTextRangeModel, other: UiaTextRangeModel) Error!bool {
    try self.requireSameSnapshot(other);
    return self.range.start == other.range.start and
        self.range.end == other.range.end;
}

pub fn compareEndpoints(
    self: UiaTextRangeModel,
    endpoint_: Endpoint,
    other: UiaTextRangeModel,
    other_endpoint: Endpoint,
) Error!i32 {
    try self.requireSameSnapshot(other);
    return switch (std.math.order(
        self.endpoint(endpoint_),
        other.endpoint(other_endpoint),
    )) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

pub fn expandToEnclosingUnit(self: *UiaTextRangeModel, requested: Unit) void {
    const unit = canonicalUnit(requested);
    const index = self.unitIndexAt(unit, self.range.start);
    self.range = self.unitAt(unit, index);
    self.rectangle = false;
}

/// Move the complete range according to the UIA contract. A nondegenerate
/// range is normalized to one requested unit at its start, moved by the number
/// of unit starts available, and expanded to the target unit. A degenerate
/// range remains degenerate and moves between unit boundaries.
pub fn move(self: *UiaTextRangeModel, requested: Unit, count: i32) i32 {
    if (count == 0) return 0;
    const unit = canonicalUnit(requested);
    if (self.range.start == self.range.end) {
        const result = self.moveOffset(self.range.start, unit, count);
        self.range = .{ .start = result.offset, .end = result.offset };
        self.rectangle = false;
        return result.moved;
    }

    const current = self.unitIndexAt(unit, self.range.start);
    const total = self.unitCount(unit);
    const target = addClampedIndex(current, count, total - 1);
    const moved = signedDifference(target, current);
    self.range = self.unitAt(unit, target);
    self.rectangle = false;
    return moved;
}

pub fn moveEndpointByUnit(
    self: *UiaTextRangeModel,
    endpoint_: Endpoint,
    requested: Unit,
    count: i32,
) i32 {
    if (count == 0) return 0;
    const current = self.endpoint(endpoint_);
    const result = self.moveOffset(current, canonicalUnit(requested), count);
    self.setEndpoint(endpoint_, result.offset);
    self.rectangle = false;
    return result.moved;
}

pub fn moveEndpointByRange(
    self: *UiaTextRangeModel,
    endpoint_: Endpoint,
    other: UiaTextRangeModel,
    other_endpoint: Endpoint,
) Error!void {
    try self.requireSameSnapshot(other);
    self.setEndpoint(endpoint_, other.endpoint(other_endpoint));
    self.rectangle = false;
}

/// Return the UTF-16 slice allowed by UIA `GetText`. A nonnegative maximum is
/// a code-unit capacity, but truncation backs up to the prior complete terminal
/// grapheme/CRLF span rather than returning half a surrogate or cluster.
pub fn text(self: UiaTextRangeModel, max_length: i32) Error![]const u16 {
    if (max_length < -1) return error.InvalidArgument;
    const full = self.snapshot.text[self.range.start..self.range.end];
    if (max_length == -1 or max_length >= full.len) return full;
    const requested_end = self.range.start + @as(u32, @intCast(max_length));
    const safe_end = snapBackward(self.snapshot, requested_end);
    return self.snapshot.text[self.range.start..safe_end];
}

pub fn findText(
    self: UiaTextRangeModel,
    needle: []const u16,
    backward: bool,
) Error!?UiaTextRangeModel {
    if (needle.len == 0) return error.InvalidArgument;
    const haystack = self.snapshot.text[self.range.start..self.range.end];
    const relative = if (backward)
        std.mem.lastIndexOf(u16, haystack, needle)
    else
        std.mem.indexOf(u16, haystack, needle);
    const start_relative = relative orelse return null;
    return try .init(self.snapshot, .{
        .start = self.range.start + @as(u32, @intCast(start_relative)),
        .end = self.range.start + @as(u32, @intCast(start_relative + needle.len)),
    }, false);
}

/// Allocate visible, clipped, physical-screen-pixel rectangles. Adjacent spans
/// on one physical row are coalesced into a single rectangle.
pub fn boundingRectangles(
    self: UiaTextRangeModel,
    alloc: Allocator,
) Error![]Rect {
    return self.boundingRectanglesWithGeometry(alloc, self.snapshot.geometry);
}

/// Allocate rectangles using current native geometry. Text ranges retain an
/// immutable document snapshot, but their screen coordinates must follow a
/// moved, resized, hidden, or restored HWND.
pub fn boundingRectanglesWithGeometry(
    self: UiaTextRangeModel,
    alloc: Allocator,
    geometry: Snapshot.Geometry,
) Error![]Rect {
    var result: std.ArrayList(Rect) = .empty;
    defer result.deinit(alloc);
    if (self.range.start == self.range.end or !geometry.visible)
        return result.toOwnedSlice(alloc);
    const visible = self.snapshot.visible_rows orelse
        return result.toOwnedSlice(alloc);
    if (geometry.cell_width <= 0 or geometry.cell_height <= 0) {
        return result.toOwnedSlice(alloc);
    }

    for (visible.first..visible.last + 1) |row_index| {
        const row = self.snapshot.rows[row_index];
        const row_spans = self.snapshot.spans[row.first_span..][0..row.span_count];
        var first_column: ?u32 = null;
        var last_column: u32 = 0;
        for (row_spans) |span| {
            if (span.range.end <= self.range.start or
                span.range.start >= self.range.end)
            {
                continue;
            }
            if (span.kind == .newline) continue;
            first_column = @min(first_column orelse span.column, span.column);
            last_column = @max(last_column, span.column + span.width);
        }
        const first = first_column orelse continue;

        const row_offset: f64 = @floatFromInt(row_index - visible.first);
        const left_unclipped = @as(f64, @floatFromInt(geometry.screen_x)) +
            geometry.padding_x + @as(f64, @floatFromInt(first)) * geometry.cell_width;
        const right_unclipped = @as(f64, @floatFromInt(geometry.screen_x)) +
            geometry.padding_x + @as(f64, @floatFromInt(last_column)) * geometry.cell_width;
        const top_unclipped = @as(f64, @floatFromInt(geometry.screen_y)) +
            geometry.padding_y + row_offset * geometry.cell_height;
        const bottom_unclipped = top_unclipped + geometry.cell_height;
        const client_left: f64 = @floatFromInt(geometry.screen_x);
        const client_top: f64 = @floatFromInt(geometry.screen_y);
        const client_right = client_left + @as(f64, @floatFromInt(geometry.client_width));
        const client_bottom = client_top + @as(f64, @floatFromInt(geometry.client_height));
        const left = @max(left_unclipped, client_left);
        const right = @min(right_unclipped, client_right);
        const top = @max(top_unclipped, client_top);
        const bottom = @min(bottom_unclipped, client_bottom);
        if (right <= left or bottom <= top) continue;
        try result.append(alloc, .{
            .left = left,
            .top = top,
            .width = right - left,
            .height = bottom - top,
        });
    }

    return result.toOwnedSlice(alloc);
}

fn requireSameSnapshot(
    self: UiaTextRangeModel,
    other: UiaTextRangeModel,
) Error!void {
    if (self.snapshot != other.snapshot or
        self.snapshot.generation != other.snapshot.generation)
    {
        return error.DifferentSnapshot;
    }
}

fn endpoint(self: UiaTextRangeModel, endpoint_: Endpoint) u32 {
    return switch (endpoint_) {
        .start => self.range.start,
        .end => self.range.end,
    };
}

fn setEndpoint(self: *UiaTextRangeModel, endpoint_: Endpoint, value: u32) void {
    switch (endpoint_) {
        .start => {
            self.range.start = value;
            if (self.range.start > self.range.end) self.range.end = self.range.start;
        },
        .end => {
            self.range.end = value;
            if (self.range.end < self.range.start) self.range.start = self.range.end;
        },
    }
}

const CanonicalUnit = enum {
    character,
    word,
    line,
    page,
    document,
};

fn canonicalUnit(unit: Unit) CanonicalUnit {
    return switch (unit) {
        .character => .character,
        .format, .word => .word,
        .line => .line,
        .paragraph, .page => .page,
        .document => .document,
    };
}

fn unitCount(self: UiaTextRangeModel, unit: CanonicalUnit) usize {
    const actual: usize = switch (unit) {
        .character => self.snapshot.spans.len,
        .word => self.wordCount(),
        .line => self.visualLineCount(),
        .page => self.pageCount(),
        .document => 1,
    };
    return @max(actual, 1);
}

fn unitAt(
    self: UiaTextRangeModel,
    unit: CanonicalUnit,
    index: usize,
) Snapshot.Range {
    return switch (unit) {
        .character => if (self.snapshot.spans.len == 0)
            .{}
        else
            self.snapshot.spans[index].range,
        .word => self.wordAt(index),
        .line => self.visualLineAt(index),
        .page => self.pageAt(index),
        .document => self.snapshot.documentRange(),
    };
}

fn unitIndexAt(
    self: UiaTextRangeModel,
    unit: CanonicalUnit,
    offset: u32,
) usize {
    const count = self.unitCount(unit);
    for (0..count) |index| {
        const range = self.unitAt(unit, index);
        if (range.start == range.end and offset == range.start) return index;
        if (offset >= range.start and offset < range.end) return index;
        if (offset == range.start) return index;
    }
    return count - 1;
}

const MoveResult = struct {
    offset: u32,
    moved: i32,
};

fn moveOffset(
    self: UiaTextRangeModel,
    initial: u32,
    unit: CanonicalUnit,
    count: i32,
) MoveResult {
    var offset = initial;
    var moved: i32 = 0;
    if (count > 0) {
        const requested: u32 = @intCast(count);
        while (moved < requested) {
            const next = self.nextBoundary(offset, unit);
            if (next == offset) break;
            offset = next;
            moved += 1;
        }
    } else {
        const requested: u32 = @intCast(-@as(i64, count));
        while (-@as(i64, moved) < requested) {
            const previous = self.previousBoundary(offset, unit);
            if (previous == offset) break;
            offset = previous;
            moved -= 1;
        }
    }
    return .{ .offset = offset, .moved = moved };
}

fn nextBoundary(
    self: UiaTextRangeModel,
    offset: u32,
    unit: CanonicalUnit,
) u32 {
    const count = self.unitCount(unit);
    for (0..count) |index| {
        const range = self.unitAt(unit, index);
        if (range.end > offset) return range.end;
    }
    return @intCast(self.snapshot.text.len);
}

fn previousBoundary(
    self: UiaTextRangeModel,
    offset: u32,
    unit: CanonicalUnit,
) u32 {
    var previous: u32 = 0;
    const count = self.unitCount(unit);
    for (0..count) |index| {
        const range = self.unitAt(unit, index);
        if (range.start >= offset) break;
        previous = range.start;
        if (offset <= range.end) break;
    }
    return previous;
}

fn wordCount(self: UiaTextRangeModel) usize {
    if (self.snapshot.spans.len == 0) return 0;
    var count: usize = 0;
    var index: usize = 0;
    while (index < self.snapshot.spans.len) : (count += 1) {
        const first = self.snapshot.spans[index];
        index += 1;
        if (first.kind == .newline) continue;
        while (index < self.snapshot.spans.len) : (index += 1) {
            const next = self.snapshot.spans[index];
            if (next.kind == .newline or
                next.word_boundary != first.word_boundary) break;
        }
    }
    return count;
}

fn wordAt(self: UiaTextRangeModel, requested: usize) Snapshot.Range {
    if (self.snapshot.spans.len == 0) return .{};
    var word_index: usize = 0;
    var index: usize = 0;
    while (index < self.snapshot.spans.len) : (word_index += 1) {
        const first = self.snapshot.spans[index];
        const start = first.range.start;
        var end = first.range.end;
        index += 1;
        if (first.kind != .newline) {
            while (index < self.snapshot.spans.len) : (index += 1) {
                const next = self.snapshot.spans[index];
                if (next.kind == .newline or
                    next.word_boundary != first.word_boundary) break;
                end = next.range.end;
            }
        }
        if (word_index == requested) return .{ .start = start, .end = end };
    }
    unreachable;
}

fn visualLineCount(self: UiaTextRangeModel) usize {
    var count: usize = 0;
    for (self.snapshot.rows) |row| {
        if (row.end > row.start) count += 1;
    }
    return count;
}

fn visualLineAt(self: UiaTextRangeModel, requested: usize) Snapshot.Range {
    var line_index: usize = 0;
    for (self.snapshot.rows) |row| {
        if (row.end == row.start) continue;
        if (line_index == requested) return .{ .start = row.start, .end = row.end };
        line_index += 1;
    }
    return .{ .start = @intCast(self.snapshot.text.len), .end = @intCast(self.snapshot.text.len) };
}

fn pageRows(self: UiaTextRangeModel) usize {
    if (self.snapshot.visible_rows) |visible|
        return @max(@as(usize, visible.last - visible.first + 1), 1);
    return @max(self.visualLineCount(), 1);
}

fn pageCount(self: UiaTextRangeModel) usize {
    const lines = self.visualLineCount();
    if (lines == 0) return 0;
    return std.math.divCeil(usize, lines, self.pageRows()) catch unreachable;
}

fn pageAt(self: UiaTextRangeModel, requested: usize) Snapshot.Range {
    const line_count = self.visualLineCount();
    if (line_count == 0) return .{};
    const first = requested * self.pageRows();
    const last = @min(first + self.pageRows(), line_count) - 1;
    return .{
        .start = self.visualLineAt(first).start,
        .end = self.visualLineAt(last).end,
    };
}

fn snapBackward(snapshot: *const Snapshot, offset: u32) u32 {
    if (offset == 0 or offset >= snapshot.text.len) return @min(offset, @as(u32, @intCast(snapshot.text.len)));
    for (snapshot.spans) |span| {
        if (offset == span.range.start or offset == span.range.end) return offset;
        if (offset > span.range.start and offset < span.range.end)
            return span.range.start;
    }
    return offset;
}

fn snapForward(snapshot: *const Snapshot, offset: u32) u32 {
    if (offset == 0 or offset >= snapshot.text.len) return @min(offset, @as(u32, @intCast(snapshot.text.len)));
    for (snapshot.spans) |span| {
        if (offset == span.range.start or offset == span.range.end) return offset;
        if (offset > span.range.start and offset < span.range.end)
            return span.range.end;
    }
    return offset;
}

fn addClampedIndex(current: usize, count: i32, maximum: usize) usize {
    if (count >= 0) return @min(current +| @as(usize, @intCast(count)), maximum);
    return current -| @as(usize, @intCast(-@as(i64, count)));
}

fn signedDifference(target: usize, current: usize) i32 {
    if (target >= current) return @intCast(target - current);
    return @intCast(-@as(i64, @intCast(current - target)));
}

fn testSnapshot(alloc: Allocator) !Snapshot {
    return .init(alloc, .{
        .generation = 42,
        .utf8 = "one 🙂 two!three",
        .rows = &.{
            .{ .columns = 6, .wrap = true },
            .{ .columns = 8 },
            .{ .columns = 8 },
        },
        .cells = &.{
            .{ .text_start = 0, .text_len = 1, .row = 0, .column = 0 },
            .{ .text_start = 1, .text_len = 1, .row = 0, .column = 1 },
            .{ .text_start = 2, .text_len = 1, .row = 0, .column = 2 },
            .{ .text_start = 3, .text_len = 1, .row = 0, .column = 3, .word_boundary = true },
            .{ .text_start = 4, .text_len = 4, .row = 0, .column = 4, .width = 2 },
            .{ .text_start = 8, .text_len = 1, .row = 1, .column = 0, .word_boundary = true },
            .{ .text_start = 9, .text_len = 1, .row = 1, .column = 1 },
            .{ .text_start = 10, .text_len = 1, .row = 1, .column = 2 },
            .{ .text_start = 11, .text_len = 1, .row = 1, .column = 3 },
            .{ .text_start = 12, .text_len = 1, .row = 1, .column = 4, .word_boundary = true },
            .{ .text_start = 13, .text_len = 1, .row = 2, .column = 0 },
            .{ .text_start = 14, .text_len = 1, .row = 2, .column = 1 },
            .{ .text_start = 15, .text_len = 1, .row = 2, .column = 2 },
            .{ .text_start = 16, .text_len = 1, .row = 2, .column = 3 },
            .{ .text_start = 17, .text_len = 1, .row = 2, .column = 4 },
        },
        .viewport = .{ .first = 1, .last = 2 },
        .geometry = .{
            .screen_x = 100,
            .screen_y = 200,
            .client_width = 80,
            .client_height = 40,
            .padding_x = 4,
            .padding_y = 2,
            .cell_width = 8,
            .cell_height = 16,
            .visible = true,
        },
    });
}

test "UIA range character movement preserves terminal grapheme and CRLF spans" {
    const testing = std.testing;
    var snapshot = try testSnapshot(testing.allocator);
    defer snapshot.deinit();

    var range = try UiaTextRangeModel.init(&snapshot, .{ .start = 4, .end = 5 }, false);
    try testing.expectEqual(Snapshot.Range{ .start = 4, .end = 6 }, range.range);
    range.expandToEnclosingUnit(.character);
    try testing.expectEqual(Snapshot.Range{ .start = 4, .end = 6 }, range.range);
    try testing.expectEqual(@as(i32, 1), range.move(.character, 1));
    try testing.expectEqual(Snapshot.Range{ .start = 6, .end = 7 }, range.range);
    try testing.expectEqualSlices(u16, &.{' '}, try range.text(-1));
    range = try .init(&snapshot, .{ .start = 11, .end = 12 }, false);
    range.expandToEnclosingUnit(.character);
    try testing.expectEqual(Snapshot.Range{ .start = 11, .end = 13 }, range.range);
    try testing.expectEqualSlices(u16, &.{ '\r', '\n' }, try range.text(-1));

    const emoji_caret = try UiaTextRangeModel.init(&snapshot, .{ .start = 5, .end = 5 }, false);
    try testing.expectEqual(Snapshot.Range{ .start = 4, .end = 4 }, emoji_caret.range);
    const newline_caret = try UiaTextRangeModel.init(&snapshot, .{ .start = 12, .end = 12 }, false);
    try testing.expectEqual(Snapshot.Range{ .start = 11, .end = 11 }, newline_caret.range);
}

test "UIA range unsupported units promote and endpoint crossing collapses" {
    const testing = std.testing;
    var snapshot = try testSnapshot(testing.allocator);
    defer snapshot.deinit();

    var range = try UiaTextRangeModel.init(&snapshot, .{ .start = 0, .end = 3 }, false);
    range.expandToEnclosingUnit(.format);
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("one"), try range.text(-1));
    try testing.expectEqual(@as(i32, 1), range.moveEndpointByUnit(.start, .word, 1));
    try testing.expectEqual(range.range.start, range.range.end);
    try testing.expectEqual(@as(i32, -1), range.moveEndpointByUnit(.end, .word, -1));
    try testing.expectEqual(range.range.start, range.range.end);
}

test "UIA range line units use physical soft-wrap boundaries and page units use viewport rows" {
    const testing = std.testing;
    var snapshot = try testSnapshot(testing.allocator);
    defer snapshot.deinit();

    var range = try UiaTextRangeModel.init(&snapshot, .{ .start = 1, .end = 1 }, false);
    range.expandToEnclosingUnit(.line);
    try testing.expectEqual(Snapshot.Range{ .start = 0, .end = 6 }, range.range);
    try testing.expectEqual(@as(i32, 1), range.move(.line, 1));
    try testing.expectEqual(Snapshot.Range{ .start = 6, .end = 13 }, range.range);
    range.expandToEnclosingUnit(.paragraph);
    try testing.expectEqual(Snapshot.Range{ .start = 0, .end = 13 }, range.range);
}

test "UIA range text truncation never splits emoji or CRLF" {
    const testing = std.testing;
    var snapshot = try testSnapshot(testing.allocator);
    defer snapshot.deinit();

    var emoji = try UiaTextRangeModel.init(&snapshot, .{ .start = 4, .end = 8 }, false);
    try testing.expectEqual(@as(usize, 0), (try emoji.text(1)).len);
    try testing.expectEqual(@as(usize, 2), (try emoji.text(2)).len);
    emoji.range = .{ .start = 11, .end = 13 };
    try testing.expectEqual(@as(usize, 0), (try emoji.text(1)).len);
    try testing.expectEqual(@as(usize, 2), (try emoji.text(2)).len);
}

test "UIA range find and cross-snapshot comparisons" {
    const testing = std.testing;
    var snapshot = try testSnapshot(testing.allocator);
    defer snapshot.deinit();
    var other_snapshot = try testSnapshot(testing.allocator);
    defer other_snapshot.deinit();

    const document_range = UiaTextRangeModel.document(&snapshot);
    const needle = std.unicode.utf8ToUtf16LeStringLiteral("three");
    const found = (try document_range.findText(needle, true)).?;
    try testing.expectEqualSlices(u16, needle, try found.text(-1));
    try testing.expectError(
        error.DifferentSnapshot,
        document_range.compare(UiaTextRangeModel.document(&other_snapshot)),
    );
}

test "UIA range rectangles are visible clipped physical row segments" {
    const testing = std.testing;
    var snapshot = try testSnapshot(testing.allocator);
    defer snapshot.deinit();

    const range = UiaTextRangeModel.document(&snapshot);
    const rectangles = try range.boundingRectangles(testing.allocator);
    defer testing.allocator.free(rectangles);
    try testing.expectEqual(@as(usize, 2), rectangles.len);
    try testing.expectEqual(Rect{ .left = 104, .top = 202, .width = 40, .height = 16 }, rectangles[0]);
    try testing.expectEqual(Rect{ .left = 104, .top = 218, .width = 40, .height = 16 }, rectangles[1]);
}

test "UIA range rectangles omit CRLF-only rows" {
    const testing = std.testing;
    var snapshot = try Snapshot.init(testing.allocator, .{
        .generation = 43,
        .utf8 = "ab",
        .rows = &.{
            .{ .columns = 4 },
            .{ .columns = 4 },
            .{ .columns = 4 },
        },
        .cells = &.{
            .{ .text_start = 0, .text_len = 1, .row = 0, .column = 0 },
            .{ .text_start = 1, .text_len = 1, .row = 2, .column = 0 },
        },
        .viewport = .{ .first = 0, .last = 2 },
        .geometry = .{
            .screen_x = 10,
            .screen_y = 20,
            .client_width = 40,
            .client_height = 30,
            .cell_width = 10,
            .cell_height = 10,
            .visible = true,
        },
    });
    defer snapshot.deinit();

    const range = UiaTextRangeModel.document(&snapshot);
    const rectangles = try range.boundingRectangles(testing.allocator);
    defer testing.allocator.free(rectangles);
    try testing.expectEqual(@as(usize, 2), rectangles.len);
    try testing.expectEqual(Rect{ .left = 10, .top = 20, .width = 10, .height = 10 }, rectangles[0]);
    try testing.expectEqual(Rect{ .left = 10, .top = 40, .width = 10, .height = 10 }, rectangles[1]);
}

test "UIA range degenerate movement clamps and range endpoints require one snapshot" {
    const testing = std.testing;
    var snapshot = try testSnapshot(testing.allocator);
    defer snapshot.deinit();

    var caret = try UiaTextRangeModel.init(&snapshot, .{}, false);
    try testing.expectEqual(@as(i32, 3), caret.move(.character, 3));
    try testing.expectEqual(Snapshot.Range{ .start = 3, .end = 3 }, caret.range);
    try testing.expectEqual(@as(i32, -3), caret.move(.character, -100));
    try testing.expectEqual(Snapshot.Range{}, caret.range);

    var target = try UiaTextRangeModel.init(&snapshot, .{ .start = 7, .end = 10 }, false);
    try caret.moveEndpointByRange(.end, target, .end);
    try testing.expectEqual(Snapshot.Range{ .start = 0, .end = 10 }, caret.range);
    try target.moveEndpointByRange(.start, caret, .end);
    try testing.expectEqual(Snapshot.Range{ .start = 10, .end = 10 }, target.range);
    try testing.expectEqual(@as(i32, -1), caret.compareEndpoints(.start, target, .start));
}

test "UIA range empty document operations remain degenerate" {
    const testing = std.testing;
    var snapshot = try Snapshot.init(testing.allocator, .{
        .generation = 1,
        .utf8 = "",
        .rows = &.{.{ .columns = 4 }},
        .cells = &.{},
    });
    defer snapshot.deinit();
    var range = UiaTextRangeModel.document(&snapshot);
    range.expandToEnclosingUnit(.character);
    try testing.expectEqual(Snapshot.Range{}, range.range);
    try testing.expectEqual(@as(i32, 0), range.move(.document, 1));
    try testing.expectEqual(@as(usize, 0), (try range.text(-1)).len);
    try testing.expectError(error.InvalidArgument, range.text(-2));
}
