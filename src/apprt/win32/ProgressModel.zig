//! Pure transition model for native Win32 terminal progress presentation.

const ProgressModel = @This();

const std = @import("std");
const terminal = @import("../../terminal/main.zig");

pub const Report = terminal.osc.Command.ProgressReport;

pub const Kind = enum {
    hidden,
    determinate_normal,
    determinate_error,
    determinate_paused,
    marquee_normal,
    marquee_error,
};

kind: Kind = .hidden,
position: u8 = 0,
generation: u64 = 0,

pub fn apply(self: *ProgressModel, report: Report) void {
    self.bumpGeneration();
    switch (report.state) {
        .remove => {
            self.kind = .hidden;
            self.position = 0;
        },
        .set => if (report.progress) |value| {
            self.position = clamp(value);
            self.kind = .determinate_normal;
        } else {
            self.kind = .marquee_normal;
        },
        .@"error" => if (report.progress) |value| {
            self.position = clamp(value);
            self.kind = .determinate_error;
        } else {
            self.kind = .marquee_error;
        },
        .indeterminate => self.kind = .marquee_normal,
        .pause => {
            if (report.progress) |value| self.position = clamp(value);
            self.kind = .determinate_paused;
        },
    }
}

pub fn clear(self: *ProgressModel) void {
    self.bumpGeneration();
    self.kind = .hidden;
    self.position = 0;
}

/// Expire only the report generation for which a timer was created. Returns
/// true when visible state was actually cleared.
pub fn expire(self: *ProgressModel, expected_generation: u64) bool {
    if (self.generation != expected_generation or self.kind == .hidden)
        return false;
    self.clear();
    return true;
}

pub fn visible(self: *const ProgressModel) bool {
    return self.kind != .hidden;
}

pub fn marquee(self: *const ProgressModel) bool {
    return switch (self.kind) {
        .marquee_normal, .marquee_error => true,
        else => false,
    };
}

pub fn summary(self: *const ProgressModel, buffer: *[64]u8) []const u8 {
    return switch (self.kind) {
        .hidden => "",
        .determinate_normal => std.fmt.bufPrint(
            buffer,
            "Progress: {d}%",
            .{self.position},
        ) catch "",
        .determinate_error => std.fmt.bufPrint(
            buffer,
            "Progress failed: {d}%",
            .{self.position},
        ) catch "",
        .determinate_paused => std.fmt.bufPrint(
            buffer,
            "Progress paused: {d}%",
            .{self.position},
        ) catch "",
        .marquee_normal => "Progress: in progress",
        .marquee_error => "Progress failed: in progress",
    };
}

fn bumpGeneration(self: *ProgressModel) void {
    self.generation +%= 1;
    if (self.generation == 0) self.generation = 1;
}

fn clamp(value: u8) u8 {
    return @min(value, 100);
}

test "ProgressModel maps every report state and clamps values" {
    const testing = std.testing;
    var model: ProgressModel = .{};
    try testing.expect(!model.visible());

    model.apply(.{ .state = .set, .progress = 140 });
    try testing.expectEqual(Kind.determinate_normal, model.kind);
    try testing.expectEqual(@as(u8, 100), model.position);
    try testing.expect(!model.marquee());

    model.apply(.{ .state = .@"error", .progress = 42 });
    try testing.expectEqual(Kind.determinate_error, model.kind);
    try testing.expectEqual(@as(u8, 42), model.position);

    model.apply(.{ .state = .set });
    try testing.expectEqual(Kind.marquee_normal, model.kind);
    try testing.expect(model.marquee());
    try testing.expectEqual(@as(u8, 42), model.position);

    model.apply(.{ .state = .@"error" });
    try testing.expectEqual(Kind.marquee_error, model.kind);
    try testing.expectEqual(@as(u8, 42), model.position);

    model.apply(.{ .state = .indeterminate, .progress = 99 });
    try testing.expectEqual(Kind.marquee_normal, model.kind);
    try testing.expectEqual(@as(u8, 42), model.position);

    model.apply(.{ .state = .pause });
    try testing.expectEqual(Kind.determinate_paused, model.kind);
    try testing.expectEqual(@as(u8, 42), model.position);

    model.apply(.{ .state = .pause, .progress = 8 });
    try testing.expectEqual(@as(u8, 8), model.position);

    model.apply(.{ .state = .remove, .progress = 99 });
    try testing.expectEqual(Kind.hidden, model.kind);
    try testing.expectEqual(@as(u8, 0), model.position);
}

test "ProgressModel rejects stale expiry generations" {
    const testing = std.testing;
    var model: ProgressModel = .{};
    model.apply(.{ .state = .set, .progress = 1 });
    const old = model.generation;
    model.apply(.{ .state = .set, .progress = 2 });
    try testing.expect(!model.expire(old));
    try testing.expectEqual(@as(u8, 2), model.position);

    const current = model.generation;
    try testing.expect(model.expire(current));
    try testing.expect(!model.visible());
    try testing.expect(!model.expire(current));
}

test "ProgressModel clear and summaries are deterministic" {
    const testing = std.testing;
    var model: ProgressModel = .{};
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("", model.summary(&buffer));

    model.apply(.{ .state = .set, .progress = 35 });
    try testing.expectEqualStrings("Progress: 35%", model.summary(&buffer));
    model.apply(.{ .state = .@"error", .progress = 9 });
    try testing.expectEqualStrings("Progress failed: 9%", model.summary(&buffer));
    model.apply(.{ .state = .pause });
    try testing.expectEqualStrings("Progress paused: 9%", model.summary(&buffer));
    model.apply(.{ .state = .indeterminate });
    try testing.expectEqualStrings("Progress: in progress", model.summary(&buffer));
    model.apply(.{ .state = .@"error" });
    try testing.expectEqualStrings(
        "Progress failed: in progress",
        model.summary(&buffer),
    );
    model.clear();
    model.clear();
    try testing.expectEqualStrings("", model.summary(&buffer));
}
