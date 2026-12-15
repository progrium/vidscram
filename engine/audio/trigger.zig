//! Onset trigger. Runs in the callback on each 64-frame input block and
//! estimates the onset sample inside the block (spec §6, "The first hit").
//!
//! A sample starts an attack when its magnitude clears the gate threshold
//! and the tracked noise floor, and is well above the decaying peak
//! envelope as it stood 128 samples earlier. A new hit on top of a ringing
//! tail still fires, the tail's own cycles do not, and a sound that fades
//! in over a few milliseconds fires where it first clears the threshold.
//! A slower swell (a hummed bass, a vowel that opens over 10–30 ms) fires
//! when it stands well above the envelope of about 20 ms earlier, as long
//! as no onset fired just before it.
//!
//! The noise floor follows the quietest blocks: it falls quickly and
//! rises by at most `floor_rise` per block (3 dB/s). An earlier version
//! smoothed toward any block heard while the envelope was under the
//! threshold, so the quiet ends of sounds raised the floor, the floor
//! raised the threshold, and on continuous music the threshold climbed
//! above the input itself and the instrument fell silent.
//!
//! Uses only +, ×, max, min and compares, so results are bit-identical
//! everywhere.

const std = @import("std");
const contracts = @import("contracts");
const Sample = contracts.Sample;
const block = contracts.block_frames;

pub const Config = struct {
    /// Where the floor starts: the default gate threshold over the
    /// default floor ratio, so the gate threshold rules until the input
    /// shows its own floor.
    pub const initial_floor: f32 = 0.0025;

    /// Gate threshold, linear amplitude (Settings.gate_threshold).
    gate_threshold: f32 = 0.01,
    /// An onset must exceed the noise floor by this factor.
    floor_ratio: f32 = 4.0,
    /// An onset must exceed the envelope of `lookback` samples ago by
    /// this factor (6 dB).
    rise_ratio: f32 = 2.0,
    /// Per-sample envelope decay, exp(-1/1440): a 30 ms time constant.
    env_decay: f32 = 0.99930580,
    /// Minimum distance between onsets, 30 ms.
    refractory: Sample = 1440,
    /// Per-block smoothing of the noise floor toward a quieter block.
    floor_fall: f32 = 0.05,
    /// Per-block factor the floor may rise by toward a louder block:
    /// 10^(3/20/750), 3 dB per second at 64-frame blocks.
    floor_rise: f32 = 1.0000460,
    /// The floor never rises from below this, so it can always rise again
    /// after digital silence (-100 dBFS).
    floor_min: f32 = 1e-5,
    /// A slow onset must exceed the envelope of `slow_lookback_blocks`
    /// blocks ago by this factor (12 dB).
    slow_ratio: f32 = 4.0,
    /// A slow onset also needs this long past the refractory time of the
    /// previous onset (20 ms), so a hit that keeps swelling fires once.
    slow_guard: Sample = 960,
};

/// Blocks between the envelope a slow onset is compared with and the
/// onset's block: 15 blocks, 20 ms.
pub const slow_lookback_blocks = 15;

/// Samples between the envelope an onset is compared with and the onset.
pub const lookback = 128;

pub const Trigger = struct {
    cfg: Config = .{},
    /// Smoothed block peak while no sound is present.
    floor: f32 = Config.initial_floor,
    /// Peak-hold envelope of the input.
    env: f32 = 0,
    /// The envelope after each of the last `lookback` samples.
    env_past: [lookback]f32 = @splat(0),
    /// The envelope at the end of each of the last `slow_lookback_blocks`
    /// blocks; `slow_slot` holds the oldest.
    env_blocks: [slow_lookback_blocks]f32 = @splat(0),
    slow_slot: usize = 0,
    hold_until: Sample = 0,
    onsets: u64 = 0,

    pub fn reset(self: *Trigger) void {
        self.* = .{ .cfg = self.cfg, .onsets = self.onsets };
    }

    pub fn threshold(self: *const Trigger) f32 {
        return @max(self.cfg.gate_threshold, self.floor * self.cfg.floor_ratio);
    }

    /// Feed one block. Returns the onset sample if one starts in it. At
    /// most one onset per block (the refractory time is far longer).
    pub fn process(self: *Trigger, block_start: Sample, input: *const [block]f32) ?Sample {
        const thr = self.threshold();
        var onset: ?Sample = null;
        var peak: f32 = 0;
        // The envelope as it stood `slow_lookback_blocks` blocks ago.
        const slow_ref = self.cfg.slow_ratio * self.env_blocks[self.slow_slot];
        const slow_from = self.hold_until + self.cfg.slow_guard;
        for (input, 0..) |s, i| {
            const a = @abs(s);
            const at = block_start + @as(Sample, @intCast(i));
            const slot: usize = @intCast(@mod(at, lookback));
            const fast = a > self.cfg.rise_ratio * self.env_past[slot];
            const slow = a > slow_ref and at >= slow_from;
            if (onset == null and a > thr and (fast or slow) and at >= self.hold_until) {
                onset = at;
                self.hold_until = at + self.cfg.refractory;
                self.onsets += 1;
            }
            self.env = @max(a, self.env * self.cfg.env_decay);
            self.env_past[slot] = self.env;
            peak = @max(peak, a);
        }
        self.env_blocks[self.slow_slot] = self.env;
        self.slow_slot = (self.slow_slot + 1) % slow_lookback_blocks;
        // Follow the quietest blocks: fall fast, rise slowly. A block that
        // starts an onset says nothing about the floor.
        if (onset == null) {
            if (peak < self.floor) {
                self.floor += self.cfg.floor_fall * (peak - self.floor);
            } else {
                self.floor = @min(peak, @max(self.floor, self.cfg.floor_min) * self.cfg.floor_rise);
            }
        }
        return onset;
    }
};

test "fires once on a step over noise, at the exact sample" {
    var tr: Trigger = .{};
    var rng = contracts.SplitMix64.init(7);
    var found: ?Sample = null;
    var count: usize = 0;
    var b: Sample = 0;
    while (b < 64 * 200) : (b += 64) {
        var in: [block]f32 = undefined;
        for (&in, 0..) |*s, i| {
            const at = b + @as(Sample, @intCast(i));
            s.* = @floatCast(0.001 * rng.signed());
            if (at >= 5003 and at < 5003 + 2000) s.* += 0.4;
        }
        if (tr.process(b, &in)) |o| {
            found = o;
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(?Sample, 5003), found);
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "a louder hit on a ringing tail fires again, the tail does not" {
    var tr: Trigger = .{};
    var onsets: [4]Sample = undefined;
    var n: usize = 0;
    var b: Sample = 0;
    while (b < 64 * 400) : (b += 64) {
        var in: [block]f32 = undefined;
        for (&in, 0..) |*s, i| {
            const at = b + @as(Sample, @intCast(i));
            s.* = 0;
            // 100 Hz square tail from 1000, then a 3x hit at 6000.
            if (at >= 1000) s.* = if (@mod(@divFloor(at - 1000, 240), 2) == 0) 0.2 else -0.2;
            if (at >= 6000) s.* *= 3;
        }
        if (tr.process(b, &in)) |o| {
            onsets[n] = o;
            n += 1;
        }
    }
    try std.testing.expectEqualSlices(Sample, &.{ 1000, 6000 }, onsets[0..n]);
}

test "a swell over 30 ms fires once, near where it clears the threshold" {
    var tr: Trigger = .{};
    var rng = contracts.SplitMix64.init(11);
    var onsets: [4]Sample = undefined;
    var n: usize = 0;
    var b: Sample = 0;
    while (b < 64 * 300) : (b += 64) {
        var in: [block]f32 = undefined;
        for (&in, 0..) |*s, i| {
            const at = b + @as(Sample, @intCast(i));
            // A quiet hum, then a 200 Hz tone that opens linearly over
            // 30 ms (1440 samples) to 0.3 and holds.
            var amp: f32 = 0.004;
            if (at >= 8000) amp += 0.3 * @min(1.0, @as(f32, @floatFromInt(at - 8000)) / 1440.0);
            const ph: f32 = @floatFromInt(@mod(at, 240));
            s.* = amp * @sin(2.0 * std.math.pi * ph / 240.0) + @as(f32, @floatCast(0.0005 * rng.signed()));
        }
        if (tr.process(b, &in)) |o| {
            onsets[n] = o;
            n += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), n);
    // 0.01 is reached about 40 samples in; firing within 10 ms is fine.
    try std.testing.expect(onsets[0] >= 8000 and onsets[0] < 8000 + 480);
}

test "continuous loud input does not raise the threshold above itself" {
    var tr: Trigger = .{};
    var rng = contracts.SplitMix64.init(5);
    var count: usize = 0;
    var late: usize = 0;
    var b: Sample = 0;
    const len: Sample = 48000 * 20;
    while (b < len) : (b += 64) {
        var in: [block]f32 = undefined;
        for (&in, 0..) |*s, i| {
            const at = b + @as(Sample, @intCast(i));
            // A dense mix around 0.05 that never drops to silence, with a
            // hit three times as loud every half second.
            var amp: f32 = 0.05;
            if (@mod(at, 24000) < 2400) amp = 0.15;
            s.* = @floatCast(amp * rng.signed());
        }
        if (tr.process(b, &in) != null) {
            count += 1;
            if (b >= len - 48000 * 5) late += 1;
        }
        // The music itself must stay audible to the gate.
        try std.testing.expect(tr.threshold() < 0.05);
    }
    // 40 hits; every one in the last five seconds still fires.
    try std.testing.expect(count >= 38);
    try std.testing.expectEqual(@as(usize, 10), late);
}
