//! Engine clock: duplex sample counter, input→output mapping with the
//! fixed schedule offset, device path calibration.
//!
//! Owner: lane A (audio). Import shared types from `contracts` only.
//!
//! Timing model (contracts/SCHEMA.md, "Clock and units"). Input sample i
//! and output sample i share one duplex counter. Callback n receives input
//! block n = [64n, 64n + 64) and writes output block n. A decision is
//! *ready* at the start of the first output block it can still change:
//! the callback that drains it from the worker ring stamps it with its own
//! `block_start`. The decision is on time when `ready <= due`, so
//! `due - ready` (RenderEvent.slack) is never negative for an event that
//! plays where it was scheduled.
//!
//! Budget for one attack with onset o at block offset k = o mod 64:
//!
//!     o                      onset (estimated inside its block)
//!     o + 168                observation end (attack prefix complete)
//!     Q = ceil64(o + 168)    query boundary: the callback that delivered
//!                            the last prefix sample hands the job to the
//!                            worker. Block rounding costs Q - (o + 168),
//!                            0..63 samples (63 at k = 25).
//!     R = Q + 64 (H - 1)     ready, when the result is drained H callbacks
//!                            after the query (H >= 1; H = 1 means the
//!                            worker answered within one callback period)
//!     D = o + 384            due
//!
//! Slack is D - R = 216 - rounding - 64 (H - 1).

const std = @import("std");
pub const contracts = @import("contracts");
const t = contracts.types;
const Sample = contracts.Sample;

pub const block: Sample = t.block_frames;

/// Index of the block that contains `s`.
pub fn blockIndex(s: Sample) i64 {
    return @divFloor(s, block);
}

/// First sample of the block that contains `s`.
pub fn blockStart(s: Sample) Sample {
    return @divFloor(s, block) * block;
}

/// Offset of `s` inside its block, 0..63.
pub fn blockOffset(s: Sample) u6 {
    return @intCast(@mod(s, block));
}

/// First block boundary at or after the exclusive end `end`.
pub fn ceilBlock(end: Sample) Sample {
    return @divFloor(end + block - 1, block) * block;
}

/// Fixed mapping from a captured onset to its output schedule.
pub const Schedule = struct {
    offset: Sample = t.schedule_offset,
    prefix: Sample = t.attack_prefix,

    pub fn observationEnd(s: Schedule, onset: Sample) Sample {
        return onset + s.prefix;
    }

    pub fn due(s: Schedule, onset: Sample) Sample {
        return onset + s.offset;
    }

    /// `delivered_end` of the callback that completes the prefix; the
    /// earliest sample time at which a query can be issued.
    pub fn queryBoundary(s: Schedule, onset: Sample) Sample {
        return ceilBlock(s.observationEnd(onset));
    }

    /// Ready sample of a decision drained `handoff` callbacks after its
    /// query was issued (`handoff >= 1`).
    pub fn ready(s: Schedule, onset: Sample, handoff: u32) Sample {
        std.debug.assert(handoff >= 1);
        return s.queryBoundary(onset) + block * (@as(Sample, handoff) - 1);
    }

    /// Latest ready sample that still plays exactly at `due`: the start
    /// of the block that contains the due sample.
    pub fn lastReady(s: Schedule, onset: Sample) Sample {
        return blockStart(s.due(onset));
    }

    /// Largest handoff, in callbacks, that is still on time.
    pub fn maxHandoff(s: Schedule, onset: Sample) u32 {
        return @intCast(@divExact(s.lastReady(onset) - s.queryBoundary(onset), block) + 1);
    }

    pub fn budget(s: Schedule, onset: Sample, handoff: u32) Budget {
        const obs = s.observationEnd(onset);
        const q = s.queryBoundary(onset);
        const r = s.ready(onset, handoff);
        const d = s.due(onset);
        return .{
            .block_offset = blockOffset(onset),
            .prefix = s.prefix,
            .rounding = q - obs,
            .handoff = r - q,
            .slack = d - r,
            .on_time = r <= d,
            .max_handoff = s.maxHandoff(onset),
        };
    }
};

/// Where the 384 samples between onset and output go, in samples.
/// prefix + rounding + handoff + slack == schedule offset.
pub const Budget = struct {
    block_offset: u6,
    prefix: Sample,
    /// Wait for the callback that delivers the last prefix sample.
    rounding: Sample,
    /// Whole callbacks spent waiting for the worker beyond the first.
    handoff: Sample,
    /// due - ready. Negative means the decision is late.
    slack: Sample,
    on_time: bool,
    max_handoff: u32,
};

/// Duplex block counter. Detects gaps so the engine can reset onset state
/// instead of reading stale history (spec §7, Capture → matcher).
pub const Counter = struct {
    next_block_start: Sample = 0,
    gaps: u64 = 0,

    pub const Step = enum { contiguous, gap };

    pub fn advance(self: *Counter, block_start: Sample) Step {
        const step: Step = if (block_start == self.next_block_start) .contiguous else .gap;
        if (step == .gap) self.gaps += 1;
        self.next_block_start = block_start + block;
        return step;
    }

    pub fn deliveredEnd(self: Counter) Sample {
        return self.next_block_start;
    }
};

/// Device path measured with a pass-through callback (spec §3): the
/// round trip from interface input to interface output when the callback
/// copies input block n to output block n. The engine schedule is added
/// on top. `null` until a real device has been measured, and a null path
/// never satisfies the latency target.
pub const Calibration = struct {
    device_path: ?Sample = null,
    schedule: Schedule = .{},

    pub const target_p95: Sample = 720; // 15 ms

    /// Input onset to analog output, in samples, or null when unmeasured.
    pub fn totalLatency(self: Calibration) ?Sample {
        const p = self.device_path orelse return null;
        return p + self.schedule.offset;
    }

    pub fn status(self: Calibration) contracts.run_report.Status {
        const total = self.totalLatency() orelse return .unverified;
        return if (total <= target_p95) .pass else .fail;
    }
};

/// Delay of `recorded` relative to `probe`, by the first sample of each
/// whose magnitude exceeds `threshold`. Used for loopback calibration and
/// by tests that locate an attack in rendered output. Null when either
/// signal never crosses the threshold.
pub fn edgeDelay(probe: []const f32, recorded: []const f32, threshold: f32) ?Sample {
    const a = firstEdge(probe, threshold) orelse return null;
    const b = firstEdge(recorded, threshold) orelse return null;
    return @as(Sample, @intCast(b)) - @as(Sample, @intCast(a));
}

pub fn firstEdge(x: []const f32, threshold: f32) ?usize {
    for (x, 0..) |s, i| if (@abs(s) > threshold) return i;
    return null;
}

test "block arithmetic" {
    try std.testing.expectEqual(@as(Sample, 7168), blockStart(7200));
    try std.testing.expectEqual(@as(u6, 32), blockOffset(7200));
    try std.testing.expectEqual(@as(Sample, 7424), ceilBlock(7368));
    try std.testing.expectEqual(@as(Sample, 7424), ceilBlock(7424));
    try std.testing.expectEqual(@as(Sample, 7488), ceilBlock(7425));
}

test "budget closes for every block offset and handoff" {
    const s: Schedule = .{};
    var min_slack_h1: Sample = std.math.maxInt(Sample);
    var min_slack_h2: Sample = std.math.maxInt(Sample);
    var worst_rounding: Sample = 0;
    var k: Sample = 0;
    while (k < block) : (k += 1) {
        const onset = 64 * 1000 + k;
        var h: u32 = 1;
        while (h <= 6) : (h += 1) {
            const b = s.budget(onset, h);
            try std.testing.expectEqual(s.offset, b.prefix + b.rounding + b.handoff + b.slack);
            try std.testing.expectEqual(h <= b.max_handoff, b.on_time);
            try std.testing.expect(b.rounding >= 0 and b.rounding < block);
        }
        min_slack_h1 = @min(min_slack_h1, s.budget(onset, 1).slack);
        min_slack_h2 = @min(min_slack_h2, s.budget(onset, 2).slack);
        worst_rounding = @max(worst_rounding, s.budget(onset, 1).rounding);
        // Three callbacks are always enough; a fourth only for early offsets.
        try std.testing.expectEqual(@as(u32, if (k <= 24) 4 else 3), s.maxHandoff(onset));
    }
    try std.testing.expectEqual(@as(Sample, 63), worst_rounding);
    try std.testing.expectEqual(@as(Sample, 153), min_slack_h1);
    // The contract's "about 89 samples": worst rounding plus one more block.
    try std.testing.expectEqual(@as(Sample, 89), min_slack_h2);
    try std.testing.expectEqual(@as(u6, 25), s.budget(64 * 1000 + 25, 2).block_offset);
    try std.testing.expectEqual(@as(Sample, 89), s.budget(64 * 1000 + 25, 2).slack);
}

test "counter flags gaps" {
    var c: Counter = .{};
    try std.testing.expectEqual(Counter.Step.contiguous, c.advance(0));
    try std.testing.expectEqual(Counter.Step.contiguous, c.advance(64));
    try std.testing.expectEqual(Counter.Step.gap, c.advance(256));
    try std.testing.expectEqual(@as(Sample, 320), c.deliveredEnd());
    try std.testing.expectEqual(@as(u64, 1), c.gaps);
}

test "an unmeasured device never passes" {
    var cal: Calibration = .{};
    try std.testing.expectEqual(contracts.run_report.Status.unverified, cal.status());
    cal.device_path = 288; // 6 ms
    try std.testing.expectEqual(@as(?Sample, 672), cal.totalLatency());
    try std.testing.expectEqual(contracts.run_report.Status.pass, cal.status());
    cal.device_path = 400;
    try std.testing.expectEqual(contracts.run_report.Status.fail, cal.status());
}

test "edge delay" {
    var a: [256]f32 = @splat(0);
    var b: [256]f32 = @splat(0);
    a[10] = 1;
    b[130] = 0.5;
    try std.testing.expectEqual(@as(?Sample, 120), edgeDelay(&a, &b, 0.1));
    try std.testing.expectEqual(@as(?Sample, null), edgeDelay(&a, &b, 0.9));
}

test {
    std.testing.refAllDecls(@This());
}
