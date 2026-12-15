//! Scrambled Hackz build. Owned by the integration lane (E).
//!
//!   zig build                      hackz executable → zig-out/bin/hackz
//!   zig build test                 every module's tests (contracts,
//!                                  causality harness, fixture goldens)
//!   zig build fixtures             generate zig-out/fixtures/tiny
//!   zig build fixtures-golden      rewrite fixtures/golden.zig
//!   zig build bench                retrieval benchmarks
//!
//! The headless build links no Apple frameworks; the Core Audio adapter
//! will be added behind a target check so Linux CI builds everything.

const std = @import("std");
const ffmpeg = @import("fixtures/ffmpeg.zig");

pub const zig_version = "0.17.1";
const version = "0.0.0";

const Lane = struct {
    name: []const u8,
    path: []const u8,
    deps: []const []const u8,
};

/// Every module, its root and what it may import. Lanes add files under
/// their own directory without touching this table; new cross-lane
/// imports go through E.
const lanes = [_]Lane{
    .{ .name = "contracts", .path = "contracts/contracts.zig", .deps = &.{} },
    .{ .name = "fixture", .path = "fixtures/fixture.zig", .deps = &.{"contracts"} },
    .{ .name = "clock", .path = "engine/clock/root.zig", .deps = &.{"contracts"} },
    .{ .name = "dsp", .path = "engine/dsp/root.zig", .deps = &.{ "contracts", "fixture" } },
    .{ .name = "search", .path = "engine/search/root.zig", .deps = &.{ "contracts", "fixture" } },
    .{ .name = "audio", .path = "engine/audio/root.zig", .deps = &.{ "contracts", "fixture", "clock", "dsp", "search" } },
    .{ .name = "perception", .path = "eval/perception/root.zig", .deps = &.{ "contracts", "fixture", "dsp" } },
    .{ .name = "media_import", .path = "tools/import/root.zig", .deps = &.{ "contracts", "fixture", "dsp" } },
    .{ .name = "video", .path = "media/video/root.zig", .deps = &.{ "contracts", "fixture" } },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mkv = b.option(bool, "mkv", "Also encode .mkv containers with FFmpeg in `zig build fixtures` (default true)") orelse true;

    // Modules, created in dependency order.
    var mods: [lanes.len]*std.Build.Module = undefined;
    for (lanes, 0..) |lane, i| {
        const m = b.addModule(lane.name, .{
            .root_source_file = b.path(lane.path),
            .target = target,
            .optimize = optimize,
        });
        for (lane.deps) |dep| m.addImport(dep, mods[indexOf(dep)]);
        mods[i] = m;
    }

    const test_step = b.step("test", "Run all tests");
    for (lanes, mods) |lane, m| {
        const t = b.addTest(.{ .name = lane.name, .root_module = m });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // hackz executable.
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);
    const hackz_mod = b.createModule(.{
        .root_source_file = b.path("cmd/hackz/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    hackz_mod.addOptions("build_options", options);
    for ([_][]const u8{ "contracts", "audio", "clock", "dsp", "search", "media_import", "video" }) |dep|
        hackz_mod.addImport(dep, mods[indexOf(dep)]);
    const hackz = b.addExecutable(.{ .name = "hackz", .root_module = hackz_mod });
    b.installArtifact(hackz);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "hackz", .root_module = hackz_mod })).step);

    const run_step = b.step("run", "Run hackz");
    const run = b.addRunArtifact(hackz);
    run.addPassthruArgs();
    run_step.dependOn(&run.step);

    // Fixtures. Generated on the host, independent of -Dtarget.
    const gen_mod = b.createModule(.{
        .root_source_file = b.path("fixtures/gen.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    gen_mod.addImport("contracts", b.createModule(.{
        .root_source_file = b.path("contracts/contracts.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    }));
    const gen = b.addExecutable(.{ .name = "gen-fixtures", .root_module = gen_mod });

    const fixtures_step = b.step("fixtures", "Generate zig-out/fixtures/tiny");
    const gen_run = b.addRunArtifact(gen);
    const tiny_dir = gen_run.addOutputDirectoryArg("tiny");
    fixtures_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = tiny_dir,
        .install_dir = .prefix,
        .install_subdir = "fixtures/tiny",
    }).step);
    if (mkv) mkv: {
        const ffmpeg_path = b.findProgram(.{ .names = &.{"ffmpeg"} }) orelse {
            fixtures_step.dependOn(&b.addFail("ffmpeg not found: install it or pass -Dmkv=false").step);
            break :mkv;
        };
        for (ffmpeg.containers) |c| {
            const cmd = b.addSystemCommand(&.{ffmpeg_path});
            var out: ?std.Build.LazyPath = null;
            for (ffmpeg.args) |arg| {
                if (std.mem.indexOf(u8, arg, "{v_off}")) |at| {
                    cmd.addArg(b.fmt("{s}{s}{s}", .{ arg[0..at], c.video_offset_s, arg[at + "{v_off}".len ..] }));
                } else if (std.mem.eql(u8, arg, "{a_off}")) {
                    cmd.addArg(c.audio_offset_s);
                } else if (std.mem.eql(u8, arg, "{rgb}")) {
                    cmd.addFileArg(tiny_dir.path(b, b.fmt("{s}.rgb", .{c.stem})));
                } else if (std.mem.eql(u8, arg, "{wav}")) {
                    cmd.addFileArg(tiny_dir.path(b, b.fmt("{s}.wav", .{c.stem})));
                } else if (std.mem.eql(u8, arg, "{out}")) {
                    out = cmd.addOutputFileArg(b.fmt("{s}.mkv", .{c.stem}));
                } else cmd.addArg(arg);
            }
            fixtures_step.dependOn(&b.addInstallFile(out.?, b.fmt("fixtures/tiny/{s}.mkv", .{c.stem})).step);
        }
    }

    const golden_step = b.step("fixtures-golden", "Rewrite fixtures/golden.zig from the generator");
    const golden_run = b.addRunArtifact(gen);
    golden_run.addArg("--golden");
    const golden_out = golden_run.captureStdOut(.{});
    const update = b.addUpdateSourceFiles();
    update.addCopyFileToSource(golden_out, "fixtures/golden.zig");
    golden_step.dependOn(&update.step);

    // Benchmarks.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/search/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    for ([_][]const u8{ "contracts", "search", "fixture" }) |dep| bench_mod.addImport(dep, mods[indexOf(dep)]);
    const bench = b.addExecutable(.{ .name = "bench-search", .root_module = bench_mod });
    const bench_step = b.step("bench", "Run benchmarks (use -Doptimize=ReleaseFast)");
    bench_step.dependOn(&b.addRunArtifact(bench).step);
}

fn indexOf(comptime_name: []const u8) usize {
    for (lanes, 0..) |lane, i| if (std.mem.eql(u8, lane.name, comptime_name)) return i;
    @panic("unknown module");
}
