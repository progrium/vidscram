//! Mode.beats: the original Scrambled Hackz scheme.
//!
//! The source is beat-tracked and cut into sixteenth notes ("units").
//! Every unit gets one descriptor over its whole length. The performance
//! is cut into slices of the same length, each starting at an onset (or
//! straight after the previous slice while sound continues). When a slice
//! ends, the unit with the closest descriptor is played whole, one slice
//! later, with its video. A silent slice plays nothing.
//!
//! Descriptor (psychoacoustic, level-independent):
//!   * specific loudness in 24 Bark bands for 5 equal time segments:
//!     outer-ear weighting, masking spread across bands, then a
//!     compressive power law (Zwicker), divided by the slice's mean total
//!     loudness
//!   * sharpness (loudness-weighted Bark centroid with Zwicker's
//!     high-band emphasis)
//!   * tonalness (1 - spectral flatness) and pitch strength (peak of the
//!     normalized autocorrelation, 94 Hz to 1 kHz)
//!   * temporal centroid of loudness (where in the slice the energy sits)
//! Each side is centered on its own long-term mean (the source's over the
//! collection, the performer's as a running mean), so a microphone and a
//! mastered mix are compared by how they differ from their own average.
//!
//! Consistency: units that sound alike (a loop repeats its kicks) are
//! merged onto one representative, and a performed sound close to one
//! heard before gets the unit that one got.
//!
//! Latency is one slice plus `delay`. Nothing here aims lower.

const std = @import("std");
const contracts = @import("contracts");
const dsp = @import("dsp");
const Sample = contracts.Sample;
const block = contracts.block_frames;
const Recorder = contracts.causality.Recorder;

pub const win = 1024;
pub const hop = 256;
pub const nbands = 24;
pub const nseg = 5;
pub const nscalar = 4;
pub const band_dims = nseg * nbands;
pub const dims = band_dims + nscalar;
const F = dsp.fft.Fft(win);
const sr: f32 = 48_000;

/// Slice length bounds: sixteenths between 200 and 62 BPM.
pub const min_slice = 3600;
pub const max_slice = 11_600;
/// Extra samples between a slice's end and its unit's first sample:
/// room to describe and search without a deadline.
pub const delay: Sample = 2048;

const bark_edges = [nbands + 1]f32{ 20, 100, 200, 300, 400, 510, 630, 770, 920, 1080, 1270, 1480, 1720, 2000, 2320, 2700, 3150, 3700, 4400, 5300, 6400, 7700, 9500, 12000, 15500 };

const Tables = struct {
    window: [win]f32,
    /// Bark band of each FFT bin, or 255.
    band_of: [F.bins]u8,
    /// Outer and middle ear transmission per band, linear power.
    ear: [nbands]f32,
    /// Masking spread: spread[i][j] is band j's contribution to band i.
    spread: [nbands][nbands]f32,
    /// Zwicker's sharpness weighting.
    sharp: [nbands]f32,
};

const tables: Tables = blk: {
    @setEvalBranchQuota(200_000);
    var t: Tables = undefined;
    for (&t.window, 0..) |*w, i| w.* = 0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f32, @floatFromInt(i)) / win);
    for (&t.band_of, 0..) |*b, k| {
        const f = @as(f32, @floatFromInt(k)) * sr / win;
        b.* = 255;
        for (0..nbands) |i| if (f >= bark_edges[i] and f < bark_edges[i + 1]) {
            b.* = i;
        };
    }
    for (0..nbands) |i| {
        const khz = 0.5 * (bark_edges[i] + bark_edges[i + 1]) / 1000.0;
        // Terhardt's ear transmission, floored at -20 dB so bass still counts.
        var db = -3.64 * std.math.pow(f32, khz, -0.8) + 6.5 * @exp(-0.6 * (khz - 3.3) * (khz - 3.3)) - 0.001 * khz * khz * khz * khz;
        db = @max(db, -20.0);
        t.ear[i] = std.math.pow(f32, 10.0, db / 10.0);
        for (0..nbands) |j| {
            // Schroeder's spreading function, in Bark.
            const dz = @as(f32, @floatFromInt(i)) - @as(f32, @floatFromInt(j)) + 0.474;
            const s_db = 15.81 + 7.5 * dz - 17.5 * @sqrt(1.0 + dz * dz);
            t.spread[i][j] = std.math.pow(f32, 10.0, s_db / 10.0);
        }
        const z = @as(f32, @floatFromInt(i)) + 0.5;
        t.sharp[i] = if (z < 15.8) 1.0 else 0.066 * @exp(0.171 * z);
    }
    break :blk t;
};

const FrameOut = struct {
    /// Specific loudness per Bark band.
    loud: [nbands]f32,
    /// Band energies before the ear model (for flatness).
    energy: [nbands]f32,
};

/// One 1024-sample frame. `power` receives the raw power spectrum.
fn analyzeFrame(x: *const [win]f32, power: *[F.bins]f32) FrameOut {
    var re: [win]f32 = undefined;
    var im: [win]f32 = undefined;
    for (&re, x, tables.window) |*r, s, w| r.* = s * w;
    F.power(&re, &im, 2.0 / (@as(f32, win) * 0.375 * win), power);
    var out: FrameOut = .{ .loud = undefined, .energy = @splat(0) };
    for (power, tables.band_of) |p, b| {
        if (b != 255) out.energy[b] += p;
    }
    var eared: [nbands]f32 = undefined;
    for (&eared, out.energy, tables.ear) |*e, en, w| e.* = en * w;
    for (&out.loud, 0..) |*l, i| {
        var e: f32 = 0;
        for (eared, tables.spread[i]) |en, s| e += en * s;
        // Zwicker's exponent; 1e-9 is about -90 dBFS per band.
        l.* = std.math.pow(f32, e + 1e-9, 0.23);
    }
    return out;
}

/// A descriptor before centering, and which of its parts are meaningful.
pub const Raw = struct {
    v: [dims]f32 = @splat(0),
    /// Leading time segments covered by the slice (1..nseg). 0: too short.
    segs: u8 = 0,
    peak: f32 = 0,
};

/// Accumulates a descriptor frame by frame, so the audio callback can
/// spread the work over several blocks.
pub const Describer = struct {
    seg_loud: [nseg][nbands]f32 = @splat(@splat(0)),
    seg_frames: [nseg]f32 = @splat(0),
    /// Segments the frames so far reach the end of.
    covered: u8 = 0,
    energy: [nbands]f32 = @splat(0),
    power: [F.bins]f32 = @splat(0),
    frames: u32 = 0,

    pub fn frameCount(len: usize) usize {
        return if (len < win) 0 else (len - win) / hop + 1;
    }

    /// Frame `k` of a slice whose full (untruncated) length is `full`.
    pub fn add(d: *Describer, x: *const [win]f32, k: usize, full: usize) void {
        var p: [F.bins]f32 = undefined;
        const f = analyzeFrame(x, &p);
        // A frame counts toward the two segments its center lies between,
        // so a slice cut a few milliseconds off still reads the same.
        const center = k * hop + win / 2;
        const pos = @as(f32, @floatFromInt(center)) * nseg / @as(f32, @floatFromInt(full)) - 0.5;
        const lo: usize = @intFromFloat(std.math.clamp(@floor(pos), 0, nseg - 1));
        const hi = @min(nseg - 1, lo + 1);
        const wh = std.math.clamp(pos - @as(f32, @floatFromInt(lo)), 0, 1);
        for (&d.seg_loud[lo], &d.seg_loud[hi], f.loud) |*a, *b, l| {
            a.* += l * (1 - wh);
            b.* += l * wh;
        }
        d.seg_frames[lo] += 1 - wh;
        d.seg_frames[hi] += wh;
        d.covered = @max(d.covered, @min(nseg, ((k * hop + win) * nseg + full / 2) / full));
        for (&d.energy, f.energy) |*a, e| a.* += e;
        for (&d.power, p) |*a, e| a.* += e;
        d.frames += 1;
    }

    pub fn finish(d: *Describer, peak: f32) Raw {
        var raw: Raw = .{ .peak = peak };
        var segs: u8 = 0;
        while (segs < nseg and segs < d.covered and d.seg_frames[segs] > 0.5) segs += 1;
        raw.segs = segs;
        if (segs == 0) return raw;
        var total: f32 = 0;
        var tc: f32 = 0;
        var mean_band: [nbands]f32 = @splat(0);
        for (0..segs) |s| {
            const n = d.seg_frames[s];
            var seg_total: f32 = 0;
            for (&d.seg_loud[s], &mean_band) |*l, *m| {
                l.* /= n;
                seg_total += l.*;
                m.* += l.*;
            }
            total += seg_total;
            tc += seg_total * (@as(f32, @floatFromInt(s)) + 0.5);
        }
        const norm = @as(f32, @floatFromInt(segs)) / total;
        for (0..segs) |s| {
            for (d.seg_loud[s], 0..) |l, b| raw.v[s * nbands + b] = l * norm * nbands;
        }
        // Sharpness.
        var num: f32 = 0;
        for (mean_band, tables.sharp, 0..) |m, g, i| num += m * g * (@as(f32, @floatFromInt(i)) + 0.5);
        raw.v[band_dims + 0] = num / total;
        // Tonalness: 1 - flatness of the band energies.
        var log_sum: f32 = 0;
        var sum: f32 = 0;
        for (d.energy) |e| {
            log_sum += @log(e + 1e-12);
            sum += e + 1e-12;
        }
        raw.v[band_dims + 1] = 1.0 - @exp(log_sum / nbands) / (sum / nbands);
        // Pitch strength: autocorrelation is the transform of the power spectrum.
        var re: [win]f32 = undefined;
        var im: [win]f32 = @splat(0);
        for (0..F.bins) |k| re[k] = d.power[k];
        for (1..win / 2) |k| re[win - k] = d.power[k];
        re[0] = 0;
        F.forward(&re, &im);
        var best: f32 = 0;
        for (48..511) |lag| best = @max(best, re[lag]);
        raw.v[band_dims + 2] = if (re[0] > 0) @max(0, best / re[0]) else 0;
        // Temporal centroid, 0..1 (meaningful for whole slices only).
        raw.v[band_dims + 3] = tc / total / nseg;
        return raw;
    }
};

/// Describe a whole contiguous slice at once (indexing and tests).
pub fn describe(x: []const f32, full: usize) Raw {
    var d: Describer = .{};
    var peak: f32 = 0;
    for (x) |s| peak = @max(peak, @abs(s));
    for (0..Describer.frameCount(x.len)) |k| d.add(x[k * hop ..][0..win], k, full);
    return d.finish(peak);
}

// ---------------------------------------------------------------- beats

pub const Beats = struct {
    /// Samples per beat.
    period: f32,
    /// Beat positions in samples, ascending.
    at: []usize,
};

/// Ellis-style beat tracker: loudness flux, tempo from its
/// autocorrelation (preferring about 120 BPM), then the beat sequence
/// that best trades onset strength against an even period.
pub fn trackBeats(gpa: std.mem.Allocator, pcm: []const i16) !Beats {
    const n = Describer.frameCount(pcm.len);
    if (n < 64) return .{ .period = 24_000, .at = try gpa.alloc(usize, 0) };
    const flux = try gpa.alloc(f32, n);
    defer gpa.free(flux);
    var prev: [nbands]f32 = @splat(0);
    var x: [win]f32 = undefined;
    var p: [F.bins]f32 = undefined;
    for (flux, 0..) |*fl, k| {
        for (&x, pcm[k * hop ..][0..win]) |*d, s| d.* = @as(f32, @floatFromInt(s)) / 32768.0;
        const f = analyzeFrame(&x, &p);
        var sum: f32 = 0;
        for (f.loud, prev) |a, b| sum += @max(0, a - b);
        fl.* = if (k == 0) 0 else sum;
        prev = f.loud;
    }
    // Remove the local mean, normalize.
    const env = try gpa.alloc(f32, n);
    defer gpa.free(env);
    var acc: f64 = 0;
    for (flux) |v| acc += v;
    const mean: f32 = @floatCast(acc / @as(f64, @floatFromInt(n)));
    var sq: f64 = 0;
    for (env, flux) |*e, v| {
        e.* = v - mean;
        sq += e.* * e.*;
    }
    const sd: f32 = @floatCast(@sqrt(sq / @as(f64, @floatFromInt(n))) + 1e-9);
    for (env) |*e| e.* /= sd;

    // Tempo.
    const fps = sr / hop;
    const lag_min: usize = @intFromFloat(fps * 60.0 / 200.0);
    const lag_max: usize = @min(n / 2, @as(usize, @intFromFloat(fps * 60.0 / 62.0)));
    var best_lag: usize = @intFromFloat(fps * 0.5);
    var best_score: f32 = -std.math.inf(f32);
    var lag = lag_min;
    while (lag <= lag_max) : (lag += 1) {
        var r: f64 = 0;
        // A beat period also lines up at 2 and 4 times itself.
        for ([_]usize{ 1, 2, 4 }) |m| {
            const l = lag * m;
            if (l >= n) continue;
            var a: f64 = 0;
            var i: usize = 0;
            while (i + l < n) : (i += 1) a += env[i] * env[i + l];
            r += a / @as(f64, @floatFromInt(n - l));
        }
        const bpm = 60.0 * fps / @as(f32, @floatFromInt(lag));
        const oct = @log2(bpm / 120.0);
        const score = @as(f32, @floatCast(r)) * @exp(-0.5 * oct * oct / (0.7 * 0.7));
        if (score > best_score) {
            best_score = score;
            best_lag = lag;
        }
    }
    const period: f32 = @floatFromInt(best_lag);

    // Dynamic programming over frames.
    const score = try gpa.alloc(f32, n);
    defer gpa.free(score);
    const back = try gpa.alloc(i32, n);
    defer gpa.free(back);
    const tightness: f32 = 100;
    for (0..n) |t| {
        var best: f32 = 0;
        var from: i32 = -1;
        const lo = t -| (2 * best_lag);
        const hi = t -| (best_lag / 2);
        var q = lo;
        while (q < hi) : (q += 1) {
            const lr = @log(@as(f32, @floatFromInt(t - q)) / period);
            const s = score[q] - tightness * lr * lr;
            if (s > best) {
                best = s;
                from = @intCast(q);
            }
        }
        score[t] = env[t] + best;
        back[t] = from;
    }
    var end: usize = n - 1;
    for (n -| best_lag..n) |t| {
        if (score[t] > score[end]) end = t;
    }
    var list: std.ArrayList(usize) = .empty;
    errdefer list.deinit(gpa);
    var t: i32 = @intCast(end);
    while (t >= 0) : (t = back[@intCast(t)]) try list.append(gpa, @as(usize, @intCast(t)) * hop + win / 2);
    std.mem.reverse(usize, list.items);
    return .{ .period = period * hop, .at = try list.toOwnedSlice(gpa) };
}

// ---------------------------------------------------------------- index

pub const Unit = struct {
    source_id: contracts.SourceId,
    /// First sample, relative to its source.
    start: Sample,
    len: u32,
    /// Index of `start` in the collection PCM.
    pcm_index: usize,
    /// The unit played when this one is the closest: itself, or the
    /// representative of the units that sound like it.
    canon: u32,
};

pub const Index = struct {
    units: []Unit,
    /// units.len × dims, centered and scaled.
    vecs: []f32,
    /// Unit indices that are searched (the representatives).
    reps: []u32,
    mean: [dims]f32,
    /// Long-term loudness per Bark band (the mean over time segments).
    band_mean: [nbands]f32,
    scale: [dims]f32,
    /// Nominal slice length: the median unit length.
    slice_len: usize,
    bpm: f32,
    pcm: []const i16,

    /// Squared weight of each scalar next to one band dimension.
    const scalar_weight = [nscalar]f32{ 12, 6, 6, 4 };
    /// Units closer than this (mean squared difference per dimension, in
    /// scaled units) are one sound.
    pub const merge_radius: f32 = 0.25;
    /// Units start at every 1/phases of a sixteenth, so a slice cut
    /// anywhere has a unit cut within 1/(2·phases) of the same place.
    pub const phases: usize = 8;

    pub fn build(gpa: std.mem.Allocator, loaded: *const contracts.engine.Loaded) !Index {
        var units: std.ArrayList(Unit) = .empty;
        errdefer units.deinit(gpa);
        var raws: std.ArrayList(Raw) = .empty;
        defer raws.deinit(gpa);
        var periods: f64 = 0;
        var lens: std.ArrayList(u32) = .empty;
        defer lens.deinit(gpa);
        const scratch = try gpa.alloc(f32, max_slice + win);
        defer gpa.free(scratch);

        for (loaded.manifest.sources) |src| {
            const pcm = loaded.sourcePcm(src);
            const beats = try trackBeats(gpa, pcm);
            defer gpa.free(beats.at);
            periods += beats.period;
            if (beats.at.len < 2) continue;
            // Sixteenths: four per beat, and the same spacing before the
            // first beat and after the last.
            var bounds: std.ArrayList(usize) = .empty;
            defer bounds.deinit(gpa);
            const first_gap = beats.at[1] - beats.at[0];
            var lead = beats.at[0];
            while (lead >= first_gap / 4) lead -= first_gap / 4;
            while (lead < beats.at[0]) : (lead += first_gap / 4) try bounds.append(gpa, lead);
            if (bounds.items.len > 0 and beats.at[0] - bounds.items[bounds.items.len - 1] < first_gap / 8) _ = bounds.pop();
            for (beats.at[0 .. beats.at.len - 1], beats.at[1..]) |a, b| {
                for (0..4) |q| try bounds.append(gpa, a + (b - a) * q / 4);
            }
            const last_gap = beats.at[beats.at.len - 1] - beats.at[beats.at.len - 2];
            var tail = beats.at[beats.at.len - 1];
            while (tail < pcm.len) : (tail += @max(1, last_gap / 4)) try bounds.append(gpa, tail);
            try bounds.append(gpa, pcm.len);

            for (bounds.items[0 .. bounds.items.len - 1], bounds.items[1..]) |a0, b| {
                for (0..phases) |ph| {
                    const a = a0 + (b - a0) * ph / phases;
                    const len = @min(b - a0, max_slice);
                    if (len < min_slice / 2 or a + len > pcm.len) continue;
                    for (scratch[0..len], pcm[a..][0..len]) |*d, s| d.* = @as(f32, @floatFromInt(s)) / 32768.0;
                    const raw = describe(scratch[0..len], len);
                    // A silent stretch is not a unit: silence is played as silence.
                    if (raw.segs < nseg or raw.peak < 0.02) continue;
                    try units.append(gpa, .{
                        .source_id = src.source_id,
                        .start = @intCast(a),
                        .len = @intCast(len),
                        .pcm_index = @as(usize, @intCast(src.pcm_start)) + a,
                        .canon = @intCast(units.items.len),
                    });
                    try raws.append(gpa, raw);
                    try lens.append(gpa, @intCast(len));
                }
            }
        }

        var ix: Index = .{
            .units = &.{},
            .vecs = &.{},
            .reps = &.{},
            .mean = @splat(0),
            .band_mean = @splat(0),
            .scale = @splat(1),
            .slice_len = 5400,
            .bpm = 0,
            .pcm = loaded.pcm,
        };
        const n = units.items.len;
        if (loaded.manifest.sources.len > 0) {
            const period: f32 = @floatCast(periods / @as(f64, @floatFromInt(loaded.manifest.sources.len)));
            ix.bpm = 60.0 * sr / period;
        }
        if (n > 0) {
            std.sort.block(u32, lens.items, {}, std.sort.asc(u32));
            ix.slice_len = std.math.clamp(lens.items[n / 2], min_slice, max_slice);
            // Center, then one scale for all band dimensions and one per scalar.
            for (raws.items) |r| {
                for (&ix.mean, r.v) |*m, v| m.* += v / @as(f32, @floatFromInt(n));
            }
            for (0..band_dims) |i| ix.band_mean[i % nbands] += ix.mean[i] / nseg;
            var varsum: [dims]f64 = @splat(0);
            for (raws.items) |r| {
                for (&varsum, r.v, ix.mean) |*a, v, m| a.* += (v - m) * (v - m);
            }
            var band_var: f64 = 0;
            for (varsum[0..band_dims]) |v| band_var += v;
            const band_sd: f32 = @floatCast(@sqrt(band_var / @as(f64, @floatFromInt(n * band_dims))) + 1e-9);
            for (ix.scale[0..band_dims]) |*s| s.* = 1.0 / band_sd;
            for (0..nscalar) |i| {
                const sd: f32 = @floatCast(@sqrt(varsum[band_dims + i] / @as(f64, @floatFromInt(n))) + 1e-9);
                ix.scale[band_dims + i] = @sqrt(scalar_weight[i]) / sd;
            }
        }
        ix.vecs = try gpa.alloc(f32, n * dims);
        errdefer gpa.free(ix.vecs);
        for (raws.items, 0..) |r, i| {
            for (ix.vecs[i * dims ..][0..dims], r.v, ix.mean, ix.scale) |*o, v, m, s| o.* = (v - m) * s;
        }
        ix.units = try units.toOwnedSlice(gpa);
        errdefer gpa.free(ix.units);

        // Merge units that sound alike: the first of each kind in source
        // order leads, later ones within the radius point at it.
        var reps: std.ArrayList(u32) = .empty;
        errdefer reps.deinit(gpa);
        const limit = merge_radius * @as(f32, dims);
        for (0..n) |i| {
            var best: f32 = limit;
            var lead: ?u32 = null;
            for (reps.items) |r| {
                const d = sqDist(ix.vecs[i * dims ..][0..dims], ix.vecs[r * dims ..][0..dims], best);
                if (d < best) {
                    best = d;
                    lead = r;
                }
            }
            if (lead) |r| {
                ix.units[i].canon = r;
            } else try reps.append(gpa, @intCast(i));
        }
        ix.reps = try reps.toOwnedSlice(gpa);
        return ix;
    }

    pub fn deinit(ix: *Index, gpa: std.mem.Allocator) void {
        gpa.free(ix.units);
        gpa.free(ix.vecs);
        gpa.free(ix.reps);
        ix.* = undefined;
    }

    pub fn vec(ix: *const Index, unit: u32) *const [dims]f32 {
        return ix.vecs[unit * dims ..][0..dims];
    }

    pub const Found = struct { unit: u32, distance: f32 };

    /// Closest representative to a centered, scaled query of which the
    /// first `segs` time segments are valid.
    pub fn nearest(ix: *const Index, q: *const [dims]f32, segs: u8) ?Found {
        var best: ?Found = null;
        for (ix.reps) |r| {
            const d = maskedDist(q, ix.vec(r), segs, if (best) |b| b.distance else std.math.inf(f32));
            if (best == null or d < best.?.distance) best = .{ .unit = r, .distance = d };
        }
        return best;
    }
};

fn sqDist(a: *const [dims]f32, b: *const [dims]f32, stop: f32) f32 {
    var d: f32 = 0;
    var i: usize = 0;
    while (i < dims) : (i += nbands) {
        const end = @min(dims, i + nbands);
        for (a[i..end], b[i..end]) |x, y| d += (x - y) * (x - y);
        if (d >= stop) return d;
    }
    return d;
}

/// Distance over the valid part of a truncated slice, scaled up to a
/// whole slice's worth. The temporal centroid counts for whole slices only.
pub fn maskedDist(q: *const [dims]f32, u: *const [dims]f32, segs: u8, stop: f32) f32 {
    if (segs >= nseg) return sqDist(q, u, stop);
    var d: f32 = 0;
    const n = @as(usize, segs) * nbands;
    for (q[0..n], u[0..n]) |x, y| d += (x - y) * (x - y);
    d *= @as(f32, nseg) / @as(f32, @floatFromInt(segs));
    for (q[band_dims .. band_dims + 3], u[band_dims .. band_dims + 3]) |x, y| d += (x - y) * (x - y);
    return d;
}

// ---------------------------------------------------------------- player

/// What the player decided for one slice of input (tests and reports).
pub const Decision = struct {
    /// Input slice [in_start, in_start + in_len).
    in_start: Sample,
    in_len: u32,
    unit: u32,
    distance: f32,
    /// The answer was reused from an earlier, similar slice.
    remembered: bool,
};

pub const Player = struct {
    index: *const Index,
    sources: []const contracts.Source,
    gate: f32 = 0.01,
    output_gain: f32 = 1.0,
    /// Optional log of every decision; `log_len` counts all of them.
    log: []Decision = &.{},
    log_len: usize = 0,

    // Input.
    ring: [ring_len]f32 = @splat(0),
    expected_start: Sample = 0,
    peaks: [peak_hist]f32 = @splat(0),
    peak_at: usize = 0,
    /// Open slice start, or null while idle.
    open: ?Sample = null,
    open_peak: f32 = 0,
    run_peak: f32 = 0,
    // Performer's running mean descriptor.
    in_band: [nbands]f32 = @splat(0),
    in_sharp: f32 = 0,
    in_count: f32 = 0,
    // Sounds heard before and what they got.
    memo: [memo_len]Memo = undefined,
    memo_count: usize = 0,
    memo_next: usize = 0,
    // Work in progress.
    jobs: [max_jobs]Job = undefined,
    job_head: usize = 0,
    job_count: usize = 0,
    describer: Describer = .{},
    q: [dims]f32 = @splat(0),
    q_segs: u8 = 0,
    found: Index.Found = .{ .unit = 0, .distance = 0 },
    // Output.
    plays: [max_plays]Play = undefined,
    play_head: usize = 0,
    play_count: usize = 0,
    next_event: contracts.EventId = 1,
    sounding: ?Play = null,
    // Counters.
    slices: u64 = 0,
    events: u64 = 0,
    silent_slices: u64 = 0,
    dropped: u64 = 0,

    const ring_len = 32_768;
    const peak_hist = 32;
    const max_jobs = 4;
    const max_plays = 8;
    const memo_len = 256;
    /// A performed sound this close (mean squared difference per
    /// dimension) to a remembered one gets the remembered unit.
    pub const memo_radius: f32 = 0.5;
    pub const prior_weight: f32 = 8;
    /// The running mean stops forgetting more slowly than this many slices.
    pub const adapt_cap: f32 = 1000;
    const fade_in = 32;
    const fade_out = 192;

    const Memo = struct { q: [dims]f32, unit: u32, count: f32 };
    const Job = struct { start: Sample, len: u32, peak: f32, frame: u32 = 0, frames: u32, described: bool = false, searched: usize = 0 };
    const search_per_block = 1024;
    const Play = struct {
        event_id: contracts.EventId,
        start: Sample,
        len: u32,
        unit: u32,
        gain: f32,
        observation_end: Sample,
        ready: Sample,
    };

    pub fn init(index: *const Index, sources: []const contracts.Source, settings: contracts.engine.Settings) Player {
        return .{ .index = index, .sources = sources, .gate = settings.gate_threshold, .output_gain = settings.output_gain };
    }

    fn ringAt(p: *const Player, s: Sample) f32 {
        return p.ring[@intCast(@mod(s, ring_len))];
    }

    pub fn process(p: *Player, block_start: Sample, input: *const [block]f32, output: *[block]f32, rec: *Recorder) void {
        if (block_start != p.expected_start) {
            // The stream skipped: forget the open slice and pending work.
            p.open = null;
            p.job_count = 0;
            p.peaks = @splat(0);
        }
        p.expected_start = block_start + block;
        const L: Sample = @intCast(p.index.slice_len);

        // 1. Play.
        for (output, 0..) |*o, i| {
            const s = block_start + @as(Sample, @intCast(i));
            if (p.sounding) |pl| {
                if (s >= pl.start + pl.len) {
                    p.sounding = null;
                    const next_now = p.play_count > 0 and p.plays[p.play_head].start <= s;
                    if (!next_now) rec.emit(.{ .render = p.event(pl, s, .fade_out, pl.len) });
                }
            }
            while (p.play_count > 0 and p.plays[p.play_head].start <= s) {
                const pl = p.plays[p.play_head];
                p.play_head = (p.play_head + 1) % max_plays;
                p.play_count -= 1;
                if (pl.start < s) {
                    p.dropped += 1;
                    continue;
                }
                p.sounding = pl;
                p.events += 1;
                rec.emit(.{ .render = p.event(pl, s, .attack, 0) });
            }
            o.* = 0;
            if (p.sounding) |pl| {
                const k: usize = @intCast(s - pl.start);
                const u = p.index.units[pl.unit];
                var g = pl.gain;
                if (k < fade_in) g *= @as(f32, @floatFromInt(k + 1)) / fade_in;
                const left = pl.len - k;
                if (left <= fade_out) g *= @as(f32, @floatFromInt(left)) / fade_out;
                const x = @as(f32, @floatFromInt(p.index.pcm[u.pcm_index + k])) / 32768.0;
                o.* = std.math.clamp(x * g, -1.0, 1.0);
            }
        }

        // 2. Listen.
        var peak: f32 = 0;
        for (input, 0..) |x, i| {
            p.ring[@intCast(@mod(block_start + @as(Sample, @intCast(i)), ring_len))] = x;
            peak = @max(peak, @abs(x));
        }
        // Loudest block between about 5 and 35 ms ago.
        var ref: f32 = 0;
        for (4..28) |back| ref = @max(ref, p.peaks[(p.peak_at + peak_hist - back) % peak_hist]);
        p.peaks[p.peak_at] = peak;
        p.peak_at = (p.peak_at + 1) % peak_hist;
        const end = block_start + block;
        const onset = peak > p.gate and peak > 2.0 * ref;

        if (p.open) |a| {
            if (onset and block_start - a >= @divTrunc(L, 3)) {
                // A new hit cuts the slice short and starts the next one.
                const cut = block_start - block / 2;
                p.close(a, cut);
                p.open = cut;
                p.open_peak = peak;
            } else {
                p.open_peak = @max(p.open_peak, peak);
                if (end >= a + L) {
                    const was_silent = p.open_peak <= p.gate;
                    p.close(a, a + L);
                    // Sound carries on: the next slice follows directly.
                    p.open = if (was_silent) null else a + L;
                    p.open_peak = 0;
                    var k = a + L;
                    while (k < end) : (k += 1) p.open_peak = @max(p.open_peak, @abs(p.ringAt(k)));
                }
            }
        } else if (peak > p.gate) {
            p.open = @max(0, block_start - block / 2);
            p.open_peak = peak;
        }

        // 3. Describe and match, a few frames per block.
        p.work(end);
    }

    fn close(p: *Player, a: Sample, b: Sample) void {
        p.slices += 1;
        if (p.open_peak <= p.gate) {
            p.silent_slices += 1;
            return;
        }
        const len: u32 = @intCast(b - a);
        const frames: u32 = @intCast(Describer.frameCount(len));
        if (frames == 0) return;
        if (p.job_count == max_jobs) {
            p.dropped += 1;
            return;
        }
        p.jobs[(p.job_head + p.job_count) % max_jobs] = .{ .start = a, .len = len, .peak = p.open_peak, .frames = frames };
        p.job_count += 1;
    }

    fn work(p: *Player, now: Sample) void {
        if (p.job_count == 0) return;
        const job = &p.jobs[p.job_head];
        if (job.frame == 0) p.describer = .{};
        const per_block = (job.frames + 9) / 10;
        var done: u32 = 0;
        var x: [win]f32 = undefined;
        while (job.frame < job.frames and done < per_block) : ({
            job.frame += 1;
            done += 1;
        }) {
            const at = job.start + @as(Sample, job.frame) * hop;
            for (&x, 0..) |*d, i| d.* = p.ringAt(at + @as(Sample, @intCast(i)));
            p.describer.add(&x, job.frame, p.index.slice_len);
        }
        if (job.frame < job.frames) return;
        if (!job.described) {
            job.described = true;
            p.query(job);
            return;
        }
        // Search a stretch of the representatives per block.
        const reps = p.index.reps;
        const stop = @min(reps.len, job.searched + search_per_block);
        for (reps[job.searched..stop]) |r| {
            const d = maskedDist(&p.q, p.index.vec(r), p.q_segs, p.found.distance);
            if (d < p.found.distance) p.found = .{ .unit = r, .distance = d };
        }
        job.searched = stop;
        if (stop < reps.len) return;
        const j = job.*;
        p.job_head = (p.job_head + 1) % max_jobs;
        p.job_count -= 1;
        if (p.q_segs > 0 and reps.len > 0) p.decide(j, now);
    }

    /// Turn the finished frames into the centered, scaled query.
    fn query(p: *Player, job: *const Job) void {
        const ix = p.index;
        const raw = p.describer.finish(job.peak);
        p.q_segs = raw.segs;
        p.found = .{ .unit = 0, .distance = std.math.inf(f32) };
        if (raw.segs == 0) return;
        const whole = raw.segs == nseg;
        // The performer's long-term spectrum is brought onto the source's:
        // each Bark band (and sharpness) is rescaled by the ratio of the
        // two long-term means, so a microphone and a mastered mix are
        // compared by how each sound differs from its own side's average.
        const prior: f32 = prior_weight;
        if (whole) {
            p.in_count = @min(adapt_cap, p.in_count + 1);
            for (&p.in_band, 0..) |*m, b| {
                var v: f32 = 0;
                for (0..nseg) |s| v += raw.v[s * nbands + b];
                m.* += (v / nseg - m.*) / p.in_count;
            }
            p.in_sharp += (raw.v[band_dims] - p.in_sharp) / p.in_count;
        }
        const q = &p.q;
        const w = p.in_count / (p.in_count + prior);
        for (0..nbands) |b| {
            const r = std.math.clamp(ix.band_mean[b] / @max(p.in_band[b], 1e-6), 0.2, 5.0);
            const k = 1.0 + w * (r - 1.0);
            for (0..nseg) |s| q[s * nbands + b] = raw.v[s * nbands + b] * k;
        }
        @memcpy(q[band_dims..], raw.v[band_dims..]);
        if (p.in_sharp > 0) q[band_dims] *= 1.0 + w * (ix.mean[band_dims] / p.in_sharp - 1.0);
        for (q, ix.mean, ix.scale) |*o, sm, sc| o.* = (o.* - sm) * sc;
    }

    fn decide(p: *Player, job: Job, now: Sample) void {
        const ix = p.index;
        const q = p.q;
        const whole = p.q_segs == nseg;
        const found = p.found;
        var unit = found.unit;
        var distance = found.distance;
        var remembered = false;
        // A sound that is not in the source itself (a voice, not a sample
        // of the collection) gets what the last sound like it got.
        if (whole and found.distance > Index.merge_radius * @as(f32, dims)) {
            var best: f32 = memo_radius * @as(f32, dims);
            var hit: ?usize = null;
            for (p.memo[0..p.memo_count], 0..) |*m, i| {
                const d = sqDist(&q, &m.q, best);
                if (d < best) {
                    best = d;
                    hit = i;
                }
            }
            if (hit) |i| {
                const m = &p.memo[i];
                unit = m.unit;
                distance = best;
                remembered = true;
                // The remembered sound drifts toward how it is made now.
                m.count = @min(16, m.count + 1);
                for (&m.q, q) |*a, b| a.* += (b - a.*) / m.count;
            } else {
                p.memo[p.memo_next] = .{ .q = q, .unit = unit, .count = 1 };
                p.memo_next = (p.memo_next + 1) % memo_len;
                p.memo_count = @min(memo_len, p.memo_count + 1);
            }
        }

        if (p.log_len < p.log.len) p.log[p.log_len] = .{ .in_start = job.start, .in_len = job.len, .unit = unit, .distance = distance, .remembered = remembered };
        p.log_len += 1;

        // Louder and softer playing is followed at half strength,
        // relative to the performer's own recent peak.
        p.run_peak = @max(job.peak, p.run_peak * 0.999);
        const gain = p.output_gain * std.math.clamp(@sqrt(job.peak / p.run_peak), 0.35, 1.0);
        const start = job.start + @as(Sample, @intCast(ix.slice_len)) + delay;
        if (start < now or p.play_count == max_plays) {
            p.dropped += 1;
            return;
        }
        p.plays[(p.play_head + p.play_count) % max_plays] = .{
            .event_id = p.next_event,
            .start = start,
            .len = @min(job.len, ix.units[unit].len),
            .unit = unit,
            .gain = gain,
            .observation_end = job.start + job.len,
            .ready = now,
        };
        p.next_event += 1;
        p.play_count += 1;
    }

    fn event(p: *const Player, pl: Play, at: Sample, tr: contracts.Transition, offset: u32) contracts.RenderEvent {
        const u = p.index.units[pl.unit];
        var cursor = u.start + offset;
        for (p.sources) |s| {
            if (s.source_id == u.source_id) cursor = @min(cursor, s.len() - 1);
        }
        return .{
            .event_id = pl.event_id,
            .observation_end = pl.observation_end,
            .ready_sample = pl.ready,
            .due_sample = if (tr == .attack) pl.start else pl.start + pl.len,
            .actual_sample = at,
            .source_id = u.source_id,
            .transition = tr,
            .fallback = .none,
            .source_cursor = cursor,
            .gain = if (tr == .attack) pl.gain else 0,
        };
    }
};

/// The engine contract around `Player` (replay and the causality harness).
pub const Engine = struct {
    index: *Index,
    owned: bool,
    player: Player,

    /// Replay runs the same engine several times; it may lend an index
    /// built once from the same collection.
    pub var lent: ?*Index = null;

    pub fn init(gpa: std.mem.Allocator, ctx: *const contracts.engine.Context) !Engine {
        if (lent) |ix| if (ix.pcm.ptr == ctx.collection.pcm.ptr) {
            return .{ .index = ix, .owned = false, .player = .init(ix, ctx.collection.manifest.sources, ctx.settings) };
        };
        const ix = try gpa.create(Index);
        errdefer gpa.destroy(ix);
        ix.* = try Index.build(gpa, ctx.collection);
        return .{ .index = ix, .owned = true, .player = .init(ix, ctx.collection.manifest.sources, ctx.settings) };
    }

    pub fn deinit(self: *Engine, gpa: std.mem.Allocator) void {
        if (self.owned) {
            self.index.deinit(gpa);
            gpa.destroy(self.index);
        }
    }

    pub fn processBlock(self: *Engine, block_start: Sample, input: *const [block]f32, output: *[block]f32, rec: *Recorder) void {
        self.player.process(block_start, input, output, rec);
    }
};
