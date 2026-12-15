//! Body selection: what the worker answers to a body job (spec §6, "The
//! next 5–50 ms"). The callback side does not care how the answer is made;
//! it gets "continue" or "cut to this source position".
//!
//! `SearchSelector` is the policy over lane C's exact search. It treats
//! the index vector as opaque: the caller supplies the function that turns
//! input history into a query vector, which must be the same code that
//! built the collection's body fragments.

const std = @import("std");
const contracts = @import("contracts");
const search = @import("search");
const t = contracts.types;
const Sample = contracts.Sample;
const core = @import("core.zig");

pub const Answer = struct {
    /// Trace records; null when the selector made no query.
    query: ?contracts.Query = null,
    /// The closest match, whether or not it was chosen.
    candidate: ?contracts.Candidate = null,
    jump: ?core.BodyDecision.Target = null,
};

pub const Selector = struct {
    ctx: *anyopaque,
    selectFn: *const fn (ctx: *anyopaque, job: *const core.BodyJob) Answer,

    pub fn select(s: Selector, job: *const core.BodyJob) Answer {
        return s.selectFn(s.ctx, job);
    }
};

pub const SearchSelector = struct {
    collection: *const search.Collection,
    /// Input history ending at the observation end → index vector, or
    /// null when there is nothing to match (silence).
    vectorFn: *const fn (history: []const f32) ?contracts.Vector,
    active: contracts.GroupMask = .all,
    /// Continuity knob (Settings.continuity); scales the cut cost.
    continuity: f32 = 0.10,
    /// Fixed switch penalty, in [0, 1].
    cut_cost: f32 = 0.5,
    /// A cut must beat the continuation by this factor (10%).
    improvement: f32 = 0.9,
    k: usize = 32,

    pub fn selector(self: *SearchSelector) Selector {
        return .{ .ctx = self, .selectFn = selectErased };
    }

    fn selectErased(ctx: *anyopaque, job: *const core.BodyJob) Answer {
        const self: *SearchSelector = @ptrCast(@alignCast(ctx));
        return self.select(job);
    }

    pub fn select(self: *const SearchSelector, job: *const core.BodyJob) Answer {
        const vector = self.vectorFn(job.history()) orelse return .{};
        const query: contracts.Query = .{
            .event_id = job.event_id,
            .observation_end = job.observation_end,
            .onset_sample = job.onset,
            .deadline = job.due,
            .active_groups = self.active,
            .kind = .body,
            .vector = vector,
        };
        var out: [2 * search.max_k]contracts.Candidate = undefined;
        const k = @min(self.k, search.max_k);
        const res = self.collection.searchQuery(&query, k, .none, &out) catch return .{ .query = query };
        if (res.len == 0) return .{ .query = query };
        const best = out[0];
        var answer: Answer = .{ .query = query, .candidate = best };

        // Until the attack's voice is known there is nothing to cut from.
        const cont = job.continuation orelse return answer;
        // The match is where we already are.
        if (best.source_id == cont.source_id and @abs(best.source_sample - cont.source_sample) <= @divFloor(t.body_hop, 2)) return answer;

        const target: core.BodyDecision.Target = .{ .source_id = best.source_id, .source_sample = best.source_sample };
        const cut = best.retrieval_distance + self.continuity * self.cut_cost;
        if (self.continuationDistance(cont, vector)) |stay| {
            if (cut < self.improvement * stay) answer.jump = target;
        } else answer.jump = target; // nothing indexed here: take the best sound
        return answer;
    }

    /// Distance from the query to the indexed position nearest the place
    /// the current selection will be playing, if one is indexed within a hop.
    fn continuationDistance(self: *const SearchSelector, cont: core.BodyDecision.Target, vector: contracts.Vector) ?f32 {
        const index = self.collection.get(.body);
        const base = @divFloor(cont.source_sample, t.body_hop) * t.body_hop;
        var best: ?f32 = null;
        var best_gap: Sample = t.body_hop + 1;
        // Indexed positions need not sit on a grid; probe every sample of
        // the surrounding hop is too slow for nothing, so try the two grid
        // neighbours and the exact position.
        for ([_]Sample{ cont.source_sample, base, base + t.body_hop }) |pos| {
            const row = index.rowAt(cont.source_id, pos) orelse continue;
            const gap: Sample = @intCast(@abs(pos - cont.source_sample));
            if (gap >= best_gap) continue;
            const stored = index.vectorOf(row);
            best = search.scan.reportedDistance(.body, stored.slice(), vector.slice());
            best_gap = gap;
        }
        return best;
    }
};
