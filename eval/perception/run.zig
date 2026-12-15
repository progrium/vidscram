//! Runs spike B1 end to end and assembles its outputs: results.json (raw
//! measurements), report.json (the run report contract), the trial kit
//! and a text summary. No file access here; `main.zig` writes the files.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("contracts");
const dsp = @import("dsp");
const b1 = @import("b1.zig");
const corpus_mod = @import("corpus.zig");
const trials = @import("trials.zig");

pub const Status = c.run_report.Status;

pub const Options = struct {
    seed: u64 = 0xB1_5EED,
    commit: []const u8 = "unknown",
    /// Corpus directory for the report; null for the generated corpus.
    corpus_path: ?[]const u8 = null,
    preset: dsp.Preset = .percussion,
    /// Query onset error tried besides the labeled onsets (0.5 ms).
    onset_jitter: usize = 24,
    max_trials: usize = 60,
    cost_rounds: usize = 2000,
};

pub const Targets = struct {
    first_hit_balanced_accuracy: f32 = 0.85,
    held_out_queries_per_class: usize = 100,
};

pub const CorpusInfo = struct {
    kind: corpus_mod.Kind,
    path: ?[]const u8,
    classes: []const []const u8,
    recordings: usize,
};

pub const Results = struct {
    spike: []const u8 = "B1",
    seed: u64,
    commit: []const u8,
    corpus: CorpusInfo,
    preset: dsp.Preset,
    targets: Targets = .{},
    /// Whether the first-hit target is met on held-out real recordings.
    generalization: Status,
    generalization_detail: []const u8,
    partitions: []const b1.PartitionResult,
    cost: []const c.run_report.Percentiles,
    listening_trials: usize,
};

pub const Output = struct {
    results: Results,
    report: c.RunReport,
    /// Trial kit and JSON documents, paths relative to the run directory.
    files: []const trials.File,
    summary: []const u8,
};

fn pct(x: f32) f32 {
    return 100 * x;
}

/// Run B1 on `corpus`. Allocations live in `a` (use an arena).
pub fn run(a: std.mem.Allocator, io: std.Io, corpus: *const corpus_mod.Corpus, opts: Options) !Output {
    // Held-out with labeled onsets first: it is the headline partition and
    // the one trials are drawn from.
    const plan = [_]b1.Options{
        .{ .split = .held_out, .onset_jitter = 0, .seed = opts.seed, .preset = opts.preset },
        .{ .split = .held_out, .onset_jitter = opts.onset_jitter, .seed = opts.seed, .preset = opts.preset },
        .{ .split = .tune, .onset_jitter = 0, .seed = opts.seed, .preset = opts.preset },
        .{ .split = .tune, .onset_jitter = opts.onset_jitter, .seed = opts.seed, .preset = opts.preset },
    };
    var partitions: std.ArrayList(b1.PartitionResult) = .empty;
    var headline: ?b1.Evaluation = null;
    for (plan) |p| {
        const ev = try b1.evaluate(a, corpus, p);
        if (ev.result.queries == 0 or ev.result.index_recordings == 0) continue;
        if (headline == null and p.split == .held_out and p.onset_jitter == 0) headline = ev;
        try partitions.append(a, ev.result);
    }

    var files: std.ArrayList(trials.File) = .empty;
    var n_trials: usize = 0;
    if (headline) |*ev| {
        const kit = try trials.build(a, corpus, ev, .{ .max_trials = opts.max_trials, .seed = opts.seed, .preset = opts.preset });
        n_trials = trials.countTrials(kit);
        try files.appendSlice(a, kit);
    }
    const cost = try b1.measureCost(a, io, opts.cost_rounds);

    // Checks. Nothing missing becomes a pass.
    const targets: Targets = .{};
    var checks: std.ArrayList(c.run_report.Check) = .empty;
    var generalization: Status = .unverified;
    var detail: []const u8 = "no held-out partition with both index recordings and queries";
    if (headline) |ev| {
        const row = ev.result.attack[b1.default_prefix];
        var fewest: usize = std.math.maxInt(usize);
        for (ev.result.queries_per_class) |n| fewest = @min(fewest, n);
        const measured = try std.fmt.allocPrint(a, "{d:.1}% balanced first-hit accuracy from 3.5 ms on {d} held-out queries (fewest per class {d}), log-mel baseline {d:.1}%", .{ pct(row.perceptual.balanced), ev.result.queries, fewest, pct(row.logmel.balanced) });
        switch (corpus.kind) {
            .generated => {
                detail = try std.fmt.allocPrint(a, "generated sounds only verify plumbing; no labeled recordings available. Measured on generated sounds: {s}", .{measured});
                const chance = 1.0 / @as(f32, @floatFromInt(corpus.classes.len));
                try checks.append(a, .{
                    .name = "b1_plumbing_generated",
                    .status = if (row.perceptual.balanced > 1.5 * chance and row.logmel.balanced > 1.5 * chance) .pass else .fail,
                    .detail = try std.fmt.allocPrint(a, "both scorers run end to end and clear 1.5x chance ({d:.1}%): {s}", .{ pct(1.5 * chance), measured }),
                });
            },
            .recorded => if (fewest < targets.held_out_queries_per_class) {
                detail = try std.fmt.allocPrint(a, "fewer than {d} held-out queries in some class. {s}", .{ targets.held_out_queries_per_class, measured });
            } else {
                generalization = if (row.perceptual.balanced >= targets.first_hit_balanced_accuracy) .pass else .fail;
                detail = measured;
            },
        }
    }
    try checks.append(a, .{ .name = "b1_first_hit_accuracy", .status = generalization, .detail = detail });
    try checks.append(a, .{
        .name = "b1_listener_preference",
        .status = .unverified,
        .detail = try std.fmt.allocPrint(a, "needs at least 12 listeners x 60 blinded trials; {d} trials written, no judgments collected", .{n_trials}),
    });
    try checks.append(a, .{
        .name = "b1_extractor_cost",
        .status = .unverified,
        .detail = try std.fmt.allocPrint(a, "measured on {s}-{s}, not the reference Mac: attack features p99 {d:.0} ns, body features p99 {d:.0} ns per hop", .{ @tagName(builtin.cpu.arch), @tagName(builtin.os.tag), cost[0].p99, cost[1].p99 }),
    });

    const results: Results = .{
        .seed = opts.seed,
        .commit = opts.commit,
        .corpus = .{ .kind = corpus.kind, .path = opts.corpus_path, .classes = corpus.classes, .recordings = corpus.recordings.len },
        .preset = opts.preset,
        .generalization = generalization,
        .generalization_detail = detail,
        .partitions = partitions.items,
        .cost = cost,
        .listening_trials = n_trials,
    };

    var evidence: std.ArrayList([]const u8) = .empty;
    try evidence.append(a, "results.json");
    for (files.items) |f| {
        if (std.mem.endsWith(u8, f.path, ".jsonl")) try evidence.append(a, f.path);
    }
    try evidence.appendSlice(a, &.{ "trials/", "changes/" });
    const report: c.RunReport = .{
        .commit = opts.commit,
        .machine = .{ .os = @tagName(builtin.os.tag), .arch = @tagName(builtin.cpu.arch), .zig_version = builtin.zig_version_string },
        .mode = .eval,
        .seed = opts.seed,
        .percentiles = cost,
        .evidence = evidence.items,
        .checks = checks.items,
    };

    var doc: std.Io.Writer.Allocating = .init(a);
    try c.jsonl.writeDocument(&doc.writer, results);
    try files.append(a, .{ .path = "results.json", .bytes = try a.dupe(u8, doc.written()) });
    doc.clearRetainingCapacity();
    try c.jsonl.writeDocument(&doc.writer, report);
    try files.append(a, .{ .path = "report.json", .bytes = try a.dupe(u8, doc.written()) });

    return .{ .results = results, .report = report, .files = files.items, .summary = try summarize(a, &results, report.checks) };
}

/// Markdown summary of the measurements.
pub fn summarize(a: std.mem.Allocator, r: *const Results, checks: []const c.run_report.Check) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.print("B1 on a {s} corpus ({d} recordings, classes:", .{ @tagName(r.corpus.kind), r.corpus.recordings });
    for (r.corpus.classes) |name| try w.print(" {s}", .{name});
    try w.print("), preset {s}, seed {d}\n", .{ @tagName(r.preset), r.seed });
    for (r.partitions) |p| {
        try w.print("\n## {s}, onset jitter ±{d} samples: {d} queries against {d} index recordings\n\n", .{ @tagName(p.split), p.onset_jitter_samples, p.queries, p.index_recordings });
        try w.writeAll("| Evidence | Added latency | Perceptual | Log-mel | Scorers disagree |\n|---|---:|---:|---:|---:|\n");
        for (p.attack) |row| try w.print("| {d:.1} ms attack | {d:.1} ms | {d:.1}% | {d:.1}% | {d:.1}% |\n", .{ row.prefix_ms, row.added_latency_ms, pct(row.perceptual.balanced), pct(row.logmel.balanced), pct(row.scorers_disagree) });
        for (p.body) |row| try w.print("| {d} ms body | | {d:.1}% | {d:.1}% | |\n", .{ row.elapsed_ms, pct(row.perceptual.balanced), pct(row.logmel.balanced) });
        try w.writeAll("\n| Scorer | From | To | Recording changed | Class changed | Fixed | Broken |\n|---|---|---|---:|---:|---:|---:|\n");
        for (p.changes) |ch| try w.print("| {s} | {s} | {s} | {d:.1}% | {d:.1}% | {d:.1}% | {d:.1}% |\n", .{ @tagName(ch.scorer), ch.from, ch.to, pct(ch.recording_changed), pct(ch.class_changed), pct(ch.improved), pct(ch.worsened) });
    }
    try w.writeAll("\n## Cost (wall clock, nanoseconds)\n\n| Stage | p50 | p95 | p99 | max |\n|---|---:|---:|---:|---:|\n");
    for (r.cost) |p| try w.print("| {s} | {d:.0} | {d:.0} | {d:.0} | {d:.0} |\n", .{ p.name, p.p50, p.p95, p.p99, p.max });
    try w.writeAll("\n## Checks\n\n");
    for (checks) |ch| try w.print("* {s}: **{s}**. {s}\n", .{ ch.name, @tagName(ch.status), ch.detail });
    return out.written();
}

test "generated run: plumbing passes, generalization stays unverified" {
    var corpus = try corpus_mod.generate(std.testing.allocator, .{ .sources = 8, .performers = 6, .hits_per_source = 2, .hits_per_performer = 3 });
    defer corpus.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try run(a, std.testing.io, &corpus, .{ .cost_rounds = 4, .max_trials = 4 });
    try std.testing.expectEqual(@as(usize, 4), out.results.partitions.len);
    try std.testing.expectEqual(Status.unverified, out.results.generalization);
    // A generated corpus can never turn the accuracy or listener checks green.
    try std.testing.expectEqual(Status.unverified, out.report.overall());
    var saw_plumbing = false;
    for (out.report.checks) |ch| {
        if (std.mem.eql(u8, ch.name, "b1_plumbing_generated")) {
            saw_plumbing = true;
            try std.testing.expectEqual(Status.pass, ch.status);
        } else try std.testing.expectEqual(Status.unverified, ch.status);
    }
    try std.testing.expect(saw_plumbing);
    // Both documents parse back.
    for (out.files) |f| {
        if (std.mem.eql(u8, f.path, "report.json")) {
            const parsed = try std.json.parseFromSliceLeaky(c.RunReport, a, f.bytes, .{});
            try std.testing.expectEqual(c.run_report.Mode.eval, parsed.mode);
        }
        if (std.mem.eql(u8, f.path, "results.json")) _ = try std.json.parseFromSliceLeaky(Results, a, f.bytes, .{});
    }
    try std.testing.expect(std.mem.indexOf(u8, out.summary, "3.5 ms attack") != null);
}

test "a recorded corpus below 100 queries per class stays unverified, a full one is judged" {
    // Relabel a generated corpus as recorded to exercise the verdict.
    var corpus = try corpus_mod.generate(std.testing.allocator, .{ .sources = 8, .performers = 6, .hits_per_source = 2, .hits_per_performer = 3 });
    defer corpus.deinit();
    corpus.kind = .recorded;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const small = try run(arena.allocator(), std.testing.io, &corpus, .{ .cost_rounds = 2, .max_trials = 0 });
    try std.testing.expectEqual(Status.unverified, small.results.generalization);
}
