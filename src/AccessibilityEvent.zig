//! Pointer-free accessibility event invalidation and queue coalescing.
//!
//! Mutation producers call `mark` from arbitrary threads. The generation is
//! always advanced for snapshot validity, while event reasons are retained
//! only after a platform provider arms delivery. Armed state, one queued bit,
//! and all reasons share one atomic word so lifecycle transitions and batch
//! consumption cannot lose a concurrently arriving reason.

const std = @import("std");

const armed_mask: u8 = 1 << 6;
const queued_mask: u8 = 1 << 7;
const reasons_mask: u8 = @bitCast(Reasons{
    .text = true,
    .selection = true,
    .visible = true,
    .output = true,
});

pub const Reasons = packed struct(u8) {
    text: bool = false,
    selection: bool = false,
    visible: bool = false,
    output: bool = false,
    _padding: u4 = 0,

    pub fn init(values: struct {
        text: bool = false,
        selection: bool = false,
        visible: bool = false,
        output: bool = false,
    }) Reasons {
        return .{
            .text = values.text,
            .selection = values.selection,
            .visible = values.visible,
            .output = values.output,
        };
    }

    pub fn isEmpty(self: Reasons) bool {
        return (@as(u8, @bitCast(self)) & reasons_mask) == 0;
    }

    pub fn merge(self: Reasons, other: Reasons) Reasons {
        return fromInt(@as(u8, @bitCast(self)) | @as(u8, @bitCast(other)));
    }

    fn fromInt(value: u8) Reasons {
        return @bitCast(value & reasons_mask);
    }
};

pub const State = struct {
    generation: std.atomic.Value(u64) = .init(1),
    pending: std.atomic.Value(u8) = .init(0),

    /// Advance snapshot validity and merge event reasons when a provider has
    /// armed delivery. This is allocation-free and never waits.
    pub fn mark(self: *State, reasons: Reasons) void {
        _ = self.generation.fetchAdd(1, .monotonic);
        if (reasons.isEmpty()) return;

        const reason_bits: u8 = @bitCast(reasons);
        var current = self.pending.load(.acquire);
        while ((current & armed_mask) != 0) {
            if (self.pending.cmpxchgWeak(
                current,
                current | reason_bits,
                .release,
                .acquire,
            )) |observed| {
                current = observed;
                continue;
            }
            return;
        }
    }

    pub fn currentGeneration(self: *const State) u64 {
        return self.generation.load(.monotonic);
    }

    /// Arm event reason collection after this provider has been discovered.
    /// Pre-discovery changes are represented by the first event baseline and
    /// must not be replayed as live events.
    pub fn arm(self: *State) void {
        var current = self.pending.load(.acquire);
        while ((current & armed_mask) == 0) {
            if (self.pending.cmpxchgWeak(
                current,
                armed_mask,
                .acq_rel,
                .acquire,
            )) |observed| {
                current = observed;
                continue;
            }
            return;
        }
    }

    /// Disarm and discard event hints while retaining snapshot generation.
    pub fn disarm(self: *State) void {
        self.pending.store(0, .release);
    }

    pub fn isArmed(self: *const State) bool {
        return (self.pending.load(.acquire) & armed_mask) != 0;
    }

    /// Claim responsibility for queuing one app-thread flush. Reasons remain
    /// in the word until the app thread consumes the message.
    pub fn claimQueue(self: *State) bool {
        var current = self.pending.load(.acquire);
        while (true) {
            if ((current & armed_mask) == 0 or
                (current & reasons_mask) == 0 or
                (current & queued_mask) != 0)
            {
                return false;
            }

            if (self.pending.cmpxchgWeak(
                current,
                current | queued_mask,
                .acq_rel,
                .acquire,
            )) |observed| {
                current = observed;
                continue;
            }
            return true;
        }
    }

    /// Atomically consume the queued bit and every reason merged before this
    /// swap. A producer racing after the swap observes an empty queue and can
    /// claim a new flush, so there is no separate-flag lost-wakeup window.
    pub fn consume(self: *State) Reasons {
        var current = self.pending.load(.acquire);
        while ((current & armed_mask) != 0) {
            if (self.pending.cmpxchgWeak(
                current,
                armed_mask,
                .acq_rel,
                .acquire,
            )) |observed| {
                current = observed;
                continue;
            }
            return .fromInt(current);
        }
        return .{};
    }

    /// Relinquish a queue claim when the app mailbox could not accept the
    /// message. Reasons remain pending so a later renderer wake can retry.
    pub fn cancelQueue(self: *State) void {
        _ = self.pending.fetchAnd(~queued_mask, .release);
    }

    /// Restore reasons after a transactional flush failure. The queued bit is
    /// deliberately not restored; later renderer activity must claim a fresh
    /// app-thread message.
    pub fn restore(self: *State, reasons: Reasons) void {
        if (reasons.isEmpty()) return;

        const reason_bits: u8 = @bitCast(reasons);
        var current = self.pending.load(.acquire);
        while ((current & armed_mask) != 0) {
            if (self.pending.cmpxchgWeak(
                current,
                current | reason_bits,
                .release,
                .acquire,
            )) |observed| {
                current = observed;
                continue;
            }
            return;
        }
    }

    pub fn hasPending(self: *const State) bool {
        const current = self.pending.load(.acquire);
        return (current & armed_mask) != 0 and
            (current & reasons_mask) != 0;
    }
};

test "accessibility event state preserves generation while disarmed" {
    var state: State = .{};
    state.mark(.init(.{ .text = true, .output = true }));

    try std.testing.expectEqual(@as(u64, 2), state.currentGeneration());
    try std.testing.expect(!state.hasPending());
    try std.testing.expect(!state.claimQueue());
}

test "accessibility event state coalesces one queued batch" {
    var state: State = .{};
    state.arm();
    state.mark(.init(.{ .text = true }));
    try std.testing.expect(state.claimQueue());
    try std.testing.expect(!state.claimQueue());

    state.mark(.init(.{ .selection = true, .visible = true }));
    try std.testing.expect(!state.claimQueue());
    const reasons = state.consume();
    try std.testing.expect(reasons.text);
    try std.testing.expect(reasons.selection);
    try std.testing.expect(reasons.visible);
    try std.testing.expect(!reasons.output);
    try std.testing.expect(!state.hasPending());
}

test "accessibility event repeated arm preserves queued work" {
    var state: State = .{};
    state.arm();
    state.mark(.init(.{ .text = true }));
    try std.testing.expect(state.claimQueue());

    state.arm();
    const reasons = state.consume();
    try std.testing.expect(reasons.text);
    try std.testing.expect(!state.hasPending());
}

test "accessibility event consume race leaves a claimable wake" {
    var state: State = .{};
    state.arm();
    state.mark(.init(.{ .text = true }));
    try std.testing.expect(state.claimQueue());
    try std.testing.expect(state.consume().text);

    // This mark represents a producer arriving immediately after the atomic
    // consume. It must see no queued bit and own the next wake.
    state.mark(.init(.{ .output = true }));
    try std.testing.expect(state.claimQueue());
    const next = state.consume();
    try std.testing.expect(next.output);
    try std.testing.expect(!next.text);
}

test "accessibility event concurrent marks remain claimable" {
    const mark_count = 10_000;
    const Producer = struct {
        fn run(state: *State, start: *std.Thread.ResetEvent) void {
            start.wait();
            for (0..mark_count) |_| {
                state.mark(.init(.{ .output = true }));
                std.Thread.yield() catch {};
            }
        }
    };

    var state: State = .{};
    state.arm();
    var start: std.Thread.ResetEvent = .{};
    const producer = try std.Thread.spawn(.{}, Producer.run, .{ &state, &start });
    start.set();

    while (state.currentGeneration() < mark_count + 1) {
        if (state.claimQueue()) {
            try std.testing.expect(state.consume().output);
        } else {
            std.Thread.yield() catch {};
        }
    }
    producer.join();

    if (state.claimQueue()) try std.testing.expect(state.consume().output);
    try std.testing.expect(!state.hasPending());
    try std.testing.expectEqual(@as(u64, mark_count + 1), state.currentGeneration());
}

test "accessibility event state restores failed transactional flush" {
    var state: State = .{};
    state.arm();
    state.mark(.init(.{ .text = true, .visible = true }));
    try std.testing.expect(state.claimQueue());
    const reasons = state.consume();
    state.restore(reasons);

    try std.testing.expect(state.claimQueue());
    const restored = state.consume();
    try std.testing.expect(restored.text);
    try std.testing.expect(restored.visible);
}

test "accessibility event state retries a failed queue push" {
    var state: State = .{};
    state.arm();
    state.mark(.init(.{ .output = true }));
    try std.testing.expect(state.claimQueue());
    state.cancelQueue();

    try std.testing.expect(state.hasPending());
    try std.testing.expect(state.claimQueue());
    try std.testing.expect(state.consume().output);
}

test "accessibility event disarm discards queued work" {
    var state: State = .{};
    state.arm();
    state.mark(.init(.{ .text = true }));
    try std.testing.expect(state.claimQueue());
    state.disarm();
    state.restore(.init(.{ .output = true }));
    state.mark(.init(.{ .visible = true }));

    try std.testing.expect(!state.isArmed());
    try std.testing.expect(state.consume().isEmpty());
    try std.testing.expectEqual(@as(u64, 3), state.currentGeneration());
}
