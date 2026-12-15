//! The worker's job for one attack: describe the prefix, pick the nearest
//! resident. Pure and allocation-free, so the same function runs inside
//! the simulated handoff and on a real worker thread.

const std = @import("std");
const contracts = @import("contracts");
const core = @import("core.zig");
const Bank = @import("bank.zig").Bank;
const descriptor = @import("descriptor.zig");

pub const Solved = struct {
    query: contracts.Query,
    /// Null when the bank is empty.
    candidate: ?contracts.Candidate,
    decision: ?core.Decision,
};

pub fn solve(bank: *const Bank, job: *const core.Job, active: contracts.GroupMask) Solved {
    const query: contracts.Query = .{
        .event_id = job.event_id,
        .observation_end = job.observation_end,
        .onset_sample = job.onset,
        .deadline = job.due,
        .active_groups = active,
        .kind = .attack,
        .vector = descriptor.attackVector(&job.prefix, job.pre[0..job.pre_len]),
    };
    const m = bank.nearest(query.vector) orelse return .{ .query = query, .candidate = null, .decision = null };
    return .{
        .query = query,
        .candidate = candidateFor(bank, job.event_id, m.index, m.distance),
        .decision = decisionFor(job, m.index),
    };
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
