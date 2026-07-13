const std = @import("std");
const Allocator = std.mem.Allocator;
const xev = @import("../global.zig").xev;
const configpkg = @import("../config.zig");
const renderer = @import("../renderer.zig");
const termio = @import("../termio.zig");
const BlockingQueue = @import("../datastruct/main.zig").BlockingQueue;

const log = std.log.scoped(.io_writer);

/// A queue used for storing messages that is periodically drained.
/// Typically used by a multi-threaded application. The capacity is
/// hardcoded to a value that empirically has made sense for Ghostty usage
/// but I'm open to changing it with good arguments.
const queue_capacity = 64;
const Queue = BlockingQueue(termio.Message, queue_capacity);

/// The location to where write-related messages are sent.
pub const Mailbox = union(enum) {
    // /// Write messages to an unbounded list backed by an allocator.
    // /// This is useful for single-threaded applications where you're not
    // /// afraid of running out of memory. You should be careful that you're
    // /// processing this in a timely manner though since some heavy workloads
    // /// will produce a LOT of messages.
    // ///
    // /// At the time of authoring this, the primary use case for this is
    // /// testing more than anything, but it probably will have a use case
    // /// in libghostty eventually.
    // unbounded: std.ArrayList(termio.Message),

    /// Write messages to a SPSC queue for multi-threaded applications.
    spsc: struct {
        queue: *Queue,
        wakeup: xev.Async,
    },

    /// Init the SPSC writer.
    pub fn initSPSC(alloc: Allocator) !Mailbox {
        var queue = try Queue.create(alloc);
        errdefer queue.destroy(alloc);

        var wakeup = try xev.Async.init();
        errdefer wakeup.deinit();

        return .{ .spsc = .{ .queue = queue, .wakeup = wakeup } };
    }

    pub fn deinit(self: *Mailbox, alloc: Allocator) void {
        switch (self.*) {
            .spsc => |*v| {
                drainQueue(v.queue);
                v.queue.destroy(alloc);
                v.wakeup.deinit();
            },
        }
    }

    /// Sends the given message without notifying there are messages. This
    /// consumes the message regardless of the return value. A true return
    /// means the queue accepted it; false means it was destroyed here.
    ///
    /// If the optional mutex is given, it must already be LOCKED. If the
    /// send would block, we'll unlock this mutex, resend the message, and
    /// lock it again. This handles an edge case where queues are full.
    /// This may not apply to all writer types.
    pub fn send(
        self: *Mailbox,
        msg: termio.Message,
        mutex: ?*std.Thread.Mutex,
    ) bool {
        return switch (self.*) {
            .spsc => |*mb| sendSPSC(
                mb.queue,
                &mb.wakeup,
                msg,
                mutex,
            ),
        };
    }

    /// Notify that there are new messages. This may be a noop depending
    /// on the writer type.
    pub fn notify(self: *Mailbox) void {
        switch (self.*) {
            .spsc => |*v| v.wakeup.notify() catch |err| {
                log.warn("failed to notify writer err={}", .{err});
            },
        }
    }
};

/// Send one message and consume its ownership regardless of the result.
/// Returning true means the queue accepted the message and now owns it.
fn sendSPSC(
    queue: *Queue,
    wakeup: anytype,
    msg: termio.Message,
    mutex: ?*std.Thread.Mutex,
) bool {
    // Try to write to the queue with an instant timeout. This is the fast path
    // because we can queue without a lock.
    if (queue.push(msg, .{ .instant = {} }) > 0) return true;

    // The queue is full. Wake the writer so it can make space before entering
    // the blocking path. Until the push succeeds, ownership remains here.
    wakeup.notify() catch |err| {
        log.warn("failed to wake up writer, data will be dropped err={}", .{err});
        msg.deinit();
        return false;
    };

    // The writer can require the renderer lock to process an earlier message.
    // Release it while waiting for space, then restore the caller's lock state.
    if (mutex) |m| m.unlock();
    defer if (mutex) |m| m.lock();
    if (queue.push(msg, .{ .forever = {} }) > 0) return true;

    msg.deinit();
    return false;
}

fn drainQueue(queue: *Queue) void {
    while (queue.pop()) |msg| msg.deinit();
}

test "termio mailbox rejected owned message is destroyed" {
    const testing = std.testing;
    const queue = try Queue.create(testing.allocator);
    defer queue.destroy(testing.allocator);

    for (0..queue_capacity) |_| {
        try testing.expect(queue.push(
            .{ .inspector = false },
            .{ .instant = {} },
        ) > 0);
    }

    const FailingWakeup = struct {
        fn notify(_: *@This()) !void {
            return error.TestWakeupFailure;
        }
    };
    var wakeup: FailingWakeup = .{};
    const data: []const u8 =
        "this message is deliberately longer than the inline write request";
    const msg = try termio.Message.writeReq(
        testing.allocator,
        data,
    );
    try testing.expect(msg == .write_alloc);
    try testing.expect(!sendSPSC(queue, &wakeup, msg, null));

    // The failed message never displaced any message already in the queue.
    for (0..queue_capacity) |_| try testing.expect(queue.pop() != null);
    try testing.expect(queue.pop() == null);
}

test "termio mailbox rejected derived config is destroyed" {
    const testing = std.testing;
    const queue = try Queue.create(testing.allocator);
    defer queue.destroy(testing.allocator);

    for (0..queue_capacity) |_| {
        try testing.expect(queue.push(
            .{ .inspector = false },
            .{ .instant = {} },
        ) > 0);
    }

    const FailingWakeup = struct {
        fn notify(_: *@This()) !void {
            return error.TestWakeupFailure;
        }
    };
    var wakeup: FailingWakeup = .{};
    var config = try configpkg.Config.default(testing.allocator);
    defer config.deinit();
    const msg: termio.Message = msg: {
        const ptr = try testing.allocator.create(termio.Termio.DerivedConfig);
        errdefer testing.allocator.destroy(ptr);
        ptr.* = try termio.Termio.DerivedConfig.init(
            testing.allocator,
            &config,
        );
        errdefer ptr.deinit();
        break :msg .{ .change_config = .{
            .alloc = testing.allocator,
            .ptr = ptr,
        } };
    };
    try testing.expect(!sendSPSC(queue, &wakeup, msg, null));

    for (0..queue_capacity) |_| try testing.expect(queue.pop() != null);
    try testing.expect(queue.pop() == null);
}

test "termio mailbox accepted message remains receiver owned" {
    const testing = std.testing;
    const queue = try Queue.create(testing.allocator);
    defer queue.destroy(testing.allocator);

    const UnusedWakeup = struct {
        fn notify(_: *@This()) !void {
            return error.UnexpectedWakeup;
        }
    };
    var wakeup: UnusedWakeup = .{};
    const data: []const u8 =
        "this accepted message is also longer than the inline write request";
    const msg = try termio.Message.writeReq(
        testing.allocator,
        data,
    );
    try testing.expect(sendSPSC(queue, &wakeup, msg, null));

    const received = queue.pop().?;
    const allocated = received == .write_alloc;
    received.deinit();
    try testing.expect(allocated);
    try testing.expect(queue.pop() == null);
}

test "termio mailbox slow path unlocks and relocks caller mutex" {
    const testing = std.testing;
    const queue = try Queue.create(testing.allocator);
    defer {
        drainQueue(queue);
        queue.destroy(testing.allocator);
    }

    for (0..queue_capacity) |_| {
        try testing.expect(queue.push(
            .{ .inspector = false },
            .{ .instant = {} },
        ) > 0);
    }

    var notified: std.Thread.ResetEvent = .{};
    var returned: std.Thread.ResetEvent = .{};
    var release: std.Thread.ResetEvent = .{};
    var mutex: std.Thread.Mutex = .{};
    const Wakeup = struct {
        event: *std.Thread.ResetEvent,

        fn notify(self: *@This()) !void {
            self.event.set();
        }
    };
    var wakeup: Wakeup = .{ .event = &notified };
    const data: []const u8 =
        "this slow-path message is deliberately larger than the inline request";
    const msg = try termio.Message.writeReq(testing.allocator, data);
    try testing.expect(msg == .write_alloc);

    const Producer = struct {
        queue: *Queue,
        wakeup: *Wakeup,
        mutex: *std.Thread.Mutex,
        returned: *std.Thread.ResetEvent,
        release: *std.Thread.ResetEvent,
        msg: termio.Message,
        accepted: bool = false,

        fn run(self: *@This()) void {
            self.mutex.lock();
            self.accepted = sendSPSC(
                self.queue,
                self.wakeup,
                self.msg,
                self.mutex,
            );
            self.returned.set();
            self.release.wait();
            self.mutex.unlock();
        }
    };
    var producer: Producer = .{
        .queue = queue,
        .wakeup = &wakeup,
        .mutex = &mutex,
        .returned = &returned,
        .release = &release,
        .msg = msg,
    };
    const thread = thread: {
        errdefer msg.deinit();
        break :thread try std.Thread.spawn(.{}, Producer.run, .{&producer});
    };
    var thread_joined = false;
    defer if (!thread_joined) {
        release.set();
        thread.join();
    };

    // The wake happens while the producer still holds the supplied mutex.
    // Acquiring it here proves sendSPSC released it before blocking for space.
    notified.wait();
    mutex.lock();
    const first = queue.pop().?;
    first.deinit();
    mutex.unlock();

    // The producer cannot return from sendSPSC until it has reacquired the
    // caller mutex. Keep it parked there while this thread observes the lock.
    returned.wait();
    const relocked = !mutex.tryLock();
    if (!relocked) mutex.unlock();
    release.set();
    thread.join();
    thread_joined = true;

    try testing.expect(relocked);
    try testing.expect(producer.accepted);
    for (0..queue_capacity - 1) |_| {
        const queued = queue.pop().?;
        const inspector = queued == .inspector;
        queued.deinit();
        try testing.expect(inspector);
    }
    const received = queue.pop().?;
    const allocated = received == .write_alloc;
    received.deinit();
    try testing.expect(allocated);
    try testing.expect(queue.pop() == null);
}

test "termio mailbox deinit destroys queued owned messages" {
    const testing = std.testing;
    var mailbox = try Mailbox.initSPSC(testing.allocator);
    defer mailbox.deinit(testing.allocator);

    const data: []const u8 =
        "this queued message is deliberately longer than the inline request";
    const msg = try termio.Message.writeReq(
        testing.allocator,
        data,
    );
    try testing.expect(mailbox.send(msg, null));
}
