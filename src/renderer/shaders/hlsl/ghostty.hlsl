// Ghostty built-in shaders for Direct3D 11 / Shader Model 5.

cbuffer Globals : register(b1) {
    column_major float4x4 projection_matrix : packoffset(c0);
    float2 screen_size : packoffset(c4.x);
    float2 cell_size : packoffset(c4.z);
    uint grid_size_packed : packoffset(c5.x);
    float4 grid_padding : packoffset(c6);
    uint padding_extend : packoffset(c7.x);
    float min_contrast : packoffset(c7.y);
    uint cursor_pos_packed : packoffset(c7.z);
    uint cursor_color_packed : packoffset(c7.w);
    uint bg_color_packed : packoffset(c8.x);
    uint uniform_bools : packoffset(c8.y);
};

static const uint CURSOR_WIDE = 1u;
static const uint USE_LINEAR_BLENDING = 4u;
static const uint USE_LINEAR_CORRECTION = 8u;

static const uint EXTEND_LEFT = 1u;
static const uint EXTEND_RIGHT = 2u;
static const uint EXTEND_UP = 4u;
static const uint EXTEND_DOWN = 8u;

uint4 unpack4u8(uint value) {
    return uint4(
        (value >> 0u) & 0xffu,
        (value >> 8u) & 0xffu,
        (value >> 16u) & 0xffu,
        (value >> 24u) & 0xffu
    );
}

uint2 unpack2u16(uint value) {
    return uint2(value & 0xffffu, value >> 16u);
}

float linearize_channel(float value) {
    return value <= 0.04045f
        ? value / 12.92f
        : pow(max((value + 0.055f) / 1.055f, 0.0f), 2.4f);
}

float unlinearize_channel(float value) {
    return value <= 0.0031308f
        ? value * 12.92f
        : pow(max(value, 0.0f), 1.0f / 2.4f) * 1.055f - 0.055f;
}

float4 linearize_color(float4 value) {
    value.rgb = float3(
        linearize_channel(value.r),
        linearize_channel(value.g),
        linearize_channel(value.b)
    );
    return value;
}

float4 unlinearize_color(float4 value) {
    value.rgb = float3(
        unlinearize_channel(value.r),
        unlinearize_channel(value.g),
        unlinearize_channel(value.b)
    );
    return value;
}

float4 load_color(uint4 bytes, bool linear_output) {
    float4 color = float4(bytes) / 255.0f;
    // DXGI presents this swap chain in sRGB. Display P3 configuration is
    // documented as macOS-only, so unlike the Metal shader there is no color
    // space conversion here.
    if (linear_output) color = linearize_color(color);
    color.rgb *= color.a;
    return color;
}

float luminance(float3 color) {
    return dot(color, float3(0.2126f, 0.7152f, 0.0722f));
}

float contrast_ratio(float3 a, float3 b) {
    float l1 = luminance(a) + 0.05f;
    float l2 = luminance(b) + 0.05f;
    return max(l1, l2) / min(l1, l2);
}

float4 contrasted_color(float minimum, float4 foreground, float4 background) {
    float4 result = foreground;
    if (contrast_ratio(foreground.rgb, background.rgb) < minimum) {
        float white_ratio = contrast_ratio(float3(1.0f, 1.0f, 1.0f), background.rgb);
        float black_ratio = contrast_ratio(float3(0.0f, 0.0f, 0.0f), background.rgb);
        result = white_ratio > black_ratio
            ? float4(1.0f, 1.0f, 1.0f, 1.0f)
            : float4(0.0f, 0.0f, 0.0f, 1.0f);
    }
    return result;
}

struct FullScreenOut {
    float4 position : SV_Position;
};

FullScreenOut full_screen_vertex(uint vertex_id : SV_VertexID) {
    FullScreenOut output;
    output.position = float4(
        vertex_id == 2u ? 3.0f : -1.0f,
        vertex_id == 0u ? -3.0f : 1.0f,
        0.0f,
        1.0f
    );
    return output;
}

float4 bg_color_fragment(FullScreenOut input) : SV_Target {
    return load_color(unpack4u8(bg_color_packed),
        (uniform_bools & USE_LINEAR_BLENDING) != 0u);
}

StructuredBuffer<uint> bg_cells : register(t2);

float4 cell_bg_fragment(FullScreenOut input) : SV_Target {
    int2 grid_pos = int2(floor(
        (input.position.xy - grid_padding.wx) / cell_size
    ));
    uint2 grid_size = unpack2u16(grid_size_packed);

    if (grid_pos.x < 0) {
        if ((padding_extend & EXTEND_LEFT) == 0u) return float4(0.0f, 0.0f, 0.0f, 0.0f);
        grid_pos.x = 0;
    } else if (grid_pos.x >= int(grid_size.x)) {
        if ((padding_extend & EXTEND_RIGHT) == 0u) return float4(0.0f, 0.0f, 0.0f, 0.0f);
        grid_pos.x = int(grid_size.x) - 1;
    }

    if (grid_pos.y < 0) {
        if ((padding_extend & EXTEND_UP) == 0u) return float4(0.0f, 0.0f, 0.0f, 0.0f);
        grid_pos.y = 0;
    } else if (grid_pos.y >= int(grid_size.y)) {
        if ((padding_extend & EXTEND_DOWN) == 0u) return float4(0.0f, 0.0f, 0.0f, 0.0f);
        grid_pos.y = int(grid_size.y) - 1;
    }

    uint packed = bg_cells[grid_pos.y * grid_size.x + grid_pos.x];
    return load_color(unpack4u8(packed),
        (uniform_bools & USE_LINEAR_BLENDING) != 0u);
}

struct CellTextIn {
    uint2 glyph_pos : ATTR0;
    uint2 glyph_size : ATTR1;
    int2 bearings : ATTR2;
    uint2 grid_pos : ATTR3;
    uint4 color : ATTR4;
    uint atlas : ATTR5;
    uint glyph_bools : ATTR6;
};

struct CellTextOut {
    float4 position : SV_Position;
    nointerpolation uint atlas : TEXCOORD0;
    nointerpolation float4 color : COLOR0;
    nointerpolation float4 bg_color : COLOR1;
    float2 tex_coord : TEXCOORD1;
};

CellTextOut cell_text_vertex(CellTextIn input, uint vertex_id : SV_VertexID) {
    CellTextOut output;
    float2 corner = float2(
        vertex_id == 1u || vertex_id == 3u,
        vertex_id == 2u || vertex_id == 3u
    );

    float2 glyph_offset = float2(input.bearings);
    glyph_offset.y = cell_size.y - glyph_offset.y;
    float2 cell_pos = cell_size * float2(input.grid_pos);
    cell_pos += float2(input.glyph_size) * corner + glyph_offset;

    output.position = mul(
        projection_matrix,
        float4(cell_pos.x, cell_pos.y, 0.0f, 1.0f)
    );
    output.tex_coord = float2(input.glyph_pos) + float2(input.glyph_size) * corner;
    output.atlas = input.atlas;
    output.color = load_color(input.color, true);

    uint2 grid_size = unpack2u16(grid_size_packed);
    uint packed_bg = bg_cells[input.grid_pos.y * grid_size.x + input.grid_pos.x];
    output.bg_color = load_color(unpack4u8(packed_bg), true);
    float4 global_bg = load_color(unpack4u8(bg_color_packed), true);
    output.bg_color += global_bg * (1.0f - output.bg_color.a);

    if (min_contrast > 1.0f && (input.glyph_bools & 1u) == 0u) {
        output.color = contrasted_color(min_contrast, output.color, output.bg_color);
    }

    uint2 cursor_pos = unpack2u16(cursor_pos_packed);
    bool cursor_wide = (uniform_bools & CURSOR_WIDE) != 0u;
    bool cursor_cell = input.grid_pos.y == cursor_pos.y &&
        (input.grid_pos.x == cursor_pos.x ||
        (cursor_wide && input.grid_pos.x == cursor_pos.x + 1u));
    if ((input.glyph_bools & 2u) == 0u && cursor_cell) {
        output.color = load_color(unpack4u8(cursor_color_packed), true);
    }

    return output;
}

Texture2D<float> grayscale_atlas : register(t0);
Texture2D<float4> color_atlas : register(t1);
SamplerState nearest_sampler : register(s0);

float4 cell_text_fragment(CellTextOut input) : SV_Target {
    bool linear_blending = (uniform_bools & USE_LINEAR_BLENDING) != 0u;

    if (input.atlas == 0u) {
        float4 color = input.color;
        if (!linear_blending && color.a > 0.0f) {
            color.rgb /= color.a;
            color = unlinearize_color(color);
            color.rgb *= color.a;
        }

        uint width, height;
        grayscale_atlas.GetDimensions(width, height);
        float2 uv = input.tex_coord / float2(width, height);
        float alpha = grayscale_atlas.SampleLevel(nearest_sampler, uv, 0.0f);

        if ((uniform_bools & USE_LINEAR_CORRECTION) != 0u) {
            float fg_l = luminance(color.rgb);
            float bg_l = luminance(input.bg_color.rgb);
            if (abs(fg_l - bg_l) > 0.001f) {
                float blend_l = linearize_channel(
                    unlinearize_channel(fg_l) * alpha +
                    unlinearize_channel(bg_l) * (1.0f - alpha)
                );
                alpha = saturate((blend_l - bg_l) / (fg_l - bg_l));
            }
        }
        return color * alpha;
    }

    uint color_width, color_height;
    color_atlas.GetDimensions(color_width, color_height);
    float2 color_uv = input.tex_coord / float2(color_width, color_height);
    float4 color = color_atlas.SampleLevel(nearest_sampler, color_uv, 0.0f);
    if (!linear_blending && color.a > 0.0f) {
        color.rgb /= color.a;
        color = unlinearize_color(color);
        color.rgb *= color.a;
    }
    return color;
}

struct ImageIn {
    float2 grid_pos : ATTR0;
    float2 cell_offset : ATTR1;
    float4 source_rect : ATTR2;
    float2 dest_size : ATTR3;
};

struct ImageOut {
    float4 position : SV_Position;
    float2 tex_coord : TEXCOORD0;
};

ImageOut image_vertex(ImageIn input, uint vertex_id : SV_VertexID) {
    float2 corner = float2(
        vertex_id == 1u || vertex_id == 3u,
        vertex_id == 2u || vertex_id == 3u
    );
    ImageOut output;
    output.tex_coord = input.source_rect.xy + input.source_rect.zw * corner;
    float2 position = cell_size * input.grid_pos + input.cell_offset;
    position += input.dest_size * corner;
    output.position = mul(projection_matrix, float4(position, 0.0f, 1.0f));
    return output;
}

Texture2D<float4> image_texture : register(t0);
SamplerState linear_sampler : register(s0);

float4 image_fragment(ImageOut input) : SV_Target {
    uint width, height;
    image_texture.GetDimensions(width, height);
    float2 uv = input.tex_coord / float2(width, height);
    float4 color = image_texture.SampleLevel(linear_sampler, uv, 0.0f);
    if ((uniform_bools & USE_LINEAR_BLENDING) == 0u) color = unlinearize_color(color);
    color.rgb *= color.a;
    return color;
}

float4 post_passthrough_fragment(FullScreenOut input) : SV_Target {
    uint width, height;
    image_texture.GetDimensions(width, height);
    float2 uv = input.position.xy / float2(width, height);
    return image_texture.SampleLevel(linear_sampler, uv, 0.0f);
}

struct BgImageIn {
    float opacity : ATTR0;
    uint info : ATTR1;
};

struct BgImageOut {
    float4 position : SV_Position;
    nointerpolation float4 bg_color : COLOR0;
    nointerpolation float2 offset : TEXCOORD0;
    nointerpolation float2 scale : TEXCOORD1;
    nointerpolation float opacity : TEXCOORD2;
    nointerpolation uint repeat_image : TEXCOORD3;
};

BgImageOut bg_image_vertex(BgImageIn input, uint vertex_id : SV_VertexID) {
    BgImageOut output;
    output.position = float4(
        vertex_id == 2u ? 3.0f : -1.0f,
        vertex_id == 0u ? -3.0f : 1.0f,
        0.0f,
        1.0f
    );
    output.opacity = input.opacity;
    output.repeat_image = (input.info & (1u << 6u)) != 0u;

    uint texture_width, texture_height;
    image_texture.GetDimensions(texture_width, texture_height);
    float2 texture_size = float2(texture_width, texture_height);
    float2 destination_size = texture_size;
    uint fit = (input.info >> 4u) & 3u;
    if (fit == 0u) {
        destination_size *= min(
            screen_size.x / texture_size.x,
            screen_size.y / texture_size.y
        );
    } else if (fit == 1u) {
        destination_size *= max(
            screen_size.x / texture_size.x,
            screen_size.y / texture_size.y
        );
    } else if (fit == 2u) {
        destination_size = screen_size;
    }

    float2 start = float2(0.0f, 0.0f);
    float2 middle = (screen_size - destination_size) * 0.5f;
    float2 end = screen_size - destination_size;
    uint position = input.info & 15u;
    if (position == 0u) output.offset = float2(start.x, start.y);
    else if (position == 1u) output.offset = float2(middle.x, start.y);
    else if (position == 2u) output.offset = float2(end.x, start.y);
    else if (position == 3u) output.offset = float2(start.x, middle.y);
    else if (position == 4u) output.offset = middle;
    else if (position == 5u) output.offset = float2(end.x, middle.y);
    else if (position == 6u) output.offset = float2(start.x, end.y);
    else if (position == 7u) output.offset = float2(middle.x, end.y);
    else output.offset = end;

    output.scale = texture_size / destination_size;
    uint4 opaque_bg = unpack4u8(bg_color_packed);
    opaque_bg.a = 255u;
    float3 background_rgb = load_color(
        opaque_bg,
        (uniform_bools & USE_LINEAR_BLENDING) != 0u
    ).rgb;
    output.bg_color = float4(
        background_rgb,
        float(unpack4u8(bg_color_packed).a) / 255.0f
    );
    return output;
}

float4 bg_image_fragment(BgImageOut input) : SV_Target {
    uint width, height;
    image_texture.GetDimensions(width, height);
    float2 texture_size = float2(width, height);
    float2 coordinate = (input.position.xy - input.offset) * input.scale;

    bool inside = all(coordinate >= 0.0f) && all(coordinate <= texture_size);
    if (input.repeat_image != 0u) {
        coordinate = fmod(fmod(coordinate, texture_size) + texture_size, texture_size);
        inside = true;
    }

    float4 color = float4(0.0f, 0.0f, 0.0f, 0.0f);
    if (inside) {
        float2 uv = coordinate / texture_size;
        color = image_texture.SampleLevel(linear_sampler, uv, 0.0f);
    }
    if ((uniform_bools & USE_LINEAR_BLENDING) == 0u) color = unlinearize_color(color);
    color.rgb *= color.a;
    color *= min(input.opacity, 1.0f / max(input.bg_color.a, 0.0001f));
    color += max(float4(0.0f, 0.0f, 0.0f, 0.0f),
        float4(input.bg_color.rgb, 1.0f) * (1.0f - color.a));
    return color * input.bg_color.a;
}
