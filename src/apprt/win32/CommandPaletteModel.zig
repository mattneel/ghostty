//! Owned, HWND-independent model for the native Windows command palette.

const CommandPaletteModel = @This();

const std = @import("std");
const input = @import("../../input.zig");
const uucode = @import("uucode");

pub const Payload = union(enum) {
    command: input.Binding.Action,
    jump: usize,
};

pub const Entry = struct {
    title: []const u8,
    action_key: []const u8,
    description: []const u8,
    shortcut: []const u8,
    folded_title: []const u21,
    folded_action: []const u21,
    folded_description: []const u21,
    folded_initials: []const u21,
    sort_key: usize,
    payload: Payload,
};

pub const Direction = enum { up, down };

base_alloc: std.mem.Allocator = undefined,
arena: std.heap.ArenaAllocator = undefined,
entries: std.ArrayListUnmanaged(Entry) = .empty,
visible: std.ArrayListUnmanaged(usize) = .empty,
selected: ?usize = null,
initialized: bool = false,

pub fn init(self: *CommandPaletteModel, alloc: std.mem.Allocator) void {
    self.* = .{
        .base_alloc = alloc,
        .arena = .init(alloc),
        .initialized = true,
    };
}

pub fn deinit(self: *CommandPaletteModel) void {
    if (!self.initialized) return;
    self.visible.deinit(self.base_alloc);
    self.arena.deinit();
    self.* = .{};
}

/// Clear all source entries while retaining the frequently rewritten visible
/// index allocation. Call immediately before populating a newly opened palette.
pub fn reset(self: *CommandPaletteModel) void {
    std.debug.assert(self.initialized);
    self.arena.deinit();
    self.arena = .init(self.base_alloc);
    self.entries = .empty;
    self.visible.clearRetainingCapacity();
    self.selected = null;
}

pub fn addCommand(
    self: *CommandPaletteModel,
    command: input.Command,
    shortcut: []const u8,
) !void {
    const alloc = self.arena.allocator();
    var action_text: std.Io.Writer.Allocating = .init(alloc);
    defer action_text.deinit();
    command.action.format(&action_text.writer) catch return error.OutOfMemory;
    const action_key = try action_text.toOwnedSlice();
    const title = try alloc.dupe(u8, command.title);
    const description = try alloc.dupe(u8, command.description);
    const shortcut_owned = try alloc.dupe(u8, shortcut);

    try self.entries.append(alloc, .{
        .title = title,
        .action_key = action_key,
        .description = description,
        .shortcut = shortcut_owned,
        .folded_title = try foldAlloc(alloc, title),
        .folded_action = try foldAlloc(alloc, action_key),
        .folded_description = try foldAlloc(alloc, description),
        .folded_initials = try initialsAlloc(alloc, title),
        .sort_key = 0,
        .payload = .{ .command = try command.action.clone(alloc) },
    });
}

pub fn addJump(
    self: *CommandPaletteModel,
    title_: []const u8,
    description_: []const u8,
    surface_address: usize,
) !void {
    const alloc = self.arena.allocator();
    const title = try alloc.dupe(u8, title_);
    const description = try alloc.dupe(u8, description_);
    try self.entries.append(alloc, .{
        .title = title,
        .action_key = "",
        .description = description,
        .shortcut = "",
        .folded_title = try foldAlloc(alloc, title),
        .folded_action = &.{},
        .folded_description = try foldAlloc(alloc, description),
        .folded_initials = try initialsAlloc(alloc, title),
        .sort_key = surface_address,
        .payload = .{ .jump = surface_address },
    });
}

/// Sort populated entries and expose the complete initial result set.
pub fn finish(self: *CommandPaletteModel) !void {
    std.mem.sortUnstable(Entry, self.entries.items, {}, lessThan);
    try self.filter("");
}

pub fn filter(self: *CommandPaletteModel, query_: []const u8) !void {
    const query = std.mem.trim(u8, query_, " \t\r\n");
    var folded: std.ArrayListUnmanaged(u21) = .empty;
    defer folded.deinit(self.base_alloc);
    try foldAppend(self.base_alloc, &folded, query);

    self.visible.clearRetainingCapacity();
    try self.visible.ensureTotalCapacity(self.base_alloc, self.entries.items.len);
    for (self.entries.items, 0..) |entry, index| {
        if (folded.items.len == 0 or matches(entry, folded.items)) {
            self.visible.appendAssumeCapacity(index);
        }
    }
    self.selected = if (self.visible.items.len > 0) 0 else null;
}

pub fn count(self: *const CommandPaletteModel) usize {
    return self.visible.items.len;
}

pub fn entryAt(
    self: *const CommandPaletteModel,
    visible_index: usize,
) ?*const Entry {
    if (visible_index >= self.visible.items.len) return null;
    return &self.entries.items[self.visible.items[visible_index]];
}

pub fn selectedEntry(self: *const CommandPaletteModel) ?*const Entry {
    return self.entryAt(self.selected orelse return null);
}

pub fn select(self: *CommandPaletteModel, visible_index: usize) bool {
    if (visible_index >= self.visible.items.len) return false;
    self.selected = visible_index;
    return true;
}

pub fn move(self: *CommandPaletteModel, direction: Direction) bool {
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
        contains(entry.folded_action, needle) or
        contains(entry.folded_description, needle) or
        std.mem.startsWith(u21, entry.folded_initials, needle);
}

fn contains(haystack: []const u21, needle: []const u21) bool {
    if (needle.len == 0) return true;
    return std.mem.indexOf(u21, haystack, needle) != null;
}

fn lessThan(_: void, lhs: Entry, rhs: Entry) bool {
    const common = @min(lhs.folded_title.len, rhs.folded_title.len);
    for (0..common) |index| {
        const left = normalizeSortCodepoint(lhs.folded_title[index]);
        const right = normalizeSortCodepoint(rhs.folded_title[index]);
        if (left != right) return left < right;
    }
    if (lhs.folded_title.len != rhs.folded_title.len) {
        return lhs.folded_title.len < rhs.folded_title.len;
    }
    if (lhs.sort_key != rhs.sort_key) return lhs.sort_key < rhs.sort_key;
    return std.mem.order(u8, lhs.action_key, rhs.action_key) == .lt;
}

fn normalizeSortCodepoint(codepoint: u21) u21 {
    return if (codepoint == ':') '\t' else codepoint;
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

fn initialsAlloc(alloc: std.mem.Allocator, text: []const u8) ![]const u21 {
    var result: std.ArrayListUnmanaged(u21) = .empty;
    errdefer result.deinit(alloc);
    const view = try std.unicode.Utf8View.init(text);
    var iterator = view.iterator();
    var word_start = true;
    while (iterator.nextCodepoint()) |codepoint| {
        if (isWordSeparator(codepoint)) {
            word_start = true;
            continue;
        }
        if (!word_start) continue;
        word_start = false;
        var fallback: [1]u21 = undefined;
        const mapping = uucode.get(.case_folding_full, codepoint).with(
            &fallback,
            codepoint,
        );
        try result.appendSlice(alloc, mapping);
    }
    return try result.toOwnedSlice(alloc);
}

fn isWordSeparator(codepoint: u21) bool {
    if (codepoint <= std.math.maxInt(u8) and
        std.ascii.isWhitespace(@intCast(codepoint))) return true;
    return switch (codepoint) {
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

test "CommandPaletteModel owns commands and action data" {
    const testing = std.testing;
    var model: CommandPaletteModel = .{};
    model.init(testing.allocator);
    defer model.deinit();

    const title = try testing.allocator.dupeZ(u8, "Owned command");
    defer testing.allocator.free(title);
    const description = try testing.allocator.dupeZ(u8, "Owned description");
    defer testing.allocator.free(description);
    const action_text = try testing.allocator.dupe(u8, "source text");
    defer testing.allocator.free(action_text);
    try model.addCommand(.{
        .title = title,
        .description = description,
        .action = .{ .text = action_text },
    }, "Ctrl+O");
    @memset(title, 'X');
    @memset(description, 'Y');
    @memset(action_text, 'Z');
    try model.finish();

    const entry = model.selectedEntry().?;
    try testing.expectEqualStrings("Owned command", entry.title);
    try testing.expectEqualStrings("Owned description", entry.description);
    try testing.expectEqualStrings("Ctrl+O", entry.shortcut);
    try testing.expectEqualStrings("source text", entry.payload.command.text);
}

test "CommandPaletteModel filters Unicode fields and title initials" {
    const testing = std.testing;
    var model: CommandPaletteModel = .{};
    model.init(testing.allocator);
    defer model.deinit();

    try model.addJump("Straße öffnen", "Unicode description", 3);
    try model.addJump("Focus Split: Right", "Move focus", 2);
    try model.addJump("Reload Config", "Read settings again", 1);
    try model.finish();
    try testing.expectEqual(@as(usize, 3), model.count());

    try model.filter("STRASSE");
    try testing.expectEqual(@as(usize, 1), model.count());
    try testing.expectEqualStrings("Straße öffnen", model.selectedEntry().?.title);

    try model.filter("fsr");
    try testing.expectEqual(@as(usize, 1), model.count());
    try testing.expectEqualStrings("Focus Split: Right", model.selectedEntry().?.title);

    try model.filter("settings again");
    try testing.expectEqual(@as(usize, 1), model.count());
    try testing.expectEqualStrings("Reload Config", model.selectedEntry().?.title);

    try model.filter("missing");
    try testing.expectEqual(@as(usize, 0), model.count());
    try testing.expectEqual(@as(?usize, null), model.selected);
    try testing.expect(!model.move(.down));
}

test "CommandPaletteModel sorts colon titles and wraps selection" {
    const testing = std.testing;
    var model: CommandPaletteModel = .{};
    model.init(testing.allocator);
    defer model.deinit();

    try model.addJump("Foo Bar:", "", 4);
    try model.addJump("Foo:", "", 3);
    try model.addJump("Foo: Two", "", 2);
    try model.addJump("Foo: One", "", 1);
    try model.finish();

    try testing.expectEqualStrings("Foo:", model.entryAt(0).?.title);
    try testing.expectEqualStrings("Foo: One", model.entryAt(1).?.title);
    try testing.expectEqualStrings("Foo: Two", model.entryAt(2).?.title);
    try testing.expectEqualStrings("Foo Bar:", model.entryAt(3).?.title);
    try testing.expectEqual(@as(?usize, 0), model.selected);
    try testing.expect(model.move(.up));
    try testing.expectEqual(@as(?usize, 3), model.selected);
    try testing.expect(model.move(.down));
    try testing.expectEqual(@as(?usize, 0), model.selected);
    try testing.expect(model.select(2));
    try testing.expectEqualStrings("Foo: Two", model.selectedEntry().?.title);

    model.reset();
    try testing.expectEqual(@as(usize, 0), model.count());
    try testing.expectEqual(@as(usize, 0), model.entries.items.len);
}
