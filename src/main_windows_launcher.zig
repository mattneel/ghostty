//! Console-subsystem launcher for native Windows builds.
//!
//! Windows shells only provide normal waiting and exit-code behavior for a
//! console-subsystem executable, while a terminal window must remain a
//! GUI-subsystem executable to avoid allocating a console when launched from
//! Explorer. The installed `ghostty.exe` therefore forwards to its sibling
//! `ghostty-gui.exe`: CLI actions inherit the launcher's standard handles and
//! are waited on, while ordinary GUI launches are detached immediately.

const std = @import("std");
const windows = std.os.windows;
const cli_launch = @import("os/windows/cli_launch.zig");

const gui_exe_name = "ghostty-gui.exe";

pub fn main() noreturn {
    const exit_code = run(std.heap.page_allocator) catch |err| exit: {
        reportError(err);
        break :exit 1;
    };
    windows.kernel32.ExitProcess(exit_code);
}

fn run(alloc: std.mem.Allocator) !windows.DWORD {
    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);

    const self_exe = try std.fs.selfExePathAlloc(alloc);
    defer alloc.free(self_exe);
    const self_dir = std.fs.path.dirname(self_exe) orelse
        return error.InvalidLauncherPath;
    const gui_exe = try std.fs.path.join(alloc, &.{ self_dir, gui_exe_name });
    defer alloc.free(gui_exe);

    const child_argv = try alloc.alloc([]const u8, args.len);
    defer alloc.free(child_argv);
    child_argv[0] = gui_exe;
    for (args[1..], child_argv[1..]) |arg, *dest| dest.* = arg;

    const cli_invocation = cli_launch.isCliInvocation(args[1..]);
    var child = std.process.Child.init(child_argv, alloc);
    if (!cli_invocation) {
        // The GUI must not retain a shell's redirected handles after the
        // launcher returns or emit logs over a newly displayed prompt.
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Ignore;
        child.stderr_behavior = .Ignore;
    }

    try child.spawn();
    windows.CloseHandle(child.thread_handle);

    if (!cli_invocation) {
        // Detaching is intentional: the GUI owns its lifetime from here.
        windows.CloseHandle(child.id);
        return 0;
    }

    // The GUI-side entrypoint attaches to this launcher's console. Because
    // Child uses STARTF_USESTDHANDLES, console attachment preserves pipes and
    // redirected files as well as ordinary console handles.
    defer windows.CloseHandle(child.id);
    try windows.WaitForSingleObjectEx(child.id, windows.INFINITE, false);

    var exit_code: windows.DWORD = undefined;
    if (windows.kernel32.GetExitCodeProcess(child.id, &exit_code) == 0) {
        return windows.unexpectedError(windows.kernel32.GetLastError());
    }
    return exit_code;
}

fn reportError(err: anyerror) void {
    var buffer: [1024]u8 = undefined;
    var stderr_writer = std.fs.File.stderr().writer(&buffer);
    const stderr = &stderr_writer.interface;
    stderr.print(
        "ghostty: unable to start {s}: {s}\n",
        .{ gui_exe_name, @errorName(err) },
    ) catch return;
    stderr.flush() catch {};
}
