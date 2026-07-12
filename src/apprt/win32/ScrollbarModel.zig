//! Pure mapping between Ghostty row scroll state and Win32 SCROLLINFO values.

const std = @import("std");

pub const State = struct {
    total: usize = 0,
    offset: usize = 0,
    len: usize = 0,

    pub const zero: State = .{};
};

pub const Native = struct {
    minimum: i32 = 0,
    maximum: i32 = 0,
    page: u32 = 1,
    position: i32 = 0,

    pub fn maxPosition(self: Native) i32 {
        return @intCast(@max(
            @as(i64, self.minimum),
            @as(i64, self.maximum) - @as(i64, self.page) + 1,
        ));
    }
};

pub const Command = union(enum) {
    line_up,
    line_down,
    page_up,
    page_down,
    top,
    bottom,
    thumb: i32,
};

state: State = .zero,

pub fn set(self: *@This(), raw: State) void {
    const len = @min(raw.len, raw.total);
    const max_offset = raw.total - len;
    self.state = .{
        .total = raw.total,
        .offset = @min(raw.offset, max_offset),
        .len = len,
    };
}

pub fn maxOffset(self: @This()) usize {
    return self.state.total - self.state.len;
}

pub fn isScrollable(self: @This()) bool {
    return self.state.len > 0 and self.state.total > self.state.len;
}

pub fn native(self: @This()) Native {
    if (self.state.total == 0) return .{};

    const capacity = @min(self.state.total, native_capacity);
    const maximum: i32 = @intCast(capacity - 1);
    const page_usize = if (self.state.total <= native_capacity and
        self.state.len > 0)
        self.state.len
    else
        @max(1, scaleRound(self.state.len, capacity, self.state.total));
    const page: u32 = @intCast(@min(page_usize, capacity));
    const max_native = capacity - page;
    return .{
        .minimum = 0,
        .maximum = maximum,
        .page = page,
        .position = @intCast(scaleRound(
            self.state.offset,
            max_native,
            self.maxOffset(),
        )),
    };
}

pub fn rowToNative(self: @This(), row_: usize) i32 {
    const info = self.native();
    const max_native: usize = @intCast(info.maxPosition());
    return @intCast(scaleRound(
        @min(row_, self.maxOffset()),
        max_native,
        self.maxOffset(),
    ));
}

pub fn nativeToRow(self: @This(), position_: i32) usize {
    const info = self.native();
    const position = std.math.clamp(
        position_,
        info.minimum,
        info.maxPosition(),
    );
    return scaleRound(
        @intCast(position - info.minimum),
        self.maxOffset(),
        @intCast(info.maxPosition() - info.minimum),
    );
}

pub fn target(self: @This(), command: Command) usize {
    const current = self.state.offset;
    const maximum = self.maxOffset();
    return switch (command) {
        .line_up => current -| 1,
        .line_down => @min(current +| 1, maximum),
        .page_up => current -| self.state.len,
        .page_down => @min(current +| self.state.len, maximum),
        .top => 0,
        .bottom => maximum,
        .thumb => |position| self.nativeToRow(position),
    };
}

pub fn setOffset(self: *@This(), offset: usize) void {
    self.state.offset = @min(offset, self.maxOffset());
}

const native_capacity: usize = @as(usize, @intCast(std.math.maxInt(i32))) + 1;

fn scaleRound(value: usize, target_max: usize, source_max: usize) usize {
    if (value == 0 or target_max == 0 or source_max == 0) return 0;
    const numerator = @as(u128, value) * target_max + source_max / 2;
    return @intCast(numerator / source_max);
}

test "ScrollbarModel clamps malformed terminal state" {
    const testing = std.testing;
    var model: @This() = .{};
    model.set(.{ .total = 10, .offset = 99, .len = 12 });
    try testing.expectEqual(State{ .total = 10, .offset = 0, .len = 10 }, model.state);
    try testing.expect(!model.isScrollable());

    model.set(.{ .total = 100, .offset = 99, .len = 20 });
    try testing.expectEqual(@as(usize, 80), model.state.offset);
    try testing.expectEqual(@as(usize, 80), model.maxOffset());
}

test "ScrollbarModel ordinary ranges round trip every row exactly" {
    const testing = std.testing;
    var model: @This() = .{};
    for (0..81) |row| {
        model.set(.{ .total = 100, .offset = row, .len = 20 });
        const info = model.native();
        try testing.expectEqual(@as(i32, 99), info.maximum);
        try testing.expectEqual(@as(u32, 20), info.page);
        try testing.expectEqual(@as(i32, @intCast(row)), info.position);
        try testing.expectEqual(row, model.nativeToRow(info.position));
    }
}

test "ScrollbarModel huge ranges preserve endpoints without overflow" {
    if (@bitSizeOf(usize) <= 32) return;
    const testing = std.testing;
    const total: usize = @as(usize, @intCast(std.math.maxInt(i32))) + 50_000;
    const len: usize = 50;
    var model: @This() = .{};
    model.set(.{ .total = total, .offset = 0, .len = len });
    const info = model.native();
    try testing.expectEqual(std.math.maxInt(i32), info.maximum);
    try testing.expectEqual(@as(i32, 0), model.rowToNative(0));
    try testing.expectEqual(@as(usize, 0), model.nativeToRow(0));

    const bottom = total - len;
    try testing.expectEqual(info.maxPosition(), model.rowToNative(bottom));
    try testing.expectEqual(bottom, model.nativeToRow(info.maxPosition()));

    const middle = bottom / 2;
    const round_trip = model.nativeToRow(model.rowToNative(middle));
    try testing.expect(@abs(@as(i128, round_trip) - @as(i128, middle)) <= 1);
}

test "ScrollbarModel maps every native scroll command" {
    const testing = std.testing;
    var model: @This() = .{};
    model.set(.{ .total = 100, .offset = 40, .len = 20 });
    try testing.expectEqual(@as(usize, 39), model.target(.line_up));
    try testing.expectEqual(@as(usize, 41), model.target(.line_down));
    try testing.expectEqual(@as(usize, 20), model.target(.page_up));
    try testing.expectEqual(@as(usize, 60), model.target(.page_down));
    try testing.expectEqual(@as(usize, 0), model.target(.top));
    try testing.expectEqual(@as(usize, 80), model.target(.bottom));
    try testing.expectEqual(@as(usize, 17), model.target(.{ .thumb = 17 }));

    model.setOffset(0);
    try testing.expectEqual(@as(usize, 0), model.target(.line_up));
    try testing.expectEqual(@as(usize, 0), model.target(.page_up));
    model.setOffset(model.maxOffset());
    try testing.expectEqual(model.maxOffset(), model.target(.line_down));
    try testing.expectEqual(model.maxOffset(), model.target(.page_down));
}
