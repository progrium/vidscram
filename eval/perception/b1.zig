//! Spike B1, "How soon can we hear enough?" (plan §3).
//!
//! For one partition of a labeled corpus this scores every query against
//! every index recording, with both the perceptual scorer and the log-mel
//! baseline:
//!
//!   * first-hit choice from 3.5, 6 and 10 ms attack prefixes;
//!   * body choice every 5 ms up to 50 ms, onset-aligned on both sides;
//!   * how often the choice changes between the attack, 5 ms and 50 ms,
//!     and whether the change fixes or breaks the class.
//!
//! Scoring is exhaustive: no shortlist, no continuity, no level term. A
//! choice is "right" when the chosen recording has the query's class.

const std = @import("std");
const c = @import("contracts");
const dsp = @import("dsp");
const corpus_mod = @import("corpus.zig");
const baseline = @import("baseline.zig");

pub const Corpus = corpus_mod.Corpus;
pub const Split = corpus_mod.Split;

/// Attack prefixes compared: 3.5, 6 and 10 ms.
pub const prefixes = [_]usize{ 168, 288, 480 };
pub const default_prefix = 0;
/// Body hops scored after the onset: 5 ms to 50 ms.
pub const n_hops = 10;
const dims = c.types.body_dims;

pub const Scorer = enum { perceptual, logmel };
const n_scorers = 2;

/// Everything the scorers need from one recording at one onset.
pub const Prepared = struct {
    /// Index into `Corpus.recordings`.
    rec: u32,
    class: u16,
    /// Onset used for analysis (the labeled onset plus any jitter).
    onset: usize,
    attack: [prefixes.len]dsp.AttackFeatures,
    logmel: [prefixes.len]baseline.AttackLogMel,
    body: [n_hops]dsp.BodyFeatures,
    raw: [n_hops][dims]f32,
    vec: [n_hops][dims]f32,
};

pub fn prepare(samples: []const f32, onset: usize, rec: u32, class: u16) Prepared {
    var p: Prepared = undefined;
    p.rec = rec;
    p.class = class;
    p.onset = onset;
    const noise = dsp.attack.noiseEstimate(samples[onset - @min(onset, 256) .. onset]);
    for (prefixes, 0..) |n, i| {
        p.attack[i] = dsp.attack.analyze(samples[onset..][0..n], &noise);
        p.logmel[i] = baseline.attackLogMel(samples[onset..][0..n]);
    }
    for (0..n_hops) |h| {
        p.body[h] = dsp.body.analyze(samples[onset..][0 .. (h + 1) * dsp.body.hop], &p.raw[h]);
    }
    return p;
}

/// What each scorer chose for one query. Values index the partition's
/// `index` slice; null means no choice (gate closed or nothing to match).
pub const Picks = struct {
    attack: [prefixes.len][n_scorers]?u32,
    body: [n_hops][n_scorers]?u32,
};

fn pickAttack(q: *const Prepared, index: []const Prepared, pi: usize, scorer: Scorer) ?u32 {
    if (!q.attack[pi].isValid()) return null;
    var best: ?u32 = null;
    var best_d: f32 = std.math.inf(f32);
    for (index, 0..) |*cand, i| {
        if (!cand.attack[pi].isValid()) continue;
        const d = switch (scorer) {
            .perceptual => dsp.attackScore(&q.attack[pi], &cand.attack[pi]).?.distance,
            .logmel => baseline.l2(&q.logmel[pi], &cand.logmel[pi]),
        };
        if (d < best_d) {
            best_d = d;
            best = @intCast(i);
        }
    }
    return best;
}

fn pickBody(q: *const Prepared, index: []const Prepared, h: usize, scorer: Scorer, w: dsp.Weights) ?u32 {
    if (!q.body[h].isActive()) return null;
    var best: ?u32 = null;
    var best_d: f32 = std.math.inf(f32);
    for (index, 0..) |*cand, i| {
        if (!cand.body[h].isActive()) continue;
        const d = switch (scorer) {
            .perceptual => dsp.bodyScore(&q.body[h], &cand.body[h], w).?.distance,
            .logmel => baseline.l2(&q.vec[h], &cand.vec[h]),
        };
        if (d < best_d) {
            best_d = d;
            best = @intCast(i);
        }
    }
    return best;
}

pub const Accuracy = struct {
    /// Mean of the per-class recalls over classes that have queries.
    balanced: f32,
    /// Recall per class, null for a class without queries.
    recall: []const ?f32,
    queries: usize,
    /// Queries with no choice; they count as wrong.
    no_pick: usize,
};

pub const AttackRow = struct {
    prefix_samples: usize,
    prefix_ms: f32,
    /// Extra input-to-output delay if this prefix replaced the 3.5 ms default.
    added_latency_ms: f32,
    perceptual: Accuracy,
    logmel: Accuracy,
    /// Fraction of queries where the two scorers chose different recordings.
    scorers_disagree: f32,
};

pub const BodyRow = struct {
    elapsed_ms: u32,
    perceptual: Accuracy,
    logmel: Accuracy,
};

pub const Change = struct {
    scorer: Scorer,
    from: []const u8,
    to: []const u8,
    /// Queries with a choice at both times.
    compared: usize,
    /// Fractions of `compared`.
    recording_changed: f32,
    class_changed: f32,
    /// Wrong class early, right class late.
    improved: f32,
    /// Right class early, wrong class late.
    worsened: f32,
};

pub const PartitionResult = struct {
    split: Split,
    onset_jitter_samples: usize,
    index_recordings: usize,
    queries: usize,
    queries_per_class: []const usize,
    attack: []const AttackRow,
    body: []const BodyRow,
    changes: []const Change,
};

pub const Evaluation = struct {
    result: PartitionResult,
    index: []const Prepared,
    queries: []const Prepared,
    picks: []const Picks,
    stats: dsp.BodyStats,
};

pub const Options = struct {
    split: Split = .held_out,
    /// Query onsets are moved by a uniform draw in ±this many samples, to
    /// stand in for a live onset detector's error.
    onset_jitter: usize = 0,
    seed: u64 = 0xB1,
    preset: dsp.Preset = .percussion,
};

fn accuracy(a: std.mem.Allocator, n_classes: usize, queries: []const Prepared, index: []const Prepared, picks: []const ?u32) !Accuracy {
    const right = try a.alloc(usize, n_classes);
    const total = try a.alloc(usize, n_classes);
    defer a.free(right);
    defer a.free(total);
    @memset(right, 0);
    @memset(total, 0);
    var no_pick: usize = 0;
    for (queries, picks) |q, pick| {
        total[q.class] += 1;
        if (pick) |i| {
            if (index[i].class == q.class) right[q.class] += 1;
        } else no_pick += 1;
    }
    const recall = try a.alloc(?f32, n_classes);
    var sum: f32 = 0;
    var present: f32 = 0;
    for (recall, right, total) |*r, ok, n| {
        if (n == 0) {
            r.* = null;
            continue;
        }
        r.* = @as(f32, @floatFromInt(ok)) / @as(f32, @floatFromInt(n));
        sum += r.*.?;
        present += 1;
    }
    return .{ .balanced = if (present > 0) sum / present else 0, .recall = recall, .queries = queries.len, .no_pick = no_pick };
}

fn change(scorer: Scorer, from: []const u8, queries: []const Prepared, index: []const Prepared, early: []const ?u32, late: []const ?u32) Change {
    var n: f32 = 0;
    var rec: f32 = 0;
    var class: f32 = 0;
    var improved: f32 = 0;
    var worsened: f32 = 0;
    for (queries, early, late) |q, e, l| {
        const ei = e orelse continue;
        const li = l orelse continue;
        n += 1;
        if (ei != li) rec += 1;
        const e_ok = index[ei].class == q.class;
        const l_ok = index[li].class == q.class;
        if (index[ei].class != index[li].class) class += 1;
        if (!e_ok and l_ok) improved += 1;
        if (e_ok and !l_ok) worsened += 1;
    }
    const d = @max(n, 1);
    return .{
        .scorer = scorer,
        .from = from,
        .to = "50 ms body",
        .compared = @intFromFloat(n),
        .recording_changed = rec / d,
        .class_changed = class / d,
        .improved = improved / d,
        .worsened = worsened / d,
    };
}

/// Score one partition. Everything returned lives in `a` (use an arena).
pub fn evaluate(a: std.mem.Allocator, corpus: *const Corpus, opts: Options) !Evaluation {
    var index: std.ArrayList(Prepared) = .empty;
    var queries: std.ArrayList(Prepared) = .empty;
    var rng = c.SplitMix64.init(opts.seed ^ @backingInt(opts.split));
    for (corpus.recordings, 0..) |r, ri| {
        if (r.split != opts.split) continue;
        std.debug.assert(r.onset + corpus_mod.min_tail <= r.samples.len);
        switch (r.role) {
            .index => try index.append(a, prepare(r.samples, r.onset, @intCast(ri), r.class)),
            .query => {
                var onset = r.onset;
                if (opts.onset_jitter > 0) {
                    const span = 2 * opts.onset_jitter + 1;
                    const shift = rng.next() % span; // 0 ..= 2·jitter
                    onset = (onset + shift) -| opts.onset_jitter;
                    onset = @min(onset, r.samples.len - dsp.body.history_max);
                }
                try queries.append(a, prepare(r.samples, onset, @intCast(ri), r.class));
            },
        }
    }

    // Frozen collection statistics, then standardized index vectors.
    var builder: dsp.body.StatsBuilder = .{};
    for (index.items) |*p| for (0..n_hops) |h| {
        if (p.body[h].isActive()) builder.add(&p.raw[h], p.body[h].hasPitch());
    };
    const stats = builder.finish();
    for ([_][]Prepared{ index.items, queries.items }) |list| for (list) |*p| for (0..n_hops) |h| {
        p.vec[h] = stats.standardize(&p.raw[h], p.body[h].hasPitch()).v;
    };

    const w = dsp.presetWeights(opts.preset);
    const picks = try a.alloc(Picks, queries.items.len);
    for (queries.items, picks) |*q, *pk| {
        for (std.enums.values(Scorer), 0..) |scorer, si| {
            for (0..prefixes.len) |pi| pk.attack[pi][si] = pickAttack(q, index.items, pi, scorer);
            var held: ?u32 = null;
            for (0..n_hops) |h| {
                // A hop with nothing to match keeps the previous choice.
                if (pickBody(q, index.items, h, scorer, w)) |i| held = i;
                pk.body[h][si] = held;
            }
        }
    }

    const n_classes = corpus.classes.len;
    const per_class = try a.alloc(usize, n_classes);
    @memset(per_class, 0);
    for (queries.items) |q| per_class[q.class] += 1;

    const column = try a.alloc(?u32, picks.len);
    const column2 = try a.alloc(?u32, picks.len);
    const acc = struct {
        fn attack(al: std.mem.Allocator, nc: usize, qs: []const Prepared, ix: []const Prepared, pks: []const Picks, col: []?u32, pi: usize, si: usize) !Accuracy {
            for (pks, col) |pk, *o| o.* = pk.attack[pi][si];
            return accuracy(al, nc, qs, ix, col);
        }
        fn body(al: std.mem.Allocator, nc: usize, qs: []const Prepared, ix: []const Prepared, pks: []const Picks, col: []?u32, h: usize, si: usize) !Accuracy {
            for (pks, col) |pk, *o| o.* = pk.body[h][si];
            return accuracy(al, nc, qs, ix, col);
        }
    };

    const attack_rows = try a.alloc(AttackRow, prefixes.len);
    for (attack_rows, prefixes, 0..) |*row, n, pi| {
        var disagree: f32 = 0;
        for (picks) |pk| {
            if (pk.attack[pi][0] != pk.attack[pi][1]) disagree += 1;
        }
        row.* = .{
            .prefix_samples = n,
            .prefix_ms = @as(f32, @floatFromInt(n)) * 1000.0 / c.sample_rate,
            .added_latency_ms = @as(f32, @floatFromInt(n - prefixes[default_prefix])) * 1000.0 / c.sample_rate,
            .perceptual = try acc.attack(a, n_classes, queries.items, index.items, picks, column, pi, 0),
            .logmel = try acc.attack(a, n_classes, queries.items, index.items, picks, column, pi, 1),
            .scorers_disagree = disagree / @as(f32, @floatFromInt(@max(picks.len, 1))),
        };
    }
    const body_rows = try a.alloc(BodyRow, n_hops);
    for (body_rows, 0..) |*row, h| row.* = .{
        .elapsed_ms = @intCast((h + 1) * 5),
        .perceptual = try acc.body(a, n_classes, queries.items, index.items, picks, column, h, 0),
        .logmel = try acc.body(a, n_classes, queries.items, index.items, picks, column, h, 1),
    };
    const changes = try a.alloc(Change, 2 * n_scorers);
    for (std.enums.values(Scorer), 0..) |scorer, si| {
        for (picks, column, column2) |pk, *late, *early| {
            late.* = pk.body[n_hops - 1][si];
            early.* = pk.attack[default_prefix][si];
        }
        changes[2 * si] = change(scorer, "3.5 ms attack", queries.items, index.items, column2, column);
        for (picks, column2) |pk, *early| early.* = pk.body[0][si];
        changes[2 * si + 1] = change(scorer, "5 ms body", queries.items, index.items, column2, column);
    }

    return .{
        .result = .{
            .split = opts.split,
            .onset_jitter_samples = opts.onset_jitter,
            .index_recordings = index.items.len,
            .queries = queries.items.len,
            .queries_per_class = per_class,
            .attack = attack_rows,
            .body = body_rows,
            .changes = changes,
        },
        .index = index.items,
        .queries = queries.items,
        .picks = picks,
        .stats = stats,
    };
}

// ---------------------------------------------------------------------------
// Cost of the shared extractor and scorer (wall clock).

fn percentiles(name: []const u8, ns: []f64) c.run_report.Percentiles {
    std.mem.sort(f64, ns, {}, std.sort.asc(f64));
    const at = struct {
        fn f(v: []const f64, q: f64) f64 {
            return v[@min(v.len - 1, @as(usize, @intFromFloat(q * @as(f64, @floatFromInt(v.len)))))];
        }
    }.f;
    return .{ .name = name, .clock = .wall, .count = ns.len, .p50 = at(ns, 0.50), .p95 = at(ns, 0.95), .p99 = at(ns, 0.99), .max = ns[ns.len - 1] };
}

/// Time the descriptors and scorers on one generated hit. Each sample is
/// the mean of a small batch, in nanoseconds per call.
pub fn measureCost(a: std.mem.Allocator, io: std.Io, rounds: usize) ![]c.run_report.Percentiles {
    var corpus = try corpus_mod.generate(a, .{ .sources = 2, .performers = 2, .hits_per_source = 1, .hits_per_performer = 1 });
    defer corpus.deinit();
    const x = corpus.recordings[0].samples;
    const y = corpus.recordings[corpus.recordings.len - 1].samples;
    const on = corpus.recordings[0].onset;
    const pa = prepare(x, on, 0, 0);
    const pb = prepare(y, on, 0, 0);
    const w = dsp.presetWeights(.percussion);

    const Case = enum { attack_features, body_features, attack_score, body_score };
    const out = try a.alloc(c.run_report.Percentiles, std.enums.values(Case).len);
    for (std.enums.values(Case), out) |case, *o| {
        const batch: usize = switch (case) {
            .attack_features, .body_features => 4,
            .attack_score, .body_score => 256,
        };
        const ns = try a.alloc(f64, rounds);
        for (ns) |*slot| {
            const start = std.Io.Timestamp.now(io, .awake);
            for (0..batch) |k| switch (case) {
                .attack_features => std.mem.doNotOptimizeAway(dsp.attackVector(x[on + k ..][0..168], x[on + k - 256 .. on + k])),
                .body_features => {
                    var raw: [dims]f32 = undefined;
                    std.mem.doNotOptimizeAway(dsp.body.analyze(x[on + k ..][0..dsp.body.history_max], &raw));
                    std.mem.doNotOptimizeAway(raw);
                },
                .attack_score => std.mem.doNotOptimizeAway(dsp.attackScore(&pa.attack[k % prefixes.len], &pb.attack[k % prefixes.len])),
                .body_score => std.mem.doNotOptimizeAway(dsp.bodyScore(&pa.body[k % n_hops], &pb.body[k % n_hops], w)),
            };
            const elapsed = start.untilNow(io, .awake).toNanoseconds();
            slot.* = @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(batch));
        }
        o.* = percentiles(switch (case) {
            .attack_features => "attack_features_ns_per_call",
            .body_features => "body_features_ns_per_hop",
            .attack_score => "attack_score_ns_per_candidate",
            .body_score => "body_score_ns_per_candidate",
        }, ns);
    }
    return out;
}

// ---------------------------------------------------------------------------

test "generated plumbing: both scorers beat chance and identical sounds match themselves" {
    var corpus = try corpus_mod.generate(std.testing.allocator, .{ .sources = 8, .performers = 6, .hits_per_source = 2, .hits_per_performer = 3 });
    defer corpus.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ev = try evaluate(arena.allocator(), &corpus, .{ .split = .held_out });
    const r = ev.result;
    try std.testing.expectEqual(@as(usize, 24), r.index_recordings);
    try std.testing.expectEqual(@as(usize, 27), r.queries);
    try std.testing.expectEqual(@as(usize, 3), r.attack.len);
    try std.testing.expectEqual(@as(usize, 10), r.body.len);
    try std.testing.expectEqual(@as(f32, 0), r.attack[0].added_latency_ms);
    try std.testing.expectApproxEqAbs(@as(f32, 6.5), r.attack[2].added_latency_ms, 1e-3);
    // Three classes: chance is one third.
    for (r.attack) |row| {
        try std.testing.expect(row.perceptual.balanced > 0.5);
        try std.testing.expect(row.logmel.balanced > 0.5);
    }
    try std.testing.expect(r.body[n_hops - 1].perceptual.balanced > 0.5);

    // An index recording used as a query must choose itself everywhere.
    for (ev.index, 0..) |*p, i| {
        for (std.enums.values(Scorer)) |s| {
            for (0..prefixes.len) |pi| try std.testing.expectEqual(@as(?u32, @intCast(i)), pickAttack(p, ev.index, pi, s));
            if (p.body[3].isActive()) try std.testing.expectEqual(@as(?u32, @intCast(i)), pickBody(p, ev.index, 3, s, dsp.presetWeights(.percussion)));
        }
    }
}

test "jitter moves query onsets within bounds and results are reproducible" {
    var corpus = try corpus_mod.generate(std.testing.allocator, .{ .sources = 4, .performers = 4, .hits_per_source = 1, .hits_per_performer = 2 });
    defer corpus.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = try evaluate(arena.allocator(), &corpus, .{ .onset_jitter = 24 });
    const b = try evaluate(arena.allocator(), &corpus, .{ .onset_jitter = 24 });
    var moved = false;
    for (a.queries, b.queries) |qa, qb| {
        const labeled = corpus.recordings[qa.rec].onset;
        try std.testing.expect(qa.onset + 24 >= labeled and qa.onset <= labeled + 24);
        try std.testing.expectEqual(qa.onset, qb.onset);
        if (qa.onset != labeled) moved = true;
    }
    try std.testing.expect(moved);
    for (a.picks, b.picks) |pa, pb| try std.testing.expectEqual(pa, pb);
}

test "cost measurement reports every stage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cost = try measureCost(arena.allocator(), std.testing.io, 8);
    try std.testing.expectEqual(@as(usize, 4), cost.len);
    for (cost) |p| try std.testing.expect(p.p50 > 0 and p.clock == .wall);
}
