//! `--mode ideal` in replay. The per-frame decision is
//! `audio.ideal.Matcher`, shared with live mode. Every 10 ms frame of the
//! performance is answered by the source frame whose last 50 ms is
//! closest to the performance's 50 ms ending at that frame's end. Waiting
//! for the whole frame costs 10 ms of latency on top of the engine's
//! 8 ms schedule offset: a frame heard at t plays at t + 10 ms + 384
//! samples. Nothing later than that is read, so the plan is causal. The
//! plan is a render-event script for the scripted engine, so video and
//! reporting work unchanged.

const std = @import("std");
const c = @import("contracts");
const audio = @import("audio");
const search = @import("search");
const ideal = audio.ideal;
const Sample = c.Sample;

pub const frame = ideal.frame;
pub const delay = ideal.delay;
const history = ideal.history;

pub fn plan(gpa: std.mem.Allocator, loaded: *const c.engine.Loaded, input: []const f32) ![]c.RenderEvent {
    var col = try search.Collection.build(gpa, loaded.fragments, loaded.manifest.sources);
    defer col.deinit(gpa);
    var m: ideal.Matcher = .{ .col = &col, .loaded = loaded };

    const frames: usize = input.len / @as(usize, @intCast(frame));
    var events: std.ArrayList(c.RenderEvent) = .empty;
    errdefer events.deinit(gpa);
    var playing: ?ideal.Playing = null;

    for (1..frames) |fi| {
        const t: Sample = @intCast(fi * @as(usize, @intCast(frame)));
        const end: usize = @intCast(t + frame);
        const event_id: c.EventId = @intCast(events.items.len + 1);
        var in_peak: f32 = 0;
        for (input[@intCast(t)..end]) |x| in_peak = @max(in_peak, @abs(x));
        const ch = m.step(event_id, t, input[end - @min(end, history) .. end], in_peak, playing) orelse continue;
        try events.append(gpa, ev(event_id, t, end, ch.source_id, ch.cursor, ch.gain, ch.transition));
        playing = if (ch.transition == .fade_out) null else .{ .source_id = ch.source_id, .cursor = ch.cursor + frame };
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
