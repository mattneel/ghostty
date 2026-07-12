//! Windows Job Object used to own a terminal's complete process tree.

const Job = @This();

const std = @import("std");
const windows = std.os.windows;

handle: windows.HANDLE,

const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
    PerProcessUserTimeLimit: windows.LARGE_INTEGER,
    PerJobUserTimeLimit: windows.LARGE_INTEGER,
    LimitFlags: windows.DWORD,
    MinimumWorkingSetSize: windows.SIZE_T,
    MaximumWorkingSetSize: windows.SIZE_T,
    ActiveProcessLimit: windows.DWORD,
    Affinity: windows.ULONG_PTR,
    PriorityClass: windows.DWORD,
    SchedulingClass: windows.DWORD,
};

const IO_COUNTERS = extern struct {
    ReadOperationCount: windows.ULONGLONG,
    WriteOperationCount: windows.ULONGLONG,
    OtherOperationCount: windows.ULONGLONG,
    ReadTransferCount: windows.ULONGLONG,
    WriteTransferCount: windows.ULONGLONG,
    OtherTransferCount: windows.ULONGLONG,
};

const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
    BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION,
    IoInfo: IO_COUNTERS,
    ProcessMemoryLimit: windows.SIZE_T,
    JobMemoryLimit: windows.SIZE_T,
    PeakProcessMemoryUsed: windows.SIZE_T,
    PeakJobMemoryUsed: windows.SIZE_T,
};

const JOBOBJECT_INFORMATION_CLASS = enum(c_int) {
    JobObjectExtendedLimitInformation = 9,
    _,
};

const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: windows.DWORD = 0x00002000;

const kernel32 = struct {
    extern "kernel32" fn CreateJobObjectW(
        attributes: ?*windows.SECURITY_ATTRIBUTES,
        name: ?windows.LPCWSTR,
    ) callconv(.winapi) ?windows.HANDLE;

    extern "kernel32" fn SetInformationJobObject(
        job: windows.HANDLE,
        info_class: JOBOBJECT_INFORMATION_CLASS,
        info: windows.LPVOID,
        info_len: windows.DWORD,
    ) callconv(.winapi) windows.BOOL;

    extern "kernel32" fn AssignProcessToJobObject(
        job: windows.HANDLE,
        process: windows.HANDLE,
    ) callconv(.winapi) windows.BOOL;
};

pub fn init() !Job {
    const handle = kernel32.CreateJobObjectW(null, null) orelse
        return windows.unexpectedError(windows.kernel32.GetLastError());
    errdefer windows.CloseHandle(handle);

    var limits = std.mem.zeroes(JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
    limits.BasicLimitInformation.LimitFlags =
        JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (kernel32.SetInformationJobObject(
        handle,
        .JobObjectExtendedLimitInformation,
        @ptrCast(&limits),
        @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION),
    ) == 0) return windows.unexpectedError(windows.kernel32.GetLastError());

    return .{ .handle = handle };
}

/// Assign a process before its primary thread is resumed. Child processes then
/// inherit this job and are terminated when the final job handle is closed.
pub fn assignProcess(self: *const Job, process: windows.HANDLE) !void {
    if (kernel32.AssignProcessToJobObject(self.handle, process) == 0) {
        return windows.unexpectedError(windows.kernel32.GetLastError());
    }
}

pub fn deinit(self: *Job) void {
    windows.CloseHandle(self.handle);
    self.* = undefined;
}

test "Windows Job Object ABI" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;

    const c = @import("c.zig").c;
    try std.testing.expectEqual(
        @sizeOf(c.JOBOBJECT_EXTENDED_LIMIT_INFORMATION),
        @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION),
    );
    try std.testing.expectEqual(
        @alignOf(c.JOBOBJECT_EXTENDED_LIMIT_INFORMATION),
        @alignOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION),
    );
}
