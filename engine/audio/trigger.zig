//! Onset trigger. Runs in the callback on each 64-frame input block and
//! estimates the onset sample inside the block (spec §6, "The first hit").
//!
//! A sample starts an attack when its magnitude clears the gate threshold
//! and the tracked noise floor, and is well above the decaying peak
//! envelope as it stood 128 samples earlier. A new hit on top of a ringing
//! tail still fires, the tail's own cycles do not, and a sound that fades
//! in over a few milliseconds fires where it first clears the threshold. Uses only +, ×, max and compares,
//! so results are bit-identical everywhere.

const std = @import("std");
const contracts = @import("contracts");
const Sample = contracts.Sample;
const block = contracts.block_frames;

pub const Config = struct {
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
    /// Per-block smoothing of the noise floor while the gate is closed.
    floor_smooth: f32 = 0.05,
};

/// Samples between the envelope an onset is compared with and the onset.
pub const lookback = 128;

pub const Trigger = struct {
    cfg: Config = .{},
    /// Smoothed block peak while no sound is present.
    floor: f32 = 0,
    /// Peak-hold envelope of the input.
    env: f32 = 0,
    /// The envelope after each of the last `lookback` samples.
    env_past: [lookback]f32 = @splat(0),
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
        for (input, 0..) |s, i| {
            const a = @abs(s);
            const at = block_start + @as(Sample, @intCast(i));
            const slot: usize = @intCast(@mod(at, lookback));
            if (onset == null and a > thr and a > self.cfg.rise_ratio * self.env_past[slot] and at >= self.hold_until) {
                onset = at;
                self.hold_until = at + self.cfg.refractory;
                self.onsets += 1;
            }
            self.env = @max(a, self.env * self.cfg.env_decay);
            self.env_past[slot] = self.env;
            peak = @max(peak, a);
        }
        // Track the floor only while nothing is sounding.
        if (onset == null and self.env <= thr) self.floor += self.cfg.floor_smooth * (peak - self.floor);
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
