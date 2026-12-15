//! M2 · Find the closest fragment (plan §4): retrieval on perception's
//! real body descriptors, measured against perception's exhaustive scorer.
//!
//! Collection: the ten-minute "long" fixture (10 sources × 60 s), one
//! body position per 5 ms hop, described by `dsp.body.analyze` and
//! standardized with frozen collection statistics, exactly as import will.
//! Queries: held-out windows of the long performance (gain 0.5–1 and a
//! noise floor), each with a known true source and cursor.
//!
//! For every query and preset it reports whether the exhaustive
//! perceptual winner (`dsp.bodyScore` over every active position) is in
//! the retrieval top k, and how often the retrieval top 1, the exhaustive
//! winner and the reranked shortlist land within ±10 ms of the truth.
//! Generated sounds verify plumbing only; real-corpus numbers stay
//! unverified (plan §3).

const std = @import("std");
const c = @import("contracts");
const search = @import("search");
const dsp = @import("dsp");
const fixture = @import("fixture");
const long = fixture.long;

const hop: usize = @intCast(c.types.body_hop);
const tolerance: c.Sample = 480; // ±10 ms
const query_count = 400;
const ks = [_]usize{ 32, 64, 128, 256 };

pub const Corpus = struct {
    sources: [long.source_count]c.Source,
    fragments: []c.Fragment,
    /// Perceptual features per fragment (same order).
    features: []dsp.BodyFeatures,
    stats: dsp.BodyStats,
    inactive: usize,

    pub fn deinit(self: *Corpus, gpa: std.mem.Allocator) void {
        gpa.free(self.fragments);
        gpa.free(self.features);
        self.* = undefined;
    }
};

fn toFloat(gpa: std.mem.Allocator, s: []const i16) ![]f32 {
    const out = try gpa.alloc(f32, s.len);
    for (s, out) |x, *o| o.* = dsp.fromI16(x);
    return out;
}

/// Describe every hop of every long-fixture source.
pub fn buildCorpus(gpa: std.mem.Allocator) !Corpus {
    var raws: std.ArrayList([c.types.body_dims]f32) = .empty;
    defer raws.deinit(gpa);
    var pitch: std.ArrayList(bool) = .empty;
    defer pitch.deinit(gpa);
    var feats: std.ArrayList(dsp.BodyFeatures) = .empty;
    errdefer feats.deinit(gpa);
    var where: std.ArrayList(struct { c.SourceId, c.Sample }) = .empty;
    defer where.deinit(gpa);
    var hashes: [long.source_count][32]u8 = undefined;

    var corpus: Corpus = undefined;
    var builder: dsp.body.StatsBuilder = .{};
    var inactive: usize = 0;
    for (0..long.source_count) |i| {
        const id: c.SourceId = @intCast(i);
        const s16 = try long.sourceSamples(gpa, id);
        defer gpa.free(s16);
        std.crypto.hash.sha2.Sha256.hash(std.mem.sliceAsBytes(s16), &hashes[i], .{});
        const x = try toFloat(gpa, s16);
        defer gpa.free(x);
        corpus.sources[i] = .{
            .source_id = id,
            .group = @intCast(i),
            .path = "",
            .hash = "",
            .pcm_start = @as(c.Sample, @intCast(i)) * long.source_len,
            .pcm_end = @as(c.Sample, @intCast(i + 1)) * long.source_len,
            .time_base = .{ .num = 1, .den = 1000 },
            .audio_pts_origin = 0,
            .video_pts_origin = 0,
        };
        // Body fragments point at the end of their observation window and
        // need one hop of audio after it.
        var end: usize = hop;
        while (end + hop <= x.len) : (end += hop) {
            var raw: [c.types.body_dims]f32 = undefined;
            const f = dsp.body.analyze(x[0..end], &raw);
            if (!f.isActive()) {
                inactive += 1;
                continue;
            }
            builder.add(&raw, f.hasPitch());
            try raws.append(gpa, raw);
            try pitch.append(gpa, f.hasPitch());
            try feats.append(gpa, f);
            try where.append(gpa, .{ id, @intCast(end) });
        }
    }
    corpus.stats = builder.finish();
    const frags = try gpa.alloc(c.Fragment, raws.items.len);
    for (frags, raws.items, pitch.items, where.items, 0..) |*fr, *raw, p, w, i| {
        fr.* = .{
            .fragment_id = .derive(hashes[w[0]], w[1], c.collection.feature_version, .body),
            .source_id = w[0],
            .kind = .body,
            .source_sample = w[1],
            .features_ref = @intCast(i),
            .vector = corpus.stats.standardize(raw, p),
        };
    }
    corpus.fragments = frags;
    corpus.features = try feats.toOwnedSlice(gpa);
    corpus.inactive = inactive;
    return corpus;
}

/// Experiment (not a contract change): a 32-float vector laid out so that
/// distances follow `bodyScore`'s cue terms instead of log-mel energies.
/// Each group is scaled by its share of the score under mid-range
/// weights (timbre 0.37, dynamics 0.23, texture 0.22, pitch 0.18).
pub fn perceptualVector(f: *const dsp.BodyFeatures) c.Vector {
    var v: [c.types.body_dims]f32 = @splat(0);
    const wt: f32 = 0.37;
    const wd: f32 = 0.23;
    const wx: f32 = 0.22;
    const wp: f32 = 0.18;
    for (0..dsp.body.n_erb) |i| v[i] = wt * 0.75 * 0.5 * f.erb[i];
    v[24] = wt * 0.25 * f.centroid;
    const hops: f32 = @floatFromInt(@max(f.hops, 1));
    for (0..2) |j| {
        v[25 + j] = wd * f.rms[j] / (2 * hops);
        v[27 + j] = wd * f.high[j] / (2 * hops);
    }
    v[29] = wx * 0.5 * f.periodicity;
    v[30] = wx * 0.5 * f.flatness;
    v[31] = if (f.hasPitch()) wp * f.log2_pitch else 0;
    return .init(&v);
}

/// Same corpus with `perceptualVector` in place of the standardized
/// log-mel vector.
pub fn withPerceptualVectors(gpa: std.mem.Allocator, corpus: *const Corpus) ![]c.Fragment {
    const out = try gpa.dupe(c.Fragment, corpus.fragments);
    for (out, corpus.features) |*fr, *f| fr.vector = perceptualVector(f);
    return out;
}

/// The long performance, bit-identical to `long.write`'s performance.wav.
fn performance(gpa: std.mem.Allocator) ![]f32 {
    const truth = long.truthTable();
    var srcs: [long.source_count][]i16 = undefined;
    for (&srcs, 0..) |*s, i| s.* = try long.sourceSamples(gpa, @intCast(i));
    defer for (srcs) |s| gpa.free(s);
    const perf = try gpa.alloc(f32, @intCast(long.perf_len));
    var noise = c.SplitMix64.init(long.seed ^ 0x3000);
    for (truth) |t| {
        const src = srcs[t.source_id][@intCast(t.source_sample)..][0..@intCast(t.len)];
        for (perf[@intCast(t.perf_start)..][0..@intCast(t.len)], src) |*o, x| {
            const v = @as(f64, @floatFromInt(x)) / 32767.0 * t.gain + 0.001 * noise.signed();
            o.* = dsp.fromI16(fixture.tiny.quantize(v));
        }
    }
    return perf;
}

pub const Query = struct {
    vector: c.Vector,
    perceptual: c.Vector,
    features: dsp.BodyFeatures,
    source_id: c.SourceId,
    /// True source position at the end of the query window.
    cursor: c.Sample,
};

/// Hop-aligned windows whose whole history lies inside one excerpt.
pub fn queries(gpa: std.mem.Allocator, stats: *const dsp.BodyStats) ![]Query {
    const perf = try performance(gpa);
    defer gpa.free(perf);
    const truth = long.truthTable();
    var out: std.ArrayList(Query) = .empty;
    errdefer out.deinit(gpa);
    var rng = c.SplitMix64.init(long.seed ^ 0xC2);
    const hops_per_excerpt: u64 = @intCast(@divExact(long.excerpt_len, c.types.body_hop));
    const min_hop: u64 = dsp.body.history_max / hop;
    while (out.items.len < query_count) {
        const t = truth[rng.next() % truth.len];
        const h = min_hop + rng.next() % (hops_per_excerpt - min_hop);
        const off: c.Sample = @intCast(h * hop);
        const end: usize = @intCast(t.perf_start + off);
        var raw: [c.types.body_dims]f32 = undefined;
        const f = dsp.body.analyze(perf[0..end], &raw);
        if (!f.isActive()) continue;
        try out.append(gpa, .{
            .vector = stats.standardize(&raw, f.hasPitch()),
            .perceptual = perceptualVector(&f),
            .features = f,
            .source_id = t.source_id,
            .cursor = t.source_sample + off,
        });
    }
    return out.toOwnedSlice(gpa);
}

fn nearTruth(q: Query, source_id: c.SourceId, source_sample: c.Sample) bool {
    return source_id == q.source_id and @abs(source_sample - q.cursor) <= tolerance;
}

pub const PresetResult = struct {
    preset: dsp.Preset,
    /// Queries with a scorable exhaustive winner.
    total: usize = 0,
    /// Exhaustive winner inside the retrieval top k, per `ks`.
    recall: [ks.len]usize = @splat(0),
    winner_true: usize = 0,
    rerank_true: usize = 0,
};

pub const Report = struct {
    rows: usize,
    inactive: usize,
    queries: usize,
    retrieval_top1_true: usize = 0,
    presets: [3]PresetResult = undefined,
    /// Rows abandoned early by partial-sum pruning, per query on average.
    pruned_share: f64 = 0,
};

/// Index of the active row the scorer ranks first (ties by fragment ID).
fn exhaustiveWinner(corpus: *const Corpus, q: *const dsp.BodyFeatures, w: dsp.Weights) ?usize {
    var best: ?usize = null;
    var best_d: f32 = 0;
    for (corpus.features, corpus.fragments, 0..) |*f, fr, i| {
        const s = dsp.bodyScore(q, f, w) orelse continue;
        if (best == null or c.candidate.rank(s.distance, fr.fragment_id, best_d, corpus.fragments[best.?].fragment_id)) {
            best = i;
            best_d = s.distance;
        }
    }
    return best;
}

pub const VectorKind = enum { logmel, perceptual };

pub fn run(gpa: std.mem.Allocator, corpus: *const Corpus, ix: *const search.Index, qs: []const Query, vk: VectorKind, metric: ?search.scan.Metric) !Report {
    var rep: Report = .{ .rows = ix.len, .inactive = corpus.inactive, .queries = qs.len };
    var out: [ks[ks.len - 1] * search.scan.shortlist_factor]c.Candidate = undefined;
    var pruned: usize = 0;
    var scanned: usize = 0;

    // Retrieval results do not depend on the preset: search once per query.
    const lists = try gpa.alloc([ks[ks.len - 1]]u32, qs.len);
    defer gpa.free(lists);
    const lens = try gpa.alloc(usize, qs.len);
    defer gpa.free(lens);
    for (qs, lists, lens) |q, *list, *len| {
        const qv = switch (vk) {
            .logmel => q.vector.slice(),
            .perceptual => q.perceptual.slice(),
        };
        const r32 = try search.scan.search(ix, .{ .vector = qv, .k = 32, .metric = metric }, &out);
        pruned += r32.rows_pruned;
        scanned += r32.rows_scanned;
        const res = try search.scan.search(ix, .{ .vector = qv, .k = ks[ks.len - 1], .metric = metric }, &out);
        len.* = res.len;
        // Rows are in fragment order (one kind per index).
        for (out[0..res.len], 0..) |cand, i| list[i] = ix.rowAt(cand.source_id, cand.source_sample).?;
        if (res.len > 0 and nearTruth(q, out[0].source_id, out[0].source_sample)) rep.retrieval_top1_true += 1;
    }
    rep.pruned_share = @as(f64, @floatFromInt(pruned)) / @as(f64, @floatFromInt(@max(scanned, 1)));

    for (std.enums.values(dsp.Preset), &rep.presets) |preset, *pr| {
        pr.* = .{ .preset = preset };
        const w = dsp.presetWeights(preset);
        for (qs, lists, lens) |*q, *list, len| {
            const win = exhaustiveWinner(corpus, &q.features, w) orelse continue;
            pr.total += 1;
            const wf = corpus.fragments[win];
            if (nearTruth(q.*, wf.source_id, wf.source_sample)) pr.winner_true += 1;
            for (ks, &pr.recall) |k, *hits| {
                for (list[0..@min(k, len)]) |row| {
                    if (row == win) {
                        hits.* += 1;
                        break;
                    }
                }
            }
            // Rerank the top 32 by the perceptual score (spec §6).
            var best: ?usize = null;
            var best_d: f32 = 0;
            for (list[0..@min(32, len)]) |row| {
                const s = dsp.bodyScore(&q.features, &corpus.features[row], w) orelse continue;
                if (best == null or c.candidate.rank(s.distance, corpus.fragments[row].fragment_id, best_d, corpus.fragments[best.?].fragment_id)) {
                    best = row;
                    best_d = s.distance;
                }
            }
            if (best) |b| {
                if (nearTruth(q.*, corpus.fragments[b].source_id, corpus.fragments[b].source_sample)) pr.rerank_true += 1;
            }
        }
    }
    return rep;
}

pub fn pct(n: usize, d: usize) f64 {
    return if (d == 0) 0 else 100 * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(d));
}

pub fn print(w: *std.Io.Writer, rep: Report) !void {
    try w.print("M2 on the long fixture: {d} active body rows ({d} silent hops skipped), {d} held-out performance queries\n", .{ rep.rows, rep.inactive, rep.queries });
    try w.print("retrieval top-1 within ±10 ms of the truth: {d:.1}%; partial-sum pruning skipped {d:.1}% of rows (k=32)\n", .{ pct(rep.retrieval_top1_true, rep.queries), 100 * rep.pruned_share });
    try w.print("{s:<11} {s:>6} {s:>8} {s:>8} {s:>8} {s:>8} {s:>12} {s:>12}\n", .{ "preset", "scored", "win@32", "win@64", "win@128", "win@256", "winner true", "rerank true" });
    for (rep.presets) |p| {
        try w.print("{s:<11} {d:>6} {d:>7.1}% {d:>7.1}% {d:>7.1}% {d:>7.1}% {d:>11.1}% {d:>11.1}%\n", .{
            @tagName(p.preset),          p.total,
            pct(p.recall[0], p.total),   pct(p.recall[1], p.total),
            pct(p.recall[2], p.total),   pct(p.recall[3], p.total),
            pct(p.winner_true, p.total), pct(p.rerank_true, p.total),
        });
    }
}
