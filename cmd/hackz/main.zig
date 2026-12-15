//! `hackz` command line.

const std = @import("std");
const build_options = @import("build_options");
pub const contracts = @import("contracts");
pub const audio = @import("audio");
pub const clock = @import("clock");
pub const dsp = @import("dsp");
pub const search = @import("search");
pub const media_import = @import("media_import");
pub const video = @import("video");
pub const replay = @import("replay.zig");
pub const check = @import("check.zig");
pub const wav = @import("wav.zig");
pub const scripted = @import("scripted.zig");
pub const ideal = @import("ideal.zig");
pub const collection_dir = @import("collection_dir.zig");
pub const live = @import("live.zig");

const usage =
    \\usage: hackz <command> [args]
    \\
    \\  index  <media-dir> --out <collection>             build a collection
    \\           [--proxy 640x360] [--quality 5] [--no-video]
    \\           [--no-describe]   skip fragments.jsonl / perception.bin
    \\  replay <collection> <performance.wav> --out <run> [options]
    \\           --engine scripted|audio   (default: audio if available)
    \\           --script <events.jsonl>   render events for --engine scripted
    \\           --expected <expected.json> --golden <hashes.json> [--bless]
    \\           --inject future|expired|missing_proxy|corrupt_collection
    \\           --truth <truth.jsonl>     body recovery vs a stitched performance
    \\           --continuity <0..1> --preset percussion|speech|melody
    \\           --mode beats|scramble|units|ideal  how sound is picked (default
    \\                                     beats: the original's way)
    \\           --proxies <collection>    borrow proxy frames (matched by source hash)
    \\           --barcode                 frames carry fixture barcodes: check identity
    \\  check  [--out <dir>] [--lanes <lanes.json>] [--inject ...] [--bless]
    \\           regenerate fixtures, replay every engine, write one report
    \\  report <run-dir>                                  summarize report.json
    \\  beats-eval <collection> [--wav <performance.wav>]  does --mode beats give the
    \\           source back for itself, and the same unit for the same sound?
++ live.usage ++
    \\  version
    \\
    \\Exit status: 0 no failures (unverified checks allowed), 1 a check
    \\failed, 2 not implemented, 64 usage error.
    \\
;

const Command = enum { index, replay, check, report, live, @"beats-eval", version, help };

const Args = struct {
    list: []const []const u8,
    i: usize = 2,

    fn positional(self: *Args) ?[]const u8 {
        if (self.i >= self.list.len) return null;
        const v = self.list[self.i];
        if (std.mem.startsWith(u8, v, "--")) return null;
        self.i += 1;
        return v;
    }

    fn flag(self: *Args) ?[]const u8 {
        if (self.i >= self.list.len) return null;
        const v = self.list[self.i];
        self.i += 1;
        return v;
    }

    fn value(self: *Args) ![]const u8 {
        if (self.i >= self.list.len) return error.MissingValue;
        self.i += 1;
        return self.list[self.i - 1];
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    var buf: [4096]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    const out = &fw.interface;
    defer out.flush() catch {};

    if (argv.len < 2) {
        try out.writeAll(usage);
        return 64;
    }
    const cmd = std.meta.stringToEnum(Command, argv[1]) orelse {
        try out.print("unknown command: {s}\n{s}", .{ argv[1], usage });
        return 64;
    };
    var args: Args = .{ .list = argv };
    return run(cmd, &args, init, out) catch |err| switch (err) {
        error.Usage, error.MissingValue => {
            try out.writeAll(usage);
            return 64;
        },
        else => return err,
    };
}

fn run(cmd: Command, args: *Args, init: std.process.Init, out: *std.Io.Writer) !u8 {
    const arena = init.arena.allocator();
    switch (cmd) {
        .help => try out.writeAll(usage),
        .version => try out.print(
            "hackz {s} ({s})\nzig {s}\ncollection v{d} features v{d} report v{d}\naudio engine: {s}\n",
            .{ build_options.version, build_options.commit, @import("builtin").zig_version_string, contracts.collection.version, contracts.collection.feature_version, contracts.run_report.version, if (replay.has_audio_engine) "yes" else "not yet" },
        ),
        .replay => {
            var opts: replay.Options = .{
                .collection_dir = args.positional() orelse return error.Usage,
                .performance = args.positional() orelse return error.Usage,
                .out_dir = "",
                .engine = if (replay.has_audio_engine) .audio else .scripted,
            };
            opts.settings.mode = .beats;
            while (args.flag()) |f| {
                if (std.mem.eql(u8, f, "--out")) {
                    opts.out_dir = try args.value();
                } else if (std.mem.eql(u8, f, "--engine")) {
                    opts.engine = std.meta.stringToEnum(replay.EngineKind, try args.value()) orelse return error.Usage;
                } else if (std.mem.eql(u8, f, "--script")) {
                    opts.script = try args.value();
                } else if (std.mem.eql(u8, f, "--expected")) {
                    opts.expected = try args.value();
                } else if (std.mem.eql(u8, f, "--golden")) {
                    opts.golden = try args.value();
                } else if (std.mem.eql(u8, f, "--barcode")) {
                    opts.barcode = true;
                } else if (std.mem.eql(u8, f, "--proxies")) {
                    opts.proxies = try args.value();
                } else if (std.mem.eql(u8, f, "--truth")) {
                    opts.truth = try args.value();
                } else if (std.mem.eql(u8, f, "--continuity")) {
                    opts.settings.continuity = std.fmt.parseFloat(f32, try args.value()) catch return error.Usage;
                } else if (std.mem.eql(u8, f, "--preset")) {
                    opts.settings.preset = std.meta.stringToEnum(contracts.engine.Preset, try args.value()) orelse return error.Usage;
                } else if (std.mem.eql(u8, f, "--mode")) {
                    opts.settings.mode = std.meta.stringToEnum(contracts.engine.Mode, try args.value()) orelse return error.Usage;
                } else if (std.mem.eql(u8, f, "--bless")) {
                    opts.bless = true;
                } else if (std.mem.eql(u8, f, "--inject")) {
                    opts.inject = std.meta.stringToEnum(replay.Inject, try args.value()) orelse return error.Usage;
                } else return error.Usage;
            }
            if (opts.out_dir.len == 0) return error.Usage;
            const o = try replay.replay(init.gpa, init.io, opts);
            return summarize(arena, init.io, try std.fs.path.join(arena, &.{ opts.out_dir, o.report_path }), out);
        },
        .check => {
            var opts: check.Options = .{ .out_dir = "zig-out/check" };
            while (args.flag()) |f| {
                if (std.mem.eql(u8, f, "--out")) {
                    opts.out_dir = try args.value();
                } else if (std.mem.eql(u8, f, "--lanes")) {
                    opts.lanes = try args.value();
                } else if (std.mem.eql(u8, f, "--golden-dir")) {
                    opts.golden_dir = try args.value();
                } else if (std.mem.eql(u8, f, "--bless")) {
                    opts.bless = true;
                } else if (std.mem.eql(u8, f, "--inject")) {
                    opts.inject = std.meta.stringToEnum(replay.Inject, try args.value()) orelse return error.Usage;
                } else return error.Usage;
            }
            _ = try check.check(init.gpa, init.io, opts, arena);
            return summarize(arena, init.io, try std.fs.path.join(arena, &.{ opts.out_dir, "report.json" }), out);
        },
        .@"beats-eval" => {
            const dir = args.positional() orelse return error.Usage;
            var wav_path: ?[]const u8 = null;
            while (args.flag()) |f| {
                if (std.mem.eql(u8, f, "--wav")) {
                    wav_path = try args.value();
                } else return error.Usage;
            }
            const loaded = try collection_dir.load(arena, init.io, dir);
            var index = try audio.beats.Index.build(init.gpa, &loaded);
            defer index.deinit(init.gpa);
            if (wav_path) |path| {
                // What one performance got: how many slices, how many
                // different units, and how often the commonest came up.
                const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(1 << 32));
                const perf = try wav.decode(arena, bytes);
                const input = try arena.alloc(f32, (perf.len + 9600) / 64 * 64);
                @memset(input, 0);
                @memcpy(input[0..@min(perf.len, input.len)], perf[0..@min(perf.len, input.len)]);
                const log = try audio.beats_eval.perform(arena, &index, loaded.manifest.sources, input, null);
                const counts = try arena.alloc(u32, index.units.len);
                @memset(counts, 0);
                var remembered: usize = 0;
                for (log) |d| {
                    counts[d.unit] += 1;
                    if (d.remembered) remembered += 1;
                }
                var distinct: usize = 0;
                for (counts) |n| distinct += @intFromBool(n > 0);
                try out.print("{s}: {d} slices answered with {d} different units; {d} reused the unit of an earlier similar sound\n", .{ path, log.len, distinct, remembered });
                for (0..8) |_| {
                    var top: usize = 0;
                    for (counts, 0..) |n, i| {
                        if (n > counts[top]) top = i;
                    }
                    if (counts[top] == 0) break;
                    try out.print("  unit at {d:7.2} s  x{d}\n", .{ @as(f64, @floatFromInt(index.units[top].start)) / 48_000.0, counts[top] });
                    counts[top] = 0;
                }
                return 0;
            }
            const r = try audio.beats_eval.run(init.gpa, &loaded, &index, 0xB3A7);
            try audio.beats_eval.print(out, &index, &r);
        },
        .report => {
            const dir = args.positional() orelse return error.Usage;
            return summarize(arena, init.io, try std.fs.path.join(arena, &.{ dir, "report.json" }), out);
        },
        .index => {
            const media = args.positional() orelse return error.Usage;
            var out_dir: ?[]const u8 = null;
            var opts: media_import.Options = .{};
            while (args.flag()) |f| {
                if (std.mem.eql(u8, f, "--out")) {
                    out_dir = try args.value();
                } else if (std.mem.eql(u8, f, "--proxy")) {
                    const v = try args.value();
                    const x = std.mem.indexOfScalar(u8, v, 'x') orelse return error.Usage;
                    opts.proxy_width = std.fmt.parseInt(u32, v[0..x], 10) catch return error.Usage;
                    opts.proxy_height = std.fmt.parseInt(u32, v[x + 1 ..], 10) catch return error.Usage;
                } else if (std.mem.eql(u8, f, "--quality")) {
                    opts.jpeg_quality = std.fmt.parseInt(u8, try args.value(), 10) catch return error.Usage;
                } else if (std.mem.eql(u8, f, "--no-video")) {
                    opts.video = false;
                } else if (std.mem.eql(u8, f, "--no-describe")) {
                    opts.describe = false;
                } else return error.Usage;
            }
            const sum = try media_import.importDir(init.gpa, init.io, media, out_dir orelse return error.Usage, opts);
            try out.print("{d} sources, {d} samples ({d:.1} s), {d} proxy frames, frames.pack {d:.1} MB\n", .{
                sum.sources, sum.pcm_samples, @as(f64, @floatFromInt(sum.pcm_samples)) / 48_000.0, sum.frames, @as(f64, @floatFromInt(sum.pack_bytes)) / 1e6,
            });
            try out.print("{d} attack and {d} body fragments, {d} perception records\n", .{ sum.attack_fragments, sum.body_fragments, sum.feature_records });
        },
        .live => {
            var opts: live.Options = .{};
            opts.settings.mode = .beats;
            if (args.positional()) |dir| opts.collection_dir = dir;
            while (args.flag()) |f| {
                if (std.mem.eql(u8, f, "--list-devices")) {
                    opts.list_devices = true;
                } else if (std.mem.eql(u8, f, "--out")) {
                    opts.out_dir = try args.value();
                } else if (std.mem.eql(u8, f, "--device")) {
                    opts.device = std.meta.stringToEnum(live.DeviceKind, try args.value()) orelse return error.Usage;
                } else if (std.mem.eql(u8, f, "--input")) {
                    opts.input = try args.value();
                } else if (std.mem.eql(u8, f, "--output")) {
                    opts.output = try args.value();
                } else if (std.mem.eql(u8, f, "--input-channel")) {
                    opts.input_channel = std.fmt.parseInt(u32, try args.value(), 10) catch return error.Usage;
                } else if (std.mem.eql(u8, f, "--buffer")) {
                    opts.buffer = std.fmt.parseInt(u32, try args.value(), 10) catch return error.Usage;
                } else if (std.mem.eql(u8, f, "--duration")) {
                    opts.duration = std.fmt.parseFloat(f64, try args.value()) catch return error.Usage;
                } else if (std.mem.eql(u8, f, "--stress")) {
                    opts.stress = std.meta.stringToEnum(live.Stress, try args.value()) orelse return error.Usage;
                } else if (std.mem.eql(u8, f, "--input-file")) {
                    opts.input_file = try args.value();
                } else if (std.mem.eql(u8, f, "--proxies")) {
                    opts.proxies = try args.value();
                } else if (std.mem.eql(u8, f, "--stall-video")) {
                    const v = try args.value();
                    const colon = std.mem.indexOfScalar(u8, v, ':') orelse return error.Usage;
                    opts.stall_video = .{
                        .at = std.fmt.parseFloat(f64, v[0..colon]) catch return error.Usage,
                        .len = std.fmt.parseFloat(f64, v[colon + 1 ..]) catch return error.Usage,
                    };
                } else if (std.mem.eql(u8, f, "--no-video")) {
                    opts.video = false;
                } else if (std.mem.eql(u8, f, "--feedback-guard")) {
                    const v = try args.value();
                    if (std.mem.eql(u8, v, "off")) {
                        opts.feedback_guard_off = true;
                    } else opts.feedback_guard_db = std.fmt.parseFloat(f32, v) catch return error.Usage;
                } else if (std.mem.eql(u8, f, "--no-record")) {
                    opts.record = false;
                } else if (std.mem.eql(u8, f, "--status-every")) {
                    opts.status_every = std.fmt.parseFloat(f64, try args.value()) catch return error.Usage;
                } else if (std.mem.eql(u8, f, "--gate")) {
                    opts.settings.gate_threshold = std.fmt.parseFloat(f32, try args.value()) catch return error.Usage;
                } else if (std.mem.eql(u8, f, "--gain")) {
                    opts.settings.output_gain = std.fmt.parseFloat(f32, try args.value()) catch return error.Usage;
                } else if (std.mem.eql(u8, f, "--continuity")) {
                    opts.settings.continuity = std.fmt.parseFloat(f32, try args.value()) catch return error.Usage;
                } else if (std.mem.eql(u8, f, "--preset")) {
                    opts.settings.preset = std.meta.stringToEnum(contracts.engine.Preset, try args.value()) orelse return error.Usage;
                } else if (std.mem.eql(u8, f, "--mode")) {
                    opts.settings.mode = std.meta.stringToEnum(contracts.engine.Mode, try args.value()) orelse return error.Usage;
                } else return error.Usage;
            }
            if (!opts.list_devices and opts.collection_dir.len == 0) return error.Usage;
            return live.run(init.gpa, init.io, opts, out);
        },
    }
    return 0;
}

/// Print a report as a table; exit 1 if any check failed.
fn summarize(arena: std.mem.Allocator, io: std.Io, path: []const u8, out: *std.Io.Writer) !u8 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 24));
    const r = try std.json.parseFromSliceLeaky(contracts.RunReport, arena, bytes, .{ .ignore_unknown_fields = true });
    try out.print("{s}  ({s} mode, commit {s})\n", .{ path, @tagName(r.mode), r.commit });
    for (r.checks) |ch| {
        const mark = switch (ch.status) {
            .pass => "PASS ",
            .fail => "FAIL ",
            .unverified => "-    ",
        };
        try out.print("  {s} {s}  {s}\n", .{ mark, ch.name, ch.detail });
    }
    for (r.percentiles) |pc| try out.print("  {s} ({s}, n={d}): p50 {d} p95 {d} p99 {d} max {d}\n", .{ pc.name, @tagName(pc.clock), pc.count, pc.p50, pc.p95, pc.p99, pc.max });
    const overall = r.overall();
    try out.print("overall: {s}\n", .{@tagName(overall)});
    return if (overall == .fail) 1 else 0;
}

test {
    std.testing.refAllDecls(@This());
}
