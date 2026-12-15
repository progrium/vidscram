//! Stand-in attack descriptor, used only until lane B (perception) exports
//! `dsp.attackVector`. It follows spec §5 closely enough to tell the three
//! resident attacks apart, and has the signature B agreed to export, so
//! `descriptor.zig` switches over at compile time with no other change.
//! It is not the project's feature extractor: do not index with it.

const std = @import("std");
const contracts = @import("contracts");
const t = contracts.types;

pub const prefix_len: usize = @intCast(t.attack_prefix);

const n = prefix_len;
const Tables = struct { cos: [n]f32, sin: [n]f32 };
const tables: Tables = blk: {
    @setEvalBranchQuota(10_000);
    var tb: Tables = undefined;
    for (0..n) |i| {
        const a = 2.0 * std.math.pi * @as(comptime_float, @floatFromInt(i)) / @as(comptime_float, @floatFromInt(n));
        tb.cos[i] = @cos(a);
        tb.sin[i] = @sin(a);
    }
    break :blk tb;
};

/// DFT bin edges of the eight broad bands (bin width 285.7 Hz).
const band_edges = [9]usize{ 0, 1, 2, 4, 7, 12, 21, 42, 85 };

fn bandPowers(x: *const [n]f32) [8]f32 {
    var out: [8]f32 = @splat(0);
    for (&out, 0..) |*o, b| {
        for (band_edges[b]..band_edges[b + 1]) |k| {
            var re: f32 = 0;
            var im: f32 = 0;
            var idx: usize = 0;
            for (x) |v| {
                re += v * tables.cos[idx];
                im -= v * tables.sin[idx];
                idx += k;
                if (idx >= n) idx -= n;
            }
            o.* += re * re + im * im;
        }
    }
    return out;
}

/// 12 floats: eight compressed band shares, three rise values, brightness.
/// Scaled so plain L1 is 0.50 band + 0.35 rise + 0.15 brightness distance.
pub fn attackVector(prefix: *const [prefix_len]f32, pre_onset: []const f32) contracts.Vector {
    var bands = bandPowers(prefix);
    if (pre_onset.len >= n) {
        const noise = bandPowers(pre_onset[pre_onset.len - n ..][0..n]);
        for (&bands, noise) |*b, z| b.* = @max(0, b.* - z);
    }
    var sum: f32 = 0;
    for (&bands) |*b| {
        b.* = std.math.cbrt(b.*);
        sum += b.*;
    }
    var v: [t.attack_dims]f32 = @splat(0);
    var centroid: f32 = 0;
    if (sum > 0) for (bands, 0..) |b, i| {
        const share = b / sum;
        v[i] = 0.25 * share; // 0.50 × half L1
        centroid += share * (@as(f32, @floatFromInt(i)) / 7.0);
    };
    var rms: [3]f32 = undefined;
    var peak: f32 = 0;
    for (&rms, 0..) |*r, i| {
        var e: f32 = 0;
        for (prefix[i * (n / 3) ..][0 .. n / 3]) |s| e += s * s;
        r.* = @sqrt(e / @as(f32, n / 3));
        peak = @max(peak, r.*);
    }
    if (peak > 0) for (rms, 0..) |r, i| {
        v[8 + i] = (0.35 / 3.0) * (r / peak);
    };
    v[11] = 0.15 * centroid;
    return .init(&v);
}

test "stand-in separates a low thump from bright noise" {
    var low: [n]f32 = undefined;
    var bright: [n]f32 = undefined;
    var rng = contracts.SplitMix64.init(1);
    for (&low, &bright, 0..) |*l, *b, i| {
        l.* = 0.8 * tables.cos[i / 2]; // half a cycle of 143 Hz
        b.* = @floatCast(0.5 * rng.signed());
    }
    const a = attackVector(&low, &.{});
    const b = attackVector(&bright, &.{});
    try std.testing.expectEqual(@as(u8, 12), a.len);
    try std.testing.expect(a.v[11] < b.v[11]);
    var d: f32 = 0;
    for (a.slice(), b.slice()) |x, y| d += @abs(x - y);
    try std.testing.expect(d > 0.2);
    try std.testing.expect(attackVector(&low, &.{}).eql(a));
}
