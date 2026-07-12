//! Compiled D3D11 vertex/pixel pipeline state.

const Self = @This();

const std = @import("std");
const builtin = @import("builtin");
const c = @import("../../os/windows/c.zig").c;
const com = @import("com.zig");
const Sampler = @import("Sampler.zig");
const shader_compiler = @import("shader_compiler.zig");

pub const StepFunction = enum {
    per_vertex,
    per_instance,
};

pub const Options = struct {
    device: *c.ID3D11Device,
    source_name: [:0]const u8,
    vertex_source: [:0]const u8,
    vertex_entry: [:0]const u8,
    fragment_source: [:0]const u8,
    fragment_entry: [:0]const u8,
    step_fn: StepFunction = .per_vertex,
    blending_enabled: bool = true,
    sampler_filter: ?Sampler.Filter = null,
    warnings_as_errors: bool = false,
};

vertex_shader: *c.ID3D11VertexShader,
pixel_shader: *c.ID3D11PixelShader,
input_layout: ?*c.ID3D11InputLayout,
blend_state: *c.ID3D11BlendState,
rasterizer_state: *c.ID3D11RasterizerState,
sampler: ?Sampler,
stride: u32,

pub fn init(comptime VertexAttributes: ?type, opts: Options) !Self {
    const vs_blob = try shader_compiler.compile(
        opts.vertex_source,
        opts.source_name,
        opts.vertex_entry,
        "vs_5_0",
        .{ .warnings_as_errors = opts.warnings_as_errors },
    );
    defer com.release(vs_blob);
    const ps_blob = try shader_compiler.compile(
        opts.fragment_source,
        opts.source_name,
        opts.fragment_entry,
        "ps_5_0",
        .{ .warnings_as_errors = opts.warnings_as_errors },
    );
    defer com.release(ps_blob);

    const vs_data = com.call(vs_blob, "GetBufferPointer", .{}) orelse
        return error.Direct3DFailed;
    const vs_size = com.call(vs_blob, "GetBufferSize", .{});
    const ps_data = com.call(ps_blob, "GetBufferPointer", .{}) orelse
        return error.Direct3DFailed;
    const ps_size = com.call(ps_blob, "GetBufferSize", .{});

    var vertex_shader_raw: [*c]c.ID3D11VertexShader = null;
    try com.check(com.call(opts.device, "CreateVertexShader", .{
        vs_data,
        vs_size,
        null,
        &vertex_shader_raw,
    }));
    const vertex_shader: *c.ID3D11VertexShader = vertex_shader_raw orelse
        return error.Direct3DFailed;
    errdefer com.release(vertex_shader);

    var pixel_shader_raw: [*c]c.ID3D11PixelShader = null;
    try com.check(com.call(opts.device, "CreatePixelShader", .{
        ps_data,
        ps_size,
        null,
        &pixel_shader_raw,
    }));
    const pixel_shader: *c.ID3D11PixelShader = pixel_shader_raw orelse
        return error.Direct3DFailed;
    errdefer com.release(pixel_shader);

    const input_layout: ?*c.ID3D11InputLayout = if (VertexAttributes) |T| layout: {
        const fields = @typeInfo(T).@"struct".fields;
        var elements: [fields.len]c.D3D11_INPUT_ELEMENT_DESC = undefined;
        inline for (fields, 0..) |field, index| {
            elements[index] = .{
                .SemanticName = "ATTR",
                .SemanticIndex = index,
                .Format = inputFormat(field.type),
                .InputSlot = 0,
                .AlignedByteOffset = @offsetOf(T, field.name),
                .InputSlotClass = switch (opts.step_fn) {
                    .per_instance => c.D3D11_INPUT_PER_INSTANCE_DATA,
                    .per_vertex => c.D3D11_INPUT_PER_VERTEX_DATA,
                },
                .InstanceDataStepRate = switch (opts.step_fn) {
                    .per_instance => 1,
                    .per_vertex => 0,
                },
            };
        }

        var layout_raw: [*c]c.ID3D11InputLayout = null;
        try com.check(com.call(opts.device, "CreateInputLayout", .{
            &elements,
            elements.len,
            vs_data,
            vs_size,
            &layout_raw,
        }));
        break :layout layout_raw orelse return error.Direct3DFailed;
    } else null;
    errdefer com.releaseOptional(input_layout);

    var blend_desc: c.D3D11_BLEND_DESC = std.mem.zeroes(c.D3D11_BLEND_DESC);
    blend_desc.RenderTarget[0] = .{
        .BlendEnable = @intFromBool(opts.blending_enabled),
        .SrcBlend = c.D3D11_BLEND_ONE,
        .DestBlend = c.D3D11_BLEND_INV_SRC_ALPHA,
        .BlendOp = c.D3D11_BLEND_OP_ADD,
        .SrcBlendAlpha = c.D3D11_BLEND_ONE,
        .DestBlendAlpha = c.D3D11_BLEND_INV_SRC_ALPHA,
        .BlendOpAlpha = c.D3D11_BLEND_OP_ADD,
        .RenderTargetWriteMask = c.D3D11_COLOR_WRITE_ENABLE_ALL,
    };
    var blend_raw: [*c]c.ID3D11BlendState = null;
    try com.check(com.call(opts.device, "CreateBlendState", .{
        &blend_desc,
        &blend_raw,
    }));
    const blend_state: *c.ID3D11BlendState = blend_raw orelse
        return error.Direct3DFailed;
    errdefer com.release(blend_state);

    const raster_desc: c.D3D11_RASTERIZER_DESC = .{
        .FillMode = c.D3D11_FILL_SOLID,
        .CullMode = c.D3D11_CULL_NONE,
        .FrontCounterClockwise = 0,
        .DepthBias = 0,
        .DepthBiasClamp = 0,
        .SlopeScaledDepthBias = 0,
        .DepthClipEnable = 1,
        .ScissorEnable = 0,
        .MultisampleEnable = 0,
        .AntialiasedLineEnable = 0,
    };
    var raster_raw: [*c]c.ID3D11RasterizerState = null;
    try com.check(com.call(opts.device, "CreateRasterizerState", .{
        &raster_desc,
        &raster_raw,
    }));
    const rasterizer_state: *c.ID3D11RasterizerState = raster_raw orelse
        return error.Direct3DFailed;
    errdefer com.release(rasterizer_state);

    const sampler = if (opts.sampler_filter) |filter|
        try Sampler.init(.{ .device = opts.device, .filter = filter })
    else
        null;
    errdefer if (sampler) |value| value.deinit();

    return .{
        .vertex_shader = vertex_shader,
        .pixel_shader = pixel_shader,
        .input_layout = input_layout,
        .blend_state = blend_state,
        .rasterizer_state = rasterizer_state,
        .sampler = sampler,
        .stride = if (VertexAttributes) |T| @sizeOf(T) else 0,
    };
}

pub fn deinit(self: Self) void {
    if (self.sampler) |sampler| sampler.deinit();
    com.release(self.rasterizer_state);
    com.release(self.blend_state);
    com.releaseOptional(self.input_layout);
    com.release(self.pixel_shader);
    com.release(self.vertex_shader);
}

fn inputFormat(comptime Field: type) c.DXGI_FORMAT {
    const Base = switch (@typeInfo(Field)) {
        .@"enum" => |info| info.tag_type,
        .@"struct" => |info| info.backing_integer orelse
            @compileError("D3D vertex structs must be packed"),
        else => Field,
    };
    const count, const Scalar = switch (@typeInfo(Base)) {
        .array => |info| .{ info.len, info.child },
        else => .{ 1, Base },
    };

    return switch (Scalar) {
        u8 => switch (count) {
            1 => c.DXGI_FORMAT_R8_UINT,
            2 => c.DXGI_FORMAT_R8G8_UINT,
            4 => c.DXGI_FORMAT_R8G8B8A8_UINT,
            else => comptime unreachable,
        },
        i8 => switch (count) {
            1 => c.DXGI_FORMAT_R8_SINT,
            2 => c.DXGI_FORMAT_R8G8_SINT,
            4 => c.DXGI_FORMAT_R8G8B8A8_SINT,
            else => comptime unreachable,
        },
        u16 => switch (count) {
            1 => c.DXGI_FORMAT_R16_UINT,
            2 => c.DXGI_FORMAT_R16G16_UINT,
            4 => c.DXGI_FORMAT_R16G16B16A16_UINT,
            else => comptime unreachable,
        },
        i16 => switch (count) {
            1 => c.DXGI_FORMAT_R16_SINT,
            2 => c.DXGI_FORMAT_R16G16_SINT,
            4 => c.DXGI_FORMAT_R16G16B16A16_SINT,
            else => comptime unreachable,
        },
        u32 => switch (count) {
            1 => c.DXGI_FORMAT_R32_UINT,
            2 => c.DXGI_FORMAT_R32G32_UINT,
            3 => c.DXGI_FORMAT_R32G32B32_UINT,
            4 => c.DXGI_FORMAT_R32G32B32A32_UINT,
            else => comptime unreachable,
        },
        i32 => switch (count) {
            1 => c.DXGI_FORMAT_R32_SINT,
            2 => c.DXGI_FORMAT_R32G32_SINT,
            3 => c.DXGI_FORMAT_R32G32B32_SINT,
            4 => c.DXGI_FORMAT_R32G32B32A32_SINT,
            else => comptime unreachable,
        },
        f32 => switch (count) {
            1 => c.DXGI_FORMAT_R32_FLOAT,
            2 => c.DXGI_FORMAT_R32G32_FLOAT,
            3 => c.DXGI_FORMAT_R32G32B32_FLOAT,
            4 => c.DXGI_FORMAT_R32G32B32A32_FLOAT,
            else => comptime unreachable,
        },
        else => @compileError("unsupported D3D vertex attribute type"),
    };
}

test "optimized built-in Direct3D shaders compile without warnings" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const source = @embedFile("../shaders/hlsl/ghostty.hlsl");
    const entries = .{
        .{ "full_screen_vertex", "vs_5_0" },
        .{ "cell_text_vertex", "vs_5_0" },
        .{ "image_vertex", "vs_5_0" },
        .{ "bg_image_vertex", "vs_5_0" },
        .{ "bg_color_fragment", "ps_5_0" },
        .{ "cell_bg_fragment", "ps_5_0" },
        .{ "cell_text_fragment", "ps_5_0" },
        .{ "image_fragment", "ps_5_0" },
        .{ "post_passthrough_fragment", "ps_5_0" },
        .{ "bg_image_fragment", "ps_5_0" },
    };
    inline for (entries) |entry| {
        const blob = try shader_compiler.compile(
            source,
            "ghostty.hlsl",
            entry[0],
            entry[1],
            .{ .warnings_as_errors = true, .debug = false },
        );
        com.release(blob);
    }
}
