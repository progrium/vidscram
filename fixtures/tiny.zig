//! The "tiny" fixture: a seeded, locally generated corpus small enough to
//! regenerate in every test run (plan §2).
//!
//! Contents
//!   src0: kick ×3 (repeated hits) then a hat; 40 ms audio stream offset
//!   src1: hat, sustained pluck, kick; video starts 100 ms after audio
//!   collection: src0 ++ src1, one source boundary at sample 48000
//!   performance.wav: 4 hits at known, block-unaligned onsets + noise floor
//!   selections.jsonl: hand-authored render events for the performance
//!   fragments.jsonl / queries.jsonl: test-only vector table and queries
//!
//! Every sample is produced with +, -, *, / and floor only, from a pinned
//! PRNG, so the bytes are identical on every architecture and compiler
//! version. Golden SHA-256 values live in golden.zig.

const std = @import("std");
const c = @import("contracts");
const Sample = c.Sample;

pub const name = "tiny";
pub const seed: u64 = 0x5C4A_4B1E_0000_0001;

pub const source_len: Sample = 48_000;
pub const perf_len: Sample = 43_200; // 675 blocks

pub const frame_w = 160;
pub const frame_h = 90;
pub const frame_bytes = frame_w * frame_h * 3;
pub const fps = 30;
/// Matroska time base used for every PTS in this fixture.
pub const time_base: c.collection.TimeBase = .{ .num = 1, .den = 1000 };

pub const Sound = enum {
    kick,
    hat,
    pluck,

    pub fn len(s: Sound) Sample {
        return switch (s) {
            .kick => 4800,
            .hat => 2400,
            .pluck => 14400,
        };
    }

    /// Frame color while this sound is audible.
    pub fn rgb(s: Sound) [3]u8 {
        return switch (s) {
            .kick => .{ 220, 40, 40 },
            .hat => .{ 40, 200, 60 },
            .pluck => .{ 40, 80, 220 },
        };
    }
};

pub const silence_rgb: [3]u8 = .{ 32, 32, 32 };
/// Video before the first audio sample.
pub const preroll_rgb: [3]u8 = .{ 0, 0, 0 };

pub const Hit = struct {
    sound: Sound,
    /// First sample of the sound (the rising edge an attack plays from).
    at: Sample,
};

pub const SourceSpec = struct {
    id: c.SourceId,
    group: u6,
    stem: []const u8,
    hits: []const Hit,
    /// PTS of the first audio sample and first video frame, in time_base.
    audio_pts_origin: i64,
    video_pts_origin: i64,
};

pub const sources = [_]SourceSpec{
    .{
        .id = 0,
        .group = 0,
        .stem = "src0",
        .hits = &.{
            .{ .sound = .kick, .at = 4800 },
            .{ .sound = .kick, .at = 14400 },
            .{ .sound = .kick, .at = 24000 },
            .{ .sound = .hat, .at = 33600 },
        },
        .audio_pts_origin = 40,
        .video_pts_origin = 0,
    },
    .{
        .id = 1,
        .group = 1,
        .stem = "src1",
        .hits = &.{
            .{ .sound = .hat, .at = 2400 },
            .{ .sound = .pluck, .at = 9600 },
            .{ .sound = .kick, .at = 28800 },
        },
        .audio_pts_origin = 0,
        .video_pts_origin = 100,
    },
};

/// Collection sample where src1 begins.
pub const source_boundary: Sample = source_len;

pub const PerfHit = struct {
    /// Event ID of the attack decision (queries and selections share it).
    event_id: c.EventId,
    sound: Sound,
    onset: Sample,
    level: f64,
    /// Hand-authored choice: (source, source sample) of the matching hit.
    source_id: c.SourceId,
    source_sample: Sample,
};

pub const perf_hits = [_]PerfHit{
    .{ .event_id = 1, .sound = .kick, .onset = 7200, .level = 0.5, .source_id = 0, .source_sample = 4800 },
    .{ .event_id = 2, .sound = .hat, .onset = 12037, .level = 0.8, .source_id = 0, .source_sample = 33600 },
    .{ .event_id = 3, .sound = .pluck, .onset = 19000, .level = 1.0, .source_id = 1, .source_sample = 9600 },
    .{ .event_id = 6, .sound = .kick, .onset = 34001, .level = 0.7, .source_id = 1, .source_sample = 28800 },
};

pub const perf_noise_floor: f64 = 0.001;

pub fn videoFrameCount(s: SourceSpec) usize {
    // Cover the whole audio stream: last audio pts minus first video pts.
    const end_ms: i64 = s.audio_pts_origin + @divExact(source_len * 1000, c.sample_rate);
    const span = end_ms - s.video_pts_origin;
    return @intCast(@divFloor(span * fps + 999, 1000));
}

/// PTS of frame i, exactly as FFmpeg rescales 1/30 to 1/1000 (round half
/// away from zero; no exact halves occur at 30 fps).
pub fn framePts(s: SourceSpec, i: usize) i64 {
    const n: i64 = @intCast(i);
    return s.video_pts_origin + @divFloor(n * 1000 * 2 + fps, 2 * fps);
}

// ---------------------------------------------------------------------------
// Deterministic synthesis.

const pi = 3.14159265358979323846;

/// sin(2π·turns) with only exact IEEE operations.
pub fn sinTurns(turns: f64) f64 {
    var x = turns - @floor(turns); // [0,1)
    if (x >= 0.5) x -= 1.0; // [-0.5,0.5)
    var r = x * 2.0 * pi; // [-π, π)
    if (r > pi / 2.0) r = pi - r else if (r < -pi / 2.0) r = -pi - r;
    const r2 = r * r;
    // Taylor to r^15: error < 1e-9 on [-π/2, π/2].
    var term = r;
    var sum = r;
    var k: f64 = 1;
    while (k < 15) : (k += 2) {
        term = -term * r2 / ((k + 1) * (k + 2));
        sum += term;
    }
    return sum;
}

pub fn hyper(t: f64, tau: f64) f64 {
    const d = 1.0 + t / tau;
    return 1.0 / (d * d);
}

/// Render one sound into `out` (added), scaled by `level`.
fn synth(sound: Sound, out: []f64, level: f64, rng: *c.SplitMix64) void {
    const n: usize = @intCast(sound.len());
    const sr: f64 = @floatFromInt(c.sample_rate);
    var phase: f64 = 0.25; // kick starts at a cosine peak: a sharp edge
    var prev_noise: f64 = 0;
    for (0..@min(n, out.len)) |i| {
        const t = @as(f64, @floatFromInt(i)) / sr;
        const tail = 1.0 - @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)); // reaches 0 at the end
        const v: f64 = switch (sound) {
            .kick => blk: {
                const f = 50.0 + 100.0 * hyper(t, 0.01);
                phase += f / sr;
                break :blk 0.9 * hyper(t, 0.06) * tail * sinTurns(phase);
            },
            .hat => blk: {
                const w = rng.signed();
                const hp = 0.5 * (w - prev_noise);
                prev_noise = w;
                break :blk 0.6 * hyper(t, 0.008) * tail * hp;
            },
            .pluck => blk: {
                const ramp = @min(1.0, t / 0.005);
                const p = 440.0 * t;
                const tone = sinTurns(p) + 0.5 * sinTurns(2 * p) + 0.25 * sinTurns(3 * p);
                break :blk 0.5 / 1.75 * ramp * hyper(t, 0.15) * tail * tone;
            },
        };
        out[i] += level * v;
    }
}

pub fn quantize(x: f64) i16 {
    const clamped = @max(-1.0, @min(1.0, x));
    return @intFromFloat(@floor(clamped * 32767.0 + 0.5));
}

pub fn sourceSamples(gpa: std.mem.Allocator, s: SourceSpec) ![]i16 {
    const acc = try gpa.alloc(f64, @intCast(source_len));
    defer gpa.free(acc);
    @memset(acc, 0);
    var rng = c.SplitMix64.init(seed ^ (0x100 + @as(u64, s.id)));
    for (s.hits) |h| synth(h.sound, acc[@intCast(h.at)..], 1.0, &rng);
    const out = try gpa.alloc(i16, acc.len);
    for (acc, out) |x, *o| o.* = quantize(x);
    return out;
}

pub fn performanceSamples(gpa: std.mem.Allocator) ![]i16 {
    const acc = try gpa.alloc(f64, @intCast(perf_len));
    defer gpa.free(acc);
    var noise = c.SplitMix64.init(seed ^ 0x200);
    for (acc) |*x| x.* = perf_noise_floor * noise.signed();
    var rng = c.SplitMix64.init(seed ^ 0x201);
    for (perf_hits) |h| synth(h.sound, acc[@intCast(h.onset)..], h.level, &rng);
    const out = try gpa.alloc(i16, acc.len);
    for (acc, out) |x, *o| o.* = quantize(x);
    return out;
}

/// Sound audible at a source sample, if any.
pub fn soundAt(s: SourceSpec, sample: Sample) ?Sound {
    for (s.hits) |h| if (sample >= h.at and sample < h.at + h.sound.len()) return h.sound;
    return null;
}

/// Raw rgb24 frames. Rows 0–9 carry a 16-bit barcode, MSB first in 10 px
/// cells: (source_id << 12) | frame_index. White = 1, black = 0. The rest
/// of the frame is the color of the sound audible at the frame's PTS.
pub fn sourceFrames(gpa: std.mem.Allocator, s: SourceSpec) ![]u8 {
    const count = videoFrameCount(s);
    const buf = try gpa.alloc(u8, count * frame_bytes);
    for (0..count) |i| {
        const frame = buf[i * frame_bytes ..][0..frame_bytes];
        const pts = framePts(s, i);
        const rel_ms = pts - s.audio_pts_origin;
        const color: [3]u8 = if (rel_ms < 0) preroll_rgb else blk: {
            const sample = @divFloor(rel_ms * c.sample_rate, 1000);
            break :blk if (soundAt(s, sample)) |snd| snd.rgb() else silence_rgb;
        };
        const code: u16 = @intCast((@as(u32, s.id) << 12) | @as(u32, @intCast(i)));
        for (0..frame_h) |y| for (0..frame_w) |x| {
            const px = frame[(y * frame_w + x) * 3 ..][0..3];
            if (y < 10) {
                const bit = (code >> @intCast(15 - x / 10)) & 1;
                px.* = if (bit == 1) .{ 255, 255, 255 } else .{ 0, 0, 0 };
            } else px.* = color;
        };
    }
    return buf;
}

pub fn encodeWav(gpa: std.mem.Allocator, samples: []const i16) ![]u8 {
    const data_len: u32 = @intCast(samples.len * 2);
    const out = try gpa.alloc(u8, 44 + data_len);
    var w: std.Io.Writer = .fixed(out);
    try w.writeAll("RIFF");
    try w.writeInt(u32, 36 + data_len, .little);
    try w.writeAll("WAVEfmt ");
    try w.writeInt(u32, 16, .little);
    try w.writeInt(u16, 1, .little); // PCM
    try w.writeInt(u16, 1, .little); // mono
    try w.writeInt(u32, c.sample_rate, .little);
    try w.writeInt(u32, c.sample_rate * 2, .little);
    try w.writeInt(u16, 2, .little);
    try w.writeInt(u16, 16, .little);
    try w.writeAll("data");
    try w.writeInt(u32, data_len, .little);
    for (samples) |s| try w.writeInt(i16, s, .little);
    return out;
}

// ---------------------------------------------------------------------------
// Test-only vector table. Class prototypes are hand-set so nearest
// neighbors are unambiguous; seeded jitter makes each fragment distinct.

fn attackPrototype(s: Sound) [12]f32 {
    return switch (s) {
        // 8 band profile (sums to 1), 3 rise values, brightness
        .kick => .{ 0.45, 0.30, 0.12, 0.06, 0.04, 0.02, 0.01, 0.00, 1.00, 0.85, 0.70, 0.10 },
        .hat => .{ 0.00, 0.01, 0.02, 0.05, 0.10, 0.20, 0.30, 0.32, 1.00, 0.60, 0.40, 0.85 },
        .pluck => .{ 0.05, 0.15, 0.35, 0.25, 0.12, 0.05, 0.02, 0.01, 0.20, 0.60, 1.00, 0.40 },
    };
}

fn bodyPrototype(s: Sound) [32]f32 {
    var v: [32]f32 = @splat(0);
    const center: usize = switch (s) {
        .kick => 3,
        .hat => 20,
        .pluck => 10,
    };
    for (0..24) |i| {
        const d: f32 = @floatFromInt(@as(i32, @intCast(i)) - @as(i32, @intCast(center)));
        v[i] = 1.0 / (1.0 + d * d / 8.0);
    }
    v[30] = if (s == .pluck) 0.9 else 0.1; // periodicity
    v[31] = if (s == .pluck) 0.5 else 0.0; // standardized log2 pitch
    return v;
}

fn jitter(comptime n: usize, base: [n]f32, rng: *c.SplitMix64, amount: f64) [n]f32 {
    var out = base;
    for (&out) |*x| x.* += @floatCast(amount * rng.signed());
    return out;
}

pub fn sourceHash(wav: []const u8) [32]u8 {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(wav, &h, .{});
    return h;
}

/// Attack fragments at every hit; body fragments every hop through every
/// sound, indexed by the end of their observation window.
pub fn fragments(gpa: std.mem.Allocator, source_hashes: []const [32]u8) ![]c.Fragment {
    var list: std.ArrayList(c.Fragment) = .empty;
    errdefer list.deinit(gpa);
    var rng = c.SplitMix64.init(seed ^ 0x300);
    for (sources, source_hashes) |s, h| {
        for (s.hits) |hit| {
            try list.append(gpa, .{
                .fragment_id = .derive(h, hit.at, c.collection.feature_version, .attack),
                .source_id = s.id,
                .kind = .attack,
                .source_sample = hit.at,
                .vector = .init(&jitter(12, attackPrototype(hit.sound), &rng, 0.02)),
            });
        }
        for (s.hits) |hit| {
            var end = hit.at + c.types.body_hop;
            // Leave one hop plus a 2 ms crossfade of playable audio.
            while (end + c.types.body_hop + 96 <= hit.at + hit.sound.len()) : (end += c.types.body_hop) {
                try list.append(gpa, .{
                    .fragment_id = .derive(h, end, c.collection.feature_version, .body),
                    .source_id = s.id,
                    .kind = .body,
                    .source_sample = end,
                    .vector = .init(&jitter(32, bodyPrototype(hit.sound), &rng, 0.05)),
                });
            }
        }
    }
    return list.toOwnedSlice(gpa);
}

/// One attack query per performance hit, observing exactly the 168-sample
/// prefix, with its deadline at the scheduled output sample.
pub fn queries() [perf_hits.len]c.Query {
    var rng = c.SplitMix64.init(seed ^ 0x400);
    var out: [perf_hits.len]c.Query = undefined;
    for (perf_hits, &out) |h, *q| {
        q.* = .{
            .event_id = h.event_id,
            .observation_end = h.onset + c.types.attack_prefix,
            .onset_sample = h.onset,
            .deadline = h.onset + c.schedule_offset,
            .active_groups = .all,
            .kind = .attack,
            .vector = .init(&jitter(12, attackPrototype(h.sound), &rng, 0.03)),
        };
    }
    return out;
}

fn l1(a: []const f32, b: []const f32) f32 {
    var s: f32 = 0;
    for (a, b) |x, y| s += @abs(x - y);
    return s;
}

/// Exact nearest attack fragment by L1, ties by fragment ID.
pub fn nearestAttack(frags: []const c.Fragment, q: c.Query) c.Fragment {
    var best: ?c.Fragment = null;
    var best_d: f32 = 0;
    for (frags) |f| {
        if (f.kind != .attack) continue;
        const d = l1(f.vector.slice(), q.vector.slice());
        if (best == null or c.candidate.rank(d, f.fragment_id, best_d, best.?.fragment_id)) {
            best = f;
            best_d = d;
        }
    }
    return best.?;
}

/// Hand-authored selections for the performance (plan §2), in output
/// order: an attack per hit, a body continuation, an expired body result
/// that is dropped, and a crossfade that fades out at the end of a source.
pub fn selections() [perf_hits.len + 4]c.RenderEvent {
    var out: [perf_hits.len + 4]c.RenderEvent = undefined;
    var n: usize = 0;
    for (perf_hits) |h| {
        const obs = h.onset + c.types.attack_prefix;
        const attack: c.RenderEvent = .{
            .event_id = h.event_id,
            .observation_end = obs,
            .ready_sample = obs,
            .due_sample = h.onset + c.schedule_offset,
            .actual_sample = h.onset + c.schedule_offset,
            .source_id = h.source_id,
            .transition = .attack,
            .fallback = .none,
            .source_cursor = h.source_sample,
            .gain = @floatCast(h.level),
        };
        out[n] = attack;
        n += 1;
        if (h.sound == .pluck) {
            // 20 ms in, the body decision keeps the current source.
            const body_obs = h.onset + 960;
            out[n] = .{
                .event_id = 4,
                .observation_end = body_obs,
                .ready_sample = body_obs + 40,
                .due_sample = body_obs + c.schedule_offset,
                .actual_sample = body_obs + c.schedule_offset,
                .source_id = h.source_id,
                .transition = .@"continue",
                .fallback = .none,
                .source_cursor = h.source_sample + 960,
                .gain = 1.0,
            };
            // The next body result arrives after its deadline: it is
            // dropped and the current source keeps playing.
            const late_obs = body_obs + c.types.body_hop;
            out[n + 1] = .{
                .event_id = 5,
                .observation_end = late_obs,
                .ready_sample = late_obs + c.schedule_offset + 64,
                .due_sample = late_obs + c.schedule_offset,
                .actual_sample = -1,
                .source_id = 0,
                .transition = .dropped,
                .fallback = .body_deadline,
                .source_cursor = 40_000,
                .gain = 1.0,
            };
            n += 2;
        }
    }
    // After the last kick, the body decision crossfades into src0 near its
    // end; playback then fades out at the source boundary instead of
    // reading into src1.
    const k = perf_hits[3];
    const k_obs = k.onset + 960;
    const jump_due = k_obs + c.schedule_offset;
    out[n] = .{
        .event_id = 7,
        .observation_end = k_obs,
        .ready_sample = k_obs + 40,
        .due_sample = jump_due,
        .actual_sample = jump_due,
        .source_id = 0,
        .transition = .crossfade,
        .fallback = .none,
        .source_cursor = source_len - 1200,
        .gain = 0.7,
    };
    // 2 ms fade that ends exactly on the last sample of src0.
    out[n + 1] = .{
        .event_id = 7,
        .observation_end = k_obs,
        .ready_sample = k_obs + 40,
        .due_sample = jump_due + 1200 - 96,
        .actual_sample = jump_due + 1200 - 96,
        .source_id = 0,
        .transition = .fade_out,
        .fallback = .source_boundary,
        .source_cursor = source_len - 96,
        .gain = 0.7,
    };
    std.debug.assert(n + 2 == out.len);
    return out;
}

// ---------------------------------------------------------------------------
// expected.json

pub const ExpectedHit = struct {
    sound: Sound,
    source_id: c.SourceId,
    source_sample: Sample,
    collection_sample: Sample,
    len: Sample,
};

pub const ExpectedPerfHit = struct {
    event_id: c.EventId,
    sound: Sound,
    onset_sample: Sample,
    block_offset: Sample,
    due_sample: Sample,
    level: f64,
    nearest_attack: c.FragmentId,
    nearest_source_id: c.SourceId,
    nearest_source_sample: Sample,
};

pub const ExpectedSource = struct {
    source_id: c.SourceId,
    wav: []const u8,
    wav_hash: []const u8,
    rgb: []const u8,
    rgb_hash: []const u8,
    mkv: []const u8,
    pcm_start: Sample,
    pcm_end: Sample,
    time_base: c.collection.TimeBase,
    audio_pts_origin: i64,
    video_pts_origin: i64,
    /// audio_pts_origin - video_pts_origin, in samples.
    stream_offset_samples: Sample,
    frame_count: usize,
    frame_w: u32 = frame_w,
    frame_h: u32 = frame_h,
    fps: u32 = fps,
};

pub const Expected = struct {
    fixture: []const u8 = name,
    seed: u64 = seed,
    sample_rate: u32 = c.sample_rate,
    schedule_offset: Sample = c.schedule_offset,
    attack_prefix: Sample = c.types.attack_prefix,
    source_boundary: Sample = source_boundary,
    performance: []const u8 = "performance.wav",
    performance_hash: []const u8,
    performance_len: Sample = perf_len,
    sources: []const ExpectedSource,
    hits: []const ExpectedHit,
    performance_hits: []const ExpectedPerfHit,
    ffmpeg_args: []const []const u8,
};

pub const ffmpeg = @import("ffmpeg.zig");
pub const ffmpeg_args = ffmpeg.args;

// ---------------------------------------------------------------------------
// Whole fixture in memory.

pub const File = struct {
    path: []const u8,
    bytes: []const u8,
};

pub const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    files: []const File,

    pub fn deinit(self: *Fixture) void {
        self.arena.deinit();
    }

    pub fn get(self: Fixture, path: []const u8) ?[]const u8 {
        for (self.files) |f| if (std.mem.eql(u8, f.path, path)) return f.bytes;
        return null;
    }

    /// The reference collection, loaded and validated, frames included.
    pub fn collection(self: *Fixture) !c.engine.Loaded {
        const a = self.arena.allocator();
        var loaded = try c.engine.Loaded.parse(a, self.get("collection/manifest.json").?, self.get("collection/audio.pcm").?, self.get("collection/fragments.jsonl").?);
        loaded.frames = self.get("collection/frames.pack").?;
        try loaded.validate();
        try loaded.validateFrames();
        return loaded;
    }

    /// performance.wav as floats in [-1, 1].
    pub fn performance(self: *Fixture) ![]f32 {
        const wav = self.get("performance.wav").?[44..];
        const out = try self.arena.allocator().alloc(f32, wav.len / 2);
        for (out, 0..) |*x, i| x.* = @as(f32, @floatFromInt(std.mem.readInt(i16, wav[i * 2 ..][0..2], .little))) / 32768.0;
        return out;
    }
};

fn hashString(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &h, .{});
    return std.fmt.allocPrint(a, "sha256:{s}", .{&c.types.hexDigest(h)});
}

pub fn generate(gpa: std.mem.Allocator) !Fixture {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const a = arena_state.allocator();
    var files: std.ArrayList(File) = .empty;

    // Sources.
    var hashes: [sources.len][32]u8 = undefined;
    var exp_sources: [sources.len]ExpectedSource = undefined;
    var man_sources: [sources.len]c.Source = undefined;
    var pcm: std.ArrayList(u8) = .empty;
    var pack: std.ArrayList(u8) = .empty;
    var exp_hits: std.ArrayList(ExpectedHit) = .empty;
    for (sources, 0..) |s, i| {
        const samples = try sourceSamples(a, s);
        const wav = try encodeWav(a, samples);
        const rgb = try sourceFrames(a, s);
        hashes[i] = sourceHash(wav);
        const wav_name = try std.fmt.allocPrint(a, "{s}.wav", .{s.stem});
        const rgb_name = try std.fmt.allocPrint(a, "{s}.rgb", .{s.stem});
        try files.append(a, .{ .path = wav_name, .bytes = wav });
        try files.append(a, .{ .path = rgb_name, .bytes = rgb });

        const pcm_start: Sample = @as(Sample, @intCast(i)) * source_len;
        for (samples) |x| {
            var b: [2]u8 = undefined;
            std.mem.writeInt(i16, &b, x, .little);
            try pcm.appendSlice(a, &b);
        }

        const frames = try a.alloc(c.collection.FrameRef, videoFrameCount(s));
        for (frames, 0..) |*f, fi| f.* = .{ .pts = framePts(s, fi), .byte_offset = pack.items.len + fi * frame_bytes, .byte_len = frame_bytes };
        try pack.appendSlice(a, rgb);

        man_sources[i] = .{
            .source_id = s.id,
            .group = s.group,
            .path = wav_name,
            .hash = try std.fmt.allocPrint(a, "sha256:{s}", .{&c.types.hexDigest(hashes[i])}),
            .pcm_start = pcm_start,
            .pcm_end = pcm_start + source_len,
            .time_base = time_base,
            .audio_pts_origin = s.audio_pts_origin,
            .video_pts_origin = s.video_pts_origin,
            .frames = frames,
            .proxy_codec = .rgb24,
            .proxy_width = frame_w,
            .proxy_height = frame_h,
        };
        exp_sources[i] = .{
            .source_id = s.id,
            .wav = wav_name,
            .wav_hash = man_sources[i].hash,
            .rgb = rgb_name,
            .rgb_hash = try hashString(a, rgb),
            .mkv = try std.fmt.allocPrint(a, "{s}.mkv", .{s.stem}),
            .pcm_start = pcm_start,
            .pcm_end = pcm_start + source_len,
            .time_base = time_base,
            .audio_pts_origin = s.audio_pts_origin,
            .video_pts_origin = s.video_pts_origin,
            .stream_offset_samples = @divExact((s.audio_pts_origin - s.video_pts_origin) * c.sample_rate, 1000),
            .frame_count = frames.len,
        };
        for (s.hits) |h| try exp_hits.append(a, .{
            .sound = h.sound,
            .source_id = s.id,
            .source_sample = h.at,
            .collection_sample = pcm_start + h.at,
            .len = h.sound.len(),
        });
    }

    // Reference collection (what `hackz index` should produce, modulo
    // proxy resolution: frames here are 160x90, not 640x360).
    const manifest: c.Manifest = .{ .sources = &man_sources };
    try manifest.validate();
    try files.append(a, .{ .path = "collection/manifest.json", .bytes = try docBytes(a, manifest) });
    try files.append(a, .{ .path = "collection/audio.pcm", .bytes = pcm.items });
    try files.append(a, .{ .path = "collection/frames.pack", .bytes = pack.items });
    const frags = try fragments(a, &hashes);
    try files.append(a, .{ .path = "collection/fragments.jsonl", .bytes = try linesBytes(a, frags) });

    // Performance.
    const perf = try encodeWav(a, try performanceSamples(a));
    try files.append(a, .{ .path = "performance.wav", .bytes = perf });
    const qs = queries();
    try files.append(a, .{ .path = "queries.jsonl", .bytes = try linesBytes(a, &qs) });
    const sel = selections();
    try files.append(a, .{ .path = "selections.jsonl", .bytes = try linesBytes(a, &sel) });

    var exp_perf: [perf_hits.len]ExpectedPerfHit = undefined;
    for (perf_hits, qs, &exp_perf) |h, q, *e| {
        const n = nearestAttack(frags, q);
        e.* = .{
            .event_id = h.event_id,
            .sound = h.sound,
            .onset_sample = h.onset,
            .block_offset = @mod(h.onset, c.block_frames),
            .due_sample = h.onset + c.schedule_offset,
            .level = h.level,
            .nearest_attack = n.fragment_id,
            .nearest_source_id = n.source_id,
            .nearest_source_sample = n.source_sample,
        };
    }
    const expected: Expected = .{
        .performance_hash = try hashString(a, perf),
        .sources = &exp_sources,
        .hits = exp_hits.items,
        .performance_hits = &exp_perf,
        .ffmpeg_args = &ffmpeg_args,
    };
    try files.append(a, .{ .path = "expected.json", .bytes = try docBytes(a, expected) });

    return .{ .arena = arena_state, .files = files.items };
}

fn docBytes(a: std.mem.Allocator, value: anytype) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    try c.jsonl.writeDocument(&w.writer, value);
    return w.written();
}

fn linesBytes(a: std.mem.Allocator, items: anytype) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    for (items) |it| try c.jsonl.write(&w.writer, it);
    return w.written();
}

// ---------------------------------------------------------------------------

test "ffmpeg offsets agree with the pts origins" {
    for (ffmpeg.containers, sources) |m, s| {
        try std.testing.expectEqualStrings(m.stem, s.stem);
        const v = try std.fmt.parseFloat(f64, m.video_offset_s);
        const au = try std.fmt.parseFloat(f64, m.audio_offset_s);
        try std.testing.expectEqual(s.video_pts_origin, @as(i64, @intFromFloat(@round(v * 1000))));
        try std.testing.expectEqual(s.audio_pts_origin, @as(i64, @intFromFloat(@round(au * 1000))));
    }
}

test "sine approximation" {
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), sinTurns(0.25), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -1.0), sinTurns(0.75), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), sinTurns(0.5), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.7071067811865476), sinTurns(0.125), 1e-9);
}

test "fixture layout invariants" {
    var fx = try generate(std.testing.allocator);
    defer fx.deinit();
    const a = fx.arena.allocator();
    // Expected positions: noise floor before each onset, clear energy
    // within the 3.5 ms attack prefix after it.
    const perf_wav = fx.get("performance.wav").?;
    const perf = std.mem.bytesAsSlice(i16, perf_wav[44..]);
    for (perf_hits) |h| {
        const at: usize = @intCast(h.onset);
        try std.testing.expect(@abs(perf[at - 1]) <= 33); // noise floor only
        var peak: u16 = 0;
        for (perf[at..][0..@intCast(c.types.attack_prefix)]) |x| peak = @max(peak, @abs(x));
        try std.testing.expect(peak > 1000);
    }
    // Source boundary and silence.
    const src0 = std.mem.bytesAsSlice(i16, fx.get("src0.wav").?[44..]);
    try std.testing.expectEqual(@as(i16, 0), src0[4799]);
    try std.testing.expect(@abs(src0[4800]) > 20000);
    try std.testing.expectEqual(@as(i16, 0), src0[47999]);
    // Repeated hits are identical copies.
    const src0_bytes = fx.get("src0.wav").?[44..];
    try std.testing.expectEqualSlices(u8, src0_bytes[4800 * 2 .. 9600 * 2], src0_bytes[14400 * 2 .. 19200 * 2]);
    // Every query's nearest attack is the hand-authored sound class.
    const exp = try std.json.parseFromSliceLeaky(Expected, a, fx.get("expected.json").?, .{});
    for (exp.performance_hits) |ph| {
        const s = sources[ph.nearest_source_id];
        try std.testing.expectEqual(ph.sound, soundAt(s, ph.nearest_source_sample).?);
    }
    // Hand-authored selections: attacks are due exactly schedule_offset
    // after the onset and choose the right sound class.
    const sel = selections();
    var attacks: usize = 0;
    for (sel, 0..) |e, i| {
        if (i > 0) try std.testing.expect(sel[i - 1].due_sample <= e.due_sample);
        if (e.transition != .attack) continue;
        const h = perf_hits[attacks];
        attacks += 1;
        try std.testing.expectEqual(h.event_id, e.event_id);
        try std.testing.expectEqual(h.onset + c.schedule_offset, e.due_sample);
        try std.testing.expectEqual(h.sound, soundAt(sources[e.source_id], e.source_cursor).?);
    }
    try std.testing.expectEqual(perf_hits.len, attacks);
    // The reference collection loads and validates.
    const loaded = try fx.collection();
    try std.testing.expectEqual(@as(usize, 2 * source_len), loaded.pcm.len);
    try std.testing.expectEqual(@as(usize, perf_len), (try fx.performance()).len);
    // The reference manifest round-trips and maps PTS with the offset.
    const m = try std.json.parseFromSliceLeaky(c.Manifest, a, fx.get("collection/manifest.json").?, .{});
    try m.validate();
    try std.testing.expectEqual(@as(i64, 40), m.sources[0].ptsOfSample(0));
    try std.testing.expectEqual(@as(?usize, 1), m.sources[0].frameAt(0));
}
