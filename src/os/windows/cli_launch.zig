//! Lightweight top-level CLI classification shared by the Windows console
//! launcher and GUI-side console attachment. This intentionally does not
//! import the full CLI action graph so the launcher remains a small binary.

const std = @import("std");

/// Mirror Ghostty's top-level action detection closely enough to decide
/// whether a Windows invocation needs synchronous console semantics. Invalid
/// and duplicate `+` actions count too, so the real CLI can print its error and
/// propagate a non-zero status.
pub fn isCliInvocation(args: []const []const u8) bool {
    var pending_action = false;
    var help_fallback = false;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-e")) {
            if (!pending_action) return false;
            continue;
        }
        if (std.mem.eql(u8, arg, "--version")) return true;
        if (std.mem.eql(u8, arg, "--help") or
            std.mem.eql(u8, arg, "-h"))
        {
            help_fallback = true;
            continue;
        }
        if (arg.len > 0 and arg[0] == '+') pending_action = true;
    }

    return pending_action or help_fallback;
}

test "Windows console behavior follows top-level CLI action detection" {
    const testing = std.testing;
    const cases = [_]struct {
        args: []const []const u8,
        expected: bool,
    }{
        .{ .args = &.{}, .expected = false },
        .{ .args = &.{"+version"}, .expected = true },
        .{ .args = &.{"+list-fonts"}, .expected = true },
        .{ .args = &.{"+invalid"}, .expected = true },
        .{ .args = &.{"+"}, .expected = true },
        .{ .args = &.{"--version"}, .expected = true },
        .{ .args = &.{"--help"}, .expected = true },
        .{ .args = &.{"-h"}, .expected = true },
        .{ .args = &.{ "+version", "-e", "+version" }, .expected = true },
        .{ .args = &.{"--font-size=14"}, .expected = false },
        .{ .args = &.{ "-e", "+version" }, .expected = false },
        .{ .args = &.{ "--help", "-e", "+version" }, .expected = false },
        .{ .args = &.{ "-e", "cmd.exe", "+argument" }, .expected = false },
    };

    for (cases) |case| {
        try testing.expectEqual(case.expected, isCliInvocation(case.args));
    }
}
