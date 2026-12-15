//! Attack descriptor (spec §5, "Attack similarity"): what can be heard in
//! the first few milliseconds after an onset.
//!
//! Stateless and allocation-free: every function reads only the slices it
//! is given and uses a few kilobytes of stack. Import and the live engine
//! call the same code with the same prefix length, so recorded and live
//! attacks are described identically.

const std = @import("std");
const c = @import("contracts");
const fft = @import("fft.zig");
const bands = @import("bands.zig");

pub const n_bands = 8;
pub const n_rise = 3;

/// Default evidence window, 3.5 ms.
pub const default_prefix: usize = @intCast(c.types.attack_prefix);
/// Longest prefix the analyzer accepts (10 ms), for the B1 comparison.
pub const max_prefix = 480;
/// Samples of pre-onset input used for the noise estimate.
pub const noise_window = default_prefix;

const Fft = fft.Fft(512);

/// Broad band edges in Hz. A 3.5 ms window resolves about 290 Hz, so no
/// band is narrower than that.
pub const band_edges_hz = [n_bands + 1]f32{ 0, 300, 600, 1200, 2400, 4000, 6500, 10_000, 20_000 };

/// Score weights (spec §5).
pub const w_band: f32 = 0.50;
pub const w_rise: f32 = 0.35;
pub const w_brightness: f32 = 0.15;

/// Mean-square power a prefix must add above the noise estimate before
/// the gate may open (-60 dBFS).
pub const min_power: f32 = 1e-6;

const skip: u8 = n_bands;
const bin_band: [Fft.bins]u8 = blk: {
    @setEvalBranchQuota(100_000);
    var t: [Fft.bins]u8 = undefined;
    for (&t, 0..) |*b, k| {
        const hz = @as(f32, @floatFromInt(k)) * bands.sample_rate / @as(f32, Fft.size);
        b.* = skip;
        for (0..n_bands) |i| {
            if (hz >= band_edges_hz[i] and hz < band_edges_hz[i + 1]) b.* = i;
        }
    }
    break :blk t;
};

pub const Features = extern struct {
    /// Cube-root compressed, noise-subtracted band powers, unit sum.
    band: [n_bands]f32 = @splat(0),
    /// RMS of each third of the prefix relative to the loudest third.
    rise: [n_rise]f32 = @splat(0),
    /// Centroid of `band` on a 0–1 band axis.
    brightness: f32 = 0,
    /// RMS of the prefix in dBFS, for level matching. Not part of the score.
    level_db: f32 = -120,
    /// 0 when the prefix adds too little energy over the noise estimate;
    /// keep the gate closed.
    valid: u8 = 0,
    _pad: [3]u8 = @splat(0),

    pub fn isValid(f: Features) bool {
        return f.valid != 0;
    }

    /// The 12-float index vector: each cue group is scaled so that plain
    /// L1 distance between two vectors equals the §5 attack score.
    pub fn vector(f: *const Features) c.Vector {
        var v: [c.types.attack_dims]f32 = undefined;
        // 0.5 · half L1 over the profile.
        for (f.band, v[0..n_bands]) |x, *o| o.* = x * (w_band * 0.5);
        // 0.35 · mean absolute difference over three values.
        for (f.rise, v[n_bands..][0..n_rise]) |x, *o| o.* = x * (w_rise / @as(f32, n_rise));
        v[n_bands + n_rise] = f.brightness * w_brightness;
        return .init(&v);
    }
};

/// Analysis window: flat over the first half so the edge itself counts in
/// full, then a raised-cosine taper to zero so the truncation at the end
/// of the evidence does not smear energy across bands.
fn windowAt(n: usize, i: usize) f32 {
    const flat = n / 2;
    if (i < flat) return 1;
    const x = @as(f32, @floatFromInt(i - flat)) / @as(f32, @floatFromInt(n - flat));
    const cs = @cos(0.5 * std.math.pi * x);
    return cs * cs;
}

const default_window: [default_prefix]f32 = blk: {
    @setEvalBranchQuota(100_000);
    var w: [default_prefix]f32 = undefined;
    for (&w, 0..) |*x, i| x.* = windowAt(default_prefix, i);
    break :blk w;
};

pub const spectrum_bins = Fft.bins;
pub const fft_size = Fft.size;

/// Windowed power spectrum of one segment (at most `max_prefix` samples),
/// normalized by the window energy so the bins sum to about the mean
/// square whatever the segment length.
pub fn spectrum(seg: []const f32, out: *[spectrum_bins]f32) void {
    std.debug.assert(seg.len > 0 and seg.len <= max_prefix);
    var re: [Fft.size]f32 = undefined;
    var im: [Fft.size]f32 = undefined;
    var wsum: f32 = 0;
    if (seg.len == default_prefix) {
        for (seg, default_window, re[0..seg.len]) |x, w, *o| {
            o.* = x * w;
            wsum += w * w;
        }
    } else {
        for (seg, re[0..seg.len], 0..) |x, *o, i| {
            const w = windowAt(seg.len, i);
            o.* = x * w;
            wsum += w * w;
        }
    }
    @memset(re[seg.len..], 0);
    Fft.power(&re, &im, 2.0 / (@as(f32, Fft.size) * wsum), out);
}

/// Mean-square power per band of one segment.
pub fn bandPowers(seg: []const f32, out: *[n_bands]f32) void {
    @memset(out, 0);
    if (seg.len == 0) return;
    var p: [Fft.bins]f32 = undefined;
    spectrum(seg, &p);
    for (p, bin_band) |v, b| {
        if (b != skip) out[b] += v;
    }
}

/// Band powers of the input just before an onset: the last
/// `noise_window` samples of `pre_onset`, or all of it when shorter.
/// Returns zeros when fewer than 16 samples are available.
pub fn noiseEstimate(pre_onset: []const f32) [n_bands]f32 {
    var out: [n_bands]f32 = @splat(0);
    if (pre_onset.len < 16) return out;
    const n = @min(pre_onset.len, noise_window);
    bandPowers(pre_onset[pre_onset.len - n ..], &out);
    return out;
}

/// Describe an attack from `prefix`, the samples starting at the onset
/// (3 to `max_prefix` of them), and band powers of the pre-onset noise.
pub fn analyze(prefix: []const f32, noise: *const [n_bands]f32) Features {
    std.debug.assert(prefix.len >= n_rise and prefix.len <= max_prefix);
    var f: Features = .{};

    // Rise: RMS of each third relative to the loudest third.
    const third = prefix.len / n_rise;
    var peak: f32 = 0;
    var total: f32 = 0;
    for (&f.rise, 0..) |*r, k| {
        var e: f32 = 0;
        for (prefix[k * third ..][0..third]) |x| e += x * x;
        total += e;
        r.* = @sqrt(e);
        peak = @max(peak, r.*);
    }
    if (peak > 0) for (&f.rise) |*r| {
        r.* /= peak;
    };
    f.level_db = 10.0 * std.math.log10(total / @as(f32, @floatFromInt(third * n_rise)) + 1e-12);

    // Band profile: subtract noise, floor at zero, cube root, unit sum.
    var p: [n_bands]f32 = undefined;
    bandPowers(prefix, &p);
    var added: f32 = 0;
    var noise_total: f32 = 0;
    var sum: f32 = 0;
    for (&p, noise) |*x, nz| {
        x.* = @max(0, x.* - nz);
        added += x.*;
        noise_total += nz;
        x.* = std.math.cbrt(x.*);
        sum += x.*;
    }
    if (added < min_power or added < noise_total or sum <= 0) return f;
    var centroid: f32 = 0;
    for (p, &f.band, 0..) |x, *o, i| {
        o.* = x / sum;
        centroid += o.* * @as(f32, @floatFromInt(i));
    }
    f.brightness = centroid / @as(f32, n_bands - 1);
    f.valid = 1;
    return f;
}

/// Features of a 3.5 ms attack. `pre_onset` is the input immediately
/// before the onset (any length, possibly empty at stream start).
pub fn attackFeatures(prefix: *const [default_prefix]f32, pre_onset: []const f32) Features {
    const noise = noiseEstimate(pre_onset);
    return analyze(prefix, &noise);
}

/// The attack index vector of a 3.5 ms prefix (len 12; L1 distance is the
/// §5 attack score). Check `attackFeatures(...).isValid()` for the gate.
pub fn attackVector(prefix: *const [default_prefix]f32, pre_onset: []const f32) c.Vector {
    return attackFeatures(prefix, pre_onset).vector();
}

// ---------------------------------------------------------------------------

fn tone(buf: []f32, hz: f32, amp: f32) void {
    for (buf, 0..) |*x, i| x.* = amp * @sin(2.0 * std.math.pi * hz * @as(f32, @floatFromInt(i)) / bands.sample_rate);
}

test "band profile follows frequency and ignores level" {
    var lo: [default_prefix]f32 = undefined;
    var hi: [default_prefix]f32 = undefined;
    var hi_quiet: [default_prefix]f32 = undefined;
    tone(&lo, 400, 0.5);
    tone(&hi, 8000, 0.5);
    tone(&hi_quiet, 8000, 0.05);
    const a = attackFeatures(&lo, &.{});
    const b = attackFeatures(&hi, &.{});
    const q = attackFeatures(&hi_quiet, &.{});
    try std.testing.expect(a.isValid() and b.isValid() and q.isValid());
    try std.testing.expect(a.brightness < 0.35 and b.brightness > 0.65);
    var sum: f32 = 0;
    for (b.band, q.band) |x, y| {
        sum += x;
        try std.testing.expectApproxEqAbs(x, y, 1e-4);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 1), sum, 1e-5);
    try std.testing.expectApproxEqAbs(b.level_db - 20, q.level_db, 0.01);
}

test "rise separates a click from a swell" {
    var click: [default_prefix]f32 = @splat(0);
    var swell: [default_prefix]f32 = undefined;
    tone(&swell, 3000, 0.5);
    for (&swell, 0..) |*x, i| x.* *= @as(f32, @floatFromInt(i)) / default_prefix;
    tone(click[0..40], 3000, 0.5);
    const a = attackFeatures(&click, &.{});
    const b = attackFeatures(&swell, &.{});
    try std.testing.expectEqual(@as(f32, 1), a.rise[0]);
    try std.testing.expect(a.rise[2] < 0.01);
    try std.testing.expectEqual(@as(f32, 1), b.rise[2]);
    try std.testing.expect(b.rise[0] < 0.4);
}

test "noise is subtracted and silence keeps the gate closed" {
    var rng = c.SplitMix64.init(7);
    var pre: [256]f32 = undefined;
    var quiet: [default_prefix]f32 = undefined;
    for (&pre) |*x| x.* = @floatCast(0.01 * rng.signed());
    for (&quiet) |*x| x.* = @floatCast(0.01 * rng.signed());
    try std.testing.expect(!attackFeatures(&quiet, &pre).isValid());
    try std.testing.expect(!attackFeatures(&@as([default_prefix]f32, @splat(0)), &.{}).isValid());

    // A low tone over hiss: with the hiss estimated, the top bands empty.
    var hit: [default_prefix]f32 = undefined;
    tone(&hit, 500, 0.3);
    for (&hit) |*x| x.* += @floatCast(0.01 * rng.signed());
    const with = attackFeatures(&hit, &pre);
    const without = attackFeatures(&hit, &.{});
    try std.testing.expect(with.isValid());
    try std.testing.expect(with.brightness < without.brightness);
}

test "the vector's L1 distance is the attack score" {
    var x: [default_prefix]f32 = undefined;
    var y: [default_prefix]f32 = undefined;
    tone(&x, 700, 0.5);
    tone(&y, 5000, 0.2);
    for (&y, 0..) |*s, i| s.* *= @as(f32, @floatFromInt(i)) / default_prefix;
    const a = attackFeatures(&x, &.{});
    const b = attackFeatures(&y, &.{});
    var half_l1: f32 = 0;
    for (a.band, b.band) |p, q| half_l1 += 0.5 * @abs(p - q);
    var rise: f32 = 0;
    for (a.rise, b.rise) |p, q| rise += @abs(p - q) / 3.0;
    const want = w_band * half_l1 + w_rise * rise + w_brightness * @abs(a.brightness - b.brightness);
    var l1: f32 = 0;
    const va = attackVector(&x, &.{});
    const vb = attackVector(&y, &.{});
    try std.testing.expectEqual(@as(u8, 12), va.len);
    for (va.slice(), vb.slice()) |p, q| l1 += @abs(p - q);
    try std.testing.expectApproxEqAbs(want, l1, 1e-6);
}
