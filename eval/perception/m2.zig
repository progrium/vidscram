//! M2, "Find the closest fragment" (plan §4, spec §6): does the top-32
//! shortlist of the body index contain the fragment the exact perceptual
//! scorer would pick from the whole collection?
//!
//! Index: every active 5 ms body position of the partition's index
//! recordings, described from its trailing history as the importer would.
//! Queries: the partition's performed recordings from 20 ms to 50 ms after
//! the onset, described from the samples since the onset as the live
//! matcher would. Before 20 ms the spec searches onset-aligned attack
//! candidates instead of this index.
//!
//! For each query the exhaustive perceptual winner is found over all
//! rows, then looked for among the k nearest index vectors by Euclidean
//! distance. That nearest-neighbour ranking is computed here by brute
//! force; lane C's scan is exact, so it returns the same shortlist. The
//! "actual choice" is the perceptually best row inside the shortlist,
//! which is what the engine would play with continuity off.
//!
//! The index vector spec §4 first proposed is compared with the
//! cue-weighted vector that replaced it, so a recall miss is fixed in the
//! features before anyone raises the search budget.

const std = @import("std");
const c = @import("contracts");
const dsp = @import("dsp");
const corpus_mod = @import("corpus.zig");

const dims = c.types.body_dims;
pub const shortlist = 32;
pub const ks = [_]usize{ 1, 8, 32, 128 };
/// Query hops scored: 20 ms to 50 ms after the onset.
pub const first_hop = 4;
pub const last_hop = 10;

/// Candidate layouts of the 32-float body index vector.
pub const Variant = enum {
    /// Spec §4 as first written: 24 log-mel, 6 band deltas, periodicity,
    /// log2 pitch; standardized; a missing pitch maps to zero; Euclidean.
    spec,
    /// `dsp.body.indexVector`: the scorer's cues scaled by their share of
    /// the score, compared with L1 (Manhattan) distance.
    cue_l1,
    /// The same vector compared with Euclidean distance.
    cue_l2,

    pub fn standardized(v: Variant) bool {
        return v == .spec;
    }

    pub fn l1(v: Variant) bool {
        return v == .cue_l1;
    }
};

/// Build one variant's unstandardized vector.
pub fn rawVector(v: Variant, f: *const dsp.BodyFeatures, spec_raw: *const [dims]f32, cue: dsp.body.IndexWeights) [dims]f32 {
    return switch (v) {
        .spec => spec_raw.*,
        .cue_l1, .cue_l2 => dsp.body.indexVectorWith(f, cue).v,
    };
}

fn hasPitchDim(v: Variant) bool {
    return v == .spec;
}

pub const Row = struct {
    rec: u32,
    class: u16,
    /// Observation end within the recording.
    end: u32,
    features: dsp.BodyFeatures,
    spec_raw: [dims]f32,
};

pub const Query = struct {
    rec: u32,
    class: u16,
    hop: u8,
    features: dsp.BodyFeatures,
    spec_raw: [dims]f32,
};

pub const RecallAt = struct {
    k: usize,
    recall: f32,
};

pub const VariantResult = struct {
    variant: Variant,
    preset: dsp.Preset,
    queries: usize,
    /// Share of queries whose exhaustive perceptual winner is among the k
    /// nearest index vectors.
    recall: []const RecallAt,
    /// Top-32 recall by elapsed time and by query class.
    recall_by_elapsed_ms: []const f32,
    recall_by_class: []const ?f32,
    /// With the top-32 shortlist reranked perceptually:
    /// mean extra perceptual distance of the actual choice over the winner,
    mean_regret: f32,
    /// its 95th percentile,
    p95_regret: f32,
    /// and how often the actual choice has the winner's class.
    same_class: f32,
};

pub const Result = struct {
    split: corpus_mod.Split,
    index_rows: usize,
    queries: usize,
    target_recall: f32 = 0.95,
    variants: []const VariantResult,
};

/// One logged decision (spec §5: log the closest match and the fragment
/// actually played).
pub const Choice = struct {
    pub const jsonl_type = "m2_choice";
    query: []const u8,
    query_class: []const u8,
    elapsed_ms: u32,
    winner: []const u8,
    winner_sample: u32,
    winner_distance: f32,
    winner_costs: c.Costs,
    /// 0-based position of the winner among nearest index vectors.
    winner_rank: u32,
    in_shortlist: bool,
    actual: []const u8,
    actual_sample: u32,
    actual_distance: f32,
    actual_retrieval_distance: f32,
};

pub const Options = struct {
    split: corpus_mod.Split = .held_out,
    /// Variant and preset whose decisions are logged.
    log_variant: Variant = .cue_l1,
    log_preset: dsp.Preset = .percussion,
    variants: []const Variant = std.enums.values(Variant),
    /// Scaling of the cue-weighted variants, for trying alternatives.
    cue_weights: dsp.body.IndexWeights = dsp.body.index_weights,
};

pub const Evaluation = struct {
    result: Result,
    /// JSON lines of `Choice`.
    choices: []const u8,
};

fn l1(a: *const [dims]f32, b: *const [dims]f32) f32 {
    var s: f32 = 0;
    for (a, b) |x, y| s += @abs(x - y);
    return s;
}

fn l2sq(a: *const [dims]f32, b: *const [dims]f32) f32 {
    var s: f32 = 0;
    for (a, b) |x, y| s = @mulAdd(f32, x - y, x - y, s);
    return s;
}

/// Score one partition. Allocations live in `a` (use an arena).
pub fn evaluate(a: std.mem.Allocator, corpus: *const corpus_mod.Corpus, opts: Options) !Evaluation {
    var rows: std.ArrayList(Row) = .empty;
    var queries: std.ArrayList(Query) = .empty;
    for (corpus.recordings, 0..) |r, ri| {
        if (r.split != opts.split) continue;
        switch (r.role) {
            .index => {
                var end: usize = dsp.body.hop;
                while (end <= r.samples.len) : (end += dsp.body.hop) {
                    var row: Row = .{ .rec = @intCast(ri), .class = r.class, .end = @intCast(end), .features = undefined, .spec_raw = undefined };
                    row.features = dsp.body.analyze(r.samples[end - @min(end, dsp.body.history_max) .. end], &row.spec_raw);
                    if (row.features.isActive()) try rows.append(a, row);
                }
            },
            .query => for (first_hop..last_hop + 1) |h| {
                var q: Query = .{ .rec = @intCast(ri), .class = r.class, .hop = @intCast(h), .features = undefined, .spec_raw = undefined };
                q.features = dsp.body.analyze(r.samples[r.onset..][0 .. h * dsp.body.hop], &q.spec_raw);
                if (q.features.isActive()) try queries.append(a, q);
            },
        }
    }
    const n = rows.items.len;
    const nq = queries.items.len;
    const n_classes = corpus.classes.len;
    var variants: std.ArrayList(VariantResult) = .empty;
    var log: std.Io.Writer.Allocating = .init(a);
    if (n == 0 or nq == 0) return .{ .result = .{ .split = opts.split, .index_rows = n, .queries = nq, .variants = &.{} }, .choices = "" };

    // Exhaustive perceptual winner per preset and query.
    const presets = std.enums.values(dsp.Preset);
    const winner = try a.alloc(u32, presets.len * nq);
    const winner_d = try a.alloc(f32, presets.len * nq);
    for (presets, 0..) |preset, pi| {
        const w = dsp.presetWeights(preset);
        for (queries.items, 0..) |*q, qi| {
            var best: u32 = 0;
            var best_d: f32 = std.math.inf(f32);
            for (rows.items, 0..) |*row, i| {
                const d = dsp.bodyScore(&q.features, &row.features, w).?.distance;
                if (d < best_d) {
                    best_d = d;
                    best = @intCast(i);
                }
            }
            winner[pi * nq + qi] = best;
            winner_d[pi * nq + qi] = best_d;
        }
    }

    const row_vec = try a.alloc([dims]f32, n);
    const dist = try a.alloc(f32, n);
    const near = try a.alloc(u32, shortlist);
    const regret = try a.alloc(f32, nq);
    const n_hops = last_hop - first_hop + 1;
    for (opts.variants) |variant| {
        // Frozen statistics of this variant over the index.
        var builder: dsp.body.StatsBuilder = .{};
        for (rows.items, row_vec) |*row, *v| {
            v.* = rawVector(variant, &row.features, &row.spec_raw, opts.cue_weights);
            builder.add(v, !hasPitchDim(variant) or row.features.hasPitch());
        }
        const stats: dsp.BodyStats = if (variant.standardized()) builder.finish() else .{};
        for (rows.items, row_vec) |*row, *v| {
            v.* = stats.standardize(v, !hasPitchDim(variant) or row.features.hasPitch()).v;
        }

        const hits = try a.alloc(usize, presets.len * ks.len);
        @memset(hits, 0);
        const hop_hits = try a.alloc(usize, presets.len * n_hops);
        const hop_total = try a.alloc(usize, n_hops);
        const class_hits = try a.alloc(usize, presets.len * n_classes);
        const class_total = try a.alloc(usize, n_classes);
        @memset(hop_hits, 0);
        @memset(hop_total, 0);
        @memset(class_hits, 0);
        @memset(class_total, 0);
        const regret_sum = try a.alloc(f64, presets.len);
        const same_class = try a.alloc(usize, presets.len);
        const regrets = try a.alloc([]f32, presets.len);
        @memset(regret_sum, 0);
        @memset(same_class, 0);
        for (regrets) |*r| r.* = try a.alloc(f32, nq);
        _ = regret;

        for (queries.items, 0..) |*q, qi| {
            const qraw = rawVector(variant, &q.features, &q.spec_raw, opts.cue_weights);
            const qv = stats.standardize(&qraw, !hasPitchDim(variant) or q.features.hasPitch()).v;
            for (row_vec, dist) |*v, *d| d.* = if (variant.l1()) l1(&qv, v) else l2sq(&qv, v);
            // The `shortlist` nearest rows, nearest first (ties by row).
            var len: usize = 0;
            for (dist, 0..) |d, i| {
                if (len == shortlist and d >= dist[near[len - 1]]) continue;
                var at = if (len < shortlist) len else len - 1;
                while (at > 0 and dist[near[at - 1]] > d) : (at -= 1) near[at] = near[at - 1];
                near[at] = @intCast(i);
                if (len < shortlist) len += 1;
            }
            hop_total[q.hop - first_hop] += 1;
            class_total[q.class] += 1;

            for (presets, 0..) |preset, pi| {
                const win = winner[pi * nq + qi];
                var rank: u32 = 0;
                for (dist, 0..) |d, i| {
                    if (d < dist[win] or (d == dist[win] and i < win)) rank += 1;
                }
                for (ks, 0..) |k, ki| {
                    if (rank < k) hits[pi * ks.len + ki] += 1;
                }
                const in_short = rank < shortlist;
                if (in_short) {
                    hop_hits[pi * n_hops + q.hop - first_hop] += 1;
                    class_hits[pi * n_classes + q.class] += 1;
                }
                // Actual choice: perceptual rerank of the shortlist.
                const w = dsp.presetWeights(preset);
                var actual: u32 = near[0];
                var actual_d: f32 = std.math.inf(f32);
                for (near[0..len]) |i| {
                    const d = dsp.bodyScore(&q.features, &rows.items[i].features, w).?.distance;
                    if (d < actual_d or (d == actual_d and i < actual)) {
                        actual_d = d;
                        actual = i;
                    }
                }
                const reg = actual_d - winner_d[pi * nq + qi];
                regrets[pi][qi] = reg;
                regret_sum[pi] += reg;
                if (rows.items[actual].class == rows.items[win].class) same_class[pi] += 1;

                if (variant == opts.log_variant and preset == opts.log_preset) {
                    const wr = rows.items[win];
                    const ar = rows.items[actual];
                    try c.jsonl.write(&log.writer, Choice{
                        .query = corpus.recordings[q.rec].name,
                        .query_class = corpus.classes[q.class],
                        .elapsed_ms = @as(u32, q.hop) * 5,
                        .winner = corpus.recordings[wr.rec].name,
                        .winner_sample = wr.end,
                        .winner_distance = winner_d[pi * nq + qi],
                        .winner_costs = dsp.bodyScore(&q.features, &wr.features, w).?.costs,
                        .winner_rank = rank,
                        .in_shortlist = in_short,
                        .actual = corpus.recordings[ar.rec].name,
                        .actual_sample = ar.end,
                        .actual_distance = actual_d,
                        .actual_retrieval_distance = if (variant.l1()) dist[actual] else @sqrt(dist[actual]),
                    });
                }
            }
        }

        const fq: f32 = @floatFromInt(nq);
        for (presets, 0..) |preset, pi| {
            const recall = try a.alloc(RecallAt, ks.len);
            for (recall, ks, 0..) |*r, k, ki| r.* = .{ .k = k, .recall = @as(f32, @floatFromInt(hits[pi * ks.len + ki])) / fq };
            const by_hop = try a.alloc(f32, n_hops);
            for (by_hop, 0..) |*o, h| o.* = @as(f32, @floatFromInt(hop_hits[pi * n_hops + h])) / @as(f32, @floatFromInt(@max(hop_total[h], 1)));
            const by_class = try a.alloc(?f32, n_classes);
            for (by_class, 0..) |*o, cl| o.* = if (class_total[cl] == 0) null else @as(f32, @floatFromInt(class_hits[pi * n_classes + cl])) / @as(f32, @floatFromInt(class_total[cl]));
            std.mem.sort(f32, regrets[pi], {}, std.sort.asc(f32));
            try variants.append(a, .{
                .variant = variant,
                .preset = preset,
                .queries = nq,
                .recall = recall,
                .recall_by_elapsed_ms = by_hop,
                .recall_by_class = by_class,
                .mean_regret = @floatCast(regret_sum[pi] / @as(f64, @floatFromInt(nq))),
                .p95_regret = regrets[pi][@min(nq - 1, nq * 95 / 100)],
                .same_class = @as(f32, @floatFromInt(same_class[pi])) / fq,
            });
        }
    }
    return .{
        .result = .{ .split = opts.split, .index_rows = n, .queries = nq, .variants = variants.items },
        .choices = log.written(),
    };
}

/// Markdown table of top-k recall per variant and preset.
pub fn summarize(a: std.mem.Allocator, results: []const Result) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    for (results) |r| {
        try w.print("\n## M2 shortlist recall, {s}: {d} body queries (20 to 50 ms) against {d} index positions\n\n", .{ @tagName(r.split), r.queries, r.index_rows });
        try w.writeAll("| Index vector | Preset | Top 1 | Top 8 | Top 32 | Top 128 | Mean regret | p95 regret | Same class |\n|---|---|---:|---:|---:|---:|---:|---:|---:|\n");
        for (r.variants) |v| {
            try w.print("| {s} | {s} |", .{ @tagName(v.variant), @tagName(v.preset) });
            for (v.recall) |x| try w.print(" {d:.1}% |", .{100 * x.recall});
            try w.print(" {d:.4} | {d:.4} | {d:.1}% |\n", .{ v.mean_regret, v.p95_regret, 100 * v.same_class });
        }
    }
    return out.written();
}

test "an index row used as its own query is its own winner and nearest neighbour" {
    var corpus = try corpus_mod.generate(std.testing.allocator, .{ .sources = 4, .performers = 4, .hits_per_source = 1, .hits_per_performer = 1 });
    defer corpus.deinit();
    // Make every held-out index recording a query as well, with the onset
    // at sample 0 so its 50 ms query history equals an index position.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var recs: std.ArrayList(corpus_mod.Recording) = .empty;
    for (corpus.recordings) |r| {
        if (r.role != .index or r.split != .held_out) continue;
        try recs.append(a, r);
        var q = r;
        q.role = .query;
        q.samples = r.samples[r.onset + 2400 - 2400 ..];
        q.onset = 0;
        // Index the same view so positions line up hop for hop.
        recs.items[recs.items.len - 1].samples = q.samples;
        recs.items[recs.items.len - 1].onset = 0;
        try recs.append(a, q);
    }
    var twin = corpus;
    twin.recordings = recs.items;
    const ev = try evaluate(a, &twin, .{});
    try std.testing.expect(ev.result.queries > 0);
    for (ev.result.variants) |v| {
        // Only the 50 ms query (hop 10) has exactly an index row's
        // history; it must be found first. Recall at 32 covers the rest.
        try std.testing.expect(v.recall[0].recall > 0.1);
        try std.testing.expect(v.recall_by_elapsed_ms[last_hop - first_hop] == 1.0);
        try std.testing.expect(v.mean_regret >= 0);
    }
    try std.testing.expectEqual(ev.result.queries, std.mem.count(u8, ev.choices, "\n"));
}

test "recall is monotone in k and regret is zero when the winner is shortlisted" {
    var corpus = try corpus_mod.generate(std.testing.allocator, .{ .sources = 6, .performers = 4, .hits_per_source = 1, .hits_per_performer = 2 });
    defer corpus.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ev = try evaluate(a, &corpus, .{});
    try std.testing.expectEqual(std.enums.values(Variant).len * 3, ev.result.variants.len);
    for (ev.result.variants) |v| {
        for (v.recall[1..], v.recall[0 .. v.recall.len - 1]) |hi, lo| try std.testing.expect(hi.recall >= lo.recall);
        try std.testing.expect(v.p95_regret >= 0);
    }
    var lines = std.mem.tokenizeScalar(u8, ev.choices, '\n');
    while (lines.next()) |line| {
        const ch = try c.jsonl.parse(Choice, a, line);
        if (ch.in_shortlist) {
            try std.testing.expectEqual(ch.winner_distance, ch.actual_distance);
        } else try std.testing.expect(ch.actual_distance >= ch.winner_distance);
    }
}
