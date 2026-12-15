//! `--mode ideal`, replay only for now. Every 10 ms frame of the
//! performance is answered by the source frame whose last 50 ms is
//! closest to the performance's 50 ms ending at that frame's end. Waiting
//! for the whole frame costs 10 ms of latency on top of the engine's
//! 8 ms schedule offset: a frame heard at t plays at t + 10 ms + 384
//! samples. Nothing later than that is read, so the plan is causal. The
//! plan is a render-event script for the scripted engine, so video and
//! reporting work unchanged.

const std = @import("std");
const c = @import("contracts");
const dsp = @import("dsp");
const search = @import("search");
const Sample = c.Sample;

/// Frame length: 10 ms.
pub const frame: Sample = 480;
/// A jump must beat the continuation by this factor.
pub const improvement: f32 = 0.9;
/// Output delay of a frame after its start: the frame itself plus the
/// engine's schedule offset.
pub const delay: Sample = frame + c.types.schedule_offset;
/// Output level for the performance at its recent peak, and the gain
/// bounds (as the audio engine's level following).
pub const level_ref: f32 = 0.25;
pub const min_gain: f32 = 1.0 / 256.0;
pub const max_gain: f32 = 8.0;

const history: usize = dsp.body.history_max;

pub fn plan(gpa: std.mem.Allocator, loaded: *const c.engine.Loaded, input: []const f32) ![]c.RenderEvent {
    var col = try search.Collection.build(gpa, loaded.fragments, loaded.manifest.sources);
    defer col.deinit(gpa);
    const index = col.get(.body);

    const frames: usize = input.len / @as(usize, @intCast(frame));
    // The input's recent peak, decaying with a 3 s time constant per frame.
    const ref_decay: f32 = @exp(-@as(f32, @floatFromInt(frame)) / 144000.0);
    var input_ref: f32 = 0;

    var events: std.ArrayList(c.RenderEvent) = .empty;
    errdefer events.deinit(gpa);
    var playing: ?struct { source_id: c.SourceId, cursor: Sample } = null;
    var out: [2 * search.max_k]c.Candidate = undefined;

    for (1..frames) |fi| {
        const t: Sample = @intCast(fi * @as(usize, @intCast(frame)));
        const end: usize = @intCast(t + frame);
        const vector = dsp.bodyQueryVector(input[end - @min(end, history) .. end]);
        const event_id: c.EventId = @intCast(events.items.len + 1);
        var in_peak: f32 = 0;
        for (input[@intCast(t)..end]) |x| in_peak = @max(in_peak, @abs(x));
        input_ref = @max(input_ref * ref_decay, in_peak);
        const v = vector orelse {
            if (playing) |p| {
                try events.append(gpa, ev(event_id, t, end, p.source_id, p.cursor, 0, .fade_out));
                playing = null;
            }
            continue;
        };
        const q: c.Query = .{
            .event_id = event_id,
            .observation_end = @intCast(end),
            .onset_sample = t,
            .deadline = t,
            .active_groups = .all,
            .kind = .body,
            .vector = v,
        };
        const res = col.searchQuery(&q, 1, .none, &out) catch continue;
        if (res.len == 0) continue;
        const best = out[0];
        // The match describes the 50 ms before best.source_sample: play its
        // last frame over this frame.
        var target: struct { source_id: c.SourceId, cursor: Sample } = .{ .source_id = best.source_id, .cursor = best.source_sample - frame };
        var transition: c.Transition = if (playing == null) .attack else .crossfade;
        if (playing) |p| {
            const stay_end = p.cursor + frame;
            const stay: ?f32 = if (index.rowAt(p.source_id, stay_end)) |row|
                search.scan.reportedDistance(.body, index.vectorOf(row).slice(), v.slice())
            else
                null;
            const same = p.source_id == best.source_id and p.cursor == target.cursor;
            if (same or (stay != null and !(best.retrieval_distance < improvement * stay.?))) {
                target = .{ .source_id = p.source_id, .cursor = p.cursor };
                transition = .@"continue";
            }
        }
        if (target.cursor < 0) continue;
        const src = loaded.manifest.source(target.source_id) orelse continue;
        if (target.cursor + 2 * frame > src.len()) continue;

        // Gain: the input level relative to its recent peak, at half
        // strength in dB, over the source frame's own peak.
        var src_peak: f32 = 1e-4;
        const s0: usize = @intCast(src.pcm_start + target.cursor);
        for (loaded.pcm[s0..][0..@intCast(frame)]) |x| src_peak = @max(src_peak, @abs(@as(f32, @floatFromInt(x)) / 32768.0));
        const gain = std.math.clamp(level_ref * @sqrt(in_peak / @max(input_ref, 0.02)) / src_peak, min_gain, max_gain);

        try events.append(gpa, ev(event_id, t, end, target.source_id, target.cursor, gain, transition));
        playing = .{ .source_id = target.source_id, .cursor = target.cursor + frame };
    }
    return events.toOwnedSlice(gpa);
}

fn ev(id: c.EventId, t: Sample, end: usize, source_id: c.SourceId, cursor: Sample, gain: f32, transition: c.Transition) c.RenderEvent {
    return .{
        .event_id = id,
        .observation_end = @intCast(end),
        .ready_sample = @intCast(end),
        .due_sample = t + delay,
        .actual_sample = t + delay,
        .source_id = source_id,
        .transition = transition,
        .fallback = .none,
        .source_cursor = cursor,
        .gain = gain,
    };
}

test "ideal plan on the fixture: causal, inside the sources, silent where the input is" {
    const fixture = @import("fixture");
    const gpa = std.testing.allocator;
    var fx = try fixture.tiny.generate(gpa);
    defer fx.deinit();
    const loaded = try fx.collection();
    const input = try fx.performance();
    const events = try plan(gpa, &loaded, input);
    defer gpa.free(events);

    try std.testing.expect(events.len > 0);
    var attacks: usize = 0;
    for (events) |e| {
        // Never uses input that has not arrived when the event plays.
        try std.testing.expect(e.observation_end <= e.ready_sample and e.ready_sample <= e.actual_sample);
        try std.testing.expectEqual(e.observation_end - frame + delay, e.actual_sample);
        const s = loaded.manifest.source(e.source_id).?;
        try std.testing.expect(e.source_cursor >= 0 and e.source_cursor + frame <= s.len());
        if (e.transition == .attack) attacks += 1;
    }
    // Nothing plays before the first hit.
    const first_hit = fixture.tiny.perf_hits[0].onset;
    try std.testing.expect(events[0].observation_end > first_hit);
    try std.testing.expect(attacks >= 1);
}
