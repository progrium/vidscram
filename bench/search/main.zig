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

const Variant = enum { scalar, simd, simd_deadline, simd_cold, simd_group_1of8, simd_group_4of8, continuation };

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
    rm: *const scan.RowMajor,
    qs: []const f32,
    variant: Variant,
) !Row {
    const dims = ix.dims;
    const nq_avail = qs.len / dims;
    const n: usize = switch (variant) {
        .scalar => scalar_queries,
        .simd_cold => cold_queries,
        else => warm_queries,
    };
    const ns = try gpa.alloc(u64, n);
    defer gpa.free(ns);
    var out: [k]c.Candidate = undefined;
    var scanned: usize = 0;
    var pruned: usize = 0;
    var sink: f32 = 0;

    // Warm the caches and branch predictors first (except for cold runs).
    if (variant != .simd_cold) for (0..100) |i| {
        const q = qs[(i % nq_avail) * dims ..][0..dims];
        _ = try scan.search(ix, .{ .vector = q, .k = k }, &out);
    };

    for (0..n) |i| {
        const q = qs[(i % nq_avail) * dims ..][0..dims];
        var req: scan.Request = .{ .event_id = i, .vector = q, .k = k };
        var wd: WallDeadline = undefined;
        if (variant == .simd_cold) flushIndex(ix);
        const t0 = now();
        switch (variant) {
            .scalar => {
                const r = try scan.searchRowMajor(rm, req, &out);
                scanned += r.rows_scanned;
            },
            .simd, .simd_cold => {
                const r = try scan.search(ix, req, &out);
                scanned += r.rows_scanned;
                pruned += r.rows_pruned;
            },
            .simd_deadline => {
                wd = .{ .at = t0 + 10 * std.time.ns_per_ms };
                req.deadline = .{ .ctx = &wd, .expiredFn = WallDeadline.expired };
                const r = try scan.search(ix, req, &out);
                std.debug.assert(r.complete);
                scanned += r.rows_scanned;
            },
            .simd_group_1of8, .simd_group_4of8 => {
                req.active_groups = .{ .bits = if (variant == .simd_group_1of8) 0b1 else 0b1010_1010 };
                const r = try scan.search(ix, req, &out);
                scanned += r.rows_scanned;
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

/// Queries on which the SIMD kernel differs from the scalar reference.
fn mismatches(ix: *const Index, rm: *const scan.RowMajor, qs: []const f32, n: usize) !usize {
    var a: [k]c.Candidate = undefined;
    var b: [k]c.Candidate = undefined;
    var bad: usize = 0;
    const dims = ix.dims;
    for (0..n) |i| {
        const q = qs[i * dims ..][0..dims];
        const masks = [_]u64{ ~@as(u64, 0), 0b1, 0b1010_1010 };
        const m = masks[i % masks.len];
        const req: scan.Request = .{ .vector = q, .k = k, .active_groups = .{ .bits = m } };
        const ra = try scan.search(ix, req, &a);
        const rb = try scan.searchRowMajor(rm, req, &b);
        var same = ra.len == rb.len;
        if (same) for (a[0..ra.len], b[0..rb.len]) |x, y| {
            if (!x.eql(y)) same = false;
        };
        bad += @intFromBool(!same);
    }
    return bad;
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
    var exact_bad: usize = 0;
    var recalls: [2]search.recall.Recall = undefined;

    for ([_]c.Kind{ .attack, .body }, 0..) |kind, ki| {
        const ix = coll.get(kind);
        var rm = try scan.RowMajor.init(gpa, ix);
        defer rm.deinit(gpa);
        const qs = try search.synthetic.queries(gpa, corpus, kind, warm_queries, seed ^ 0xB0D7 ^ ki);
        defer gpa.free(qs);

        for (std.enums.values(Variant)) |v| try rows.append(gpa, try runVariant(gpa, ix, &rm, qs, v));
        exact_bad += try mismatches(ix, &rm, qs, 300);

        var proxy = try search.synthetic.ProxyPerceptual.init(gpa, ix.len, ix.dims, seed ^ 0x9E5C, if (kind == .body) 0.3 else 0.01);
        defer proxy.deinit(gpa);
        const held_out = try search.synthetic.queries(gpa, corpus, kind, recall_queries, seed ^ 0x4E1D ^ ki);
        defer gpa.free(held_out);
        var out: [k]c.Candidate = undefined;
        recalls[ki] = try search.recall.winnerRecall(ix, held_out, k, .all, proxy, &out);
    }

    // Table.
    try w.print("{s:<7} {s:<16} {s:>8} {s:>9} {s:>9} {s:>9} {s:>9} {s:>10} {s:>7}\n", .{ "kind", "variant", "queries", "p50 us", "p95 us", "p99 us", "max us", "rows/query", "pruned" });
    for (rows.items) |r| {
        try w.print("{s:<7} {s:<16} {d:>8} {d:>9.1} {d:>9.1} {d:>9.1} {d:>9.1} {d:>10.0} {d:>6.1}%\n", .{
            @tagName(r.kind), @tagName(r.variant), r.stats.count, us(r.stats.p50), us(r.stats.p95), us(r.stats.p99), us(r.stats.max), r.rows_scanned, if (r.rows_scanned > 0) 100 * r.rows_pruned / r.rows_scanned else 0,
        });
    }
    try w.print("\nmemory: attack index {d:.2} MB (scan {d:.2} MB), body index {d:.2} MB (scan {d:.2} MB)\n", .{
        mb(coll.attack.bytes()), mb(coll.attack.scanBytes()), mb(coll.body.bytes()), mb(coll.body.scanBytes()),
    });
    try w.print("exactness: {d} of {d} queries differ between SIMD and scalar reference\n", .{ exact_bad, 600 });
    for ([_]c.Kind{ .attack, .body }, recalls) |kind, r| {
        try w.print("recall (proxy scorer, {s}): perceptual winner in top {d} for {d}/{d} = {d:.1}%, first for {d}\n", .{
            @tagName(kind), k, r.hits, r.total, 100 * r.rate(), r.top1,
        });
    }

    // Verdict for this machine. Search alone must leave room for feature
    // extraction and handoff inside the 1 ms budget.
    const body_warm = find(rows.items, .body, .simd).stats;
    const body_cold = find(rows.items, .body, .simd_cold).stats;
    const attack_cold = find(rows.items, .attack, .simd_cold).stats;
    const worst_p99 = @max(body_cold.p99, attack_cold.p99, body_warm.p99);
    try w.print("\nverdict: worst search p99 {d:.1} us = {d:.0}% of the 1 ms integrated budget -> {s}\n", .{
        us(worst_p99), 100 * worst_p99 / budget_ns, if (worst_p99 < budget_ns / 2) "keep exact search" else if (worst_p99 < budget_ns) "exact fits, little headroom" else "exact misses; try bounded HNSW",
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
            .name = "search_exact_equals_reference",
            .status = if (exact_bad == 0) .pass else .fail,
            .detail = try std.fmt.allocPrint(arena, "{d} of 600 synthetic queries differ (k={d}, three group masks)", .{ exact_bad, k }),
        },
        .{
            .name = "search_p99_half_budget",
            .status = if (worst_p99 < budget_ns / 2) .pass else .fail,
            .detail = try std.fmt.allocPrint(arena, "worst exact SIMD p99 {d:.1} us (warm and cold, 120k rows) on this machine; limit 500 us so features and handoff keep half of 1 ms", .{us(worst_p99)}),
        },
        .{
            .name = "perceptual_winner_recall_top32",
            .status = .unverified,
            .detail = try std.fmt.allocPrint(arena, "proxy scorer only (attack {d:.1}%, body {d:.1}%); needs perception's exhaustive scorer and real held-out queries", .{ 100 * recalls[0].rate(), 100 * recalls[1].rate() }),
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
