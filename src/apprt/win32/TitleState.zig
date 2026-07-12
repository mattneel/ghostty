//! Allocator-owned title state for a native Win32 surface.

const TitleState = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

alloc: Allocator,
raw_title: ?[:0]u8 = null,
surface_override: ?[:0]u8 = null,

pub fn init(alloc: Allocator) TitleState {
    return .{ .alloc = alloc };
}

pub fn deinit(self: *TitleState) void {
    if (self.surface_override) |title| self.alloc.free(title);
    if (self.raw_title) |title| self.alloc.free(title);
    self.* = .init(self.alloc);
}

/// Replace the terminal/config title. The input is borrowed, so the
/// replacement is allocated before the previous value is released.
pub fn setRaw(self: *TitleState, title: []const u8) Allocator.Error!void {
    const replacement = try self.alloc.dupeZ(u8, title);
    errdefer self.alloc.free(replacement);

    if (self.raw_title) |previous| self.alloc.free(previous);
    self.raw_title = replacement;
}

/// Replace the frontend-owned surface override. Null and empty values clear
/// the override; nonempty values, including whitespace-only values, are copied.
pub fn setOverride(
    self: *TitleState,
    title: ?[]const u8,
) Allocator.Error!void {
    const value = title orelse {
        self.clearOverride();
        return;
    };
    if (value.len == 0) {
        self.clearOverride();
        return;
    }

    const replacement = try self.alloc.dupeZ(u8, value);
    errdefer self.alloc.free(replacement);

    if (self.surface_override) |previous| self.alloc.free(previous);
    self.surface_override = replacement;
}

pub fn clearOverride(self: *TitleState) void {
    if (self.surface_override) |title| self.alloc.free(title);
    self.surface_override = null;
}

/// The raw title is intentionally distinct from the frontend override because
/// terminal title-report queries must not expose frontend-only presentation.
pub fn raw(self: *const TitleState) ?[:0]const u8 {
    return self.raw_title;
}

pub fn override(self: *const TitleState) ?[:0]const u8 {
    return self.surface_override;
}

pub fn effective(self: *const TitleState) ?[:0]const u8 {
    return self.surface_override orelse self.raw_title;
}

test "TitleState owns raw and override title precedence" {
    const testing = std.testing;
    var state: TitleState = .init(testing.allocator);
    defer state.deinit();

    try testing.expectEqual(@as(?[:0]const u8, null), state.raw());
    try testing.expectEqual(@as(?[:0]const u8, null), state.effective());

    var raw_input = [_]u8{ 's', 'h', 'e', 'l', 'l' };
    try state.setRaw(&raw_input);
    @memset(&raw_input, 'x');
    try testing.expectEqualStrings("shell", state.raw().?);
    try testing.expectEqualStrings("shell", state.effective().?);

    var title_override = [_]u8{ 'b', 'u', 'i', 'l', 'd' };
    try state.setOverride(&title_override);
    @memset(&title_override, 'x');
    try testing.expectEqualStrings("shell", state.raw().?);
    try testing.expectEqualStrings("build", state.override().?);
    try testing.expectEqualStrings("build", state.effective().?);

    try state.setRaw("editor");
    try testing.expectEqualStrings("editor", state.raw().?);
    try testing.expectEqualStrings("build", state.effective().?);
}

test "TitleState clears empty override and preserves whitespace" {
    const testing = std.testing;
    var state: TitleState = .init(testing.allocator);
    defer state.deinit();

    try state.setRaw("");
    try testing.expectEqualStrings("", state.raw().?);

    try state.setOverride("   ");
    try testing.expectEqualStrings("   ", state.effective().?);

    try state.setOverride("");
    try testing.expectEqual(@as(?[:0]const u8, null), state.override());
    try testing.expectEqualStrings("", state.effective().?);

    try state.setOverride("temporary");
    try state.setOverride(null);
    state.clearOverride();
    try testing.expectEqualStrings("", state.effective().?);
}

test "TitleState replacement failure preserves valid state" {
    const testing = std.testing;
    var state: TitleState = .init(testing.allocator);
    defer state.deinit();

    try state.setRaw("raw");
    try state.setOverride("override");

    var failing = testing.FailingAllocator.init(
        testing.allocator,
        .{ .fail_index = 0 },
    );
    state.alloc = failing.allocator();
    try testing.expectError(error.OutOfMemory, state.setRaw("replacement"));
    try testing.expectEqualStrings("raw", state.raw().?);
    try testing.expectEqualStrings("override", state.effective().?);

    var failing_override = testing.FailingAllocator.init(
        testing.allocator,
        .{ .fail_index = 0 },
    );
    state.alloc = failing_override.allocator();
    try testing.expectError(
        error.OutOfMemory,
        state.setOverride("replacement"),
    );
    try testing.expectEqualStrings("override", state.effective().?);

    // The existing allocations came from testing.allocator, so restore their
    // allocator before deferred teardown.
    state.alloc = testing.allocator;
}

test "TitleState replacement and teardown are idempotent" {
    const testing = std.testing;
    var state: TitleState = .init(testing.allocator);

    try state.setRaw("first");
    try state.setRaw("second");
    try state.setOverride("one");
    try state.setOverride("two");
    state.clearOverride();
    state.clearOverride();
    state.deinit();
    state.deinit();
}
