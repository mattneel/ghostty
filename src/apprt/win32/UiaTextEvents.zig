//! Pure UI Automation event decisions for immutable terminal snapshots.
//!
//! This module intentionally has no HWND, COM, renderer, or terminal-page
//! dependencies. It compares the same owned document exposed by Text/Text2,
//! derives bounded readable live output from authored spans, and tracks a
//! bounded UI-thread input echo queue.

const std = @import("std");
const Allocator = std.mem.Allocator;
const unicode = @import("../../unicode/main.zig");
const uucode = @import("uucode");
const Snapshot = @import("UiaTextSnapshot.zig");

pub const max_output_units: usize = 16 * 1024;
pub const max_echo_units: usize = 4 * 1024;

/// A conservative upper bound for an in-place rewrite without row alignment.
/// Larger unanchored changes are likely screen/history replacement rather than
/// useful incremental speech.
const max_replacement_units: usize = 4 * 1024;

pub const Options = struct {
    /// Output extraction is more expensive than the standard semantic flags
    /// and is needed only for mutations carrying the live-output reason.
    output: bool = false,
};

pub const Delta = struct {
    alloc: Allocator,
    text_changed: bool,
    selection_changed: bool,
    visible_changed: bool,
    output: []u16,

    pub fn deinit(self: *Delta) void {
        if (self.output.len > 0) self.alloc.free(self.output);
        self.* = undefined;
    }
};

/// Compare two coherent immutable snapshots. Generation values are deliberately
/// ignored: dirty generations are hints, while these values determine whether
/// a UIA event is truthful.
pub fn compare(
    alloc: Allocator,
    old: *const Snapshot,
    new: *const Snapshot,
    options: Options,
) Allocator.Error!Delta {
    return .{
        .alloc = alloc,
        .text_changed = !std.mem.eql(u16, old.text, new.text),
        .selection_changed = !std.meta.eql(old.selection, new.selection) or
            old.caret != new.caret or
            caretActive(old) != caretActive(new),
        .visible_changed = !visibleLayoutEqual(old, new),
        .output = if (options.output)
            try extractOutput(alloc, old, new)
        else
            emptyOutput(),
    };
}

fn caretActive(snapshot: *const Snapshot) bool {
    return snapshot.caret != null and
        snapshot.geometry.visible and
        snapshot.geometry.focused;
}

fn visibleLayoutEqual(old: *const Snapshot, new: *const Snapshot) bool {
    if (!std.meta.eql(old.visible_range, new.visible_range) or
        !std.meta.eql(old.visible_rows, new.visible_rows) or
        !visibleGeometryEqual(old.geometry, new.geometry))
    {
        return false;
    }

    const rows = old.visible_rows orelse return true;
    for (rows.first..rows.last + 1) |index| {
        if (!std.meta.eql(old.rows[index], new.rows[index])) return false;
    }
    return true;
}

fn visibleGeometryEqual(a: Snapshot.Geometry, b: Snapshot.Geometry) bool {
    // Focus participates in caret activity and live-speech gating, not in the
    // physical layout returned by visible ranges and bounding rectangles.
    return a.screen_x == b.screen_x and
        a.screen_y == b.screen_y and
        a.client_width == b.client_width and
        a.client_height == b.client_height and
        a.padding_x == b.padding_x and
        a.padding_y == b.padding_y and
        a.cell_width == b.cell_width and
        a.cell_height == b.cell_height and
        a.visible == b.visible;
}

const Candidate = struct {
    start: u32,
    end: u32,
};

fn extractOutput(
    alloc: Allocator,
    old: *const Snapshot,
    new: *const Snapshot,
) Allocator.Error![]u16 {
    const candidate = (try outputCandidate(alloc, old, new)) orelse
        return emptyOutput();
    if (candidate.start >= candidate.end) return emptyOutput();

    var first_span: ?usize = null;
    var last_span: ?usize = null;
    for (new.spans, 0..) |span, index| {
        if (span.range.end <= candidate.start or
            span.range.start >= candidate.end)
        {
            continue;
        }
        if (readableSpan(new, span) == null) continue;
        if (first_span == null) first_span = index;
        last_span = index;
    }

    const last = last_span orelse return emptyOutput();
    const earliest = first_span.?;
    var first = earliest;
    var units: usize = 0;

    // Work backwards so a capped notification describes the newest complete
    // terminal graphemes and, when possible, the newest complete rows.
    var index = last + 1;
    while (index > earliest) {
        index -= 1;
        const span_units = readableSpan(new, new.spans[index]) orelse continue;
        if (units + span_units.len > max_output_units) {
            first = index + 1;
            break;
        }
        units += span_units.len;
        first = index;
    }
    if (units == 0) return emptyOutput();

    // If the cap bisected an older row, prefer only the complete newer rows.
    // A single oversized row has no complete-row alternative, so retain its
    // newest complete graphemes rather than dropping the notification.
    if (first > earliest) {
        const partial_row = new.spans[first].row;
        var complete_first = first;
        while (complete_first <= last and
            new.spans[complete_first].row == partial_row)
        {
            complete_first += 1;
        }
        if (complete_first <= last) first = complete_first;
    }

    var output: std.ArrayList(u16) = .empty;
    errdefer output.deinit(alloc);
    try output.ensureTotalCapacityPrecise(alloc, units);
    for (new.spans[first .. last + 1]) |span| {
        const span_units = readableSpan(new, span) orelse continue;
        try output.appendSlice(alloc, span_units);
    }

    if (!hasReadableText(output.items)) {
        output.deinit(alloc);
        return emptyOutput();
    }
    return output.toOwnedSlice(alloc);
}

fn outputCandidate(
    alloc: Allocator,
    old: *const Snapshot,
    new: *const Snapshot,
) Allocator.Error!?Candidate {
    if (new.text.len == 0 or std.mem.eql(u16, old.text, new.text)) return null;

    // The overwhelmingly common path: output extends the current logical
    // document, including hard/soft wrapping at its tail.
    if (new.text.len > old.text.len and
        std.mem.startsWith(u16, new.text, old.text))
    {
        return .{
            .start = @intCast(old.text.len),
            .end = @intCast(new.text.len),
        };
    }

    // Scrolling or pruning retains an exact suffix of physical old rows as a
    // prefix of the new capture. Only rows following that overlap are new.
    if (try largestRowOverlap(alloc, old, new)) |overlap| {
        // One coincidental row, or a run of blank/synthetic rows, is too weak
        // to distinguish scrollback pruning from an unrelated screen. Require
        // two matching rows containing speakable authored content.
        if (strongRowAnchor(new, overlap)) {
            const start = if (overlap < new.rows.len)
                new.rows[overlap].start
            else
                @as(u32, @intCast(new.text.len));
            return .{ .start = start, .end = @intCast(new.text.len) };
        }
    }

    // For an in-place progress update or overwrite, unchanged text on either
    // side anchors a local replacement. An unanchored or large replacement is
    // ambiguous and intentionally produces no live notification.
    const prefix = commonPrefix(old.text, new.text);
    const suffix = commonSuffix(old.text[prefix..], new.text[prefix..]);
    const end = new.text.len - suffix;
    const old_end = old.text.len - suffix;
    if ((prefix == 0 and suffix == 0) or
        end < prefix or
        end - prefix > max_replacement_units or
        !replacementRowsAligned(old, new, prefix, old_end, end))
    {
        return null;
    }
    return .{ .start = @intCast(prefix), .end = @intCast(end) };
}

/// Return the largest old-row suffix equal to a proper new-row prefix. This is
/// a KMP prefix scan rather than a descending nested comparison so an
/// adversarial repeated history remains linear in its row count.
fn largestRowOverlap(
    alloc: Allocator,
    old: *const Snapshot,
    new: *const Snapshot,
) Allocator.Error!?usize {
    if (old.rows.len == 0 or new.rows.len < 2) return null;

    const pattern_len = new.rows.len - 1;
    const prefix = try alloc.alloc(usize, pattern_len);
    defer alloc.free(prefix);
    prefix[0] = 0;

    for (1..pattern_len) |index| {
        var matched = prefix[index - 1];
        while (matched > 0 and
            !rowsEqual(new, index, new, matched))
        {
            matched = prefix[matched - 1];
        }
        if (rowsEqual(new, index, new, matched)) matched += 1;
        prefix[index] = matched;
    }

    var matched: usize = 0;
    for (old.rows, 0..) |_, index| {
        while (matched > 0 and
            !rowsEqual(old, index, new, matched))
        {
            matched = prefix[matched - 1];
        }
        if (rowsEqual(old, index, new, matched)) matched += 1;

        // A full proper-prefix match before the old document ends cannot be
        // its suffix. Continue from the longest proper border.
        if (matched == pattern_len and index + 1 < old.rows.len) {
            matched = prefix[matched - 1];
        }
    }
    return if (matched > 0) matched else null;
}

fn rowsEqual(
    a: *const Snapshot,
    a_index: usize,
    b: *const Snapshot,
    b_index: usize,
) bool {
    const a_row = a.rows[a_index];
    const b_row = b.rows[b_index];
    return a_row.columns == b_row.columns and
        a_row.wrap == b_row.wrap and
        rowSpansEqual(a, a_row, b, b_row) and
        std.mem.eql(
            u16,
            a.text[a_row.start..a_row.content_end],
            b.text[b_row.start..b_row.content_end],
        );
}

fn rowSpansEqual(
    a: *const Snapshot,
    a_row: Snapshot.Row,
    b: *const Snapshot,
    b_row: Snapshot.Row,
) bool {
    const a_start: usize = a_row.first_span;
    const b_start: usize = b_row.first_span;
    const a_count: usize = a_row.span_count;
    const b_count: usize = b_row.span_count;
    var a_index: usize = 0;
    var b_index: usize = 0;
    while (true) {
        while (a_index < a_count and
            a.spans[a_start + a_index].kind == .newline)
        {
            a_index += 1;
        }
        while (b_index < b_count and
            b.spans[b_start + b_index].kind == .newline)
        {
            b_index += 1;
        }
        if (a_index == a_count or b_index == b_count) {
            return a_index == a_count and b_index == b_count;
        }

        const a_span = a.spans[a_start + a_index];
        const b_span = b.spans[b_start + b_index];
        if (a_span.range.len() != b_span.range.len() or
            a_span.column != b_span.column or
            a_span.width != b_span.width or
            a_span.authored != b_span.authored or
            a_span.word_boundary != b_span.word_boundary)
        {
            return false;
        }
        a_index += 1;
        b_index += 1;
    }
}

fn strongRowAnchor(snapshot: *const Snapshot, overlap: usize) bool {
    var readable_rows: usize = 0;
    for (snapshot.rows[0..overlap]) |row| {
        if (!hasReadableText(snapshot.text[row.start..row.content_end])) continue;
        readable_rows += 1;
        if (readable_rows == 2) return true;
    }
    return false;
}

fn replacementRowsAligned(
    old: *const Snapshot,
    new: *const Snapshot,
    start: usize,
    old_end: usize,
    new_end: usize,
) bool {
    const old_index = containingRow(old, start, old_end) orelse return false;
    const new_index = containingRow(new, start, new_end) orelse return false;
    if (old_index != new_index) return false;

    const old_row = old.rows[old_index];
    const new_row = new.rows[new_index];
    return old_row.start == new_row.start and
        old_row.columns == new_row.columns and
        old_row.line == new_row.line and
        old_row.wrap == new_row.wrap;
}

fn containingRow(snapshot: *const Snapshot, start: usize, end: usize) ?usize {
    if (start > end) return null;
    for (snapshot.rows, 0..) |row, index| {
        if (start >= @as(usize, row.start) and
            end <= @as(usize, row.content_end))
        {
            return index;
        }
    }
    return null;
}

fn commonPrefix(a: []const u16, b: []const u16) usize {
    const limit = @min(a.len, b.len);
    var index: usize = 0;
    while (index < limit and a[index] == b[index]) : (index += 1) {}
    return index;
}

fn commonSuffix(a: []const u16, b: []const u16) usize {
    const limit = @min(a.len, b.len);
    var count: usize = 0;
    while (count < limit and
        a[a.len - count - 1] == b[b.len - count - 1])
    {
        count += 1;
    }
    return count;
}

fn readableSpan(snapshot: *const Snapshot, span: Snapshot.Span) ?[]const u16 {
    const units = snapshot.text[span.range.start..span.range.end];
    if (span.kind == .newline) {
        if (std.mem.eql(u16, units, &.{ '\r', '\n' })) return units;
        return null;
    }
    if (!span.authored or units.len == 0 or !validUtf16(units)) return null;

    var iterator = Utf16Iterator{ .units = units };
    while (iterator.next()) |codepoint| {
        if (isControl(codepoint)) return null;
    }
    return units;
}

pub fn hasReadableText(units: []const u16) bool {
    if (!validUtf16(units)) return false;
    var iterator = Utf16Iterator{ .units = units };
    while (iterator.next()) |codepoint| {
        if (!isWhitespace(codepoint) and !isControl(codepoint)) return true;
    }
    return false;
}

fn isControl(codepoint: u21) bool {
    return codepoint < 0x20 or (codepoint >= 0x7F and codepoint <= 0x9F);
}

fn isWhitespace(codepoint: u21) bool {
    return switch (codepoint) {
        0x0009...0x000D,
        0x0020,
        0x0085,
        0x00A0,
        0x1680,
        0x2000...0x200A,
        0x2028,
        0x2029,
        0x202F,
        0x205F,
        0x3000,
        => true,
        else => false,
    };
}

fn validUtf16(units: []const u16) bool {
    var index: usize = 0;
    while (index < units.len) : (index += 1) {
        if (std.unicode.utf16IsHighSurrogate(units[index])) {
            if (index + 1 >= units.len or
                !std.unicode.utf16IsLowSurrogate(units[index + 1]))
            {
                return false;
            }
            index += 1;
        } else if (std.unicode.utf16IsLowSurrogate(units[index])) {
            return false;
        }
    }
    return true;
}

const Utf16Iterator = struct {
    units: []const u16,
    index: usize = 0,

    fn next(self: *Utf16Iterator) ?u21 {
        if (self.index >= self.units.len) return null;
        const first = self.units[self.index];
        self.index += 1;
        if (!std.unicode.utf16IsHighSurrogate(first)) return first;

        const pair = [2]u16{ first, self.units[self.index] };
        self.index += 1;
        return std.unicode.utf16DecodeSurrogatePair(&pair) catch unreachable;
    }
};

fn emptyOutput() []u16 {
    return @constCast(&.{});
}

/// Bounded pending text input used to suppress matching child-process echo.
/// All methods are intended for the provider's creating UI thread.
pub const EchoFifo = struct {
    alloc: Allocator,
    storage: []u16 = emptyOutput(),
    start: usize = 0,

    pub fn init(alloc: Allocator) EchoFifo {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *EchoFifo) void {
        self.clear();
        self.* = undefined;
    }

    pub fn pending(self: *const EchoFifo) []const u16 {
        return self.storage[self.start..];
    }

    pub fn clear(self: *EchoFifo) void {
        if (self.storage.len > 0) self.alloc.free(self.storage);
        self.storage = emptyOutput();
        self.start = 0;
    }

    /// Append input transactionally. Overflow retains the newest well-formed
    /// 4 Ki units; a later mismatch clears that conservative suffix.
    pub fn record(self: *EchoFifo, input: []const u16) error{
        OutOfMemory,
        InvalidUtf16,
    }!void {
        if (!validUtf16(input)) return error.InvalidUtf16;
        if (input.len == 0) return;

        const old = self.pending();
        const total = old.len + input.len;
        var logical_start = total -| max_echo_units;

        // Never retain the low half of a surrogate pair at the FIFO boundary.
        const first_unit = logicalUnit(old, input, logical_start);
        if (logical_start < total and
            std.unicode.utf16IsLowSurrogate(first_unit))
        {
            logical_start += 1;
        }

        const retained = total - logical_start;
        const replacement = try self.alloc.alloc(u16, retained);
        errdefer self.alloc.free(replacement);
        for (replacement, 0..) |*unit, index| {
            unit.* = logicalUnit(old, input, logical_start + index);
        }

        const previous = self.storage;
        self.storage = replacement;
        self.start = 0;
        if (previous.len > 0) self.alloc.free(previous);
    }

    pub const Suppression = struct {
        omit: usize,
        consume: usize,
        clear: bool,
    };

    /// Plan echo suppression without mutating the FIFO. Providers use this to
    /// allocate a notification BSTR transactionally before committing input
    /// consumption and publishing an event baseline.
    pub fn planSuppression(
        self: *const EchoFifo,
        output: []const u16,
    ) Suppression {
        const echo = self.pending();
        if (echo.len == 0 or output.len == 0) return .{
            .omit = 0,
            .consume = 0,
            .clear = false,
        };

        const count = @min(echo.len, output.len);
        for (0..count) |index| {
            if (!echoUnitEqual(echo[index], output[index])) {
                return .{
                    .omit = graphemeBoundaryAtOrBefore(output, index),
                    .consume = 0,
                    .clear = true,
                };
            }
        }

        const boundary = graphemeBoundaryAtOrBefore(output, count);
        return .{
            .omit = if (hasReadableText(output[boundary..]))
                boundary
            else
                output.len,
            .consume = count,
            .clear = count == echo.len,
        };
    }

    pub fn commitSuppression(self: *EchoFifo, suppression: Suppression) void {
        if (suppression.clear) {
            self.clear();
            return;
        }
        std.debug.assert(suppression.consume <= self.pending().len);
        self.start += suppression.consume;
        if (self.start == self.storage.len) self.clear();
    }

    /// Return the number of leading output units to omit. Matching echo is
    /// consumed; if only whitespace remains, it is omitted as well. A mismatch
    /// clears stale input so unrelated program output remains audible.
    pub fn suppress(self: *EchoFifo, output: []const u16) usize {
        const suppression = self.planSuppression(output);
        self.commitSuppression(suppression);
        return suppression.omit;
    }
};

fn logicalUnit(old: []const u16, input: []const u16, index: usize) u16 {
    return if (index < old.len) old[index] else input[index - old.len];
}

fn echoUnitEqual(a: u16, b: u16) bool {
    if (a <= 0x7F and b <= 0x7F) {
        return std.ascii.toLower(@intCast(a)) == std.ascii.toLower(@intCast(b));
    }
    return a == b;
}

fn graphemeBoundaryAtOrBefore(units: []const u16, limit: usize) usize {
    if (limit == 0) return 0;
    if (limit >= units.len) return units.len;
    std.debug.assert(validUtf16(units));

    var iterator = Utf16Iterator{ .units = units };
    var previous = iterator.next().?;
    var boundary: usize = 0;
    var state: uucode.grapheme.BreakState = .default;
    while (iterator.index < units.len) {
        const current_start = iterator.index;
        if (current_start > limit) break;
        const current = iterator.next().?;
        const is_break = if (previous == '\r' and current == '\n')
            false
        else if (isControl(previous) or isControl(current)) control: {
            state = .default;
            break :control true;
        } else unicode.graphemeBreak(previous, current, &state);

        if (is_break) boundary = current_start;
        if (current_start >= limit) break;
        previous = current;
    }
    return boundary;
}

const TestOptions = struct {
    generation: u64 = 1,
    wraps: []const bool = &.{},
    viewport: ?Snapshot.RowRange = null,
    selection: ?Snapshot.SourceSelection = null,
    caret: ?Snapshot.SourceCaret = null,
    geometry: Snapshot.Geometry = .{},
};

fn testSnapshot(
    alloc: Allocator,
    source_rows: []const []const u8,
    options: TestOptions,
) !Snapshot {
    var utf8: std.ArrayList(u8) = .empty;
    defer utf8.deinit(alloc);
    var rows: std.ArrayList(Snapshot.SourceRow) = .empty;
    defer rows.deinit(alloc);
    var cells: std.ArrayList(Snapshot.SourceCell) = .empty;
    defer cells.deinit(alloc);

    for (source_rows, 0..) |source_row, row_index| {
        var view = try std.unicode.Utf8View.init(source_row);
        var iterator = view.iterator();
        var column: u32 = 0;
        while (iterator.nextCodepointSlice()) |codepoint| {
            const start = utf8.items.len;
            try utf8.appendSlice(alloc, codepoint);
            try cells.append(alloc, .{
                .text_start = @intCast(start),
                .text_len = @intCast(codepoint.len),
                .row = @intCast(row_index),
                .column = column,
            });
            column += 1;
        }
        try rows.append(alloc, .{
            .columns = @max(column, 1),
            .wrap = row_index < options.wraps.len and options.wraps[row_index],
        });
    }

    return Snapshot.init(alloc, .{
        .generation = options.generation,
        .utf8 = utf8.items,
        .rows = rows.items,
        .cells = cells.items,
        .viewport = options.viewport,
        .selection = options.selection,
        .caret = options.caret,
        .geometry = options.geometry,
    });
}

test "UIA text events use semantic values instead of generation" {
    const testing = std.testing;
    var old = try testSnapshot(testing.allocator, &.{"abc"}, .{
        .generation = 1,
        .caret = .{ .row = 0, .column = 1 },
        .geometry = .{ .visible = true, .focused = true },
    });
    defer old.deinit();
    var same = try testSnapshot(testing.allocator, &.{"abc"}, .{
        .generation = 99,
        .caret = .{ .row = 0, .column = 1 },
        .geometry = .{ .visible = true, .focused = true },
    });
    defer same.deinit();
    var delta = try compare(testing.allocator, &old, &same, .{ .output = true });
    defer delta.deinit();

    try testing.expect(!delta.text_changed);
    try testing.expect(!delta.selection_changed);
    try testing.expect(!delta.visible_changed);
    try testing.expectEqual(@as(usize, 0), delta.output.len);
}

test "UIA text events distinguish text caret selection and layout changes" {
    const testing = std.testing;
    var baseline = try testSnapshot(testing.allocator, &.{"abc"}, .{
        .caret = .{ .row = 0, .column = 0 },
        .geometry = .{ .visible = true, .focused = true },
    });
    defer baseline.deinit();
    var caret = try testSnapshot(testing.allocator, &.{"abc"}, .{
        .caret = .{ .row = 0, .column = 1 },
        .geometry = .{ .visible = true, .focused = true },
    });
    defer caret.deinit();
    var caret_delta = try compare(testing.allocator, &baseline, &caret, .{});
    defer caret_delta.deinit();
    try testing.expect(!caret_delta.text_changed);
    try testing.expect(caret_delta.selection_changed);
    try testing.expect(!caret_delta.visible_changed);

    var selection = try testSnapshot(testing.allocator, &.{"abc"}, .{
        .selection = .{
            .start = .{ .row = 0, .column = 0 },
            .end = .{ .row = 0, .column = 1 },
        },
        .caret = .{ .row = 0, .column = 0 },
        .geometry = .{ .visible = true, .focused = true },
    });
    defer selection.deinit();
    var selection_delta = try compare(testing.allocator, &baseline, &selection, .{});
    defer selection_delta.deinit();
    try testing.expect(selection_delta.selection_changed);

    var hidden = try testSnapshot(testing.allocator, &.{"abc"}, .{
        .caret = .{ .row = 0, .column = 0 },
        .geometry = .{ .visible = false, .focused = true },
    });
    defer hidden.deinit();
    var hidden_delta = try compare(testing.allocator, &baseline, &hidden, .{});
    defer hidden_delta.deinit();
    try testing.expect(hidden_delta.selection_changed);
    try testing.expect(hidden_delta.visible_changed);

    var unfocused = try testSnapshot(testing.allocator, &.{"abc"}, .{
        .caret = .{ .row = 0, .column = 0 },
        .geometry = .{ .visible = true, .focused = false },
    });
    defer unfocused.deinit();
    var unfocused_delta = try compare(testing.allocator, &baseline, &unfocused, .{});
    defer unfocused_delta.deinit();
    try testing.expect(unfocused_delta.selection_changed);
    try testing.expect(!unfocused_delta.visible_changed);

    var moved = try testSnapshot(testing.allocator, &.{"abc"}, .{
        .caret = .{ .row = 0, .column = 0 },
        .geometry = .{
            .screen_x = 20,
            .visible = true,
            .focused = true,
        },
    });
    defer moved.deinit();
    var moved_delta = try compare(testing.allocator, &baseline, &moved, .{});
    defer moved_delta.deinit();
    try testing.expect(!moved_delta.text_changed);
    try testing.expect(!moved_delta.selection_changed);
    try testing.expect(moved_delta.visible_changed);
}

test "UIA text events detect viewport-only layout changes" {
    const testing = std.testing;
    var first = try testSnapshot(testing.allocator, &.{ "one", "two" }, .{
        .viewport = .{ .first = 0, .last = 0 },
        .geometry = .{ .visible = true },
    });
    defer first.deinit();
    var second = try testSnapshot(testing.allocator, &.{ "one", "two" }, .{
        .viewport = .{ .first = 1, .last = 1 },
        .geometry = .{ .visible = true },
    });
    defer second.deinit();
    var delta = try compare(testing.allocator, &first, &second, .{});
    defer delta.deinit();

    try testing.expect(!delta.text_changed);
    try testing.expect(!delta.selection_changed);
    try testing.expect(delta.visible_changed);
}

test "UIA text events extract append and omit synthetic padding" {
    const testing = std.testing;
    var old = try testSnapshot(testing.allocator, &.{"hello"}, .{});
    defer old.deinit();
    var new = try testSnapshot(testing.allocator, &.{"hello world"}, .{});
    defer new.deinit();
    var delta = try compare(testing.allocator, &old, &new, .{ .output = true });
    defer delta.deinit();
    try testing.expectEqualSlices(u16, &.{ ' ', 'w', 'o', 'r', 'l', 'd' }, delta.output);

    var empty = try testSnapshot(testing.allocator, &.{""}, .{});
    defer empty.deinit();
    var padded = try Snapshot.init(testing.allocator, .{
        .generation = 2,
        .utf8 = "x",
        .rows = &.{.{ .columns = 8 }},
        .cells = &.{.{
            .text_start = 0,
            .text_len = 1,
            .row = 0,
            .column = 3,
        }},
    });
    defer padded.deinit();
    var padded_delta = try compare(testing.allocator, &empty, &padded, .{ .output = true });
    defer padded_delta.deinit();
    try testing.expectEqualSlices(u16, &.{'x'}, padded_delta.output);
}

test "UIA text events expand partial changes to authored grapheme spans" {
    const testing = std.testing;
    var old = try testSnapshot(testing.allocator, &.{"e"}, .{});
    defer old.deinit();
    var combined = try Snapshot.init(testing.allocator, .{
        .generation = 2,
        .utf8 = "e\xCC\x81",
        .rows = &.{.{ .columns = 1 }},
        .cells = &.{.{
            .text_start = 0,
            .text_len = 3,
            .row = 0,
            .column = 0,
        }},
    });
    defer combined.deinit();
    var delta = try compare(testing.allocator, &old, &combined, .{ .output = true });
    defer delta.deinit();

    try testing.expectEqualSlices(u16, &.{ 'e', 0x0301 }, delta.output);
}

test "UIA text events preserve hard and soft wrapping" {
    const testing = std.testing;
    var hard_old = try testSnapshot(testing.allocator, &.{"first"}, .{});
    defer hard_old.deinit();
    var hard_new = try testSnapshot(testing.allocator, &.{ "first", "second" }, .{});
    defer hard_new.deinit();
    var hard_delta = try compare(testing.allocator, &hard_old, &hard_new, .{ .output = true });
    defer hard_delta.deinit();
    try testing.expectEqualSlices(
        u16,
        &.{ '\r', '\n', 's', 'e', 'c', 'o', 'n', 'd' },
        hard_delta.output,
    );

    var soft_old = try testSnapshot(testing.allocator, &.{ "ab", "c" }, .{
        .wraps = &.{ true, false },
    });
    defer soft_old.deinit();
    var soft_new = try testSnapshot(testing.allocator, &.{ "ab", "cde" }, .{
        .wraps = &.{ true, false },
    });
    defer soft_new.deinit();
    var soft_delta = try compare(testing.allocator, &soft_old, &soft_new, .{ .output = true });
    defer soft_delta.deinit();
    try testing.expectEqualSlices(u16, &.{ 'd', 'e' }, soft_delta.output);
}

test "UIA text events align scrolled and pruned rows" {
    const testing = std.testing;
    var old = try testSnapshot(testing.allocator, &.{ "one", "two", "three", "four" }, .{});
    defer old.deinit();
    var scrolled = try testSnapshot(testing.allocator, &.{ "two", "three", "four", "five" }, .{});
    defer scrolled.deinit();
    var scrolled_delta = try compare(testing.allocator, &old, &scrolled, .{ .output = true });
    defer scrolled_delta.deinit();
    try testing.expectEqualSlices(u16, &.{ 'f', 'i', 'v', 'e' }, scrolled_delta.output);

    var pruned = try testSnapshot(testing.allocator, &.{ "three", "four", "five", "six" }, .{});
    defer pruned.deinit();
    var pruned_delta = try compare(testing.allocator, &old, &pruned, .{ .output = true });
    defer pruned_delta.deinit();
    try testing.expectEqualSlices(
        u16,
        &.{ 'f', 'i', 'v', 'e', '\r', '\n', 's', 'i', 'x' },
        pruned_delta.output,
    );
}

test "UIA text events reject a coincidental single-row overlap" {
    const testing = std.testing;
    var old = try testSnapshot(testing.allocator, &.{ "old", "same" }, .{});
    defer old.deinit();
    var unrelated = try testSnapshot(testing.allocator, &.{ "same", "new screen" }, .{});
    defer unrelated.deinit();
    var delta = try compare(testing.allocator, &old, &unrelated, .{ .output = true });
    defer delta.deinit();

    try testing.expect(delta.text_changed);
    try testing.expectEqual(@as(usize, 0), delta.output.len);
}

test "UIA text events row overlap requires matching authored provenance" {
    const testing = std.testing;
    var synthetic = try Snapshot.init(testing.allocator, .{
        .generation = 1,
        .utf8 = "x",
        .rows = &.{.{ .columns = 2 }},
        .cells = &.{.{
            .text_start = 0,
            .text_len = 1,
            .row = 0,
            .column = 1,
        }},
    });
    defer synthetic.deinit();
    var authored = try Snapshot.init(testing.allocator, .{
        .generation = 2,
        .utf8 = " x",
        .rows = &.{.{ .columns = 2 }},
        .cells = &.{
            .{ .text_start = 0, .text_len = 1, .row = 0, .column = 0 },
            .{ .text_start = 1, .text_len = 1, .row = 0, .column = 1 },
        },
    });
    defer authored.deinit();

    try testing.expectEqualSlices(u16, synthetic.text, authored.text);
    try testing.expect(!rowsEqual(&synthetic, 0, &authored, 0));
}

test "UIA text events bound overwrites and reject ambiguous screen replacement" {
    const testing = std.testing;
    var progress_old = try testSnapshot(testing.allocator, &.{"progress 1%"}, .{});
    defer progress_old.deinit();
    var progress_new = try testSnapshot(testing.allocator, &.{"progress 2%"}, .{});
    defer progress_new.deinit();
    var progress = try compare(testing.allocator, &progress_old, &progress_new, .{ .output = true });
    defer progress.deinit();
    try testing.expectEqualSlices(u16, &.{'2'}, progress.output);

    var alternate_old = try testSnapshot(testing.allocator, &.{ "shell", "prompt" }, .{});
    defer alternate_old.deinit();
    var alternate_new = try testSnapshot(testing.allocator, &.{ "editor", "status" }, .{});
    defer alternate_new.deinit();
    var alternate = try compare(testing.allocator, &alternate_old, &alternate_new, .{ .output = true });
    defer alternate.deinit();
    try testing.expect(alternate.text_changed);
    try testing.expectEqual(@as(usize, 0), alternate.output.len);

    var anchored_old = try testSnapshot(testing.allocator, &.{ "x-old", "left" }, .{});
    defer anchored_old.deinit();
    var anchored_new = try testSnapshot(testing.allocator, &.{ "x-new", "right" }, .{});
    defer anchored_new.deinit();
    var anchored = try compare(testing.allocator, &anchored_old, &anchored_new, .{ .output = true });
    defer anchored.deinit();
    try testing.expectEqual(@as(usize, 0), anchored.output.len);

    var suffix_old = try testSnapshot(testing.allocator, &.{ "old head", "old Z" }, .{});
    defer suffix_old.deinit();
    var suffix_new = try testSnapshot(testing.allocator, &.{ "new head", "new Z" }, .{});
    defer suffix_new.deinit();
    var suffix_delta = try compare(testing.allocator, &suffix_old, &suffix_new, .{ .output = true });
    defer suffix_delta.deinit();
    try testing.expectEqual(@as(usize, 0), suffix_delta.output.len);
}

test "UIA text events omit control and whitespace-only output" {
    const testing = std.testing;
    var empty = try testSnapshot(testing.allocator, &.{""}, .{});
    defer empty.deinit();
    var control = try testSnapshot(testing.allocator, &.{"\x1b"}, .{});
    defer control.deinit();
    var control_delta = try compare(testing.allocator, &empty, &control, .{ .output = true });
    defer control_delta.deinit();
    try testing.expectEqual(@as(usize, 0), control_delta.output.len);

    var spaces = try testSnapshot(testing.allocator, &.{"   "}, .{});
    defer spaces.deinit();
    var spaces_delta = try compare(testing.allocator, &empty, &spaces, .{ .output = true });
    defer spaces_delta.deinit();
    try testing.expectEqual(@as(usize, 0), spaces_delta.output.len);
}

test "UIA text events handle a true zero-row empty baseline" {
    const testing = std.testing;
    var empty = try testSnapshot(testing.allocator, &.{}, .{});
    defer empty.deinit();
    var output = try testSnapshot(testing.allocator, &.{"ready"}, .{});
    defer output.deinit();
    var delta = try compare(testing.allocator, &empty, &output, .{ .output = true });
    defer delta.deinit();

    try testing.expect(delta.text_changed);
    try testing.expectEqualSlices(u16, &.{ 'r', 'e', 'a', 'd', 'y' }, delta.output);
}

test "UIA text events cap output at valid authored UTF-16 spans" {
    const testing = std.testing;
    const ascii_count = max_output_units + 7;
    const utf8 = try testing.allocator.alloc(u8, ascii_count + 4);
    defer testing.allocator.free(utf8);
    @memset(utf8[0..ascii_count], 'a');
    @memcpy(utf8[ascii_count..], "🙂");

    var empty = try testSnapshot(testing.allocator, &.{""}, .{});
    defer empty.deinit();
    var large = try testSnapshot(testing.allocator, &.{utf8}, .{});
    defer large.deinit();
    var delta = try compare(testing.allocator, &empty, &large, .{ .output = true });
    defer delta.deinit();

    try testing.expectEqual(max_output_units, delta.output.len);
    try testing.expect(!std.unicode.utf16IsLowSurrogate(delta.output[0]));
    try testing.expectEqual(@as(u16, 0xD83D), delta.output[delta.output.len - 2]);
    try testing.expectEqual(@as(u16, 0xDE42), delta.output[delta.output.len - 1]);
    try testing.expect(validUtf16(delta.output));
}

test "UIA text events cap prefers complete recent rows" {
    const testing = std.testing;
    const old_row = try testing.allocator.alloc(u8, max_output_units);
    defer testing.allocator.free(old_row);
    @memset(old_row, 'a');

    var empty = try testSnapshot(testing.allocator, &.{}, .{});
    defer empty.deinit();
    var large = try testSnapshot(testing.allocator, &.{ old_row, "latest" }, .{});
    defer large.deinit();
    var delta = try compare(testing.allocator, &empty, &large, .{ .output = true });
    defer delta.deinit();

    try testing.expectEqualSlices(u16, &.{ 'l', 'a', 't', 'e', 's', 't' }, delta.output);
}

test "UIA text events suppress matching ASCII and Unicode echo" {
    const testing = std.testing;
    var fifo = EchoFifo.init(testing.allocator);
    defer fifo.deinit();

    try fifo.record(&.{ 'H', 'e', 'L', 'l', 'O', 0xD83D, 0xDE42 });
    const output = [_]u16{ 'h', 'E', 'l', 'L', 'o', 0xD83D, 0xDE42, '\r', '\n', 'o', 'k' };
    const suppressed = fifo.suppress(&output);
    try testing.expectEqual(@as(usize, 7), suppressed);
    try testing.expectEqualSlices(u16, &.{ '\r', '\n', 'o', 'k' }, output[suppressed..]);
    try testing.expectEqual(@as(usize, 0), fifo.pending().len);
}

test "UIA text events suppress whitespace left after exact echo" {
    const testing = std.testing;
    var fifo = EchoFifo.init(testing.allocator);
    defer fifo.deinit();

    try fifo.record(&.{ 'o', 'k' });
    const output = [_]u16{ 'O', 'K', '\r', '\n' };
    try testing.expectEqual(output.len, fifo.suppress(&output));
    try testing.expectEqual(@as(usize, 0), fifo.pending().len);
}

test "UIA text events clear echo mismatch without suppressing output" {
    const testing = std.testing;
    var fifo = EchoFifo.init(testing.allocator);
    defer fifo.deinit();

    try fifo.record(&.{ 'a', 'b', 0x00E9 });
    try testing.expectEqual(@as(usize, 2), fifo.suppress(&.{ 'A', 'b', 'e' }));
    try testing.expectEqual(@as(usize, 0), fifo.pending().len);

    try fifo.record(&.{ 'a', 'b', 'c' });
    try testing.expectEqual(@as(usize, 2), fifo.suppress(&.{ 'A', 'B' }));
    try testing.expectEqualSlices(u16, &.{'c'}, fifo.pending());

    fifo.clear();
    try fifo.record(&.{ 'a', 'b', 'c', 'd', 'e', 'f' });
    try testing.expectEqual(@as(usize, 3), fifo.suppress(&.{ 'A', 'B', 'C', 'X' }));
    try testing.expectEqual(@as(usize, 0), fifo.pending().len);
}

test "UIA text events echo suppression preserves grapheme boundaries" {
    const testing = std.testing;
    var fifo = EchoFifo.init(testing.allocator);
    defer fifo.deinit();

    try fifo.record(&.{'e'});
    try testing.expectEqual(@as(usize, 0), fifo.suppress(&.{ 'e', 0x0301 }));
    try testing.expectEqual(@as(usize, 0), fifo.pending().len);
}

test "UIA text events strictly cap echo and preserve UTF-16 validity" {
    const testing = std.testing;
    var fifo = EchoFifo.init(testing.allocator);
    defer fifo.deinit();

    const input = try testing.allocator.alloc(u16, max_echo_units + 2);
    defer testing.allocator.free(input);
    input[0] = 0xD83D;
    input[1] = 0xDE42;
    @memset(input[2..], 'x');
    try fifo.record(input);
    try testing.expectEqual(max_echo_units, fifo.pending().len);
    try testing.expect(validUtf16(fifo.pending()));
    try testing.expectEqual(@as(u16, 'x'), fifo.pending()[0]);
    try testing.expectError(error.InvalidUtf16, fifo.record(&.{0xD83D}));
    try testing.expectEqual(max_echo_units, fifo.pending().len);
}

test "UIA text events echo record allocation failure is transactional" {
    const testing = std.testing;
    var fifo = EchoFifo.init(testing.allocator);
    defer fifo.deinit();
    try fifo.record(&.{ 'o', 'l', 'd' });

    var failing = testing.FailingAllocator.init(
        testing.allocator,
        .{ .fail_index = 0 },
    );
    fifo.alloc = failing.allocator();
    try testing.expectError(error.OutOfMemory, fifo.record(&.{ 'n', 'e', 'w' }));
    try testing.expectEqualSlices(u16, &.{ 'o', 'l', 'd' }, fifo.pending());
    fifo.alloc = testing.allocator;
}

test "UIA text events echo suppression planning is transactional" {
    const testing = std.testing;
    var fifo = EchoFifo.init(testing.allocator);
    defer fifo.deinit();
    try fifo.record(&.{ 'a', 'b', 'c' });

    const suppression = fifo.planSuppression(&.{ 'A', 'B', 'x' });
    try testing.expectEqual(@as(usize, 2), suppression.omit);
    try testing.expectEqualSlices(u16, &.{ 'a', 'b', 'c' }, fifo.pending());
    fifo.commitSuppression(suppression);
    try testing.expectEqual(@as(usize, 0), fifo.pending().len);
}

test "UIA text events output allocation failures do not mutate snapshots" {
    const testing = std.testing;
    var old = try testSnapshot(testing.allocator, &.{"old"}, .{});
    defer old.deinit();
    var new = try testSnapshot(testing.allocator, &.{"old and new"}, .{});
    defer new.deinit();

    var failing = testing.FailingAllocator.init(
        testing.allocator,
        .{ .fail_index = 0 },
    );
    try testing.expectError(
        error.OutOfMemory,
        compare(failing.allocator(), &old, &new, .{ .output = true }),
    );
    try testing.expectEqualSlices(u16, &.{ 'o', 'l', 'd' }, old.text);
    try testing.expectEqualSlices(
        u16,
        &.{ 'o', 'l', 'd', ' ', 'a', 'n', 'd', ' ', 'n', 'e', 'w' },
        new.text,
    );

    var before_scroll = try testSnapshot(testing.allocator, &.{ "zero", "one", "two" }, .{});
    defer before_scroll.deinit();
    var after_scroll = try testSnapshot(testing.allocator, &.{ "one", "two", "three" }, .{});
    defer after_scroll.deinit();
    var overlap_failing = testing.FailingAllocator.init(
        testing.allocator,
        .{ .fail_index = 0 },
    );
    try testing.expectError(
        error.OutOfMemory,
        compare(
            overlap_failing.allocator(),
            &before_scroll,
            &after_scroll,
            .{ .output = true },
        ),
    );
    try testing.expectEqualSlices(u16, &.{ 'z', 'e', 'r', 'o', '\r', '\n', 'o', 'n', 'e', '\r', '\n', 't', 'w', 'o' }, before_scroll.text);
}
