//! Exact perceptual scorer (spec §5). Compares precomputed features only:
//! no FFT, no decoding, no allocation, so it can rerank a shortlist inside
//! the search deadline and score a whole collection offline.

const std = @import("std");
const c = @import("contracts");
const attack = @import("attack.zig");
const body = @import("body.zig");

pub const Weights = struct {
    timbre: f32,
    dynamics: f32,
    texture: f32,
    pitch: f32,
};

pub const Preset = enum {
    percussion,
    speech,
    melody,

    pub fn weights(p: Preset) Weights {
        return switch (p) {
            .percussion => .{ .timbre = 0.30, .dynamics = 0.45, .texture = 0.25, .pitch = 0.00 },
            .speech => .{ .timbre = 0.50, .dynamics = 0.15, .texture = 0.25, .pitch = 0.10 },
            .melody => .{ .timbre = 0.30, .dynamics = 0.10, .texture = 0.15, .pitch = 0.45 },
        };
    }
};

pub const Scored = struct {
    /// Combined perceptual distance in [0, 1]. Lower is closer.
    distance: f32,
    /// The individual cue distances, for the Candidate record.
    costs: c.Costs,
};

fn halfL1(a: []const f32, b: []const f32) f32 {
    var s: f32 = 0;
    for (a, b) |x, y| s += @abs(x - y);
    return 0.5 * s;
}

/// Attack score: 0.50 band + 0.35 rise + 0.15 brightness. Equal to the L1
/// distance between the two `Features.vector()`s. Null when either side
/// is below the gate.
pub fn attackScore(q: *const attack.Features, cand: *const attack.Features) ?Scored {
    if (!q.isValid() or !cand.isValid()) return null;
    const band = halfL1(&q.band, &cand.band);
    var rise: f32 = 0;
    for (q.rise, cand.rise) |x, y| rise += @abs(x - y);
    rise /= attack.n_rise;
    const bright = @abs(q.brightness - cand.brightness);
    return .{
        .distance = attack.w_band * band + attack.w_rise * rise + attack.w_brightness * bright,
        .costs = .{ .band = .of(band), .rise = .of(rise), .brightness = .of(bright) },
    };
}

/// Body score: weighted cue distances over the active weights. Null when
/// either window is silent. Pitch is omitted, and the remaining weights
/// renormalized, unless both sides have a confident pitch. Level is not
/// part of this distance; see `levelPenalty`.
pub fn bodyScore(q: *const body.Features, cand: *const body.Features, w: Weights) ?Scored {
    if (!q.isActive() or !cand.isActive()) return null;

    const timbre = 0.75 * halfL1(&q.erb, &cand.erb) + 0.25 * @abs(q.centroid - cand.centroid);

    // Compare the hops both sides have, newest first.
    const hops = @min(q.hops, cand.hops);
    var dyn: f32 = 0;
    for (0..hops) |j| dyn += @abs(q.rms[j] - cand.rms[j]) + @abs(q.high[j] - cand.high[j]);
    dyn /= @floatFromInt(2 * @as(u32, hops));

    const texture = 0.5 * (@abs(q.periodicity - cand.periodicity) + @abs(q.flatness - cand.flatness));

    var costs: c.Costs = .{ .timbre = .of(timbre), .dynamics = .of(dyn), .texture = .of(texture) };
    var num = w.timbre * timbre + w.dynamics * dyn + w.texture * texture;
    var den = w.timbre + w.dynamics + w.texture;
    if (q.hasPitch() and cand.hasPitch()) {
        const pitch = @min(1, @abs(q.log2_pitch - cand.log2_pitch));
        costs.pitch = .of(pitch);
        num += w.pitch * pitch;
        den += w.pitch;
    }
    if (den <= 0) return null;
    return .{ .distance = num / den, .costs = costs };
}

/// Largest gain correction the renderer applies, in dB (spec §6).
pub const max_gain_db: f32 = 12;
pub const max_level_penalty: f32 = 0.10;

/// Residual level penalty: zero while the renderer's ±12 dB gain can
/// match the query level, then linear up to 0.10 at 12 dB of residual.
pub fn levelPenalty(query_db: f32, cand_db: f32) f32 {
    const residual = @max(0, @abs(query_db - cand_db) - max_gain_db);
    return max_level_penalty * @min(residual, max_gain_db) / max_gain_db;
}

// ---------------------------------------------------------------------------

fn bodyOf(erb_peak: usize, periodicity: f32, log2_pitch: ?f32) body.Features {
    var f: body.Features = .{ .hops = 4, .flags = .{ .active = true }, .periodicity = periodicity, .flatness = 0.2 };
    f.erb[erb_peak] = 1;
    f.centroid = @as(f32, @floatFromInt(erb_peak)) / 23.0;
    f.rms = .{ 1, 1, 1, 1 };
    if (log2_pitch) |p| {
        f.flags.pitch_observed = true;
        f.log2_pitch = p;
    }
    return f;
}

test "body score is zero for identical features and bounded by one" {
    const a = bodyOf(2, 0.9, 7.0);
    var b = bodyOf(23, 0.0, null);
    b.flatness = 1.0;
    b.rms = .{ 0, 0, 0, 1 };
    b.high = .{ 1, 1, 1, 1 };
    for (std.enums.values(Preset)) |p| {
        try std.testing.expectEqual(@as(f32, 0), bodyScore(&a, &a, p.weights()).?.distance);
        const d = bodyScore(&a, &b, p.weights()).?.distance;
        try std.testing.expect(d > 0.5 and d <= 1.0);
    }
}

test "pitch counts only when both sides are confident" {
    const a = bodyOf(5, 0.9, 7.0);
    const octave = bodyOf(5, 0.9, 8.0);
    const far = bodyOf(5, 0.9, 10.0);
    var breathy = bodyOf(5, 0.5, 8.0);
    breathy.flatness = 0.2;
    const w = Preset.melody.weights();
    const s = bodyScore(&a, &octave, w).?;
    try std.testing.expectEqual(@as(f32, 1), s.costs.pitch.value); // an octave costs 1
    try std.testing.expectApproxEqAbs(@as(f32, 0.45), s.distance, 1e-6);
    try std.testing.expectEqual(@as(f32, 1), bodyScore(&a, &far, w).?.costs.pitch.value); // capped
    // Below 0.7 periodicity the pitch cue is omitted and weights renormalize.
    const u = bodyScore(&a, &breathy, w).?;
    try std.testing.expect(!u.costs.pitch.isValid());
    try std.testing.expectApproxEqAbs(0.15 * 0.5 * 0.4 / 0.55, u.distance, 1e-6);
    // Percussion ignores pitch entirely.
    try std.testing.expectEqual(@as(f32, 0), bodyScore(&a, &octave, Preset.percussion.weights()).?.distance);
}

test "silent windows are excluded and dynamics use shared hops" {
    const a = bodyOf(5, 0.2, null);
    var silent = a;
    silent.flags.active = false;
    try std.testing.expect(bodyScore(&a, &silent, Preset.speech.weights()) == null);
    var short = a;
    short.hops = 1;
    short.rms = .{ 1, 0, 0, 0 };
    const s = bodyScore(&a, &short, Preset.percussion.weights()).?;
    try std.testing.expectEqual(@as(f32, 0), s.costs.dynamics.value);
}

test "level penalty starts past the gain range" {
    try std.testing.expectEqual(@as(f32, 0), levelPenalty(-20, -30));
    try std.testing.expectEqual(@as(f32, 0), levelPenalty(-20, -8));
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), levelPenalty(-20, -38), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.10), levelPenalty(-10, -60), 1e-6);
}

test "attack score matches the weights and respects the gate" {
    var a: attack.Features = .{ .valid = 1, .rise = .{ 1, 0.5, 0.2 }, .brightness = 0.1 };
    var b: attack.Features = .{ .valid = 1, .rise = .{ 0.2, 0.5, 1 }, .brightness = 0.9 };
    a.band[0] = 1;
    b.band[7] = 1;
    const s = attackScore(&a, &b).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 * 1.0 + 0.35 * (1.6 / 3.0) + 0.15 * 0.8), s.distance, 1e-6);
    b.valid = 0;
    try std.testing.expect(attackScore(&a, &b) == null);
}
