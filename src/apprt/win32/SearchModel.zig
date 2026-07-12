//! Pure presentation state for one native terminal search overlay.

const SearchModel = @This();

const std = @import("std");

pub const Begin = struct {
    query_changed: bool,
    should_dispatch: bool,
};

needle: std.ArrayListUnmanaged(u8) = .empty,
active: bool = false,
total: ?usize = null,
selected: ?usize = null,

pub fn deinit(self: *SearchModel, alloc: std.mem.Allocator) void {
    self.needle.deinit(alloc);
    self.* = .{};
}

pub fn begin(
    self: *SearchModel,
    alloc: std.mem.Allocator,
    initial: []const u8,
) !Begin {
    const was_active = self.active;
    const changed = if (initial.len > 0)
        try self.setNeedle(alloc, initial)
    else
        false;
    self.active = true;
    return .{
        .query_changed = changed,
        .should_dispatch = !was_active or changed,
    };
}

pub fn end(self: *SearchModel) void {
    self.active = false;
    self.resetResults();
}

pub fn setNeedle(
    self: *SearchModel,
    alloc: std.mem.Allocator,
    value: []const u8,
) !bool {
    if (std.mem.eql(u8, self.needle.items, value)) return false;

    var replacement: std.ArrayListUnmanaged(u8) = .empty;
    errdefer replacement.deinit(alloc);
    try replacement.appendSlice(alloc, value);
    self.needle.deinit(alloc);
    self.needle = replacement;
    self.resetResults();
    return true;
}

pub fn setTotal(self: *SearchModel, total: ?usize) void {
    self.total = total;
}

pub fn setSelected(self: *SearchModel, selected: ?usize) void {
    self.selected = selected;
}

pub fn resetResults(self: *SearchModel) void {
    self.total = null;
    self.selected = null;
}

pub fn debounceMilliseconds(self: *const SearchModel) u32 {
    if (self.needle.items.len == 0) return 0;
    const count = std.unicode.utf8CountCodepoints(self.needle.items) catch return 0;
    return if (count < 3) 300 else 0;
}

pub fn formatCounter(
    self: *const SearchModel,
    buffer: []u8,
) std.fmt.BufPrintError![]const u8 {
    const total = self.total orelse return std.fmt.bufPrint(buffer, "0/0", .{});
    if (total == 0) return std.fmt.bufPrint(buffer, "0/0", .{});
    if (self.selected) |selected| {
        return std.fmt.bufPrint(buffer, "{d}/{d}", .{ selected +| 1, total });
    }
    return std.fmt.bufPrint(buffer, "-/{d}", .{total});
}

test "SearchModel preserves and replaces queries across reopen" {
    const testing = std.testing;
    var model: SearchModel = .{};
    defer model.deinit(testing.allocator);

    const first = try model.begin(testing.allocator, "needle");
    try testing.expect(first.query_changed);
    try testing.expect(first.should_dispatch);
    try testing.expectEqualStrings("needle", model.needle.items);
    model.setTotal(4);
    model.setSelected(2);
    model.end();
    try testing.expectEqualStrings("needle", model.needle.items);
    try testing.expectEqual(@as(?usize, null), model.total);

    const reopened = try model.begin(testing.allocator, "");
    try testing.expect(!reopened.query_changed);
    try testing.expect(reopened.should_dispatch);
    try testing.expectEqualStrings("needle", model.needle.items);

    const focused_again = try model.begin(testing.allocator, "");
    try testing.expect(!focused_again.should_dispatch);
    const replaced = try model.begin(testing.allocator, "other");
    try testing.expect(replaced.query_changed);
    try testing.expect(replaced.should_dispatch);
    try testing.expectEqualStrings("other", model.needle.items);
}

test "SearchModel debounce counts Unicode code points" {
    const testing = std.testing;
    var model: SearchModel = .{};
    defer model.deinit(testing.allocator);

    _ = try model.setNeedle(testing.allocator, "");
    try testing.expectEqual(@as(u32, 0), model.debounceMilliseconds());
    _ = try model.setNeedle(testing.allocator, "🙂");
    try testing.expectEqual(@as(u32, 300), model.debounceMilliseconds());
    _ = try model.setNeedle(testing.allocator, "é🙂");
    try testing.expectEqual(@as(u32, 300), model.debounceMilliseconds());
    _ = try model.setNeedle(testing.allocator, "é🙂x");
    try testing.expectEqual(@as(u32, 0), model.debounceMilliseconds());
}

test "SearchModel formats asynchronous result states" {
    const testing = std.testing;
    var model: SearchModel = .{};
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("0/0", try model.formatCounter(&buffer));
    model.setTotal(9);
    try testing.expectEqualStrings("-/9", try model.formatCounter(&buffer));
    model.setSelected(0);
    try testing.expectEqualStrings("1/9", try model.formatCounter(&buffer));
    model.setSelected(8);
    try testing.expectEqualStrings("9/9", try model.formatCounter(&buffer));
    model.setTotal(0);
    try testing.expectEqualStrings("0/0", try model.formatCounter(&buffer));
}
