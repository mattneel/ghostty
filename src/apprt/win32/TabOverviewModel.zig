//! Owned, order-preserving snapshot model for the native Win32 tab overview.

const TabOverviewModel = @This();

const std = @import("std");
const uucode = @import("uucode");

pub const Source = struct {
    address: usize,
    title: []const u8,
    location: []const u8 = "",
    detail: []const u8 = "",
    active: bool = false,
};

pub const Entry = struct {
    address: usize,
    title: []const u8,
    location: []const u8,
    detail: []const u8,
    folded_title: []const u21,
    folded_location: []const u21,
    original_order: usize,
    active: bool,
};

pub const Direction = enum { up, down };

base_alloc: std.mem.Allocator = undefined,
arena: std.heap.ArenaAllocator = undefined,
entries: std.ArrayListUnmanaged(Entry) = .empty,
visible: std.ArrayListUnmanaged(usize) = .empty,
selected: ?usize = null,
initialized: bool = false,

pub fn init(self: *TabOverviewModel, alloc: std.mem.Allocator) void {
    self.* = .{
        .base_alloc = alloc,
        .arena = .init(alloc),
        .initialized = true,
    };
}

pub fn deinit(self: *TabOverviewModel) void {
    if (!self.initialized) return;
    self.visible.deinit(self.base_alloc);
    self.arena.deinit();
    self.* = .{};
}

pub fn add(self: *TabOverviewModel, source: Source) !void {
    std.debug.assert(self.initialized);
    const alloc = self.arena.allocator();
    const title = try alloc.dupe(u8, source.title);
    const location = try alloc.dupe(u8, source.location);
    const detail = try alloc.dupe(u8, source.detail);
    try self.entries.append(alloc, .{
        .address = source.address,
        .title = title,
        .location = location,
        .detail = detail,
        .folded_title = try foldAlloc(alloc, title),
        .folded_location = try foldAlloc(alloc, location),
        .original_order = self.entries.items.len,
        .active = source.active,
    });
}

/// Finalize a newly built snapshot. Matching rows retain source order; the
/// preferred exact address wins selection, followed by the active tab and the
/// first match.
pub fn finish(
    self: *TabOverviewModel,
    query: []const u8,
    preferred_address: ?usize,
) !void {
    try self.filter(query, preferred_address);
}

pub fn filter(
    self: *TabOverviewModel,
    query_: []const u8,
    preferred_address: ?usize,
) !void {
    const query = std.mem.trim(u8, query_, " \t\r\n");
    var folded: std.ArrayListUnmanaged(u21) = .empty;
    defer folded.deinit(self.base_alloc);
    try foldAppend(self.base_alloc, &folded, query);

    self.visible.clearRetainingCapacity();
    try self.visible.ensureTotalCapacity(self.base_alloc, self.entries.items.len);
    var preferred: ?usize = null;
    var active: ?usize = null;
    for (self.entries.items, 0..) |entry, entry_index| {
        if (folded.items.len != 0 and !matches(entry, folded.items)) continue;
        const visible_index = self.visible.items.len;
        self.visible.appendAssumeCapacity(entry_index);
        if (preferred_address != null and entry.address == preferred_address.?)
            preferred = visible_index;
        if (active == null and entry.active) active = visible_index;
    }
    self.selected = preferred orelse active orelse
        if (self.visible.items.len > 0) 0 else null;
}

pub fn count(self: *const TabOverviewModel) usize {
    return self.visible.items.len;
}

pub fn totalCount(self: *const TabOverviewModel) usize {
    return self.entries.items.len;
}

pub fn entryAt(
    self: *const TabOverviewModel,
    visible_index: usize,
) ?*const Entry {
    if (visible_index >= self.visible.items.len) return null;
    return &self.entries.items[self.visible.items[visible_index]];
}

pub fn selectedEntry(self: *const TabOverviewModel) ?*const Entry {
    return self.entryAt(self.selected orelse return null);
}

pub fn selectedAddress(self: *const TabOverviewModel) ?usize {
    return if (self.selectedEntry()) |entry| entry.address else null;
}

pub fn select(self: *TabOverviewModel, visible_index: usize) bool {
    if (visible_index >= self.visible.items.len) return false;
    self.selected = visible_index;
    return true;
}

pub fn move(self: *TabOverviewModel, direction: Direction) bool {
    const count_ = self.visible.items.len;
    if (count_ == 0) {
        self.selected = null;
        return false;
    }
    const current = self.selected orelse 0;
    self.selected = switch (direction) {
        .up => if (current == 0) count_ - 1 else current - 1,
        .down => if (current + 1 >= count_) 0 else current + 1,
    };
    return true;
}

fn matches(entry: Entry, needle: []const u21) bool {
    return contains(entry.folded_title, needle) or
        contains(entry.folded_location, needle);
}

fn contains(haystack: []const u21, needle: []const u21) bool {
    if (needle.len == 0) return true;
    return std.mem.indexOf(u21, haystack, needle) != null;
}

fn foldAlloc(alloc: std.mem.Allocator, text: []const u8) ![]const u21 {
    var result: std.ArrayListUnmanaged(u21) = .empty;
    errdefer result.deinit(alloc);
    try foldAppend(alloc, &result, text);
    return try result.toOwnedSlice(alloc);
}

fn foldAppend(
    alloc: std.mem.Allocator,
    result: *std.ArrayListUnmanaged(u21),
    text: []const u8,
) !void {
    const view = try std.unicode.Utf8View.init(text);
    var iterator = view.iterator();
    while (iterator.nextCodepoint()) |codepoint| {
        var fallback: [1]u21 = undefined;
        const mapping = uucode.get(.case_folding_full, codepoint).with(
            &fallback,
            codepoint,
        );
        try result.appendSlice(alloc, mapping);
    }
}

test "TabOverviewModel owns copied entries and preserves source order" {
    const testing = std.testing;
    var model: TabOverviewModel = .{};
    model.init(testing.allocator);
    defer model.deinit();

    var title = [_]u8{ 't', 'h', 'r', 'e', 'e' };
    var location = [_]u8{ 'C', ':', '\\', 's', 'r', 'c' };
    try model.add(.{ .address = 3, .title = &title, .location = &location });
    try model.add(.{ .address = 1, .title = "one", .active = true });
    try model.add(.{ .address = 2, .title = "two" });
    @memset(&title, 'x');
    @memset(&location, 'y');
    try model.finish("", null);

    try testing.expectEqual(@as(usize, 3), model.count());
    try testing.expectEqual(@as(usize, 3), model.entryAt(0).?.address);
    try testing.expectEqualStrings("three", model.entryAt(0).?.title);
    try testing.expectEqualStrings("C:\\src", model.entryAt(0).?.location);
    try testing.expectEqual(@as(usize, 1), model.selectedAddress().?);
    try testing.expectEqual(@as(usize, 0), model.entryAt(0).?.original_order);
    try testing.expectEqual(@as(usize, 2), model.entryAt(2).?.original_order);
}

test "TabOverviewModel filters Unicode title and location without sorting" {
    const testing = std.testing;
    var model: TabOverviewModel = .{};
    model.init(testing.allocator);
    defer model.deinit();

    try model.add(.{ .address = 30, .title = "Straße", .location = "C:\\src" });
    try model.add(.{ .address = 10, .title = "Build", .location = "Program Files" });
    try model.add(.{ .address = 20, .title = "Build", .location = "D:\\work" });
    try model.finish("STRASSE", null);
    try testing.expectEqual(@as(usize, 1), model.count());
    try testing.expectEqual(@as(usize, 30), model.selectedAddress().?);

    try model.filter("program files", null);
    try testing.expectEqual(@as(usize, 1), model.count());
    try testing.expectEqual(@as(usize, 10), model.selectedAddress().?);

    try model.filter("build", 20);
    try testing.expectEqual(@as(usize, 2), model.count());
    try testing.expectEqual(@as(usize, 10), model.entryAt(0).?.address);
    try testing.expectEqual(@as(usize, 20), model.entryAt(1).?.address);
    try testing.expectEqual(@as(usize, 20), model.selectedAddress().?);
}

test "TabOverviewModel selection survives exact matches and wraps" {
    const testing = std.testing;
    var model: TabOverviewModel = .{};
    model.init(testing.allocator);
    defer model.deinit();

    try model.add(.{ .address = 1, .title = "one" });
    try model.add(.{ .address = 2, .title = "two", .active = true });
    try model.add(.{ .address = 3, .title = "three" });
    try model.finish("", 3);
    try testing.expectEqual(@as(usize, 3), model.selectedAddress().?);
    try testing.expect(model.move(.down));
    try testing.expectEqual(@as(usize, 1), model.selectedAddress().?);
    try testing.expect(model.move(.up));
    try testing.expectEqual(@as(usize, 3), model.selectedAddress().?);

    try model.filter("two", 3);
    try testing.expectEqual(@as(usize, 2), model.selectedAddress().?);
    try model.filter("missing", 2);
    try testing.expectEqual(@as(usize, 0), model.count());
    try testing.expectEqual(@as(?usize, null), model.selectedAddress());
    try testing.expect(!model.move(.down));
}

test "TabOverviewModel allocation failure retains earlier valid entries" {
    const testing = std.testing;
    var model: TabOverviewModel = .{};
    model.init(testing.allocator);
    defer model.deinit();
    try model.add(.{ .address = 1, .title = "valid" });

    var failing = testing.FailingAllocator.init(
        testing.allocator,
        .{ .fail_index = 0 },
    );
    const previous = model.arena;
    model.arena = .init(failing.allocator());
    try testing.expectError(
        error.OutOfMemory,
        model.add(.{ .address = 2, .title = "failure" }),
    );
    model.arena.deinit();
    model.arena = previous;
    try model.finish("", null);
    try testing.expectEqual(@as(usize, 1), model.totalCount());
    try testing.expectEqualStrings("valid", model.entryAt(0).?.title);
}
