//! `zig build bench` entry point for retrieval benchmarks (plan §3, C1).
//!
//! Question: does the vector database need an approximate index? Measures
//! exact search over 120,000 seeded body vectors (32 floats) and 120,000
//! attack vectors (12 floats):
//!
//!   * contiguous row-major scalar scan (reference) vs blocked SIMD scan
//!   * warm (index resident in cache) and cold (index flushed before
//!     every query) p50/p95/p99/max wall time
//!   * filtered queries (one of eight source groups, half of them)
//!   * the current continuation scored on its own (spec §6)
//!   * the cost of checking a real wall-clock deadline
//!   * resident memory per index
//!   * exactness (SIMD equals the scalar reference on every query) and
//!     recall of the exhaustive perceptual winner in the top 32, using a
//!     proxy scorer until perception (B) lands real features
//!
//! Prints a table. Set HACKZ_BENCH_OUT=path to also write a run report
//! (contracts/run_report.zig). Build with -Doptimize=ReleaseFast.

const std = @import("std");
const builtin = @import("builtin");
pub const contracts = @import("contracts");
pub const search = @import("search");
pub const fixture = @import("fixture");
const m2 = @import("m2.zig");

const c = contracts;
const scan = search.scan;
const Index = search.Index;

const seed: u64 = search.synthetic.c1.seed;
const k = 32;
const warm_queries = 2000;
const scalar_queries = 200;
const cold_queries = 300;
const recall_queries = 200;
/// Integrated feature + search + handoff budget (spec §3).
const budget_ns: f64 = 1_000_000;

var io_global: std.Io = undefined;

fn now() i96 {
    return std.Io.Clock.awake.now(io_global).nanoseconds;
}

const WallDeadline = struct {
    at: i96,
    fn expired(ctx: ?*anyopaque) bool {
        const self: *WallDeadline = @ptrCast(@alignCast(ctx.?));
        return now() >= self.at;
    }
};

const Stats = struct {
    count: u64,
    p50: f64,
    p95: f64,
    p99: f64,
    max: f64,
    mean: f64,

    fn of(ns: []u64) Stats {
        std.mem.sort(u64, ns, {}, std.sort.asc(u64));
        var sum: f64 = 0;
        for (ns) |x| sum += @floatFromInt(x);
        return .{
            .count = ns.len,
            .p50 = pct(ns, 0.50),
            .p95 = pct(ns, 0.95),
            .p99 = pct(ns, 0.99),
            .max = @floatFromInt(ns[ns.len - 1]),
            .mean = sum / @as(f64, @floatFromInt(ns.len)),
        };
    }

    fn pct(sorted: []const u64, p: f64) f64 {
        const n: f64 = @floatFromInt(sorted.len);
        const i: usize = @intFromFloat(@max(@ceil(p * n) - 1, 0));
        return @floatFromInt(sorted[i]);
    }
};

/// Evict a buffer from every cache level before a cold query.
fn flush(bytes: []const u8) void {
    const line = 64;
    var i: usize = 0;
    switch (builtin.cpu.arch) {
        .x86_64 => {
            while (i < bytes.len) : (i += line) asm volatile ("clflush (%[p])"
                :
                : [p] "r" (bytes.ptr + i),
                : .{ .memory = true });
            asm volatile ("mfence" ::: .{ .memory = true });
        },
        .aarch64 => {
            while (i < bytes.len) : (i += line) asm volatile ("dc civac, %[p]"
                :
                : [p] "r" (bytes.ptr + i),
                : .{ .memory = true });
            asm volatile ("dsb sy" ::: .{ .memory = true });
        },
        else => @compileError("no cache flush for this architecture"),
    }
}

fn flushIndex(ix: *const Index) void {
    flush(std.mem.sliceAsBytes(ix.vectors));
    flush(std.mem.sliceAsBytes(ix.rows));
    flush(std.mem.sliceAsBytes(ix.block_groups));
}

/// scalar: row-major f32 reference. f32_*: blocked f32 SIMD (exact).
/// f16_*: blocked f16 SIMD scan + f32 rerank of a 2k shortlist (default).
const Variant = enum {
    scalar,
    f32_warm,
    f32_cold,
    f16_warm,
    f16_cold,
    f16_deadline,
    f16_group_1of8,
    f16_group_4of8,
    continuation,
};

const Row = struct {
    kind: c.Kind,
    variant: Variant,
    stats: Stats,
    rows_scanned: f64,
    rows_pruned: f64,
};

fn runVariant(
    gpa: std.mem.Allocator,
    ix: *const Index,
    qs: []const f32,
    variant: Variant,
) !Row {
    const dims = ix.dims;
    const nq_avail = qs.len / dims;
    const n: usize = switch (variant) {
        .scalar => scalar_queries,
        .f32_cold, .f16_cold => cold_queries,
        else => warm_queries,
    };
    const ns = try gpa.alloc(u64, n);
    defer gpa.free(ns);
    var out: [k * scan.shortlist_factor]c.Candidate = undefined;
    var scanned: usize = 0;
    var pruned: usize = 0;
    var sink: f32 = 0;

    // Warm the caches and branch predictors first (except for cold runs).
    const cold = variant == .f32_cold or variant == .f16_cold;
    if (!cold) for (0..100) |i| {
        const q = qs[(i % nq_avail) * dims ..][0..dims];
        _ = try scan.search(ix, .{ .vector = q, .k = k }, &out);
    };

    for (0..n) |i| {
        const q = qs[(i % nq_avail) * dims ..][0..dims];
        var req: scan.Request = .{ .event_id = i, .vector = q, .k = k };
        var wd: WallDeadline = undefined;
        if (cold) flushIndex(ix);
        const t0 = now();
        switch (variant) {
            .scalar => {
                const r = try scan.searchRowMajor(ix, req, &out);
                scanned += r.rows_scanned;
            },
            .f32_warm, .f32_cold, .f16_warm, .f16_cold => {
                if (variant == .f32_warm or variant == .f32_cold) req.precision = .f32;
                const r = try scan.search(ix, req, &out);
                scanned += r.rows_scanned;
                pruned += r.rows_pruned;
            },
            .f16_deadline => {
                wd = .{ .at = t0 + 10 * std.time.ns_per_ms };
                req.deadline = .{ .ctx = &wd, .expiredFn = WallDeadline.expired };
                const r = try scan.search(ix, req, &out);
                std.debug.assert(r.complete);
                scanned += r.rows_scanned;
                pruned += r.rows_pruned;
            },
            .f16_group_1of8, .f16_group_4of8 => {
                req.active_groups = .{ .bits = if (variant == .f16_group_1of8) 0b1 else 0b1010_1010 };
                const r = try scan.search(ix, req, &out);
                scanned += r.rows_scanned;
                pruned += r.rows_pruned;
            },
            .continuation => {
                const row: u32 = @intCast((i * 7919) % ix.len);
                const info = ix.rows[row];
                const t_row = ix.rowAt(info.source_id, info.source_sample).?;
                out[0] = scan.scoreRow(ix, t_row, req);
                scanned += 1;
            },
        }
        const t1 = now();
        sink += out[0].retrieval_distance;
        ns[i] = @intCast(t1 - t0);
    }
    std.mem.doNotOptimizeAway(sink);
    return .{
        .kind = ix.kind,
        .variant = variant,
        .stats = Stats.of(ns),
        .rows_scanned = @as(f64, @floatFromInt(scanned)) / @as(f64, @floatFromInt(n)),
        .rows_pruned = @as(f64, @floatFromInt(pruned)) / @as(f64, @floatFromInt(n)),
    };
}

const Agreement = struct {
    /// Queries where the f32 SIMD result differs from the reference.
    f32_differs: usize = 0,
    /// Queries where the f16+rerank result differs from the reference.
    f16_differs: usize = 0,
    /// Exact top-k rows the f16 path returned, and how many it could have.
    f16_hits: usize = 0,
    f16_total: usize = 0,
    queries: usize = 0,
};

fn sameList(a: []const c.Candidate, b: []const c.Candidate) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!x.eql(y)) return false;
    return true;
}

/// Compare both SIMD paths with the scalar reference, over three group masks.
fn agreement(ix: *const Index, qs: []const f32, n: usize) !Agreement {
    var ref: [k]c.Candidate = undefined;
    var a: [k]c.Candidate = undefined;
    var h: [k * scan.shortlist_factor]c.Candidate = undefined;
    var ag: Agreement = .{ .queries = n };
    const dims = ix.dims;
    const masks = [_]u64{ ~@as(u64, 0), 0b1, 0b1010_1010 };
    for (0..n) |i| {
        const q = qs[i * dims ..][0..dims];
        var req: scan.Request = .{ .vector = q, .k = k, .active_groups = .{ .bits = masks[i % masks.len] }, .precision = .f32 };
        const rr = try scan.searchRowMajor(ix, req, &ref);
        const ra = try scan.search(ix, req, &a);
        req.precision = .f16_rerank;
        const rh = try scan.search(ix, req, &h);
        ag.f32_differs += @intFromBool(!sameList(ref[0..rr.len], a[0..ra.len]));
        ag.f16_differs += @intFromBool(!sameList(ref[0..rr.len], h[0..rh.len]));
        ag.f16_total += rr.len;
        for (ref[0..rr.len]) |x| {
            for (h[0..rh.len]) |y| {
                if (x.fragment_id.value == y.fragment_id.value) {
                    ag.f16_hits += 1;
                    break;
                }
            }
        }
    }
    return ag;
}

fn us(ns: f64) f64 {
    return ns / 1000.0;
}

pub fn main(init: std.process.Init) !void {
    io_global = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    var buf: [4096]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    const w = &fw.interface;
    defer w.flush() catch {};

    if (builtin.mode == .debug) try w.writeAll("warning: Debug build; use -Doptimize=ReleaseFast for real numbers\n");

    if (init.environ_map.get("HACKZ_BENCH")) |mode| {
        if (std.mem.eql(u8, mode, "m2")) return mainM2(init, w);
        std.debug.print("unknown HACKZ_BENCH={s} (m2)\n", .{mode});
        return error.Usage;
    }

    const t_gen = now();
    var corpus = try search.synthetic.generate(gpa, search.synthetic.c1);
    defer corpus.deinit(gpa);
    var coll = try search.Collection.build(gpa, corpus.fragments, corpus.sources);
    defer coll.deinit(gpa);
    try w.print("bench-search: {d} attack + {d} body vectors, {d} sources in 8 groups, seed 0x{x}, k={d}, block={d} rows, built in {d:.0} ms\n", .{
        coll.attack.len,                                      coll.body.len, corpus.sources.len, seed, k, search.index.block_rows,
        @as(f64, @floatFromInt(now() - t_gen)) / 1_000_000.0,
    });
    try w.print("cpu: {s} {s}, {s}\n\n", .{ @tagName(builtin.cpu.arch), builtin.cpu.model.name, @tagName(builtin.mode) });

    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(gpa);
    var ags: [2]Agreement = undefined;
    var body_recall: search.recall.Recall = .{};

    for ([_]c.Kind{ .attack, .body }, 0..) |kind, ki| {
        const ix = coll.get(kind);
        const qs = try search.synthetic.queries(gpa, corpus, kind, warm_queries, seed ^ 0xB0D7 ^ ki);
        defer gpa.free(qs);

        for (std.enums.values(Variant)) |v| try rows.append(gpa, try runVariant(gpa, ix, qs, v));
        ags[ki] = try agreement(ix, qs, 600);

        // Attack vectors are scaled so that L1 *is* the attack score
        // (spec §4-5): the perceptual winner is the L1 nearest by
        // construction. Bodies are reranked by separate perceptual
        // features; until perception lands them, a proxy scorer
        // exercises the harness.
        if (kind == .body) {
            var proxy = try search.synthetic.ProxyPerceptual.init(gpa, ix.len, ix.dims, seed ^ 0x9E5C, 0.3);
            defer proxy.deinit(gpa);
            const held_out = try search.synthetic.queries(gpa, corpus, kind, recall_queries, seed ^ 0x4E1D ^ ki);
            defer gpa.free(held_out);
            var out: [k * scan.shortlist_factor]c.Candidate = undefined;
            body_recall = try search.recall.winnerRecall(ix, held_out, k, .all, proxy, &out);
        }
    }

    // Table.
    try w.print("{s:<7} {s:<16} {s:>8} {s:>9} {s:>9} {s:>9} {s:>9} {s:>10} {s:>7}\n", .{ "kind", "variant", "queries", "p50 us", "p95 us", "p99 us", "max us", "rows/query", "pruned" });
    for (rows.items) |r| {
        try w.print("{s:<7} {s:<16} {d:>8} {d:>9.1} {d:>9.1} {d:>9.1} {d:>9.1} {d:>10.0} {d:>6.1}%\n", .{
            @tagName(r.kind), @tagName(r.variant), r.stats.count, us(r.stats.p50), us(r.stats.p95), us(r.stats.p99), us(r.stats.max), r.rows_scanned, if (r.rows_scanned > 0) 100 * r.rows_pruned / r.rows_scanned else 0,
        });
    }
    try w.print("\nmemory: attack index {d:.2} MB (f32 scan {d:.2} MB, f16 scan {d:.2} MB), body index {d:.2} MB (f32 scan {d:.2} MB, f16 scan {d:.2} MB)\n", .{
        mb(coll.attack.bytes()), mb(coll.attack.scanBytes()), mb(coll.attack.halfScanBytes()),
        mb(coll.body.bytes()),   mb(coll.body.scanBytes()),   mb(coll.body.halfScanBytes()),
    });
    for ([_]c.Kind{ .attack, .body }, ags) |kind, ag| {
        try w.print("exactness ({s}): f32 SIMD differs from reference on {d}/{d} queries; f16+rerank differs on {d}/{d}, exact top-{d} recall {d:.3}%\n", .{
            @tagName(kind), ag.f32_differs, ag.queries, ag.f16_differs, ag.queries, k, 100 * @as(f64, @floatFromInt(ag.f16_hits)) / @as(f64, @floatFromInt(ag.f16_total)),
        });
    }
    try w.print("recall (body, PROXY scorer, harness check only): perceptual winner in top {d} for {d}/{d} = {d:.1}%, first for {d}\n", .{
        k, body_recall.hits, body_recall.total, 100 * body_recall.rate(), body_recall.top1,
    });

    // Verdict for this machine. Search alone must leave room for feature
    // extraction and handoff inside the 1 ms budget.
    const body_warm = find(rows.items, .body, .f16_warm).stats;
    const body_cold = find(rows.items, .body, .f16_cold).stats;
    const attack_cold = find(rows.items, .attack, .f16_cold).stats;
    const worst_p99 = @max(body_cold.p99, attack_cold.p99, body_warm.p99);
    try w.print("\nverdict (search alone, f16+rerank, 120k rows): warm body p99 {d:.0} us, cold body p99 {d:.0} us, cold attack p99 {d:.0} us; worst = {d:.0}% of the 1 ms integrated budget: {s}\n", .{
        us(body_warm.p99),                                                                                                                                                                               us(body_cold.p99), us(attack_cold.p99), 100 * worst_p99 / budget_ns,
        if (worst_p99 < budget_ns / 2) "fits with half the budget left" else if (worst_p99 < budget_ns) "fits, under half the budget left for features and handoff" else "exceeds 1 ms on this machine",
    });
    try w.flush();

    // Optional run report.
    const out_path = init.environ_map.get("HACKZ_BENCH_OUT") orelse return;
    var pct: std.ArrayList(c.run_report.Percentiles) = .empty;
    for (rows.items) |r| try pct.append(arena, .{
        .name = try std.fmt.allocPrint(arena, "search_{s}_{s}", .{ @tagName(r.kind), @tagName(r.variant) }),
        .clock = .wall,
        .count = r.stats.count,
        .p50 = r.stats.p50,
        .p95 = r.stats.p95,
        .p99 = r.stats.p99,
        .max = r.stats.max,
    });
    const checks = [_]c.run_report.Check{
        .{
            .name = "search_f32_simd_equals_reference",
            .status = if (ags[0].f32_differs + ags[1].f32_differs == 0) .pass else .fail,
            .detail = try std.fmt.allocPrint(arena, "attack {d}/600, body {d}/600 synthetic queries differ (k={d}, three group masks)", .{ ags[0].f32_differs, ags[1].f32_differs, k }),
        },
        .{
            .name = "search_f16_rerank_exact_recall",
            .status = if (ags[0].f16_hits == ags[0].f16_total and ags[1].f16_hits == ags[1].f16_total) .pass else .fail,
            .detail = try std.fmt.allocPrint(arena, "exact top-{d} rows returned: attack {d}/{d}, body {d}/{d} (synthetic)", .{ k, ags[0].f16_hits, ags[0].f16_total, ags[1].f16_hits, ags[1].f16_total }),
        },
        .{
            .name = "search_p99_half_budget",
            .status = if (worst_p99 < budget_ns / 2) .pass else .fail,
            .detail = try std.fmt.allocPrint(arena, "worst f16+rerank p99 {d:.1} us (warm and cold, 120k rows) on this machine; limit 500 us so features and handoff keep half of 1 ms", .{us(worst_p99)}),
        },
        .{
            .name = "perceptual_winner_recall_top32",
            .status = .unverified,
            .detail = try std.fmt.allocPrint(arena, "attack: winner is the L1 nearest by construction (spec §4); body: proxy scorer only ({d:.1}%), needs perception's exhaustive scorer and real held-out queries", .{100 * body_recall.rate()}),
        },
        .{
            .name = "integrated_feature_search_handoff_1ms",
            .status = .unverified,
            .detail = "search measured alone on synthetic vectors; feature extraction (B) and worker handoff (A) not yet integrated",
        },
    };
    const report: c.RunReport = .{
        .commit = init.environ_map.get("GITHUB_SHA") orelse init.environ_map.get("HACKZ_COMMIT") orelse "unknown",
        .machine = .{
            .os = @tagName(builtin.os.tag),
            .arch = @tagName(builtin.cpu.arch),
            .cpu = builtin.cpu.model.name,
            .zig_version = builtin.zig_version_string,
        },
        .mode = .bench,
        .seed = seed,
        .percentiles = pct.items,
        .checks = &checks,
    };
    var aw: std.Io.Writer.Allocating = .init(arena);
    try c.jsonl.writeDocument(&aw.writer, report);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = out_path, .data = aw.written() });
    try w.print("wrote {s}\n", .{out_path});
}

fn mb(bytes: usize) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
}

fn find(rows: []const Row, kind: c.Kind, v: Variant) Row {
    for (rows) |r| if (r.kind == kind and r.variant == v) return r;
    unreachable;
}

/// HACKZ_BENCH=m2: retrieval on perception's real descriptors (plan §4,
/// M2). Slow (describes ten minutes of audio and scores every row for
/// every query), so CI runs only the synthetic benchmark.
fn mainM2(init: std.process.Init, w: *std.Io.Writer) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const t0 = now();
    var corpus = try m2.buildCorpus(gpa);
    defer corpus.deinit(gpa);
    var ix = try Index.build(gpa, .body, corpus.fragments, &corpus.sources);
    defer ix.deinit(gpa);
    const qs = try m2.queries(gpa, &corpus.stats);
    defer gpa.free(qs);
    try w.print("described and indexed in {d:.1} s\n", .{@as(f64, @floatFromInt(now() - t0)) / 1e9});

    const rep = try m2.run(gpa, &corpus, &ix, qs, .logmel, .l2sq);
    try w.writeAll("\n[index vector: standardized log-mel (spec §4, perception's body vector)]\n");
    try m2.print(w, rep);

    {
        const pf = try m2.withPerceptualVectors(gpa, &corpus);
        defer gpa.free(pf);
        var pix = try Index.build(gpa, .body, pf, &corpus.sources);
        defer pix.deinit(gpa);
        const prep = try m2.run(gpa, &corpus, &pix, qs, .perceptual, .l2sq);
        try w.writeAll("\n[experiment: index vector laid out from the perceptual cues, L2]\n");
        try m2.print(w, prep);
        const lrep = try m2.run(gpa, &corpus, &pix, qs, .perceptual, .l1);
        try w.writeAll("\n[experiment: index vector laid out from the perceptual cues, L1]\n");
        try m2.print(w, lrep);
    }

    // Latency on the real vectors.
    const flat = try gpa.alloc(f32, qs.len * c.types.body_dims);
    defer gpa.free(flat);
    for (qs, 0..) |q, i| @memcpy(flat[i * c.types.body_dims ..][0..c.types.body_dims], q.vector.slice());
    var rows: [3]Row = undefined;
    for ([_]Variant{ .f32_warm, .f16_warm, .f16_cold }, &rows) |v, *r| r.* = try runVariant(gpa, &ix, flat, v);
    try w.print("\n{s:<16} {s:>8} {s:>9} {s:>9} {s:>9} {s:>9} {s:>7}\n", .{ "variant", "queries", "p50 us", "p95 us", "p99 us", "max us", "pruned" });
    for (rows) |r| try w.print("{s:<16} {d:>8} {d:>9.1} {d:>9.1} {d:>9.1} {d:>9.1} {d:>6.1}%\n", .{
        @tagName(r.variant), r.stats.count, us(r.stats.p50), us(r.stats.p95), us(r.stats.p99), us(r.stats.max), if (r.rows_scanned > 0) 100 * r.rows_pruned / r.rows_scanned else 0,
    });
    const ag = try agreement(&ix, flat, qs.len);
    try w.print("f16+rerank exact top-{d} recall on real vectors: {d}/{d}\n", .{ k, ag.f16_hits, ag.f16_total });
    try w.flush();

    const out_path = init.environ_map.get("HACKZ_BENCH_OUT") orelse return;
    var pct: std.ArrayList(c.run_report.Percentiles) = .empty;
    for (rows) |r| try pct.append(arena, .{
        .name = try std.fmt.allocPrint(arena, "m2_body_{s}", .{@tagName(r.variant)}),
        .clock = .wall,
        .count = r.stats.count,
        .p50 = r.stats.p50,
        .p95 = r.stats.p95,
        .p99 = r.stats.p99,
        .max = r.stats.max,
    });
    var checks: std.ArrayList(c.run_report.Check) = .empty;
    for (rep.presets) |p| {
        try checks.append(arena, .{
            .name = try std.fmt.allocPrint(arena, "perceptual_winner_recall_top32_{s}", .{@tagName(p.preset)}),
            // Generated sounds verify plumbing only (plan §3): a miss is
            // a real failure, a hit stays unverified until real recordings.
            .status = if (m2.pct(p.recall[0], p.total) >= 95) .unverified else .fail,
            .detail = try std.fmt.allocPrint(arena, "generated long fixture: winner in top 32/64/128/256 for {d:.1}/{d:.1}/{d:.1}/{d:.1}% of {d} queries; target 95% at 32", .{
                m2.pct(p.recall[0], p.total), m2.pct(p.recall[1], p.total), m2.pct(p.recall[2], p.total), m2.pct(p.recall[3], p.total), p.total,
            }),
        });
    }
    const report: c.RunReport = .{
        .commit = init.environ_map.get("GITHUB_SHA") orelse init.environ_map.get("HACKZ_COMMIT") orelse "unknown",
        .machine = .{ .os = @tagName(builtin.os.tag), .arch = @tagName(builtin.cpu.arch), .cpu = builtin.cpu.model.name, .zig_version = builtin.zig_version_string },
        .mode = .eval,
        .seed = fixture.long.seed,
        .percentiles = pct.items,
        .checks = checks.items,
    };
    var aw: std.Io.Writer.Allocating = .init(arena);
    try c.jsonl.writeDocument(&aw.writer, report);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = out_path, .data = aw.written() });
    try w.print("wrote {s}\n", .{out_path});
}
