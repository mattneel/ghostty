//! D3D11 sampler state.

const Self = @This();

const c = @import("../../os/windows/c.zig").c;
const com = @import("com.zig");

pub const Filter = enum { nearest, linear };

pub const Options = struct {
    device: *c.ID3D11Device,
    filter: Filter,
};

sampler: *c.ID3D11SamplerState,

pub fn init(opts: Options) !Self {
    const filter: c.D3D11_FILTER = switch (opts.filter) {
        .nearest => c.D3D11_FILTER_MIN_MAG_MIP_POINT,
        .linear => c.D3D11_FILTER_MIN_MAG_MIP_LINEAR,
    };
    const desc: c.D3D11_SAMPLER_DESC = .{
        .Filter = filter,
        .AddressU = c.D3D11_TEXTURE_ADDRESS_CLAMP,
        .AddressV = c.D3D11_TEXTURE_ADDRESS_CLAMP,
        .AddressW = c.D3D11_TEXTURE_ADDRESS_CLAMP,
        .MipLODBias = 0,
        .MaxAnisotropy = 1,
        .ComparisonFunc = c.D3D11_COMPARISON_NEVER,
        .BorderColor = .{ 0, 0, 0, 0 },
        .MinLOD = 0,
        .MaxLOD = c.D3D11_FLOAT32_MAX,
    };

    var sampler_raw: [*c]c.ID3D11SamplerState = null;
    try com.check(com.call(opts.device, "CreateSamplerState", .{
        &desc,
        &sampler_raw,
    }));
    return .{ .sampler = sampler_raw orelse return error.Direct3DFailed };
}

pub fn deinit(self: Self) void {
    com.release(self.sampler);
}
