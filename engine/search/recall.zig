//! Recall of the exhaustive perceptual winner in the retrieval shortlist
//! (plan §3 C1, spec §6: target ≥95% in the top 32 on held-out queries).
//!
//! The scorer is a parameter so perception (B) can plug in its exact
//! scorer for M2. Offline only: it scores every row for every query.

const std = @import("std");
const c = @import("contracts");
const Index = @import("index.zig").Index;
const scan = @import("scan.zig");

pub const Recall = struct {
    hits: usize = 0,
    total: usize = 0,
    /// Queries whose winner was already first in the shortlist.
    top1: usize = 0,

    pub fn rate(self: Recall) f64 {
        if (self.total == 0) return 0;
        return @as(f64, @floatFromInt(self.hits)) / @as(f64, @floatFromInt(self.total));
    }
};

/// For each query (`queries` holds `n * dims` floats), find the row the
/// scorer ranks first among active rows (ties by fragment ID), then check
/// whether `search` returns it in the top `k`. `scorer` needs
/// `score(row, stored, query) f32`.
pub fn winnerRecall(
    index: *const Index,
    queries: []const f32,
    k: usize,
    active: c.GroupMask,
    scorer: anytype,
    out: []c.Candidate,
) !Recall {
    const dims = index.dims;
    var r: Recall = .{};
    var stored: [c.types.max_dims]f32 = undefined;
    var qi: usize = 0;
    while (qi * dims < queries.len) : (qi += 1) {
        const q = queries[qi * dims ..][0..dims];
        var best_row: ?usize = null;
        var best: f32 = 0;
        for (0..index.len) |row| {
            if (!active.has(@intCast(index.rows[row].group))) continue;
            for (0..dims) |d| stored[d] = index.at(row, d);
            const s = scorer.score(row, stored[0..dims], q);
            if (best_row == null or c.candidate.rank(s, index.rows[row].fragment_id, best, index.rows[best_row.?].fragment_id)) {
                best_row = row;
                best = s;
            }
        }
        const winner = best_row orelse continue;
        const res = try scan.search(index, .{ .vector = q, .k = k, .active_groups = active }, out);
        r.total += 1;
        const id = index.rows[winner].fragment_id.value;
        for (out[0..res.len], 0..) |cand, i| {
            if (cand.fragment_id.value == id) {
                r.hits += 1;
                if (i == 0) r.top1 += 1;
                break;
            }
        }
    }
    return r;
}
