//! Body descriptor (spec §5, "Body similarity"): timbre, dynamics,
//! texture and pitch of the sound so far, refreshed every 5 ms hop, and
//! the 32-float body index vector built from them.
//!
//! `analyze` is a pure function of the history slice it is given, which
//! must end at the observation end. It never reads ahead, keeps no state
//! and uses about 24 KB of stack, so import and the live matcher get
//! identical results from identical samples. To compare "the same elapsed
//! history on both sides of a new onset", pass only the samples since the
//! onset on both sides.

const std = @import("std");
const c = @import("contracts");
const fft = @import("fft.zig");
const bands = @import("bands.zig");

pub const hop: usize = @intCast(c.types.body_hop);
pub const n_erb = 24;
pub const n_mel = 24;
pub const n_groups = 6;
pub const n_dyn = 4;
/// Trailing spectral window: up to four hops (20 ms).
pub const window = n_dyn * hop;
/// Longest history any cue uses (50 ms, periodicity and pitch).
pub const history_max = 2400;

pub const lo_hz: f32 = 80;
pub const hi_hz: f32 = 16_000;
/// Dynamics split: fraction of energy above this frequency.
pub const high_band_hz: f32 = 4000;
/// Pitch search range.
pub const pitch_min_hz: f32 = 60;
pub const pitch_max_hz: f32 = 1000;
/// Below this level (dBFS over the spectral window) a window is silent
/// and takes no part in matching.
pub const silence_db: f32 = -60;
/// Periodicity both sides need before pitch is compared (spec §5).
pub const pitch_periodicity: f32 = 0.7;

const Fft = fft.Fft(1024);
const ErbBank = bands.TriBank(n_erb, Fft.bins);
const MelBank = bands.TriBank(n_mel, Fft.bins);

const erb_bank: ErbBank = blk: {
    @setEvalBranchQuota(1_000_000);
    break :blk ErbBank.init(.erb, lo_hz, hi_hz, Fft.size);
};
const mel_bank: MelBank = blk: {
    @setEvalBranchQuota(1_000_000);
    break :blk MelBank.init(.mel, lo_hz, hi_hz, Fft.size);
};
const highpass: bands.Biquad = bands.Biquad.init(.highpass, high_band_hz, std.math.sqrt1_2);

/// Hann windows for 1, 2, 3 and 4 hops, back to back.
const hann: [hop * (1 + 2 + 3 + 4)]f32 = blk: {
    @setEvalBranchQuota(1_000_000);
    var t: [hop * 10]f32 = undefined;
    var at: usize = 0;
    for (1..n_dyn + 1) |hops| {
        const n = hops * hop;
        for (0..n) |i| {
            const x = (@as(f64, @floatFromInt(i)) + 0.5) / @as(f64, @floatFromInt(n));
            t[at + i] = @floatCast(0.5 - 0.5 * @cos(2.0 * std.math.pi * x));
        }
        at += n;
    }
    break :blk t;
};

fn hannFor(hops: usize) []const f32 {
    const start = hop * (hops * (hops - 1) / 2);
    return hann[start..][0 .. hops * hop];
}

const flat_first: usize = @intFromFloat(@ceil(lo_hz * Fft.size / bands.sample_rate));
const flat_end: usize = @as(usize, @intFromFloat(@floor(hi_hz * Fft.size / bands.sample_rate))) + 1;

pub const Flags = packed struct(u8) {
    /// The window is loud enough to match against.
    active: bool = false,
    /// A pitch period was found with at least two periods in the history.
    pitch_observed: bool = false,
    _reserved: u6 = 0,
};

/// Perceptual features of one observation window. Fixed size (152
/// bytes), so it can be stored per body position in perception.bin and
/// compared bytewise.
pub const Features = extern struct {
    /// Cube-root compressed ERB-band powers, unit sum.
    erb: [n_erb]f32 = @splat(0),
    /// Centroid of `erb` on a 0–1 band axis.
    centroid: f32 = 0,
    /// RMS of each of the last hops relative to the loudest. Index 0 is
    /// the newest hop. Entries at and beyond `hops` are zero.
    rms: [n_dyn]f32 = @splat(0),
    /// Fraction of each hop's energy above 4 kHz, same order.
    high: [n_dyn]f32 = @splat(0),
    /// Peak normalized autocorrelation in the pitch range, 0–1.
    periodicity: f32 = 0,
    /// Spectral flatness over 80 Hz–16 kHz, 0–1.
    flatness: f32 = 0,
    /// log2 of the pitch in Hz; meaningful only when `hasPitch`.
    log2_pitch: f32 = 0,
    /// RMS of the spectral window in dBFS, for level matching.
    level_db: f32 = -120,
    /// Whole hops of history behind `rms`, `high` and the spectrum (0–4).
    hops: u8 = 0,
    flags: Flags = .{},
    _pad: [2]u8 = @splat(0),

    pub fn isActive(f: *const Features) bool {
        return f.flags.active;
    }

    pub fn hasPitch(f: *const Features) bool {
        return f.flags.pitch_observed and f.periodicity > pitch_periodicity;
    }
};

comptime {
    std.debug.assert(@sizeOf(Features) == 152);
}

/// Windowed power spectrum of `seg` (1 to 4 whole hops). Bins sum to
/// about the mean square of the segment.
fn spectrum(seg: []const f32, out: *[Fft.bins]f32) void {
    const w = hannFor(seg.len / hop);
    var re: [Fft.size]f32 = undefined;
    var im: [Fft.size]f32 = undefined;
    var wsum: f32 = 0;
    for (seg, w, re[0..seg.len]) |x, wi, *o| {
        o.* = x * wi;
        wsum += wi * wi;
    }
    @memset(re[seg.len..], 0);
    Fft.power(&re, &im, 2.0 / (@as(f32, Fft.size) * wsum), out);
}

/// Hops of spectral window available in a history of `n` samples.
fn hopsIn(n: usize) usize {
    return @min(n_dyn, n / hop);
}

const Pitch = struct {
    periodicity: f32 = 0,
    /// Period in samples; 0 when no period was found.
    lag: f32 = 0,
};

const decim = 4;
const lag_min_d: usize = @intFromFloat(bands.sample_rate / pitch_max_hz / decim); // 12
const lag_max_d: usize = @intFromFloat(bands.sample_rate / pitch_min_hz / decim); // 200

/// Normalized autocorrelation of x at one lag, after removing `mean`.
fn corrAt(x: []const f32, mean: f32, lag: usize) f32 {
    var num: f32 = 0;
    var e0: f32 = 0;
    var e1: f32 = 0;
    for (x[0 .. x.len - lag], x[lag..]) |a, b| {
        const p = a - mean;
        const q = b - mean;
        num += p * q;
        e0 += p * p;
        e1 += q * q;
    }
    const den = @sqrt(e0 * e1);
    return if (den > 1e-12) num / den else 0;
}

/// Pitch period and periodicity over the given history. A coarse search
/// at a quarter of the sample rate picks the period; the full-rate signal
/// refines it and supplies the periodicity. Requires two whole periods.
fn pitch(x: []const f32) Pitch {
    const m = x.len / decim;
    const top = @min(lag_max_d, m / 2);
    if (top < lag_min_d + 1) return .{};

    var d: [history_max / decim]f32 = undefined;
    const off = x.len - m * decim;
    var mean: f32 = 0;
    for (d[0..m], 0..) |*o, i| {
        const s = x[off + i * decim ..][0..decim];
        o.* = 0.25 * (s[0] + s[1] + s[2] + s[3]);
        mean += o.*;
    }
    mean /= @floatFromInt(m);
    // cum[i] = energy of d[0..i].
    var cum: [history_max / decim + 1]f32 = undefined;
    cum[0] = 0;
    for (d[0..m], 0..) |*v, i| {
        v.* -= mean;
        cum[i + 1] = cum[i] + v.* * v.*;
    }
    if (cum[m] < 1e-12) return .{};

    // r[k] is the correlation at lag (lag_min_d - 1 + k), one extra lag at
    // each end so that edge candidates can be tested as local maxima.
    var r: [lag_max_d - lag_min_d + 3]f32 = undefined;
    const count = top - lag_min_d + 3;
    var r_max: f32 = 0;
    for (r[0..count], 0..) |*o, k| {
        const lag = lag_min_d - 1 + k;
        if (lag >= m) {
            o.* = 0;
            continue;
        }
        var num: f32 = 0;
        for (d[0 .. m - lag], d[lag..m]) |a, b| num += a * b;
        const den = @sqrt(cum[m - lag] * (cum[m] - cum[lag]));
        o.* = if (den > 1e-12) num / den else 0;
        if (k >= 1 and k + 1 < count) r_max = @max(r_max, o.*);
    }
    if (r_max <= 0) return .{};
    // The shortest period within 10% of the best: guards against picking
    // a multiple of the true period.
    var best: usize = 0;
    for (1..count - 1) |k| {
        if (r[k] >= 0.9 * r_max and r[k] > r[k - 1] and r[k] >= r[k + 1]) {
            best = lag_min_d - 1 + k;
            break;
        }
    }
    if (best == 0) return .{};

    // Refine at the full rate around decim · best.
    var mean_full: f32 = 0;
    for (x) |v| mean_full += v;
    mean_full /= @floatFromInt(x.len);
    const center = best * decim;
    const span = decim;
    var rf: [2 * span + 1]f32 = undefined;
    var arg: usize = 0;
    for (&rf, 0..) |*o, k| {
        const lag = center - span + k;
        o.* = if (2 * lag <= x.len) corrAt(x, mean_full, lag) else -1;
        if (o.* > rf[arg]) arg = k;
    }
    var lag: f32 = @floatFromInt(center - span + arg);
    if (arg > 0 and arg < rf.len - 1) {
        const a = rf[arg - 1];
        const b = rf[arg];
        const cc = rf[arg + 1];
        const curve = a - 2 * b + cc;
        if (curve < -1e-9) lag += 0.5 * (a - cc) / curve;
    }
    return .{ .periodicity = std.math.clamp(rf[arg], 0, 1), .lag = lag };
}

/// Describe the sound in `history`, whose last sample is the newest
/// delivered one. Only the last `history_max` samples are read. With less
/// than one hop of history the result is inactive.
///
/// The body index vector is `indexVector(&features)`.
///
/// When `raw` is given it also receives the log-mel vector that spec §4
/// first proposed for the index: 24 log-mel energies relative to total
/// power, 6 changes in grouped log-band energy over the last hop,
/// periodicity and log2 pitch. M2 measured its shortlist recall at about
/// 67%, so it is kept only as the evaluation baseline (standardize it
/// with `Stats`). The live path passes null and skips its cost.
pub fn analyze(history: []const f32, raw: ?*[c.types.body_dims]f32) Features {
    var f: Features = .{};
    if (raw) |v| @memset(v, 0);
    const x = history[history.len - @min(history.len, history_max) ..];
    const hops = hopsIn(x.len);
    if (hops == 0) return f;
    const len = hops * hop;
    const seg = x[x.len - len ..];
    f.hops = @intCast(hops);

    // Dynamics: per-hop RMS and high-band fraction. The high-pass filter
    // starts from rest up to one hop before the window.
    var hp = highpass;
    const warm = @min(hop, x.len - len);
    for (x[x.len - len - warm .. x.len - len]) |s| _ = hp.step(s);
    var e: [n_dyn]f32 = @splat(0);
    var eh: [n_dyn]f32 = @splat(0);
    for (0..hops) |j| {
        // j = 0 is the newest hop.
        for (seg[len - (j + 1) * hop ..][0..hop]) |s| e[j] += s * s;
    }
    for (0..hops) |jj| {
        const j = hops - 1 - jj; // oldest first, in filter order
        for (seg[len - (j + 1) * hop ..][0..hop]) |s| {
            const y = hp.step(s);
            eh[j] += y * y;
        }
    }
    var e_total: f32 = 0;
    var e_max: f32 = 0;
    for (e[0..hops]) |v| {
        e_total += v;
        e_max = @max(e_max, v);
    }
    f.level_db = 10.0 * std.math.log10(e_total / @as(f32, @floatFromInt(len)) + 1e-12);
    if (f.level_db < silence_db) return f;
    f.flags.active = true;
    for (0..hops) |j| {
        f.rms[j] = @sqrt(e[j] / e_max);
        f.high[j] = if (e[j] > 1e-9) std.math.clamp(eh[j] / e[j], 0, 1) else 0;
    }

    // Timbre: ERB profile and centroid.
    var p: [Fft.bins]f32 = undefined;
    spectrum(seg, &p);
    var erb: [n_erb]f32 = undefined;
    erb_bank.apply(&p, &erb);
    var sum: f32 = 0;
    for (&erb) |*v| {
        v.* = std.math.cbrt(v.*);
        sum += v.*;
    }
    if (sum > 0) {
        var centroid: f32 = 0;
        for (erb, &f.erb, 0..) |v, *o, i| {
            o.* = v / sum;
            centroid += o.* * @as(f32, @floatFromInt(i));
        }
        f.centroid = centroid / @as(f32, n_erb - 1);
    }

    // Texture: flatness with a common floor, and periodicity.
    const floor: f32 = 1e-12;
    var log_sum: f32 = 0;
    var lin_sum: f32 = 0;
    for (p[flat_first..flat_end]) |v| {
        log_sum += @log(v + floor);
        lin_sum += v + floor;
    }
    const nb: f32 = @floatFromInt(flat_end - flat_first);
    f.flatness = std.math.clamp(@exp(log_sum / nb) / (lin_sum / nb), 0, 1);

    const pt = pitch(x);
    f.periodicity = pt.periodicity;
    if (pt.lag > 0) {
        f.flags.pitch_observed = true;
        f.log2_pitch = std.math.log2(bands.sample_rate / pt.lag);
    }

    if (raw) |v| {
        var m: [n_mel]f32 = undefined;
        mel_bank.apply(&p, &m);
        var total: f32 = 0;
        for (m) |b| total += b;
        for (m, v[0..n_mel]) |b, *o| o.* = std.math.log10(b / (total + 1e-20) + 1e-5);
        const prev_n = x.len - hop;
        const prev_hops = hopsIn(prev_n);
        if (prev_hops > 0) {
            var pp: [Fft.bins]f32 = undefined;
            spectrum(x[prev_n - prev_hops * hop .. prev_n], &pp);
            var pm: [n_mel]f32 = undefined;
            mel_bank.apply(&pp, &pm);
            const per = n_mel / n_groups;
            for (v[n_mel..][0..n_groups], 0..) |*o, g| {
                var now: f32 = 0;
                var was: f32 = 0;
                for (m[g * per ..][0..per], pm[g * per ..][0..per]) |a, b| {
                    now += a;
                    was += b;
                }
                o.* = std.math.log10(now + 1e-9) - std.math.log10(was + 1e-9);
            }
        }
        v[n_mel + n_groups] = f.periodicity;
        v[n_mel + n_groups + 1] = if (f.hasPitch()) f.log2_pitch else 0;
    }
    return f;
}

/// Cue weights that scale the index vector. One index serves every
/// preset; the exact scorer applies the preset's own weights when it
/// reranks the shortlist. These values are a compromise chosen in M2 so
/// that every preset's exhaustive winner is in the top 32 at least 95%
/// of the time on the generated corpora (eval/perception/B1.md).
pub const IndexWeights = struct {
    timbre: f32,
    dynamics: f32,
    texture: f32,
    pitch: f32,
};

pub const index_weights: IndexWeights = .{ .timbre = 0.37, .dynamics = 0.30, .texture = 0.30, .pitch = 0.06 };

/// log2 pitch stored when no confident pitch exists: the middle of the
/// search range, so a missing pitch is equally far from low and high.
pub const index_missing_log2_pitch: f32 = 0.5 * (@log2(pitch_min_hz) + @log2(pitch_max_hz));

/// The cue-weighted body index vector: the scorer's own cues, each scaled
/// by its share of the perceptual distance, so that plain L1 (Manhattan)
/// distance between two vectors approximates `score.bodyScore`. Needs no
/// collection statistics.
///
///   0..19   ERB profile; the eight lowest bands are summed in pairs
///   20      ERB centroid
///   21..24  per-hop RMS, newest first
///   25..28  per-hop high-band fraction, newest first
///   29, 30  periodicity, flatness
///   31      log2 pitch, or the mid-range value when there is none
pub fn indexVector(f: *const Features) c.Vector {
    return indexVectorWith(f, index_weights);
}

pub fn indexVectorWith(f: *const Features, w: IndexWeights) c.Vector {
    var v: [c.types.body_dims]f32 = undefined;
    const k_erb = w.timbre * 0.75 * 0.5;
    for (0..4) |i| v[i] = k_erb * (f.erb[2 * i] + f.erb[2 * i + 1]);
    for (f.erb[8..], v[4..20]) |x, *o| o.* = k_erb * x;
    v[20] = w.timbre * 0.25 * f.centroid;
    const k_dyn = w.dynamics / (2.0 * n_dyn);
    for (f.rms, v[21..25]) |x, *o| o.* = k_dyn * x;
    for (f.high, v[25..29]) |x, *o| o.* = k_dyn * x;
    v[29] = w.texture * 0.5 * f.periodicity;
    v[30] = w.texture * 0.5 * f.flatness;
    v[31] = w.pitch * (if (f.hasPitch()) f.log2_pitch else index_missing_log2_pitch);
    return .init(&v);
}

/// Per-dimension statistics of a collection's log-mel baseline vectors.
/// The cue-weighted index vector does not need them.
pub const Stats = extern struct {
    mean: [c.types.body_dims]f32 = @splat(0),
    inv_std: [c.types.body_dims]f32 = @splat(1),

    pub const pitch_dim = c.types.body_dims - 1;

    /// Standardize a raw vector for the L2 index. A missing pitch maps to
    /// zero, the collection mean.
    pub fn standardize(s: *const Stats, raw: *const [c.types.body_dims]f32, has_pitch: bool) c.Vector {
        var v: [c.types.body_dims]f32 = undefined;
        for (&v, raw, s.mean, s.inv_std) |*o, x, m, k| o.* = (x - m) * k;
        if (!has_pitch) v[pitch_dim] = 0;
        return .init(&v);
    }
};

/// Accumulates `Stats` over a collection at import time. Not for the
/// live path.
pub const StatsBuilder = struct {
    n: f64 = 0,
    n_pitch: f64 = 0,
    sum: [c.types.body_dims]f64 = @splat(0),
    sq: [c.types.body_dims]f64 = @splat(0),

    pub fn add(b: *StatsBuilder, raw: *const [c.types.body_dims]f32, has_pitch: bool) void {
        b.n += 1;
        if (has_pitch) b.n_pitch += 1;
        for (raw, &b.sum, &b.sq, 0..) |x, *s, *q, i| {
            if (i == Stats.pitch_dim and !has_pitch) continue;
            s.* += x;
            q.* += @as(f64, x) * x;
        }
    }

    pub fn finish(b: *const StatsBuilder) Stats {
        var s: Stats = .{};
        for (0..c.types.body_dims) |i| {
            const n = if (i == Stats.pitch_dim) b.n_pitch else b.n;
            if (n < 2) continue;
            const mean = b.sum[i] / n;
            const variance = @max(0, b.sq[i] / n - mean * mean);
            s.mean[i] = @floatCast(mean);
            // A constant dimension carries no information; leave it at 0.
            s.inv_std[i] = if (variance > 1e-12) @floatCast(1.0 / @sqrt(variance)) else 0;
        }
        return s;
    }
};

// ---------------------------------------------------------------------------

fn sine(buf: []f32, hz: f32, amp: f32) void {
    for (buf, 0..) |*x, i| x.* = amp * @sin(2.0 * std.math.pi * hz * @as(f32, @floatFromInt(i)) / bands.sample_rate);
}

fn noise(buf: []f32, amp: f32, seed: u64) void {
    var rng = c.SplitMix64.init(seed);
    for (buf) |*x| x.* = @floatCast(amp * rng.signed());
}

test "a voiced tone has a pitch, low flatness and a dark profile" {
    var x: [history_max]f32 = undefined;
    sine(&x, 220, 0.3);
    var h2: [history_max]f32 = undefined;
    sine(&h2, 440, 0.1);
    for (&x, h2) |*a, b| a.* += b;
    const f = analyze(&x, null);
    try std.testing.expect(f.isActive() and f.hasPitch());
    try std.testing.expectApproxEqAbs(@log2(@as(f32, 220)), f.log2_pitch, 0.01);
    try std.testing.expect(f.periodicity > 0.95);
    try std.testing.expect(f.flatness < 0.05);
    try std.testing.expect(f.centroid < 0.3);
    try std.testing.expectEqual(@as(u8, 4), f.hops);
    try std.testing.expectApproxEqAbs(@as(f32, 1), f.rms[3], 0.15);
    try std.testing.expect(f.high[0] < 0.01);
}

test "noise has no pitch, high flatness and a bright profile" {
    var x: [history_max]f32 = undefined;
    noise(&x, 0.3, 11);
    const f = analyze(&x, null);
    try std.testing.expect(f.isActive() and !f.hasPitch());
    try std.testing.expect(f.periodicity < 0.3);
    try std.testing.expect(f.flatness > 0.4);
    try std.testing.expect(f.centroid > 0.5);
    try std.testing.expect(f.high[0] > 0.6);
    var sum: f32 = 0;
    for (f.erb) |v| sum += v;
    try std.testing.expectApproxEqAbs(@as(f32, 1), sum, 1e-5);
}

test "pitch needs two periods and survives an octave check" {
    var x: [history_max]f32 = undefined;
    sine(&x, 100, 0.3);
    // 5 ms of a 100 Hz tone is half a period: no pitch yet.
    try std.testing.expect(!analyze(x[0..240], null).hasPitch());
    // 25 ms holds 2.5 periods.
    const f = analyze(x[0..1200], null);
    try std.testing.expect(f.hasPitch());
    try std.testing.expectApproxEqAbs(@log2(@as(f32, 100)), f.log2_pitch, 0.02);
    // 880 Hz must not be reported an octave or more low.
    sine(&x, 880, 0.3);
    try std.testing.expectApproxEqAbs(@log2(@as(f32, 880)), analyze(&x, null).log2_pitch, 0.02);
}

test "dynamics follow a decay and silence is inactive" {
    var x: [history_max]f32 = undefined;
    noise(&x, 0.3, 5);
    for (&x, 0..) |*s, i| s.* *= @exp(-@as(f32, @floatFromInt(i)) / 400.0);
    const f = analyze(x[0..960], null);
    try std.testing.expectEqual(@as(f32, 1), f.rms[3]); // oldest hop loudest
    try std.testing.expect(f.rms[0] < f.rms[1] and f.rms[1] < f.rms[2] and f.rms[2] < f.rms[3]);
    const quiet: [960]f32 = @splat(0);
    const q = analyze(&quiet, null);
    try std.testing.expect(!q.isActive());
    try std.testing.expect(!analyze(x[0..100], null).isActive());
}

test "analysis reads only the last 50 ms and ignores level in its profile" {
    var x: [history_max + 500]f32 = undefined;
    noise(&x, 0.3, 3);
    sine(x[500..], 330, 0.2);
    var changed = x;
    noise(changed[0..500], 1.0, 99);
    var ra: [32]f32 = undefined;
    var rb: [32]f32 = undefined;
    const a = analyze(&x, &ra);
    const b = analyze(&changed, &rb);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
    try std.testing.expectEqualSlices(f32, &ra, &rb);

    var loud = x;
    for (&loud) |*s| s.* *= 2;
    const l = analyze(&loud, &rb);
    for (a.erb, l.erb) |p, q| try std.testing.expectApproxEqAbs(p, q, 1e-4);
    for (ra[0..24], rb[0..24]) |p, q| try std.testing.expectApproxEqAbs(p, q, 1e-3);
    try std.testing.expectApproxEqAbs(a.level_db + 6.02, l.level_db, 0.01);
}

test "raw vector deltas track a level change and stats standardize" {
    var x: [history_max]f32 = undefined;
    noise(&x, 0.05, 21);
    for (x[history_max - hop ..]) |*s| s.* *= 10; // last hop 20 dB up
    var raw: [32]f32 = undefined;
    _ = analyze(&x, &raw);
    for (raw[24..30]) |d| try std.testing.expect(d > 0.2);

    var b: StatsBuilder = .{};
    var other = raw;
    for (&other) |*v| v.* += 2;
    b.add(&raw, false);
    b.add(&other, true);
    b.add(&other, true);
    const s = b.finish();
    const v = s.standardize(&raw, false);
    try std.testing.expectEqual(@as(u8, 32), v.len);
    try std.testing.expect(v.v[0] < 0);
    try std.testing.expectEqual(@as(f32, 0), v.v[31]);
}

test "index vector L1 follows the body score under the index weights" {
    var x: [history_max]f32 = undefined;
    var y: [history_max]f32 = undefined;
    noise(&x, 0.3, 31);
    noise(&y, 0.2, 32);
    for (&y, 0..) |*s, i| s.* *= @exp(-@as(f32, @floatFromInt(i)) / 900.0);
    // Darken y with a two-sample average so the timbres differ too.
    var prev: f32 = 0;
    for (&y) |*s| {
        const cur = s.*;
        s.* = 0.5 * (cur + prev);
        prev = cur;
    }
    const a = analyze(&x, null);
    const b = analyze(&y, null);
    try std.testing.expect(!a.hasPitch() and !b.hasPitch());
    const va = indexVector(&a);
    const vb = indexVector(&b);
    try std.testing.expectEqual(@as(u8, 32), va.len);
    var l1: f32 = 0;
    for (va.slice(), vb.slice()) |p, q| l1 += @abs(p - q);

    // The same sum from the cue definitions (no pitch on either side).
    const w = index_weights;
    var erb: f32 = 0;
    for (a.erb, b.erb) |p, q| erb += @abs(p - q);
    var dyn: f32 = 0;
    for (0..n_dyn) |j| dyn += @abs(a.rms[j] - b.rms[j]) + @abs(a.high[j] - b.high[j]);
    const exact = w.timbre * (0.75 * 0.5 * erb + 0.25 * @abs(a.centroid - b.centroid)) +
        w.dynamics * dyn / (2.0 * n_dyn) +
        w.texture * 0.5 * (@abs(a.periodicity - b.periodicity) + @abs(a.flatness - b.flatness));
    // Pairing the eight lowest bands can only shrink the timbre term.
    try std.testing.expect(l1 <= exact + 1e-6);
    try std.testing.expect(l1 > 0.8 * exact);
    try std.testing.expectEqual(@as(f32, 0), blk: {
        var d: f32 = 0;
        for (va.slice(), indexVector(&a).slice()) |p, q| d += @abs(p - q);
        break :blk d;
    });
}

test "a missing pitch sits in the middle of the pitch range" {
    var f: Features = .{};
    try std.testing.expectApproxEqAbs(index_weights.pitch * index_missing_log2_pitch, indexVector(&f).v[31], 1e-6);
    f.flags.pitch_observed = true;
    f.periodicity = 0.9;
    f.log2_pitch = 8.5;
    try std.testing.expectApproxEqAbs(index_weights.pitch * 8.5, indexVector(&f).v[31], 1e-6);
}
