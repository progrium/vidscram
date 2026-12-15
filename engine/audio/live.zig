//! Live mode on a real scheduler: the callback `Core` with a real worker
//! thread, the `Runtime` a device callback drives, and a wall-clock paced
//! `FakeDevice` for machines without Core Audio. `coreaudio.zig` is the
//! macOS device; `runPaced` is the A1 spike's simpler loop.
//!
//! Timing measured with the fake device is wall time on whatever machine
//! runs it. It says how the hand-offs behave under a real scheduler; it
//! is not device timing.

const std = @import("std");
const contracts = @import("contracts");
const Sample = contracts.Sample;
const block = contracts.block_frames;
const core_mod = @import("core.zig");
const Core = core_mod.Core;
const Bank = @import("bank.zig").Bank;
const matcher = @import("matcher.zig");
const select = @import("select.zig");
const ideal = @import("ideal.zig");
const Engine = @import("root.zig").Engine;
const builtin = @import("builtin");

/// One callback period at 48 kHz with 64 frames, in nanoseconds.
pub const period_ns: u64 = 1_333_333;

pub const Worker = struct {
    core: *Core,
    bank: *const Bank,
    active: contracts.GroupMask = .all,
    /// Search the attack index instead of the residents when set.
    index: ?*const @import("search").Collection = null,
    /// Answers body jobs (live mode). Without one body jobs are left in
    /// their ring and the callback counts them as dropped.
    body: ?select.Selector = null,
    /// Mode.ideal: answer the per-frame jobs instead.
    ideal: ?*ideal.Live = null,
    /// Where the worker's queries and candidates go (live trace). The
    /// worker is the ring's only producer.
    records: ?*RecordRing = null,
    records_dropped: u64 = 0,
    /// When set, the worker sleeps 250 µs at a time after 2 ms without
    /// work instead of spinning a core for the whole run.
    io: ?std.Io = null,
    /// Test hook: answer with this resident instead of the nearest.
    forced_resident: ?u8 = null,
    /// Test hook: hold every result until this many callbacks have run
    /// since the job was issued. 0 delivers immediately.
    min_callbacks: u64 = 0,
    callbacks_seen: *const std.atomic.Value(u64),
    stop: std.atomic.Value(bool) = .init(false),
    solved: std.atomic.Value(u64) = .init(0),
    body_solved: std.atomic.Value(u64) = .init(0),
    /// Decisions that found the callback's ring full. Expected 0.
    decisions_dropped: std.atomic.Value(u64) = .init(0),
    thread: ?std.Thread = null,

    pub fn start(self: *Worker) !void {
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
    }

    pub fn join(self: *Worker) void {
        self.stop.store(true, .release);
        if (self.thread) |th| th.join();
        self.thread = null;
    }

    fn emit(self: *Worker, at: Sample, p: contracts.causality.Payload) void {
        const ring = self.records orelse return;
        if (!ring.push(.{ .emitted_at = at, .payload = p })) self.records_dropped += 1;
    }

    fn loop(self: *Worker) void {
        raisePriority();
        var idle_since: ?i96 = null;
        while (!self.stop.load(.acquire)) {
            if (self.ideal) |l| if (l.solve()) {
                idle_since = null;
                _ = self.solved.fetchAdd(1, .monotonic);
                continue;
            };
            if (self.core.jobs.pop()) |job| {
                idle_since = null;
                self.attack(&job);
                continue;
            }
            if (self.body) |sel| if (self.core.body_jobs.pop()) |job| {
                idle_since = null;
                const answer = sel.select(&job);
                if (answer.query) |q| self.emit(job.issued_at, .{ .query = q });
                if (answer.candidate) |cand| self.emit(job.issued_at, .{ .candidate = cand });
                const d: core_mod.BodyDecision = .{
                    .event_id = job.event_id,
                    .attack_event = job.attack_event,
                    .observation_end = job.observation_end,
                    .due = job.due,
                    .jump = answer.jump,
                };
                if (!self.core.body_decisions.push(d)) _ = self.decisions_dropped.fetchAdd(1, .monotonic);
                _ = self.body_solved.fetchAdd(1, .monotonic);
                continue;
            };
            if (self.io) |io| {
                const now = nowNs(io);
                const since = idle_since orelse now;
                idle_since = since;
                if (now - since > 2_000_000) {
                    std.Io.sleep(io, .fromNanoseconds(250_000), .awake) catch {};
                    continue;
                }
            }
            std.Thread.yield() catch {};
        }
    }

    fn attack(self: *Worker, job: *const core_mod.Job) void {
        const issued = self.callbacks_seen.load(.acquire);
        var solved = matcher.solve(self.bank, self.index, job, self.active);
        if (self.forced_resident) |index| solved.decision = matcher.decisionFor(job, index);
        self.emit(job.issued_at, .{ .query = solved.query });
        if (solved.candidate) |cand| self.emit(job.issued_at, .{ .candidate = cand });
        while (self.callbacks_seen.load(.acquire) < issued + self.min_callbacks and !self.stop.load(.acquire)) {
            std.Thread.yield() catch {};
        }
        if (solved.decision) |d| if (!self.core.decisions.push(d)) {
            _ = self.decisions_dropped.fetchAdd(1, .monotonic);
        };
        _ = self.solved.fetchAdd(1, .monotonic);
    }
};

/// Ask the scheduler for low latency on the worker. macOS: the
/// user-interactive QoS class, which keeps the thread on a performance
/// core. Elsewhere a no-op.
fn raisePriority() void {
    if (builtin.os.tag == .macos) {
        const qos = struct {
            extern "c" fn pthread_set_qos_class_self_np(qos_class: c_uint, relative_priority: c_int) c_int;
        };
        _ = qos.pthread_set_qos_class_self_np(0x21, 0); // QOS_CLASS_USER_INTERACTIVE
    }
}

pub const Paced = struct {
    /// Callbacks that started more than one period after their slot: the
    /// device would have underrun.
    underruns: u64 = 0,
    callbacks: u64 = 0,
};

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

/// Run the core over `input` with callbacks released on a wall-clock
/// schedule, one every `period` nanoseconds (0 runs flat out). Writes each
/// callback's duration into `callback_ns`, which must hold one entry per
/// block. `callbacks_seen` is advanced after every callback.
pub fn runPaced(
    io: std.Io,
    core: *Core,
    bank: *const Bank,
    input: []const f32,
    output: []f32,
    rec: *contracts.causality.Recorder,
    period: u64,
    callback_ns: []u64,
    callbacks_seen: *std.atomic.Value(u64),
) Paced {
    std.debug.assert(input.len % block == 0 and output.len == input.len and callback_ns.len == input.len / block);
    var result: Paced = .{};
    var slot = nowNs(io);
    var i: usize = 0;
    while (i < input.len) : (i += block) {
        if (period != 0) {
            slot += period;
            var now = nowNs(io);
            if (now > slot + period) {
                result.underruns += 1;
                slot = now; // never catch up by bunching callbacks
            }
            while (now < slot) : (now = nowNs(io)) std.atomic.spinLoopHint();
        }
        const begin = nowNs(io);
        rec.delivered_end = @intCast(i + block);
        core.process(bank, @intCast(i), input[i..][0..block], output[i..][0..block], rec);
        callback_ns[i / block] = @intCast(nowNs(io) - begin);
        _ = callbacks_seen.fetchAdd(1, .release);
        result.callbacks += 1;
    }
    return result;
}

// -- Live runtime (M6) --------------------------------------------------
//
// `Runtime` is what a real device callback drives: the callback `Core`
// plus lock-free hand-offs to three other threads. Nothing in `process`
// allocates, locks, logs or touches files.
//
//   device thread ──jobs/body jobs──▶ Worker ──decisions──▶ device thread
//   device thread ──records──▶ trace writer (trace.jsonl, report counts)
//   device thread ──render events──▶ video (main thread)
//   device thread ──audio blocks──▶ trace writer (in.wav / out.wav)

pub const RecordRing = contracts.Ring(contracts.causality.Record, 1 << 14);
pub const EventRing = contracts.Ring(contracts.RenderEvent, 1 << 10);
pub const AudioBlock = struct { start: Sample, in: [block]f32, out: [block]f32 };
pub const AudioRing = contracts.Ring(AudioBlock, 1 << 12);

/// Callback durations in 1 µs bins up to 20 ms, so a run of any length
/// keeps exact-to-the-microsecond percentiles in constant memory.
pub const Histogram = struct {
    pub const bins = 20_000;
    counts: [bins]u32 = @splat(0),
    over: u64 = 0,
    total: u64 = 0,
    max_ns: u64 = 0,

    pub fn add(h: *Histogram, ns: u64) void {
        h.total += 1;
        h.max_ns = @max(h.max_ns, ns);
        const us = ns / 1000;
        if (us >= bins) h.over += 1 else h.counts[us] +|= 1;
    }

    /// Nearest-rank percentile, in nanoseconds (bin upper edge).
    pub fn quantile(h: *const Histogram, q: f64) f64 {
        if (h.total == 0) return 0;
        const rank: u64 = @intFromFloat(@max(1, @ceil(q * @as(f64, @floatFromInt(h.total)))));
        var seen: u64 = 0;
        for (h.counts, 0..) |n, i| {
            seen += n;
            if (seen >= rank) return @floatFromInt(@min((i + 1) * 1000, h.max_ns));
        }
        return @floatFromInt(h.max_ns);
    }

    pub fn percentiles(h: *const Histogram) Percentiles {
        return .{ .count = h.total, .p50 = h.quantile(0.50), .p95 = h.quantile(0.95), .p99 = h.quantile(0.99), .max = @floatFromInt(h.max_ns) };
    }

    /// Callbacks that took longer than `ns`.
    pub fn countAbove(h: *const Histogram, ns: u64) u64 {
        var n: u64 = h.over;
        const from = ns / 1000;
        if (from < bins) {
            for (h.counts[from..]) |c| n += c;
        }
        return n;
    }
};

/// What the input of a live run is: the device, a WAV file, or the
/// `rapid-cuts` stress load of testkit/live.md.
pub const InputSource = union(enum) {
    device,
    /// Played once, then silence.
    file: []const f32,
    stress: Stress,
};

/// testkit/live.md `--stress rapid-cuts`: a new attack every 50–150 ms
/// with sound between them so body hops run while the gate is open. Each
/// hit is an excerpt of the collection that starts at an indexed attack,
/// so the worker searches the full collection and cuts often. Without
/// attack fragments it falls back to synthetic noise bursts.
pub const Stress = struct {
    pcm: []const i16,
    /// PCM index of each attack fragment's edge, and the samples that
    /// follow it inside its source.
    starts: []const usize,
    room: []const usize,
    rng: contracts.SplitMix64,
    /// Samples left in the current hit, and where it reads.
    left: usize = 0,
    len: usize = 0,
    at: usize = 0,
    gap: usize = 0,
    gain: f32 = 1,
    synth_phase: f32 = 0,
    synth_step: f32 = 0,
    synth_env: f32 = 0,
    hits: u64 = 0,

    pub fn init(pcm: []const i16, starts: []const usize, room: []const usize, seed: u64) Stress {
        return .{ .pcm = pcm, .starts = starts, .room = room, .rng = .init(seed) };
    }

    fn below(s: *Stress, n: usize) usize {
        return @intCast(s.rng.next() % n);
    }

    pub fn fill(s: *Stress, out: *[block]f32) void {
        for (out) |*x| {
            if (s.left == 0) {
                if (s.gap > 0) {
                    s.gap -= 1;
                    x.* = 0;
                    continue;
                }
                // Next hit: 50–150 ms apart. The last 30 ms of each
                // spacing are silent and every hit is scaled to the same
                // peak, so the trigger's 6 dB rise test sees each one.
                const spacing = 2400 + s.below(4801);
                s.gap = 1440;
                s.left = spacing - s.gap;
                s.len = s.left;
                s.hits += 1;
                s.gain = 1;
                if (s.starts.len > 0) {
                    const k = s.below(s.starts.len);
                    s.at = s.starts[k];
                    s.left = @min(s.left, s.room[k]);
                    s.len = s.left;
                    var peak: f32 = 0;
                    for (s.pcm[s.at..][0..s.len]) |v| peak = @max(peak, @abs(@as(f32, @floatFromInt(v))) / 32768.0);
                    s.gain = if (peak > 0.001) @min(8, 0.5 / peak) else 1;
                } else {
                    s.synth_step = 2 * std.math.pi * @as(f32, @floatFromInt(80 + s.below(800))) / 48_000.0;
                    s.synth_env = 0.8;
                }
            }
            const pos = s.len - s.left;
            // 1 ms fade at the end so hits do not click into the gap.
            const tail: f32 = @min(1.0, @as(f32, @floatFromInt(s.left)) / 48.0);
            if (s.starts.len > 0) {
                x.* = @as(f32, @floatFromInt(s.pcm[s.at + pos])) / 32768.0 * s.gain * tail;
            } else {
                const noise: f32 = @floatCast(s.rng.signed());
                s.synth_phase += s.synth_step;
                x.* = s.synth_env * tail * (0.5 * noise * @exp(-@as(f32, @floatFromInt(pos)) / 300.0) + 0.4 * @sin(s.synth_phase));
            }
            s.left -= 1;
        }
    }
};

pub const Status = struct {
    /// Callbacks over the 0.4 ms deadline of testkit/live.md.
    slow: std.atomic.Value(u64) = .init(0),
    max_ns: std.atomic.Value(u64) = .init(0),
    /// Input peak as f32 bits (non-negative floats order like integers).
    input_peak_bits: std.atomic.Value(u32) = .init(0),
    onsets: std.atomic.Value(u64) = .init(0),

    pub const deadline_ns: u64 = 400_000;
};

/// The callback side of a live run.
pub const Runtime = struct {
    engine: *Engine,
    /// Mode.ideal: render through this instead of the engine's core.
    ideal: ?*ideal.Live = null,
    /// Mode.beats: render through this instead.
    beats: ?*@import("beats.zig").Player = null,
    io: std.Io,
    rec: contracts.causality.Recorder,
    input: InputSource = .device,
    /// Feedback guard for open speakers: a mic block quieter than this
    /// fraction of the recent output peak is treated as the speakers'
    /// echo and fed to the engine as silence. Null: off.
    feedback_guard: ?f32 = null,
    out_env: f32 = 0,
    /// Mic blocks silenced by the guard.
    guarded_blocks: u64 = 0,
    /// Next block's first sample on the duplex engine clock.
    block_start: Sample = 0,
    callbacks_seen: std.atomic.Value(u64) = .init(0),
    /// Published for the video thread: the end of the latest rendered
    /// block and the awake-clock time it finished.
    rendered_end: std.atomic.Value(i64) = .init(0),
    rendered_ns: std.atomic.Value(i64) = .init(0),

    records: RecordRing = .{},
    events: EventRing = .{},
    audio: AudioRing = .{},
    record_audio: bool = true,
    /// Hand-offs that found their ring full. Expected 0.
    records_dropped: u64 = 0,
    events_dropped: u64 = 0,
    audio_dropped: u64 = 0,
    recorder_overflow: u64 = 0,
    /// Blocks skipped because the device reported a discontinuity.
    gap_blocks: u64 = 0,

    timing: Histogram = .{},
    /// For a status line while running; readable from any thread. The
    /// peak fields are swapped to 0 by the reader.
    status: Status = .{},
    /// Input level, before the engine (what the trigger hears).
    input_peak: f32 = 0,
    input_sum_sq: f64 = 0,
    input_samples: u64 = 0,
    input_clipped: u64 = 0,
    output_peak: f32 = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, engine: *Engine) !*Runtime {
        const self = try gpa.create(Runtime);
        self.* = .{ .engine = engine, .io = io, .rec = try .init(gpa, 256) };
        return self;
    }

    pub fn deinit(self: *Runtime, gpa: std.mem.Allocator) void {
        self.rec.deinit(gpa);
        gpa.destroy(self);
    }

    /// The device lost `blocks` blocks of input (timestamp discontinuity
    /// or overload). The engine sees a stream gap and resets its trigger.
    pub fn skip(self: *Runtime, blocks: u64) void {
        self.gap_blocks += blocks;
        self.block_start += @intCast(blocks * block);
    }

    /// One 64-frame block. `mic` is the device's input; the configured
    /// input source may replace it. Returns the callback's wall time.
    pub fn process(self: *Runtime, mic: *const [block]f32, output: *[block]f32) u64 {
        const begin = nowNs(self.io);
        var in: [block]f32 = mic.*;
        switch (self.input) {
            .device => {},
            .file => |f| {
                const at: usize = @intCast(self.block_start);
                for (&in, 0..) |*x, i| x.* = if (at + i < f.len) f[at + i] else 0;
            },
            .stress => |*s| s.fill(&in),
        }
        var block_peak: f32 = 0;
        for (in) |x| {
            const m = @abs(x);
            block_peak = @max(block_peak, m);
            self.input_peak = @max(self.input_peak, m);
            self.input_sum_sq += x * x;
            if (m >= 0.999) self.input_clipped += 1;
        }
        self.input_samples += block;
        if (self.feedback_guard) |k| {
            if (block_peak < k * self.out_env) {
                in = @splat(0);
                self.guarded_blocks += 1;
            }
        }

        const core = &self.engine.core;
        self.rec.len = 0;
        self.rec.delivered_end = self.block_start + block;
        if (self.beats) |b| {
            b.process(self.block_start, &in, output, &self.rec);
        } else if (self.ideal) |l| {
            l.process(self.block_start, &in, output, &self.rec);
        } else core.process(&self.engine.bank, self.block_start, &in, output, &self.rec);
        if (self.rec.overflow) {
            self.recorder_overflow += 1;
            self.rec.overflow = false;
        }
        for (self.rec.items()) |r| {
            if (!self.records.push(r)) self.records_dropped += 1;
            switch (r.payload) {
                .render => |e| if (!self.events.push(e)) {
                    self.events_dropped += 1;
                },
                else => {},
            }
        }
        var out_peak: f32 = 0;
        for (output) |x| out_peak = @max(out_peak, @abs(x));
        self.output_peak = @max(self.output_peak, out_peak);
        // Held for about 100 ms: longer than the speaker-to-mic round trip.
        self.out_env = @max(out_peak, self.out_env * 0.98675);
        if (self.record_audio and !self.audio.push(.{ .start = self.block_start, .in = in, .out = output.* })) self.audio_dropped += 1;

        self.block_start += block;
        _ = self.callbacks_seen.fetchAdd(1, .release);
        const end = nowNs(self.io);
        self.rendered_end.store(@intCast(self.block_start), .release);
        self.rendered_ns.store(@intCast(end), .release);
        const dt: u64 = @intCast(end - begin);
        self.timing.add(dt);
        if (dt > Status.deadline_ns) _ = self.status.slow.fetchAdd(1, .monotonic);
        _ = self.status.max_ns.fetchMax(dt, .monotonic);
        _ = self.status.input_peak_bits.fetchMax(@bitCast(block_peak), .monotonic);
        self.status.onsets.store(if (self.beats) |b| b.events else if (self.ideal) |l| l.events else core.stats.onsets, .monotonic);
        return dt;
    }
};

/// A wall-clock paced stand-in for a device, for platforms without Core
/// Audio and for CI: callbacks every `period` ns on their own thread.
pub const FakeDevice = struct {
    rt: *Runtime,
    period: u64 = period_ns,
    stop: std.atomic.Value(bool) = .init(false),
    /// Callbacks released more than one period late: a device would have
    /// underrun.
    late: std.atomic.Value(u64) = .init(0),
    thread: ?std.Thread = null,

    pub fn start(self: *FakeDevice) !void {
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
    }

    pub fn join(self: *FakeDevice) void {
        self.stop.store(true, .release);
        if (self.thread) |th| th.join();
        self.thread = null;
    }

    fn loop(self: *FakeDevice) void {
        const io = self.rt.io;
        var slot = nowNs(io);
        const silence: [block]f32 = @splat(0);
        var out: [block]f32 = undefined;
        while (!self.stop.load(.acquire)) {
            slot += self.period;
            var now = nowNs(io);
            if (now > slot + self.period) {
                _ = self.late.fetchAdd(1, .monotonic);
                slot = now;
            }
            // Sleep most of the wait, spin the last 200 µs.
            if (slot - now > 300_000) std.Io.sleep(io, .fromNanoseconds(slot - now - 200_000), .awake) catch {};
            now = nowNs(io);
            while (now < slot) : (now = nowNs(io)) std.atomic.spinLoopHint();
            _ = self.rt.process(&silence, &out);
        }
    }
};

pub const Percentiles = struct { count: u64, p50: f64, p95: f64, p99: f64, max: f64 };

/// Sorts `values` in place.
pub fn percentiles(comptime T: type, values: []T) Percentiles {
    if (values.len == 0) return .{ .count = 0, .p50 = 0, .p95 = 0, .p99 = 0, .max = 0 };
    std.mem.sort(T, values, {}, std.sort.asc(T));
    const pick = struct {
        fn at(v: []const T, q: f64) f64 {
            const idx: usize = @intFromFloat(@ceil(q * @as(f64, @floatFromInt(v.len))) - 1);
            return @floatFromInt(v[@min(idx, v.len - 1)]);
        }
    }.at;
    return .{
        .count = values.len,
        .p50 = pick(values, 0.50),
        .p95 = pick(values, 0.95),
        .p99 = pick(values, 0.99),
        .max = @floatFromInt(values[values.len - 1]),
    };
}

test "percentiles use the nearest rank" {
    var v: [100]u64 = undefined;
    for (&v, 0..) |*x, i| x.* = 100 - i;
    const p = percentiles(u64, &v);
    try std.testing.expectEqual(@as(f64, 50), p.p50);
    try std.testing.expectEqual(@as(f64, 95), p.p95);
    try std.testing.expectEqual(@as(f64, 99), p.p99);
    try std.testing.expectEqual(@as(f64, 100), p.max);
}
