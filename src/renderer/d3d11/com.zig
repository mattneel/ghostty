//! Small COM and HRESULT helpers for the Direct3D backend.

const c = @import("../../os/windows/c.zig").c;

pub const Error = error{ Direct3DFailed, DeviceLost };

pub inline fn failed(hr: c.HRESULT) bool {
    return hr < 0;
}

pub inline fn check(hr: c.HRESULT) Error!void {
    if (failed(hr)) return if (isDeviceLost(hr))
        error.DeviceLost
    else
        error.Direct3DFailed;
}

/// Release one owned COM reference. Every D3D object is layout-compatible
/// with IUnknown for its first three vtable entries.
pub inline fn release(ptr: anytype) void {
    const unknown: *c.IUnknown = @ptrCast(ptr);
    _ = call(unknown, "Release", .{});
}

/// Invoke a C-interface COM method. Windows headers model vtable entries as
/// nullable function pointers; the SDK macros do not survive translate-c's
/// optional-pointer rules, so unwrap the authoritative vtable explicitly.
pub inline fn call(
    object: anytype,
    comptime method: []const u8,
    args: anytype,
) @TypeOf(@call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args)) {
    return @call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args);
}

pub inline fn releaseOptional(ptr: anytype) void {
    if (ptr) |value| release(value);
}

pub inline fn isDeviceLost(hr: c.HRESULT) bool {
    return hr == c.DXGI_ERROR_DEVICE_REMOVED or
        hr == c.DXGI_ERROR_DEVICE_HUNG or
        hr == c.DXGI_ERROR_DEVICE_RESET or
        hr == c.DXGI_ERROR_DRIVER_INTERNAL_ERROR;
}

pub inline fn unsigned(hr: c.HRESULT) u32 {
    return @bitCast(@as(i32, @intCast(hr)));
}

test "HRESULT classification" {
    const testing = @import("std").testing;
    try testing.expect(!failed(c.S_OK));
    try testing.expect(failed(c.E_FAIL));
    try testing.expect(isDeviceLost(c.DXGI_ERROR_DEVICE_REMOVED));
    try testing.expect(isDeviceLost(c.DXGI_ERROR_DEVICE_HUNG));
    try testing.expectError(error.DeviceLost, check(c.DXGI_ERROR_DEVICE_RESET));
}
