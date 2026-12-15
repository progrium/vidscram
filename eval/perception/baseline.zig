//! Log-mel baseline scorer: the simpler alternative the perceptual scorer
//! has to beat (spec §9, plan B1). Attacks compare 12 log-mel energies of
//! the same windowed prefix; bodies compare the standardized 32-float
//! index vectors. Both use Euclidean distance.

const std = @import("std");
const dsp = @import("dsp");

pub const n_attack_mel = 12;
const Bank = dsp.bands.TriBank(n_attack_mel, dsp.attack.spectrum_bins);
const bank: Bank = blk: {
    @setEvalBranchQuota(1_000_000);
    break :blk Bank.init(.mel, 100, 16_000, dsp.attack.fft_size);
};

pub const AttackLogMel = [n_attack_mel]f32;

/// Log-mel energies of an attack prefix relative to its total power.
pub fn attackLogMel(prefix: []const f32) AttackLogMel {
    var p: [dsp.attack.spectrum_bins]f32 = undefined;
    dsp.attack.spectrum(prefix, &p);
    var m: [n_attack_mel]f32 = undefined;
    bank.apply(&p, &m);
    var total: f32 = 0;
    for (m) |e| total += e;
    var out: AttackLogMel = undefined;
    for (m, &out) |e, *o| o.* = std.math.log10(e / (total + 1e-20) + 1e-5);
    return out;
}

pub fn l2(a: []const f32, b: []const f32) f32 {
    var s: f32 = 0;
    for (a, b) |x, y| s += (x - y) * (x - y);
    return @sqrt(s);
}

test "log-mel separates low from high and ignores level" {
    var lo: [168]f32 = undefined;
    var hi: [168]f32 = undefined;
    var hi2: [168]f32 = undefined;
    for (&lo, &hi, &hi2, 0..) |*a, *b, *d, i| {
        const t = @as(f32, @floatFromInt(i)) / 48_000.0;
        a.* = 0.5 * @sin(2.0 * std.math.pi * 500.0 * t);
        b.* = 0.5 * @sin(2.0 * std.math.pi * 9000.0 * t);
        d.* = 0.1 * b.*;
    }
    const a = attackLogMel(&lo);
    const b = attackLogMel(&hi);
    const d = attackLogMel(&hi2);
    try std.testing.expect(l2(&a, &b) > 5);
    try std.testing.expect(l2(&b, &d) < 1e-3);
}
