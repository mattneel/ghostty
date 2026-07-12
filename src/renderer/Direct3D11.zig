//! Graphics API wrapper for Direct3D 11 and a DXGI flip-model swap chain.

pub const Direct3D11 = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const apprt = @import("../apprt.zig");
const configpkg = @import("../config.zig");
const font = @import("../font/main.zig");
const rendererpkg = @import("../renderer.zig");
const Renderer = rendererpkg.GenericRenderer(Direct3D11);
const shadertoy = @import("shadertoy.zig");
const c = @import("../os/windows/c.zig").c;
const com = @import("d3d11/com.zig");
const FramePacer = @import("d3d11/FramePacer.zig");

pub const GraphicsAPI = Direct3D11;
pub const Target = @import("d3d11/Target.zig");
pub const Frame = @import("d3d11/Frame.zig");
pub const RenderPass = @import("d3d11/RenderPass.zig");
pub const Pipeline = @import("d3d11/Pipeline.zig");
const bufferpkg = @import("d3d11/buffer.zig");
pub const Buffer = bufferpkg.Buffer;
pub const Sampler = @import("d3d11/Sampler.zig");
pub const Texture = @import("d3d11/Texture.zig");
pub const shaders = @import("d3d11/shaders.zig");

pub const custom_shader_target: shadertoy.Target = .hlsl;
pub const custom_shader_y_is_down = true;
pub const swap_chain_count = 1;

const log = std.log.scoped(.direct3d11);
const swap_chain_format = c.DXGI_FORMAT_B8G8R8A8_UNORM;
const max_texture_size: u32 = c.D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION;

surface: *apprt.Surface,
device: *c.ID3D11Device,
context: *c.ID3D11DeviceContext,
factory: *c.IDXGIFactory2,
swap_chain: *c.IDXGISwapChain1,
back_buffer: ?*c.ID3D11Texture2D,
swap_width: u32,
swap_height: u32,
render_thread_id: std.atomic.Value(c.DWORD) = .init(0),
frame_pacer: ?FramePacer,
frame_wakeup: ?*@import("../global.zig").xev.Async = null,
vsync: bool,
blending: configpkg.Config.AlphaBlending,
defunct: bool = false,
frame_presented: bool = false,

pub fn init(_: Allocator, opts: rendererpkg.Options) !Direct3D11 {
    comptime if (builtin.os.tag != .windows)
        @compileError("Direct3D 11 is only available on Windows");

    return initForSurface(
        opts.rt_surface,
        opts.config.vsync,
        opts.config.blending,
    );
}

fn initForSurface(
    surface: *apprt.Surface,
    vsync: bool,
    blending: configpkg.Config.AlphaBlending,
) !Direct3D11 {
    return initForDriver(
        surface,
        vsync,
        blending,
        c.D3D_DRIVER_TYPE_HARDWARE,
    ) catch |hardware_err| {
        log.warn(
            "hardware D3D11 initialization failed, using WARP error={}",
            .{hardware_err},
        );
        return initForDriver(
            surface,
            vsync,
            blending,
            c.D3D_DRIVER_TYPE_WARP,
        );
    };
}

fn initForDriver(
    surface: *apprt.Surface,
    vsync: bool,
    blending: configpkg.Config.AlphaBlending,
    driver_type: c.D3D_DRIVER_TYPE,
) !Direct3D11 {
    const device_result = try createDevice(driver_type);
    errdefer {
        com.release(device_result.context);
        com.release(device_result.device);
    }

    const factory = try factoryForDevice(device_result.device);
    errdefer com.release(factory);

    const initial_size = try clientSize(surface.hwnd);
    const width = @max(@min(initial_size.width, max_texture_size), 1);
    const height = @max(@min(initial_size.height, max_texture_size), 1);
    var swap_chain = createSwapChain(
        factory,
        device_result.device,
        surface.hwnd,
        width,
        height,
        vsync,
    ) catch |err| {
        // createSwapChain may have created and released a flip-model chain
        // before a later setup call failed. Flush before WARP retries the same
        // HWND so DXGI observes that destruction synchronously.
        com.call(device_result.context, "Flush", .{});
        return err;
    };
    errdefer {
        if (swap_chain.frame_pacer) |*pacer| pacer.deinit();
        com.call(device_result.context, "ClearState", .{});
        com.release(swap_chain.interface);
        com.call(device_result.context, "Flush", .{});
    }

    const back_buffer = try getBackBuffer(swap_chain.interface);
    errdefer com.release(back_buffer);

    const driver_name = if (driver_type == c.D3D_DRIVER_TYPE_WARP)
        "warp"
    else
        "hardware";
    log.info("initialized D3D11 driver={s} feature_level=0x{x}", .{
        driver_name,
        @as(u32, @bitCast(device_result.feature_level)),
    });

    return .{
        .surface = surface,
        .device = device_result.device,
        .context = device_result.context,
        .factory = factory,
        .swap_chain = swap_chain.interface,
        .back_buffer = back_buffer,
        .swap_width = width,
        .swap_height = height,
        .frame_pacer = swap_chain.frame_pacer,
        .vsync = vsync,
        .blending = blending,
    };
}

pub fn deinit(self: *Direct3D11) void {
    if (self.defunct) {
        self.* = undefined;
        return;
    }
    self.releaseResources();
    self.* = undefined;
}

fn releaseResources(self: *Direct3D11) void {
    if (self.frame_pacer) |*pacer| pacer.deinit();
    self.frame_pacer = null;
    com.call(self.context, "ClearState", .{});
    com.releaseOptional(self.back_buffer);
    self.back_buffer = null;
    com.release(self.swap_chain);
    // D3D11 destruction is normally deferred. A flip-model chain must be
    // destroyed synchronously before another chain can target this HWND.
    com.call(self.context, "Flush", .{});
    com.release(self.factory);
    com.release(self.context);
    com.release(self.device);
    self.defunct = true;
}

/// Recreate the device and swap chain after all dependent generic-renderer
/// resources have been released. On failure this object remains safely
/// defunct so normal surface teardown can still run.
pub fn recover(self: *Direct3D11) !void {
    if (self.defunct) return error.Direct3DFailed;

    const surface = self.surface;
    const vsync = self.vsync;
    const blending = self.blending;
    const owner = self.render_thread_id.load(.acquire);
    const frame_wakeup = self.frame_wakeup;
    std.debug.assert(owner == c.GetCurrentThreadId());

    self.releaseResources();
    var replacement = try initForSurface(surface, vsync, blending);
    replacement.render_thread_id.store(owner, .release);
    self.* = replacement;
    if (frame_wakeup) |wakeup| try self.startFramePacing(wakeup);
}

pub fn isDeviceLostError(err: anyerror) bool {
    return err == error.DeviceLost;
}

pub fn threadEnter(self: *const Direct3D11, _: *apprt.Surface) !void {
    const owner = @constCast(&self.render_thread_id);
    std.debug.assert(owner.load(.acquire) == 0);
    owner.store(c.GetCurrentThreadId(), .release);
}

pub fn threadExit(self: *const Direct3D11) void {
    const owner = @constCast(&self.render_thread_id);
    std.debug.assert(owner.load(.acquire) == c.GetCurrentThreadId());
    owner.store(0, .release);
}

pub fn startFramePacing(
    self: *Direct3D11,
    draw_now: *@import("../global.zig").xev.Async,
) !void {
    std.debug.assert(self.frame_wakeup == null);
    const pacer = if (self.frame_pacer) |*value| value else return;
    try pacer.start(draw_now);
    self.frame_wakeup = draw_now;
}

pub fn stopFramePacing(self: *Direct3D11) void {
    if (self.frame_pacer) |*pacer| pacer.stop();
    self.frame_wakeup = null;
}

/// Stop waiting on a swap chain that may belong to a removed device while
/// retaining enough state for recover() to restart pacing on its replacement.
pub fn suspendFramePacing(self: *Direct3D11) void {
    if (self.frame_pacer) |*pacer| pacer.stop();
}

pub fn hasVsync(self: *const Direct3D11) bool {
    const pacer = self.frame_pacer orelse return false;
    return self.vsync and pacer.running();
}

pub fn requestFrame(self: *Direct3D11) !void {
    const pacer = if (self.frame_pacer) |*value| value else return;
    try pacer.request();
}

/// Cancel a paced draw that cannot begin because renderer state changed after
/// the frame pacer notified the render thread.
pub fn cancelFrame(self: *Direct3D11) void {
    if (self.frame_pacer) |*pacer| pacer.cancel();
}

pub fn drawFrameStart(self: *Direct3D11) void {
    const owner = self.render_thread_id.load(.acquire);
    if (owner != 0) std.debug.assert(owner == c.GetCurrentThreadId());
    self.frame_presented = false;
}

pub fn drawFrameEnd(self: *Direct3D11) void {
    if (self.frame_pacer) |*pacer| pacer.complete(self.frame_presented);
}

pub fn initShaders(
    self: *const Direct3D11,
    alloc: Allocator,
    custom_shaders: []const [:0]const u8,
) !shaders.Shaders {
    return .init(alloc, self.device, custom_shaders);
}

pub fn surfaceSize(self: *Direct3D11) !struct { width: u32, height: u32 } {
    const client_size = try clientSize(self.surface.hwnd);
    const size = .{
        .width = @min(client_size.width, max_texture_size),
        .height = @min(client_size.height, max_texture_size),
    };

    if (size.width > 0 and size.height > 0 and
        (size.width != self.swap_width or size.height != self.swap_height))
    {
        try self.resizeSwapChain(size.width, size.height);
    }
    return .{ .width = size.width, .height = size.height };
}

pub fn initTarget(self: *const Direct3D11, width: usize, height: usize) !Target {
    return .init(.{
        .device = self.device,
        .format = if (self.blending.isLinear())
            c.DXGI_FORMAT_B8G8R8A8_UNORM_SRGB
        else
            c.DXGI_FORMAT_B8G8R8A8_UNORM,
        .width = width,
        .height = height,
    });
}

pub fn present(self: *Direct3D11, target: Target, _: bool) !void {
    try self.presentTexture(target.texture);
}

/// Flip-model swap chains retain their presented buffer. Unlike OpenGL, a
/// redraw with unchanged state does not need to present the previous target.
pub fn presentLastTarget(_: *Direct3D11) !void {}

fn presentTexture(
    self: *Direct3D11,
    texture: *c.ID3D11Texture2D,
) !void {
    const back_buffer = self.back_buffer orelse return error.Direct3DFailed;
    com.call(self.context, "CopyResource", .{
        @as(*c.ID3D11Resource, @ptrCast(back_buffer)),
        @as(*c.ID3D11Resource, @ptrCast(texture)),
    });

    const hr = com.call(self.swap_chain, "Present", .{
        @as(c.UINT, if (self.vsync) 1 else 0),
        0,
    });
    if (hr == c.DXGI_STATUS_OCCLUDED) return;
    if (com.failed(hr)) {
        if (com.isDeviceLost(hr)) {
            const reason = com.call(self.device, "GetDeviceRemovedReason", .{});
            log.err("D3D11 device lost present=0x{x} reason=0x{x}", .{
                com.unsigned(hr),
                com.unsigned(reason),
            });
            return error.DeviceLost;
        }
        log.err("DXGI Present failed hresult=0x{x}", .{com.unsigned(hr)});
        return error.Direct3DFailed;
    }
    self.frame_presented = true;
}

pub inline fn bufferOptions(self: Direct3D11) bufferpkg.Options {
    return .{ .device = self.device, .context = self.context, .kind = .vertex };
}

pub inline fn uniformBufferOptions(self: Direct3D11) bufferpkg.Options {
    return .{ .device = self.device, .context = self.context, .kind = .constant };
}

pub inline fn bgBufferOptions(self: Direct3D11) bufferpkg.Options {
    return .{ .device = self.device, .context = self.context, .kind = .structured };
}

pub const instanceBufferOptions = bufferOptions;
pub const fgBufferOptions = bufferOptions;
pub const imageBufferOptions = bufferOptions;
pub const bgImageBufferOptions = bufferOptions;

pub inline fn textureOptions(self: Direct3D11) Texture.Options {
    return .{
        .device = self.device,
        .context = self.context,
        .format = if (self.blending.isLinear())
            c.DXGI_FORMAT_B8G8R8A8_UNORM_SRGB
        else
            c.DXGI_FORMAT_B8G8R8A8_UNORM,
        .bytes_per_pixel = 4,
        .render_target = true,
    };
}

pub inline fn samplerOptions(self: Direct3D11) Sampler.Options {
    return .{ .device = self.device, .filter = .linear };
}

pub const ImageTextureFormat = enum { gray, rgba, bgra };

pub inline fn imageTextureOptions(
    self: Direct3D11,
    format: ImageTextureFormat,
    srgb: bool,
) Texture.Options {
    return .{
        .device = self.device,
        .context = self.context,
        .format = switch (format) {
            .gray => c.DXGI_FORMAT_R8_UNORM,
            .rgba => if (srgb)
                c.DXGI_FORMAT_R8G8B8A8_UNORM_SRGB
            else
                c.DXGI_FORMAT_R8G8B8A8_UNORM,
            .bgra => if (srgb)
                c.DXGI_FORMAT_B8G8R8A8_UNORM_SRGB
            else
                c.DXGI_FORMAT_B8G8R8A8_UNORM,
        },
        .bytes_per_pixel = if (format == .gray) 1 else 4,
    };
}

pub fn initAtlasTexture(
    self: *const Direct3D11,
    atlas: *const font.Atlas,
) Texture.Error!Texture {
    return Texture.init(.{
        .device = self.device,
        .context = self.context,
        .format = switch (atlas.format) {
            .grayscale => c.DXGI_FORMAT_R8_UNORM,
            .bgra => c.DXGI_FORMAT_B8G8R8A8_UNORM_SRGB,
            else => @panic("unsupported atlas format for Direct3D 11"),
        },
        .bytes_per_pixel = switch (atlas.format) {
            .grayscale => 1,
            .bgra => 4,
            else => unreachable,
        },
    }, atlas.size, atlas.size, null);
}

pub inline fn beginFrame(
    _: *const Direct3D11,
    renderer: *Renderer,
    target: *Target,
) !Frame {
    return .begin(renderer, target);
}

fn resizeSwapChain(self: *Direct3D11, width: u32, height: u32) !void {
    // ResizeBuffers requires every direct and indirect back-buffer reference
    // to be gone. Clearing the immediate context is the SDK-documented way to
    // release bindings before dropping our direct GetBuffer reference.
    com.call(self.context, "ClearState", .{});
    com.releaseOptional(self.back_buffer);
    self.back_buffer = null;

    const hr = resizeBuffers(
        self.swap_chain,
        self.frame_pacer != null,
        width,
        height,
    );
    if (com.failed(hr)) {
        log.err("DXGI ResizeBuffers failed size={}x{} hresult=0x{x}", .{
            width,
            height,
            com.unsigned(hr),
        });
        if (com.isDeviceLost(hr)) return error.DeviceLost;

        // A failed ResizeBuffers call leaves the original buffers intact. Get
        // our reference back so a transient/non-device error cannot strand the
        // renderer with a valid swap chain but no presentable back buffer.
        self.back_buffer = getBackBuffer(self.swap_chain) catch |restore_err| {
            log.err("unable to reacquire the DXGI back buffer error={}", .{restore_err});
            return restore_err;
        };
        return error.Direct3DFailed;
    }

    self.back_buffer = try getBackBuffer(self.swap_chain);
    self.swap_width = width;
    self.swap_height = height;
}

fn resizeBuffers(
    swap_chain: *c.IDXGISwapChain1,
    frame_paced: bool,
    width: u32,
    height: u32,
) c.HRESULT {
    return com.call(swap_chain, "ResizeBuffers", .{
        0,
        width,
        height,
        c.DXGI_FORMAT_UNKNOWN,
        @as(c.UINT, if (frame_paced)
            c.DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT
        else
            0),
    });
}

fn clientSize(hwnd: c.HWND) !struct { width: u32, height: u32 } {
    var rect: c.RECT = undefined;
    if (c.GetClientRect(hwnd, &rect) == 0) return error.GetClientRectFailed;
    return .{
        .width = @intCast(@max(0, rect.right - rect.left)),
        .height = @intCast(@max(0, rect.bottom - rect.top)),
    };
}

fn getBackBuffer(swap_chain: *c.IDXGISwapChain1) !*c.ID3D11Texture2D {
    var buffer_any: ?*anyopaque = null;
    try com.check(com.call(swap_chain, "GetBuffer", .{
        0,
        &c.IID_ID3D11Texture2D,
        &buffer_any,
    }));
    return @ptrCast(@alignCast(buffer_any orelse return error.Direct3DFailed));
}

/// DXGI requires the swap chain to be created by the factory associated with
/// the device's adapter. Creating an unrelated factory happens to work on many
/// single-adapter systems but is not a valid multi-adapter/WARP setup.
fn factoryForDevice(device: *c.ID3D11Device) !*c.IDXGIFactory2 {
    var dxgi_device_any: ?*anyopaque = null;
    try com.check(com.call(device, "QueryInterface", .{
        &c.IID_IDXGIDevice,
        &dxgi_device_any,
    }));
    const dxgi_device: *c.IDXGIDevice = @ptrCast(@alignCast(
        dxgi_device_any orelse return error.Direct3DFailed,
    ));
    defer com.release(dxgi_device);

    var adapter_raw: [*c]c.IDXGIAdapter = null;
    try com.check(com.call(dxgi_device, "GetAdapter", .{&adapter_raw}));
    const adapter: *c.IDXGIAdapter = adapter_raw orelse
        return error.Direct3DFailed;
    defer com.release(adapter);
    logAdapter(adapter);

    var factory_any: ?*anyopaque = null;
    try com.check(com.call(adapter, "GetParent", .{
        &c.IID_IDXGIFactory2,
        &factory_any,
    }));
    return @ptrCast(@alignCast(factory_any orelse
        return error.Direct3DFailed));
}

fn logAdapter(adapter: *c.IDXGIAdapter) void {
    var desc: c.DXGI_ADAPTER_DESC = undefined;
    const hr = com.call(adapter, "GetDesc", .{&desc});
    if (com.failed(hr)) return;

    const units = std.mem.sliceTo(&desc.Description, 0);
    var name_buffer: [512]u8 = undefined;
    const name_len = std.unicode.utf16LeToUtf8(
        &name_buffer,
        units,
    ) catch return;
    log.info(
        "D3D11 adapter={s} vendor=0x{x} device=0x{x} dedicated_video_memory={d}",
        .{
            name_buffer[0..name_len],
            desc.VendorId,
            desc.DeviceId,
            desc.DedicatedVideoMemory,
        },
    );
}

fn createSwapChain(
    factory: *c.IDXGIFactory2,
    device: *c.ID3D11Device,
    hwnd: c.HWND,
    width: u32,
    height: u32,
    vsync: bool,
) !struct {
    interface: *c.IDXGISwapChain1,
    frame_pacer: ?FramePacer,
} {
    const desc: c.DXGI_SWAP_CHAIN_DESC1 = .{
        .Width = width,
        .Height = height,
        .Format = swap_chain_format,
        .Stereo = 0,
        .SampleDesc = .{ .Count = 1, .Quality = 0 },
        .BufferUsage = c.DXGI_USAGE_RENDER_TARGET_OUTPUT,
        .BufferCount = 2,
        .Scaling = c.DXGI_SCALING_STRETCH,
        .SwapEffect = c.DXGI_SWAP_EFFECT_FLIP_DISCARD,
        .AlphaMode = c.DXGI_ALPHA_MODE_IGNORE,
        .Flags = if (vsync)
            c.DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT
        else
            0,
    };

    var swap_chain_raw: [*c]c.IDXGISwapChain1 = null;
    try com.check(com.call(factory, "CreateSwapChainForHwnd", .{
        @as(*c.IUnknown, @ptrCast(device)),
        hwnd,
        &desc,
        null,
        null,
        &swap_chain_raw,
    }));
    const swap_chain: *c.IDXGISwapChain1 = swap_chain_raw orelse
        return error.Direct3DFailed;
    errdefer com.release(swap_chain);

    var frame_pacer: ?FramePacer = null;
    errdefer if (frame_pacer) |*pacer| pacer.deinit();
    if (vsync) {
        var swap_chain_2_any: ?*anyopaque = null;
        try com.check(com.call(swap_chain, "QueryInterface", .{
            &c.IID_IDXGISwapChain2,
            &swap_chain_2_any,
        }));
        const swap_chain_2: *c.IDXGISwapChain2 = @ptrCast(@alignCast(
            swap_chain_2_any orelse return error.Direct3DFailed,
        ));
        defer com.release(swap_chain_2);

        try com.check(com.call(swap_chain_2, "SetMaximumFrameLatency", .{1}));
        const frame_latency = com.call(
            swap_chain_2,
            "GetFrameLatencyWaitableObject",
            .{},
        ) orelse return error.Direct3DFailed;
        frame_pacer = .init(frame_latency);
    }

    try com.check(com.call(factory, "MakeWindowAssociation", .{
        hwnd,
        c.DXGI_MWA_NO_ALT_ENTER,
    }));
    return .{
        .interface = swap_chain,
        .frame_pacer = frame_pacer,
    };
}

const DeviceResult = struct {
    device: *c.ID3D11Device,
    context: *c.ID3D11DeviceContext,
    feature_level: c.D3D_FEATURE_LEVEL,
};

fn createDevice(driver: c.D3D_DRIVER_TYPE) !DeviceResult {
    const levels = [_]c.D3D_FEATURE_LEVEL{
        c.D3D_FEATURE_LEVEL_11_1,
        c.D3D_FEATURE_LEVEL_11_0,
    };
    var device_raw: [*c]c.ID3D11Device = null;
    var context_raw: [*c]c.ID3D11DeviceContext = null;
    var feature_level: c.D3D_FEATURE_LEVEL = undefined;

    const hr = c.D3D11CreateDevice(
        null,
        driver,
        null,
        c.D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        &levels,
        levels.len,
        c.D3D11_SDK_VERSION,
        &device_raw,
        &feature_level,
        &context_raw,
    );
    if (com.failed(hr)) {
        if (context_raw) |context| com.release(context);
        if (device_raw) |device| com.release(device);
        log.warn("D3D11CreateDevice failed driver={} hresult=0x{x}", .{
            driver,
            com.unsigned(hr),
        });
        return error.Direct3DFailed;
    }

    const device = device_raw orelse {
        if (context_raw) |context| com.release(context);
        return error.Direct3DFailed;
    };
    const context = context_raw orelse {
        com.release(device);
        return error.Direct3DFailed;
    };

    return .{
        .device = device,
        .context = context,
        .feature_level = feature_level,
    };
}

test "Direct3D 11 WARP fallback device" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const result = try createDevice(c.D3D_DRIVER_TYPE_WARP);
    defer com.release(result.context);
    defer com.release(result.device);
    try std.testing.expect(result.feature_level == c.D3D_FEATURE_LEVEL_11_0 or
        result.feature_level == c.D3D_FEATURE_LEVEL_11_1);
}

test "Direct3D device-loss error classification" {
    try std.testing.expect(isDeviceLostError(error.DeviceLost));
    try std.testing.expect(!isDeviceLostError(error.Direct3DFailed));
}

test "Direct3D 11 hidden swap-chain smoke" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    const instance = c.GetModuleHandleW(null) orelse
        return error.GetModuleHandleFailed;
    const hwnd = c.CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        std.unicode.utf8ToUtf16LeStringLiteral("Ghostty D3D smoke"),
        c.WS_OVERLAPPEDWINDOW,
        0,
        0,
        64,
        64,
        null,
        null,
        @ptrCast(instance),
        null,
    ) orelse return error.CreateWindowFailed;
    defer _ = c.DestroyWindow(hwnd);

    const result = try createDevice(c.D3D_DRIVER_TYPE_WARP);
    defer {
        com.release(result.context);
        com.release(result.device);
    }
    var builtins = try shaders.Shaders.init(
        std.testing.allocator,
        result.device,
        &.{},
    );
    defer builtins.deinit(std.testing.allocator);

    const factory = try factoryForDevice(result.device);
    defer com.release(factory);
    var swap_chain = try createSwapChain(
        factory,
        result.device,
        hwnd,
        64,
        64,
        true,
    );
    defer {
        if (swap_chain.frame_pacer) |*pacer| pacer.deinit();
        com.call(result.context, "ClearState", .{});
        com.release(swap_chain.interface);
        com.call(result.context, "Flush", .{});
    }

    var desc: c.DXGI_SWAP_CHAIN_DESC1 = undefined;
    try com.check(com.call(swap_chain.interface, "GetDesc1", .{&desc}));
    try std.testing.expectEqual(@as(c.UINT, 2), desc.BufferCount);
    try std.testing.expectEqual(c.DXGI_SWAP_EFFECT_FLIP_DISCARD, desc.SwapEffect);
    try std.testing.expect(desc.Flags &
        c.DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT != 0);
    try std.testing.expect(swap_chain.frame_pacer != null);

    var swap_chain_2_any: ?*anyopaque = null;
    try com.check(com.call(swap_chain.interface, "QueryInterface", .{
        &c.IID_IDXGISwapChain2,
        &swap_chain_2_any,
    }));
    const swap_chain_2: *c.IDXGISwapChain2 = @ptrCast(@alignCast(
        swap_chain_2_any orelse return error.Direct3DFailed,
    ));
    defer com.release(swap_chain_2);
    var frame_latency: c.UINT = 0;
    try com.check(com.call(swap_chain_2, "GetMaximumFrameLatency", .{
        &frame_latency,
    }));
    try std.testing.expectEqual(@as(c.UINT, 1), frame_latency);

    const first_buffer = try getBackBuffer(swap_chain.interface);
    com.release(first_buffer);
    try com.check(resizeBuffers(
        swap_chain.interface,
        true,
        80,
        48,
    ));
    const resized_buffer = try getBackBuffer(swap_chain.interface);
    com.release(resized_buffer);

    try com.check(com.call(swap_chain.interface, "GetDesc1", .{&desc}));
    try std.testing.expectEqual(@as(c.UINT, 2), desc.BufferCount);
    try std.testing.expectEqual(@as(c.UINT, 80), desc.Width);
    try std.testing.expectEqual(@as(c.UINT, 48), desc.Height);
    try std.testing.expect(desc.Flags &
        c.DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT != 0);
}
