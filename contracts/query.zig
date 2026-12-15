//! Query contract: matcher → search. One fixed-size record per lookup.
//!
//! Causality invariant: a query may depend only on input samples
//! [0, observation_end), and observation_end must not exceed the number of
//! samples delivered to the engine when the query is issued.

const t = @import("types.zig");

pub const Query = extern struct {
    pub const jsonl_type = "query";

    /// Monotonic per run. Results and render events carry it so stale
    /// results can be discarded by ID.
    event_id: t.EventId,
    /// Exclusive end of the input evidence used, on the engine clock.
    observation_end: t.Sample,
    /// Onset sample the attack edge was placed at (attack queries), or the
    /// body hop start (body queries). Informational for timing analysis.
    onset_sample: t.Sample,
    /// Engine-clock sample by which the result must reach the renderer.
    /// Results that arrive later are dropped and the fallback plays.
    deadline: t.Sample,
    /// Bitmask of enabled source groups (Source.group). Filtered before
    /// neighbor selection.
    active_groups: t.GroupMask,
    kind: t.Kind,
    _pad: [7]u8 = @splat(0),
    /// 12 floats for attacks, 32 for bodies.
    vector: t.Vector,
    _pad2: [4]u8 = @splat(0),

    pub fn isWellFormed(q: Query) bool {
        return q.vector.len == q.kind.dims() and q.onset_sample <= q.observation_end and
            q.observation_end <= q.deadline;
    }
};
