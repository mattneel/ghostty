//! Shader-readable D3D11 texture.

const Self = @This();

const std = @import("std");
const c = @import("../../os/windows/c.zig").c;
const com = @import("com.zig");

pub const Options = struct {
    device: *c.ID3D11Device,
    context: *c.ID3D11DeviceContext,
    format: c.DXGI_FORMAT,
    bytes_per_pixel: u8,
    render_target: bool = false,
};

texture: *c.ID3D11Texture2D,
srv: *c.ID3D11ShaderResourceView,
rtv: ?*c.ID3D11RenderTargetView,
context: *c.ID3D11DeviceContext,
width: usize,
height: usize,
bytes_per_pixel: u8,

pub const Error = com.Error || error{
    InvalidTextureData,
    TextureTooLarge,
};

pub fn init(
    opts: Options,
    width: usize,
    height: usize,
    data: ?[]const u8,
) Error!Self {
    if (width == 0 or height == 0 or
        width > std.math.maxInt(c.UINT) or
        height > std.math.maxInt(c.UINT)) return error.TextureTooLarge;

    const row_bytes = std.math.mul(usize, width, opts.bytes_per_pixel) catch
        return error.TextureTooLarge;
    const total_bytes = std.math.mul(usize, row_bytes, height) catch
        return error.TextureTooLarge;
    if (data) |bytes| if (bytes.len < total_bytes) return error.InvalidTextureData;
    if (row_bytes > std.math.maxInt(c.UINT)) return error.TextureTooLarge;

    const desc: c.D3D11_TEXTURE2D_DESC = .{
        .Width = @intCast(width),
        .Height = @intCast(height),
        .MipLevels = 1,
        .ArraySize = 1,
        .Format = opts.format,
        .SampleDesc = .{ .Count = 1, .Quality = 0 },
        .Usage = c.D3D11_USAGE_DEFAULT,
        .BindFlags = @as(c.UINT, @intCast(c.D3D11_BIND_SHADER_RESOURCE)) |
            (if (opts.render_target)
                @as(c.UINT, @intCast(c.D3D11_BIND_RENDER_TARGET))
            else
                0),
        .CPUAccessFlags = 0,
        .MiscFlags = 0,
    };

    var initial: c.D3D11_SUBRESOURCE_DATA = undefined;
    const initial_ptr: ?*const c.D3D11_SUBRESOURCE_DATA = if (data) |bytes| init: {
        initial = .{
            .pSysMem = bytes.ptr,
            .SysMemPitch = @intCast(row_bytes),
            .SysMemSlicePitch = @intCast(total_bytes),
        };
        break :init &initial;
    } else null;

    var texture_raw: [*c]c.ID3D11Texture2D = null;
    try com.check(com.call(opts.device, "CreateTexture2D", .{
        &desc,
        initial_ptr,
        &texture_raw,
    }));
    const texture: *c.ID3D11Texture2D = texture_raw orelse
        return error.Direct3DFailed;
    errdefer com.release(texture);

    var srv_raw: [*c]c.ID3D11ShaderResourceView = null;
    try com.check(com.call(opts.device, "CreateShaderResourceView", .{
        @as(*c.ID3D11Resource, @ptrCast(texture)),
        null,
        &srv_raw,
    }));
    const srv: *c.ID3D11ShaderResourceView = srv_raw orelse
        return error.Direct3DFailed;
    errdefer com.release(srv);

    var rtv: ?*c.ID3D11RenderTargetView = null;
    if (opts.render_target) {
        var rtv_raw: [*c]c.ID3D11RenderTargetView = null;
        try com.check(com.call(opts.device, "CreateRenderTargetView", .{
            @as(*c.ID3D11Resource, @ptrCast(texture)),
            null,
            &rtv_raw,
        }));
        rtv = rtv_raw orelse return error.Direct3DFailed;
    }

    return .{
        .texture = texture,
        .srv = srv,
        .rtv = rtv,
        .context = opts.context,
        .width = width,
        .height = height,
        .bytes_per_pixel = opts.bytes_per_pixel,
    };
}

pub fn deinit(self: Self) void {
    com.releaseOptional(self.rtv);
    com.release(self.srv);
    com.release(self.texture);
}

pub fn replaceRegion(
    self: Self,
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    data: []const u8,
) Error!void {
    const right = std.math.add(usize, x, width) catch
        return error.InvalidTextureData;
    const bottom = std.math.add(usize, y, height) catch
        return error.InvalidTextureData;
    if (right > self.width or bottom > self.height)
        return error.InvalidTextureData;
    if (width == 0 or height == 0) return;

    const row_bytes = std.math.mul(usize, width, self.bytes_per_pixel) catch
        return error.TextureTooLarge;
    const total_bytes = std.math.mul(usize, row_bytes, height) catch
        return error.TextureTooLarge;
    if (data.len < total_bytes or row_bytes > std.math.maxInt(c.UINT))
        return error.InvalidTextureData;

    const box: c.D3D11_BOX = .{
        .left = @intCast(x),
        .top = @intCast(y),
        .front = 0,
        .right = @intCast(right),
        .bottom = @intCast(bottom),
        .back = 1,
    };
    com.call(self.context, "UpdateSubresource", .{
        @as(*c.ID3D11Resource, @ptrCast(self.texture)),
        0,
        &box,
        data.ptr,
        @as(c.UINT, @intCast(row_bytes)),
        0,
    });
}
