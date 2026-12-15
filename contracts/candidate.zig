//! Candidate contract: search → selection. Written into caller-owned
//! storage, ranked best first.

const std = @import("std");
const t = @import("types.zig");

/// Individual cue distances, each in [0, 1] or omitted (spec §5).
pub const Costs = extern struct {
    // Attack cues.
    band: t.Cost = .omitted,
    rise: t.Cost = .omitted,
    brightness: t.Cost = .omitted,
    // Body cues.
    timbre: t.Cost = .omitted,
    dynamics: t.Cost = .omitted,
    texture: t.Cost = .omitted,
    pitch: t.Cost = .omitted,
    /// Residual level penalty, 0..0.10.
    level: t.Cost = .omitted,

    pub fn eql(a: Costs, b: Costs) bool {
        inline for (@typeInfo(Costs).@"struct".field_names) |name| {
            if (!@field(a, name).eql(@field(b, name))) return false;
        }
        return true;
    }
};

pub const Candidate = extern struct {
    pub const jsonl_type = "candidate";

    /// Query this candidate answers.
    event_id: t.EventId,
    fragment_id: t.FragmentId,
    source_id: t.SourceId,
    kind: t.Kind,
    _pad: [3]u8 = .{ 0, 0, 0 },
    source_sample: t.Sample,
    /// Index-space L1 distance (both attack and body spaces; see
    /// SCHEMA.md "Index vectors").
    retrieval_distance: f32,
    /// Combined perceptual distance after reranking; omitted before.
    perceptual_distance: t.Cost = .omitted,
    costs: Costs = .{},

    pub fn eql(a: Candidate, b: Candidate) bool {
        return a.event_id == b.event_id and a.fragment_id.value == b.fragment_id.value and
            a.source_id == b.source_id and a.kind == b.kind and a.source_sample == b.source_sample and
            a.retrieval_distance == b.retrieval_distance and
            a.perceptual_distance.eql(b.perceptual_distance) and a.costs.eql(b.costs);
    }

    /// Retrieval order: lower distance first, then lower fragment ID.
    /// Every ranked list uses a total order so results are reproducible.
    pub fn retrievalLessThan(_: void, a: Candidate, b: Candidate) bool {
        return rank(a.retrieval_distance, a.fragment_id, b.retrieval_distance, b.fragment_id);
    }

    /// Perceptual order: lower combined distance first, then lower ID.
    /// Omitted distances sort last.
    pub fn perceptualLessThan(_: void, a: Candidate, b: Candidate) bool {
        const av = if (a.perceptual_distance.isValid()) a.perceptual_distance.value else std.math.inf(f32);
        const bv = if (b.perceptual_distance.isValid()) b.perceptual_distance.value else std.math.inf(f32);
        return rank(av, a.fragment_id, bv, b.fragment_id);
    }
};

/// Tie-breaking rule shared by every lane: distance, then stable ID.
pub fn rank(a_dist: f32, a_id: t.FragmentId, b_dist: f32, b_id: t.FragmentId) bool {
    if (a_dist != b_dist) return a_dist < b_dist;
    return a_id.value < b_id.value;
}

test "stable ID breaks ties" {
    const a: Candidate = .{ .event_id = 1, .fragment_id = .{ .value = 2 }, .source_id = 0, .kind = .attack, .source_sample = 0, .retrieval_distance = 0.5 };
    var b = a;
    b.fragment_id = .{ .value = 1 };
    try std.testing.expect(Candidate.retrievalLessThan({}, b, a));
    try std.testing.expect(!Candidate.retrievalLessThan({}, a, b));
}
