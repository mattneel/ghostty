//! Stable tab ordering and selection independent of Win32 UI state.

const std = @import("std");

pub const Selection = union(enum) {
    previous,
    next,
    last,
    /// User-facing tab number. This is intentionally one-based to match the
    /// established GTK runtime behavior for `goto_tab`.
    number: usize,
};

pub const CloseMode = enum {
    this,
    other,
    right,
};

pub fn Model(comptime Item: type) type {
    return struct {
        const Self = @This();

        items: std.ArrayListUnmanaged(Item) = .empty,
        active_index: ?usize = null,

        pub const Removal = struct {
            item: Item,
            was_active: bool,
        };

        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            self.items.deinit(alloc);
            self.* = .{};
        }

        pub fn count(self: *const Self) usize {
            return self.items.items.len;
        }

        pub fn slice(self: *const Self) []const Item {
            return self.items.items;
        }

        pub fn activeIndex(self: *const Self) ?usize {
            return self.active_index;
        }

        pub fn active(self: *const Self) ?Item {
            const index = self.active_index orelse return null;
            return self.items.items[index];
        }

        pub fn indexOf(self: *const Self, item: Item) ?usize {
            for (self.items.items, 0..) |candidate, index| {
                if (candidate == item) return index;
            }
            return null;
        }

        pub fn insert(
            self: *Self,
            alloc: std.mem.Allocator,
            requested_index: usize,
            item: Item,
            select_new: bool,
        ) !usize {
            const previous_active = self.active();
            const index = @min(requested_index, self.items.items.len);
            try self.items.insert(alloc, index, item);

            if (select_new or previous_active == null) {
                self.active_index = index;
            } else {
                self.active_index = self.indexOf(previous_active.?).?;
            }
            return index;
        }

        pub fn selectIndex(self: *Self, index: usize) bool {
            if (index >= self.items.items.len or self.active_index == index)
                return false;
            self.active_index = index;
            return true;
        }

        pub fn select(self: *Self, selection: Selection) bool {
            const count_ = self.items.items.len;
            if (count_ == 0) return false;
            const current = self.active_index orelse 0;
            const destination = switch (selection) {
                .previous => if (current == 0) count_ - 1 else current - 1,
                .next => if (current + 1 == count_) 0 else current + 1,
                .last => count_ - 1,
                .number => |number| if (number == 0)
                    return false
                else
                    @min(number - 1, count_ - 1),
            };
            return self.selectIndex(destination);
        }

        /// Move an item cyclically while preserving active item identity.
        pub fn move(self: *Self, item: Item, amount: isize) bool {
            const count_ = self.items.items.len;
            if (count_ < 2) return false;
            const source = self.indexOf(item) orelse return false;
            const signed_count = std.math.cast(isize, count_) orelse return false;
            const offset = @mod(amount, signed_count);
            if (offset == 0) return false;
            const destination: usize = @intCast(@mod(
                @as(isize, @intCast(source)) + offset,
                signed_count,
            ));
            if (destination == source) return false;

            const active_item = self.active().?;
            if (destination > source) {
                std.mem.copyForwards(
                    Item,
                    self.items.items[source..destination],
                    self.items.items[source + 1 .. destination + 1],
                );
            } else {
                std.mem.copyBackwards(
                    Item,
                    self.items.items[destination + 1 .. source + 1],
                    self.items.items[destination..source],
                );
            }
            self.items.items[destination] = item;
            self.active_index = self.indexOf(active_item).?;
            return true;
        }

        pub fn remove(self: *Self, item: Item) ?Removal {
            const index = self.indexOf(item) orelse return null;
            const active_item = self.active();
            const was_active = active_item != null and active_item.? == item;
            const removed = self.items.orderedRemove(index);

            if (self.items.items.len == 0) {
                self.active_index = null;
            } else if (was_active) {
                // Prefer the item that shifted into the removed position. When
                // the last item was removed, select the new last item.
                self.active_index = @min(index, self.items.items.len - 1);
            } else {
                self.active_index = self.indexOf(active_item.?).?;
            }
            return .{ .item = removed, .was_active = was_active };
        }

        /// Return a stable snapshot of items affected by a close action. The
        /// caller owns the returned slice, but never the pointed-to items.
        pub fn closeTargets(
            self: *const Self,
            alloc: std.mem.Allocator,
            item: Item,
            mode: CloseMode,
        ) ![]Item {
            const index = self.indexOf(item) orelse return alloc.alloc(Item, 0);
            const capacity = switch (mode) {
                .this => 1,
                .other => self.items.items.len - 1,
                .right => self.items.items.len - index - 1,
            };
            const result = try alloc.alloc(Item, capacity);
            switch (mode) {
                .this => result[0] = item,
                .other => {
                    var destination: usize = 0;
                    for (self.items.items) |candidate| {
                        if (candidate == item) continue;
                        result[destination] = candidate;
                        destination += 1;
                    }
                },
                .right => @memcpy(result, self.items.items[index + 1 ..]),
            }
            return result;
        }
    };
}

const TestModel = Model(*const u8);

fn insertAll(model: *TestModel, values: []const u8) !void {
    for (values) |*value| {
        _ = try model.insert(std.testing.allocator, model.count(), value, false);
    }
}

fn expectOrder(model: *const TestModel, expected: []const u8) !void {
    try std.testing.expectEqual(expected.len, model.count());
    for (model.slice(), expected) |actual, value| {
        try std.testing.expectEqual(value, actual.*);
    }
}

test "TabModel insertion preserves stable identity and selection" {
    const values = [_]u8{ 1, 2, 3 };
    var model: TestModel = .{};
    defer model.deinit(std.testing.allocator);

    _ = try model.insert(std.testing.allocator, 0, &values[0], true);
    _ = try model.insert(std.testing.allocator, 1, &values[2], false);
    _ = try model.insert(std.testing.allocator, 1, &values[1], true);

    try expectOrder(&model, &.{ 1, 2, 3 });
    try std.testing.expectEqual(&values[1], model.active().?);
    try std.testing.expectEqual(@as(usize, 1), model.activeIndex().?);
}

test "TabModel selection matches GTK goto semantics" {
    const values = [_]u8{ 1, 2, 3 };
    var model: TestModel = .{};
    defer model.deinit(std.testing.allocator);
    try insertAll(&model, &values);

    try std.testing.expect(model.select(.previous));
    try std.testing.expectEqual(@as(usize, 2), model.activeIndex().?);
    try std.testing.expect(model.select(.next));
    try std.testing.expectEqual(@as(usize, 0), model.activeIndex().?);
    try std.testing.expect(model.select(.last));
    try std.testing.expectEqual(@as(usize, 2), model.activeIndex().?);
    try std.testing.expect(model.select(.{ .number = 2 }));
    try std.testing.expectEqual(@as(usize, 1), model.activeIndex().?);
    try std.testing.expect(model.select(.{ .number = 99 }));
    try std.testing.expectEqual(@as(usize, 2), model.activeIndex().?);
    try std.testing.expect(!model.select(.{ .number = 0 }));
    try std.testing.expect(!model.select(.last));
}

test "TabModel movement wraps both directions and keeps active identity" {
    const values = [_]u8{ 1, 2, 3, 4 };
    var model: TestModel = .{};
    defer model.deinit(std.testing.allocator);
    try insertAll(&model, &values);
    _ = model.selectIndex(1);

    try std.testing.expect(model.move(&values[0], -1));
    try expectOrder(&model, &.{ 2, 3, 4, 1 });
    try std.testing.expectEqual(&values[1], model.active().?);

    try std.testing.expect(model.move(&values[1], 6));
    try expectOrder(&model, &.{ 3, 4, 2, 1 });
    try std.testing.expectEqual(&values[1], model.active().?);

    try std.testing.expect(model.move(&values[1], -5));
    try expectOrder(&model, &.{ 3, 2, 4, 1 });
    try std.testing.expect(!model.move(&values[1], 4));
}

test "TabModel removal selects a valid successor" {
    const values = [_]u8{ 1, 2, 3, 4 };
    var model: TestModel = .{};
    defer model.deinit(std.testing.allocator);
    try insertAll(&model, &values);

    _ = model.selectIndex(1);
    try std.testing.expect(model.remove(&values[1]).?.was_active);
    try expectOrder(&model, &.{ 1, 3, 4 });
    try std.testing.expectEqual(&values[2], model.active().?);

    _ = model.selectIndex(2);
    try std.testing.expect(model.remove(&values[3]).?.was_active);
    try std.testing.expectEqual(&values[2], model.active().?);

    try std.testing.expect(!model.remove(&values[0]).?.was_active);
    try std.testing.expectEqual(&values[2], model.active().?);
    try std.testing.expect(model.remove(&values[2]).?.was_active);
    try std.testing.expectEqual(@as(?usize, null), model.activeIndex());
}

test "TabModel close target snapshots are ordered" {
    const values = [_]u8{ 1, 2, 3, 4 };
    var model: TestModel = .{};
    defer model.deinit(std.testing.allocator);
    try insertAll(&model, &values);

    const this = try model.closeTargets(std.testing.allocator, &values[1], .this);
    defer std.testing.allocator.free(this);
    try std.testing.expectEqualSlices(*const u8, &.{&values[1]}, this);

    const other = try model.closeTargets(std.testing.allocator, &values[1], .other);
    defer std.testing.allocator.free(other);
    try std.testing.expectEqualSlices(
        *const u8,
        &.{ &values[0], &values[2], &values[3] },
        other,
    );

    const right = try model.closeTargets(std.testing.allocator, &values[1], .right);
    defer std.testing.allocator.free(right);
    try std.testing.expectEqualSlices(
        *const u8,
        &.{ &values[2], &values[3] },
        right,
    );
}

test "TabModel close snapshots remain valid while siblings are removed" {
    const values = [_]u8{ 1, 2, 3, 4 };
    var model: TestModel = .{};
    defer model.deinit(std.testing.allocator);
    try insertAll(&model, &values);
    _ = model.selectIndex(1);

    const targets = try model.closeTargets(
        std.testing.allocator,
        &values[1],
        .other,
    );
    defer std.testing.allocator.free(targets);
    for (targets) |target| _ = model.remove(target).?;

    try expectOrder(&model, &.{2});
    try std.testing.expectEqual(&values[1], model.active().?);
}

test "TabModel minimum signed movement does not overflow" {
    const values = [_]u8{ 1, 2, 3 };
    var model: TestModel = .{};
    defer model.deinit(std.testing.allocator);
    try insertAll(&model, &values);

    try std.testing.expect(model.move(&values[0], std.math.minInt(isize)));
    try expectOrder(&model, &.{ 2, 1, 3 });
    try std.testing.expectEqual(&values[0], model.active().?);
}

test "TabModel one item operations are no-ops" {
    const value: u8 = 1;
    var model: TestModel = .{};
    defer model.deinit(std.testing.allocator);
    _ = try model.insert(std.testing.allocator, 0, &value, true);

    try std.testing.expect(!model.select(.previous));
    try std.testing.expect(!model.select(.next));
    try std.testing.expect(!model.move(&value, std.math.minInt(isize)));
}
