//! Exact nearest-neighbour scans: Search(kind, vector, active groups, k,
//! deadline) into caller-owned storage (spec §4).
//!
//! Two kernels return identical results:
//!
//!   * `searchRowMajor` scans a contiguous row-major copy of the vectors
//!     with scalar code. It is the reference.
//!   * `search` scans the blocked index (index.zig) with `@Vector` SIMD,
//!     skips blocks whose source groups are all inactive and checks the
//!     deadline every `deadline_check_rows` rows.
//!
//! Metric: L1 for attacks, L2 for bodies (spec §4). Bodies are ranked by
//! squared L2 and `retrieval_distance` is its square root. Ties break by
//! fragment ID, so the ranking is a total order (candidate.rank).
//!
//! Neither kernel allocates, locks or does I/O, so both may run on the
//! search worker without a heap.

const std = @import("std");
const c = @import("contracts");
const idx = @import("index.zig");
const Index = idx.Index;
const Block = idx.Block;
const block_rows = idx.block_rows;

/// Most candidates one call can return (spec §6 asks for 32).
pub const max_k = 256;

/// Rows scanned between deadline checks. 4096 rows of 32 floats take a
/// few microseconds, which bounds the overshoot of a missed deadline.
pub const deadline_check_rows = 4096;
const deadline_check_blocks = deadline_check_rows / block_rows;

/// A caller-supplied clock check, so the kernel stays free of I/O and of
/// any particular time source. The engine maps the query's sample
/// deadline onto its own clock; benchmarks use the wall clock.
pub const Deadline = struct {
    ctx: ?*anyopaque = null,
    expiredFn: ?*const fn (ctx: ?*anyopaque) bool = null,

    pub const none: Deadline = .{};

    pub fn expired(self: Deadline) bool {
        const f = self.expiredFn orelse return false;
        return f(self.ctx);
    }
};

pub const Result = struct {
    /// Candidates written to `out[0..len]`, best first.
    len: usize,
    /// False when the deadline expired first: the result is the best of
    /// the rows scanned so far, and the renderer may fall back.
    complete: bool,
    /// Rows whose distance was computed (skipped blocks excluded).
    rows_scanned: usize,
    /// Rows among those whose distance was abandoned after a partial sum
    /// proved they cannot enter the top k.
    rows_pruned: usize = 0,
};

pub const Metric = enum { l1, l2sq };

pub fn metricOf(kind: c.Kind) Metric {
    return switch (kind) {
        .attack => .l1,
        .body => .l2sq,
    };
}

/// Inputs shared by every kernel.
pub const Request = struct {
    event_id: c.EventId = 0,
    vector: []const f32,
    active_groups: c.GroupMask = .all,
    k: usize,
    deadline: Deadline = .none,
};

pub const Error = error{ WrongDims, BadK };

fn check(index: *const Index, req: Request, out: []c.Candidate) Error!usize {
    if (req.vector.len != index.dims) return error.WrongDims;
    if (req.k == 0 or req.k > max_k or req.k > out.len) return error.BadK;
    return req.k;
}

/// Running best-k list kept sorted in the caller's buffer.
const TopK = struct {
    out: []c.Candidate,
    len: usize = 0,
    k: usize,
    index: *const Index,
    event_id: c.EventId,

    /// Distance a new row must not exceed to enter the list.
    fn threshold(self: *const TopK) f32 {
        return if (self.len < self.k) std.math.inf(f32) else self.out[self.k - 1].retrieval_distance;
    }

    fn offer(self: *TopK, row: usize, d: f32) void {
        const info = self.index.rows[row];
        if (self.len == self.k and !c.candidate.rank(d, info.fragment_id, self.out[self.k - 1].retrieval_distance, self.out[self.k - 1].fragment_id))
            return;
        var i = if (self.len < self.k) self.len else self.k - 1;
        while (i > 0 and c.candidate.rank(d, info.fragment_id, self.out[i - 1].retrieval_distance, self.out[i - 1].fragment_id)) : (i -= 1) {
            self.out[i] = self.out[i - 1];
        }
        self.out[i] = .{
            .event_id = self.event_id,
            .fragment_id = info.fragment_id,
            .source_id = info.source_id,
            .kind = self.index.kind,
            .source_sample = info.source_sample,
            .retrieval_distance = d,
        };
        if (self.len < self.k) self.len += 1;
    }

    /// Convert ranking distances to reported distances. Squared L2 →
    /// L2 is monotonic, but can merge two distances into a tie, so the
    /// list is re-sorted with the contract order afterwards.
    fn finish(self: *TopK, metric: Metric) void {
        const list = self.out[0..self.len];
        if (metric == .l2sq) {
            for (list) |*cand| cand.retrieval_distance = @sqrt(cand.retrieval_distance);
            std.sort.insertion(c.Candidate, list, {}, c.Candidate.retrievalLessThan);
        }
    }
};

/// Distance between two vectors, summed in dimension order with a fused
/// multiply-add per L2 term. Every kernel reproduces this exactly, so all
/// kernels agree bitwise on every CPU.
pub fn distance(metric: Metric, a: []const f32, b: []const f32) f32 {
    var s: f32 = 0;
    for (a, b) |x, y| {
        const diff = x - y;
        s = switch (metric) {
            .l1 => s + @abs(diff),
            .l2sq => @mulAdd(f32, diff, diff, s),
        };
    }
    return s;
}

/// Reported distance (L1, or L2 after the square root).
pub fn reportedDistance(kind: c.Kind, a: []const f32, b: []const f32) f32 {
    return switch (metricOf(kind)) {
        .l1 => distance(.l1, a, b),
        .l2sq => @sqrt(distance(.l2sq, a, b)),
    };
}

// ---------------------------------------------------------------------------
// SIMD kernel over the blocked index.

/// Exact top-k by SIMD scan. Writes `out[0..result.len]`.
pub fn search(index: *const Index, req: Request, out: []c.Candidate) Error!Result {
    _ = try check(index, req, out);
    return switch (index.kind) {
        .attack => scanBlocked(c.types.attack_dims, .l1, index, req, out),
        .body => scanBlocked(c.types.body_dims, .l2sq, index, req, out),
    };
}

fn scanBlocked(comptime dims: usize, comptime metric: Metric, index: *const Index, req: Request, out: []c.Candidate) Result {
    std.debug.assert(index.dims == dims);
    var q: [dims]Block = undefined;
    inline for (0..dims) |d| q[d] = @splat(req.vector[d]);

    var top: TopK = .{ .out = out, .k = req.k, .index = index, .event_id = req.event_id };
    const active = req.active_groups.bits;
    var scanned: usize = 0;
    var pruned: usize = 0;
    var complete = true;
    var thr: Block = @splat(std.math.inf(f32));
    const nblocks = index.blocks();
    const vectors = index.vectors;

    var b: usize = 0;
    while (b < nblocks) : (b += 1) {
        if (b % deadline_check_blocks == 0 and b != 0 and req.deadline.expired()) {
            complete = false;
            break;
        }
        const groups = index.block_groups[b];
        if (groups & active == 0) continue;
        const base = b * dims * block_rows;
        scanned += block_rows;
        const dist = blockDistances(dims, metric, vectors[base..][0 .. dims * block_rows], &q, thr) orelse {
            pruned += block_rows;
            continue;
        };
        // NaN padding and every row farther than the current k-th compare
        // false here, so most blocks end after one vector compare.
        if (!@reduce(.Or, dist <= thr)) continue;
        const mixed = groups & ~active != 0;
        const ds: [block_rows]f32 = dist;
        for (ds, 0..) |d, lane| {
            if (!(d <= top.threshold())) continue;
            const row = b * block_rows + lane;
            if (row >= index.len) break;
            if (mixed and (active >> @intCast(index.rows[row].group)) & 1 == 0) continue;
            top.offer(row, d);
        }
        thr = @splat(top.threshold());
    }
    scanned = @min(scanned, index.len);
    top.finish(metric);
    return .{ .len = top.len, .complete = complete, .rows_scanned = scanned, .rows_pruned = @min(pruned, scanned) };
}

/// Dimensions summed between pruning checks.
pub const prune_dims = 8;

/// Distances of one block's rows, or null once every lane's partial sum
/// already exceeds `thr`. Every term is non-negative, so a partial sum is
/// a lower bound on the full distance and pruning never drops a row that
/// could enter the top k. Dimension-major blocks mean the pruned tail is
/// never loaded. Rows are still summed in dimension order, so surviving
/// distances are bitwise identical to `distance`.
inline fn blockDistances(comptime dims: usize, comptime metric: Metric, v: *const [dims * block_rows]f32, q: *const [dims]Block, thr: Block) ?Block {
    var acc: Block = @splat(0);
    inline for (0..dims) |d| {
        const x: Block = v[d * block_rows ..][0..block_rows].*;
        const diff = x - q[d];
        acc = switch (metric) {
            .l1 => acc + @abs(diff),
            .l2sq => @mulAdd(Block, diff, diff, acc),
        };
        if (d % prune_dims == prune_dims - 1 and d != dims - 1) {
            if (!@reduce(.Or, acc <= thr)) return null;
        }
    }
    return acc;
}

// ---------------------------------------------------------------------------
// Scalar reference over a contiguous row-major copy.

/// Contiguous row-major vectors (`len * dims` floats) sharing an index's
/// row table. Reference and baseline for the benchmark; the engine uses
/// the blocked index.
pub const RowMajor = struct {
    index: *const Index,
    vectors: []f32,

    pub fn init(gpa: std.mem.Allocator, index: *const Index) !RowMajor {
        const v = try gpa.alloc(f32, @as(usize, index.len) * index.dims);
        for (0..index.len) |r| {
            for (0..index.dims) |d| v[r * index.dims + d] = index.at(r, d);
        }
        return .{ .index = index, .vectors = v };
    }

    pub fn deinit(self: *RowMajor, gpa: std.mem.Allocator) void {
        gpa.free(self.vectors);
        self.* = undefined;
    }
};

/// Exact top-k by scalar scan of contiguous rows. Same results as `search`.
pub fn searchRowMajor(rm: *const RowMajor, req: Request, out: []c.Candidate) Error!Result {
    const index = rm.index;
    _ = try check(index, req, out);
    const metric = metricOf(index.kind);
    const dims = index.dims;
    var top: TopK = .{ .out = out, .k = req.k, .index = index, .event_id = req.event_id };
    var scanned: usize = 0;
    var complete = true;
    for (0..index.len) |r| {
        if (r % deadline_check_rows == 0 and r != 0 and req.deadline.expired()) {
            complete = false;
            break;
        }
        if (!req.active_groups.has(@intCast(index.rows[r].group))) continue;
        const d = distance(metric, rm.vectors[r * dims ..][0..dims], req.vector);
        scanned += 1;
        if (d <= top.threshold()) top.offer(r, d);
    }
    top.finish(metric);
    return .{ .len = top.len, .complete = complete, .rows_scanned = scanned };
}

/// Score one known row, e.g. the current source advanced by one hop
/// (spec §6), without scanning.
pub fn scoreRow(index: *const Index, row: u32, req: Request) c.Candidate {
    var buf: [c.types.max_dims]f32 = undefined;
    for (0..index.dims) |d| buf[d] = index.at(row, d);
    const info = index.rows[row];
    return .{
        .event_id = req.event_id,
        .fragment_id = info.fragment_id,
        .source_id = info.source_id,
        .kind = index.kind,
        .source_sample = info.source_sample,
        .retrieval_distance = reportedDistance(index.kind, buf[0..index.dims], req.vector),
    };
}
