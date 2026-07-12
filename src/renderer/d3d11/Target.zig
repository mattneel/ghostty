//! Off-screen render target copied into the DXGI swap chain at presentation.

const Self = @This();

const std = @import("std");
const c = @import("../../os/windows/c.zig").c;
const com = @import("com.zig");

pub const Options = struct {
    device: *c.ID3D11Device,
    format: c.DXGI_FORMAT,
    width: usize,
    height: usize,
};

texture: *c.ID3D11Texture2D,
rtv: *c.ID3D11RenderTargetView,
width: usize,
height: usize,

pub fn init(opts: Options) !Self {
    if (opts.width == 0 or opts.height == 0 or
        opts.width > std.math.maxInt(c.UINT) or
        opts.height > std.math.maxInt(c.UINT)) return error.TargetTooLarge;

    const desc: c.D3D11_TEXTURE2D_DESC = .{
        .Width = @intCast(opts.width),
        .Height = @intCast(opts.height),
        .MipLevels = 1,
        .ArraySize = 1,
        .Format = opts.format,
        .SampleDesc = .{ .Count = 1, .Quality = 0 },
        .Usage = c.D3D11_USAGE_DEFAULT,
        .BindFlags = @intCast(c.D3D11_BIND_RENDER_TARGET),
        .CPUAccessFlags = 0,
        .MiscFlags = 0,
    };

    var texture_raw: [*c]c.ID3D11Texture2D = null;
    try com.check(com.call(opts.device, "CreateTexture2D", .{
        &desc,
        null,
        &texture_raw,
    }));
    const texture: *c.ID3D11Texture2D = texture_raw orelse
        return error.Direct3DFailed;
    errdefer com.release(texture);

    var rtv_raw: [*c]c.ID3D11RenderTargetView = null;
    try com.check(com.call(opts.device, "CreateRenderTargetView", .{
        @as(*c.ID3D11Resource, @ptrCast(texture)),
        null,
        &rtv_raw,
    }));
    const rtv: *c.ID3D11RenderTargetView = rtv_raw orelse
        return error.Direct3DFailed;

    return .{
        .texture = texture,
        .rtv = rtv,
        .width = opts.width,
        .height = opts.height,
    };
}

pub fn deinit(self: *Self) void {
    com.release(self.rtv);
    com.release(self.texture);
    self.* = undefined;
}
