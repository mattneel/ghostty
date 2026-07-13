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

pub const Point = struct {
    row: u32,
    column: u32,
};

pub const ActiveEnd = enum {
    start,
    end,
};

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

/// One physical terminal row in a copied capture. `wrap` means the row
/// continues into the following physical row without a logical line break.
pub const SourceRow = struct {
    columns: u32,
    wrap: bool = false,
};

/// One authored terminal cell. Empty cells are omitted from the capture; the
/// builder materializes only the empty spaces needed before later content.
/// `text` must address one complete terminal grapheme in `Source.utf8`.
pub const SourceCell = struct {
    text_start: u32,
    text_len: u32,
    row: u32,
    column: u32,
    width: u16 = 1,
    /// True when the cell's leading codepoint belongs to Ghostty's configured
    /// terminal word-boundary set.
    word_boundary: bool = false,

    pub fn text(self: SourceCell, utf8: []const u8) []const u8 {
        return utf8[self.text_start..][0..self.text_len];
    }
};

pub const SourceSelection = struct {
    /// Inclusive terminal-cell endpoints. The builder converts the leading
    /// edge of `start` and trailing edge of `end` to a half-open UIA range.
    start: Point,
    end: Point,
    active_end: ActiveEnd = .end,
    rectangle: bool = false,
};

pub const RowRange = struct {
    first: u32,
    last: u32,
};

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
    caret: ?Point = null,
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
        return .{
            .alloc = alloc,
            .generation = source.generation,
            .text = try text.toOwnedSlice(alloc),
            .spans = try spans.toOwnedSlice(alloc),
            .rows = rows,
            .lines = try lines.toOwnedSlice(alloc),
            .visible_range = null,
            .visible_rows = null,
            .selection = null,
            .caret = null,
            .geometry = source.geometry,
        };
    }

    const last_content_row: ?usize = if (source.cells.len > 0)
        source.cells[source.cells.len - 1].row
    else
        null;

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

        const represented = if (last_content_row) |last| first_row <= last else false;
        const line_last_content_row: ?usize = if (represented)
            @min(last_row, last_content_row.?)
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
        if (last_content_row) |last| {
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
        const start = pointOffset(rows, spans.items, value.start, .leading);
        const end = pointOffset(rows, spans.items, value.end, .trailing);
        break :selection .{
            .range = if (start <= end)
                .{ .start = start, .end = end }
            else
                .{ .start = end, .end = start },
            .active_end = value.active_end,
            .rectangle = value.rectangle,
        };
    } else null;

    const caret: ?u32 = if (source.caret) |value|
        pointOffset(rows, spans.items, value, .leading)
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

const Affinity = enum {
    leading,
    trailing,
};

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
    if (source.caret) |caret| try validatePoint(source.rows, caret);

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

test "UIA text snapshot maps selection through wide cells and empty trailing rows" {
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

    try testing.expectEqualSlices(u16, &.{ ' ', 0xD83D, 0xDE42 }, snapshot.text);
    try testing.expectEqual(Range{ .start = 1, .end = 3 }, snapshot.selection.?.range);
    try testing.expectEqual(ActiveEnd.start, snapshot.selection.?.active_end);
    try testing.expect(snapshot.selection.?.rectangle);
    try testing.expectEqual(@as(?u32, 3), snapshot.caret);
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
