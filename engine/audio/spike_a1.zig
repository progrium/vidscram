//! Spike A1: can a hit reach the output on time? (plan §3)
//!
//! A three-sample trigger with no database, driven through the fake duplex
//! device. Three experiments, each usable from a test and from `main`:
//!
//!   sweep  one hit at each of the 64 block offsets, for each resident
//!          sound and each worker handoff from 1 to 5 callbacks and
//!          "never". Late results are forced to name a different sound
//!          than the fallback, so a stale result that played would be
//!          audible in the comparison.
//!   soak   many hits at random offsets, levels and handoffs in one run.
//!   wall   the same core with a real worker thread and callbacks released
//!          on a wall-clock schedule, optionally under CPU load.
//!
//! Every run is checked the same way: each attack starts at exactly its
//! due sample, a missed deadline plays the preselected fallback, and the
//! output equals, bit for bit, a reference render built from the render
//! events alone.
//!
//! Run it without touching build.zig:
//!
//!     zig run -OReleaseFast --dep contracts --dep clock --dep dsp --dep fixture \
//!       -Mroot=engine/audio/spike_a1.zig -Mcontracts=contracts/contracts.zig \
//!       --dep contracts -Mclock=engine/clock/root.zig \
//!       --dep contracts --dep fixture -Mdsp=engine/dsp/root.zig \
//!       --dep contracts -Mfixture=fixtures/fixture.zig -- <out-dir> [wall-seconds] [commit]

const std = @import("std");
const builtin = @import("builtin");
const contracts = @import("contracts");
const clock = @import("clock");
const fixture = @import("fixture");
const Sample = contracts.Sample;
const block = contracts.block_frames;
const audio = @import("root.zig");
const Bank = audio.Bank;
const Recorder = contracts.causality.Recorder;

pub const seed: u64 = 0xA1_5C4A_4B1E_0001;
pub const noise_floor: f32 = 0.001;

pub const Error = error{A1Violation};

fn violation(comptime fmt: []const u8, args: anytype) Error {
    std.debug.print("A1 violation: " ++ fmt ++ "\n", args);
    return error.A1Violation;
}

/// The tiny fixture's collection, kept alive for engines that play from it.
pub const Rig = struct {
    fx: fixture.tiny.Fixture,
    loaded: contracts.engine.Loaded,
    ctx: contracts.engine.Context,

    pub fn create(gpa: std.mem.Allocator) !*Rig {
        const rig = try gpa.create(Rig);
        errdefer gpa.destroy(rig);
        rig.fx = try fixture.tiny.generate(gpa);
        errdefer rig.fx.deinit();
        rig.loaded = try rig.fx.collection();
        rig.ctx = .{ .collection = &rig.loaded };
        return rig;
    }

    pub fn destroy(rig: *Rig, gpa: std.mem.Allocator) void {
        rig.fx.deinit();
        gpa.destroy(rig);
    }
};

pub const Hit = struct {
    /// Resident whose own recording is performed.
    sound: u8,
    onset: Sample,
    level: f32,
};

/// A performance: the noise floor plus each hit's resident recording,
/// scaled by its level.
pub fn makeInput(gpa: std.mem.Allocator, bank: *const Bank, hits: []const Hit, len: usize, noise_seed: u64) ![]f32 {
    const out = try gpa.alloc(f32, len);
    var rng = contracts.SplitMix64.init(noise_seed);
    for (out) |*s| s.* = noise_floor * @as(f32, @floatCast(rng.signed()));
    for (hits) |h| {
        const res = bank.residents[h.sound];
        var pos: Sample = 0;
        while (pos < res.len) : (pos += 1) {
            const at: usize = @intCast(h.onset + pos);
            if (at >= len) break;
            out[at] += h.level * bank.sample(h.sound, pos);
        }
    }
    return out;
}

fn renderEvents(gpa: std.mem.Allocator, rec: *const Recorder) ![]contracts.RenderEvent {
    var list: std.ArrayList(contracts.RenderEvent) = .empty;
    errdefer list.deinit(gpa);
    for (rec.items()) |r| switch (r.payload) {
        .render => |e| try list.append(gpa, e),
        else => {},
    };
    return list.toOwnedSlice(gpa);
}

fn residentIndex(bank: *const Bank, e: contracts.RenderEvent) ?u8 {
    for (bank.slice(), 0..) |r, i| {
        if (r.source_id == e.source_id and r.source_sample == e.source_cursor) return @intCast(i);
    }
    return null;
}

/// Checks shared by every experiment: the events are self-consistent and
/// they explain the output exactly.
fn checkRun(gpa: std.mem.Allocator, bank: *const Bank, render: audio.core.Render, events: []const contracts.RenderEvent, output: []const f32) !void {
    for (events) |e| switch (e.transition) {
        .attack => {
            if (e.actual_sample != e.due_sample) return violation("event {d} played at {d}, due {d}", .{ e.event_id, e.actual_sample, e.due_sample });
            if (e.ready_sample > e.due_sample) return violation("event {d} played a late decision", .{e.event_id});
            switch (e.fallback) {
                .none => {},
                // The callback decides the fallback at the start of the due block.
                .attack_deadline => if (e.ready_sample != clock.blockStart(e.due_sample)) return violation("event {d} fallback decided at {d}", .{ e.event_id, e.ready_sample }),
                else => return violation("event {d} unexpected fallback", .{e.event_id}),
            }
        },
        .dropped => if (e.actual_sample != -1) return violation("dropped event {d} has an output sample", .{e.event_id}),
        .fade_out => {},
        else => return violation("event {d} unexpected transition", .{e.event_id}),
    };
    const ref = try gpa.alloc(f32, output.len);
    defer gpa.free(ref);
    audio.reference.render(bank, render, events, ref) catch return violation("events cannot be rendered", .{});
    if (!std.mem.eql(u8, std.mem.sliceAsBytes(ref), std.mem.sliceAsBytes(output))) {
        const at = for (ref, output, 0..) |a, b, i| {
            if (@as(u32, @bitCast(a)) != @as(u32, @bitCast(b))) break i;
        } else 0;
        return violation("output differs from the trace at sample {d}", .{at});
    }
}

// ---------------------------------------------------------------------------
// Sweep

pub const Trial = struct {
    pub const jsonl_type = "a1_trial";

    sound: u8,
    block_offset: u8,
    /// Callbacks from query to drain; 0 means the result never arrives.
    handoff: u32,
    true_onset: Sample,
    detected_onset: Sample,
    onset_error: Sample,
    observation_end: Sample,
    /// Sample time the query was issued (block-rounded observation end).
    query_at: Sample,
    rounding: Sample,
    ready: Sample,
    due: Sample,
    actual: Sample,
    /// due - ready of what played. For a fallback this is the due sample's
    /// offset in its block.
    slack: Sample,
    /// due - ready of the worker's result, played or not. Negative: late.
    /// Null when the result never arrives.
    worker_slack: ?Sample,
    fallback: contracts.Fallback,
    played_sound: u8,
    stale_dropped: u32,
};

pub const sweep_handoffs = [_]u32{ 1, 2, 3, 4, 5, 0 };
const sweep_len = 64 * 320;
const sweep_base: Sample = 64 * 20;

pub fn sweepTrial(gpa: std.mem.Allocator, rig: *const Rig, sound: u8, k: u8, handoff: u32) !Trial {
    const sched: clock.Schedule = .{};
    var opts: audio.Options = .{ .handoff = .{ .fixed = handoff } };
    var engine = audio.Engine.initOptions(&rig.ctx, opts);
    const bank = &engine.bank;
    if (bank.count != 3) return violation("expected three residents, found {d}", .{bank.count});
    // From three callbacks on, the worker names another sound than the one
    // performed. If it is on time that sound must play; if it is late it
    // must not.
    const wrong: u8 = (sound + 1) % bank.count;
    if (handoff == 0 or handoff >= 3) {
        opts.forced_resident = wrong;
        engine = audio.Engine.initOptions(&rig.ctx, opts);
    }

    const true_onset = sweep_base + k;
    const input = try makeInput(gpa, bank, &.{.{ .sound = sound, .onset = true_onset, .level = 0.5 }}, sweep_len, seed ^ (@as(u64, sound) << 8 | k));
    defer gpa.free(input);
    const output = try gpa.alloc(f32, sweep_len);
    defer gpa.free(output);
    var rec = try Recorder.init(gpa, 64);
    defer rec.deinit(gpa);
    audio.runFake(&engine, input, output, &rec);
    if (rec.overflow) return violation("recorder overflow", .{});

    const events = try renderEvents(gpa, &rec);
    defer gpa.free(events);
    try checkRun(gpa, bank, opts.core.render, events, output);

    var attack: ?contracts.RenderEvent = null;
    var stale: ?contracts.RenderEvent = null;
    var attacks: u32 = 0;
    var stales: u32 = 0;
    for (events) |e| switch (e.transition) {
        .attack => {
            attack = e;
            attacks += 1;
        },
        .dropped => {
            if (e.fallback != .stale_event) return violation("unexpected drop reason", .{});
            stale = e;
            stales += 1;
        },
        else => {},
    };
    var query_at: ?Sample = null;
    for (rec.items()) |r| switch (r.payload) {
        .query => |q| {
            if (!q.isWellFormed()) return violation("malformed query", .{});
            query_at = r.emitted_at;
        },
        else => {},
    };
    if (attacks != 1) return violation("sound {d} offset {d}: {d} attacks", .{ sound, k, attacks });
    const a = attack.?;
    const detected = a.due_sample - sched.offset;
    const b = sched.budget(detected, @max(handoff, 1));
    const late = handoff == 0 or handoff > b.max_handoff;
    const played = residentIndex(bank, a) orelse return violation("played an unknown source", .{});

    if (a.observation_end != sched.observationEnd(detected)) return violation("observation end", .{});
    if (query_at != sched.queryBoundary(detected)) return violation("query issued at {?d}, expected {d}", .{ query_at, sched.queryBoundary(detected) });
    if (late) {
        if (a.fallback != .attack_deadline) return violation("offset {d} handoff {d}: late result not replaced by fallback", .{ k, handoff });
        if (played != sound) return violation("fallback chose sound {d} for {d}", .{ played, sound });
        if (stales != @intFromBool(handoff != 0)) return violation("offset {d} handoff {d}: {d} stale drops", .{ k, handoff, stales });
        if (stale) |s| if (s.ready_sample != sched.ready(detected, handoff) or s.event_id != a.event_id) return violation("stale drop record", .{});
    } else {
        if (a.fallback != .none) return violation("offset {d} handoff {d}: on-time result fell back", .{ k, handoff });
        if (a.ready_sample != sched.ready(detected, handoff)) return violation("ready {d}, expected {d}", .{ a.ready_sample, sched.ready(detected, handoff) });
        if (played != (opts.forced_resident orelse sound)) return violation("sound {d} offset {d} handoff {d} matched {d}", .{ sound, k, handoff, played });
        if (stales != 0) return violation("on-time result dropped", .{});
    }
    // Nothing sounds before the attack, and the attack is there.
    for (output[0..@intCast(a.actual_sample)]) |s| if (s != 0) return violation("output before the attack", .{});
    var energy: f32 = 0;
    for (output[@intCast(a.actual_sample)..][0..168]) |s| energy += s * s;
    if (energy == 0) return violation("attack is silent", .{});

    return .{
        .sound = sound,
        .block_offset = k,
        .handoff = handoff,
        .true_onset = true_onset,
        .detected_onset = detected,
        .onset_error = detected - true_onset,
        .observation_end = a.observation_end,
        .query_at = query_at.?,
        .rounding = b.rounding,
        .ready = a.ready_sample,
        .due = a.due_sample,
        .actual = a.actual_sample,
        .slack = a.slack(),
        .worker_slack = if (handoff == 0) null else b.slack,
        .fallback = a.fallback,
        .played_sound = played,
        .stale_dropped = stales,
    };
}

pub const HandoffSummary = struct {
    handoff: u32,
    trials: u32 = 0,
    on_time: u32 = 0,
    fallbacks: u32 = 0,
    stale_dropped: u32 = 0,
    /// Over the worker's result, played or not.
    min_worker_slack: ?Sample = null,
    max_worker_slack: ?Sample = null,
    /// Block offset where the minimum occurs.
    min_at_offset: u8 = 0,
};

pub const SweepSummary = struct {
    trials: u32 = 0,
    by_handoff: [sweep_handoffs.len]HandoffSummary = undefined,
    max_abs_onset_error: [3]Sample = @splat(0),
    worst_rounding: Sample = 0,
    worst_rounding_offset: u8 = 0,
};

pub fn sweep(gpa: std.mem.Allocator, rig: *const Rig, rows: ?*std.ArrayList(Trial)) !SweepSummary {
    var sum: SweepSummary = .{};
    for (&sum.by_handoff, sweep_handoffs) |*h, n| h.* = .{ .handoff = n };
    for (0..3) |sound| {
        for (0..block) |k| {
            for (sweep_handoffs, &sum.by_handoff) |handoff, *hs| {
                const tr = try sweepTrial(gpa, rig, @intCast(sound), @intCast(k), handoff);
                if (rows) |r| try r.append(gpa, tr);
                sum.trials += 1;
                hs.trials += 1;
                if (tr.fallback == .none) hs.on_time += 1 else hs.fallbacks += 1;
                hs.stale_dropped += tr.stale_dropped;
                if (tr.worker_slack) |s| {
                    if (hs.min_worker_slack == null or s < hs.min_worker_slack.?) {
                        hs.min_worker_slack = s;
                        hs.min_at_offset = clock.blockOffset(tr.detected_onset);
                    }
                    if (hs.max_worker_slack == null or s > hs.max_worker_slack.?) hs.max_worker_slack = s;
                }
                sum.max_abs_onset_error[sound] = @max(sum.max_abs_onset_error[sound], @as(Sample, @intCast(@abs(tr.onset_error))));
                if (tr.rounding > sum.worst_rounding) {
                    sum.worst_rounding = tr.rounding;
                    sum.worst_rounding_offset = clock.blockOffset(tr.detected_onset);
                }
            }
        }
    }
    return sum;
}

// ---------------------------------------------------------------------------
// Soak

pub const soak_handoffs = [_]u32{ 1, 1, 1, 1, 1, 1, 2, 2, 3, 4, 5, 0 };

pub const Performance = struct {
    hits: []Hit,
    input: []f32,

    pub fn deinit(p: Performance, gpa: std.mem.Allocator) void {
        gpa.free(p.hits);
        gpa.free(p.input);
    }
};

/// Random hits 100 to 400 ms apart, at any block offset, levels 0.25 to 1.
pub fn makePerformance(gpa: std.mem.Allocator, bank: *const Bank, hits: usize, perf_seed: u64) !Performance {
    var rng = contracts.SplitMix64.init(perf_seed);
    const list = try gpa.alloc(Hit, hits);
    errdefer gpa.free(list);
    var at: Sample = 4800;
    for (list) |*h| {
        h.* = .{
            .sound = @intCast(rng.next() % bank.count),
            .onset = at,
            .level = @floatCast(0.25 + 0.75 * rng.float()),
        };
        at += 4800 + @as(Sample, @intCast(rng.next() % 14401));
    }
    const len: usize = @intCast(clock.ceilBlock(at + 24_000));
    return .{ .hits = list, .input = try makeInput(gpa, bank, list, len, perf_seed ^ 0x5eed) };
}

pub const Soak = struct {
    hits: u64 = 0,
    /// Attack events within 5 ms (240 samples) of a performed hit.
    detected: u64 = 0,
    /// Attack events with no performed hit nearby.
    false_triggers: u64 = 0,
    on_time: u64 = 0,
    fallbacks: u64 = 0,
    stale_dropped: u64 = 0,
    /// On-time decisions that chose the performed sound.
    right_sound: u64 = 0,
    /// Fallbacks that chose the performed sound.
    right_fallback: u64 = 0,
    /// |estimated onset - performed onset| in samples. Large values are
    /// fade-in sounds found late under the tail of the previous hit.
    onset_error: audio.live.Percentiles = undefined,
    slack: audio.live.Percentiles = undefined,
    min_slack: Sample = 0,
    voice_steals: u64 = 0,
};

const match_window: Sample = 240;

fn tally(gpa: std.mem.Allocator, bank: *const Bank, hits: []const Hit, events: []const contracts.RenderEvent) !Soak {
    var s: Soak = .{ .hits = hits.len };
    var slacks: std.ArrayList(Sample) = .empty;
    defer slacks.deinit(gpa);
    var errors: std.ArrayList(Sample) = .empty;
    defer errors.deinit(gpa);
    var hi: usize = 0;
    for (events) |e| {
        if (e.transition == .dropped) s.stale_dropped += 1;
        if (e.transition != .attack) continue;
        const onset = e.due_sample - contracts.schedule_offset;
        while (hi < hits.len and hits[hi].onset < onset - match_window) hi += 1;
        const hit: ?Hit = if (hi < hits.len and hits[hi].onset <= onset + match_window) hits[hi] else null;
        const played = residentIndex(bank, e).?;
        if (hit) |h| {
            s.detected += 1;
            hi += 1;
            try errors.append(gpa, @intCast(@abs(onset - h.onset)));
            if (e.fallback == .none) {
                if (played == h.sound) s.right_sound += 1;
            } else if (played == h.sound) s.right_fallback += 1;
        } else s.false_triggers += 1;
        if (e.fallback == .none) {
            s.on_time += 1;
            try slacks.append(gpa, e.slack());
        } else s.fallbacks += 1;
    }
    s.onset_error = audio.live.percentiles(Sample, errors.items);
    s.slack = audio.live.percentiles(Sample, slacks.items);
    s.min_slack = if (slacks.items.len > 0) slacks.items[0] else 0;
    return s;
}

pub fn soak(gpa: std.mem.Allocator, rig: *const Rig, hits: usize, perf_seed: u64) !Soak {
    const opts: audio.Options = .{ .handoff = .{ .table = &soak_handoffs } };
    var engine = audio.Engine.initOptions(&rig.ctx, opts);
    const perf = try makePerformance(gpa, &engine.bank, hits, perf_seed);
    defer perf.deinit(gpa);
    const output = try gpa.alloc(f32, perf.input.len);
    defer gpa.free(output);
    var rec = try Recorder.init(gpa, contracts.causality.recorder_capacity(perf.input.len));
    defer rec.deinit(gpa);
    audio.runFake(&engine, perf.input, output, &rec);
    if (rec.overflow) return violation("recorder overflow", .{});
    if (engine.handoff_overflow != 0 or engine.core.stats.jobs_dropped != 0) return violation("handoff overflow", .{});

    const events = try renderEvents(gpa, &rec);
    defer gpa.free(events);
    try checkRun(gpa, &engine.bank, opts.core.render, events, output);
    var s = try tally(gpa, &engine.bank, perf.hits, events);
    s.voice_steals = engine.core.stats.voice_steals;
    if (s.on_time != engine.core.stats.attacks_on_time or s.fallbacks != engine.core.stats.fallbacks) return violation("stats disagree with the trace", .{});
    return s;
}

// ---------------------------------------------------------------------------
// Wall clock

pub const Wall = struct {
    seconds: f64,
    load_threads: usize,
    callbacks: u64,
    underruns: u64,
    callback_ns: audio.live.Percentiles,
    soak: Soak,
};

fn burn(stop: *const std.atomic.Value(bool)) void {
    var x: u64 = 1;
    while (!stop.load(.acquire)) {
        for (0..4096) |_| x = x *% 6364136223846793005 +% 1442695040888963407;
        std.mem.doNotOptimizeAway(x);
    }
}

/// Real worker thread, callbacks every 1.333 ms of wall time (or flat out
/// when `period` is 0), with `load_threads` busy threads competing.
pub fn wall(gpa: std.mem.Allocator, io: std.Io, rig: *const Rig, seconds: f64, load_threads: usize, period: u64, min_callbacks: u64) !Wall {
    const cfg: audio.core.Config = .{};
    const bank: Bank = .fromCollection(rig.ctx.collection, .all);
    const hits: usize = @intFromFloat(@max(1, seconds * 48_000.0 / 12_000.0));
    const perf = try makePerformance(gpa, &bank, hits, seed ^ 0x77a11);
    defer perf.deinit(gpa);
    const output = try gpa.alloc(f32, perf.input.len);
    defer gpa.free(output);
    const durations = try gpa.alloc(u64, perf.input.len / block);
    defer gpa.free(durations);
    var rec = try Recorder.init(gpa, contracts.causality.recorder_capacity(perf.input.len));
    defer rec.deinit(gpa);

    const core = try gpa.create(audio.Core);
    defer gpa.destroy(core);
    core.* = .init(cfg);
    var seen: std.atomic.Value(u64) = .init(0);
    var worker: audio.live.Worker = .{ .core = core, .bank = &bank, .callbacks_seen = &seen, .min_callbacks = min_callbacks };

    var stop_load: std.atomic.Value(bool) = .init(false);
    const burners = try gpa.alloc(std.Thread, load_threads);
    defer gpa.free(burners);
    for (burners) |*b| b.* = try std.Thread.spawn(.{}, burn, .{&stop_load});
    try worker.start();
    const paced = audio.live.runPaced(io, core, &bank, perf.input, output, &rec, period, durations, &seen);
    worker.join();
    stop_load.store(true, .release);
    for (burners) |b| b.join();

    if (rec.overflow) return violation("recorder overflow", .{});
    const events = try renderEvents(gpa, &rec);
    defer gpa.free(events);
    try checkRun(gpa, &bank, cfg.render, events, output);
    var s = try tally(gpa, &bank, perf.hits, events);
    s.voice_steals = core.stats.voice_steals;
    return .{
        .seconds = @as(f64, @floatFromInt(perf.input.len)) / 48_000.0,
        .load_threads = load_threads,
        .callbacks = paced.callbacks,
        .underruns = paced.underruns,
        .callback_ns = audio.live.percentiles(u64, durations),
        .soak = s,
    };
}

// ---------------------------------------------------------------------------
// Report

fn pct(name: []const u8, clk: contracts.run_report.Clock, p: audio.live.Percentiles) contracts.run_report.Percentiles {
    return .{ .name = name, .clock = clk, .count = p.count, .p50 = p.p50, .p95 = p.p95, .p99 = p.p99, .max = p.max };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        std.debug.print("usage: spike_a1 <out-dir> [wall-seconds] [commit]\n", .{});
        return error.Usage;
    }
    const wall_seconds: f64 = if (args.len > 2) try std.fmt.parseFloat(f64, args[2]) else 20;
    const commit: []const u8 = if (args.len > 3) args[3] else "unknown";

    var buf: [4096]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), io, &buf);
    const out = &fw.interface;
    defer out.flush() catch {};

    const rig = try Rig.create(gpa);
    defer rig.destroy(gpa);
    const Check = contracts.run_report.Check;
    var checks: std.ArrayList(Check) = .empty;
    var percentiles: std.ArrayList(contracts.run_report.Percentiles) = .empty;

    try out.print("Spike A1 · descriptor {s} · {s} {s}\n\n", .{ audio.descriptor.name, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch) });

    // Sweep.
    var rows: std.ArrayList(Trial) = .empty;
    const sw = sweep(gpa, rig, &rows);
    if (sw) |s| {
        try out.print("sweep: {d} trials (3 sounds x 64 offsets x 6 handoffs), all placed exactly\n", .{s.trials});
        try out.print("  worst block rounding {d} samples at offset {d}\n", .{ s.worst_rounding, s.worst_rounding_offset });
        try out.print("  onset estimate error, max samples per sound: {d} {d} {d}\n", .{ s.max_abs_onset_error[0], s.max_abs_onset_error[1], s.max_abs_onset_error[2] });
        try out.writeAll("  handoff  on-time  fallback  stale-dropped  worker slack min..max (min at offset)\n");
        for (s.by_handoff) |h| {
            if (h.handoff == 0) {
                try out.print("  never    {d:>7}  {d:>8}  {d:>13}  -\n", .{ h.on_time, h.fallbacks, h.stale_dropped });
            } else {
                try out.print("  {d:<7}  {d:>7}  {d:>8}  {d:>13}  {d}..{d} ({d})\n", .{ h.handoff, h.on_time, h.fallbacks, h.stale_dropped, h.min_worker_slack.?, h.max_worker_slack.?, h.min_at_offset });
            }
        }
        try checks.append(arena, .{ .name = "a1_exact_placement_simulated", .status = .pass, .detail = "every attack at actual == due across 64 offsets, 3 sounds, 6 handoffs" });
        try checks.append(arena, .{ .name = "a1_bounded_fallback", .status = .pass, .detail = "every missed deadline played the preselected fallback at the due sample" });
        try checks.append(arena, .{ .name = "a1_stale_never_plays", .status = .pass, .detail = "late results named a different sound; output matched the fallback bit for bit" });
    } else |err| {
        try out.print("sweep FAILED: {t}\n", .{err});
        try checks.append(arena, .{ .name = "a1_exact_placement_simulated", .status = .fail, .detail = "see stderr" });
    }

    // Soak.
    if (soak(gpa, rig, 1000, seed)) |s| {
        try out.print("\nsoak: {d} hits, {d} detected, {d} false triggers, {d} on time, {d} fallbacks, {d} stale dropped\n", .{ s.hits, s.detected, s.false_triggers, s.on_time, s.fallbacks, s.stale_dropped });
        try out.print("  slack of on-time decisions: min {d} p50 {d:.0} p95 {d:.0} p99 {d:.0} max {d:.0} samples\n", .{ s.min_slack, s.slack.p50, s.slack.p95, s.slack.p99, s.slack.max });
        try out.print("  right sound: {d}/{d} decisions, {d}/{d} fallbacks\n", .{ s.right_sound, s.on_time, s.right_fallback, s.fallbacks });
        try out.print("  onset estimate error: p50 {d:.0} p95 {d:.0} p99 {d:.0} max {d:.0} samples\n", .{ s.onset_error.p50, s.onset_error.p95, s.onset_error.p99, s.onset_error.max });
        try percentiles.append(arena, pct("onset_error_soak", .simulated, s.onset_error));
        try percentiles.append(arena, pct("attack_slack_soak", .simulated, s.slack));
        try checks.append(arena, .{ .name = "a1_trace_explains_output", .status = .pass, .detail = "1000-hit soak output equals the reference render of its events, bit for bit" });
    } else |err| {
        try out.print("soak FAILED: {t}\n", .{err});
        try checks.append(arena, .{ .name = "a1_trace_explains_output", .status = .fail, .detail = "see stderr" });
    }

    // Wall clock: idle, then with one busy thread per CPU.
    const cpus = std.Thread.getCpuCount() catch 1;
    try out.print("\nwall clock, real worker thread, {d} CPUs, {d:.0} s per run (not device timing)\n", .{ cpus, wall_seconds });
    var wall_ok = true;
    for ([_]usize{ 0, cpus }, [_][]const u8{ "idle", "loaded" }) |load, label| {
        const w = wall(gpa, io, rig, wall_seconds, load, audio.live.period_ns, 0) catch |err| {
            try out.print("  {s}: FAILED {t}\n", .{ label, err });
            wall_ok = false;
            continue;
        };
        try out.print("  {s}: {d} callbacks, {d} underruns; callback p50 {d:.0} p95 {d:.0} p99 {d:.0} max {d:.0} ns\n", .{ label, w.callbacks, w.underruns, w.callback_ns.p50, w.callback_ns.p95, w.callback_ns.p99, w.callback_ns.max });
        try out.print("    {d} hits, {d} on time, {d} fallbacks, {d} stale; slack min {d} p50 {d:.0} samples\n", .{ w.soak.hits, w.soak.on_time, w.soak.fallbacks, w.soak.stale_dropped, w.soak.min_slack, w.soak.slack.p50 });
        try percentiles.append(arena, pct(try std.fmt.allocPrint(arena, "callback_ns_{s}", .{label}), .wall, w.callback_ns));
        try percentiles.append(arena, pct(try std.fmt.allocPrint(arena, "attack_slack_wall_{s}", .{label}), .simulated, w.soak.slack));
    }
    try checks.append(arena, .{ .name = "a1_threaded_handoff_exact", .status = if (wall_ok) .pass else .fail, .detail = "real worker thread: every attack at its due sample or its fallback, output equals the trace" });
    try checks.append(arena, .{ .name = "device_timing", .status = .unverified, .detail = "no Mac runner: Core Audio adapter and callback p99 < 0.4 ms not measured on the reference machine" });
    try checks.append(arena, .{ .name = "onset_detection_recorded_input", .status = .unverified, .detail = "trigger exercised on generated hits only" });

    // Evidence.
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, args[1]);
    var dir = try cwd.openDir(io, args[1], .{});
    defer dir.close(io);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    for (rows.items) |r| try contracts.jsonl.write(&aw.writer, r);
    try dir.writeFile(io, .{ .sub_path = "a1_trials.jsonl", .data = aw.written() });

    const report: contracts.RunReport = .{
        .commit = commit,
        .machine = .{ .os = @tagName(builtin.os.tag), .arch = @tagName(builtin.cpu.arch), .cpu = builtin.cpu.model.name, .zig_version = builtin.zig_version_string },
        .mode = .bench,
        .seed = seed,
        .percentiles = percentiles.items,
        .evidence = &.{"a1_trials.jsonl"},
        .checks = checks.items,
    };
    var rw: std.Io.Writer.Allocating = .init(gpa);
    defer rw.deinit();
    try contracts.jsonl.writeDocument(&rw.writer, report);
    try dir.writeFile(io, .{ .sub_path = "report.json", .data = rw.written() });
    try out.print("\noverall: {t} (wrote {s}/report.json and a1_trials.jsonl)\n", .{ report.overall(), args[1] });
    if (report.overall() == .fail) return error.A1Failed;
}
