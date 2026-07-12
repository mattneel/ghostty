//! Allocator-owned presentation state for key tables and pending sequences.

const KeyStateModel = @This();

const std = @import("std");

tables: std.ArrayListUnmanaged([]u8) = .empty,
sequence: std.ArrayListUnmanaged([]u8) = .empty,

pub fn deinit(self: *KeyStateModel, alloc: std.mem.Allocator) void {
    self.clearTables(alloc);
    self.clearSequence(alloc);
    self.* = .{};
}

pub fn activateTable(
    self: *KeyStateModel,
    alloc: std.mem.Allocator,
    name: []const u8,
) std.mem.Allocator.Error!void {
    const owned = try alloc.dupe(u8, name);
    errdefer alloc.free(owned);
    try self.tables.append(alloc, owned);
}

pub fn deactivateTable(self: *KeyStateModel, alloc: std.mem.Allocator) void {
    const name = self.tables.pop() orelse return;
    alloc.free(name);
}

pub fn deactivateAllTables(
    self: *KeyStateModel,
    alloc: std.mem.Allocator,
) void {
    self.clearTables(alloc);
}

pub fn appendSequence(
    self: *KeyStateModel,
    alloc: std.mem.Allocator,
    label: []const u8,
) std.mem.Allocator.Error!void {
    const owned = try alloc.dupe(u8, label);
    errdefer alloc.free(owned);
    try self.sequence.append(alloc, owned);
}

pub fn endSequence(self: *KeyStateModel, alloc: std.mem.Allocator) void {
    self.clearSequence(alloc);
}

pub fn hasState(self: *const KeyStateModel) bool {
    return self.tables.items.len > 0 or self.sequence.items.len > 0;
}

/// Write the full accessible indicator text. Returns whether any state exists.
pub fn format(
    self: *const KeyStateModel,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!bool {
    if (!self.hasState()) return false;

    if (self.tables.items.len > 0) {
        try writer.writeAll("Key table: ");
        for (self.tables.items, 0..) |name, index| {
            if (index > 0) try writer.writeAll(" > ");
            try writer.writeAll(name);
        }
    }

    if (self.tables.items.len > 0 and self.sequence.items.len > 0) {
        try writer.writeAll("  |  ");
    }

    if (self.sequence.items.len > 0) {
        try writer.writeAll("Key sequence: ");
        for (self.sequence.items, 0..) |label, index| {
            if (index > 0) try writer.writeByte(' ');
            try writer.writeAll(label);
        }
        try writer.writeAll(" …");
    }

    return true;
}

fn clearTables(self: *KeyStateModel, alloc: std.mem.Allocator) void {
    for (self.tables.items) |name| alloc.free(name);
    self.tables.clearAndFree(alloc);
}

fn clearSequence(self: *KeyStateModel, alloc: std.mem.Allocator) void {
    for (self.sequence.items) |label| alloc.free(label);
    self.sequence.clearAndFree(alloc);
}

test "KeyStateModel owns table and sequence inputs" {
    const testing = std.testing;
    var model: KeyStateModel = .{};
    defer model.deinit(testing.allocator);

    var table = [_]u8{ 'r', 'e', 's', 'i', 'z', 'e' };
    var trigger = [_]u8{ 'C', 't', 'r', 'l', '+', 'W' };
    try model.activateTable(testing.allocator, &table);
    try model.appendSequence(testing.allocator, &trigger);
    table[0] = 'X';
    trigger[0] = 'Y';

    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try testing.expect(try model.format(&text.writer));
    try testing.expectEqualStrings(
        "Key table: resize  |  Key sequence: Ctrl+W …",
        text.written(),
    );
}

test "KeyStateModel preserves stack order and idempotent clears" {
    const testing = std.testing;
    var model: KeyStateModel = .{};
    defer model.deinit(testing.allocator);

    model.deactivateTable(testing.allocator);
    model.endSequence(testing.allocator);
    model.deactivateAllTables(testing.allocator);
    try testing.expect(!model.hasState());

    try model.activateTable(testing.allocator, "leader");
    try model.activateTable(testing.allocator, "resize");
    try model.appendSequence(testing.allocator, "Ctrl+W");
    try model.appendSequence(testing.allocator, "K");

    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try testing.expect(try model.format(&text.writer));
    try testing.expectEqualStrings(
        "Key table: leader > resize  |  Key sequence: Ctrl+W K …",
        text.written(),
    );

    model.deactivateTable(testing.allocator);
    model.endSequence(testing.allocator);
    text.clearRetainingCapacity();
    try testing.expect(try model.format(&text.writer));
    try testing.expectEqualStrings("Key table: leader", text.written());

    model.deactivateAllTables(testing.allocator);
    model.deactivateAllTables(testing.allocator);
    try testing.expect(!model.hasState());
}
