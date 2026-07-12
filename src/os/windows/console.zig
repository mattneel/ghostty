//! Console integration for the Windows GUI-subsystem executable.
//!
//! The console-subsystem `ghostty.exe` launcher waits for CLI actions and starts
//! this process with explicit standard handles. Attaching here joins the shell's
//! console for normal Ctrl+C delivery while STARTF_USESTDHANDLES preserves
//! redirected files and pipes. GUI launches remain detached.

const std = @import("std");
const c = @import("c.zig").c;
const cli_launch = @import("cli_launch.zig");

/// Attach CLI invocations to the parent process's console when it has one.
/// Redirected standard handles remain intact because Windows preserves handles
/// supplied through STARTF_USESTDHANDLES when attaching to a console.
pub fn attachForCliInvocation() void {
    const args = std.process.argsAlloc(std.heap.page_allocator) catch return;
    defer std.process.argsFree(std.heap.page_allocator, args);
    if (cli_launch.isCliInvocation(args[1..])) {
        _ = c.AttachConsole(c.ATTACH_PARENT_PROCESS);
    }
}
