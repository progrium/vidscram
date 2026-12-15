//! Retrieval (lane C): Search(kind, vector, active groups, k, deadline)
//! into caller-owned storage. Exact scan; see bench/search and
//! reports/search/C1.md for why no approximate index is needed yet.
//!
//!   var coll = try Collection.build(gpa, fragments, manifest.sources);
//!   var out: [64]Candidate = undefined; // scratchLen: 2k for the default f16 path
//!   const res = try coll.search(.body, .{ .vector = v, .k = 32, .active_groups = q.active_groups, .deadline = dl }, &out);
//!   // out[0..res.len] best first; res.complete is false after a deadline.
//!
//! Owner: lane C. Imports shared types from `contracts` only.

const std = @import("std");
pub const contracts = @import("contracts");
const c = contracts;

pub const index = @import("index.zig");
pub const scan = @import("scan.zig");
pub const recall = @import("recall.zig");
pub const synthetic = @import("synthetic.zig");

pub const Index = index.Index;
pub const Deadline = scan.Deadline;
pub const Request = scan.Request;
pub const Result = scan.Result;
pub const max_k = scan.max_k;
pub const scratchLen = scan.scratchLen;

/// One immutable generation: an attack index and a body index, each its
/// own search space (spec §4).
pub const Collection = struct {
    attack: Index,
    body: Index,

    pub fn build(gpa: std.mem.Allocator, fragments: []const c.Fragment, sources: []const c.Source) index.BuildError!Collection {
        var attack = try Index.build(gpa, .attack, fragments, sources);
        errdefer attack.deinit(gpa);
        const body = try Index.build(gpa, .body, fragments, sources);
        return .{ .attack = attack, .body = body };
    }

    pub fn deinit(self: *Collection, gpa: std.mem.Allocator) void {
        self.attack.deinit(gpa);
        self.body.deinit(gpa);
        self.* = undefined;
    }

    pub fn get(self: *const Collection, kind: c.Kind) *const Index {
        return switch (kind) {
            .attack => &self.attack,
            .body => &self.body,
        };
    }

    pub fn bytes(self: *const Collection) usize {
        return self.attack.bytes() + self.body.bytes();
    }

    /// Search(kind, vector, active groups, k, deadline) → `out[0..len]`.
    pub fn search(self: *const Collection, kind: c.Kind, req: Request, out: []c.Candidate) scan.Error!Result {
        return scan.search(self.get(kind), req, out);
    }

    /// Search for a contract `Query`. The caller turns `q.deadline` (an
    /// engine sample) into a `Deadline` on its own clock.
    pub fn searchQuery(self: *const Collection, q: *const c.Query, k: usize, deadline: Deadline, out: []c.Candidate) scan.Error!Result {
        return self.search(q.kind, .{
            .event_id = q.event_id,
            .vector = q.vector.slice(),
            .active_groups = q.active_groups,
            .k = k,
            .deadline = deadline,
        }, out);
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const fixture = @import("fixture");

test {
    testing.refAllDecls(@This());
}

test "tiny fixture: top-1 attack equals the fixture's exact nearest" {
    const gpa = testing.allocator;
    const tiny = fixture.tiny;
    var hashes: [tiny.sources.len][32]u8 = undefined;
    var sources: [tiny.sources.len]c.Source = undefined;
    for (tiny.sources, &hashes, &sources, 0..) |s, *h, *src, i| {
        h.* = @splat(@intCast(i + 1));
        src.* = .{ .source_id = s.id, .group = @intCast(i), .path = "", .hash = "", .pcm_start = 0, .pcm_end = 1, .time_base = .{ .num = 1, .den = 1 }, .audio_pts_origin = 0, .video_pts_origin = 0 };
    }
    const frags = try tiny.fragments(gpa, &hashes);
    defer gpa.free(frags);
    var coll = try Collection.build(gpa, frags, &sources);
    defer coll.deinit(gpa);

    var out: [8]c.Candidate = undefined;
    for (tiny.queries()) |q| {
        const res = try coll.searchQuery(&q, 4, .none, &out);
        try testing.expect(res.complete);
        try testing.expect(res.len >= 1);
        const want = tiny.nearestAttack(frags, q);
        try testing.expectEqual(want.fragment_id.value, out[0].fragment_id.value);
        try testing.expectEqual(q.event_id, out[0].event_id);
        try testing.expectEqual(scan.reportedDistance(.attack, want.vector.slice(), q.vector.slice()), out[0].retrieval_distance);
    }
}

fn smallCorpus() !synthetic.Corpus {
    // 13 sources × 97 rows: not a multiple of the block size, so the last
    // block carries padding.
    return synthetic.generate(testing.allocator, .{ .seed = 7, .sources = 13, .groups = 5, .body_per_source = 97, .attacks_per_source = 61 });
}

/// Independent oracle: score every row, sort, take k.
fn bruteForce(gpa: std.mem.Allocator, ix: *const Index, req: Request) ![]c.Candidate {
    var all: std.ArrayList(c.Candidate) = .empty;
    errdefer all.deinit(gpa);
    var v: [c.types.max_dims]f32 = undefined;
    for (ix.rows, 0..) |row, r| {
        if (!req.active_groups.has(@intCast(row.group))) continue;
        for (0..ix.dims) |d| v[d] = ix.at(r, d);
        try all.append(gpa, .{
            .event_id = req.event_id,
            .fragment_id = row.fragment_id,
            .source_id = row.source_id,
            .kind = ix.kind,
            .source_sample = row.source_sample,
            .retrieval_distance = scan.distance(scan.metricOf(ix.kind), v[0..ix.dims], req.vector),
        });
    }
    std.mem.sort(c.Candidate, all.items, {}, c.Candidate.retrievalLessThan);
    all.shrinkRetainingCapacity(@min(req.k, all.items.len));
    if (scan.metricOf(ix.kind) == .l2sq) {
        for (all.items) |*cand| cand.retrieval_distance = @sqrt(cand.retrieval_distance);
        std.sort.insertion(c.Candidate, all.items, {}, c.Candidate.retrievalLessThan);
    }
    return all.toOwnedSlice(gpa);
}

test "SIMD scans, scalar reference and brute force agree bitwise" {
    const gpa = testing.allocator;
    var corpus = try smallCorpus();
    defer corpus.deinit(gpa);
    var coll = try Collection.build(gpa, corpus.fragments, corpus.sources);
    defer coll.deinit(gpa);

    const masks = [_]u64{ ~@as(u64, 0), 0b1, 0b10110, 0 };
    const ks = [_]usize{ 1, 7, 32, 200 };
    var a: [max_k]c.Candidate = undefined;
    var b: [max_k]c.Candidate = undefined;
    var h: [2 * max_k]c.Candidate = undefined;
    for ([_]c.Kind{ .attack, .body }) |kind| {
        const ix = coll.get(kind);
        const qs = try synthetic.queries(gpa, corpus, kind, 24, 99);
        defer gpa.free(qs);
        const dims = kind.dims();
        for (0..qs.len / dims) |qi| {
            for (masks) |m| for (ks) |k| {
                var req: Request = .{ .event_id = qi, .vector = qs[qi * dims ..][0..dims], .k = k, .active_groups = .{ .bits = m }, .precision = .f32 };
                const ra = try scan.search(ix, req, &a);
                const rb = try scan.searchRowMajor(ix, req, &b);
                req.precision = .f16_rerank;
                const rh = try scan.search(ix, req, &h);
                const want = try bruteForce(gpa, ix, req);
                defer gpa.free(want);
                try testing.expect(ra.complete and rb.complete);
                try testing.expectEqual(want.len, ra.len);
                try testing.expectEqual(want.len, rb.len);
                // On this corpus f16 rounding never pushes a true top-k
                // row out of the 2k shortlist, so the rerank is exact too.
                try testing.expectEqual(want.len, rh.len);
                for (want, a[0..ra.len], b[0..rb.len], h[0..rh.len]) |w, x, y, z| {
                    try testing.expect(w.eql(x));
                    try testing.expect(w.eql(y));
                    try testing.expect(w.eql(z));
                    try testing.expect(req.active_groups.has(@intCast(ix.rows[ix.rowAt(x.source_id, x.source_sample).?].group)));
                }
            };
        }
    }
}

test "ties break by fragment ID" {
    const gpa = testing.allocator;
    const src = [_]c.Source{.{ .source_id = 0, .path = "", .hash = "", .pcm_start = 0, .pcm_end = 1, .time_base = .{ .num = 1, .den = 1 }, .audio_pts_origin = 0, .video_pts_origin = 0 }};
    var frags: [40]c.Fragment = undefined;
    const v: [12]f32 = @splat(0.5);
    for (&frags, 0..) |*f, i| {
        // IDs descend with row order so row order cannot fake the result.
        f.* = .{ .fragment_id = .{ .value = 1000 - i }, .source_id = 0, .kind = .attack, .source_sample = @intCast(i), .vector = .init(&v) };
    }
    var ix = try Index.build(gpa, .attack, &frags, &src);
    defer ix.deinit(gpa);
    var out: [10]c.Candidate = undefined;
    const res = try scan.search(&ix, .{ .vector = &v, .k = 5 }, &out);
    try testing.expectEqual(@as(usize, 5), res.len);
    for (out[0..5], 0..) |cand, i| try testing.expectEqual(@as(u64, 961 + i), cand.fragment_id.value);
}

const CountDown = struct {
    left: usize,
    fn expired(ctx: ?*anyopaque) bool {
        const self: *CountDown = @ptrCast(@alignCast(ctx.?));
        if (self.left == 0) return true;
        self.left -= 1;
        return false;
    }
};

test "an expired deadline returns the best of the rows scanned so far" {
    const gpa = testing.allocator;
    var corpus = try synthetic.generate(gpa, .{ .seed = 3, .sources = 20, .body_per_source = 600, .attacks_per_source = 0 });
    defer corpus.deinit(gpa);
    var ix = try Index.build(gpa, .body, corpus.fragments, corpus.sources);
    defer ix.deinit(gpa);
    const qs = try synthetic.queries(gpa, corpus, .body, 1, 5);
    defer gpa.free(qs);

    var cd: CountDown = .{ .left = 1 };
    var out: [32]c.Candidate = undefined;
    const res = try scan.search(&ix, .{ .vector = qs, .k = 32, .precision = .f32, .deadline = .{ .ctx = &cd, .expiredFn = CountDown.expired } }, &out);
    try testing.expect(!res.complete);
    try testing.expectEqual(@as(usize, 2 * scan.deadline_check_rows), res.rows_scanned);

    // Same answer as a complete search over just those rows.
    var prefix = try Index.build(gpa, .body, corpus.fragments[0 .. 2 * scan.deadline_check_rows], corpus.sources);
    defer prefix.deinit(gpa);
    var want: [32]c.Candidate = undefined;
    const full = try scan.search(&prefix, .{ .vector = qs, .k = 32, .precision = .f32 }, &want);
    try testing.expect(full.complete);
    for (want[0..full.len], out[0..res.len]) |w, x| try testing.expect(w.eql(x));
}

test "continuation lookup scores the same distance as the scan" {
    const gpa = testing.allocator;
    var corpus = try smallCorpus();
    defer corpus.deinit(gpa);
    var coll = try Collection.build(gpa, corpus.fragments, corpus.sources);
    defer coll.deinit(gpa);
    const qs = try synthetic.queries(gpa, corpus, .body, 1, 11);
    defer gpa.free(qs);
    var out: [16]c.Candidate = undefined;
    const res = try coll.search(.body, .{ .vector = qs, .k = 8 }, &out);
    for (out[0..res.len]) |cand| {
        const row = coll.body.rowAt(cand.source_id, cand.source_sample).?;
        try testing.expect(cand.eql(scan.scoreRow(&coll.body, row, .{ .vector = qs, .k = 1 })));
    }
    try testing.expectEqual(@as(?u32, null), coll.body.rowAt(0, 1));
    try testing.expectEqual(@as(?u32, null), coll.body.rowAt(999, 240));
}

const zero32: [32]f32 = @splat(0);
const zero12: [12]f32 = @splat(0);

test "build rejects bad input" {
    const gpa = testing.allocator;
    const src = [_]c.Source{.{ .source_id = 0, .path = "", .hash = "", .pcm_start = 0, .pcm_end = 1, .time_base = .{ .num = 1, .den = 1 }, .audio_pts_origin = 0, .video_pts_origin = 0 }};
    var v: [12]f32 = @splat(0);
    const f: c.Fragment = .{ .fragment_id = .{ .value = 1 }, .source_id = 0, .kind = .attack, .source_sample = 0, .vector = .init(&v) };
    var bad = f;
    bad.source_id = 9;
    try testing.expectError(error.UnknownSource, Index.build(gpa, .attack, &.{bad}, &src));
    bad = f;
    bad.vector.len = 11;
    try testing.expectError(error.WrongDims, Index.build(gpa, .attack, &.{bad}, &src));
    v[3] = std.math.nan(f32);
    bad = f;
    bad.vector = .init(&v);
    try testing.expectError(error.NonFiniteVector, Index.build(gpa, .attack, &.{bad}, &src));
    try testing.expectError(error.DuplicateFragment, Index.build(gpa, .attack, &.{ f, f }, &src));

    var ix = try Index.build(gpa, .attack, &.{f}, &src);
    defer ix.deinit(gpa);
    var out: [2]c.Candidate = undefined;
    try testing.expectError(error.WrongDims, scan.search(&ix, .{ .vector = &zero32, .k = 1 }, &out));
    try testing.expectError(error.BadK, scan.search(&ix, .{ .vector = &zero12, .k = 3, .precision = .f32 }, &out));
    try testing.expectError(error.BadK, scan.search(&ix, .{ .vector = &zero12, .k = 2 }, &out));
    _ = try scan.search(&ix, .{ .vector = &zero12, .k = 1 }, &out);
    try testing.expectError(error.BadK, scan.search(&ix, .{ .vector = &zero12, .k = 0 }, &out));
}

test "empty index returns nothing" {
    const gpa = testing.allocator;
    var ix = try Index.build(gpa, .body, &.{}, &.{});
    defer ix.deinit(gpa);
    var out: [2]c.Candidate = undefined;
    const res = try scan.search(&ix, .{ .vector = &zero32, .k = 1 }, &out);
    try testing.expectEqual(@as(usize, 0), res.len);
    try testing.expect(res.complete);
}

test "recall harness: the retrieval metric as scorer is always recalled first" {
    const gpa = testing.allocator;
    var corpus = try smallCorpus();
    defer corpus.deinit(gpa);
    var coll = try Collection.build(gpa, corpus.fragments, corpus.sources);
    defer coll.deinit(gpa);
    const qs = try synthetic.queries(gpa, corpus, .body, 10, 12);
    defer gpa.free(qs);
    const Self = struct {
        pub fn score(_: @This(), _: usize, stored: []const f32, q: []const f32) f32 {
            return scan.distance(.l1, stored, q);
        }
    };
    var out: [64]c.Candidate = undefined;
    const r = try recall.winnerRecall(&coll.body, qs, 32, .all, Self{}, &out);
    try testing.expectEqual(@as(usize, 10), r.total);
    try testing.expectEqual(@as(usize, 10), r.top1);

    var proxy = try synthetic.ProxyPerceptual.init(gpa, coll.body.len, 32, 1, 0.3);
    defer proxy.deinit(gpa);
    const p = try recall.winnerRecall(&coll.body, qs, 32, .all, proxy, &out);
    try testing.expectEqual(@as(usize, 10), p.total);
}

test "values outside f16 range fall back to the f32 scan" {
    const gpa = testing.allocator;
    const src = [_]c.Source{.{ .source_id = 0, .path = "", .hash = "", .pcm_start = 0, .pcm_end = 1, .time_base = .{ .num = 1, .den = 1 }, .audio_pts_origin = 0, .video_pts_origin = 0 }};
    var big: [12]f32 = @splat(0);
    big[0] = 1e6;
    const small: [12]f32 = @splat(0.25);
    const frags = [_]c.Fragment{
        .{ .fragment_id = .{ .value = 1 }, .source_id = 0, .kind = .attack, .source_sample = 0, .vector = .init(&big) },
        .{ .fragment_id = .{ .value = 2 }, .source_id = 0, .kind = .attack, .source_sample = 1, .vector = .init(&small) },
    };
    var ix = try Index.build(gpa, .attack, &frags, &src);
    defer ix.deinit(gpa);
    try testing.expect(!ix.half_ok);
    var out: [4]c.Candidate = undefined;
    const res = try scan.search(&ix, .{ .vector = &big, .k = 2 }, &out);
    try testing.expectEqual(@as(usize, 2), res.len);
    try testing.expectEqual(@as(u64, 1), out[0].fragment_id.value);
    try testing.expectEqual(@as(f32, 0), out[0].retrieval_distance);
}
