const std = @import("std");
const WasmTarget = @import("../os/wasm/target.zig").Target;

/// Possible implementations, used for build options.
pub const Backend = enum {
    direct3d11,
    opengl,
    metal,
    webgl,

    pub fn default(
        target: std.Target,
        wasm_target: WasmTarget,
    ) Backend {
        if (target.cpu.arch == .wasm32) {
            return switch (wasm_target) {
                .browser => .webgl,
            };
        }

        if (target.os.tag.isDarwin()) return .metal;
        if (target.os.tag == .windows) return .direct3d11;
        return .opengl;
    }
};

test "Windows defaults to Direct3D 11" {
    var target = @import("builtin").target;
    target.os.tag = .windows;
    try std.testing.expectEqual(
        Backend.direct3d11,
        Backend.default(target, .browser),
    );
}
