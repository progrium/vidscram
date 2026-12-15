//! `--mode ideal`: every 10 ms frame of input is answered by the source
//! frame whose last 50 ms is closest to the input's 50 ms ending at the
//! frame's end. A frame heard at t plays at t + 10 ms + 384 samples.
//!
//! `Matcher` is the per-frame decision, shared by the replay planner
//! (cmd/hackz/ideal.zig) and live mode. `Live` is live mode's version: the
//! callback (`process`) cuts input into frames and renders, a worker
//! (`solve`) answers each frame through the same `Matcher`. No allocation,
//! locks or I/O in `process`.

const std = @import("std");
const contracts = @import("contracts");
const dsp = @import("dsp");
const search = @import("search");
const Sample = contracts.Sample;
const block = contracts.block_frames;
const Recorder = contracts.causality.Recorder;

/// Frame length: 10 ms.
pub const frame: Sample = 480;
/// A jump must beat the continuation by this factor.
pub const improvement: f32 = 0.9;
/// Output delay of a frame after its start.
pub const delay: Sample = frame + contracts.schedule_offset;
/// Output level for the performance at its recent peak, and gain bounds.
pub const level_ref: f32 = 0.25;
pub const min_gain: f32 = 1.0 / 256.0;
pub const max_gain: f32 = 8.0;
pub const history: usize = dsp.body.history_max;

pub const Playing = struct {
    source_id: contracts.SourceId,
    /// Source sample that plays at the start of the next frame's output.
    cursor: Sample,
};

pub const Choice = struct {
    source_id: contracts.SourceId,
    /// Source sample that plays at the frame's output start.
    cursor: Sample,
    gain: f32,
    transition: contracts.Transition,
};

pub const Matcher = struct {
    col: *const search.Collection,
    loaded: *const contracts.engine.Loaded,
    /// The input's recent peak, decaying with a 3 s time constant.
    input_ref: f32 = 0,

    const ref_decay: f32 = 0.99667221; // exp(-480 / 144000)

    /// Decide frame [t, t + frame). `hist` is the input up to t + frame
    /// (at most `history` samples), `in_peak` the frame's input peak.
    /// Null: no event, and what is playing stays as it is.
    pub fn step(m: *Matcher, event_id: contracts.EventId, t: Sample, hist: []const f32, in_peak: f32, playing: ?Playing) ?Choice {
        const end = t + frame;
        const vector = dsp.bodyQueryVector(hist);
        m.input_ref = @max(m.input_ref * ref_decay, in_peak);
        const v = vector orelse {
            const p = playing orelse return null;
            return .{ .source_id = p.source_id, .cursor = p.cursor, .gain = 0, .transition = .fade_out };
        };
        const q: contracts.Query = .{
            .event_id = event_id,
            .observation_end = end,
            .onset_sample = t,
            .deadline = t,
            .active_groups = .all,
            .kind = .body,
            .vector = v,
        };
        var out: [2 * search.max_k]contracts.Candidate = undefined;
        const res = m.col.searchQuery(&q, 1, .none, &out) catch return null;
        if (res.len == 0) return null;
        const best = out[0];
        // The match describes the 50 ms before best.source_sample: play its
        // last frame over this frame.
        var target: Playing = .{ .source_id = best.source_id, .cursor = best.source_sample - frame };
        var transition: contracts.Transition = if (playing == null) .attack else .crossfade;
        if (playing) |p| {
            const index = m.col.get(.body);
            const stay: ?f32 = if (index.rowAt(p.source_id, p.cursor + frame)) |row|
                search.scan.reportedDistance(.body, index.vectorOf(row).slice(), v.slice())
            else
                null;
            const same = p.source_id == best.source_id and p.cursor == target.cursor;
            if (same or (stay != null and !(best.retrieval_distance < improvement * stay.?))) {
                target = p;
                transition = .@"continue";
            }
        }
        if (target.cursor < 0) return null;
        const src = m.loaded.manifest.source(target.source_id) orelse return null;
        if (target.cursor + 2 * frame > src.len()) return null;

        // Gain: the input level relative to its recent peak, at half
        // strength in dB, over the source frame's own peak.
        var src_peak: f32 = 1e-4;
        const s0: usize = @intCast(src.pcm_start + target.cursor);
        for (m.loaded.pcm[s0..][0..@intCast(frame)]) |x| src_peak = @max(src_peak, @abs(@as(f32, @floatFromInt(x)) / 32768.0));
        const gain = std.math.clamp(level_ref * @sqrt(in_peak / @max(m.input_ref, 0.02)) / src_peak, min_gain, max_gain);
        return .{ .source_id = target.source_id, .cursor = target.cursor, .gain = gain, .transition = transition };
    }
};

// -- live ------------------------------------------------------------------

pub const Job = struct {
    event_id: contracts.EventId,
    t: Sample,
    issued_at: Sample,
    in_peak: f32,
    len: u32,
    samples: [history]f32,
};

pub const Decision = struct {
    event_id: contracts.EventId,
    t: Sample,
    choice: ?Choice,
};

const Voice = struct {
    active: bool = false,
    pcm_start: usize = 0,
    len: Sample = 0,
    source_id: contracts.SourceId = 0,
    /// Source sample of the next output sample.
    cursor: Sample = 0,
    gain: f32 = 0,
    target_gain: f32 = 0,
    /// Fade: samples left and length; 0 length while steady.
    fade_left: Sample = 0,
    fade_len: Sample = 0,
    fading_out: bool = false,

    fn sample(v: *Voice, pcm: []const i16) f32 {
        if (!v.active) return 0;
        if (v.cursor >= v.len) {
            v.active = false;
            return 0;
        }
        v.gain += (v.target_gain - v.gain) * (1.0 / 240.0);
        var g = v.gain;
        if (v.fade_len > 0) {
            const k = @as(f32, @floatFromInt(v.fade_left)) / @as(f32, @floatFromInt(v.fade_len));
            g *= if (v.fading_out) k else 1 - k;
            v.fade_left -= 1;
            if (v.fade_left == 0) {
                v.fade_len = 0;
                if (v.fading_out) v.active = false;
            }
        }
        // Read past the source's end fades over the last 2 ms.
        const left = v.len - v.cursor;
        if (left < 96) g *= @as(f32, @floatFromInt(left)) / 96.0;
        const x = @as(f32, @floatFromInt(pcm[v.pcm_start + @as(usize, @intCast(v.cursor))])) / 32768.0;
        v.cursor += 1;
        return x * g;
    }
};

pub const Live = struct {
    pub const JobRing = contracts.Ring(Job, 4);
    pub const DecisionRing = contracts.Ring(Decision, 8);
    const hist_len = 4096;
    const max_scheduled = 8;

    matcher: Matcher,
    output_gain: f32 = 1.0,
    jobs: JobRing = .{},
    decisions: DecisionRing = .{},
    // Callback state.
    hist: [hist_len]f32 = @splat(0),
    delivered: Sample = 0,
    /// End of the next frame to hand to the worker (the planner starts at
    /// the second frame).
    next_end: Sample = 2 * frame,
    next_event: contracts.EventId = 1,
    scheduled: [max_scheduled]struct { live: bool = false, ready: Sample = 0, d: Decision = undefined } = @splat(.{}),
    cur: Voice = .{},
    prev: Voice = .{},
    // Worker state.
    playing: ?Playing = null,
    // Counters (callback-owned).
    frames: u64 = 0,
    late: u64 = 0,
    jobs_dropped: u64 = 0,
    events: u64 = 0,

    fn histAt(l: *const Live, s: Sample) f32 {
        return l.hist[@intCast(@mod(s, hist_len))];
    }

    /// The callback's block. `rec` receives a render event per decision.
    pub fn process(l: *Live, block_start: Sample, input: *const [block]f32, output: *[block]f32, rec: *Recorder) void {
        // 1. decisions from the worker
        while (l.decisions.pop()) |d| {
            const due = d.t + delay;
            if (due < block_start) {
                l.late += 1;
                if (d.choice) |ch| rec.emit(.{ .render = event(d, block_start, -1, ch, .dropped) });
                continue;
            }
            const slot = for (&l.scheduled) |*s| {
                if (!s.live) break s;
            } else null;
            if (slot) |s| {
                s.* = .{ .live = true, .ready = block_start, .d = d };
            } else l.jobs_dropped += 1;
        }
        // 2. render, applying decisions on their due sample
        const pcm = l.matcher.loaded.pcm;
        for (output, 0..) |*o, i| {
            const s = block_start + @as(Sample, @intCast(i));
            for (&l.scheduled) |*sc| if (sc.live and sc.d.t + delay == s) {
                sc.live = false;
                if (sc.d.choice) |ch| l.apply(sc.d, sc.ready, s, ch, rec);
            };
            const x = l.cur.sample(pcm) + l.prev.sample(pcm);
            o.* = @max(-1.0, @min(1.0, x * l.output_gain));
        }
        // 3. listen
        for (input, 0..) |x, i| l.hist[@intCast(@mod(block_start + @as(Sample, @intCast(i)), hist_len))] = x;
        l.delivered = block_start + block;
        while (l.next_end <= l.delivered) : (l.next_end += frame) {
            const t = l.next_end - frame;
            var job: Job = .{ .event_id = l.next_event, .t = t, .issued_at = l.delivered, .in_peak = 0, .len = 0, .samples = undefined };
            l.next_event += 1;
            l.frames += 1;
            for (0..@intCast(frame)) |k| job.in_peak = @max(job.in_peak, @abs(l.histAt(t + @as(Sample, @intCast(k)))));
            const n: usize = @intCast(@min(@as(Sample, history), l.next_end));
            job.len = @intCast(n);
            for (0..n) |k| job.samples[history - n + k] = l.histAt(l.next_end - @as(Sample, @intCast(n)) + @as(Sample, @intCast(k)));
            if (!l.jobs.push(job)) l.jobs_dropped += 1;
        }
    }

    fn event(d: Decision, ready: Sample, actual: Sample, ch: Choice, tr: contracts.Transition) contracts.RenderEvent {
        return .{
            .event_id = d.event_id,
            .observation_end = d.t + frame,
            .ready_sample = ready,
            .due_sample = d.t + delay,
            .actual_sample = actual,
            .source_id = ch.source_id,
            .transition = tr,
            .fallback = if (tr == .dropped) .body_deadline else .none,
            .source_cursor = ch.cursor,
            .gain = ch.gain,
        };
    }

    fn apply(l: *Live, d: Decision, ready: Sample, s: Sample, ch: Choice, rec: *Recorder) void {
        const src = l.matcher.loaded.manifest.source(ch.source_id) orelse return;
        switch (ch.transition) {
            .@"continue" => {
                // Keep reading where the voice is; follow the new level.
                if (!l.cur.active) return;
                l.cur.target_gain = ch.gain;
                rec.emit(.{ .render = event(d, ready, s, .{ .source_id = l.cur.source_id, .cursor = l.cur.cursor, .gain = ch.gain, .transition = .@"continue" }, .@"continue") });
                l.events += 1;
                return;
            },
            .fade_out => {
                if (!l.cur.active) return;
                l.cur.fading_out = true;
                l.cur.fade_len = 96;
                l.cur.fade_left = 96;
                rec.emit(.{ .render = event(d, ready, s, .{ .source_id = l.cur.source_id, .cursor = l.cur.cursor, .gain = 0, .transition = .fade_out }, .fade_out) });
                l.events += 1;
                return;
            },
            else => {},
        }
        // attack or crossfade: the current voice fades, a new one starts.
        const fresh = !l.cur.active;
        if (l.cur.active) {
            l.prev = l.cur;
            l.prev.fading_out = true;
            l.prev.fade_len = 96;
            l.prev.fade_left = 96;
        }
        l.cur = .{
            .active = true,
            .pcm_start = @intCast(src.pcm_start),
            .len = src.len(),
            .source_id = ch.source_id,
            .cursor = ch.cursor,
            .gain = ch.gain,
            .target_gain = ch.gain,
            .fade_len = if (fresh) 12 else 96,
            .fade_left = if (fresh) 12 else 96,
        };
        const tr: contracts.Transition = if (fresh) .attack else .crossfade;
        rec.emit(.{ .render = event(d, ready, s, ch, tr) });
        l.events += 1;
    }

    /// Worker side: answer one frame. Returns false when there was none.
    pub fn solve(l: *Live) bool {
        const job = l.jobs.pop() orelse return false;
        const choice = l.matcher.step(job.event_id, job.t, job.samples[history - job.len ..], job.in_peak, l.playing);
        if (choice) |ch| {
            l.playing = if (ch.transition == .fade_out) null else .{ .source_id = ch.source_id, .cursor = ch.cursor + frame };
        }
        _ = l.decisions.push(.{ .event_id = job.event_id, .t = job.t, .choice = choice });
        return true;
    }
};

test "live ideal follows the planner's decisions on the fixture performance" {
    const fixture = @import("fixture");
    const gpa = std.testing.allocator;
    var fx = try fixture.tiny.generate(gpa);
    defer fx.deinit();
    const loaded = try fx.collection();
    const input = try fx.performance();
    var col = try search.Collection.build(gpa, loaded.fragments, loaded.manifest.sources);
    defer col.deinit(gpa);
    const l = try gpa.create(Live);
    defer gpa.destroy(l);
    l.* = .{ .matcher = .{ .col = &col, .loaded = &loaded } };
    var rec = try Recorder.init(gpa, 1 << 14);
    defer rec.deinit(gpa);
    var out: [block]f32 = undefined;
    var i: usize = 0;
    while (i + block <= input.len) : (i += block) {
        rec.delivered_end = @intCast(i + block);
        l.process(@intCast(i), input[i..][0..block], &out, &rec);
        while (l.solve()) {}
    }
    try std.testing.expectEqual(@as(u64, 0), l.late + l.jobs_dropped);
    try std.testing.expect(l.frames > 10);
    for (rec.items()) |r| {
        const e = r.payload.render;
        try std.testing.expect(e.ready_sample <= e.due_sample);
        try std.testing.expectEqual(e.due_sample, e.actual_sample);
        try std.testing.expect(e.observation_end <= r.emitted_at);
    }
}
