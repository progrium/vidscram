//! Import-side description of one source: where its attacks are and what
//! every searchable position sounds like (spec §4, "Build and storage").
//!
//! Onset detection here is offline and may allocate; the descriptors it
//! then computes are the same stateless functions the live matcher calls
//! (`attack.attackFeatures`, `body.analyze`, `body.indexVector`), so a
//! recorded position and a live query with the same samples get the same
//! vector.

const std = @import("std");
const c = @import("contracts");
const attack = @import("attack.zig");
const body = @import("body.zig");

const Sample = c.Sample;

/// Body queries need `history` to hold only what the live matcher has:
/// post-onset input ending at the observation end (at most 2400 samples
/// are read). Returns the feature_version 2 body index vector, or null
/// when there is nothing to match (less than one hop, or silence).
pub fn bodyQueryVector(history: []const f32) ?c.Vector {
    const f = body.analyze(history, null);
    if (!f.isActive()) return null;
    return body.indexVector(&f);
}

/// Detector frame hop and window, in samples.
pub const flux_hop = 64;
pub const flux_window = 256;
/// Minimum spacing of detected onsets (30 ms).
pub const min_spacing = 1440;
/// How far back from a flux peak the rising edge is searched (20 ms).
pub const backtrack = 960;
/// Audio a fragment needs after its position: one render hop plus a
/// 2 ms crossfade (spec §4).
pub const tail_needed = body.hop + 96;
/// Onset-aligned body caches stored per attack: 5, 10 and 15 ms.
pub const prefix_hops = 3;

pub const Description = struct {
    /// Attack fragments first, then body fragments, each in time order.
    fragments: []c.Fragment,
    /// perception.bin records. A body fragment's `features_ref` is the
    /// index of its record. An attack fragment's `features_ref` is the
    /// index of the first of `prefix_hops` consecutive records: the
    /// onset-aligned features 5, 10 and 15 ms after its edge.
    features: []body.Features,
    attacks: usize,

    pub fn deinit(self: *Description, gpa: std.mem.Allocator) void {
        gpa.free(self.fragments);
        gpa.free(self.features);
        self.* = undefined;
    }

    pub fn attackFragments(self: *const Description) []const c.Fragment {
        return self.fragments[0..self.attacks];
    }

    pub fn bodyFragments(self: *const Description) []const c.Fragment {
        return self.fragments[self.attacks..];
    }
};

/// Rising edges of the attacks in `pcm`, in time order. Spectral flux
/// over eight compressed bands finds each onset; the edge is then walked
/// back in the waveform to where the sound leaves the preceding level.
pub fn findOnsets(gpa: std.mem.Allocator, pcm: []const f32) ![]usize {
    var out: std.ArrayList(usize) = .empty;
    errdefer out.deinit(gpa);
    if (pcm.len < flux_window + 2 * flux_hop) return out.toOwnedSlice(gpa);

    const frames = (pcm.len - flux_window) / flux_hop + 1;
    const flux = try gpa.alloc(f32, frames);
    defer gpa.free(flux);
    // Compressed band levels two frames back, one frame back, and now.
    var hist: [3][attack.n_bands]f32 = @splat(@splat(0));
    for (flux, 0..) |*fl, t| {
        var p: [attack.n_bands]f32 = undefined;
        attack.bandPowers(pcm[t * flux_hop ..][0..flux_window], &p);
        hist[0] = hist[1];
        hist[1] = hist[2];
        for (p, &hist[2]) |x, *o| o.* = std.math.cbrt(x);
        var s: f32 = 0;
        if (t >= 2) for (hist[2], hist[0]) |now, was| {
            s += @max(0, now - was);
        };
        fl.* = s;
    }

    // A frame is an onset when its flux is a local peak well above the
    // recent average. The absolute floor is about -50 dBFS of new energy
    // in one band.
    const floor: f32 = 0.03;
    const look = 100; // frames of history for the running mean (133 ms)
    var last: ?usize = null;
    var sum: f32 = 0;
    for (flux, 0..) |fl, t| {
        const mean = if (t > 0) sum / @as(f32, @floatFromInt(@min(t, look))) else 0;
        sum += fl;
        if (t >= look) sum -= flux[t - look];
        if (fl < floor or fl < 3 * mean) continue;
        const lo = t - @min(t, 3);
        const hi = @min(frames, t + 4);
        var is_peak = true;
        for (flux[lo..hi], lo..) |other, k| {
            if (other > fl or (other == fl and k < t)) is_peak = false;
        }
        if (!is_peak) continue;

        // Backtrack inside the window that produced the peak.
        const end = @min(pcm.len, t * flux_hop + flux_window);
        const start = end - @min(end, backtrack);
        var peak: f32 = 0;
        for (pcm[start..end]) |x| peak = @max(peak, @abs(x));
        // Level just before the search region, or at its head when the
        // source starts there.
        const pre = if (start >= 96) pcm[start - @min(start, 480) .. start] else pcm[start..][0..@min(240, end - start)];
        var e: f32 = 0;
        for (pre) |x| e += x * x;
        const before = if (pre.len > 0) @sqrt(e / @as(f32, @floatFromInt(pre.len))) else 0;
        const high = @max(6 * before, 0.1 * peak);
        const low = @max(3 * before, 0.01 * peak);
        var i = start;
        while (i < end and @abs(pcm[i]) <= high) i += 1;
        if (i == end) continue;
        var edge = i;
        const stop = i - @min(i - start, 240);
        // Walk back while anything in the preceding 64 samples is above
        // the low mark, so zero crossings of a swelling tone do not stop
        // the walk early.
        while (edge > stop) {
            var env: f32 = 0;
            for (pcm[edge - @min(edge, 64) .. edge]) |x| env = @max(env, @abs(x));
            if (env <= low) break;
            edge -= 1;
        }

        if (last) |prev| {
            if (edge < prev + min_spacing) continue;
        }
        last = edge;
        try out.append(gpa, edge);
    }
    return out.toOwnedSlice(gpa);
}

/// Describe one source. `pcm` is its mono 48 kHz audio as floats in
/// [-1, 1]; `source_hash` is the SHA-256 the fragment IDs derive from.
///
/// Attack fragments sit on backtracked rising edges and carry the
/// 12-float attack vector. Body fragments sit every 240 samples, are
/// indexed by the end of their observation window and carry the 32-float
/// body vector. Silent positions, attacks below the gate and positions
/// without `tail_needed` samples of audio after them are left out.
pub fn describeSource(gpa: std.mem.Allocator, source_id: c.SourceId, source_hash: [32]u8, pcm: []const f32) !Description {
    var frags: std.ArrayList(c.Fragment) = .empty;
    errdefer frags.deinit(gpa);
    var feats: std.ArrayList(body.Features) = .empty;
    errdefer feats.deinit(gpa);
    const version = c.collection.feature_version;

    const onsets = try findOnsets(gpa, pcm);
    defer gpa.free(onsets);
    for (onsets) |edge| {
        if (edge + @max(attack.default_prefix, prefix_hops * body.hop) + tail_needed > pcm.len) continue;
        const f = attack.attackFeatures(pcm[edge..][0..attack.default_prefix], pcm[edge - @min(edge, 256) .. edge]);
        if (!f.isValid()) continue;
        try frags.append(gpa, .{
            .fragment_id = .derive(source_hash, @intCast(edge), version, .attack),
            .source_id = source_id,
            .kind = .attack,
            .source_sample = @intCast(edge),
            .features_ref = @intCast(feats.items.len),
            .vector = f.vector(),
        });
        for (1..prefix_hops + 1) |h| try feats.append(gpa, body.analyze(pcm[edge..][0 .. h * body.hop], null));
    }
    const attacks = frags.items.len;

    var end: usize = body.hop;
    while (end + tail_needed <= pcm.len) : (end += body.hop) {
        const f = body.analyze(pcm[end - @min(end, body.history_max) .. end], null);
        if (!f.isActive()) continue;
        try frags.append(gpa, .{
            .fragment_id = .derive(source_hash, @intCast(end), version, .body),
            .source_id = source_id,
            .kind = .body,
            .source_sample = @intCast(end),
            .features_ref = @intCast(feats.items.len),
            .vector = body.indexVector(&f),
        });
        try feats.append(gpa, f);
    }
    return .{ .fragments = try frags.toOwnedSlice(gpa), .features = try feats.toOwnedSlice(gpa), .attacks = attacks };
}

/// `describeSource` for s16 PCM as stored in audio.pcm.
pub fn describeSourceI16(gpa: std.mem.Allocator, source_id: c.SourceId, source_hash: [32]u8, pcm: []const i16) !Description {
    const x = try gpa.alloc(f32, pcm.len);
    defer gpa.free(x);
    for (x, pcm) |*o, s| o.* = @as(f32, @floatFromInt(s)) * (1.0 / 32768.0);
    return describeSource(gpa, source_id, source_hash, x);
}

// ---------------------------------------------------------------------------

const fx = @import("fixture").tiny;

test "every fixture hit is found at its edge and nothing else" {
    const gpa = std.testing.allocator;
    for (fx.sources) |s| {
        const pcm = try fx.sourceSamples(gpa, s);
        defer gpa.free(pcm);
        var d = try describeSourceI16(gpa, s.id, @splat(@intCast(s.id)), pcm);
        defer d.deinit(gpa);
        try std.testing.expectEqual(s.hits.len, d.attacks);
        for (s.hits, d.attackFragments()) |hit, fr| {
            // Sharp sounds land on their first sample; the pluck swells in
            // over 5 ms and its edge is found within 1 ms of the start.
            const off = fr.source_sample - hit.at;
            try std.testing.expect(off >= 0 and off <= 48);
            try std.testing.expectEqual(c.Kind.attack, fr.kind);
            try std.testing.expectEqual(@as(u8, 12), fr.vector.len);
            // Onset-aligned caches grow by one hop each.
            const at: usize = @intCast(fr.features_ref);
            for (d.features[at..][0..prefix_hops], 1..) |f, h| try std.testing.expectEqual(@as(u8, @intCast(h)), f.hops);
        }
    }
}

test "body fragments cover the sounds, skip silence and match live queries" {
    const gpa = std.testing.allocator;
    const s = fx.sources[1];
    const pcm = try fx.sourceSamples(gpa, s);
    defer gpa.free(pcm);
    var d = try describeSourceI16(gpa, s.id, @splat(7), pcm);
    defer d.deinit(gpa);
    const x = try gpa.alloc(f32, pcm.len);
    defer gpa.free(x);
    for (x, pcm) |*o, v| o.* = @as(f32, @floatFromInt(v)) * (1.0 / 32768.0);

    var in_pluck: usize = 0;
    var prev: Sample = 0;
    for (d.bodyFragments()) |fr| {
        try std.testing.expect(fr.source_sample > prev and @mod(fr.source_sample, 240) == 0);
        prev = fr.source_sample;
        try std.testing.expect(fr.source_sample + tail_needed <= x.len);
        // Never in the silence before the first sound (hat at 2400).
        try std.testing.expect(fr.source_sample > 2400);
        try std.testing.expectEqual(@as(u8, 32), fr.vector.len);
        const f = d.features[@intCast(fr.features_ref)];
        try std.testing.expect(f.isActive());
        if (fr.source_sample > 9600 + 2400 and fr.source_sample < 9600 + 9600) {
            in_pluck += 1;
            // A live query with the same 50 ms of history gets the same vector.
            const end: usize = @intCast(fr.source_sample);
            const q = bodyQueryVector(x[end - 2400 .. end]).?;
            try std.testing.expect(q.eql(fr.vector));
        }
    }
    try std.testing.expect(in_pluck >= 25);
    try std.testing.expect(bodyQueryVector(x[0..2400]) == null);
    try std.testing.expect(bodyQueryVector(x[0..100]) == null);

    // Reimporting identical audio gives identical IDs and descriptors.
    var again = try describeSourceI16(gpa, s.id, @splat(7), pcm);
    defer again.deinit(gpa);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(d.fragments), std.mem.sliceAsBytes(again.fragments));
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(d.features), std.mem.sliceAsBytes(again.features));
}

test "onsets over a noise floor: the performance's four hits" {
    const gpa = std.testing.allocator;
    const pcm = try fx.performanceSamples(gpa);
    defer gpa.free(pcm);
    const x = try gpa.alloc(f32, pcm.len);
    defer gpa.free(x);
    for (x, pcm) |*o, v| o.* = @as(f32, @floatFromInt(v)) * (1.0 / 32768.0);
    const onsets = try findOnsets(gpa, x);
    defer gpa.free(onsets);
    try std.testing.expectEqual(fx.perf_hits.len, onsets.len);
    for (fx.perf_hits, onsets) |h, on| {
        const want: usize = @intCast(h.onset);
        try std.testing.expect(on + 8 >= want and on <= want + 48);
    }
}
