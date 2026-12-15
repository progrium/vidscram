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

/// Elapsed hops since the onset at which `UnitSelector` re-picks: 5, 10,
/// 25, 50 and 100 ms.
pub const unit_checkpoints = [_]u32{ 1, 2, 5, 10, 20 };

/// `Mode.units`: the source is cut into units at its indexed onsets.
/// At each checkpoint the performance since its onset is compared with
/// every unit's opening of the same length (the same history the live
/// query has), and the voice moves to the closest unit at that same
/// elapsed point when it beats the unit already playing by `improvement`.
/// Between checkpoints and after the last one the unit plays on.
pub const UnitSelector = struct {
    units: []const Unit,
    vectorFn: *const fn (history: []const f32) ?contracts.Vector,
    improvement: f32 = 0.9,

    pub const Unit = struct {
        fragment_id: contracts.FragmentId,
        source_id: contracts.SourceId,
        /// The onset, in source samples.
        edge: Sample,
        /// Index vectors at each checkpoint; null where the unit is silent.
        at: [unit_checkpoints.len]?contracts.Vector,
    };

    /// Unit vectors from the collection's attack fragments: the same
    /// `vectorFn` over the same span the live query sees at each
    /// checkpoint. Units too close to their source's end are skipped.
    pub fn build(gpa: std.mem.Allocator, loaded: *const contracts.engine.Loaded, vectorFn: *const fn (history: []const f32) ?contracts.Vector) ![]Unit {
        var units: std.ArrayList(Unit) = .empty;
        errdefer units.deinit(gpa);
        const last = unit_checkpoints[unit_checkpoints.len - 1] * @as(usize, @intCast(t.body_hop));
        const buf = try gpa.alloc(f32, last);
        defer gpa.free(buf);
        for (loaded.fragments) |f| {
            if (f.kind != .attack) continue;
            const src = loaded.manifest.source(f.source_id) orelse continue;
            if (f.source_sample + @as(Sample, @intCast(last)) > src.len()) continue;
            const start: usize = @intCast(src.pcm_start + f.source_sample);
            for (buf, loaded.pcm[start..][0..last]) |*o, x| o.* = @as(f32, @floatFromInt(x)) / 32768.0;
            var u: Unit = .{ .fragment_id = f.fragment_id, .source_id = f.source_id, .edge = f.source_sample, .at = undefined };
            for (unit_checkpoints, &u.at) |hops, *v| {
                const end: usize = hops * @as(usize, @intCast(t.body_hop));
                const from = end - @min(end, core.body_history);
                v.* = vectorFn(buf[from..end]);
            }
            try units.append(gpa, u);
        }
        return units.toOwnedSlice(gpa);
    }

    pub fn selector(self: *UnitSelector) Selector {
        return .{ .ctx = self, .selectFn = selectErased };
    }

    fn selectErased(ctx: *anyopaque, job: *const core.BodyJob) Answer {
        const self: *UnitSelector = @ptrCast(@alignCast(ctx));
        return self.select(job);
    }

    pub fn checkpointOf(elapsed: Sample) ?usize {
        for (unit_checkpoints, 0..) |hops, i| {
            if (elapsed == @as(Sample, hops) * t.body_hop) return i;
        }
        return null;
    }

    pub fn select(self: *const UnitSelector, job: *const core.BodyJob) Answer {
        const elapsed = job.observation_end - job.onset;
        const cp = checkpointOf(elapsed) orelse return .{};
        const vector = self.vectorFn(job.history()) orelse return .{};
        const query: contracts.Query = .{
            .event_id = job.event_id,
            .observation_end = job.observation_end,
            .onset_sample = job.onset,
            .deadline = job.due,
            .active_groups = .all,
            .kind = .body,
            .vector = vector,
        };
        var best: ?usize = null;
        var best_d: f32 = std.math.inf(f32);
        var stay_d: ?f32 = null;
        for (self.units, 0..) |u, i| {
            const v = u.at[cp] orelse continue;
            const d = search.scan.reportedDistance(.body, v.slice(), vector.slice());
            if (d < best_d) {
                best_d = d;
                best = i;
            }
            if (job.continuation) |cont| {
                if (cont.source_id == u.source_id and @abs(cont.source_sample - (u.edge + elapsed)) <= @divFloor(t.body_hop, 2)) stay_d = d;
            }
        }
        const b = self.units[best orelse return .{ .query = query }];
        const target: core.BodyDecision.Target = .{ .source_id = b.source_id, .source_sample = b.edge + elapsed };
        var answer: Answer = .{ .query = query, .candidate = .{
            .event_id = job.event_id,
            .fragment_id = b.fragment_id,
            .source_id = b.source_id,
            .kind = .body,
            .source_sample = target.source_sample,
            .retrieval_distance = best_d,
        } };
        const cont = job.continuation orelse return answer;
        if (cont.source_id == target.source_id and @abs(cont.source_sample - target.source_sample) <= @divFloor(t.body_hop, 2)) return answer;
        // Playing something that is not a unit at this point (a resident
        // fallback): take the best unit. Otherwise it must clearly win.
        if (stay_d) |stay| {
            if (best_d < self.improvement * stay) answer.jump = target;
        } else answer.jump = target;
        return answer;
    }
};

test "units: a performance that is a unit's own opening finds that unit at every checkpoint" {
    const fixture = @import("fixture");
    const dsp = @import("dsp");
    const gpa = std.testing.allocator;
    var fx = try fixture.tiny.generate(gpa);
    defer fx.deinit();
    const loaded = try fx.collection();
    const units = try UnitSelector.build(gpa, &loaded, dsp.bodyQueryVector);
    defer gpa.free(units);
    try std.testing.expect(units.len >= 2);
    const sel: UnitSelector = .{ .units = units, .vectorFn = dsp.bodyQueryVector };

    for (units) |u| {
        const src = loaded.manifest.source(u.source_id).?;
        for (unit_checkpoints) |hops| {
            const elapsed: Sample = @as(Sample, hops) * t.body_hop;
            var job: core.BodyJob = .{
                .event_id = 1,
                .attack_event = 1,
                .onset = 1000,
                .observation_end = 1000 + elapsed,
                .due = 1000 + elapsed + 384,
                .issued_at = 1000 + elapsed,
                .continuation = null,
                .len = @intCast(@min(elapsed, core.body_history)),
                .samples = @splat(0),
            };
            const start: usize = @intCast(src.pcm_start + u.edge + elapsed - job.len);
            for (job.samples[core.body_history - job.len ..], loaded.pcm[start..][0..job.len]) |*o, x| o.* = @as(f32, @floatFromInt(x)) / 32768.0;
            const answer = sel.select(&job);
            const cand = answer.candidate orelse continue; // a silent opening
            // That unit, or an identical one (the fixture repeats hits).
            try std.testing.expectEqual(@as(f32, 0), cand.retrieval_distance);
            const unit_at = for (units) |w| {
                if (w.source_id == cand.source_id and w.edge + elapsed == cand.source_sample) break true;
            } else false;
            try std.testing.expect(unit_at);
        }
    }
    // Between checkpoints nothing is asked.
    try std.testing.expectEqual(@as(?usize, null), UnitSelector.checkpointOf(3 * t.body_hop));
}
