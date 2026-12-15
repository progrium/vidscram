//! The worker's job for one attack: describe the prefix, pick the nearest
//! resident. Pure and allocation-free, so the same function runs inside
//! the simulated handoff and on a real worker thread.

const std = @import("std");
const contracts = @import("contracts");
const core = @import("core.zig");
const search = @import("search");
const bank_mod = @import("bank.zig");
const Bank = bank_mod.Bank;
const descriptor = @import("descriptor.zig");

pub const Solved = struct {
    query: contracts.Query,
    /// Null when the bank is empty.
    candidate: ?contracts.Candidate,
    decision: ?core.Decision,
};

/// With `index` (a collection whose attack fragments carry real
/// descriptors) the answer is the nearest attack fragment in the whole
/// collection, through lane C's exact search. Without it, or when the
/// search has nothing playable, it is the nearest resident.
pub fn solve(bank: *const Bank, index: ?*const search.Collection, job: *const core.Job, active: contracts.GroupMask) Solved {
    const query: contracts.Query = .{
        .event_id = job.event_id,
        .observation_end = job.observation_end,
        .onset_sample = job.onset,
        .deadline = job.due,
        .active_groups = active,
        .kind = .attack,
        .vector = descriptor.attackVector(&job.prefix, job.pre[0..job.pre_len]),
    };
    if (index) |coll| if (searchAttack(bank, coll, job, &query)) |solved| return solved;
    const m = bank.nearest(query.vector) orelse return .{ .query = query, .candidate = null, .decision = null };
    return .{
        .query = query,
        .candidate = candidateFor(bank, job.event_id, m.index, m.distance),
        .decision = decisionFor(job, m.index),
    };
}

fn searchAttack(bank: *const Bank, coll: *const search.Collection, job: *const core.Job, query: *const contracts.Query) ?Solved {
    var out: [8]contracts.Candidate = undefined;
    const res = coll.searchQuery(query, 4, .none, &out) catch return null;
    // The best candidate with a full prefix of audio inside its source.
    for (out[0..res.len]) |cand| {
        const src = bank.source(cand.source_id) orelse continue;
        if (cand.source_sample < 0 or cand.source_sample + core.prefix_len > src.len()) continue;
        const at: usize = @intCast(src.pcm_start + cand.source_sample);
        var peak: f32 = 0;
        for (bank.pcm[at..][0..core.prefix_len]) |s| peak = @max(peak, @abs(bank_mod.toFloat(s)));
        if (peak == 0) continue;
        var decision = decisionFor(job, 0);
        decision.found = .{ .source_id = cand.source_id, .source_sample = cand.source_sample, .peak = peak };
        return .{ .query = query.*, .candidate = cand, .decision = decision };
    }
    return null;
}

pub fn candidateFor(bank: *const Bank, event_id: contracts.EventId, index: u8, distance: f32) contracts.Candidate {
    const r = bank.residents[index];
    return .{
        .event_id = event_id,
        .fragment_id = r.fragment_id,
        .source_id = r.source_id,
        .kind = .attack,
        .source_sample = r.source_sample,
        .retrieval_distance = distance,
    };
}

pub fn decisionFor(job: *const core.Job, index: u8) core.Decision {
    return .{ .event_id = job.event_id, .observation_end = job.observation_end, .due = job.due, .resident = index };
}
