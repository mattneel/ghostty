//! Pointer-free terminal text captured for platform accessibility APIs.
//!
//! Platform runtimes must never retain terminal page pointers after releasing
//! the renderer mutex. The core Surface therefore copies only the authored
//! text, physical row metadata, and terminal coordinates into this owned DTO
//! while synchronized. Styles, images, page capacity, and pins are not copied.

const AccessibilityText = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const terminal = @import("terminal/main.zig");

pub const Point = struct {
    row: u32,
    column: u32,
};

pub const ActiveEnd = enum {
    start,
    end,
};

pub const Selection = struct {
    /// Inclusive terminal-cell endpoints in original gesture order.
    start: Point,
    end: Point,
    active_end: ActiveEnd = .end,
    rectangle: bool = false,
};

pub const RowRange = struct {
    first: u32,
    last: u32,
};

pub const Row = struct {
    columns: u32,
    wrap: bool = false,
};

pub const Cell = struct {
    text_start: u32,
    text_len: u32,
    row: u32,
    column: u32,
    width: u16 = 1,
    word_boundary: bool = false,

    pub fn text(self: Cell, utf8: []const u8) []const u8 {
        return utf8[self.text_start..][0..self.text_len];
    }
};

pub const Options = struct {
    generation: u64,
    viewport: ?RowRange = null,
    selection: ?Selection = null,
    caret: ?Point = null,
    word_boundary_codepoints: []const u21 = &.{},
};

alloc: Allocator,
generation: u64,
utf8: []u8,
rows: []Row,
cells: []Cell,
viewport: ?RowRange,
selection: ?Selection,
caret: ?Point,

pub fn init(
    alloc: Allocator,
    screen: *const terminal.Screen,
    opts: Options,
) Allocator.Error!AccessibilityText {
    var utf8: std.ArrayListUnmanaged(u8) = .empty;
    errdefer utf8.deinit(alloc);
    var rows: std.ArrayListUnmanaged(Row) = .empty;
    errdefer rows.deinit(alloc);
    var cells: std.ArrayListUnmanaged(Cell) = .empty;
    errdefer cells.deinit(alloc);

    var row_index: u32 = 0;
    var iterator = screen.pages.pageIterator(
        .right_down,
        .{ .screen = .{ .x = 0, .y = 0 } },
        null,
    );
    while (iterator.next()) |chunk| {
        const page = chunk.node.page();
        for (chunk.start..chunk.end) |page_y| {
            const row = page.getRow(@intCast(page_y));
            try rows.append(alloc, .{
                .columns = chunk.node.cols(),
                .wrap = row.wrap,
            });

            const row_cells = page.getCells(row);
            for (row_cells, 0..) |*cell, column| {
                if (!cell.hasText()) continue;
                switch (cell.wide) {
                    .spacer_head, .spacer_tail => continue,
                    .narrow, .wide => {},
                }

                // Kitty image placeholders are layout metadata, not text.
                const codepoint = cell.codepoint();
                if (codepoint == terminal.kitty.graphics.unicode.placeholder) continue;

                const text_start = utf8.items.len;
                try appendCodepoint(&utf8, alloc, codepoint);
                if (cell.hasGrapheme()) {
                    const pin: terminal.Pin = .{
                        .node = chunk.node,
                        .x = @intCast(column),
                        .y = @intCast(page_y),
                    };
                    for (pin.grapheme(cell) orelse &.{}) |extra| {
                        try appendCodepoint(&utf8, alloc, extra);
                    }
                }

                try cells.append(alloc, .{
                    .text_start = @intCast(text_start),
                    .text_len = @intCast(utf8.items.len - text_start),
                    .row = row_index,
                    .column = @intCast(column),
                    .width = cell.gridWidth(),
                    .word_boundary = std.mem.indexOfScalar(
                        u21,
                        opts.word_boundary_codepoints,
                        codepoint,
                    ) != null,
                });
            }

            row_index += 1;
        }
    }

    const owned_utf8 = try utf8.toOwnedSlice(alloc);
    errdefer alloc.free(owned_utf8);
    const owned_rows = try rows.toOwnedSlice(alloc);
    errdefer alloc.free(owned_rows);
    const owned_cells = try cells.toOwnedSlice(alloc);
    errdefer alloc.free(owned_cells);

    return .{
        .alloc = alloc,
        .generation = opts.generation,
        .utf8 = owned_utf8,
        .rows = owned_rows,
        .cells = owned_cells,
        .viewport = opts.viewport,
        .selection = opts.selection,
        .caret = opts.caret,
    };
}

pub fn deinit(self: *AccessibilityText) void {
    self.alloc.free(self.utf8);
    self.alloc.free(self.rows);
    self.alloc.free(self.cells);
    self.* = undefined;
}

fn appendCodepoint(
    bytes: *std.ArrayListUnmanaged(u8),
    alloc: Allocator,
    codepoint: u21,
) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(codepoint, &buf) catch unreachable;
    try bytes.appendSlice(alloc, buf[0..len]);
}

test "accessibility text captures authored cells and graphemes" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var screen = try terminal.Screen.init(alloc, .{
        .cols = 8,
        .rows = 2,
        .max_scrollback = 0,
    });
    defer screen.deinit();
    try screen.testWriteString("A e\u{301}\u{1F600}");

    var capture = try AccessibilityText.init(alloc, &screen, .{
        .generation = 42,
        .word_boundary_codepoints = &.{@as(u21, ' ')},
    });
    defer capture.deinit();

    try testing.expectEqual(@as(u64, 42), capture.generation);
    try testing.expectEqual(@as(usize, 2), capture.rows.len);
    try testing.expectEqualStrings("A e\u{301}\u{1F600}", capture.utf8);
    try testing.expectEqual(@as(usize, 4), capture.cells.len);
    try testing.expect(capture.cells[1].word_boundary);
    try testing.expectEqual(@as(u16, 2), capture.cells[3].width);
    try testing.expectEqualStrings(
        "e\u{301}",
        capture.cells[2].text(capture.utf8),
    );
}

test "accessibility text preserves physical wraps and omits spatial blanks" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var screen = try terminal.Screen.init(alloc, .{
        .cols = 3,
        .rows = 2,
        .max_scrollback = 0,
    });
    defer screen.deinit();
    try screen.testWriteString("abcd");

    var capture = try AccessibilityText.init(alloc, &screen, .{
        .generation = 1,
        .viewport = .{ .first = 0, .last = 1 },
        .caret = .{ .row = 1, .column = 1 },
    });
    defer capture.deinit();

    try testing.expect(capture.rows[0].wrap);
    try testing.expect(!capture.rows[1].wrap);
    try testing.expectEqual(@as(usize, 4), capture.cells.len);
    try testing.expectEqual(@as(u32, 1), capture.cells[3].row);
    try testing.expectEqual(@as(u32, 0), capture.cells[3].column);
    try testing.expectEqual(@as(u32, 1), capture.viewport.?.last);
}
