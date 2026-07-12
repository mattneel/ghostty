//! DXGI frame-latency wait integration.
//!
//! A dedicated waiter keeps the renderer event loop free to absorb newer
//! terminal state while DXGI finishes presenting the previous frame. Render
//! requests coalesce through an auto-reset event; once both a request and a
//! frame slot are available, draw_now presents the newest accumulated state.

const Self = @This();

const std = @import("std");
const xev = @import("../../global.zig").xev;
const c = @import("../../os/windows/c.zig").c;

const log = std.log.scoped(.direct3d11);

frame_latency: c.HANDLE,
stop_event: ?c.HANDLE = null,
request_event: ?c.HANDLE = null,
completion_event: ?c.HANDLE = null,
thread: ?std.Thread = null,
draw_now: ?*xev.Async = null,
active: std.atomic.Value(bool) = .init(false),
awaiting_completion: std.atomic.Value(bool) = .init(false),
completion_presented: std.atomic.Value(bool) = .init(false),

pub fn init(frame_latency: c.HANDLE) Self {
    return .{ .frame_latency = frame_latency };
}

pub fn deinit(self: *Self) void {
    self.stop();
    if (c.CloseHandle(self.frame_latency) == 0) {
        log.warn("unable to close DXGI frame-latency handle error={d}", .{
            c.GetLastError(),
        });
    }
    self.* = undefined;
}

pub fn start(self: *Self, draw_now: *xev.Async) !void {
    std.debug.assert(self.thread == null);
    std.debug.assert(self.stop_event == null);
    std.debug.assert(self.request_event == null);
    std.debug.assert(self.completion_event == null);
    std.debug.assert(self.draw_now == null);
    std.debug.assert(!self.active.load(.acquire));
    std.debug.assert(!self.awaiting_completion.load(.acquire));

    const stop_event = c.CreateEventW(null, 1, 0, null) orelse
        return error.CreateEventFailed;
    errdefer _ = c.CloseHandle(stop_event);
    const request_event = c.CreateEventW(null, 0, 0, null) orelse
        return error.CreateEventFailed;
    errdefer _ = c.CloseHandle(request_event);
    const completion_event = c.CreateEventW(null, 0, 0, null) orelse
        return error.CreateEventFailed;
    errdefer _ = c.CloseHandle(completion_event);

    self.stop_event = stop_event;
    self.request_event = request_event;
    self.completion_event = completion_event;
    self.draw_now = draw_now;
    self.active.store(true, .release);
    errdefer {
        self.stop_event = null;
        self.request_event = null;
        self.completion_event = null;
        self.draw_now = null;
        self.active.store(false, .release);
    }
    self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
    self.thread.?.setName("d3d11-frame-pacer") catch {};
}

/// Coalesce renderer activity into one wait for the next available DXGI frame.
pub fn request(self: *Self) !void {
    const event = self.request_event orelse return error.FramePacerNotRunning;
    if (c.SetEvent(event) == 0) {
        self.active.store(false, .release);
        return error.SetEventFailed;
    }
}

/// Complete the draw released by this pacer. A skipped draw retains its
/// already-acquired frame slot so the next request does not wait for a
/// presentation that never happened.
pub fn complete(self: *Self, presented: bool) void {
    if (self.awaiting_completion.cmpxchgStrong(
        true,
        false,
        .acquire,
        .monotonic,
    ) != null) return;
    self.completion_presented.store(presented, .release);

    const event = self.completion_event orelse return;
    if (c.SetEvent(event) == 0) {
        self.active.store(false, .release);
        log.warn("unable to complete D3D11 paced frame error={d}", .{
            c.GetLastError(),
        });
    }
}

/// Cancel the draw released by this pacer without consuming the acquired
/// frame slot. This is required when renderer state changes after draw_now is
/// notified but before the renderer begins the frame, such as when a window is
/// hidden or minimized.
pub fn cancel(self: *Self) void {
    self.complete(false);
}

pub fn stop(self: *Self) void {
    const thread = self.thread orelse return;
    const stop_event = self.stop_event.?;
    const request_event = self.request_event.?;
    const completion_event = self.completion_event.?;

    if (c.SetEvent(stop_event) == 0) {
        log.warn("unable to stop D3D11 frame pacer error={d}", .{
            c.GetLastError(),
        });
    }
    thread.join();

    if (c.CloseHandle(completion_event) == 0) {
        log.warn("unable to close D3D11 frame-completion event error={d}", .{
            c.GetLastError(),
        });
    }
    if (c.CloseHandle(request_event) == 0) {
        log.warn("unable to close D3D11 frame-request event error={d}", .{
            c.GetLastError(),
        });
    }
    if (c.CloseHandle(stop_event) == 0) {
        log.warn("unable to close D3D11 frame-pacer event error={d}", .{
            c.GetLastError(),
        });
    }
    self.thread = null;
    self.stop_event = null;
    self.request_event = null;
    self.completion_event = null;
    self.draw_now = null;
    self.awaiting_completion.store(false, .release);
    self.active.store(false, .release);
}

pub fn running(self: *const Self) bool {
    return self.active.load(.acquire);
}

fn threadMain(self: *Self) void {
    defer self.active.store(false, .release);

    const request_handles = [_]c.HANDLE{
        self.stop_event.?,
        self.request_event.?,
    };
    const frame_handles = [_]c.HANDLE{
        self.stop_event.?,
        self.frame_latency,
    };
    const completion_handles = [_]c.HANDLE{
        self.stop_event.?,
        self.completion_event.?,
    };

    var frame_slot_available = false;
    while (true) {
        switch (wait(&request_handles)) {
            .stop => return,
            .ready => {},
            .failed => return,
        }

        if (!frame_slot_available) {
            switch (wait(&frame_handles)) {
                .stop => return,
                .ready => frame_slot_available = true,
                .failed => return,
            }
        }

        self.awaiting_completion.store(true, .release);
        self.draw_now.?.notify() catch |err| {
            self.awaiting_completion.store(false, .release);
            log.warn("unable to notify renderer of a DXGI frame error={}", .{err});
            return;
        };

        switch (wait(&completion_handles)) {
            .stop => return,
            .ready => frame_slot_available =
                !self.completion_presented.load(.acquire),
            .failed => return,
        }
    }
}

const WaitResult = enum { stop, ready, failed };

fn wait(handles: *const [2]c.HANDLE) WaitResult {
    return switch (c.WaitForMultipleObjects(
        handles.len,
        handles,
        0,
        c.INFINITE,
    )) {
        c.WAIT_OBJECT_0 => .stop,
        c.WAIT_OBJECT_0 + 1 => .ready,
        c.WAIT_FAILED => failed: {
            log.warn("D3D11 frame-pacer wait failed error={d}", .{
                c.GetLastError(),
            });
            break :failed .failed;
        },
        else => |result| failed: {
            log.warn("unexpected D3D11 frame-pacer wait result={d}", .{result});
            break :failed .failed;
        },
    };
}

test "D3D11 frame pacer stops while waiting for a frame" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;

    const frame_latency = c.CreateEventW(null, 0, 0, null) orelse
        return error.CreateEventFailed;
    var pacer: Self = .init(frame_latency);
    defer pacer.deinit();

    var draw_now = try xev.Async.init();
    defer draw_now.deinit();

    try std.testing.expectError(error.FramePacerNotRunning, pacer.request());
    try pacer.start(&draw_now);
    try std.testing.expect(pacer.running());
    try pacer.request();
    pacer.stop();
    try std.testing.expect(!pacer.running());
    try std.testing.expectError(error.FramePacerNotRunning, pacer.request());
}

test "D3D11 frame pacer resumes after a draw is canceled while hidden" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;

    const frame_latency = c.CreateEventW(null, 0, 1, null) orelse
        return error.CreateEventFailed;
    var pacer: Self = .init(frame_latency);
    defer pacer.deinit();

    var draw_now = try xev.Async.init();
    defer draw_now.deinit();

    try pacer.start(&draw_now);
    try pacer.request();
    try waitForDraw(&pacer);
    pacer.cancel();

    // Simulate restoring the window. No additional DXGI signal is needed
    // because hiding canceled the prior draw before it consumed the slot.
    try pacer.request();
    try waitForDraw(&pacer);
    pacer.complete(true);

    // A presented frame consumes the slot, so another request must remain
    // blocked until DXGI signals again.
    try pacer.request();
    std.Thread.sleep(10 * std.time.ns_per_ms);
    try std.testing.expect(!pacer.awaiting_completion.load(.acquire));
    if (c.SetEvent(frame_latency) == 0) return error.SetEventFailed;
    try waitForDraw(&pacer);
    pacer.complete(true);
}

fn waitForDraw(self: *const Self) !void {
    for (0..1000) |_| {
        if (self.awaiting_completion.load(.acquire)) return;
        if (!self.running()) return error.FramePacerStopped;
        std.Thread.sleep(std.time.ns_per_ms);
    }
    return error.FramePacerTimeout;
}
