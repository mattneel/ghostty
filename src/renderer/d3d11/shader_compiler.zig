//! D3DCompiler wrapper shared by built-in and generated HLSL shaders.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("../../os/windows/c.zig").c;
const com = @import("com.zig");

const log = std.log.scoped(.direct3d11);

pub const Options = struct {
    warnings_as_errors: bool = false,
    debug: bool = builtin.mode == .Debug,
};

pub fn compile(
    source: [:0]const u8,
    source_name: [:0]const u8,
    entry: [:0]const u8,
    target: [:0]const u8,
    opts: Options,
) !*c.ID3DBlob {
    var code_raw: [*c]c.ID3DBlob = null;
    errdefer if (code_raw) |code| com.release(code);
    var errors_raw: [*c]c.ID3DBlob = null;
    defer if (errors_raw) |errors| com.release(errors);

    var flags: c.UINT = c.D3DCOMPILE_ENABLE_STRICTNESS;
    if (opts.warnings_as_errors) flags |= c.D3DCOMPILE_WARNINGS_ARE_ERRORS;
    if (opts.debug) {
        flags |= c.D3DCOMPILE_DEBUG | c.D3DCOMPILE_SKIP_OPTIMIZATION;
    }

    const hr = c.D3DCompile(
        source.ptr,
        source.len,
        source_name.ptr,
        null,
        null,
        entry.ptr,
        target.ptr,
        flags,
        0,
        &code_raw,
        &errors_raw,
    );

    if (errors_raw) |errors_raw_nonnull| {
        const errors: *c.ID3DBlob = @ptrCast(errors_raw_nonnull);
        const ptr = com.call(errors, "GetBufferPointer", .{});
        const len = com.call(errors, "GetBufferSize", .{});
        if (ptr != null and len > 0) {
            const message: [*]const u8 = @ptrCast(ptr.?);
            const text = std.mem.trimRight(u8, message[0..len], "\x00\r\n");
            if (com.failed(hr)) {
                log.err("HLSL compilation failed source={s} entry={s}: {s}", .{
                    source_name,
                    entry,
                    text,
                });
            } else {
                log.warn("HLSL compiler warning source={s} entry={s}: {s}", .{
                    source_name,
                    entry,
                    text,
                });
            }
        }
    }

    try com.check(hr);
    return code_raw orelse error.Direct3DFailed;
}
