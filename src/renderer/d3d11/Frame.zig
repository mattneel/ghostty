//! One synchronous D3D11 immediate-context frame.

const Self = @This();

const std = @import("std");
const Direct3D11 = @import("../Direct3D11.zig");
const Renderer = @import("../generic.zig").Renderer(Direct3D11);
const RenderPass = @import("RenderPass.zig");
const Target = @import("Target.zig");

const log = std.log.scoped(.direct3d11);

renderer: *Renderer,
target: *Target,

pub fn begin(renderer: *Renderer, target: *Target) !Self {
    return .{ .renderer = renderer, .target = target };
}

pub fn renderPass(
    self: *const Self,
    attachments: []const RenderPass.Options.Attachment,
) RenderPass {
    return .begin(.{
        .context = self.renderer.api.context,
        .attachments = attachments,
    });
}

pub fn complete(self: *Self, sync: bool) void {
    const health = health: {
        self.renderer.api.present(self.target.*, sync) catch |err| {
            log.err("failed to present Direct3D frame error={}", .{err});
            break :health @import("../../renderer.zig").Health.unhealthy;
        };
        break :health @import("../../renderer.zig").Health.healthy;
    };
    self.renderer.frameCompleted(health);
}
