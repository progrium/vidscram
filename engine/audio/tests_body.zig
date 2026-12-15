//! Tests for the performance renderer: gate, envelope following, body
//! decisions, crossfades with seam search, late and stale body results,
//! source boundaries, and the selection policy over the exact search.

const std = @import("std");
const contracts = @import("contracts");
const clock = @import("clock");
const search = @import("search");
const audio = @import("root.zig");
const a1 = audio.spike_a1;
const core = audio.core;
const Sample = contracts.Sample;
const Recorder = contracts.causality.Recorder;
const gpa = std.testing.allocator;

const kick = 0;
const pluck = 1;
const hat = 2;

const Run = struct {
    engine: audio.Engine,
    output: []f32,
    events: []contracts.RenderEvent,

    fn deinit(r: *Run) void {
        gpa.free(r.output);
        gpa.free(r.events);
    }

    fn first(r: Run, tr: contracts.Transition) ?contracts.RenderEvent {
        for (r.events) |e| if (e.transition == tr) return e;
        return null;
    }

    fn count(r: Run, tr: contracts.Transition, fb: contracts.Fallback) usize {
        var n: usize = 0;
        for (r.events) |e| if (e.transition == tr and e.fallback == fb) {
            n += 1;
        };
        return n;
    }
};

fn perform(rig: *const a1.Rig, opts: audio.Options, input: []const f32) !Run {
    var engine = audio.Engine.initOptions(&rig.ctx, opts);
    const output = try gpa.alloc(f32, input.len);
    errdefer gpa.free(output);
    var rec = try Recorder.init(gpa, contracts.causality.recorder_capacity(input.len));
    defer rec.deinit(gpa);
    audio.runFake(&engine, input, output, &rec);
    try std.testing.expect(!rec.overflow);
    var list: std.ArrayList(contracts.RenderEvent) = .empty;
    errdefer list.deinit(gpa);
    for (rec.items()) |r| switch (r.payload) {
        .render => |e| try list.append(gpa, e),
        else => {},
    };
    try std.testing.expectEqual(@as(u64, 0), engine.boundary_reads);
    try std.testing.expectEqual(@as(u64, 0), engine.handoff_overflow);
    return .{ .engine = engine, .output = output, .events = try list.toOwnedSlice(gpa) };
}

fn gated() audio.Options {
    return .performance(.{});
}

fn bank(rig: *const a1.Rig) audio.Bank {
    return .fromCollection(&rig.loaded, .all);
}

/// Scripted selector: continue, except cut at one hop.
const Script = struct {
    hops: usize = 0,
    cut_at: ?usize = null,
    /// Cut target relative to the continuation, or absolute.
    relative: ?Sample = null,
    absolute: ?core.BodyDecision.Target = null,
    continuation_at_cut: ?core.BodyDecision.Target = null,

    fn selector(self: *Script) audio.select.Selector {
        return .{ .ctx = self, .selectFn = pick };
    }

    fn pick(ctx: *anyopaque, job: *const core.BodyJob) audio.select.Answer {
        const self: *Script = @ptrCast(@alignCast(ctx));
        defer self.hops += 1;
        if (self.cut_at != self.hops) return .{};
        self.continuation_at_cut = job.continuation;
        if (self.absolute) |target| return .{ .jump = target };
        const cont = job.continuation orelse return .{};
        return .{ .jump = .{ .source_id = cont.source_id, .source_sample = cont.source_sample + self.relative.? } };
    }
};

test "gate: the voice stops when the input does, 20 ms release" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const b = bank(rig);
    // 1500 samples of the pluck, then only the noise floor.
    const onset: Sample = 2000;
    const input = try a1.makeInput(gpa, &b, &.{}, 64 * 300, 3);
    defer gpa.free(input);
    for (0..1500) |i| input[@intCast(onset + @as(Sample, @intCast(i)))] += 0.8 * b.sample(pluck, @intCast(i));
    var run = try perform(rig, gated(), input);
    defer run.deinit();

    const attack = run.first(.attack).?;
    const fade = run.first(.fade_out).?;
    try std.testing.expectEqual(contracts.Fallback.none, fade.fallback);
    try std.testing.expectEqual(attack.event_id, fade.event_id);
    // The close is applied 384 samples after the input envelope fell
    // through the close threshold, which takes a few ms of decay.
    const input_end = onset + 1500 + 384;
    try std.testing.expect(fade.actual_sample > input_end and fade.actual_sample < input_end + 1200);
    try std.testing.expectEqual(attack.source_cursor + (fade.actual_sample - attack.actual_sample), fade.source_cursor);
    const fade_at: usize = @intCast(fade.actual_sample);
    var before: f32 = 0;
    for (run.output[fade_at - 200 .. fade_at]) |s| before = @max(before, @abs(s));
    try std.testing.expect(before > 0.01);
    for (run.output[fade_at + 960 ..]) |s| try std.testing.expectEqual(@as(f32, 0), s);
    try std.testing.expectEqual(@as(u64, 1), run.engine.core.stats.gate_closes);
}

test "level following: the mic gain does not matter, a softer hit plays softer" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const b = bank(rig);
    // A kick, then the same kick 12 dB softer 200 ms later.
    const input = try a1.makeInput(gpa, &b, &.{
        .{ .sound = kick, .onset = 2000, .level = 0.5 },
        .{ .sound = kick, .onset = 11600, .level = 0.125 },
    }, 64 * 400, 3);
    defer gpa.free(input);
    var loud = try perform(rig, gated(), input);
    defer loud.deinit();

    // The same performance with the mic turned down 10 dB.
    for (input) |*s| s.* *= 0.3;
    var quiet = try perform(rig, gated(), input);
    defer quiet.deinit();

    var gains: [2][2]f32 = undefined;
    for ([_]*const Run{ &loud, &quiet }, 0..) |run, k| {
        var n: usize = 0;
        for (run.events) |e| if (e.transition == .attack) {
            gains[k][n] = e.gain;
            n += 1;
        };
        try std.testing.expectEqual(@as(usize, 2), n);
    }
    // The input is measured against its own recent peak.
    for (gains[0], gains[1]) |g, q| try std.testing.expectApproxEqRel(g, q, 0.01);
    // Followed at half strength: 12 dB softer plays about 6 dB softer
    // (the reference has decayed by 7% over the 200 ms).
    try std.testing.expectApproxEqAbs(@as(f32, 0.517), gains[0][1] / gains[0][0], 0.03);
    // Bounded.
    const r: audio.core.Render = .{};
    for (gains[0]) |g| try std.testing.expect(g >= r.min_gain and g <= r.max_gain);
}

test "body decisions: continue events land on their due samples with the right cursor" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const b = bank(rig);
    const input = try a1.makeInput(gpa, &b, &.{.{ .sound = pluck, .onset = 2000, .level = 0.8 }}, 64 * 400, 3);
    defer gpa.free(input);
    var script: Script = .{};
    var opts = gated();
    opts.body = script.selector();
    var run = try perform(rig, opts, input);
    defer run.deinit();

    const attack = run.first(.attack).?;
    const onset = attack.due_sample - 384;
    var n: Sample = 0;
    for (run.events) |e| {
        if (e.transition != .@"continue") continue;
        n += 1;
        try std.testing.expectEqual(onset + 240 * n, e.observation_end);
        try std.testing.expectEqual(e.observation_end + 384, e.due_sample);
        try std.testing.expectEqual(e.due_sample, e.actual_sample);
        try std.testing.expect(e.ready_sample <= e.due_sample and e.ready_sample >= e.observation_end);
        try std.testing.expectEqual(attack.source_id, e.source_id);
        try std.testing.expectEqual(attack.source_cursor + (e.actual_sample - attack.actual_sample), e.source_cursor);
    }
    try std.testing.expect(n >= 20);
    try std.testing.expectEqual(@as(u64, @intCast(n)), run.engine.core.stats.body_continues);
    // Decisions due after the gate closed are dropped as stale, not played.
    const fade = run.first(.fade_out).?;
    for (run.events) |e| {
        if (e.transition == .dropped) {
            try std.testing.expectEqual(contracts.Fallback.stale_event, e.fallback);
            try std.testing.expect(e.due_sample >= fade.actual_sample);
        }
    }
}

test "seam search: a cut 20 samples off the continuation is pulled back onto it" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const b = bank(rig);
    const input = try a1.makeInput(gpa, &b, &.{.{ .sound = pluck, .onset = 2000, .level = 0.8 }}, 64 * 400, 3);
    defer gpa.free(input);

    var plain: Script = .{};
    var opts = gated();
    opts.body = plain.selector();
    var base = try perform(rig, opts, input);
    defer base.deinit();

    for ([_]Sample{ 20, -37, 48 }) |off| {
        var script: Script = .{ .cut_at = 10, .relative = off };
        opts.body = script.selector();
        var run = try perform(rig, opts, input);
        defer run.deinit();
        const cut = run.first(.crossfade).?;
        // The waveform matches exactly where playback already is.
        try std.testing.expectEqual(script.continuation_at_cut.?.source_sample, cut.source_cursor);
        try std.testing.expectEqual(cut.due_sample, cut.actual_sample);
        // Crossfading a signal into itself changes nothing audible.
        var worst: f32 = 0;
        for (run.output, base.output) |x, y| worst = @max(worst, @abs(x - y));
        try std.testing.expect(worst < 1e-3);
        try std.testing.expectEqual(@as(u64, 1), run.engine.core.stats.body_cuts);
        try std.testing.expectEqual(@as(u64, 0), run.engine.core.stats.voice_steals);
    }
}

test "cut to another source: 2 ms crossfade at the best seam within 1 ms" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const b = bank(rig);
    const input = try a1.makeInput(gpa, &b, &.{.{ .sound = pluck, .onset = 2000, .level = 0.8 }}, 64 * 400, 3);
    defer gpa.free(input);
    const target: core.BodyDecision.Target = .{ .source_id = 0, .source_sample = 4800 + 1000 };
    var script: Script = .{ .cut_at = 10, .absolute = target };
    var opts = gated();
    opts.body = script.selector();
    var run = try perform(rig, opts, input);
    defer run.deinit();

    const cut = run.first(.crossfade).?;
    try std.testing.expectEqual(@as(contracts.SourceId, 0), cut.source_id);
    try std.testing.expect(@abs(cut.source_cursor - target.source_sample) <= 48);

    // Independent brute force over the collection PCM.
    const old = script.continuation_at_cut.?;
    const pcm = rig.loaded.pcm;
    const src0 = rig.loaded.manifest.source(0).?;
    const src1 = rig.loaded.manifest.source(old.source_id).?;
    var best: Sample = 0;
    var best_cost: i64 = std.math.maxInt(i64);
    var d: Sample = -48;
    while (d <= 48) : (d += 1) {
        var cost: i64 = 0;
        for (0..32) |i| {
            const x: i64 = pcm[@intCast(src1.pcm_start + old.source_sample + @as(Sample, @intCast(i)))];
            const y: i64 = pcm[@intCast(src0.pcm_start + target.source_sample + d + @as(Sample, @intCast(i)))];
            cost += (x - y) * (x - y);
        }
        if (cost < best_cost or (cost == best_cost and @abs(d) < @abs(best))) {
            best_cost = cost;
            best = d;
        }
    }
    try std.testing.expectEqual(target.source_sample + best, cut.source_cursor);

    // After the 96-sample crossfade only the new source sounds.
    const at: usize = @intCast(cut.actual_sample);
    for (120..400) |i| {
        const src = contracts.engine.Loaded.sourcePcm(rig.loaded, src0)[@intCast(cut.source_cursor + @as(Sample, @intCast(i)))];
        if (@abs(@as(i32, src)) < 2000) continue;
        const g = run.output[at + i] / (@as(f32, @floatFromInt(src)) / 32768.0);
        try std.testing.expect(g >= 0.24 and g <= 4.01);
    }
    // Later body decisions continue the new selection.
    var later: usize = 0;
    for (run.events) |e| {
        if (e.transition == .@"continue" and e.actual_sample > cut.actual_sample) {
            later += 1;
            try std.testing.expectEqual(@as(contracts.SourceId, 0), e.source_id);
            try std.testing.expectEqual(cut.source_cursor + (e.actual_sample - cut.actual_sample), e.source_cursor);
        }
    }
    try std.testing.expect(later > 0);
}

test "late body decisions are dropped and the audio is unchanged" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const b = bank(rig);
    const input = try a1.makeInput(gpa, &b, &.{.{ .sound = pluck, .onset = 2000, .level = 0.8 }}, 64 * 400, 3);
    defer gpa.free(input);
    var base = try perform(rig, gated(), input);
    defer base.deinit();

    // Every decision would cut to the kick, and every one is 9 callbacks
    // late: 64 samples past its due sample at best.
    var script: Script = .{ .absolute = .{ .source_id = 0, .source_sample = 5800 } };
    var opts = gated();
    opts.body = script.selector();
    opts.body_handoff = .{ .fixed = 9 };
    script.cut_at = 5;
    var run = try perform(rig, opts, input);
    defer run.deinit();
    try std.testing.expectEqual(@as(usize, 0), run.count(.crossfade, .none));
    try std.testing.expectEqual(@as(usize, 0), run.count(.@"continue", .none));
    const late = run.count(.dropped, .body_deadline);
    try std.testing.expect(late >= 20);
    try std.testing.expectEqual(@as(u64, late), run.engine.core.stats.late_bodies);
    for (run.events) |e| {
        if (e.transition != .dropped) continue;
        try std.testing.expectEqual(@as(Sample, -1), e.actual_sample);
        try std.testing.expect(e.ready_sample > e.due_sample);
    }
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(base.output), std.mem.sliceAsBytes(run.output));
}

test "body decisions of one attack are all due before the next attack starts" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const b = bank(rig);
    const hits = [_]a1.Hit{ .{ .sound = pluck, .onset = 2000, .level = 0.4 }, .{ .sound = kick, .onset = 5000, .level = 1.0 } };
    const input = try a1.makeInput(gpa, &b, &hits, 64 * 400, 3);
    defer gpa.free(input);
    var script: Script = .{};
    var opts = gated();
    opts.body = script.selector();
    // A body decision is due 384 samples after its observation end, and a
    // new onset ends the old attack's hops, so even a slow worker cannot
    // deliver a pluck decision that is due after the kick has started.
    opts.body_handoff = .{ .fixed = 4 };
    var run = try perform(rig, opts, input);
    defer run.deinit();

    var attacks: [2]contracts.RenderEvent = undefined;
    var n: usize = 0;
    for (run.events) |e| if (e.transition == .attack) {
        attacks[n] = e;
        n += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), n);
    var before: usize = 0;
    for (run.events) |e| {
        if (e.transition == .@"continue" and e.actual_sample < attacks[1].actual_sample) {
            before += 1;
            try std.testing.expectEqual(attacks[0].source_id, e.source_id);
        }
        if (e.transition == .@"continue" and e.actual_sample >= attacks[1].actual_sample) {
            try std.testing.expectEqual(attacks[1].source_id, e.source_id);
            try std.testing.expectEqual(attacks[1].source_cursor + (e.actual_sample - attacks[1].actual_sample), e.source_cursor);
        }
    }
    try std.testing.expect(before >= 10);
}

test "source boundary: playback fades out on the last sample of its source" {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const b = bank(rig);
    // A hat, then 400 ms of sustained noise that keeps the gate open past
    // the 300 ms left in the hat's source.
    const input = try a1.makeInput(gpa, &b, &.{.{ .sound = hat, .onset = 2000, .level = 0.8 }}, 64 * 500, 3);
    defer gpa.free(input);
    var rng = contracts.SplitMix64.init(9);
    for (input[2000..][0..19_200]) |*s| s.* += @floatCast(0.2 * rng.signed());
    // A cut aimed at the very end of a source is refused.
    var script: Script = .{ .cut_at = 8, .absolute = .{ .source_id = 1, .source_sample = 48_000 - 100 } };
    var opts = gated();
    opts.body = script.selector();
    var run = try perform(rig, opts, input);
    defer run.deinit();

    const attack = run.first(.attack).?;
    const res = b.residents[hat];
    try std.testing.expectEqual(res.source_sample, attack.source_cursor);
    try std.testing.expectEqual(@as(usize, 1), run.count(.dropped, .source_boundary));
    try std.testing.expectEqual(@as(usize, 1), run.count(.fade_out, .source_boundary));
    for (run.events) |e| {
        if (e.transition != .fade_out) continue;
        try std.testing.expectEqual(contracts.Fallback.source_boundary, e.fallback);
        // The 2 ms fade ends exactly on the source's last sample.
        try std.testing.expectEqual(@as(Sample, 48_000 - 96), e.source_cursor);
        try std.testing.expectEqual(attack.actual_sample + res.to_source_end - 96, e.actual_sample);
    }
    const end: usize = @intCast(attack.actual_sample + res.to_source_end);
    for (run.output[end..]) |s| try std.testing.expectEqual(@as(f32, 0), s);
}

// ---------------------------------------------------------------------------
// Selection policy over the exact search. The index vector is opaque to
// the engine, so the test brings its own: level and zero-crossing rate of
// the last two hops.

fn testVector(history: []const f32) ?contracts.Vector {
    if (history.len < 480) return null;
    var v: [contracts.types.body_dims]f32 = @splat(0);
    const tail = history[history.len - 480 ..];
    for (0..2) |half| {
        const part = tail[half * 240 ..][0..240];
        var e: f32 = 0;
        var crossings: f32 = 0;
        for (part, 0..) |x, i| {
            e += x * x;
            if (i > 0 and (x < 0) != (part[i - 1] < 0)) crossings += 1;
        }
        v[half] = @sqrt(e / 240.0);
        v[2 + half] = crossings / 240.0;
    }
    if (v[0] < 0.005 and v[1] < 0.005) return null;
    return .init(&v);
}

test "search selector: holds a matching selection, cuts when the input moves to another sound" {
    const fixture = @import("fixture");
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    const b = bank(rig);
    const loaded = &rig.loaded;

    // Index every audible hop of the collection with the test vector.
    var frags: std.ArrayList(contracts.Fragment) = .empty;
    defer frags.deinit(gpa);
    const scratch = try gpa.alloc(f32, 480);
    defer gpa.free(scratch);
    for (loaded.manifest.sources) |src| {
        const pcm = loaded.sourcePcm(src);
        var pos: usize = 480;
        while (pos + 480 <= pcm.len) : (pos += 240) {
            for (scratch, pcm[pos - 480 .. pos]) |*d, x| d.* = audio.bank.toFloat(x);
            const v = testVector(scratch) orelse continue;
            try frags.append(gpa, .{
                .fragment_id = .derive(@splat(@intCast(src.source_id)), @intCast(pos), 1, .body),
                .source_id = src.source_id,
                .kind = .body,
                .source_sample = @intCast(pos),
                .vector = v,
            });
        }
    }
    var coll = try search.Collection.build(gpa, frags.items, loaded.manifest.sources);
    defer coll.deinit(gpa);

    // Performance: 3600 samples of the pluck, then the kick from 75 ms in,
    // which is quieter than the pluck there, so no new onset fires.
    const onset: Sample = 2000;
    const input = try a1.makeInput(gpa, &b, &.{}, 64 * 300, 3);
    defer gpa.free(input);
    for (0..3600) |i| input[@intCast(onset + @as(Sample, @intCast(i)))] += b.sample(pluck, @intCast(i));
    for (3600..4700) |i| input[@intCast(onset + @as(Sample, @intCast(i)))] += b.sample(kick, @intCast(i));

    var sel: audio.select.SearchSelector = .{ .collection = &coll, .vectorFn = testVector, .continuity = 0 };
    var opts = gated();
    opts.body = sel.selector();
    var run = try perform(rig, opts, input);
    defer run.deinit();

    try std.testing.expectEqual(@as(usize, 1), run.count(.attack, .none));
    const attack = run.first(.attack).?;
    try std.testing.expectEqual(b.residents[pluck].source_sample, attack.source_cursor);

    // While the input is the pluck, the selection holds.
    var first_cut: ?contracts.RenderEvent = null;
    var last_cut: ?contracts.RenderEvent = null;
    var holds_before: usize = 0;
    var holds_after: usize = 0;
    for (run.events) |e| {
        if (e.transition == .crossfade) {
            if (first_cut == null) first_cut = e;
            last_cut = e;
            holds_after = 0;
        }
        if (e.transition == .@"continue") {
            if (first_cut == null) holds_before += 1 else holds_after += 1;
        }
    }
    try std.testing.expect(holds_before >= 10);
    const cut0 = first_cut.?;
    try std.testing.expect(cut0.observation_end > onset + 3600);

    // It ends up in a kick, at the position that matches the input.
    const cut = last_cut.?;
    const spec = fixture.tiny.sources[cut.source_id];
    var kick_start: ?Sample = null;
    for (spec.hits) |h| {
        if (h.sound == .kick and cut.source_cursor >= h.at and cut.source_cursor < h.at + 4800) kick_start = h.at;
    }
    const into_kick = cut.source_cursor - kick_start.?;
    const into_input = cut.observation_end - (attack.due_sample - 384);
    try std.testing.expect(@abs(into_kick - into_input) <= 48);
    try std.testing.expect(holds_after >= 1);
    // Queries and candidates were traced with the opaque vector intact.
    try std.testing.expect(run.engine.core.stats.body_cuts >= 1);
}

test "Engine.init re-selects bodies when the collection carries real descriptors" {
    const dsp = @import("dsp");
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);

    // Describe the tiny sources the way the importer does.
    var frags: std.ArrayList(contracts.Fragment) = .empty;
    defer frags.deinit(gpa);
    var base: i64 = 0;
    for (rig.loaded.manifest.sources) |src| {
        var d = try dsp.describeSourceI16(gpa, src.source_id, @splat(@intCast(src.source_id)), rig.loaded.sourcePcm(src));
        defer d.deinit(gpa);
        for (d.fragments) |f| {
            var g = f;
            g.features_ref += base;
            try frags.append(gpa, g);
        }
        base += @intCast(d.features.len);
    }
    var loaded = rig.loaded;
    loaded.fragments = frags.items;
    const ctx: contracts.engine.Context = .{ .collection = &loaded, .settings = .{ .continuity = 0 } };

    const input = try rig.fx.performance();
    const output = try gpa.alloc(f32, input.len);
    defer gpa.free(output);
    var rec = try Recorder.init(gpa, contracts.causality.recorder_capacity(input.len));
    defer rec.deinit(gpa);
    try contracts.causality.run(audio.Engine, gpa, &ctx, input, output, &rec);

    var body_queries: usize = 0;
    var attacks: usize = 0;
    var decisions: usize = 0;
    for (rec.items()) |r| switch (r.payload) {
        .query => |q| {
            try std.testing.expect(q.isWellFormed());
            if (q.kind == .body) {
                body_queries += 1;
                try std.testing.expectEqual(q.observation_end + 384, q.deadline);
            }
        },
        .render => |e| switch (e.transition) {
            .attack => attacks += 1,
            .@"continue", .crossfade => {
                decisions += 1;
                try std.testing.expectEqual(e.due_sample, e.actual_sample);
            },
            else => {},
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 4), attacks);
    try std.testing.expect(body_queries >= 20);
    try std.testing.expect(decisions >= 20);

    // And it stays causal with search in the loop.
    var cut: usize = 64 * 100;
    while (cut <= input.len) : (cut += 64 * 150) {
        _ = try contracts.causality.expectCausal(audio.Engine, gpa, &ctx, input, cut, 0xC0FFEE);
    }
}

/// The tiny sources described the way the importer does.
fn describedFragments(rig: *const a1.Rig) !std.ArrayList(contracts.Fragment) {
    const dsp = @import("dsp");
    var frags: std.ArrayList(contracts.Fragment) = .empty;
    errdefer frags.deinit(gpa);
    var base: i64 = 0;
    for (rig.loaded.manifest.sources) |src| {
        var d = try dsp.describeSourceI16(gpa, src.source_id, @splat(@intCast(src.source_id)), rig.loaded.sourcePcm(src));
        defer d.deinit(gpa);
        for (d.fragments) |f| {
            var g = f;
            g.features_ref += base;
            try frags.append(gpa, g);
        }
        base += @intCast(d.features.len);
    }
    return frags;
}

const AttackRun = struct {
    attack_queries: usize = 0,
    attack_candidates: usize = 0,
    on_time: usize = 0,
    fallbacks: usize = 0,
    stale: usize = 0,
    /// Attacks whose start is the searched candidate of the same event.
    matched: usize = 0,
    /// Attacks whose start is one of the three residents.
    resident: usize = 0,
    stats: core.Stats = .{},
};

fn attackRun(handoff: ?u8) !AttackRun {
    const rig = try a1.Rig.create(gpa);
    defer rig.destroy(gpa);
    var frags = try describedFragments(rig);
    defer frags.deinit(gpa);
    var loaded = rig.loaded;
    loaded.fragments = frags.items;
    const ctx: contracts.engine.Context = .{ .collection = &loaded, .settings = .{ .continuity = 0 } };

    const input = try rig.fx.performance();
    const output = try gpa.alloc(f32, input.len);
    defer gpa.free(output);
    var rec = try Recorder.init(gpa, contracts.causality.recorder_capacity(input.len));
    defer rec.deinit(gpa);

    var eng = try audio.Engine.init(gpa, &ctx);
    defer eng.deinit(gpa);
    if (handoff) |h| eng.opts.handoff = .{ .fixed = h };
    var at: usize = 0;
    while (at + 64 <= input.len) : (at += 64) {
        rec.delivered_end = @intCast(at + 64);
        eng.processBlock(@intCast(at), input[at..][0..64], output[at..][0..64], &rec);
    }

    var run: AttackRun = .{ .stats = eng.core.stats };
    const items = rec.items();
    for (items) |r| switch (r.payload) {
        .query => |q| if (q.kind == .attack) {
            try std.testing.expect(q.isWellFormed());
            try std.testing.expectEqual(q.observation_end + (384 - 168), q.deadline);
            run.attack_queries += 1;
        },
        .candidate => |c| if (c.kind == .attack) {
            run.attack_candidates += 1;
            // The candidate is an attack fragment of the collection.
            var known = false;
            for (frags.items) |f| {
                if (f.kind == .attack and std.meta.eql(f.fragment_id, c.fragment_id) and f.source_id == c.source_id and f.source_sample == c.source_sample) known = true;
            }
            try std.testing.expect(known);
        },
        .render => |e| switch (e.transition) {
            .attack => {
                try std.testing.expectEqual(e.due_sample, e.actual_sample);
                if (e.fallback == .none) run.on_time += 1;
                if (e.fallback == .attack_deadline) run.fallbacks += 1;
                for (items) |o| switch (o.payload) {
                    .candidate => |c| if (c.kind == .attack and c.event_id == e.event_id and
                        c.source_id == e.source_id and c.source_sample == e.source_cursor)
                    {
                        run.matched += 1;
                        break;
                    },
                    else => {},
                };
                for (eng.bank.residents[0..eng.bank.count]) |res| {
                    if (res.source_id == e.source_id and res.source_sample == e.source_cursor) {
                        run.resident += 1;
                        break;
                    }
                }
            },
            .dropped => if (e.fallback == .stale_event) {
                run.stale += 1;
            },
            else => {},
        },
    };
    return run;
}

test "attack search: each onset plays the nearest attack in the whole collection" {
    const run = try attackRun(null);
    try std.testing.expectEqual(@as(usize, 4), run.attack_queries);
    try std.testing.expectEqual(@as(usize, 4), run.attack_candidates);
    try std.testing.expectEqual(@as(usize, 4), run.on_time);
    try std.testing.expectEqual(@as(usize, 4), run.matched);
    try std.testing.expectEqual(@as(usize, 0), run.fallbacks);
    try std.testing.expectEqual(@as(u64, 0), run.stats.boundary_reads);
}

test "attack search: a late result falls back to a resident and is dropped as stale" {
    const run = try attackRun(6);
    // The search still ran and was traced.
    try std.testing.expectEqual(@as(usize, 4), run.attack_queries);
    try std.testing.expectEqual(@as(usize, 4), run.attack_candidates);
    // Every attack played a resident on its due sample, counted as fallback.
    try std.testing.expectEqual(@as(usize, 0), run.on_time);
    try std.testing.expectEqual(@as(usize, 4), run.fallbacks);
    try std.testing.expectEqual(@as(usize, 4), run.resident);
    try std.testing.expectEqual(@as(u64, 4), run.stats.fallbacks);
    // The late results were discarded by event ID.
    try std.testing.expectEqual(@as(u64, 4), run.stats.stale_decisions);
    try std.testing.expect(run.stale >= 4);
}
