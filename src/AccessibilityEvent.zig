//! Pointer-free accessibility event invalidation and queue coalescing.
//!
//! Mutation producers call `mark` from arbitrary threads. The generation is
//! always advanced for snapshot validity, while event reasons are retained
//! only after a platform provider arms delivery. Armed state, one queued bit,
//! all reasons, and the latest fully-published event generation share one
//! atomic word so lifecycle transitions and batch consumption cannot lose a
//! concurrently arriving reason or move a consumed generation boundary.

const std = @import("std");

const armed_mask: u64 = 1 << 6;
const queued_mask: u64 = 1 << 7;
const reasons_byte_mask: u8 = @bitCast(Reasons{
    .text = true,
    .selection = true,
    .visible = true,
    .output = true,
});
const reasons_mask: u64 = reasons_byte_mask;
const flags_mask: u64 = 0xFF;
const event_generation_shift = 8;
const event_generation_mask: u64 = ~flags_mask;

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
        return (@as(u8, @bitCast(self)) & reasons_byte_mask) == 0;
    }

    pub fn merge(self: Reasons, other: Reasons) Reasons {
        return fromInt(@as(u8, @bitCast(self)) | @as(u8, @bitCast(other)));
    }

    fn fromInt(value: u8) Reasons {
        return @bitCast(value & reasons_byte_mask);
    }
};

pub const Batch = struct {
    reasons: Reasons = .{},
    generation: u64 = 0,

    pub fn isEmpty(self: Batch) bool {
        return self.reasons.isEmpty();
    }
};

pub const State = struct {
    generation: std.atomic.Value(u64) = .init(1),
    pending: std.atomic.Value(u64) = .init(0),

    /// Advance snapshot validity and merge event reasons when a provider has
    /// armed delivery. This is allocation-free and never waits.
    pub fn mark(self: *State, reasons: Reasons) void {
        const generation = self.generation.fetchAdd(1, .monotonic) +% 1;
        if (reasons.isEmpty()) return;

        self.publishMark(generation, reasons);
    }

    /// Publish the event half of `mark` after its snapshot generation has
    /// advanced. Kept separate so tests can deterministically exercise a
    /// producer suspended between those two atomic operations.
    fn publishMark(self: *State, generation: u64, reasons: Reasons) void {
        const reason_bits: u64 = @as(u8, @bitCast(reasons));
        const generation_bits = packGeneration(generation);
        var current = self.pending.load(.acquire);
        while ((current & armed_mask) != 0) {
            const desired = (current & flags_mask) |
                reason_bits |
                @max(current & event_generation_mask, generation_bits);
            if (self.pending.cmpxchgWeak(
                current,
                desired,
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
                current | armed_mask,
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

    /// Atomically consume the queued bit, every reason, and the latest event
    /// generation published before this swap. A producer racing after the
    /// swap observes an empty queue and can claim a new flush, so there is no
    /// separate-flag lost-wakeup window. The generation remains as a
    /// watermark so a delayed older producer cannot move a later boundary
    /// backwards.
    pub fn consume(self: *State) Batch {
        var current = self.pending.load(.acquire);
        while ((current & armed_mask) != 0) {
            if (self.pending.cmpxchgWeak(
                current,
                armed_mask | (current & event_generation_mask),
                .acq_rel,
                .acquire,
            )) |observed| {
                current = observed;
                continue;
            }
            return .{
                .reasons = .fromInt(@truncate(current)),
                .generation = unpackGeneration(current),
            };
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
    pub fn restore(self: *State, batch: Batch) void {
        if (batch.reasons.isEmpty()) return;

        const reason_bits: u64 = @as(u8, @bitCast(batch.reasons));
        const generation_bits = packGeneration(batch.generation);
        var current = self.pending.load(.acquire);
        while ((current & armed_mask) != 0) {
            const desired = (current & flags_mask) |
                reason_bits |
                @max(current & event_generation_mask, generation_bits);
            if (self.pending.cmpxchgWeak(
                current,
                desired,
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

fn packGeneration(generation: u64) u64 {
    return (generation << event_generation_shift) & event_generation_mask;
}

fn unpackGeneration(pending: u64) u64 {
    return pending >> event_generation_shift;
}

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
    const batch = state.consume();
    try std.testing.expect(batch.reasons.text);
    try std.testing.expect(batch.reasons.selection);
    try std.testing.expect(batch.reasons.visible);
    try std.testing.expect(!batch.reasons.output);
    try std.testing.expectEqual(@as(u64, 3), batch.generation);
    try std.testing.expect(!state.hasPending());
}

test "accessibility event repeated arm preserves queued work" {
    var state: State = .{};
    state.arm();
    state.mark(.init(.{ .text = true }));
    try std.testing.expect(state.claimQueue());

    state.arm();
    const batch = state.consume();
    try std.testing.expect(batch.reasons.text);
    try std.testing.expectEqual(@as(u64, 2), batch.generation);
    try std.testing.expect(!state.hasPending());
}

test "accessibility event mark publication retains reason union and max generation" {
    var state: State = .{};
    state.arm();

    // Publish the newer producer first, then finish the older producer. The
    // reasons union, but the batch boundary must never move backwards.
    const older = state.generation.fetchAdd(1, .monotonic) +% 1;
    const newer = state.generation.fetchAdd(1, .monotonic) +% 1;
    state.publishMark(newer, .init(.{ .selection = true }));
    state.publishMark(older, .init(.{ .text = true }));

    try std.testing.expect(state.claimQueue());
    const batch = state.consume();
    try std.testing.expect(batch.reasons.text);
    try std.testing.expect(batch.reasons.selection);
    try std.testing.expectEqual(newer, batch.generation);

    // The generation is also a retained publication watermark. If an older
    // producer completes after that batch was consumed, its reason is live,
    // but it cannot move the next boundary backwards.
    const delayed_older = state.generation.fetchAdd(1, .monotonic) +% 1;
    const published_newer = state.generation.fetchAdd(1, .monotonic) +% 1;
    state.publishMark(published_newer, .init(.{ .visible = true }));
    try std.testing.expect(state.claimQueue());
    const published = state.consume();
    try std.testing.expectEqual(published_newer, published.generation);

    state.publishMark(delayed_older, .init(.{ .output = true }));
    try std.testing.expect(state.claimQueue());
    const delayed = state.consume();
    try std.testing.expect(delayed.reasons.output);
    try std.testing.expectEqual(published_newer, delayed.generation);
}

test "accessibility event producer mid-consume starts the next batch" {
    var state: State = .{};
    state.arm();
    state.mark(.init(.{ .text = true }));
    try std.testing.expect(state.claimQueue());

    // A producer has advanced snapshot validity, but has not published its
    // reason yet. It is outside the consumed event boundary.
    const mid_generation = state.generation.fetchAdd(1, .monotonic) +% 1;
    const batch = state.consume();
    try std.testing.expect(batch.reasons.text);
    try std.testing.expect(!batch.reasons.output);
    try std.testing.expectEqual(@as(u64, 2), batch.generation);

    state.publishMark(mid_generation, .init(.{ .output = true }));
    try std.testing.expect(state.claimQueue());
    const next = state.consume();
    try std.testing.expect(next.reasons.output);
    try std.testing.expect(!next.reasons.text);
    try std.testing.expectEqual(mid_generation, next.generation);
}

test "accessibility event producer after consume starts the next batch" {
    var state: State = .{};
    state.arm();
    state.mark(.init(.{ .text = true }));
    try std.testing.expect(state.claimQueue());
    const batch = state.consume();
    try std.testing.expect(batch.reasons.text);
    try std.testing.expectEqual(@as(u64, 2), batch.generation);

    // This mark represents a producer arriving immediately after the atomic
    // consume. It must see no queued bit and own the next wake.
    state.mark(.init(.{ .output = true }));
    try std.testing.expect(state.claimQueue());
    const next = state.consume();
    try std.testing.expect(next.reasons.output);
    try std.testing.expect(!next.reasons.text);
    try std.testing.expectEqual(@as(u64, 3), next.generation);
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
            const batch = state.consume();
            try std.testing.expect(batch.reasons.output);
            try std.testing.expect(batch.generation <= state.currentGeneration());
        } else {
            std.Thread.yield() catch {};
        }
    }
    producer.join();

    if (state.claimQueue()) {
        const batch = state.consume();
        try std.testing.expect(batch.reasons.output);
        try std.testing.expect(batch.generation <= state.currentGeneration());
    }
    try std.testing.expect(!state.hasPending());
    try std.testing.expectEqual(@as(u64, mark_count + 1), state.currentGeneration());
}

test "accessibility event state restores failed transactional flush" {
    var state: State = .{};
    state.arm();
    state.mark(.init(.{ .text = true, .visible = true }));
    try std.testing.expect(state.claimQueue());
    const batch = state.consume();
    state.restore(batch);

    try std.testing.expect(state.claimQueue());
    const restored = state.consume();
    try std.testing.expect(restored.reasons.text);
    try std.testing.expect(restored.reasons.visible);
    try std.testing.expectEqual(batch.generation, restored.generation);
}

test "accessibility event restore merges reasons and max generation" {
    var state: State = .{};
    state.arm();
    state.mark(.init(.{ .text = true }));
    try std.testing.expect(state.claimQueue());
    const failed = state.consume();

    state.mark(.init(.{ .output = true }));
    state.restore(failed);

    try std.testing.expect(state.claimQueue());
    const merged = state.consume();
    try std.testing.expect(merged.reasons.text);
    try std.testing.expect(merged.reasons.output);
    try std.testing.expectEqual(@as(u64, 3), merged.generation);
}

test "accessibility event state retries a failed queue push" {
    var state: State = .{};
    state.arm();
    state.mark(.init(.{ .output = true }));
    try std.testing.expect(state.claimQueue());
    state.cancelQueue();

    try std.testing.expect(state.hasPending());
    try std.testing.expect(state.claimQueue());
    const batch = state.consume();
    try std.testing.expect(batch.reasons.output);
    try std.testing.expectEqual(@as(u64, 2), batch.generation);
}

test "accessibility event disarm discards queued work" {
    var state: State = .{};
    state.arm();
    state.mark(.init(.{ .text = true }));
    try std.testing.expect(state.claimQueue());
    state.disarm();
    state.restore(.{
        .reasons = .init(.{ .output = true }),
        .generation = 2,
    });
    state.mark(.init(.{ .visible = true }));

    try std.testing.expect(!state.isArmed());
    try std.testing.expect(state.consume().isEmpty());
    try std.testing.expectEqual(@as(u64, 3), state.currentGeneration());
}
