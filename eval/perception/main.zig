//! Spike B1 runner.
//!
//!   b1 --out <dir> [--corpus <dir>] [--seed <n>] [--commit <sha>]
//!   b1 --judgments <judgments.jsonl> --key <trials_key.jsonl>
//!
//! Without --corpus it runs on generated sounds, which only verifies the
//! plumbing. With --corpus it loads real recordings (see corpus.zig for
//! the labels.jsonl format). Writes results.json, report.json, the trial
//! kit and summary.md into the output directory and prints the summary.
//!
//! The second form analyzes collected listener judgments and prints the
//! preference as JSON (see preference.zig).

const std = @import("std");
const perception = @import("root.zig");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    var out_dir: ?[]const u8 = null;
    var corpus_dir: ?[]const u8 = null;
    var judgments: ?[]const u8 = null;
    var key: ?[]const u8 = null;
    var opts: perception.run.Options = .{};
    var i: usize = 1;
    while (i + 1 < args.len) : (i += 2) {
        const flag = args[i];
        const value = args[i + 1];
        if (std.mem.eql(u8, flag, "--out")) {
            out_dir = value;
        } else if (std.mem.eql(u8, flag, "--corpus")) {
            corpus_dir = value;
        } else if (std.mem.eql(u8, flag, "--judgments")) {
            judgments = value;
        } else if (std.mem.eql(u8, flag, "--key")) {
            key = value;
        } else if (std.mem.eql(u8, flag, "--seed")) {
            opts.seed = try std.fmt.parseInt(u64, value, 0);
        } else if (std.mem.eql(u8, flag, "--commit")) {
            opts.commit = value;
        } else break;
    }
    var buf: [4096]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), io, &buf);
    const stdout = &fw.interface;
    const cwd = std.Io.Dir.cwd();

    if (i == args.len and judgments != null and key != null) {
        const key_text = try cwd.readFileAlloc(io, key.?, a, .unlimited);
        const judgment_text = try cwd.readFileAlloc(io, judgments.?, a, .unlimited);
        const p = try perception.preference.analyze(a, key_text, judgment_text, .{ .seed = opts.seed });
        try perception.contracts.jsonl.writeDocument(stdout, p);
        try stdout.flush();
        return if (p.status == .fail) 1 else 0;
    }
    if (i != args.len or out_dir == null) {
        std.debug.print(
            \\usage: b1 --out <dir> [--corpus <dir>] [--seed <n>] [--commit <sha>]
            \\       b1 --judgments <judgments.jsonl> --key <trials_key.jsonl>
            \\
        , .{});
        return 64;
    }
    opts.corpus_path = corpus_dir;

    var corpus = if (corpus_dir) |dir|
        try perception.corpus.load(init.gpa, io, dir, opts.seed)
    else
        try perception.corpus.generate(init.gpa, .{ .seed = opts.seed });
    defer corpus.deinit();

    const result = try perception.run.run(a, io, &corpus, opts);

    try cwd.createDirPath(io, out_dir.?);
    var out = try cwd.openDir(io, out_dir.?, .{});
    defer out.close(io);
    for (result.files) |f| {
        if (std.fs.path.dirname(f.path)) |d| try out.createDirPath(io, d);
        try out.writeFile(io, .{ .sub_path = f.path, .data = f.bytes });
    }
    try out.writeFile(io, .{ .sub_path = "summary.md", .data = result.summary });

    try stdout.writeAll(result.summary);
    try stdout.flush();
    return if (result.report.overall() == .fail) 1 else 0;
}
