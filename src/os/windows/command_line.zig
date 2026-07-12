//! Parse and serialize Windows command lines using the modern Microsoft C
//! runtime rules implemented by Zig's standard library.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const ParseError = Allocator.Error || error{
    EmptyCommand,
    InvalidUtf8,
};

pub const SerializeError = Allocator.Error || error{InvalidArg0};

/// Parse one user-configured Windows command line into argv. The caller owns
/// the returned slice and every argument in it.
pub fn parse(alloc: Allocator, input: []const u8) ParseError![][:0]const u8 {
    const trimmed = std.mem.trim(u8, input, " \t");
    if (trimmed.len == 0) return error.EmptyCommand;

    const command_w = std.unicode.utf8ToUtf16LeAllocZ(alloc, trimmed) catch |err| switch (err) {
        error.InvalidUtf8 => return error.InvalidUtf8,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer alloc.free(command_w);

    var iterator = try std.process.ArgIteratorWindows.init(alloc, command_w);
    defer iterator.deinit();

    var args: std.ArrayList([:0]const u8) = .empty;
    errdefer {
        for (args.items) |arg| alloc.free(arg);
        args.deinit(alloc);
    }
    while (iterator.next()) |arg| {
        try args.append(alloc, try alloc.dupeZ(u8, arg));
    }
    if (args.items.len == 0) return error.EmptyCommand;
    return try args.toOwnedSlice(alloc);
}

/// Serialize argv for CreateProcessW. The result is UTF-8 and must be encoded
/// to UTF-16 by the caller. Argument zero follows Windows' special executable
/// name rules; subsequent arguments follow the Microsoft CRT escaping rules.
pub fn serialize(
    alloc: Allocator,
    argv: []const []const u8,
) SerializeError![:0]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);

    if (argv.len == 0) return buf.toOwnedSliceSentinel(alloc, 0);

    const argv0 = argv[0];
    var quote_argv0 = argv0.len == 0;
    for (argv0) |byte| {
        if (byte == '"') return error.InvalidArg0;
        if (byte <= ' ') quote_argv0 = true;
    }
    if (quote_argv0) try buf.append(alloc, '"');
    try buf.appendSlice(alloc, argv0);
    if (quote_argv0) try buf.append(alloc, '"');

    for (argv[1..]) |arg| {
        try buf.append(alloc, ' ');

        const needs_quotes = for (arg) |byte| {
            if (byte <= ' ' or byte == '"') break true;
        } else arg.len == 0;
        if (!needs_quotes) {
            try buf.appendSlice(alloc, arg);
            continue;
        }

        try buf.append(alloc, '"');
        var backslash_count: usize = 0;
        for (arg) |byte| switch (byte) {
            '\\' => backslash_count += 1,
            '"' => {
                try buf.appendNTimes(alloc, '\\', backslash_count * 2 + 1);
                try buf.append(alloc, '"');
                backslash_count = 0;
            },
            else => {
                try buf.appendNTimes(alloc, '\\', backslash_count);
                try buf.append(alloc, byte);
                backslash_count = 0;
            },
        };
        try buf.appendNTimes(alloc, '\\', backslash_count * 2);
        try buf.append(alloc, '"');
    }

    return buf.toOwnedSliceSentinel(alloc, 0);
}

test "Windows command line parse handles quotes backslashes empty args and Unicode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const args = try parse(arena.allocator(),
        \\"C:\Program Files\PowerShell\7\pwsh.exe" -NoLogo "arg with spaces" "" C:\path\tail\\ "quoted \"value\"" --emoji=🗿
    );
    const expected = [_][]const u8{
        "C:\\Program Files\\PowerShell\\7\\pwsh.exe",
        "-NoLogo",
        "arg with spaces",
        "",
        "C:\\path\\tail\\\\",
        "quoted \"value\"",
        "--emoji=🗿",
    };
    try std.testing.expectEqual(expected.len, args.len);
    for (expected, args) |want, actual| {
        try std.testing.expectEqualStrings(want, actual);
    }
}

test "Windows command line argv round trips through CRT parsing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const expected = [_][]const u8{
        "C:\\Program Files\\Ghostty\\ghostty.exe",
        "",
        "argument with spaces",
        "C:\\path with spaces\\",
        "trailing\\\\",
        "quote\"inside",
        "--command=Write-Output \"hello world\"",
        "--distribution=Ubuntu-24.04",
        "雪🗿",
    };
    const encoded = try serialize(alloc, &expected);
    const actual = try parse(alloc, encoded);

    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, arg| {
        try std.testing.expectEqualStrings(want, arg);
    }
}

test "Windows command line rejects quotes in argv zero" {
    try std.testing.expectError(
        error.InvalidArg0,
        serialize(std.testing.allocator, &.{"bad\"path.exe"}),
    );
}
