//! The "long" fixture: a ten-minute seeded corpus for the M5 replay
//! (plan §4) and the body-recovery check (spec §9.3). Generated on
//! demand (`zig build fixtures-long`), never committed.
//!
//!   media/: 10 sources × 60 s (WAV only, ready for `hackz index`) of varied, mostly unique sounds: pitched plucks,
//!   vowel-like tones, kicks, hats and noise swells with random gaps.
//!   performance.wav: ten minutes stitched from 60 ten-second excerpts of
//!   those sources (gain 0.5–1.0), with the excerpt table in truth.jsonl,
//!   so every body decision has a known correct source and cursor.
//!   collection/: reference manifest, audio.pcm and a small 32×18 proxy
//!   frames.pack (barcoded like tiny), no fragments (features are B's).

const std = @import("std");
const c = @import("contracts");
const tiny = @import("tiny.zig");
const Sample = c.Sample;

pub const name = "long";
pub const seed: u64 = 0x5C4A_4B1E_0000_0002;
pub const source_count = 10;
pub const source_len: Sample = 60 * 48_000;
pub const excerpt_len: Sample = 10 * 48_000;
pub const excerpt_count = 60;
pub const perf_len: Sample = excerpt_len * excerpt_count;

/// Corpus sizes. `full` is the ten-minute M5 corpus above; `short` is the
/// same generator at a minute-long scale (10 × 12 s sources, 30 s
/// performance of 2 s excerpts) for the replay smoke run on every PR.
pub const Spec = struct {
    source_len: Sample,
    excerpt_len: Sample,
    excerpt_count: usize,

    pub fn perfLen(comptime s: Spec) Sample {
        return s.excerpt_len * @as(Sample, s.excerpt_count);
    }
};
pub const full: Spec = .{ .source_len = source_len, .excerpt_len = excerpt_len, .excerpt_count = excerpt_count };
pub const short: Spec = .{ .source_len = 12 * 48_000, .excerpt_len = 2 * 48_000, .excerpt_count = 15 };
pub const frame_w = 32;
pub const frame_h = 18;
pub const frame_bytes = frame_w * frame_h * 3;
pub const fps = 30;

/// One excerpt of the performance: perf[perf_start, perf_start+len) is
/// source `source_id` from `source_sample`, scaled by `gain`.
pub const Truth = struct {
    pub const jsonl_type = "truth";
    perf_start: Sample,
    len: Sample,
    source_id: c.SourceId,
    source_sample: Sample,
    gain: f32,
};

const Kind = enum { pluck, vowel, kick, hat, swell };

fn synthEvent(out: []f64, rng: *c.SplitMix64) Sample {
    const sr: f64 = 48_000;
    const kind: Kind = @fromBackingInt(@intCast(rng.next() % 5));
    const level = 0.3 + 0.6 * rng.float();
    const len: usize = switch (kind) {
        .pluck => 4800 + @as(usize, @intCast(rng.next() % 24000)),
        .vowel => 9600 + @as(usize, @intCast(rng.next() % 28800)),
        .kick => 4800,
        .hat => 1200 + @as(usize, @intCast(rng.next() % 3600)),
        .swell => 9600 + @as(usize, @intCast(rng.next() % 19200)),
    };
    const f0 = 110.0 * (1.0 + 7.0 * rng.float()); // 110–880 Hz
    const formant = 1.0 + 5.0 * rng.float();
    const kick_base = 40.0 + 40.0 * rng.float();
    const tau = 0.02 + 0.2 * rng.float();
    var phase: f64 = 0.25;
    var prev: f64 = 0;
    var lp: f64 = 0;
    const n = @min(len, out.len);
    for (0..n) |i| {
        const t = @as(f64, @floatFromInt(i)) / sr;
        const tail = 1.0 - @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(len));
        const v: f64 = switch (kind) {
            .pluck => blk: {
                const p = f0 * t;
                break :blk 0.5 * tiny.hyper(t, tau) * (tiny.sinTurns(p) + 0.4 * tiny.sinTurns(2 * p) + 0.2 * tiny.sinTurns(3 * p));
            },
            .vowel => blk: {
                const p = f0 * t;
                const attack = @min(1.0, t / 0.02);
                var s: f64 = 0;
                var h: f64 = 1;
                while (h <= 8) : (h += 1) {
                    const d = h - formant;
                    s += tiny.sinTurns(h * p) / (1.0 + d * d);
                }
                break :blk 0.3 * attack * s;
            },
            .kick => blk: {
                phase += (kick_base + 100.0 * tiny.hyper(t, 0.01)) / sr;
                break :blk 0.9 * tiny.hyper(t, 0.06) * tiny.sinTurns(phase);
            },
            .hat => blk: {
                const w = rng.signed();
                const hp = 0.5 * (w - prev);
                prev = w;
                break :blk 0.6 * tiny.hyper(t, tau / 8.0) * hp;
            },
            .swell => blk: {
                const w = rng.signed();
                lp += (w - lp) * (0.05 + 0.4 * formant / 6.0);
                const env = if (t < 0.1) t / 0.1 else 1.0;
                break :blk 0.5 * env * lp;
            },
        };
        out[i] += level * tail * v;
    }
    return @intCast(len);
}

pub fn sourceSamples(gpa: std.mem.Allocator, id: c.SourceId) ![]i16 {
    return sourceSamplesLen(gpa, id, source_len);
}

/// Source `id` at `samples` samples: the same events as the full-length
/// source, cut short.
pub fn sourceSamplesLen(gpa: std.mem.Allocator, id: c.SourceId, samples: Sample) ![]i16 {
    const acc = try gpa.alloc(f64, @intCast(samples));
    defer gpa.free(acc);
    @memset(acc, 0);
    var rng = c.SplitMix64.init(seed ^ (0x1000 + @as(u64, id)));
    var pos: Sample = 2400 + @as(Sample, @intCast(rng.next() % 4800));
    while (pos < samples - 4800) {
        const len = synthEvent(acc[@intCast(pos)..], &rng);
        // Overlap sometimes, otherwise leave a gap of up to 400 ms.
        const gap: Sample = @intCast(rng.next() % 19200);
        pos += if (rng.next() % 4 == 0) @divTrunc(len, 2) else len + gap;
    }
    const out = try gpa.alloc(i16, acc.len);
    for (acc, out) |x, *o| o.* = tiny.quantize(x);
    return out;
}

pub fn truthTable() [excerpt_count]Truth {
    return truthTableFor(full);
}

pub fn truthTableFor(comptime spec: Spec) [spec.excerpt_count]Truth {
    var rng = c.SplitMix64.init(seed ^ 0x2000);
    var out: [spec.excerpt_count]Truth = undefined;
    for (&out, 0..) |*t, i| {
        t.* = .{
            .perf_start = @as(Sample, @intCast(i)) * spec.excerpt_len,
            .len = spec.excerpt_len,
            .source_id = @intCast(rng.next() % source_count),
            .source_sample = @intCast(rng.next() % @as(u64, @intCast(spec.source_len - spec.excerpt_len))),
            .gain = @floatCast(0.5 + 0.5 * rng.float()),
        };
    }
    return out;
}

fn videoFrameCount(len: Sample) usize {
    return @intCast(@divExact(len * fps, c.sample_rate));
}

fn frames(gpa: std.mem.Allocator, id: c.SourceId, pcm: []const i16) ![]u8 {
    const count = videoFrameCount(@intCast(pcm.len));
    const buf = try gpa.alloc(u8, count * frame_bytes);
    const spf: usize = @intCast(@divExact(c.sample_rate, fps));
    for (0..count) |i| {
        const frame = buf[i * frame_bytes ..][0..frame_bytes];
        // Brightness follows the frame's peak level; hue follows source.
        var peak: u16 = 0;
        for (pcm[i * spf ..][0..spf]) |x| peak = @max(peak, @abs(x));
        const lvl: u8 = @intCast(@min(255, peak / 128));
        const code: u16 = @intCast((@as(u32, id) << 12) | @as(u32, @intCast(i & 0xFFF)));
        for (0..frame_h) |y| for (0..frame_w) |x| {
            const px = frame[(y * frame_w + x) * 3 ..][0..3];
            if (y < 2) {
                const bit = (code >> @intCast(15 - x / 2)) & 1;
                px.* = if (bit == 1) .{ 255, 255, 255 } else .{ 0, 0, 0 };
            } else px.* = .{ lvl, @intCast((id * 25) % 256), 255 - lvl };
        };
    }
    return buf;
}

/// Write the corpus into `dir`. `full` is large: about 115 MB.
pub fn write(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, comptime spec: Spec) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try dir.createDirPath(io, "collection");
    try dir.createDirPath(io, "media");

    const pcm = try a.alloc(i16, @intCast(spec.source_len * source_count));
    var pack: std.ArrayList(u8) = .empty;
    var sources: [source_count]c.Source = undefined;
    for (0..source_count) |i| {
        const id: c.SourceId = @intCast(i);
        const samples = try sourceSamplesLen(a, id, spec.source_len);
        const start: Sample = @as(Sample, @intCast(i)) * spec.source_len;
        @memcpy(pcm[@intCast(start)..][0..samples.len], samples);
        const wav = try tiny.encodeWav(a, samples);
        const stem = try std.fmt.allocPrint(a, "src{d}.wav", .{i});
        try dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "media/{s}", .{stem}), .data = wav });
        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(wav, &h, .{});
        const rgb = try frames(a, id, samples);
        const refs = try a.alloc(c.collection.FrameRef, videoFrameCount(spec.source_len));
        for (refs, 0..) |*f, fi| f.* = .{ .pts = @divFloor(@as(i64, @intCast(fi)) * 1000 * 2 + fps, 2 * fps), .byte_offset = pack.items.len + fi * frame_bytes, .byte_len = frame_bytes };
        try pack.appendSlice(a, rgb);
        sources[i] = .{
            .source_id = id,
            .group = @intCast(i),
            .path = stem,
            .hash = try std.fmt.allocPrint(a, "sha256:{s}", .{&c.types.hexDigest(h)}),
            .pcm_start = start,
            .pcm_end = start + spec.source_len,
            .time_base = tiny.time_base,
            .audio_pts_origin = 0,
            .video_pts_origin = 0,
            .frames = refs,
            .proxy_codec = .rgb24,
            .proxy_width = frame_w,
            .proxy_height = frame_h,
        };
    }
    const manifest: c.Manifest = .{ .sources = &sources };
    try manifest.validate();
    var w: std.Io.Writer.Allocating = .init(a);
    try c.jsonl.writeDocument(&w.writer, manifest);
    try dir.writeFile(io, .{ .sub_path = "collection/manifest.json", .data = w.written() });
    try dir.writeFile(io, .{ .sub_path = "collection/audio.pcm", .data = std.mem.sliceAsBytes(pcm) });
    try dir.writeFile(io, .{ .sub_path = "collection/frames.pack", .data = pack.items });

    const truth = truthTableFor(spec);
    const perf = try a.alloc(i16, @intCast(spec.perfLen()));
    var noise = c.SplitMix64.init(seed ^ 0x3000);
    for (truth) |t| {
        const src = pcm[@intCast(t.source_id * spec.source_len + t.source_sample)..][0..@intCast(t.len)];
        for (perf[@intCast(t.perf_start)..][0..@intCast(t.len)], src) |*o, x| {
            const v = @as(f64, @floatFromInt(x)) / 32767.0 * t.gain + 0.001 * noise.signed();
            o.* = tiny.quantize(v);
        }
    }
    try dir.writeFile(io, .{ .sub_path = "performance.wav", .data = try tiny.encodeWav(a, perf) });
    var tw: std.Io.Writer.Allocating = .init(a);
    for (truth) |t| try c.jsonl.write(&tw.writer, t);
    try dir.writeFile(io, .{ .sub_path = "truth.jsonl", .data = tw.written() });
}

test "long fixture sources are deterministic and non-silent" {
    const gpa = std.testing.allocator;
    const a = try sourceSamples(gpa, 3);
    defer gpa.free(a);
    const b = try sourceSamples(gpa, 3);
    defer gpa.free(b);
    try std.testing.expectEqualSlices(i16, a, b);
    var loud: usize = 0;
    for (a) |x| {
        if (@abs(x) > 300) loud += 1;
    }
    try std.testing.expect(loud > a.len / 4);
    const t = truthTable();
    for (t) |x| try std.testing.expect(x.source_sample + x.len <= source_len);
    const ts = truthTableFor(short);
    for (ts) |x| try std.testing.expect(x.source_sample + x.len <= short.source_len);
    // The short corpus is a prefix of the full one.
    const p = try sourceSamplesLen(gpa, 3, short.source_len);
    defer gpa.free(p);
    try std.testing.expectEqualSlices(i16, a[0 .. p.len - 4800 * 8], p[0 .. p.len - 4800 * 8]);
}
