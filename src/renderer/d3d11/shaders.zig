//! Direct3D shader types and built-in pipeline collection.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("../../math.zig");
const c = @import("../../os/windows/c.zig").c;
const Pipeline = @import("Pipeline.zig");

const log = std.log.scoped(.direct3d11);
const builtin_source = @embedFile("../shaders/hlsl/ghostty.hlsl");

pub const PipelineCollection = struct {
    bg_color: Pipeline,
    cell_bg: Pipeline,
    cell_text: Pipeline,
    image: Pipeline,
    bg_image: Pipeline,
};

pub const Shaders = struct {
    pipelines: PipelineCollection,
    post_pipelines: []const Pipeline,
    defunct: bool = false,

    pub fn init(
        alloc: Allocator,
        device: *c.ID3D11Device,
        post_shaders: []const [:0]const u8,
    ) !Shaders {
        var bg_color = try pipeline(device, null, "bg_color_fragment", false, null);
        errdefer bg_color.deinit();
        var cell_bg = try pipeline(device, null, "cell_bg_fragment", true, null);
        errdefer cell_bg.deinit();
        var cell_text = try pipeline(
            device,
            CellText,
            "cell_text_fragment",
            true,
            .nearest,
        );
        errdefer cell_text.deinit();
        var image = try pipeline(device, Image, "image_fragment", true, .linear);
        errdefer image.deinit();
        var bg_image = try pipeline(
            device,
            BgImage,
            "bg_image_fragment",
            true,
            .linear,
        );
        errdefer bg_image.deinit();

        const post_pipelines = initPostPipelines(
            alloc,
            device,
            post_shaders,
        ) catch |err| post: {
            log.warn("unable to initialize Direct3D custom shaders error={}", .{err});
            break :post try initPassthroughPipeline(alloc, device);
        };
        errdefer if (post_pipelines.len > 0) {
            for (post_pipelines) |value| value.deinit();
            alloc.free(post_pipelines);
        };

        return .{
            .pipelines = .{
                .bg_color = bg_color,
                .cell_bg = cell_bg,
                .cell_text = cell_text,
                .image = image,
                .bg_image = bg_image,
            },
            .post_pipelines = post_pipelines,
        };
    }

    pub fn deinit(self: *Shaders, alloc: Allocator) void {
        if (self.defunct) return;
        self.defunct = true;

        self.pipelines.bg_image.deinit();
        self.pipelines.image.deinit();
        self.pipelines.cell_text.deinit();
        self.pipelines.cell_bg.deinit();
        self.pipelines.bg_color.deinit();
        if (self.post_pipelines.len > 0) {
            for (self.post_pipelines) |value| value.deinit();
            alloc.free(self.post_pipelines);
        }
    }
};

fn pipeline(
    device: *c.ID3D11Device,
    comptime VertexAttributes: ?type,
    fragment_entry: [:0]const u8,
    blending_enabled: bool,
    sampler_filter: ?@import("Sampler.zig").Filter,
) !Pipeline {
    const vertex_entry: [:0]const u8 = if (VertexAttributes == CellText)
        "cell_text_vertex"
    else if (VertexAttributes == Image)
        "image_vertex"
    else if (VertexAttributes == BgImage)
        "bg_image_vertex"
    else
        "full_screen_vertex";

    return .init(VertexAttributes, .{
        .device = device,
        .source_name = "ghostty.hlsl",
        .vertex_source = builtin_source,
        .vertex_entry = vertex_entry,
        .fragment_source = builtin_source,
        .fragment_entry = fragment_entry,
        .step_fn = if (VertexAttributes == null) .per_vertex else .per_instance,
        .blending_enabled = blending_enabled,
        .sampler_filter = sampler_filter,
        .warnings_as_errors = true,
    });
}

fn initPostPipelines(
    alloc: Allocator,
    device: *c.ID3D11Device,
    sources: []const [:0]const u8,
) ![]const Pipeline {
    if (sources.len == 0) return &.{};

    const result = try alloc.alloc(Pipeline, sources.len);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |value| value.deinit();
        alloc.free(result);
    }

    for (sources, result) |source, *destination| {
        destination.* = try .init(null, .{
            .device = device,
            .source_name = "custom-shader.hlsl",
            .vertex_source = builtin_source,
            .vertex_entry = "full_screen_vertex",
            .fragment_source = source,
            .fragment_entry = "main",
            .blending_enabled = false,
            .sampler_filter = null,
        });
        initialized += 1;
    }
    return result;
}

fn initPassthroughPipeline(
    alloc: Allocator,
    device: *c.ID3D11Device,
) ![]const Pipeline {
    const result = try alloc.alloc(Pipeline, 1);
    errdefer alloc.free(result);
    result[0] = try .init(null, .{
        .device = device,
        .source_name = "ghostty.hlsl",
        .vertex_source = builtin_source,
        .vertex_entry = "full_screen_vertex",
        .fragment_source = builtin_source,
        .fragment_entry = "post_passthrough_fragment",
        .blending_enabled = false,
        .warnings_as_errors = true,
    });
    return result;
}

/// Layout is intentionally matched to explicit HLSL packoffset declarations.
pub const Uniforms = extern struct {
    projection_matrix: math.Mat align(16),
    screen_size: [2]f32 align(8),
    cell_size: [2]f32 align(8),
    grid_size: [2]u16 align(4),
    grid_padding: [4]f32 align(16),
    padding_extend: PaddingExtend align(4),
    min_contrast: f32 align(4),
    cursor_pos: [2]u16 align(4),
    cursor_color: [4]u8 align(4),
    bg_color: [4]u8 align(4),
    bools: Bools align(4),

    pub const Bools = packed struct(u32) {
        cursor_wide: bool,
        use_display_p3: bool,
        use_linear_blending: bool,
        use_linear_correction: bool = false,
        _padding: u28 = 0,
    };

    pub const PaddingExtend = packed struct(u32) {
        left: bool = false,
        right: bool = false,
        up: bool = false,
        down: bool = false,
        _padding: u28 = 0,
    };
};

pub const CellText = extern struct {
    glyph_pos: [2]u32 align(8) = .{ 0, 0 },
    glyph_size: [2]u32 align(8) = .{ 0, 0 },
    bearings: [2]i16 align(4) = .{ 0, 0 },
    grid_pos: [2]u16 align(4),
    color: [4]u8 align(4),
    atlas: Atlas align(1),
    bools: packed struct(u8) {
        no_min_contrast: bool = false,
        is_cursor_glyph: bool = false,
        _padding: u6 = 0,
    } align(1) = .{},

    pub const Atlas = enum(u8) { grayscale = 0, color = 1 };
};

pub const CellBg = [4]u8;

pub const Image = extern struct {
    grid_pos: [2]f32 align(8),
    cell_offset: [2]f32 align(8),
    source_rect: [4]f32 align(16),
    dest_size: [2]f32 align(8),
};

pub const BgImage = extern struct {
    opacity: f32 align(4),
    info: Info align(1),

    pub const Info = packed struct(u8) {
        position: Position,
        fit: Fit,
        repeat: bool,
        _padding: u1 = 0,

        pub const Position = enum(u4) {
            tl = 0,
            tc = 1,
            tr = 2,
            ml = 3,
            mc = 4,
            mr = 5,
            bl = 6,
            bc = 7,
            br = 8,
        };
        pub const Fit = enum(u2) { contain = 0, cover = 1, stretch = 2, none = 3 };
    };
};

comptime {
    std.debug.assert(@sizeOf(Uniforms) == 144);
    std.debug.assert(@offsetOf(Uniforms, "screen_size") == 64);
    std.debug.assert(@offsetOf(Uniforms, "grid_size") == 80);
    std.debug.assert(@offsetOf(Uniforms, "grid_padding") == 96);
    std.debug.assert(@offsetOf(Uniforms, "bg_color") == 128);
    std.debug.assert(@sizeOf(CellText) == 32);
    std.debug.assert(@offsetOf(CellText, "grid_pos") == 20);
    std.debug.assert(@offsetOf(CellText, "atlas") == 28);
    std.debug.assert(@sizeOf(CellBg) == 4);
    std.debug.assert(@sizeOf(Image) == 48);
    std.debug.assert(@offsetOf(Image, "source_rect") == 16);
    std.debug.assert(@sizeOf(BgImage) == 8);
    std.debug.assert(@offsetOf(BgImage, "info") == 4);

    std.debug.assert(@as(u32, @bitCast(Uniforms.Bools{
        .cursor_wide = true,
        .use_display_p3 = false,
        .use_linear_blending = false,
    })) == 1);
    std.debug.assert(@as(u32, @bitCast(Uniforms.Bools{
        .cursor_wide = false,
        .use_display_p3 = false,
        .use_linear_blending = true,
    })) == 1 << 2);
    std.debug.assert(@as(u32, @bitCast(Uniforms.PaddingExtend{
        .down = true,
    })) == 1 << 3);
    std.debug.assert(@as(u8, @bitCast(@as(
        @FieldType(CellText, "bools"),
        .{ .is_cursor_glyph = true },
    ))) == 1 << 1);
    std.debug.assert(@as(u8, @bitCast(BgImage.Info{
        .position = .mc,
        .fit = .stretch,
        .repeat = true,
    })) == 0x64);
}
