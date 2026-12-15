//! Objective checks for Mode.beats, run through the real `Player` in
//! 64-frame blocks:
//!
//!   self        excerpts of the source, started anywhere, must come back
//!               as the same sixteenths
//!   imitation   the same excerpts quieter, noisier, duller, thinner or a
//!               semitone up should mostly still come back
//!   consistency generated mouth-like sounds, each repeated with natural
//!               variation, must each keep getting the same unit, and a
//!               hum must land on more tonal units than a noise burst and
//!               must not walk forward through the source
//!
//! `hackz beats-eval <collection>` prints these for a real collection;
//! the tests below hold them on a generated one.

const std = @import("std");
const contracts = @import("contracts");
const beats = @import("beats.zig");
const Sample = contracts.Sample;
const block = contracts.block_frames;

pub const debug = false;

pub const Rate = struct {
    hits: usize = 0,
    total: usize = 0,

    pub fn pct(r: Rate) f64 {
        return if (r.total == 0) 0 else 100.0 * @as(f64, @floatFromInt(r.hits)) / @as(f64, @floatFromInt(r.total));
    }
};

pub const Variant = enum { self, quiet, noisy, dull, thin, semitone_up };
pub const variant_names = [_][]const u8{
    "source excerpt, unchanged",
    "18 dB quieter",
    "white noise 20 dB under it",
    "dull (low-pass at 2.5 kHz)",
    "thin (high-pass at 400 Hz)",
    "one semitone up (6% faster)",
};

pub const Kind = enum { kick, snare, hat, hum, psh, vowel };
pub const kind_names = [_][]const u8{ "kick (boom)", "snare (ka)", "hat (ts)", "hum", "psh", "vowel (ee)" };
pub const kinds = std.enums.values(Kind).len;

pub const Retrieval = struct {
    /// The slice got the unit it was cut from, or one that sounds the
    /// same: the representative it was merged onto, or any unit within
    /// the merge radius of it (a loop repeats its bars).
    same_sound: Rate = .{},
    /// The very same place in the source (within a quarter of a slice).
    same_unit: Rate = .{},
};

pub const Consistency = struct {
    /// Per kind: repeats that got the kind's most common unit.
    modal: [kinds]Rate = @splat(.{}),
    modal_unit: [kinds]u32 = @splat(0),
    /// Different kinds that ended up on different units.
    distinct: usize = 0,
    /// Mean tonalness (source standard deviations from the source's mean)
    /// of the units a hum got and of the units a hat got.
    hum_tonalness: f32 = 0,
    hat_tonalness: f32 = 0,
    /// Consecutive slices of one sustained sound that were answered by
    /// consecutive source units ("playing the source forward").
    forward: Rate = .{},

    pub fn overall(c: Consistency) Rate {
        var r: Rate = .{};
        for (c.modal) |m| {
            r.hits += m.hits;
            r.total += m.total;
        }
        return r;
    }
};

pub const Result = struct {
    retrieval: [variant_names.len]Retrieval = @splat(.{}),
    consistency: Consistency = .{},
};

/// Run `input` through a fresh player; returns its decisions.
pub fn perform(gpa: std.mem.Allocator, index: *const beats.Index, sources: []const contracts.Source, input: []const f32, output: ?[]f32) ![]beats.Decision {
    const log = try gpa.alloc(beats.Decision, input.len / beats.min_slice * 4 + 16);
    errdefer gpa.free(log);
    const player = try gpa.create(beats.Player);
    defer gpa.destroy(player);
    player.* = .init(index, sources, .{});
    player.log = log;
    var rec = try contracts.causality.Recorder.init(gpa, 64);
    defer rec.deinit(gpa);
    var out: [block]f32 = undefined;
    var i: usize = 0;
    while (i + block <= input.len) : (i += block) {
        rec.len = 0;
        rec.delivered_end = @intCast(i + block);
        player.process(@intCast(i), input[i..][0..block], &out, &rec);
        if (output) |o| @memcpy(o[i..][0..block], &out);
    }
    return gpa.realloc(log, @min(log.len, player.log_len));
}

const Excerpt = struct { in_start: usize, in_len: usize, pcm_start: usize, ratio: f64 };

fn unitAt(index: *const beats.Index, pcm_pos: f64, len: f64) ?u32 {
    // The unit that overlaps [pcm_pos, pcm_pos + len) most.
    var best: ?u32 = null;
    var best_overlap: f64 = 0;
    for (index.units, 0..) |u, i| {
        const a: f64 = @floatFromInt(u.pcm_index);
        const b = a + @as(f64, @floatFromInt(u.len));
        const overlap = @min(b, pcm_pos + len) - @max(a, pcm_pos);
        if (overlap > best_overlap) {
            best_overlap = overlap;
            best = @intCast(i);
        }
    }
    return best;
}

pub fn retrieval(gpa: std.mem.Allocator, loaded: *const contracts.engine.Loaded, index: *const beats.Index, variant: Variant, excerpts: usize, seed: u64) !Retrieval {
    var prng: std.Random.DefaultPrng = .init(seed);
    const rnd = prng.random();
    const L = index.slice_len;
    const ratio: f64 = if (variant == .semitone_up) 1.0594630943592953 else 1.0;
    const src_len = L * 8;
    const in_len: usize = @intFromFloat(@as(f64, @floatFromInt(src_len)) / ratio);
    const gap = 24_000;
    const total = (excerpts * (in_len + gap) + gap + block) / block * block;
    const input = try gpa.alloc(f32, total);
    defer gpa.free(input);
    @memset(input, 0);
    const table = try gpa.alloc(Excerpt, excerpts);
    defer gpa.free(table);

    for (table, 0..) |*e, n| {
        // A stretch that is not silent, anywhere in the collection.
        var at: usize = 0;
        for (0..64) |_| {
            at = rnd.uintLessThan(usize, loaded.pcm.len - src_len - 2);
            var peak: u32 = 0;
            for (loaded.pcm[at..][0..src_len]) |s| peak = @max(peak, @abs(@as(i32, s)));
            if (peak > 3000) break;
        }
        e.* = .{ .in_start = gap + n * (in_len + gap), .in_len = in_len, .pcm_start = at, .ratio = ratio };
        const dst = input[e.in_start..][0..in_len];
        for (dst, 0..) |*d, i| {
            const pos = @as(f64, @floatFromInt(i)) * ratio;
            const k: usize = @intFromFloat(pos);
            const frac: f32 = @floatCast(pos - @as(f64, @floatFromInt(k)));
            const a: f32 = @floatFromInt(loaded.pcm[at + k]);
            const b: f32 = @floatFromInt(loaded.pcm[at + k + 1]);
            d.* = (a + (b - a) * frac) / 32768.0;
        }
        // 5 ms edges, as a cut from a recording would have.
        for (0..240) |i| {
            const g = @as(f32, @floatFromInt(i)) / 240.0;
            dst[i] *= g;
            dst[in_len - 1 - i] *= g;
        }
        switch (variant) {
            .self, .semitone_up => {},
            .quiet => for (dst) |*d| {
                d.* *= 0.126;
            },
            .noisy => {
                var sq: f64 = 0;
                for (dst) |d| sq += d * d;
                const rms: f32 = @floatCast(@sqrt(sq / @as(f64, @floatFromInt(in_len))));
                for (dst) |*d| d.* += 0.1 * rms * rnd.floatNorm(f32);
            },
            .dull => {
                const a = 1.0 - @exp(-2.0 * std.math.pi * 2500.0 / 48_000.0);
                var y: f32 = 0;
                for (dst) |*d| {
                    y += a * (d.* - y);
                    d.* = y;
                }
            },
            .thin => {
                const a = 1.0 - @exp(-2.0 * std.math.pi * 400.0 / 48_000.0);
                var y: f32 = 0;
                for (dst) |*d| {
                    y += a * (d.* - y);
                    d.* -= y;
                }
            },
        }
    }

    const log = try perform(gpa, index, loaded.manifest.sources, input, null);
    defer gpa.free(log);
    var r: Retrieval = .{};
    for (log) |d| {
        const s: usize = @intCast(d.in_start);
        const e = for (table) |e| {
            if (s + d.in_len / 2 >= e.in_start and s + d.in_len / 2 < e.in_start + e.in_len) break e;
        } else continue;
        // Whole slices that lie inside the excerpt.
        if (s < e.in_start or s + d.in_len > e.in_start + e.in_len or d.in_len < L) continue;
        const pos = @as(f64, @floatFromInt(e.pcm_start)) + @as(f64, @floatFromInt(s - e.in_start)) * e.ratio;
        const truth = unitAt(index, pos, @as(f64, @floatFromInt(d.in_len)) * e.ratio) orelse continue;
        r.same_sound.total += 1;
        r.same_unit.total += 1;
        const alike = beats.maskedDist(index.vec(truth), index.vec(d.unit), beats.nseg, std.math.inf(f32)) <= beats.Index.merge_radius * beats.dims;
        // The same place in the source, to within a quarter of a slice.
        const off = @abs(@as(f64, @floatFromInt(index.units[d.unit].pcm_index)) - pos);
        const same_place = off <= @as(f64, @floatFromInt(L)) / 4.0;
        if (same_place or index.units[truth].canon == d.unit or alike) r.same_sound.hits += 1;
        if (same_place) r.same_unit.hits += 1;
        if (debug and variant == .self) std.debug.print("slice {d} len {d} truth {d} (canon {d}) got {d} dist {d:.2} truth-got {d:.2} phase {d}\n", .{ s - e.in_start, d.in_len, truth, index.units[truth].canon, d.unit, d.distance, beats.maskedDist(index.vec(truth), index.vec(d.unit), 5, 1e9), @as(i64, @intFromFloat(pos)) - @as(i64, @intCast(index.units[truth].pcm_index)) });
    }
    return r;
}

/// One generated mouth-like sound. `v` holds this repeat's variation.
pub fn synth(out: []f32, kind: Kind, rnd: std.Random) void {
    const level = 0.25 + 0.25 * rnd.float(f32);
    const pitch = 0.96 + 0.08 * rnd.float(f32);
    const decay = 0.85 + 0.30 * rnd.float(f32);
    var phase: f32 = 0;
    var lp: f32 = 0;
    var prev: f32 = 0;
    for (out, 0..) |*o, i| {
        const t = @as(f32, @floatFromInt(i)) / 48_000.0;
        const noise = rnd.floatNorm(f32) * 0.5;
        var x: f32 = 0;
        switch (kind) {
            .kick => {
                const f = pitch * (50.0 + 90.0 * @exp(-t / 0.02));
                phase += 2.0 * std.math.pi * f / 48_000.0;
                x = @sin(phase) * @exp(-t / (0.08 * decay)) + 0.3 * noise * @exp(-t / 0.004);
            },
            .snare => {
                phase += 2.0 * std.math.pi * 190.0 * pitch / 48_000.0;
                lp += 0.5 * (noise - lp);
                x = (0.8 * lp + 0.3 * @sin(phase)) * @exp(-t / (0.07 * decay));
            },
            .hat => {
                x = (noise - prev) * @exp(-t / (0.03 * decay));
                prev = noise;
            },
            .hum => {
                phase += 2.0 * std.math.pi * 140.0 * pitch / 48_000.0;
                const env = @min(1.0, t / 0.03) * @min(1.0, (0.30 - t) / 0.04);
                x = (@sin(phase) + 0.5 * @sin(2 * phase) + 0.3 * @sin(3 * phase) + 0.2 * @sin(4 * phase)) * 0.5 * @max(0, env) + 0.01 * noise;
            },
            .psh => {
                lp += 0.25 * (noise - lp);
                x = lp * @min(1.0, t / 0.02) * @exp(-t / (0.15 * decay));
            },
            .vowel => {
                phase += 2.0 * std.math.pi * 220.0 * pitch / 48_000.0;
                const env = @min(1.0, t / 0.02) * @min(1.0, (0.28 - t) / 0.04);
                var s: f32 = 0;
                for (1..16) |h| {
                    const hf = 220.0 * pitch * @as(f32, @floatFromInt(h));
                    // Formants near 300 Hz and 2.3 kHz.
                    const g = @exp(-(hf - 300.0) * (hf - 300.0) / (2 * 150.0 * 150.0)) + 0.5 * @exp(-(hf - 2300.0) * (hf - 2300.0) / (2 * 300.0 * 300.0));
                    s += g * @sin(phase * @as(f32, @floatFromInt(h)));
                }
                x = s * 0.6 * @max(0, env);
            },
        }
        o.* = level * x;
    }
}

pub fn consistency(gpa: std.mem.Allocator, loaded: *const contracts.engine.Loaded, index: *const beats.Index, repeats: usize, seed: u64) !Consistency {
    var prng: std.Random.DefaultPrng = .init(seed);
    const rnd = prng.random();
    const n = kinds * repeats;
    const spacing = 28_800;
    const sound_len = 14_400;
    const total = (n * spacing + 48_000) / block * block;
    const input = try gpa.alloc(f32, total);
    defer gpa.free(input);
    // Room tone at about -66 dBFS.
    for (input) |*x| x.* = 0.0005 * rnd.floatNorm(f32);
    const order = try gpa.alloc(Kind, n);
    defer gpa.free(order);
    for (order, 0..) |*k, i| k.* = @fromBackingInt(@intCast(i % kinds));
    rnd.shuffle(Kind, order);
    const starts = try gpa.alloc(usize, n);
    defer gpa.free(starts);
    var sound: [sound_len]f32 = undefined;
    for (order, starts, 0..) |k, *st, i| {
        st.* = 24_000 + i * spacing + rnd.uintLessThan(usize, 4800);
        synth(&sound, k, rnd);
        for (input[st.*..][0..sound_len], sound) |*d, s| d.* += s;
    }

    const log = try perform(gpa, index, loaded.manifest.sources, input, null);
    defer gpa.free(log);

    var c: Consistency = .{};
    const first = try gpa.alloc(?u32, n);
    defer gpa.free(first);
    @memset(first, null);
    var hum_sum: f32 = 0;
    var hum_n: f32 = 0;
    var hat_sum: f32 = 0;
    var hat_n: f32 = 0;
    for (log, 0..) |d, di| {
        const s: usize = @intCast(d.in_start);
        const i = for (starts, 0..) |st, i| {
            if (s + 2400 >= st and s < st + sound_len) break i;
        } else continue;
        const tonal = index.vec(d.unit)[beats.band_dims + 1];
        if (order[i] == .hum) {
            hum_sum += tonal;
            hum_n += 1;
        }
        if (order[i] == .hat and first[i] == null) {
            hat_sum += tonal;
            hat_n += 1;
        }
        if (first[i] == null) {
            first[i] = d.unit;
        } else if (di > 0) {
            // A later slice of the same sound.
            const prev = index.units[log[di - 1].unit];
            const cur = index.units[d.unit];
            c.forward.total += 1;
            if (cur.source_id == prev.source_id and cur.start == prev.start + prev.len) c.forward.hits += 1;
        }
    }
    c.hum_tonalness = if (hum_n > 0) hum_sum / hum_n else 0;
    c.hat_tonalness = if (hat_n > 0) hat_sum / hat_n else 0;

    // The first quarter lets the player learn the performer's average
    // spectrum; it is not scored.
    const warm = n / 4;
    var scored: [kinds]usize = @splat(0);
    for (order[warm..]) |k| scored[@backingInt(k)] += 1;
    for (0..kinds) |k| {
        // Most common unit among this kind's repeats.
        var best_unit: u32 = 0;
        var best_count: usize = 0;
        for (order[warm..], first[warm..]) |ok, f| {
            if (@backingInt(ok) != k) continue;
            const u = f orelse continue;
            var count: usize = 0;
            for (order[warm..], first[warm..]) |ok2, f2| {
                if (@backingInt(ok2) == k and f2 != null and f2.? == u) count += 1;
            }
            if (count > best_count) {
                best_count = count;
                best_unit = u;
            }
        }
        c.modal[k] = .{ .hits = best_count, .total = scored[k] };
        c.modal_unit[k] = best_unit;
    }
    for (0..kinds) |k| {
        const unique = for (0..k) |j| {
            if (c.modal_unit[j] == c.modal_unit[k]) break false;
        } else true;
        if (unique) c.distinct += 1;
    }
    return c;
}

pub fn run(gpa: std.mem.Allocator, loaded: *const contracts.engine.Loaded, index: *const beats.Index, seed: u64) !Result {
    var r: Result = .{};
    for (&r.retrieval, 0..) |*v, i| v.* = try retrieval(gpa, loaded, index, @fromBackingInt(@intCast(i)), 60, seed +% i);
    r.consistency = try consistency(gpa, loaded, index, 24, seed +% 100);
    return r;
}

pub fn print(w: *std.Io.Writer, index: *const beats.Index, r: *const Result) !void {
    try w.print("collection: {d:.1} BPM, {d} sixteenth-long units of {d:.0} ms (8 start offsets per sixteenth), {d} distinct sounds\n\n", .{ index.bpm, index.units.len, @as(f64, @floatFromInt(index.slice_len)) / 48.0, index.reps.len });
    try w.writeAll("retrieval (whole slices inside 60 excerpts of 8 sixteenths, started anywhere)\n");
    for (r.retrieval, variant_names) |v, name| {
        try w.print("  {s:<30} that piece or a sound-alike {d:5.1}%   that very piece {d:5.1}%   ({d} slices)\n", .{ name, v.same_sound.pct(), v.same_unit.pct(), v.same_sound.total });
    }
    const c = r.consistency;
    try w.writeAll("\nconsistency (6 generated mouth sounds, 24 varied repeats each, shuffled; the first quarter is warm-up)\n");
    for (c.modal, kind_names, c.modal_unit) |m, name, u| {
        try w.print("  {s:<12} {d}/{d} repeats got the same unit (unit {d} at {d:.2} s)\n", .{ name, m.hits, m.total, u, @as(f64, @floatFromInt(index.units[u].start)) / 48_000.0 });
    }
    try w.print("  overall {d:.1}%; {d} of {d} sounds have a unit of their own\n", .{ c.overall().pct(), c.distinct, kinds });
    try w.print("  tonalness of chosen units, in source standard deviations: hum {d:.2}, hat {d:.2}\n", .{ c.hum_tonalness, c.hat_tonalness });
    try w.print("  sustained sounds answered by the next source unit in a row: {d} of {d}\n", .{ c.forward.hits, c.forward.total });
}

// ---------------------------------------------------------------- tests

/// A generated "song": 16 bars at 120 BPM, each sixteenth one of six
/// sounds (or a rest) in a pattern that repeats every two bars with
/// variations, over a quiet drone.
fn testSong(gpa: std.mem.Allocator) ![]i16 {
    const sixteenth = 6000;
    const steps = 16 * 16;
    const pcm = try gpa.alloc(i16, steps * sixteenth + 24_000);
    const mix = try gpa.alloc(f32, pcm.len);
    defer gpa.free(mix);
    var prng: std.Random.DefaultPrng = .init(0x50_4E_47);
    const rnd = prng.random();
    for (mix, 0..) |*m, i| m.* = 0.02 * @sin(2.0 * std.math.pi * 55.0 * @as(f32, @floatFromInt(i)) / 48_000.0);
    const pattern = [32]?Kind{
        .kick, null,   .hat, null,  .snare, null, .hat, .hat, .kick, .kick, .hat, null,   .snare, null, .hat,   .psh,
        .kick, .vowel, .hat, .kick, .snare, .hum, .hum, .hat, .kick, null,  .hat, .vowel, .snare, .psh, .snare, .snare,
    };
    var sound: [14_400]f32 = undefined;
    for (0..steps) |st| {
        const kind = pattern[st % 32] orelse continue;
        synth(&sound, kind, rnd);
        const at = 12_000 + st * sixteenth;
        for (mix[at..][0..sound.len], sound) |*m, s| m.* += s;
    }
    for (pcm, mix) |*p, m| p.* = @intFromFloat(std.math.clamp(m, -1, 1) * 32767.0);
    return pcm;
}

fn testLoaded(pcm: []const i16, sources: *[1]contracts.Source) contracts.engine.Loaded {
    sources[0] = .{
        .source_id = 0,
        .path = "song",
        .hash = "sha256:0000000000000000000000000000000000000000000000000000000000000000",
        .pcm_start = 0,
        .pcm_end = @intCast(pcm.len),
        .time_base = .{ .num = 1, .den = 48_000 },
        .audio_pts_origin = 0,
        .video_pts_origin = 0,
    };
    return .{ .manifest = .{ .sources = sources }, .pcm = pcm, .fragments = &.{} };
}

test "beats: tempo, self-retrieval, imitation and consistency on a generated song" {
    const gpa = std.testing.allocator;
    const pcm = try testSong(gpa);
    defer gpa.free(pcm);
    var sources: [1]contracts.Source = undefined;
    const loaded = testLoaded(pcm, &sources);
    var index = try beats.Index.build(gpa, &loaded);
    defer index.deinit(gpa);

    // 120 BPM, sixteenths of 125 ms.
    try std.testing.expectApproxEqAbs(@as(f32, 120), index.bpm, 2.0);
    try std.testing.expectApproxEqAbs(@as(f64, 6000), @as(f64, @floatFromInt(index.slice_len)), 150);

    const self = try retrieval(gpa, &loaded, &index, .self, 30, 1);
    try std.testing.expect(self.same_sound.total >= 100);
    try std.testing.expect(self.same_sound.pct() >= 90.0);
    // Changed excerpts should mostly come back. Noise fills this song's
    // rests, so it is held to less.
    const floors = [_]struct { v: Variant, pct: f64 }{ .{ .v = .quiet, .pct = 85 }, .{ .v = .noisy, .pct = 55 }, .{ .v = .dull, .pct = 65 }, .{ .v = .semitone_up, .pct = 65 } };
    for (floors) |f| {
        const r = try retrieval(gpa, &loaded, &index, f.v, 30, 2);
        errdefer std.debug.print("{s}: {d:.1}%\n", .{ @tagName(f.v), r.same_sound.pct() });
        try std.testing.expect(r.same_sound.pct() >= f.pct);
    }

    const c = try consistency(gpa, &loaded, &index, 16, 3);
    try std.testing.expect(c.overall().pct() >= 90.0);
    try std.testing.expect(c.distinct >= 5);
    // A hum lands on more tonal units than a hat does, and a held sound
    // does not walk forward through the source.
    try std.testing.expect(c.hum_tonalness > c.hat_tonalness);
    try std.testing.expect(c.forward.hits * 10 <= c.forward.total);
}

test "beats: silence in, silence out; a hit plays one whole unit, one slice later" {
    const gpa = std.testing.allocator;
    const pcm = try testSong(gpa);
    defer gpa.free(pcm);
    var sources: [1]contracts.Source = undefined;
    const loaded = testLoaded(pcm, &sources);
    var index = try beats.Index.build(gpa, &loaded);
    defer index.deinit(gpa);

    const input = try gpa.alloc(f32, 96_000);
    defer gpa.free(input);
    const output = try gpa.alloc(f32, input.len);
    defer gpa.free(output);
    @memset(input, 0);
    {
        const log = try perform(gpa, &index, loaded.manifest.sources, input, output);
        defer gpa.free(log);
        try std.testing.expectEqual(@as(usize, 0), log.len);
        for (output) |o| try std.testing.expectEqual(@as(f32, 0), o);
    }
    var prng: std.Random.DefaultPrng = .init(7);
    var sound: [3000]f32 = undefined;
    synth(&sound, .hat, prng.random());
    @memcpy(input[24_000..][0..sound.len], &sound);
    const log = try perform(gpa, &index, loaded.manifest.sources, input, output);
    defer gpa.free(log);
    try std.testing.expectEqual(@as(usize, 1), log.len);
    const start: usize = @intCast(log[0].in_start + @as(Sample, @intCast(index.slice_len)) + beats.delay);
    try std.testing.expect(@abs(log[0].in_start - 24_000) <= 96);
    // Nothing before the unit, the whole unit, nothing after.
    for (output[0..start]) |o| try std.testing.expectEqual(@as(f32, 0), o);
    var energy: f32 = 0;
    for (output[start..][0..index.slice_len]) |o| energy += o * o;
    try std.testing.expect(energy > 0);
    for (output[start + index.slice_len + 64 ..]) |o| try std.testing.expectEqual(@as(f32, 0), o);
}
