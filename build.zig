//! Scrambled Hackz build. Owned by the integration lane (E).
//!
//!   zig build                      hackz executable → zig-out/bin/hackz
//!   zig build test                 every module's tests (contracts,
//!                                  causality harness, fixture goldens)
//!   zig build fixtures             generate zig-out/fixtures/tiny
//!   zig build fixtures-golden      rewrite fixtures/golden.zig
//!   zig build fixtures-long        ten-minute corpus for M5 replay
//!   zig build fixtures-short       30-second corpus for the PR replay
//!   zig build bench                retrieval benchmarks
//!   zig build d1                   D1 video spike (media lane), writes zig-out/d1
//!   zig build check                E1 unattended check (ci/check.sh adds lane results)
//!   zig build test-<module>        one module's tests
//!   zig build b1 -- --out <dir>    perception spike B1
//!   zig build spike-a1             audio spike A1
//!
//! No Apple framework is linked: live mode opens Core Audio, AppKit and
//! CoreGraphics with dlopen at run time, so `-Dtarget=aarch64-macos`
//! cross-compiles from Linux without an SDK.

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
        const r = b.addRunArtifact(t);
        test_step.dependOn(&r.step);
        b.step(b.fmt("test-{s}", .{lane.name}), b.fmt("Run {s} tests", .{lane.name})).dependOn(&r.step);
    }

    // hackz executable.
    const commit = b.option([]const u8, "commit", "Commit recorded in run reports (default: unknown)") orelse "unknown";
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);
    options.addOption([]const u8, "commit", commit);
    const hackz_mod = b.createModule(.{
        .root_source_file = b.path("cmd/hackz/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    hackz_mod.addOptions("build_options", options);
    for ([_][]const u8{ "contracts", "fixture", "audio", "clock", "dsp", "search", "media_import", "video" }) |dep|
        hackz_mod.addImport(dep, mods[indexOf(dep)]);
    const hackz = b.addExecutable(.{ .name = "hackz", .root_module = hackz_mod });
    b.installArtifact(hackz);
    const hackz_tests = b.addRunArtifact(b.addTest(.{ .name = "hackz", .root_module = hackz_mod }));
    test_step.dependOn(&hackz_tests.step);
    b.step("test-hackz", "Run hackz tests (replay, check, seeded failures)").dependOn(&hackz_tests.step);

    const check_step = b.step("check", "Regenerate fixtures, replay every engine, write zig-out/check/report.json");
    const check_run = b.addRunArtifact(hackz);
    check_run.setCwd(b.path("."));
    check_run.addArgs(&.{ "check", "--out", "zig-out/check" });
    check_run.addPassthruArgs();
    check_run.has_side_effects = true;
    check_step.dependOn(&check_run.step);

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

    const long_step = b.step("fixtures-long", "Generate the ten-minute corpus in zig-out/fixtures/long (~115 MB)");
    const long_run = b.addRunArtifact(gen);
    long_run.addArg("--long");
    const long_dir = long_run.addOutputDirectoryArg("long");
    long_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = long_dir,
        .install_dir = .prefix,
        .install_subdir = "fixtures/long",
    }).step);

    const short_step = b.step("fixtures-short", "Generate the 30-second replay corpus in zig-out/fixtures/short (PR-sized M5)");
    const short_run = b.addRunArtifact(gen);
    short_run.addArg("--short");
    const short_dir = short_run.addOutputDirectoryArg("short");
    short_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = short_dir,
        .install_dir = .prefix,
        .install_subdir = "fixtures/short",
    }).step);

    const golden_step = b.step("fixtures-golden", "Rewrite fixtures/golden.zig from the generator");
    const golden_run = b.addRunArtifact(gen);
    golden_run.addArg("--golden");
    const golden_out = golden_run.captureStdOut(.{});
    const update = b.addUpdateSourceFiles();
    update.addCopyFileToSource(golden_out, "fixtures/golden.zig");
    golden_step.dependOn(&update.step);

    // Lane experiment runners.
    const runners = [_]struct { step: []const u8, desc: []const u8, path: []const u8, deps: []const []const u8 }{
        .{ .step = "b1", .desc = "Run spike B1 (pass args after --, e.g. -- --out zig-out/b1)", .path = "eval/perception/main.zig", .deps = &.{ "contracts", "fixture", "dsp" } },
        .{ .step = "d1", .desc = "Run spike D1: numbered footage through import and the video player (use -Doptimize=ReleaseFast; pass -- --minutes N --out DIR)", .path = "media/video/d1/main.zig", .deps = &.{ "contracts", "video", "media_import" } },
        .{ .step = "spike-a1", .desc = "Run spike A1 (pass -- <out-dir> [wall-seconds])", .path = "engine/audio/spike_a1.zig", .deps = &.{ "contracts", "fixture", "clock", "dsp", "search" } },
    };
    for (runners) |r| {
        const m = b.createModule(.{ .root_source_file = b.path(r.path), .target = target, .optimize = optimize });
        for (r.deps) |dep| m.addImport(dep, mods[indexOf(dep)]);
        const exe = b.addExecutable(.{ .name = r.step, .root_module = m });
        const run_exe = b.addRunArtifact(exe);
        run_exe.setCwd(b.path("."));
        run_exe.addPassthruArgs();
        run_exe.has_side_effects = true;
        // D1 is too slow for CI; compile it with every build instead.
        if (std.mem.eql(u8, r.step, "d1")) b.getInstallStep().dependOn(&exe.step);
        b.step(r.step, r.desc).dependOn(&run_exe.step);
    }

    // Benchmarks.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/search/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    for ([_][]const u8{ "contracts", "search", "fixture", "dsp" }) |dep| bench_mod.addImport(dep, mods[indexOf(dep)]);
    const bench = b.addExecutable(.{ .name = "bench-search", .root_module = bench_mod });
    const bench_step = b.step("bench", "Run benchmarks (use -Doptimize=ReleaseFast)");
    bench_step.dependOn(&b.addRunArtifact(bench).step);
}

fn indexOf(comptime_name: []const u8) usize {
    for (lanes, 0..) |lane, i| if (std.mem.eql(u8, lane.name, comptime_name)) return i;
    @panic("unknown module");
}
