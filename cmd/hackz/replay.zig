//! `hackz replay`: feed a WAV performance through an engine in 64-frame
//! blocks, then write out.wav (wet only), trace.jsonl and report.json.
//!
//! Engines: `scripted` plays a render-event script (M4 oracle); `audio`
//! uses engine/audio's `Engine` once lane A exposes it. Every check that
//! cannot run here is reported `unverified`, never `pass`.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("contracts");
const audio = @import("audio");
const video = @import("video");
const build_options = @import("build_options");
const wav = @import("wav.zig");
const collection_dir = @import("collection_dir.zig");
const scripted = @import("scripted.zig");
const ideal_mode = @import("ideal.zig");
const Sample = c.Sample;
const Status = c.run_report.Status;

pub const has_audio_engine = @hasDecl(audio, "Engine");

pub const EngineKind = enum { scripted, audio };

/// Deliberate failures the report must catch (plan §3 E1).
pub const Inject = enum {
    none,
    /// Engine output depends on the next block of input.
    future,
    /// A decision that arrived after its deadline is played anyway.
    expired,
    /// frames.pack is missing.
    missing_proxy,
    /// manifest.json carries an incompatible version.
    corrupt_collection,
};

pub const Options = struct {
    collection_dir: []const u8,
    performance: []const u8,
    out_dir: []const u8,
    engine: EngineKind = .scripted,
    /// render_event JSONL for the scripted engine.
    script: ?[]const u8 = null,
    /// Fixture expected.json: enables the expected-onset check.
    expected: ?[]const u8 = null,
    /// JSON {"trace_sha256","output_sha256"} to compare against.
    golden: ?[]const u8 = null,
    /// Borrow proxy frames from another collection whose sources have the
    /// same hashes (e.g. an audio-only index of fixtures-long plus the
    /// fixture's reference proxies).
    proxies: ?[]const u8 = null,
    /// Proxy frames carry the fixture barcode, so frame identity can be
    /// read back from pixels. Only generated fixtures have it; real
    /// footage leaves identity unverified.
    barcode: bool = false,
    /// Excerpt table (fixtures/long truth.jsonl): enables body recovery.
    truth: ?[]const u8 = null,
    /// Write `golden` from this run instead of comparing.
    bless: bool = false,
    inject: Inject = .none,
    seed: u64 = 0x5C4A_4B1E_0000_0001,
    settings: c.engine.Settings = .{},
};

pub const Golden = struct {
    trace_sha256: []const u8,
    output_sha256: []const u8,
};

/// Silence appended after the performance so scheduled events finish.
pub const tail_samples: usize = 9600;

pub const Outcome = struct {
    overall: Status,
    report_path: []const u8,
};

const Checks = std.ArrayList(c.run_report.Check);

fn add(a: std.mem.Allocator, checks: *Checks, name: []const u8, status: Status, comptime fmt: []const u8, args: anytype) !void {
    try checks.append(a, .{ .name = name, .status = status, .detail = try std.fmt.allocPrint(a, fmt, args) });
}

pub fn hashHex(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &h, .{});
    return std.fmt.allocPrint(a, "sha256:{s}", .{&c.types.hexDigest(h)});
}

const Run = struct {
    output: []f32,
    rec: c.causality.Recorder,
    boundary_reads: ?u64,
};

/// Engine wrapper that cheats by mixing in the next block of input.
fn Peeking(comptime E: type) type {
    return struct {
        inner: E,
        pub var limit: usize = 0;
        pub fn init(gpa: std.mem.Allocator, ctx: *const c.engine.Context) !@This() {
            return .{ .inner = try E.init(gpa, ctx) };
        }
        pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
            self.inner.deinit(gpa);
        }
        pub fn processBlock(self: *@This(), bs: Sample, in: *const [c.block_frames]f32, out: *[c.block_frames]f32, rec: *c.causality.Recorder) void {
            self.inner.processBlock(bs, in, out, rec);
            const next_end: usize = @intCast(bs + 2 * c.block_frames);
            if (next_end > limit) return;
            const ahead: [*]const f32 = in;
            for (out, ahead[c.block_frames .. 2 * c.block_frames]) |*o, x| o.* += 0.001 * x;
        }
    };
}

fn runOnce(comptime E: type, gpa: std.mem.Allocator, ctx: *const c.engine.Context, input: []const f32) !Run {
    const output = try gpa.alloc(f32, input.len);
    errdefer gpa.free(output);
    var rec = try c.causality.Recorder.init(gpa, c.causality.recorder_capacity(input.len));
    errdefer rec.deinit(gpa);
    // Same loop as causality.run, but keeps the engine for its counters.
    var e = try E.init(gpa, ctx);
    defer e.deinit(gpa);
    var i: usize = 0;
    while (i < input.len) : (i += c.block_frames) {
        rec.delivered_end = @intCast(i + c.block_frames);
        e.processBlock(@intCast(i), input[i..][0..c.block_frames], output[i..][0..c.block_frames], &rec);
    }
    if (rec.overflow) return error.RecorderOverflow;
    const inner = if (@hasField(E, "inner")) e.inner else e;
    return .{ .output = output, .rec = rec, .boundary_reads = if (@hasField(@TypeOf(inner), "boundary_reads")) inner.boundary_reads else null };
}

fn freeRun(gpa: std.mem.Allocator, r: *Run) void {
    gpa.free(r.output);
    r.rec.deinit(gpa);
}

fn traceBytes(a: std.mem.Allocator, rec: *const c.causality.Recorder) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    for (rec.items()) |r| switch (r.payload) {
        inline else => |p| try c.jsonl.write(&w.writer, p),
    };
    return w.written();
}

fn percentiles(a: std.mem.Allocator, name: []const u8, values: []f64) !c.run_report.Percentiles {
    std.sort.block(f64, values, {}, std.sort.asc(f64));
    const pick = struct {
        fn f(v: []const f64, q: f64) f64 {
            if (v.len == 0) return 0;
            const idx: usize = @intFromFloat(@ceil(q * @as(f64, @floatFromInt(v.len))) - 1);
            return v[@min(idx, v.len - 1)];
        }
    }.f;
    return .{
        .name = try a.dupe(u8, name),
        .clock = .simulated,
        .count = values.len,
        .p50 = pick(values, 0.50),
        .p95 = pick(values, 0.95),
        .p99 = pick(values, 0.99),
        .max = if (values.len == 0) 0 else values[values.len - 1],
    };
}

/// Read barcode (source_id << 12 | frame index) from a fixture frame.
fn barcode(frame: []const u8, width: usize) u16 {
    var code: u16 = 0;
    for (0..16) |cell| {
        const px = frame[(5 * width + cell * 10 + 5) * 3];
        code = (code << 1) | @intFromBool(px > 127);
    }
    return code;
}

fn videoCheck(a: std.mem.Allocator, checks: *Checks, loaded: *const c.engine.Loaded, rec: *const c.causality.Recorder, use_barcode: bool) !void {
    var any_frames = false;
    for (loaded.manifest.sources) |s| any_frames = any_frames or s.frames.len > 0;
    if (!any_frames) return add(a, checks, "video_cursor", .unverified, "collection has no video", .{});
    if (loaded.frames.len == 0) return add(a, checks, "video_cursor", .fail, "missing proxy: frames.pack not found", .{});
    loaded.validateFrames() catch |err| return add(a, checks, "video_cursor", .fail, "proxy table invalid: {s}", .{@errorName(err)});
    const fixture_frame = 160 * 90 * 3;
    var played: usize = 0;
    var identified: usize = 0;
    for (rec.items()) |r| {
        const e = switch (r.payload) {
            .render => |e| e,
            else => continue,
        };
        if (e.transition == .dropped) continue;
        const s = loaded.manifest.source(e.source_id) orelse
            return add(a, checks, "video_cursor", .fail, "event {d}: unknown source {d}", .{ e.event_id, e.source_id });
        if (s.frames.len == 0) continue; // audio-only source
        const idx = s.frameAt(e.source_cursor) orelse continue; // before first frame: black is correct
        const f = s.frames[idx];
        played += 1;
        if (use_barcode and f.byte_len == fixture_frame) {
            const code = barcode(loaded.frames[f.byte_offset..][0..f.byte_len], 160);
            const want: u16 = @intCast((e.source_id << 12) | @as(u32, @intCast(idx)));
            if (code != want) return add(a, checks, "video_cursor", .fail, "event {d}: frame barcode {x} != {x}", .{ e.event_id, code, want });
            identified += 1;
        }
    }
    try add(a, checks, "video_cursor", .pass, "{d} played events resolve to a proxy frame; {d} verified by barcode (trace level{s})", .{ played, identified, if (use_barcode) "" else "; no barcodes in real footage" });
}

/// M4: drive lane D's player from the actual render events, write
/// preview.mp4 and video.jsonl, and verify the frame on screen at every
/// refresh against the barcode of the source and frame it should show.
fn previewCheck(
    a: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    out: std.Io.Dir,
    loaded: *const c.engine.Loaded,
    rec: *const c.causality.Recorder,
    duration: usize,
    use_barcode: bool,
    checks: *Checks,
    pcts: *std.ArrayList(c.run_report.Percentiles),
    misses: *c.run_report.Misses,
    evidence: *std.ArrayList([]const u8),
) !void {
    const name = "video_preview";
    if (loaded.frames.len == 0) {
        var any = false;
        for (loaded.manifest.sources) |s| any = any or s.frames.len > 0;
        return add(a, checks, name, if (any) .fail else .unverified, "{s}", .{if (any) "missing proxy: frames.pack not found" else "collection has no video"});
    }
    var events: std.ArrayList(c.RenderEvent) = .empty;
    for (rec.items()) |r| switch (r.payload) {
        .render => |e| try events.append(a, e),
        else => {},
    };
    var st = video.renderPreview(gpa, io, loaded, events.items, out, .{ .duration = @intCast(duration), .barcode = if (use_barcode) .fixture else null }) catch |err|
        return add(a, checks, name, .fail, "renderPreview: {s}", .{@errorName(err)});
    defer st.deinit(gpa);
    misses.frame_misses += st.frames_held;
    try evidence.append(a, "video.jsonl");
    if (st.mp4_written) try evidence.append(a, "preview.mp4");
    const lat = try a.alloc(f64, st.cuts.samples.len);
    for (lat, st.cuts.samples) |*d, x| d.* = @floatFromInt(x);
    try pcts.append(a, try percentiles(a, "video_cut_to_frame_samples", lat));
    const status: Status = if (st.identity_mismatches > 0) .fail else if (st.identity_checked == 0) .unverified else .pass;
    if (!use_barcode) return add(a, checks, name, .unverified, "{d} refreshes, {d} shown, {d} held, {d} obsolete dropped; frame identity not checkable without fixture barcodes; mp4 {s}", .{ st.refreshes.len, st.frames_shown, st.frames_held, st.obsolete_dropped, if (st.mp4_written) "written" else "not written" });
    try add(a, checks, name, status, "{d} refreshes, {d} shown, {d} held, {d} obsolete dropped; identity {d} checked, {d} mismatched{s}{s}; mp4 {s}", .{
        st.refreshes.len,                                 st.frames_shown,        st.frames_held,                              st.obsolete_dropped,
        st.identity_checked,                              st.identity_mismatches, if (st.first_mismatch != null) ": " else "", st.first_mismatch orelse "",
        if (st.mp4_written) "written" else "not written",
    });
}

pub fn replay(gpa: std.mem.Allocator, io: std.Io, opts: Options) !Outcome {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, opts.out_dir);
    var out = try cwd.openDir(io, opts.out_dir, .{});
    defer out.close(io);

    var checks: Checks = .empty;
    var pcts: std.ArrayList(c.run_report.Percentiles) = .empty;
    var misses: c.run_report.Misses = .{};
    var inputs: std.ArrayList(c.run_report.InputHash) = .empty;
    var evidence: std.ArrayList([]const u8) = .empty;
    const limit: std.Io.Limit = .limited(1 << 32);

    // Performance.
    const perf_bytes = try cwd.readFileAlloc(io, opts.performance, a, limit);
    try inputs.append(a, .{ .path = opts.performance, .hash = try hashHex(a, perf_bytes) });
    const perf = try wav.decode(a, perf_bytes);
    const blocks = (perf.len + tail_samples + c.block_frames - 1) / c.block_frames;
    const input = try a.alloc(f32, blocks * c.block_frames);
    @memset(input, 0);
    @memcpy(input[0..perf.len], perf);

    // Collection.
    if (opts.inject == .corrupt_collection) try corruptCollection(a, io, opts.collection_dir);
    if (opts.inject == .missing_proxy) {
        var d = try cwd.openDir(io, opts.collection_dir, .{});
        defer d.close(io);
        d.deleteFile(io, "frames.pack") catch {};
    }
    const loaded_or = collection_dir.load(a, io, opts.collection_dir);
    var loaded = loaded_or catch |err| {
        try add(a, &checks, "collection", .fail, "cannot load {s}: {s}", .{ opts.collection_dir, @errorName(err) });
        return finish(a, io, out, opts, &checks, &pcts, misses, &inputs, &evidence);
    };
    if (opts.proxies) |donor_dir| {
        const n = borrowProxies(a, io, &loaded, donor_dir) catch |err| {
            try add(a, &checks, "collection", .fail, "cannot borrow proxies from {s}: {s}", .{ donor_dir, @errorName(err) });
            return finish(a, io, out, opts, &checks, &pcts, misses, &inputs, &evidence);
        };
        try inputs.append(a, .{ .path = donor_dir, .hash = try std.fmt.allocPrint(a, "proxies for {d} sources", .{n}) });
    }
    try add(a, &checks, "collection", .pass, "{d} sources, {d} samples, {d} fragments", .{ loaded.manifest.sources.len, loaded.pcm.len, loaded.fragments.len });
    {
        var d = try cwd.openDir(io, opts.collection_dir, .{});
        defer d.close(io);
        try inputs.append(a, .{ .path = try std.fs.path.join(a, &.{ opts.collection_dir, "manifest.json" }), .hash = try hashHex(a, try d.readFileAlloc(io, "manifest.json", a, limit)) });
    }

    // Script.
    var script: std.ArrayList(c.RenderEvent) = .empty;
    if (opts.script) |path| {
        const bytes = try cwd.readFileAlloc(io, path, a, limit);
        try inputs.append(a, .{ .path = path, .hash = try hashHex(a, bytes) });
        var it = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (it.next()) |line| try script.append(a, try c.jsonl.parse(c.RenderEvent, a, line));
    }
    if (opts.inject == .expired) {
        for (script.items) |*e| if (e.transition == .dropped) {
            e.transition = .crossfade;
            e.fallback = .none;
            e.actual_sample = e.ready_sample;
            break;
        };
    }
    var engine = opts.engine;
    if (opts.settings.mode == .ideal) {
        // Planned frame by frame from the performance, then played by the
        // scripted engine.
        script.clearRetainingCapacity();
        try script.appendSlice(a, try ideal_mode.plan(a, &loaded, input));
        engine = .scripted;
        try add(a, &checks, "ideal_mode", .pass, "--mode ideal: {d} events, one per 10 ms frame, played 10 ms later than the audio engine would", .{script.items.len});
    }
    const ctx: c.engine.Context = .{ .collection = &loaded, .settings = opts.settings, .script = script.items };

    if (opts.settings.mode == .beats and engine == .audio) {
        var index = try audio.beats.Index.build(gpa, &loaded);
        defer index.deinit(gpa);
        audio.beats.Engine.lent = &index;
        defer audio.beats.Engine.lent = null;
        try add(a, &checks, "beats_mode", if (index.reps.len > 0) .pass else .fail, "--mode beats: {d:.1} BPM, {d} sixteenth-long units of {d:.0} ms (8 start offsets per sixteenth), {d} distinct sounds; each slice of input plays one slice ({d:.0} ms) later", .{
            index.bpm, index.units.len, @as(f64, @floatFromInt(index.slice_len)) / 48.0, index.reps.len, @as(f64, @floatFromInt(index.slice_len + audio.beats.delay)) / 48.0,
        });
        try runChecks(audio.beats.Engine, a, gpa, io, out, opts, &ctx, input, perf.len, &checks, &pcts, &misses, &evidence);
        return finish(a, io, out, opts, &checks, &pcts, misses, &inputs, &evidence);
    }

    switch (engine) {
        .scripted => try runChecks(scripted.Engine, a, gpa, io, out, opts, &ctx, input, perf.len, &checks, &pcts, &misses, &evidence),
        .audio => if (has_audio_engine) {
            try runChecks(audio.Engine, a, gpa, io, out, opts, &ctx, input, perf.len, &checks, &pcts, &misses, &evidence);
        } else {
            try add(a, &checks, "engine", .unverified, "engine/audio has no Engine yet", .{});
        },
    }
    return finish(a, io, out, opts, &checks, &pcts, misses, &inputs, &evidence);
}

pub fn borrowProxies(a: std.mem.Allocator, io: std.Io, loaded: *c.engine.Loaded, donor_dir: []const u8) !usize {
    const donor = try collection_dir.load(a, io, donor_dir);
    const sources = try a.dupe(c.Source, loaded.manifest.sources);
    var n: usize = 0;
    for (sources) |*s| {
        for (donor.manifest.sources) |d| {
            if (!std.mem.eql(u8, s.hash, d.hash)) continue;
            s.time_base = d.time_base;
            s.audio_pts_origin = d.audio_pts_origin;
            s.video_pts_origin = d.video_pts_origin;
            s.frames = d.frames;
            s.proxy_codec = d.proxy_codec;
            s.proxy_width = d.proxy_width;
            s.proxy_height = d.proxy_height;
            n += 1;
            break;
        }
    }
    if (n == 0) return error.NoMatchingSources;
    loaded.manifest.sources = sources;
    loaded.frames = donor.frames;
    try loaded.validateFrames();
    return n;
}

fn corruptCollection(a: std.mem.Allocator, io: std.Io, dir_path: []const u8) !void {
    var d = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer d.close(io);
    const m = try d.readFileAlloc(io, "manifest.json", a, .limited(1 << 30));
    const needle = "\"version\": 1";
    const at = std.mem.indexOf(u8, m, needle) orelse return error.UnexpectedManifest;
    const bad = try std.mem.concat(a, u8, &.{ m[0..at], "\"version\": 999", m[at + needle.len ..] });
    try d.writeFile(io, .{ .sub_path = "manifest.json", .data = bad });
}

fn runChecks(
    comptime Base: type,
    a: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    out: std.Io.Dir,
    opts: Options,
    ctx: *const c.engine.Context,
    input: []const f32,
    perf_len: usize,
    checks: *Checks,
    pcts: *std.ArrayList(c.run_report.Percentiles),
    misses: *c.run_report.Misses,
    evidence: *std.ArrayList([]const u8),
) !void {
    if (opts.inject == .future) {
        Peeking(Base).limit = input.len;
        return runChecksWith(Peeking(Base), a, gpa, io, out, opts, ctx, input, perf_len, checks, pcts, misses, evidence);
    }
    return runChecksWith(Base, a, gpa, io, out, opts, ctx, input, perf_len, checks, pcts, misses, evidence);
}

fn runChecksWith(
    comptime E: type,
    a: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    out: std.Io.Dir,
    opts: Options,
    ctx: *const c.engine.Context,
    input: []const f32,
    perf_len: usize,
    checks: *Checks,
    pcts: *std.ArrayList(c.run_report.Percentiles),
    misses: *c.run_report.Misses,
    evidence: *std.ArrayList([]const u8),
) !void {
    const Eng = E;

    var run = try runOnce(Eng, gpa, ctx, input);
    defer freeRun(gpa, &run);
    const trace = try traceBytes(a, &run.rec);
    const out_wav = try wav.encode(a, run.output);
    try out.writeFile(io, .{ .sub_path = "trace.jsonl", .data = trace });
    try out.writeFile(io, .{ .sub_path = "out.wav", .data = out_wav });
    try evidence.appendSlice(a, &.{ "out.wav", "trace.jsonl" });
    const trace_hash = try hashHex(a, trace);
    const out_hash = try hashHex(a, out_wav);

    // Determinism: a second run is byte-identical.
    {
        var again = try runOnce(Eng, gpa, ctx, input);
        defer freeRun(gpa, &again);
        const t2 = try hashHex(a, try traceBytes(a, &again.rec));
        const o2 = try hashHex(a, try wav.encode(a, again.output));
        const same = std.mem.eql(u8, t2, trace_hash) and std.mem.eql(u8, o2, out_hash);
        try add(a, checks, "determinism", if (same) .pass else .fail, "trace {s}, output {s}", .{ trace_hash, out_hash });
    }

    // Causality at evenly spaced block boundaries, against the run above
    // (determinism just showed it reproduces).
    {
        var status: Status = .pass;
        var detail: []const u8 = "";
        var compared: usize = 0;
        const cuts = 8;
        for (1..cuts) |k| {
            const cut = (input.len * k / cuts) / c.block_frames * c.block_frames;
            const r = c.causality.expectCausalAgainst(Eng, gpa, ctx, input, run.output, run.rec.items(), cut, opts.seed +% k) catch |err| {
                status = .fail;
                detail = try std.fmt.allocPrint(a, "cut at {d}: {s}", .{ cut, @errorName(err) });
                break;
            };
            compared += r.compared;
        }
        if (status == .pass) detail = try std.fmt.allocPrint(a, "{d} cuts, {d} records identical with the future replaced by noise", .{ cuts - 1, compared });
        try add(a, checks, "causality", status, "{s}", .{detail});
    }

    // Timing and stale decisions from the trace.
    var slack: std.ArrayList(f64) = .empty;
    var placement: std.ArrayList(f64) = .empty;
    var stale_played: usize = 0;
    var bad_cursor: usize = 0;
    var attacks: usize = 0;
    var misplaced: usize = 0;
    for (run.rec.items()) |r| {
        const e = switch (r.payload) {
            .render => |e| e,
            else => continue,
        };
        if (e.fallback != .none) misses.fallbacks += 1;
        const late = e.ready_sample > e.due_sample;
        if (late and e.fallback == .none and e.transition != .dropped) stale_played += 1;
        if (late) {
            if (e.transition == .attack or e.fallback == .attack_deadline) misses.late_attacks += 1 else misses.late_bodies += 1;
        }
        if (e.transition != .dropped) {
            const s = ctx.collection.manifest.source(e.source_id);
            if (s == null or e.source_cursor < 0 or e.source_cursor >= s.?.len()) bad_cursor += 1;
        }
        if (e.transition == .attack) {
            attacks += 1;
            try slack.append(a, @floatFromInt(e.slack()));
            const pe = e.placementError() orelse 0;
            try placement.append(a, @floatFromInt(pe));
            if (pe != 0) misplaced += 1;
        }
    }
    try pcts.append(a, try percentiles(a, "attack_slack_samples", slack.items));
    try pcts.append(a, try percentiles(a, "attack_placement_error_samples", placement.items));
    try add(a, checks, "stale_decisions_never_play", if (stale_played == 0) .pass else .fail, "{d} late decisions played without a fallback", .{stale_played});
    try add(a, checks, "attack_placement_exact", if (attacks == 0) .unverified else if (misplaced == 0) .pass else .fail, "{d} of {d} attacks off their due sample", .{ misplaced, attacks });
    const boundary_fail = bad_cursor > 0 or (run.boundary_reads orelse 0) > 0;
    try add(a, checks, "source_boundaries", if (boundary_fail) .fail else .pass, "{d} cursors outside their source; {s} renderer reads past pcm_end", .{ bad_cursor, if (run.boundary_reads) |n| try std.fmt.allocPrint(a, "{d}", .{n}) else "unreported" });

    // Dry leakage: with silent PCM the output must be silent.
    {
        const silent_pcm = try a.alloc(i16, ctx.collection.pcm.len);
        @memset(silent_pcm, 0);
        var silent = ctx.collection.*;
        silent.pcm = silent_pcm;
        var sctx = ctx.*;
        sctx.collection = &silent;
        var r = try runOnce(Eng, gpa, &sctx, input);
        defer freeRun(gpa, &r);
        var peak: f32 = 0;
        for (r.output) |x| peak = @max(peak, @abs(x));
        try add(a, checks, "no_dry_leakage", if (peak == 0) .pass else .fail, "peak {d} with a silent collection", .{peak});
    }

    try videoCheck(a, checks, ctx.collection, &run.rec, opts.barcode);
    try previewCheck(a, gpa, io, out, ctx.collection, &run.rec, input.len, opts.barcode, checks, pcts, misses, evidence);

    // Expected onsets (fixture).
    if (opts.expected) |path| {
        const fixture = @import("fixture");
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 26));
        const exp = try std.json.parseFromSliceLeaky(fixture.tiny.Expected, a, bytes, .{ .ignore_unknown_fields = true });
        // Onset estimates may be off by the 1 ms residual attack
        // alignment of spec §3; placement on the scheduled sample is exact.
        var found: usize = 0;
        var worst: Sample = 0;
        for (exp.performance_hits) |h| {
            var best: ?Sample = null;
            for (run.rec.items()) |r| switch (r.payload) {
                .render => |e| if (e.transition == .attack and e.actual_sample == e.due_sample) {
                    const err = @as(Sample, @intCast(@abs(e.due_sample - h.due_sample)));
                    if (err <= onset_tolerance and (best == null or err < best.?)) best = err;
                },
                else => {},
            };
            if (best) |b| {
                found += 1;
                worst = @max(worst, b);
            }
        }
        const n = exp.performance_hits.len;
        try add(a, checks, "expected_onsets", if (found == n) .pass else .fail, "{d} of {d} expected hits played within {d} samples of onset + {d} (largest error {d})", .{ found, n, onset_tolerance, c.schedule_offset, worst });
    }

    // Golden trace and output hashes.
    if (opts.golden) |path| {
        if (opts.bless) {
            var w: std.Io.Writer.Allocating = .init(a);
            try c.jsonl.writeDocument(&w.writer, Golden{ .trace_sha256 = trace_hash, .output_sha256 = out_hash });
            if (std.fs.path.dirname(path)) |d| try std.Io.Dir.cwd().createDirPath(io, d);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = w.written() });
            try add(a, checks, "golden_hashes", .unverified, "blessed {s}", .{path});
        } else if (std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 16))) |bytes| {
            const g = try std.json.parseFromSliceLeaky(Golden, a, bytes, .{});
            const ok = std.mem.eql(u8, g.trace_sha256, trace_hash) and std.mem.eql(u8, g.output_sha256, out_hash);
            try add(a, checks, "golden_hashes", if (ok) .pass else .fail, "trace {s} output {s} vs {s}", .{ trace_hash, out_hash, path });
        } else |_| {
            try add(a, checks, "golden_hashes", .unverified, "no golden file at {s}", .{path});
        }
    }

    // Body recovery (spec §9.3): with the performance stitched from the
    // collection itself, body decisions should land on the true source
    // within ±10 ms.
    if (opts.truth) |path| {
        const fixture = @import("fixture");
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 24));
        var truth: std.ArrayList(fixture.long.Truth) = .empty;
        var it = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (it.next()) |line| try truth.append(a, try c.jsonl.parse(fixture.long.Truth, a, line));
        const r = try bodyRecovery(gpa, ctx.collection, truth.items, run.rec.items());
        const pct = struct {
            fn f(n: usize, d: usize) f64 {
                return if (d == 0) 0 else 100.0 * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(d));
            }
        }.f;
        // Pass/fail is judged on uniquely identifiable queries when the
        // collection has body fragments; otherwise (scripted oracle runs)
        // on every scored decision.
        const judged_n = if (r.examined > 0) r.identifiable_correct else r.correct;
        const judged_d = if (r.examined > 0) r.identifiable else r.scored;
        const status: Status = if (judged_d < 100) .unverified else if (pct(judged_n, judged_d) >= 95.0) .pass else .fail;
        try add(a, checks, "body_recovery_95pct", status, "identifiable: {d} of {d} ({d:.1}%, from {d} sampled decisions, margin {d:.2}); all non-silent: {d} of {d} ({d:.1}%) on the true source within {d} samples", .{ r.identifiable_correct, r.identifiable, pct(r.identifiable_correct, r.identifiable), r.examined, unique_margin, r.correct, r.scored, pct(r.correct, r.scored), recovery_tolerance });
    } else {
        try add(a, checks, "body_recovery_95pct", .unverified, "needs a performance stitched from the collection (--truth, fixtures-long)", .{});
    }
    _ = perf_len;
}

pub const Recovery = struct {
    /// Non-silent body decisions with a known true position.
    scored: usize = 0,
    correct: usize = 0,
    /// Subset whose query vector is uniquely identifiable: its nearest
    /// body fragment near the truth beats every fragment elsewhere by
    /// `unique_margin` (spec §9.3 "uniquely identifiable").
    identifiable: usize = 0,
    identifiable_correct: usize = 0,
    /// Decisions examined for identifiability (sampled for speed).
    examined: usize = 0,
};

pub const recovery_tolerance: Sample = 480; // 10 ms
/// Residual attack alignment allowance (spec §3: 1 ms).
pub const onset_tolerance: Sample = 48;
/// Distance ratio the truth must win by to count as identifiable; the
/// same 10% the selector requires to switch during sustained sounds.
pub const unique_margin: f32 = 1.10;
/// At most this many decisions are examined for identifiability.
pub const max_examined: usize = 4000;

fn l1(a: []const f32, b: []const f32) f32 {
    var d: f32 = 0;
    for (a, b) |x, y| d += @abs(x - y);
    return d;
}

pub fn bodyRecovery(gpa: std.mem.Allocator, loaded: *const c.engine.Loaded, truth: anytype, records: []const c.causality.Record) !Recovery {
    var r: Recovery = .{};
    var queries: std.AutoHashMapUnmanaged(c.EventId, c.Vector) = .empty;
    defer queries.deinit(gpa);
    for (records) |rec| switch (rec.payload) {
        .query => |q| if (q.kind == .body) try queries.put(gpa, q.event_id, q.vector),
        else => {},
    };
    var body_frags: usize = 0;
    for (loaded.fragments) |f| body_frags += @intFromBool(f.kind == .body);

    // Count candidates first so identifiability can be sampled evenly.
    var total: usize = 0;
    for (records) |rec| switch (rec.payload) {
        .render => |e| total += @intFromBool((e.transition == .@"continue" or e.transition == .crossfade) and e.actual_sample >= 0),
        else => {},
    };
    const stride = @max(1, (total + max_examined - 1) / max_examined);
    var seen: usize = 0;

    for (records) |rec| {
        const e = switch (rec.payload) {
            .render => |e| e,
            else => continue,
        };
        if (e.transition != .@"continue" and e.transition != .crossfade) continue;
        if (e.actual_sample < 0) continue;
        seen += 1;
        const i = e.actual_sample - c.schedule_offset;
        for (truth) |t| {
            if (i < t.perf_start or i >= t.perf_start + t.len) continue;
            const ideal = t.source_sample + (i - t.perf_start);
            const s = loaded.manifest.source(t.source_id) orelse break;
            const pcm = loaded.sourcePcm(s);
            const lo: usize = @intCast(@max(0, ideal - 120));
            const hi: usize = @intCast(@min(s.len(), ideal + 120));
            var peak: u16 = 0;
            for (pcm[lo..hi]) |x| peak = @max(peak, @abs(x));
            if (peak < 300) break; // silent: not scored
            r.scored += 1;
            const ok = e.source_id == t.source_id and @abs(e.source_cursor - ideal) <= recovery_tolerance;
            if (ok) r.correct += 1;

            if (body_frags == 0 or seen % stride != 0) break;
            const qv = queries.get(e.event_id) orelse break;
            r.examined += 1;
            var near: f32 = std.math.inf(f32);
            var far: f32 = std.math.inf(f32);
            for (loaded.fragments) |f| {
                if (f.kind != .body) continue;
                const d = l1(qv.slice(), f.vector.slice());
                const at_truth = f.source_id == t.source_id and @abs(f.source_sample - ideal) <= recovery_tolerance;
                if (at_truth) near = @min(near, d) else far = @min(far, d);
            }
            if (near * unique_margin <= far) {
                r.identifiable += 1;
                if (ok) r.identifiable_correct += 1;
            }
            break;
        }
    }
    return r;
}

fn finish(
    a: std.mem.Allocator,
    io: std.Io,
    out: std.Io.Dir,
    opts: Options,
    checks: *Checks,
    pcts: *std.ArrayList(c.run_report.Percentiles),
    misses: c.run_report.Misses,
    inputs: *std.ArrayList(c.run_report.InputHash),
    evidence: *std.ArrayList([]const u8),
) !Outcome {
    for (unrun_checks) |u| try add(a, checks, u[0], .unverified, "{s}", .{u[1]});
    try evidence.append(a, "report.json");
    const report: c.RunReport = .{
        .commit = build_options.commit,
        .machine = .{ .os = @tagName(builtin.os.tag), .arch = @tagName(builtin.cpu.arch), .cpu = builtin.cpu.model.name, .zig_version = builtin.zig_version_string },
        .mode = .replay,
        .seed = opts.seed,
        .inputs = inputs.items,
        .percentiles = pcts.items,
        .misses = misses,
        .evidence = evidence.items,
        .checks = checks.items,
    };
    var w: std.Io.Writer.Allocating = .init(a);
    try c.jsonl.writeDocument(&w.writer, report);
    try out.writeFile(io, .{ .sub_path = "report.json", .data = w.written() });
    return .{ .overall = report.overall(), .report_path = "report.json" };
}

/// Checks that need hardware or people. They stay unverified here; the
/// test kit in testkit/ explains how to run each one.
pub const unrun_checks = [_][2][]const u8{
    .{ "live_callback_p99_below_0.4ms", "needs the reference Mac and Core Audio adapter (testkit/live.md)" },
    .{ "live_zero_underruns_30min", "needs the reference Mac (testkit/live.md)" },
    .{ "analog_latency_p95_15ms", "needs the electrical loopback rig (testkit/physical.md)" },
    .{ "display_lag_p95_33ms", "needs a photodiode on the reference display (testkit/physical.md)" },
    .{ "listener_preference_60pct", "needs 12 listeners x 60 trials (testkit/listening.md)" },
};
