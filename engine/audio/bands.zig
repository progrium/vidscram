//! Dominant-band estimate cheap enough for the callback: three one-pole
//! band energies over the attack prefix. The callback uses it to pick the
//! preselected fallback attack when the worker misses its deadline
//! (spec §6, "use the closest group by dominant band").

const std = @import("std");

pub const Group = enum(u8) {
    low = 0,
    mid = 1,
    high = 2,

    pub fn distance(a: Group, b: Group) u8 {
        const x: i8 = @intCast(@backingInt(a));
        const y: i8 = @intCast(@backingInt(b));
        return @intCast(@abs(x - y));
    }
};

// One-pole coefficients 1 - exp(-2π·fc/48000) for 300 Hz and 3 kHz.
const a_low: f32 = 0.038510;
const a_high: f32 = 0.324800;

pub fn energies(x: []const f32) [3]f32 {
    var lp1: f32 = 0;
    var lp2: f32 = 0;
    var e: [3]f32 = @splat(0);
    for (x) |s| {
        lp1 += a_low * (s - lp1);
        lp2 += a_high * (s - lp2);
        const mid = lp2 - lp1;
        const high = s - lp2;
        e[0] += lp1 * lp1;
        e[1] += mid * mid;
        e[2] += high * high;
    }
    return e;
}

pub fn dominant(x: []const f32) Group {
    const e = energies(x);
    var best: Group = .low;
    if (e[1] > e[@backingInt(best)]) best = .mid;
    if (e[2] > e[@backingInt(best)]) best = .high;
    return best;
}

test "dominant band of simple signals" {
    var dc: [168]f32 = @splat(0.5);
    try std.testing.expectEqual(Group.low, dominant(&dc));
    for (&dc, 0..) |*s, i| s.* = if (i % 2 == 0) 0.5 else -0.5; // 24 kHz
    try std.testing.expectEqual(Group.high, dominant(&dc));
    for (&dc, 0..) |*s, i| s.* = if ((i / 24) % 2 == 0) 0.5 else -0.5; // 1 kHz square
    try std.testing.expectEqual(Group.mid, dominant(&dc));
    try std.testing.expectEqual(@as(u8, 2), Group.low.distance(.high));
}
