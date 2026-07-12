//! Native Windows executable entrypoint.
//!
//! MSVC's `wWinMainCRTStartup` must own process startup so the Universal CRT,
//! C++ initializers, and thread-local state are initialized before Ghostty
//! enters Zig code. Declaring the symbol here prevents Zig's `std.start` from
//! synthesizing its own minimal startup routine; the linker resolves this
//! declaration to the implementation supplied by the MSVC runtime.

const std = @import("std");
const entrypoint = @import("main_ghostty.zig");
const c = @import("os/windows/c.zig").c;
const console = @import("os/windows/console.zig");

pub const std_options = entrypoint.std_options;

pub extern "c" fn wWinMainCRTStartup() noreturn;

pub export fn wWinMain(
    _: std.os.windows.HINSTANCE,
    _: ?std.os.windows.HINSTANCE,
    _: [*:0]u16,
    _: c_int,
) callconv(.winapi) c_int {
    console.attachForCliInvocation();

    entrypoint.main() catch |err| {
        std.log.err("Ghostty terminated during startup error={}", .{err});
        showStartupError(err);
        return 1;
    };

    return 0;
}

fn showStartupError(err: anyerror) void {
    const alloc = std.heap.page_allocator;
    const message = std.fmt.allocPrint(
        alloc,
        "Ghostty could not start.\n\nError: {s}",
        .{@errorName(err)},
    ) catch return;
    defer alloc.free(message);
    const message_utf16 = std.unicode.utf8ToUtf16LeAllocZ(
        alloc,
        message,
    ) catch return;
    defer alloc.free(message_utf16);

    _ = c.MessageBoxW(
        null,
        message_utf16.ptr,
        std.unicode.utf8ToUtf16LeStringLiteral("Ghostty startup error"),
        c.MB_OK | c.MB_ICONERROR,
    );
}
