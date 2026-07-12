//! Immediate-context D3D11 render pass.

const Self = @This();

const std = @import("std");
const c = @import("../../os/windows/c.zig").c;
const com = @import("com.zig");
const bufferpkg = @import("buffer.zig");
const Pipeline = @import("Pipeline.zig");
const Sampler = @import("Sampler.zig");
const Target = @import("Target.zig");
const Texture = @import("Texture.zig");

pub const Options = struct {
    context: *c.ID3D11DeviceContext,
    attachments: []const Attachment,

    pub const Attachment = struct {
        target: union(enum) {
            texture: Texture,
            target: Target,
        },
        clear_color: ?[4]f32 = null,
    };
};

pub const Step = struct {
    pipeline: Pipeline,
    uniforms: ?bufferpkg.Handle = null,
    buffers: []const ?bufferpkg.Handle = &.{},
    textures: []const ?Texture = &.{},
    samplers: []const ?Sampler = &.{},
    draw: Draw,

    pub const Draw = struct {
        type: enum { triangle, triangle_strip },
        vertex_count: usize,
        instance_count: usize = 1,
    };
};

context: *c.ID3D11DeviceContext,

pub fn begin(opts: Options) Self {
    std.debug.assert(opts.attachments.len == 1);
    const attachment = opts.attachments[0];
    const rtv, const width, const height = switch (attachment.target) {
        .target => |target| .{ target.rtv, target.width, target.height },
        .texture => |texture| .{
            texture.rtv orelse @panic("non-renderable D3D texture attachment"),
            texture.width,
            texture.height,
        },
    };

    // A texture can alternate between an SRV and RTV in the post-process
    // chain. Explicitly clear the SRV slots before rebinding it as output so
    // the debug layer does not need to resolve a read/write hazard for us.
    const null_views = [_][*c]c.ID3D11ShaderResourceView{null} ** 16;
    com.call(opts.context, "VSSetShaderResources", .{
        0,
        null_views.len,
        &null_views,
    });
    com.call(opts.context, "PSSetShaderResources", .{
        0,
        null_views.len,
        &null_views,
    });

    var render_target: [*c]c.ID3D11RenderTargetView = rtv;
    com.call(opts.context, "OMSetRenderTargets", .{
        1,
        &render_target,
        null,
    });

    const viewport: c.D3D11_VIEWPORT = .{
        .TopLeftX = 0,
        .TopLeftY = 0,
        .Width = @floatFromInt(width),
        .Height = @floatFromInt(height),
        .MinDepth = 0,
        .MaxDepth = 1,
    };
    com.call(opts.context, "RSSetViewports", .{ 1, &viewport });

    if (attachment.clear_color) |color| {
        com.call(opts.context, "ClearRenderTargetView", .{
            rtv,
            &color,
        });
    }

    return .{ .context = opts.context };
}

pub fn step(self: *Self, value: Step) void {
    if (value.draw.instance_count == 0) return;

    const context = self.context;
    com.call(context, "VSSetShader", .{ value.pipeline.vertex_shader, null, 0 });
    com.call(context, "PSSetShader", .{ value.pipeline.pixel_shader, null, 0 });
    com.call(context, "IASetInputLayout", .{value.pipeline.input_layout});
    com.call(context, "RSSetState", .{value.pipeline.rasterizer_state});
    com.call(context, "OMSetBlendState", .{
        value.pipeline.blend_state,
        null,
        std.math.maxInt(c.UINT),
    });

    if (value.uniforms) |uniforms| {
        std.debug.assert(uniforms.kind == .constant);
        var resource: [*c]c.ID3D11Buffer = uniforms.resource;
        com.call(context, "VSSetConstantBuffers", .{ 1, 1, &resource });
        com.call(context, "PSSetConstantBuffers", .{ 1, 1, &resource });
    }

    if (value.buffers.len > 0) {
        if (value.buffers[0]) |vertices| {
            std.debug.assert(vertices.kind == .vertex);
            var resource: [*c]c.ID3D11Buffer = vertices.resource;
            var stride: c.UINT = value.pipeline.stride;
            var offset: c.UINT = 0;
            com.call(context, "IASetVertexBuffers", .{
                0,
                1,
                &resource,
                &stride,
                &offset,
            });
        }

        for (value.buffers[1..], 2..) |buffer, slot| {
            var view: [*c]c.ID3D11ShaderResourceView = if (buffer) |handle| blk: {
                std.debug.assert(handle.kind == .structured);
                break :blk handle.srv orelse @panic("structured buffer missing SRV");
            } else null;
            com.call(context, "VSSetShaderResources", .{
                @as(c.UINT, @intCast(slot)),
                1,
                &view,
            });
            com.call(context, "PSSetShaderResources", .{
                @as(c.UINT, @intCast(slot)),
                1,
                &view,
            });
        }
    }

    for (value.textures, 0..) |texture, slot| {
        var view: [*c]c.ID3D11ShaderResourceView = if (texture) |item|
            item.srv
        else
            null;
        com.call(context, "VSSetShaderResources", .{
            @as(c.UINT, @intCast(slot)),
            1,
            &view,
        });
        com.call(context, "PSSetShaderResources", .{
            @as(c.UINT, @intCast(slot)),
            1,
            &view,
        });
    }

    if (value.samplers.len > 0) {
        for (value.samplers, 0..) |sampler, slot| {
            var state: [*c]c.ID3D11SamplerState = if (sampler) |item|
                item.sampler
            else
                null;
            com.call(context, "PSSetSamplers", .{
                @as(c.UINT, @intCast(slot)),
                1,
                &state,
            });
        }
    } else if (value.pipeline.sampler) |sampler| {
        var state: [*c]c.ID3D11SamplerState = sampler.sampler;
        com.call(context, "PSSetSamplers", .{ 0, 1, &state });
    }

    com.call(context, "IASetPrimitiveTopology", .{switch (value.draw.type) {
        .triangle => c.D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST,
        .triangle_strip => c.D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP,
    }});
    com.call(context, "DrawInstanced", .{
        @as(c.UINT, @intCast(value.draw.vertex_count)),
        @as(c.UINT, @intCast(value.draw.instance_count)),
        0,
        0,
    });
}

pub fn complete(_: *const Self) void {}
