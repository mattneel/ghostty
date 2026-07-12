//! Dynamic D3D11 buffers used by the generic renderer.

const std = @import("std");
const c = @import("../../os/windows/c.zig").c;
const com = @import("com.zig");

pub const Kind = enum {
    constant,
    vertex,
    structured,
};

pub const Options = struct {
    device: *c.ID3D11Device,
    context: *c.ID3D11DeviceContext,
    kind: Kind,
};

pub const Handle = struct {
    resource: *c.ID3D11Buffer,
    srv: ?*c.ID3D11ShaderResourceView,
    stride: u32,
    kind: Kind,
};

pub fn Buffer(comptime T: type) type {
    return struct {
        const Self = @This();

        buffer: Handle,
        opts: Options,
        len: usize,

        pub fn init(opts: Options, len: usize) !Self {
            const capacity = @max(len, 1);
            return .{
                .buffer = try createHandle(opts, capacity),
                .opts = opts,
                .len = capacity,
            };
        }

        pub fn initFill(opts: Options, data: []const T) !Self {
            var self = try init(opts, data.len);
            errdefer self.deinit();
            try self.sync(data);
            return self;
        }

        pub fn deinit(self: Self) void {
            com.releaseOptional(self.buffer.srv);
            com.release(self.buffer.resource);
        }

        pub fn sync(self: *Self, data: []const T) !void {
            try self.ensureCapacity(data.len);
            var lists = [_]std.ArrayListUnmanaged(T){.{
                .items = @constCast(data),
                .capacity = data.len,
            }};
            _ = try self.syncFromArrayLists(&lists);
        }

        pub fn syncFromArrayLists(
            self: *Self,
            lists: []const std.ArrayListUnmanaged(T),
        ) !usize {
            var total_len: usize = 0;
            for (lists) |list| total_len = try std.math.add(
                usize,
                total_len,
                list.items.len,
            );

            try self.ensureCapacity(total_len);

            var mapped: c.D3D11_MAPPED_SUBRESOURCE = undefined;
            try com.check(com.call(self.opts.context, "Map", .{
                @as(*c.ID3D11Resource, @ptrCast(self.buffer.resource)),
                0,
                c.D3D11_MAP_WRITE_DISCARD,
                0,
                &mapped,
            }));
            defer com.call(self.opts.context, "Unmap", .{
                @as(*c.ID3D11Resource, @ptrCast(self.buffer.resource)),
                0,
            });

            const destination: [*]u8 = @ptrCast(mapped.pData orelse
                return error.Direct3DFailed);
            var offset: usize = 0;
            for (lists) |list| {
                const source = std.mem.sliceAsBytes(list.items);
                @memcpy(destination[offset..][0..source.len], source);
                offset += source.len;
            }

            return total_len;
        }

        fn ensureCapacity(self: *Self, required: usize) !void {
            if (required <= self.len) return;

            const doubled = std.math.mul(usize, required, 2) catch required;
            const replacement = try createHandle(self.opts, doubled);

            com.releaseOptional(self.buffer.srv);
            com.release(self.buffer.resource);
            self.buffer = replacement;
            self.len = doubled;
        }

        fn createHandle(opts: Options, capacity: usize) !Handle {
            const element_size = @sizeOf(T);
            const raw_byte_width = try std.math.mul(usize, capacity, element_size);
            const byte_width = switch (opts.kind) {
                .constant => std.mem.alignForward(usize, raw_byte_width, 16),
                .vertex, .structured => raw_byte_width,
            };
            if (byte_width > std.math.maxInt(c.UINT)) return error.BufferTooLarge;
            if (opts.kind == .constant and byte_width > 64 * 1024)
                return error.BufferTooLarge;
            if (element_size > std.math.maxInt(c.UINT)) return error.BufferTooLarge;

            const bind_flags: c.UINT = switch (opts.kind) {
                .constant => @intCast(c.D3D11_BIND_CONSTANT_BUFFER),
                .vertex => @intCast(c.D3D11_BIND_VERTEX_BUFFER),
                .structured => @intCast(c.D3D11_BIND_SHADER_RESOURCE),
            };

            const desc: c.D3D11_BUFFER_DESC = .{
                .ByteWidth = @intCast(byte_width),
                .Usage = c.D3D11_USAGE_DYNAMIC,
                .BindFlags = bind_flags,
                .CPUAccessFlags = @intCast(c.D3D11_CPU_ACCESS_WRITE),
                .MiscFlags = if (opts.kind == .structured)
                    @as(c.UINT, @intCast(c.D3D11_RESOURCE_MISC_BUFFER_STRUCTURED))
                else
                    0,
                .StructureByteStride = if (opts.kind == .structured)
                    @intCast(element_size)
                else
                    0,
            };

            var resource_raw: [*c]c.ID3D11Buffer = null;
            try com.check(com.call(opts.device, "CreateBuffer", .{
                &desc,
                null,
                &resource_raw,
            }));
            const resource: *c.ID3D11Buffer = resource_raw orelse
                return error.Direct3DFailed;
            errdefer com.release(resource);

            var srv: ?*c.ID3D11ShaderResourceView = null;
            if (opts.kind == .structured) {
                var srv_raw: [*c]c.ID3D11ShaderResourceView = null;
                try com.check(com.call(opts.device, "CreateShaderResourceView", .{
                    @as(*c.ID3D11Resource, @ptrCast(resource)),
                    null,
                    &srv_raw,
                }));
                srv = srv_raw orelse return error.Direct3DFailed;
            }

            return .{
                .resource = resource,
                .srv = srv,
                .stride = @intCast(element_size),
                .kind = opts.kind,
            };
        }
    };
}
