//! `hackz check`: the single unattended verification (plan §3 E1).
//!
//! Regenerates the fixture, replays it through every available engine,
//! compares trace and output hashes against the committed goldens, folds in
//! per-lane test results, and writes one report. A failed lane or run
//! leaves its logs and does not stop the others. Nothing that did not run
//! becomes a pass.

const std = @import("std");
const c = @import("contracts");
const fixture = @import("fixture");
const replay = @import("replay.zig");
const Status = c.run_report.Status;

pub const Options = struct {
    out_dir: []const u8,
    inject: replay.Inject = .none,
    /// JSON array of {"name","status","detail"} from ci/check.sh.
    lanes: ?[]const u8 = null,
    /// Directory holding tiny-<engine>.json golden hashes.
    golden_dir: []const u8 = "reports/golden",
    bless: bool = false,
};

pub const LaneResult = struct {
    name: []const u8,
    status: Status,
    detail: []const u8 = "",
};

pub const Result = struct {
    overall: Status,
    /// Names of checks that failed, for callers and tests.
    failed: []const []const u8,
};

pub fn check(gpa: std.mem.Allocator, io: std.Io, opts: Options, arena: std.mem.Allocator) !Result {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, opts.out_dir);
    const fx_dir = try std.fs.path.join(arena, &.{ opts.out_dir, "fixtures", fixture.tiny.name });

    // 1. Regenerate the fixture from scratch.
    cwd.deleteTree(io, fx_dir) catch {};
    {
        var fx = try fixture.tiny.generate(gpa);
        defer fx.deinit();
        try cwd.createDirPath(io, fx_dir);
        var d = try cwd.openDir(io, fx_dir, .{});
        defer d.close(io);
        for (fx.files) |f| {
            if (std.fs.path.dirname(f.path)) |sub| try d.createDirPath(io, sub);
            try d.writeFile(io, .{ .sub_path = f.path, .data = f.bytes });
        }
    }
    const p = struct {
        fn j(a: std.mem.Allocator, parts: []const []const u8) []const u8 {
            return std.fs.path.join(a, parts) catch @panic("oom");
        }
    }.j;

    var checks: std.ArrayList(c.run_report.Check) = .empty;
    var evidence: std.ArrayList([]const u8) = .empty;

    // 2. Replay through each engine.
    const engines = [_]replay.EngineKind{ .scripted, .audio };
    for (engines) |kind| {
        const name = @tagName(kind);
        const run_dir = p(arena, &.{ opts.out_dir, name });
        const outcome = replay.replay(gpa, io, .{
            .collection_dir = p(arena, &.{ fx_dir, "collection" }),
            .performance = p(arena, &.{ fx_dir, "performance.wav" }),
            .out_dir = run_dir,
            .engine = kind,
            .script = if (kind == .scripted) p(arena, &.{ fx_dir, "selections.jsonl" }) else null,
            .expected = p(arena, &.{ fx_dir, "expected.json" }),
            .golden = p(arena, &.{ opts.golden_dir, try std.fmt.allocPrint(arena, "tiny-{s}.json", .{name}) }),
            .bless = opts.bless,
            .inject = opts.inject,
            .barcode = true,
        }) catch |err| {
            try checks.append(arena, .{ .name = try std.fmt.allocPrint(arena, "{s}/run", .{name}), .status = .fail, .detail = try std.fmt.allocPrint(arena, "replay aborted: {s}", .{@errorName(err)}) });
            continue;
        };
        _ = outcome;
        const report_path = p(arena, &.{ run_dir, "report.json" });
        try evidence.append(arena, report_path);
        const bytes = try cwd.readFileAlloc(io, report_path, arena, .limited(1 << 24));
        const r = try std.json.parseFromSliceLeaky(c.RunReport, arena, bytes, .{ .ignore_unknown_fields = true });
        for (r.checks) |ch| {
            // Hardware and listener checks are reported once, below.
            if (isUnrun(ch.name)) continue;
            try checks.append(arena, .{ .name = try std.fmt.allocPrint(arena, "{s}/{s}", .{ name, ch.name }), .status = ch.status, .detail = ch.detail });
        }
    }

    // 3. Lane suites.
    if (opts.lanes) |path| {
        const bytes = try cwd.readFileAlloc(io, path, arena, .limited(1 << 20));
        const lanes = try std.json.parseFromSliceLeaky([]const LaneResult, arena, bytes, .{ .ignore_unknown_fields = true });
        for (lanes) |l| try checks.append(arena, .{ .name = try std.fmt.allocPrint(arena, "lane/{s}", .{l.name}), .status = l.status, .detail = l.detail });
    } else {
        try checks.append(arena, .{ .name = "lane/tests", .status = .unverified, .detail = "lane suites not run here; use ci/check.sh" });
    }
    for (replay.unrun_checks) |u| try checks.append(arena, .{ .name = u[0], .detail = u[1] });

    const report: c.RunReport = .{
        .commit = @import("build_options").commit,
        .machine = .{ .os = @tagName(@import("builtin").os.tag), .arch = @tagName(@import("builtin").cpu.arch), .cpu = @import("builtin").cpu.model.name, .zig_version = @import("builtin").zig_version_string },
        .mode = .fixtures,
        .seed = fixture.tiny.seed,
        .evidence = evidence.items,
        .checks = checks.items,
    };
    var w: std.Io.Writer.Allocating = .init(arena);
    try c.jsonl.writeDocument(&w.writer, report);
    try cwd.writeFile(io, .{ .sub_path = p(arena, &.{ opts.out_dir, "report.json" }), .data = w.written() });

    var failed: std.ArrayList([]const u8) = .empty;
    for (checks.items) |ch| if (ch.status == .fail) try failed.append(arena, ch.name);
    return .{ .overall = report.overall(), .failed = failed.items };
}

fn isUnrun(name: []const u8) bool {
    for (replay.unrun_checks) |u| if (std.mem.eql(u8, u[0], name)) return true;
    return false;
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

fn runInTmp(inject: replay.Inject) !Result {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const out = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const r = try check(std.testing.allocator, std.testing.io, .{ .out_dir = out, .inject = inject }, a);
    // Copy failed names out of the arena.
    var names: std.ArrayList([]const u8) = .empty;
    for (r.failed) |f| try names.append(std.testing.allocator, try std.testing.allocator.dupe(u8, f));
    return .{ .overall = r.overall, .failed = try names.toOwnedSlice(std.testing.allocator) };
}

fn freeResult(r: Result) void {
    for (r.failed) |f| std.testing.allocator.free(f);
    std.testing.allocator.free(r.failed);
}

test "clean fixture run has no failures and is not a pass" {
    const r = try runInTmp(.none);
    defer freeResult(r);
    if (r.failed.len != 0) for (r.failed) |f| std.debug.print("unexpected failure: {s}\n", .{f});
    try std.testing.expectEqual(@as(usize, 0), r.failed.len);
    try std.testing.expectEqual(Status.unverified, r.overall);
}

test "seeded failure: future-sample access" {
    const r = try runInTmp(.future);
    defer freeResult(r);
    try std.testing.expectEqual(Status.fail, r.overall);
    try std.testing.expect(contains(r.failed, "scripted/causality"));
}

test "seeded failure: expired decision" {
    const r = try runInTmp(.expired);
    defer freeResult(r);
    try std.testing.expectEqual(Status.fail, r.overall);
    try std.testing.expect(contains(r.failed, "scripted/stale_decisions_never_play"));
}

test "seeded failure: missing proxy" {
    const r = try runInTmp(.missing_proxy);
    defer freeResult(r);
    try std.testing.expectEqual(Status.fail, r.overall);
    try std.testing.expect(contains(r.failed, "scripted/video_cursor"));
}

test "seeded failure: corrupt collection" {
    const r = try runInTmp(.corrupt_collection);
    defer freeResult(r);
    try std.testing.expectEqual(Status.fail, r.overall);
    try std.testing.expect(contains(r.failed, "scripted/collection"));
}
