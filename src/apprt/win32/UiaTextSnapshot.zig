//! Pure owned terminal-document snapshot for Windows UI Automation Text.
//!
//! UIA indexes text in UTF-16 code units while Ghostty stores terminal
//! graphemes as UTF-8 associated with physical cells. This model converts a
//! copied, pointer-free terminal capture into one immutable document. It has no
//! Win32 or terminal-page dependencies so Unicode, wrapping, range, and
//! allocation behavior can be tested without an HWND or renderer thread.

const UiaTextSnapshot = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const CoreText = @import("../../AccessibilityTextTypes.zig");

pub const Error = Allocator.Error || error{
    DocumentTooLarge,
    InvalidCapture,
    InvalidUtf8,
};

pub const Range = struct {
    start: u32 = 0,
    end: u32 = 0,

    pub fn len(self: Range) u32 {
        return self.end - self.start;
    }
};

pub const Point = CoreText.Point;
pub const ActiveEnd = CoreText.ActiveEnd;
pub const Affinity = CoreText.Affinity;
pub const SourceCaret = CoreText.Caret;
pub const PointRange = CoreText.PointRange;

pub const Selection = struct {
    range: Range,
    active_end: ActiveEnd,
    rectangle: bool,
};

pub const Geometry = struct {
    screen_x: i32 = 0,
    screen_y: i32 = 0,
    client_width: u32 = 0,
    client_height: u32 = 0,
    padding_x: f64 = 0,
    padding_y: f64 = 0,
    cell_width: f64 = 0,
    cell_height: f64 = 0,
    visible: bool = false,
    focused: bool = false,
};

pub const SourceRow = CoreText.Row;
pub const SourceCell = CoreText.Cell;
pub const SourceSelection = CoreText.Selection;
pub const RowRange = CoreText.RowRange;

/// Pointer-free input copied while the terminal is synchronized. Rows and
/// cells must be in physical document order and cells within a row must not
/// overlap. UTF conversion and indexing happen after terminal locks are gone.
pub const Source = struct {
    generation: u64,
    utf8: []const u8,
    rows: []const SourceRow,
    cells: []const SourceCell,
    viewport: ?RowRange = null,
    selection: ?SourceSelection = null,
    caret: ?SourceCaret = null,
    geometry: Geometry = .{},
};

pub const SpanKind = enum {
    cell,
    newline,
};

/// A UTF-16 document span associated with a copied terminal cell or hard line
/// ending. Synthetic spaces have `authored == false`; terminal cells, including
/// explicit trailing U+0020 cells, have `authored == true`.
pub const Span = struct {
    range: Range,
    row: u32,
    column: u32,
    width: u16,
    kind: SpanKind,
    authored: bool,
    word_boundary: bool,
};

pub const Row = struct {
    start: u32,
    content_end: u32,
    end: u32,
    first_span: u32,
    span_count: u32,
    columns: u32,
    line: u32,
    wrap: bool,
};

pub const Line = struct {
    start: u32,
    content_end: u32,
    end: u32,
    first_row: u32,
    last_row: u32,
};

alloc: Allocator,
generation: u64,
text: []u16,
spans: []Span,
rows: []Row,
lines: []Line,
visible_range: ?Range,
visible_rows: ?RowRange,
selection: ?Selection,
caret: ?u32,
caret_row: ?u32,
document_end_row: u32,
geometry: Geometry,

/// Refcounted ownership used by COM providers and ranges. The terminal
/// snapshot itself remains immutable after publication.
pub const Shared = struct {
    ref_count: std.atomic.Value(usize) = .init(1),
    value: UiaTextSnapshot,

    pub fn create(alloc: Allocator, source: Source) Error!*Shared {
        const self = try alloc.create(Shared);
        errdefer alloc.destroy(self);
        self.* = .{ .value = try UiaTextSnapshot.init(alloc, source) };
        return self;
    }

    pub fn addRef(self: *Shared) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Shared) void {
        const previous = self.ref_count.fetchSub(1, .release);
        std.debug.assert(previous > 0);
        if (previous != 1) return;
        _ = self.ref_count.load(.acquire);
        const alloc = self.value.alloc;
        self.value.deinit();
        alloc.destroy(self);
    }
};

pub fn init(alloc: Allocator, source: Source) Error!UiaTextSnapshot {
    try validateSource(source);

    var text: std.ArrayList(u16) = .empty;
    defer text.deinit(alloc);
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(alloc);
    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(alloc);

    const rows = try alloc.alloc(Row, source.rows.len);
    errdefer alloc.free(rows);

    if (source.rows.len == 0) {
        const owned_text = try text.toOwnedSlice(alloc);
        errdefer alloc.free(owned_text);
        const owned_spans = try spans.toOwnedSlice(alloc);
        errdefer alloc.free(owned_spans);
        const owned_lines = try lines.toOwnedSlice(alloc);
        errdefer alloc.free(owned_lines);
        return .{
            .alloc = alloc,
            .generation = source.generation,
            .text = owned_text,
            .spans = owned_spans,
            .rows = rows,
            .lines = owned_lines,
            .visible_range = null,
            .visible_rows = null,
            .selection = null,
            .caret = null,
            .caret_row = null,
            .document_end_row = 0,
            .geometry = source.geometry,
        };
    }

    const last_content_row: ?usize = if (source.cells.len > 0)
        source.cells[source.cells.len - 1].row
    else
        null;
    const last_relevant_row: ?usize = relevant: {
        var result = last_content_row;
        if (source.caret) |caret| {
            result = @max(result orelse 0, @as(usize, caret.row));
        }
        if (source.selection) |selection| {
            result = @max(result orelse 0, @as(usize, selection.start.row));
            result = @max(result.?, @as(usize, selection.end.row));
        }
        break :relevant result;
    };

    var cell_index: usize = 0;
    var row_index: usize = 0;
    var last_line_index: u32 = 0;
    while (row_index < source.rows.len) {
        const first_row = row_index;
        var last_row = row_index;
        while (last_row + 1 < source.rows.len and source.rows[last_row].wrap) {
            last_row += 1;
        }

        const line_index = try index32(lines.items.len);
        const line_start = try offset32(text.items.len);
        var line_content_end = line_start;

        const represented = if (last_relevant_row) |last| first_row <= last else false;
        const line_last_content_row: ?usize = if (represented)
            if (last_content_row) |last| @min(last_row, last) else null
        else
            null;

        for (first_row..last_row + 1) |current_row| {
            const source_row = source.rows[current_row];
            const row_start = try offset32(text.items.len);
            const first_span = try index32(spans.items.len);
            var next_column: u32 = 0;

            while (cell_index < source.cells.len and
                source.cells[cell_index].row == current_row)
            {
                const cell = source.cells[cell_index];
                while (next_column < cell.column) : (next_column += 1) {
                    try appendSpace(
                        alloc,
                        &text,
                        &spans,
                        @intCast(current_row),
                        next_column,
                    );
                }

                try appendCell(alloc, &text, &spans, source.utf8, cell);
                next_column = cell.column + cell.width;
                cell_index += 1;
            }

            // Empty cells at the end of a soft-wrapped row are spatially part
            // of the logical line only when later authored content requires
            // them. Unwritten cells after the last authored grapheme vanish.
            if (line_last_content_row) |last| {
                if (current_row < last) {
                    while (next_column < source_row.columns) : (next_column += 1) {
                        try appendSpace(
                            alloc,
                            &text,
                            &spans,
                            @intCast(current_row),
                            next_column,
                        );
                    }
                }
            }

            const content_end = try offset32(text.items.len);
            rows[current_row] = .{
                .start = row_start,
                .content_end = content_end,
                .end = content_end,
                .first_span = first_span,
                .span_count = try index32(spans.items.len - first_span),
                .columns = source_row.columns,
                .line = line_index,
                .wrap = source_row.wrap,
            };
            line_content_end = content_end;
        }

        var line_end = line_content_end;
        if (last_relevant_row) |last| {
            if (last_row < last) {
                try appendNewline(
                    alloc,
                    &text,
                    &spans,
                    @intCast(last_row),
                    source.rows[last_row].columns,
                );
                line_end = try offset32(text.items.len);
                rows[last_row].end = line_end;
                rows[last_row].span_count = try index32(
                    spans.items.len - rows[last_row].first_span,
                );
            }
        }

        if (represented) {
            try lines.append(alloc, .{
                .start = line_start,
                .content_end = line_content_end,
                .end = line_end,
                .first_row = @intCast(first_row),
                .last_row = @intCast(last_row),
            });
            last_line_index = line_index;
        } else {
            // Trailing unwritten grid rows remain addressable for caret and
            // geometry mapping at the final document endpoint.
            for (first_row..last_row + 1) |current_row| {
                rows[current_row].line = last_line_index;
            }
        }

        row_index = last_row + 1;
    }

    // Even an empty terminal document has one logical line at ACP zero.
    if (lines.items.len == 0) {
        try lines.append(alloc, .{
            .start = 0,
            .content_end = 0,
            .end = 0,
            .first_row = 0,
            .last_row = @intCast(source.rows.len - 1),
        });
        for (rows) |*row| row.line = 0;
    }

    const visible_range: ?Range = if (source.viewport) |viewport| .{
        .start = rows[viewport.first].start,
        .end = rows[viewport.last].end,
    } else null;

    const selection: ?Selection = if (source.selection) |value| selection: {
        const reversed = pointOrder(value.start, value.end) == .gt;
        const first = if (reversed) value.end else value.start;
        const last = if (reversed) value.start else value.end;
        const start = pointOffset(rows, spans.items, first, .leading);
        const end = pointOffset(rows, spans.items, last, .trailing);
        break :selection .{
            .range = .{ .start = start, .end = end },
            .active_end = if (reversed) switch (value.active_end) {
                .start => .end,
                .end => .start,
            } else value.active_end,
            .rectangle = value.rectangle,
        };
    } else null;

    const caret: ?u32 = if (source.caret) |value|
        pointOffset(rows, spans.items, .{
            .row = value.row,
            .column = value.column,
        }, value.affinity)
    else
        null;

    const owned_text = try text.toOwnedSlice(alloc);
    errdefer alloc.free(owned_text);
    const owned_spans = try spans.toOwnedSlice(alloc);
    errdefer alloc.free(owned_spans);
    const owned_lines = try lines.toOwnedSlice(alloc);
    errdefer alloc.free(owned_lines);

    return .{
        .alloc = alloc,
        .generation = source.generation,
        .text = owned_text,
        .spans = owned_spans,
        .rows = rows,
        .lines = owned_lines,
        .visible_range = visible_range,
        .visible_rows = source.viewport,
        .selection = selection,
        .caret = caret,
        .caret_row = if (source.caret) |value| value.row else null,
        .document_end_row = @intCast(last_relevant_row orelse 0),
        .geometry = source.geometry,
    };
}

pub fn deinit(self: *UiaTextSnapshot) void {
    self.alloc.free(self.text);
    self.alloc.free(self.spans);
    self.alloc.free(self.rows);
    self.alloc.free(self.lines);
    self.* = undefined;
}

pub fn documentRange(self: *const UiaTextSnapshot) Range {
    return .{ .end = @intCast(self.text.len) };
}

pub fn offsetForPoint(
    self: *const UiaTextSnapshot,
    point: Point,
    affinity: Affinity,
) ?u32 {
    if (point.row >= self.rows.len or point.column >= self.rows[point.row].columns)
        return null;
    return pointOffset(self.rows, self.spans, point, affinity);
}

/// Map a normalized, nondegenerate UTF-16 range back to inclusive terminal
/// cells. A terminal selection cannot represent a line break independently of
/// a cell, so an intersecting CRLF span maps to the final addressable cell of
/// the physical row which owns that line break.
pub fn pointRange(self: *const UiaTextSnapshot, range: Range) ?PointRange {
    if (range.start >= range.end or range.end > self.text.len) return null;

    var start: ?Point = null;
    var end: ?Point = null;
    for (self.spans) |span| {
        if (!rangesIntersect(range, span.range)) continue;

        const leading, const trailing = self.spanPoints(span);
        if (start == null) start = leading;
        end = trailing;
    }

    return .{
        .start = start orelse return null,
        .end = end orelse return null,
    };
}

/// Return the physical rows touched by a UTF-16 range. Degenerate ranges map
/// to the row containing the insertion point. The document endpoint maps to
/// the final addressable row, including a trailing unwritten grid row.
pub fn rowRange(self: *const UiaTextSnapshot, range: Range) ?RowRange {
    if (range.start > range.end or range.end > self.text.len or self.rows.len == 0)
        return null;

    if (range.start == range.end) {
        if (range.start == self.text.len) {
            return .{
                .first = self.document_end_row,
                .last = self.document_end_row,
            };
        }

        for (self.spans) |span| {
            // At a shared boundary the insertion point belongs to the span on
            // its right. This naturally maps a soft-wrap or CRLF endpoint to
            // the following physical row.
            if (range.start < span.range.end) {
                return .{ .first = span.row, .last = span.row };
            }
        }
        return null;
    }

    var first: ?u32 = null;
    var last: ?u32 = null;
    for (self.spans) |span| {
        if (!rangesIntersect(range, span.range)) continue;
        if (first == null) first = span.row;
        last = span.row;
    }

    return .{
        .first = first orelse return null,
        .last = last orelse return null,
    };
}

fn spanPoints(self: *const UiaTextSnapshot, span: Span) struct { Point, Point } {
    return switch (span.kind) {
        .cell => .{
            .{ .row = span.row, .column = span.column },
            .{
                .row = span.row,
                .column = span.column + span.width - 1,
            },
        },
        .newline => newline: {
            const row = self.rows[span.row];
            const point: Point = .{
                .row = span.row,
                .column = row.columns - 1,
            };
            break :newline .{ point, point };
        },
    };
}

fn rangesIntersect(a: Range, b: Range) bool {
    return a.start < b.end and b.start < a.end;
}

fn pointOffset(
    rows: []const Row,
    spans: []const Span,
    point: Point,
    affinity: Affinity,
) u32 {
    const row = rows[point.row];
    const row_spans = spans[row.first_span..][0..row.span_count];
    for (row_spans) |span| {
        if (span.kind != .cell) continue;
        if (point.column < span.column) return span.range.start;
        if (point.column < span.column + span.width) return switch (affinity) {
            .leading => span.range.start,
            .trailing => span.range.end,
        };
    }

    return row.content_end;
}

fn appendSpace(
    alloc: Allocator,
    text: *std.ArrayList(u16),
    spans: *std.ArrayList(Span),
    row: u32,
    column: u32,
) Error!void {
    const start = try offset32(text.items.len);
    try text.append(alloc, ' ');
    try spans.append(alloc, .{
        .range = .{ .start = start, .end = start + 1 },
        .row = row,
        .column = column,
        .width = 1,
        .kind = .cell,
        .authored = false,
        .word_boundary = true,
    });
}

fn appendCell(
    alloc: Allocator,
    text: *std.ArrayList(u16),
    spans: *std.ArrayList(Span),
    utf8: []const u8,
    cell: SourceCell,
) Error!void {
    const start = try offset32(text.items.len);
    const view = std.unicode.Utf8View.init(cell.text(utf8)) catch
        return error.InvalidUtf8;
    var it = view.iterator();
    while (it.nextCodepoint()) |codepoint| {
        if (codepoint == '\r' or codepoint == '\n') return error.InvalidCapture;
        if (codepoint <= 0xFFFF) {
            try text.append(alloc, @intCast(codepoint));
        } else {
            const value = codepoint - 0x10000;
            try text.appendSlice(alloc, &.{
                @as(u16, @intCast(0xD800 + (value >> 10))),
                @as(u16, @intCast(0xDC00 + (value & 0x3FF))),
            });
        }
    }

    const end = try offset32(text.items.len);
    if (end == start) return error.InvalidCapture;
    try spans.append(alloc, .{
        .range = .{ .start = start, .end = end },
        .row = cell.row,
        .column = cell.column,
        .width = cell.width,
        .kind = .cell,
        .authored = true,
        .word_boundary = cell.word_boundary,
    });
}

fn appendNewline(
    alloc: Allocator,
    text: *std.ArrayList(u16),
    spans: *std.ArrayList(Span),
    row: u32,
    column: u32,
) Error!void {
    const start = try offset32(text.items.len);
    try text.appendSlice(alloc, &.{ '\r', '\n' });
    try spans.append(alloc, .{
        .range = .{ .start = start, .end = start + 2 },
        .row = row,
        .column = column,
        .width = 0,
        .kind = .newline,
        .authored = false,
        .word_boundary = true,
    });
}

fn validateSource(source: Source) Error!void {
    _ = try index32(source.rows.len);
    _ = try index32(source.cells.len);

    if (source.rows.len == 0) {
        if (source.cells.len != 0 or source.viewport != null or
            source.selection != null or source.caret != null)
        {
            return error.InvalidCapture;
        }
        return;
    }

    for (source.rows) |row| {
        if (row.columns == 0) return error.InvalidCapture;
    }

    if (source.viewport) |viewport| {
        if (viewport.first > viewport.last or viewport.last >= source.rows.len)
            return error.InvalidCapture;
    }
    if (source.selection) |selection| {
        try validatePoint(source.rows, selection.start);
        try validatePoint(source.rows, selection.end);
    }
    if (source.caret) |caret| try validatePoint(source.rows, .{
        .row = caret.row,
        .column = caret.column,
    });

    var previous: ?SourceCell = null;
    for (source.cells) |cell| {
        if (cell.row >= source.rows.len or cell.width == 0)
            return error.InvalidCapture;
        const source_row = source.rows[cell.row];
        if (cell.column >= source_row.columns or
            cell.width > source_row.columns - cell.column)
        {
            return error.InvalidCapture;
        }
        const text_end = std.math.add(u32, cell.text_start, cell.text_len) catch
            return error.InvalidCapture;
        if (cell.text_len == 0 or text_end > source.utf8.len)
            return error.InvalidCapture;

        if (previous) |prior| {
            if (cell.row < prior.row) return error.InvalidCapture;
            if (cell.row == prior.row and
                cell.column < prior.column + prior.width)
            {
                return error.InvalidCapture;
            }
        }
        previous = cell;
    }
}

fn validatePoint(rows: []const SourceRow, point: Point) Error!void {
    if (point.row >= rows.len or point.column >= rows[point.row].columns)
        return error.InvalidCapture;
}

fn pointOrder(a: Point, b: Point) std.math.Order {
    const row_order = std.math.order(a.row, b.row);
    if (row_order != .eq) return row_order;
    return std.math.order(a.column, b.column);
}

fn offset32(value: usize) Error!u32 {
    return std.math.cast(u32, value) orelse error.DocumentTooLarge;
}

fn index32(value: usize) Error!u32 {
    return std.math.cast(u32, value) orelse error.DocumentTooLarge;
}

test "UIA text snapshot preserves spatial blanks and authored trailing spaces" {
    const testing = std.testing;
    const cells = [_]SourceCell{
        .{ .text_start = 0, .text_len = 1, .row = 0, .column = 2 },
        .{ .text_start = 1, .text_len = 1, .row = 0, .column = 4 },
        .{ .text_start = 2, .text_len = 1, .row = 0, .column = 5 },
    };
    var snapshot = try UiaTextSnapshot.init(testing.allocator, .{
        .generation = 7,
        .utf8 = "a  ",
        .rows = &.{.{ .columns = 8 }},
        .cells = &cells,
        .viewport = .{ .first = 0, .last = 0 },
        .caret = .{ .row = 0, .column = 7 },
    });
    defer snapshot.deinit();

    try testing.expectEqualSlices(u16, &.{ ' ', ' ', 'a', ' ', ' ', ' ' }, snapshot.text);
    try testing.expect(!snapshot.spans[0].authored);
    try testing.expect(!snapshot.spans[1].authored);
    try testing.expect(snapshot.spans[2].authored);
    try testing.expect(!snapshot.spans[3].authored);
    try testing.expect(snapshot.spans[4].authored);
    try testing.expect(snapshot.spans[5].authored);
    try testing.expectEqual(@as(?u32, 6), snapshot.caret);
    try testing.expectEqual(Range{ .start = 0, .end = 6 }, snapshot.visible_range.?);
}

test "UIA text snapshot uses UTF-16 units for emoji and one cell span for combining text" {
    const testing = std.testing;
    const cells = [_]SourceCell{
        .{ .text_start = 0, .text_len = 4, .row = 0, .column = 0, .width = 2 },
        .{ .text_start = 4, .text_len = 3, .row = 0, .column = 2 },
        .{ .text_start = 7, .text_len = 6, .row = 0, .column = 3, .width = 2 },
    };
    var snapshot = try UiaTextSnapshot.init(testing.allocator, .{
        .generation = 1,
        .utf8 = "🙂e\xCC\x81❤️",
        .rows = &.{.{ .columns = 6 }},
        .cells = &cells,
        .selection = .{
            .start = .{ .row = 0, .column = 0 },
            .end = .{ .row = 0, .column = 2 },
        },
    });
    defer snapshot.deinit();

    try testing.expectEqualSlices(u16, &.{ 0xD83D, 0xDE42, 'e', 0x0301, 0x2764, 0xFE0F }, snapshot.text);
    try testing.expectEqual(Range{ .start = 0, .end = 2 }, snapshot.spans[0].range);
    try testing.expectEqual(@as(u16, 2), snapshot.spans[0].width);
    try testing.expectEqual(Range{ .start = 2, .end = 4 }, snapshot.spans[1].range);
    try testing.expectEqual(Range{ .start = 4, .end = 6 }, snapshot.spans[2].range);
    try testing.expectEqual(@as(u16, 2), snapshot.spans[2].width);
    try testing.expectEqual(Range{ .start = 0, .end = 4 }, snapshot.selection.?.range);
}

test "UIA text snapshot maps a pending-wrap caret to the cell trailing edge" {
    const testing = std.testing;
    var snapshot = try UiaTextSnapshot.init(testing.allocator, .{
        .generation = 1,
        .utf8 = "x",
        .rows = &.{.{ .columns = 1 }},
        .cells = &.{.{
            .text_start = 0,
            .text_len = 1,
            .row = 0,
            .column = 0,
        }},
        .caret = .{
            .row = 0,
            .column = 0,
            .affinity = .trailing,
        },
    });
    defer snapshot.deinit();
    try testing.expectEqual(@as(?u32, 1), snapshot.caret);
}

test "UIA text snapshot preserves a hard break through a blank caret row" {
    const testing = std.testing;
    var snapshot = try UiaTextSnapshot.init(testing.allocator, .{
        .generation = 1,
        .utf8 = "x",
        .rows = &.{
            .{ .columns = 4 },
            .{ .columns = 4 },
            .{ .columns = 4 },
        },
        .cells = &.{.{
            .text_start = 0,
            .text_len = 1,
            .row = 0,
            .column = 0,
        }},
        .caret = .{ .row = 1, .column = 0 },
    });
    defer snapshot.deinit();
    try testing.expectEqualSlices(u16, &.{ 'x', '\r', '\n' }, snapshot.text);
    try testing.expectEqual(@as(?u32, 3), snapshot.caret);
    try testing.expectEqual(@as(?u32, 1), snapshot.caret_row);
    try testing.expectEqual(@as(u32, 3), snapshot.rows[2].start);
    try testing.expectEqual(@as(u32, 3), snapshot.rows[2].end);
}

test "UIA empty terminal snapshot retains its live caret" {
    const testing = std.testing;
    var snapshot = try UiaTextSnapshot.init(testing.allocator, .{
        .generation = 1,
        .utf8 = "",
        .rows = &.{
            .{ .columns = 4 },
            .{ .columns = 4 },
        },
        .cells = &.{},
        .caret = .{ .row = 0, .column = 0 },
    });
    defer snapshot.deinit();
    try testing.expectEqual(@as(usize, 0), snapshot.text.len);
    try testing.expectEqual(@as(?u32, 0), snapshot.caret);
    try testing.expectEqual(@as(?u32, 0), snapshot.caret_row);
    try testing.expectEqual(@as(u32, 0), snapshot.document_end_row);
}

test "UIA text snapshot unwraps soft rows and emits hard CRLF" {
    const testing = std.testing;
    const cells = [_]SourceCell{
        .{ .text_start = 0, .text_len = 1, .row = 0, .column = 0 },
        .{ .text_start = 1, .text_len = 1, .row = 0, .column = 1 },
        .{ .text_start = 2, .text_len = 1, .row = 1, .column = 1 },
        .{ .text_start = 3, .text_len = 1, .row = 3, .column = 0 },
    };
    var snapshot = try UiaTextSnapshot.init(testing.allocator, .{
        .generation = 2,
        .utf8 = "abef",
        .rows = &.{
            .{ .columns = 2, .wrap = true },
            .{ .columns = 3 },
            .{ .columns = 3 },
            .{ .columns = 3 },
            .{ .columns = 3 },
        },
        .cells = &cells,
        .viewport = .{ .first = 1, .last = 3 },
    });
    defer snapshot.deinit();

    try testing.expectEqualSlices(
        u16,
        &.{ 'a', 'b', ' ', 'e', '\r', '\n', '\r', '\n', 'f' },
        snapshot.text,
    );
    try testing.expectEqual(@as(usize, 3), snapshot.lines.len);
    try testing.expectEqual(Range{ .start = 2, .end = 9 }, snapshot.visible_range.?);
    try testing.expectEqual(@as(u32, 0), snapshot.rows[0].line);
    try testing.expectEqual(@as(u32, 0), snapshot.rows[1].line);
    try testing.expectEqual(@as(u32, 1), snapshot.rows[2].line);
    try testing.expectEqual(@as(u32, 2), snapshot.rows[3].line);
    try testing.expectEqual(@as(u32, 2), snapshot.rows[4].line);
}

test "UIA text snapshot maps selection through wide cells and a blank row" {
    const testing = std.testing;
    const cells = [_]SourceCell{
        .{ .text_start = 0, .text_len = 4, .row = 0, .column = 1, .width = 2 },
    };
    var snapshot = try UiaTextSnapshot.init(testing.allocator, .{
        .generation = 3,
        .utf8 = "🙂",
        .rows = &.{ .{ .columns = 4 }, .{ .columns = 4 } },
        .cells = &cells,
        .selection = .{
            .start = .{ .row = 0, .column = 2 },
            .end = .{ .row = 1, .column = 3 },
            .active_end = .start,
            .rectangle = true,
        },
        .caret = .{ .row = 1, .column = 2 },
    });
    defer snapshot.deinit();

    try testing.expectEqualSlices(u16, &.{ ' ', 0xD83D, 0xDE42, '\r', '\n' }, snapshot.text);
    try testing.expectEqual(Range{ .start = 1, .end = 5 }, snapshot.selection.?.range);
    try testing.expectEqual(ActiveEnd.start, snapshot.selection.?.active_end);
    try testing.expect(snapshot.selection.?.rectangle);
    try testing.expectEqual(@as(?u32, 5), snapshot.caret);
}

test "UIA text snapshot maps reverse inclusive selection without dropping endpoints" {
    const testing = std.testing;
    const cells = [_]SourceCell{
        .{ .text_start = 0, .text_len = 1, .row = 0, .column = 1 },
        .{ .text_start = 1, .text_len = 4, .row = 0, .column = 3, .width = 2 },
        .{ .text_start = 5, .text_len = 1, .row = 0, .column = 6 },
    };
    var snapshot = try UiaTextSnapshot.init(testing.allocator, .{
        .generation = 4,
        .utf8 = "a🙂z",
        .rows = &.{.{ .columns = 8 }},
        .cells = &cells,
        .selection = .{
            .start = .{ .row = 0, .column = 6 },
            .end = .{ .row = 0, .column = 1 },
            .active_end = .start,
        },
    });
    defer snapshot.deinit();

    try testing.expectEqual(Range{ .start = 1, .end = 7 }, snapshot.selection.?.range);
    try testing.expectEqual(ActiveEnd.end, snapshot.selection.?.active_end);
    try testing.expectEqualSlices(
        u16,
        &.{ 'a', ' ', 0xD83D, 0xDE42, ' ', 'z' },
        snapshot.text[snapshot.selection.?.range.start..snapshot.selection.?.range.end],
    );
}

test "UIA text snapshot maps UTF-16 ranges back to inclusive terminal cells" {
    const testing = std.testing;
    const cells = [_]SourceCell{
        .{ .text_start = 0, .text_len = 1, .row = 0, .column = 1 },
        .{ .text_start = 1, .text_len = 4, .row = 2, .column = 1, .width = 2 },
    };
    var snapshot = try UiaTextSnapshot.init(testing.allocator, .{
        .generation = 5,
        .utf8 = "a🙂",
        .rows = &.{
            .{ .columns = 4 },
            .{ .columns = 4 },
            .{ .columns = 4 },
            .{ .columns = 4 },
        },
        .cells = &cells,
    });
    defer snapshot.deinit();

    try testing.expectEqualSlices(
        u16,
        &.{ ' ', 'a', '\r', '\n', '\r', '\n', ' ', 0xD83D, 0xDE42 },
        snapshot.text,
    );
    try testing.expectEqual(PointRange{
        .start = .{ .row = 2, .column = 1 },
        .end = .{ .row = 2, .column = 2 },
    }, snapshot.pointRange(.{ .start = 7, .end = 9 }).?);

    // CRLF cannot be selected independently in the terminal's inclusive-cell
    // model, so it maps to the prior physical row's final addressable cell.
    try testing.expectEqual(PointRange{
        .start = .{ .row = 0, .column = 3 },
        .end = .{ .row = 0, .column = 3 },
    }, snapshot.pointRange(.{ .start = 2, .end = 4 }).?);
    try testing.expectEqual(PointRange{
        .start = .{ .row = 0, .column = 3 },
        .end = .{ .row = 1, .column = 3 },
    }, snapshot.pointRange(.{ .start = 2, .end = 6 }).?);
    try testing.expectEqual(PointRange{
        .start = .{ .row = 0, .column = 1 },
        .end = .{ .row = 0, .column = 3 },
    }, snapshot.pointRange(.{ .start = 1, .end = 4 }).?);

    try testing.expect(snapshot.pointRange(.{ .start = 2, .end = 2 }) == null);
    try testing.expect(snapshot.pointRange(.{ .start = 0, .end = 10 }) == null);
}

test "UIA text snapshot maps ranges and insertion points to physical rows" {
    const testing = std.testing;
    const cells = [_]SourceCell{
        .{ .text_start = 0, .text_len = 1, .row = 0, .column = 1 },
        .{ .text_start = 1, .text_len = 4, .row = 2, .column = 1, .width = 2 },
    };
    var snapshot = try UiaTextSnapshot.init(testing.allocator, .{
        .generation = 6,
        .utf8 = "a🙂",
        .rows = &.{
            .{ .columns = 4 },
            .{ .columns = 4 },
            .{ .columns = 4 },
            .{ .columns = 4 },
        },
        .cells = &cells,
    });
    defer snapshot.deinit();

    try testing.expectEqual(
        RowRange{ .first = 0, .last = 2 },
        snapshot.rowRange(snapshot.documentRange()).?,
    );
    try testing.expectEqual(
        RowRange{ .first = 1, .last = 1 },
        snapshot.rowRange(.{ .start = 4, .end = 6 }).?,
    );
    try testing.expectEqual(
        RowRange{ .first = 0, .last = 0 },
        snapshot.rowRange(.{ .start = 0, .end = 0 }).?,
    );
    try testing.expectEqual(
        RowRange{ .first = 0, .last = 0 },
        snapshot.rowRange(.{ .start = 2, .end = 2 }).?,
    );
    try testing.expectEqual(
        RowRange{ .first = 1, .last = 1 },
        snapshot.rowRange(.{ .start = 4, .end = 4 }).?,
    );
    try testing.expectEqual(
        RowRange{ .first = 2, .last = 2 },
        snapshot.rowRange(.{ .start = 6, .end = 6 }).?,
    );

    // Without private point provenance, a document-end insertion maps to the
    // final represented row rather than an arbitrary trailing grid row.
    try testing.expectEqual(
        RowRange{ .first = 2, .last = 2 },
        snapshot.rowRange(.{ .start = 9, .end = 9 }).?,
    );
    try testing.expect(snapshot.rowRange(.{ .start = 0, .end = 10 }) == null);
}

test "UIA empty snapshot maps its document endpoint to the first row" {
    const testing = std.testing;
    var snapshot = try UiaTextSnapshot.init(testing.allocator, .{
        .generation = 7,
        .utf8 = "",
        .rows = &.{ .{ .columns = 4 }, .{ .columns = 4 } },
        .cells = &.{},
    });
    defer snapshot.deinit();

    try testing.expectEqual(
        RowRange{ .first = 0, .last = 0 },
        snapshot.rowRange(.{}).?,
    );
    try testing.expect(snapshot.pointRange(.{}) == null);
}

test "UIA text snapshot rejects malformed captures transactionally" {
    const testing = std.testing;
    try testing.expectError(error.InvalidCapture, UiaTextSnapshot.init(testing.allocator, .{
        .generation = 1,
        .utf8 = "x",
        .rows = &.{.{ .columns = 1 }},
        .cells = &.{.{ .text_start = 0, .text_len = 1, .row = 0, .column = 0, .width = 2 }},
    }));
    try testing.expectError(error.InvalidUtf8, UiaTextSnapshot.init(testing.allocator, .{
        .generation = 1,
        .utf8 = "\xFF",
        .rows = &.{.{ .columns = 1 }},
        .cells = &.{.{ .text_start = 0, .text_len = 1, .row = 0, .column = 0 }},
    }));
}

test "UIA text snapshot allocation failures do not leak" {
    const testing = std.testing;
    const Harness = struct {
        fn run(alloc: Allocator) !void {
            var snapshot = try UiaTextSnapshot.init(alloc, .{
                .generation = 9,
                .utf8 = "🙂hello",
                .rows = &.{ .{ .columns = 8 }, .{ .columns = 8 } },
                .cells = &.{
                    .{ .text_start = 0, .text_len = 4, .row = 0, .column = 1, .width = 2 },
                    .{ .text_start = 4, .text_len = 5, .row = 1, .column = 0 },
                },
            });
            defer snapshot.deinit();
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Harness.run, .{});
}

test "UIA empty text snapshot allocation failures do not leak" {
    const testing = std.testing;
    const Harness = struct {
        fn run(alloc: Allocator) !void {
            const shared = try Shared.create(alloc, .{
                .generation = 10,
                .utf8 = "",
                .rows = &.{},
                .cells = &.{},
            });
            shared.release();
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Harness.run, .{});
}

test "UIA large-history snapshot stays below the input-stall budget" {
    const testing = std.testing;
    const terminal = @import("../../terminal/main.zig");
    const Capture = @import("../../AccessibilityText.zig");
    const RendererState = @import("../../renderer/State.zig");
    const alloc = testing.allocator;

    var screen = try terminal.Screen.init(alloc, .{
        .cols = 80,
        .rows = 24,
        .max_scrollback = 8 * 1024 * 1024,
    });
    defer screen.deinit();
    for (0..4096) |_| {
        try screen.testWriteString(
            "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ\n",
        );
    }
    _ = screen.pages.compress(.full);
    const compressed_before = screen.pages.memoryStats().compressed_pages;
    var mutex: std.Thread.Mutex = .{};
    var renderer_state: RendererState = .{
        .mutex = &mutex,
        .terminal = undefined,
    };

    var best: u64 = std.math.maxInt(u64);
    for (0..2) |_| {
        var timer = try std.time.Timer.start();
        var builder: Capture.Builder = .init(alloc, &.{});
        defer builder.deinit();
        var page_index: usize = 0;
        while (true) : (page_index += 1) {
            // Match Core Surface's pointer-free production traversal: each
            // page lookup restarts at the list head before its bounded clone.
            var node = screen.pages.pages.first;
            for (0..page_index) |_| node = (node orelse break).next;
            const current = node orelse break;
            renderer_state.lockDemand();
            var preserved = current.pagePreservingState(alloc) catch |err| {
                renderer_state.unlockDemand();
                return err;
            };
            defer preserved.deinit();
            var page = preserved.page().clone() catch |err| {
                renderer_state.unlockDemand();
                return err;
            };
            renderer_state.unlockDemand();
            defer page.deinit();
            try builder.appendPage(&page);
        }
        var capture = try builder.finish(.{ .generation = 1 });
        defer capture.deinit();
        var snapshot = try UiaTextSnapshot.init(alloc, .{
            .generation = capture.generation,
            .utf8 = capture.utf8,
            .rows = capture.rows,
            .cells = capture.cells,
        });
        defer snapshot.deinit();
        try testing.expect(snapshot.text.len > 200_000);
        best = @min(best, timer.read());
    }

    // Use the faster of two attempts so unrelated machine load does not make
    // this a scheduler benchmark. This guards the original near-second input
    // regression while leaving ample headroom for debug-mode CI.
    try testing.expect(best < 100 * std.time.ns_per_ms);
    try testing.expectEqual(
        compressed_before,
        screen.pages.memoryStats().compressed_pages,
    );
}
