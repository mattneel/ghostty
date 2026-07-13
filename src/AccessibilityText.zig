//! Pointer-free terminal text captured for platform accessibility APIs.
//!
//! Platform runtimes must never retain terminal page pointers after releasing
//! the renderer mutex. Core snapshots at most one independently owned page per
//! synchronized section, then copies only authored text, physical row metadata,
//! and terminal coordinates into this DTO after unlocking. Styles, images,
//! page capacity, and pins are not retained in the completed capture.

const AccessibilityText = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const terminal = @import("terminal/main.zig");
const Types = @import("AccessibilityTextTypes.zig");

pub const Point = Types.Point;
pub const ActiveEnd = Types.ActiveEnd;
pub const Selection = Types.Selection;
pub const PointRange = Types.PointRange;
pub const Affinity = Types.Affinity;
pub const Caret = Types.Caret;
pub const RowRange = Types.RowRange;
pub const Row = Types.Row;
pub const Cell = Types.Cell;

pub const Options = struct {
    generation: u64,
    viewport: ?RowRange = null,
    selection: ?Selection = null,
    caret: ?Caret = null,
    word_boundary_codepoints: []const u21 = &.{},
};

alloc: Allocator,
generation: u64,
utf8: []u8,
rows: []Row,
cells: []Cell,
viewport: ?RowRange,
selection: ?Selection,
caret: ?Caret,

pub fn init(
    alloc: Allocator,
    screen: *const terminal.Screen,
    opts: Options,
) Allocator.Error!AccessibilityText {
    var builder: Builder = .init(alloc, opts.word_boundary_codepoints);
    defer builder.deinit();
    var iterator = screen.pages.pageIterator(
        .right_down,
        .{ .screen = .{ .x = 0, .y = 0 } },
        null,
    );
    while (iterator.next()) |chunk| {
        var page = try chunk.node.pagePreservingState(alloc);
        defer page.deinit();
        try builder.appendPageRange(page.page(), chunk.start, chunk.end);
    }
    return builder.finish(opts);
}

/// Incremental compact capture builder. Callers may append independently owned
/// page snapshots outside the renderer mutex, keeping each synchronized
/// critical section bounded to one page copy.
pub const Builder = struct {
    alloc: Allocator,
    word_boundary_codepoints: []const u21,
    utf8: std.ArrayListUnmanaged(u8) = .empty,
    rows: std.ArrayListUnmanaged(Row) = .empty,
    cells: std.ArrayListUnmanaged(Cell) = .empty,
    row_index: u32 = 0,

    pub fn init(
        alloc: Allocator,
        word_boundary_codepoints: []const u21,
    ) Builder {
        return .{
            .alloc = alloc,
            .word_boundary_codepoints = word_boundary_codepoints,
        };
    }

    pub fn deinit(self: *Builder) void {
        self.utf8.deinit(self.alloc);
        self.rows.deinit(self.alloc);
        self.cells.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn appendPage(self: *Builder, page: *const terminal.Page) Allocator.Error!void {
        try self.appendPageRange(page, 0, page.size.rows);
    }

    fn appendPageRange(
        self: *Builder,
        page: *const terminal.Page,
        start: usize,
        end: usize,
    ) Allocator.Error!void {
        for (start..end) |page_y| {
            const row = page.getRow(@intCast(page_y));
            try self.rows.append(self.alloc, .{
                .columns = page.size.cols,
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

                const text_start = self.utf8.items.len;
                try appendCodepoint(&self.utf8, self.alloc, codepoint);
                if (cell.hasGrapheme()) {
                    for (page.lookupGrapheme(cell) orelse &.{}) |extra| {
                        try appendCodepoint(&self.utf8, self.alloc, extra);
                    }
                }

                try self.cells.append(self.alloc, .{
                    .text_start = @intCast(text_start),
                    .text_len = @intCast(self.utf8.items.len - text_start),
                    .row = self.row_index,
                    .column = @intCast(column),
                    .width = cell.gridWidth(),
                    .word_boundary = std.mem.indexOfScalar(
                        u21,
                        self.word_boundary_codepoints,
                        codepoint,
                    ) != null,
                });
            }

            self.row_index += 1;
        }
    }

    pub fn finish(self: *Builder, opts: Options) Allocator.Error!AccessibilityText {
        const alloc = self.alloc;
        const owned_utf8 = try self.utf8.toOwnedSlice(alloc);
        errdefer alloc.free(owned_utf8);
        const owned_rows = try self.rows.toOwnedSlice(alloc);
        errdefer alloc.free(owned_rows);
        const owned_cells = try self.cells.toOwnedSlice(alloc);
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
};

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

test "accessibility text capture rolls back every allocation failure" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var screen = try terminal.Screen.init(alloc, .{
        .cols = 8,
        .rows = 2,
        .max_scrollback = 0,
    });
    defer screen.deinit();
    try screen.testWriteString("A e\u{301}\u{1F600}");

    const Harness = struct {
        fn run(failing: Allocator, value: *const terminal.Screen) !void {
            var capture = try AccessibilityText.init(failing, value, .{
                .generation = 1,
                .viewport = .{ .first = 0, .last = 1 },
            });
            defer capture.deinit();
        }
    };
    try testing.checkAllAllocationFailures(
        alloc,
        Harness.run,
        .{&screen},
    );
}
