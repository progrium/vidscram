//! Engine-level tests: the fixture performance, causality, the A1 sweep,
//! the soak, the threaded handoff, panic, gaps and an empty collection.

const std = @import("std");
const contracts = @import("contracts");
const clock = @import("clock");
const fixture = @import("fixture");
const audio = @import("root.zig");
const a1 = audio.spike_a1;
const Sample = contracts.Sample;
const Recorder = contracts.causality.Recorder;
const gpa = std.testing.allocator;

test "residents cover the three band groups of the tiny collection" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const bank: audio.Bank = .fromCollection(&rig.loaded, .all);
    try std.testing.expectEqual(@as(u8, 3), bank.count);
    // kick src0@4800, pluck src1@9600, hat src0@33600
    const want = [_]struct { contracts.SourceId, Sample, audio.bands.Group, Sample }{
        .{ 0, 4800, .low, 4800 },
        .{ 1, 9600, .mid, 14400 },
        .{ 0, 33600, .high, 2400 },
    };
    for (bank.slice(), want) |r, w| {
        try std.testing.expectEqual(w[0], r.source_id);
        try std.testing.expectEqual(w[1], r.source_sample);
        try std.testing.expectEqual(w[2], r.group);
        // Playable length: the sound, less its inaudible tail.
        try std.testing.expect(r.len <= w[3] and r.len > @divFloor(w[3], 2));
        try std.testing.expect(!r.hits_boundary);
    }
    // Restricting the active groups restricts the residents.
    const only1: audio.Bank = .fromCollection(&rig.loaded, .{ .bits = 0b10 });
    for (only1.slice()) |r| try std.testing.expectEqual(@as(contracts.SourceId, 1), r.source_id);
    try std.testing.expectEqual(@as(u8, 3), only1.count);
}

test "fixture performance: four hits, each on its due sample with the right sound" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const input = try rig.fx.performance();
    const output = try gpa.alloc(f32, input.len);
    defer gpa.free(output);
    var rec = try Recorder.init(gpa, 256);
    defer rec.deinit(gpa);
    try contracts.causality.run(audio.Engine, gpa, &rig.ctx, input, output, &rec);

    var n: usize = 0;
    var queries: usize = 0;
    var candidates: usize = 0;
    for (rec.items()) |r| switch (r.payload) {
        .query => |q| {
            try std.testing.expect(q.isWellFormed());
            try std.testing.expectEqual(q.onset_sample + 384, q.deadline);
            queries += 1;
        },
        .candidate => candidates += 1,
        .render => |e| {
            if (e.transition != .attack) continue;
            const hit = fixture.tiny.perf_hits[n];
            n += 1;
            // The pluck fades in from zero under the noise floor, so its
            // onset is found a few samples late; kick and hat are exact.
            const onset_error = e.due_sample - 384 - hit.onset;
            std.testing.expect(onset_error >= 0 and onset_error <= @as(Sample, if (hit.sound == .pluck) 10 else 1)) catch |err| {
                return err;
            };
            try std.testing.expectEqual(e.due_sample, e.actual_sample);
            try std.testing.expectEqual(contracts.Fallback.none, e.fallback);
            try std.testing.expect(e.slack() >= 153 and e.slack() <= 216);
            // The resident of the performed sound.
            const want: struct { contracts.SourceId, Sample } = switch (hit.sound) {
                .kick => .{ 0, 4800 },
                .hat => .{ 0, 33600 },
                .pluck => .{ 1, 9600 },
            };
            try std.testing.expectEqual(want[0], e.source_id);
            try std.testing.expectEqual(want[1], e.source_cursor);
            // Level following is relative to the input's own recent peak
            // (tests_body.zig); here only its bounds.
            const render: audio.core.Render = .{};
            try std.testing.expect(e.gain >= render.min_gain and e.gain <= render.max_gain);
        },
    };
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqual(@as(usize, 4), queries);
    try std.testing.expectEqual(@as(usize, 4), candidates);
}

test "engine is causal at block boundaries across the fixture performance" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const input = try rig.fx.performance();
    var compared: usize = 0;
    var cut: usize = 0;
    while (cut <= input.len) : (cut += 64 * 5) {
        compared += (try contracts.causality.expectCausal(audio.Engine, gpa, &rig.ctx, input, cut, 0xC0FFEE)).compared;
    }
    try std.testing.expect(compared > 0);
}

test "A1 sweep: every offset, sound and handoff" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const s = try a1.sweep(gpa, rig, null);
    try std.testing.expectEqual(@as(u32, 3 * 64 * 6), s.trials);
    try std.testing.expectEqual(@as(Sample, 63), s.worst_rounding);
    try std.testing.expectEqual(@as(u8, 25), s.worst_rounding_offset);
    const want = [_]struct { u32, u32, ?Sample, ?Sample }{
        // handoff, on time of 192, min slack, max slack
        .{ 1, 192, 153, 216 },
        .{ 2, 192, 89, 152 },
        .{ 3, 192, 25, 88 },
        .{ 4, 75, -39, 24 },
        .{ 5, 0, -103, -40 },
        .{ 0, 0, null, null },
    };
    for (s.by_handoff, want) |h, w| {
        try std.testing.expectEqual(w[0], h.handoff);
        try std.testing.expectEqual(@as(u32, 192), h.trials);
        // Four callbacks are on time only for onsets estimated at block
        // offsets 0..24. The hat and pluck estimates land a few samples
        // late, so the count is near 75 rather than exactly 75; each trial
        // was already checked against its own estimated onset.
        if (h.handoff == 4) {
            try std.testing.expect(h.on_time >= 70 and h.on_time <= 80);
        } else try std.testing.expectEqual(w[1], h.on_time);
        try std.testing.expectEqual(192 - h.on_time, h.fallbacks);
        try std.testing.expectEqual(if (h.handoff == 0) 0 else h.fallbacks, h.stale_dropped);
        try std.testing.expectEqual(w[2], h.min_worker_slack);
        try std.testing.expectEqual(w[3], h.max_worker_slack);
    }
}

test "A1 soak: random hits and handoffs" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const s = try a1.soak(gpa, rig, 120, a1.seed);
    try std.testing.expectEqual(s.hits, s.detected);
    try std.testing.expectEqual(@as(u64, 0), s.false_triggers);
    try std.testing.expect(s.onset_error.p50 <= 1);
    try std.testing.expectEqual(s.hits, s.on_time + s.fallbacks);
    try std.testing.expect(s.fallbacks > 0 and s.stale_dropped > 0);
    try std.testing.expect(s.min_slack >= 0);
    try std.testing.expectEqual(@as(u64, 0), s.voice_steals);
}

test "threaded worker: on time when prompt, fallback and stale drop when slow" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const io = std.testing.io;
    // Flat out with a worker that needs six callbacks: every result is
    // late, every hit plays its fallback, every late result is dropped.
    const slow = try a1.wall(gpa, io, rig, 2, 0, 0, 6);
    try std.testing.expectEqual(slow.soak.hits, slow.soak.fallbacks);
    try std.testing.expectEqual(@as(u64, 0), slow.soak.on_time);
    // Paced at the real callback period with a prompt worker. Timing on a
    // shared CI machine is not asserted; exactness is, inside wall().
    const prompt = try a1.wall(gpa, io, rig, 1, 0, audio.live.period_ns, 0);
    try std.testing.expectEqual(prompt.soak.hits, prompt.soak.on_time + prompt.soak.fallbacks);
}

fn runBlocks(engine: *audio.Engine, input: []const f32, output: []f32, rec: *Recorder, from: usize, to: usize, shift: Sample) void {
    var i = from;
    while (i < to) : (i += 64) {
        rec.delivered_end = @as(Sample, @intCast(i + 64)) + shift;
        engine.processBlock(@as(Sample, @intCast(i)) + shift, input[i..][0..64], output[i..][0..64], rec);
    }
}

test "panic clears scheduled attacks and fades the voice" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    var engine = audio.Engine.initOptions(&rig.ctx, .{});
    const hits = [_]a1.Hit{ .{ .sound = 0, .onset = 2000, .level = 0.5 }, .{ .sound = 2, .onset = 12_000, .level = 0.5 } };
    const input = try a1.makeInput(gpa, &engine.bank, &hits, 64 * 400, 1);
    defer gpa.free(input);
    const output = try gpa.alloc(f32, input.len);
    defer gpa.free(output);
    var rec = try Recorder.init(gpa, 64);
    defer rec.deinit(gpa);

    // Panic while the first voice sounds, and again while the second hit
    // is detected but not yet due.
    runBlocks(&engine, input, output, &rec, 0, 64 * 50, 0);
    engine.core.panic();
    const second_due_block: usize = @intCast(clock.blockStart(12_000 + 384));
    runBlocks(&engine, input, output, &rec, 64 * 50, second_due_block, 0);
    engine.core.panic();
    runBlocks(&engine, input, output, &rec, second_due_block, input.len, 0);

    var attacks: usize = 0;
    var panic_fades: usize = 0;
    var panic_drops: usize = 0;
    for (rec.items()) |r| switch (r.payload) {
        .render => |e| {
            if (e.transition == .attack) attacks += 1;
            if (e.transition == .fade_out and e.fallback == .panic) panic_fades += 1;
            if (e.transition == .dropped and e.fallback == .panic) panic_drops += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), attacks);
    try std.testing.expectEqual(@as(usize, 1), panic_fades);
    try std.testing.expectEqual(@as(usize, 1), panic_drops);
    // Silent 0.5 ms after the first panic, and the second hit never plays.
    for (output[64 * 50 + 24 ..]) |s| try std.testing.expectEqual(@as(f32, 0), s);
    try std.testing.expectEqual(@as(u64, 1), engine.core.stats.cleared);
}

test "a stream gap resets onset state and drops pending attacks" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    var engine = audio.Engine.initOptions(&rig.ctx, .{});
    const hits = [_]a1.Hit{ .{ .sound = 0, .onset = 2000, .level = 0.5 }, .{ .sound = 0, .onset = 9000, .level = 0.5 } };
    const input = try a1.makeInput(gpa, &engine.bank, &hits, 64 * 300, 1);
    defer gpa.free(input);
    const output = try gpa.alloc(f32, input.len);
    defer gpa.free(output);
    var rec = try Recorder.init(gpa, 64);
    defer rec.deinit(gpa);

    // The device skips 6400 samples just after the first onset's query.
    const gap_at: usize = @intCast(clock.ceilBlock(2000 + 168));
    runBlocks(&engine, input, output, &rec, 0, gap_at, 0);
    runBlocks(&engine, input, output, &rec, gap_at, input.len, 6400);
    try std.testing.expectEqual(@as(u64, 1), engine.core.stats.gaps);

    var played: usize = 0;
    var dropped: usize = 0;
    var last: Sample = 0;
    for (rec.items()) |r| switch (r.payload) {
        .render => |e| {
            if (e.transition == .attack) {
                played += 1;
                last = e.actual_sample;
                try std.testing.expect(e.actual_sample > @as(Sample, @intCast(gap_at)) + 6400);
            }
            if (e.transition == .dropped) dropped += 1;
        },
        else => {},
    };
    // After the reset the still-ringing first kick reads as a new onset;
    // then the second hit plays, placed exactly on the shifted clock.
    try std.testing.expectEqual(@as(usize, 2), played);
    try std.testing.expectEqual(@as(Sample, 9000 + 6400 + 384), last);
    // Once when the gap cleared it, once when its decision arrived stale.
    try std.testing.expectEqual(@as(usize, 2), dropped);
}

test "an empty collection plays nothing and says why" {
    const empty: contracts.engine.Loaded = .{ .manifest = .{ .sources = &.{} }, .pcm = &.{}, .fragments = &.{} };
    const ctx: contracts.engine.Context = .{ .collection = &empty };
    var input: [64 * 64]f32 = @splat(0);
    for (input[1000..1400]) |*s| s.* = 0.5;
    var output: [64 * 64]f32 = undefined;
    var rec = try Recorder.init(gpa, 16);
    defer rec.deinit(gpa);
    try contracts.causality.run(audio.Engine, gpa, &ctx, &input, &output, &rec);
    for (output) |s| try std.testing.expectEqual(@as(f32, 0), s);
    var no_candidate: usize = 0;
    for (rec.items()) |r| switch (r.payload) {
        .render => |e| if (e.transition == .dropped and e.fallback == .no_candidate) {
            no_candidate += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), no_candidate);
}

test "live runtime: fake device, real worker, stress input" {
    const io = std.testing.io;
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    var engine = try audio.Engine.init(gpa, &rig.ctx);
    defer engine.deinit(gpa);
    const rt = try audio.live.Runtime.init(gpa, io, &engine);
    defer rt.deinit(gpa);
    rt.record_audio = false;
    // No attack starts: synthetic bursts every 50-150 ms.
    rt.input = .{ .stress = .init(rig.loaded.pcm, &.{}, &.{}, 7) };
    const records = try gpa.create(audio.live.RecordRing);
    defer gpa.destroy(records);
    records.* = .{};
    var worker: audio.live.Worker = .{ .core = &engine.core, .bank = &engine.bank, .io = io, .records = records, .callbacks_seen = &rt.callbacks_seen };
    var dev: audio.live.FakeDevice = .{ .rt = rt };
    try worker.start();
    try dev.start();
    std.Io.sleep(io, .fromMilliseconds(600), .awake) catch {};
    dev.join();
    worker.join();

    const n = rt.callbacks_seen.load(.monotonic);
    try std.testing.expect(n > 150);
    try std.testing.expectEqual(n, rt.timing.total);
    try std.testing.expectEqual(@as(Sample, @intCast(n * 64)), rt.block_start);
    try std.testing.expect(engine.core.stats.onsets > 0);
    try std.testing.expectEqual(@as(u64, 0), rt.records_dropped + rt.events_dropped + rt.recorder_overflow);
    try std.testing.expectEqual(@as(u64, 0), engine.core.stats.jobs_dropped);
    // Every onset reached the worker, and its query is in the worker's ring.
    var queries: u64 = 0;
    while (records.pop()) |r| queries += @intFromBool(r.payload == .query);
    try std.testing.expectEqual(worker.solved.load(.monotonic), queries);
    // The callback's render events are all in its own ring.
    var renders: u64 = 0;
    while (rt.records.pop()) |r| renders += @intFromBool(r.payload == .render);
    var events: u64 = 0;
    while (rt.events.pop()) |_| events += 1;
    try std.testing.expectEqual(renders, events);
}

test "live histogram percentiles" {
    var h: audio.live.Histogram = .{};
    for (1..101) |i| h.add(i * 1000 - 1);
    const p = h.percentiles();
    try std.testing.expectEqual(@as(u64, 100), p.count);
    try std.testing.expectEqual(@as(f64, 50_000), p.p50);
    try std.testing.expectEqual(@as(f64, 99_000), p.p99);
    try std.testing.expectEqual(@as(f64, 99_999), p.max);
    try std.testing.expectEqual(@as(u64, 60), h.countAbove(40_000));
}

test "stress input: hits every 50-150 ms from attack starts" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const starts = [_]usize{ 4800, 33600 };
    const room = [_]usize{ 9600, 9600 };
    var s: audio.live.Stress = .init(rig.loaded.pcm, &starts, &room, 3);
    var buf: [64]f32 = undefined;
    for (0..750) |_| s.fill(&buf); // one second
    try std.testing.expect(s.hits >= 7 and s.hits <= 21);
}
