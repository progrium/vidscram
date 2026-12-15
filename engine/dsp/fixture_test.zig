//! Descriptor checks against the tiny fixture, and the causality harness
//! run over a small matcher that issues real attack and body queries.

const std = @import("std");
const c = @import("contracts");
const fx = @import("fixture").tiny;
const attack = @import("attack.zig");
const body = @import("body.zig");
const score = @import("score.zig");
const History = @import("history.zig").History;

fn toFloat(gpa: std.mem.Allocator, pcm: []const i16) ![]f32 {
    const out = try gpa.alloc(f32, pcm.len);
    for (out, pcm) |*o, x| o.* = @as(f32, @floatFromInt(x)) * (1.0 / 32768.0);
    return out;
}

fn attackAt(x: []const f32, onset: usize) attack.Features {
    const pre = x[onset - @min(onset, 256) .. onset];
    return attack.attackFeatures(x[onset..][0..attack.default_prefix], pre);
}

test "every performance hit is closest to an attack of its own sound" {
    const gpa = std.testing.allocator;
    const perf_pcm = try fx.performanceSamples(gpa);
    defer gpa.free(perf_pcm);
    const perf = try toFloat(gpa, perf_pcm);
    defer gpa.free(perf);

    var srcs: [fx.sources.len][]f32 = undefined;
    for (fx.sources, &srcs) |s, *out| {
        const pcm = try fx.sourceSamples(gpa, s);
        defer gpa.free(pcm);
        out.* = try toFloat(gpa, pcm);
    }
    defer for (srcs) |s| gpa.free(s);

    for (fx.perf_hits) |h| {
        const q = attackAt(perf, @intCast(h.onset));
        try std.testing.expect(q.isValid());
        var best: ?fx.Sound = null;
        var best_d: f32 = std.math.inf(f32);
        for (fx.sources, srcs) |s, x| for (s.hits) |hit| {
            const cand = attackAt(x, @intCast(hit.at));
            const d = score.attackScore(&q, &cand).?.distance;
            if (d < best_d) {
                best_d = d;
                best = hit.sound;
            }
        };
        try std.testing.expectEqual(h.sound, best.?);
    }
}

test "the pluck settles on its pitch and the hat stays noisy" {
    const gpa = std.testing.allocator;
    const pcm = try fx.sourceSamples(gpa, fx.sources[1]);
    defer gpa.free(pcm);
    const x = try toFloat(gpa, pcm);
    defer gpa.free(x);

    // src1: hat at 2400, pluck (440 Hz) at 9600.
    const pluck = body.analyze(x[9600 .. 9600 + 2400], null);
    try std.testing.expect(pluck.hasPitch());
    try std.testing.expectApproxEqAbs(@log2(@as(f32, 440)), pluck.log2_pitch, 0.01);
    const hat = body.analyze(x[2400 .. 2400 + 960], null);
    try std.testing.expect(hat.isActive() and !hat.hasPitch());
    try std.testing.expect(hat.flatness > pluck.flatness and hat.centroid > pluck.centroid);
    // Silence before the hat is excluded from matching.
    try std.testing.expect(!body.analyze(x[0..2400], null).isActive());
    const w = score.weights(.percussion);
    try std.testing.expect(score.bodyScore(&hat, &pluck, w).?.distance > 0.1);
}

/// A minimal matcher: a threshold onset detector feeding the real
/// descriptors. It emits an attack query once the 168-sample prefix has
/// been delivered and a body query every hop for 50 ms after the onset.
const Matcher = struct {
    history: History(4096) = .{},
    next_id: c.EventId = 1,
    onset: ?c.Sample = null,
    attack_sent: bool = false,
    bodies_sent: u32 = 0,
    /// Consecutive samples under the threshold; an onset needs 10 ms of them.
    quiet: u32 = quiet_needed,

    const threshold = 0.05;
    const quiet_needed = 480;
    const body_hops = 10;

    pub fn init(_: std.mem.Allocator, _: *const c.engine.Context) !Matcher {
        return .{};
    }
    pub fn deinit(_: *Matcher, _: std.mem.Allocator) void {}

    pub fn processBlock(self: *Matcher, block_start: c.Sample, input: *const [c.block_frames]f32, output: *[c.block_frames]f32, rec: *c.causality.Recorder) void {
        @memset(output, 0);
        self.history.push(input);
        for (input, 0..) |x, k| {
            const at = block_start + @as(c.Sample, @intCast(k));
            if (@abs(x) <= threshold) {
                self.quiet +|= 1;
                continue;
            }
            if (self.quiet >= quiet_needed) {
                self.onset = at;
                self.attack_sent = false;
                self.bodies_sent = 0;
            }
            self.quiet = 0;
        }
        const on = self.onset orelse return;
        const delivered = self.history.total;
        if (!self.attack_sent and delivered >= on + c.types.attack_prefix) {
            self.attack_sent = true;
            const prefix = self.history.range(on, on + c.types.attack_prefix).?;
            const pre = self.history.range(@max(0, on - 256), on).?;
            rec.emit(.{ .query = .{
                .event_id = self.next_id,
                .observation_end = on + c.types.attack_prefix,
                .onset_sample = on,
                .deadline = on + c.schedule_offset,
                .active_groups = .all,
                .kind = .attack,
                .vector = attack.attackVector(prefix[0..attack.default_prefix], pre),
            } });
            self.next_id += 1;
        }
        while (self.bodies_sent < body_hops) {
            const end = on + c.types.body_hop * (self.bodies_sent + 1);
            if (delivered < end) break;
            self.bodies_sent += 1;
            var raw: [c.types.body_dims]f32 = undefined;
            const f = body.analyze(self.history.range(on, end).?, &raw);
            const stats: body.Stats = .{};
            rec.emit(.{ .query = .{
                .event_id = self.next_id,
                .observation_end = end,
                .onset_sample = on,
                .deadline = end + c.types.body_hop,
                .active_groups = .all,
                .kind = .body,
                .vector = stats.standardize(&raw, f.hasPitch()),
            } });
            self.next_id += 1;
        }
    }
};

test "descriptors never depend on samples that were not delivered" {
    const gpa = std.testing.allocator;
    const pcm = try fx.performanceSamples(gpa);
    defer gpa.free(pcm);
    const perf = try toFloat(gpa, pcm);
    defer gpa.free(perf);

    // The matcher needs no collection.
    const empty: c.engine.Loaded = .{ .manifest = .{ .sources = &.{} }, .pcm = &.{}, .fragments = &.{} };
    const ctx: c.engine.Context = .{ .collection = &empty };

    // Cut at every block boundary around each hit, where a look-ahead
    // would change a decision, and sparsely elsewhere.
    var total: usize = 0;
    var cut: usize = 0;
    while (cut <= perf.len) : (cut += c.block_frames) {
        var near = false;
        for (fx.perf_hits) |h| {
            const on: usize = @intCast(h.onset);
            if (cut + 128 >= on and cut <= on + 2400 + 128) near = true;
        }
        if (!near and (cut / c.block_frames) % 25 != 0) continue;
        const r = try c.causality.expectCausal(Matcher, gpa, &ctx, perf, cut, 0xB1 + cut);
        total += r.compared;
    }
    // The intact run issues one attack and ten body queries per hit.
    const full = try c.causality.expectCausal(Matcher, gpa, &ctx, perf, perf.len, 1);
    try std.testing.expectEqual(fx.perf_hits.len * 11, full.compared);
    try std.testing.expect(total > 0);
}

test "matcher queries are well formed and find the fixture onsets" {
    const gpa = std.testing.allocator;
    const pcm = try fx.performanceSamples(gpa);
    defer gpa.free(pcm);
    const perf = try toFloat(gpa, pcm);
    defer gpa.free(perf);
    var rec = try c.causality.Recorder.init(gpa, 256);
    defer rec.deinit(gpa);
    var m: Matcher = .{};
    var out: [c.block_frames]f32 = undefined;
    var i: usize = 0;
    while (i < perf.len) : (i += c.block_frames) {
        rec.delivered_end = @intCast(i + c.block_frames);
        m.processBlock(@intCast(i), perf[i..][0..c.block_frames], &out, &rec);
    }
    var hit: usize = 0;
    for (rec.items()) |r| {
        const q = r.payload.query;
        try std.testing.expect(q.isWellFormed());
        if (q.kind != .attack) continue;
        // The fixture's sharp sounds cross the threshold within a few
        // samples of their first sample; the pluck ramps in over 5 ms and
        // crosses this detector's fixed threshold 78 samples late.
        const want = fx.perf_hits[hit].onset;
        try std.testing.expect(q.onset_sample >= want and q.onset_sample < want + 128);
        hit += 1;
    }
    try std.testing.expectEqual(fx.perf_hits.len, hit);
}
