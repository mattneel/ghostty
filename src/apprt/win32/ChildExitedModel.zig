//! Pure presentation model for Win32 child-process exit status.

const ChildExitedModel = @This();

const std = @import("std");
const apprt = @import("../../apprt.zig");

pub const Level = enum { success, failure };
pub const Info = apprt.surface.Message.ChildExited;

info: ?Info = null,

pub fn set(self: *ChildExitedModel, info: Info) void {
    self.info = info;
}

pub fn clear(self: *ChildExitedModel) void {
    self.info = null;
}

pub fn level(self: *const ChildExitedModel) ?Level {
    const info = self.info orelse return null;
    return if (info.exit_code == 0) .success else .failure;
}

/// Write the complete accessible banner text. Returns whether exit state exists.
pub fn format(
    self: *const ChildExitedModel,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!bool {
    const info = self.info orelse return false;
    if (info.exit_code == 0) {
        try writer.writeAll(
            "Command succeeded. Press any key to close the terminal.",
        );
        return true;
    }

    try writer.writeAll("Command failed with exit code ");
    try formatExitCode(writer, info.exit_code);
    try writer.writeAll(" after ");
    try formatRuntime(writer, info.runtime_ms);
    try writer.writeAll(". Press any key to close the terminal.");
    return true;
}

pub fn formatExitCode(
    writer: *std.Io.Writer,
    exit_code: u32,
) std.Io.Writer.Error!void {
    if (exit_code & 0x8000_0000 != 0) {
        try writer.print("0x{X:0>8}", .{exit_code});
    } else {
        try writer.print("{d}", .{exit_code});
    }
}

pub fn formatRuntime(
    writer: *std.Io.Writer,
    runtime_ms: u64,
) std.Io.Writer.Error!void {
    if (runtime_ms < std.time.ms_per_s) {
        try writer.print("{d} ms", .{runtime_ms});
        return;
    }

    try writer.print("{d}.{d:0>3} s", .{
        runtime_ms / std.time.ms_per_s,
        runtime_ms % std.time.ms_per_s,
    });
}

test "ChildExitedModel owns value state and clears idempotently" {
    const testing = std.testing;
    var model: ChildExitedModel = .{};

    try testing.expectEqual(@as(?Level, null), model.level());
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try testing.expect(!try model.format(&text.writer));

    model.set(.{ .exit_code = 0, .runtime_ms = 12 });
    try testing.expectEqual(Level.success, model.level().?);
    try testing.expect(try model.format(&text.writer));
    try testing.expectEqualStrings(
        "Command succeeded. Press any key to close the terminal.",
        text.written(),
    );

    model.set(.{ .exit_code = 7, .runtime_ms = 1234 });
    try testing.expectEqual(Level.failure, model.level().?);
    text.clearRetainingCapacity();
    try testing.expect(try model.format(&text.writer));
    try testing.expectEqualStrings(
        "Command failed with exit code 7 after 1.234 s. " ++
            "Press any key to close the terminal.",
        text.written(),
    );

    model.clear();
    model.clear();
    try testing.expectEqual(@as(?Level, null), model.level());
}

test "ChildExitedModel formats runtime boundaries" {
    const testing = std.testing;
    const cases = [_]struct { runtime_ms: u64, expected: []const u8 }{
        .{ .runtime_ms = 0, .expected = "0 ms" },
        .{ .runtime_ms = 1, .expected = "1 ms" },
        .{ .runtime_ms = 999, .expected = "999 ms" },
        .{ .runtime_ms = 1000, .expected = "1.000 s" },
        .{ .runtime_ms = 61_007, .expected = "61.007 s" },
        .{
            .runtime_ms = std.math.maxInt(u64),
            .expected = "18446744073709551.615 s",
        },
    };

    for (cases) |case| {
        var text: std.Io.Writer.Allocating = .init(testing.allocator);
        defer text.deinit();
        try formatRuntime(&text.writer, case.runtime_ms);
        try testing.expectEqualStrings(case.expected, text.written());
    }
}

test "ChildExitedModel formats ordinary and Windows status exit codes" {
    const testing = std.testing;
    const cases = [_]struct { exit_code: u32, expected: []const u8 }{
        .{ .exit_code = 0, .expected = "0" },
        .{ .exit_code = 1, .expected = "1" },
        .{ .exit_code = 0x7fff_ffff, .expected = "2147483647" },
        .{ .exit_code = 0x8000_0000, .expected = "0x80000000" },
        .{ .exit_code = 0xc000_0005, .expected = "0xC0000005" },
        .{ .exit_code = std.math.maxInt(u32), .expected = "0xFFFFFFFF" },
    };

    for (cases) |case| {
        var text: std.Io.Writer.Allocating = .init(testing.allocator);
        defer text.deinit();
        try formatExitCode(&text.writer, case.exit_code);
        try testing.expectEqualStrings(case.expected, text.written());
    }
}

test "ChildExitedModel propagates writer failure" {
    const testing = std.testing;
    var model: ChildExitedModel = .{};
    model.set(.{ .exit_code = 1, .runtime_ms = 1 });
    var storage: [1]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&storage);
    try testing.expectError(error.WriteFailed, model.format(&writer));
}
