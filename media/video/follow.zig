//! Live picture-follows-sound (spec §8): the per-refresh rules of
//! player.zig, applied to render events as they arrive instead of to a
//! finished trace.
//!
//! At each refresh, at the output sample T being heard:
//!   1. an attack that started since the previous refresh wins;
//!   2. otherwise the dominant audible fragment at T (the outgoing side
//!      during the first half of a crossfade);
//!   3. during silence the previous frame holds, and after 250 ms the
//!      picture goes black.
//! The frame is the proxy whose presentation interval contains the
//! cursor's original PTS. Only the most recent `capacity` segments are
//! kept, which covers far more than one refresh.

const std = @import("std");
const c = @import("contracts");
const Sample = c.Sample;
const Key = @import("player.zig").Key;

pub const Options = struct {
    fade_samples: Sample = 96,
    crossfade_samples: Sample = 96,
    silence_black: Sample = 12_000,
};

const Segment = struct {
    start: Sample,
    natural_end: Sample,
    source_index: u32,
    cursor: Sample,
    transition: c.Transition,
};

pub const Choice = struct {
    key: Key,
    /// What is audible, when something is.
    source_id: ?c.SourceId = null,
    source_sample: Sample = 0,
};

pub const Follower = struct {
    pub const capacity = 64;

    manifest: c.Manifest,
    opts: Options = .{},
    segs: [capacity]Segment = undefined,
    len: usize = 0,
    prev_t: Sample = std.math.minInt(Sample),
    silent_from: ?Sample = null,
    last: Key = .black,
    /// Events naming a source the manifest does not have. Expected 0.
    unknown_sources: u64 = 0,

    pub fn init(manifest: c.Manifest, opts: Options) Follower {
        return .{ .manifest = manifest, .opts = opts };
    }

    pub fn add(f: *Follower, e: c.RenderEvent) void {
        if (e.transition == .dropped or e.actual_sample < 0) return;
        const si = for (f.manifest.sources, 0..) |s, i| {
            if (s.source_id == e.source_id) break i;
        } else {
            f.unknown_sources += 1;
            return;
        };
        const src = f.manifest.sources[si];
        var natural = e.actual_sample + (src.len() - e.source_cursor);
        if (e.transition == .fade_out) natural = @min(natural, e.actual_sample + f.opts.fade_samples);
        const seg: Segment = .{ .start = e.actual_sample, .natural_end = natural, .source_index = @intCast(si), .cursor = e.source_cursor, .transition = e.transition };
        if (f.len == capacity) {
            std.mem.copyForwards(Segment, f.segs[0 .. capacity - 1], f.segs[1..capacity]);
            f.len -= 1;
        }
        // Keep output order; equal starts keep arrival order.
        var i = f.len;
        while (i > 0 and f.segs[i - 1].start > seg.start) : (i -= 1) f.segs[i] = f.segs[i - 1];
        f.segs[i] = seg;
        f.len += 1;
    }

    fn end(f: *const Follower, i: usize) Sample {
        const s = f.segs[i];
        return if (i + 1 < f.len) @min(s.natural_end, f.segs[i + 1].start) else s.natural_end;
    }

    fn lastStarted(f: *const Follower, t: Sample) ?usize {
        var i = f.len;
        while (i > 0) : (i -= 1) if (f.segs[i - 1].start <= t) return i - 1;
        return null;
    }

    fn audible(f: *const Follower, t: Sample) ?struct { seg: usize, sample: Sample } {
        // 1. A new attack since the previous refresh.
        var i = f.lastStarted(t) orelse return null;
        while (f.segs[i].start > f.prev_t) {
            const s = f.segs[i];
            if (s.transition == .attack and f.end(i) > s.start) return .{ .seg = i, .sample = s.cursor + (t - s.start) };
            if (i == 0) break;
            i -= 1;
        }
        // 2. What is audible at t.
        const at = f.lastStarted(t).?;
        const s = f.segs[at];
        if (t >= f.end(at)) return null;
        if (s.transition == .crossfade and at > 0 and t - s.start < @divFloor(f.opts.crossfade_samples, 2)) {
            const p = f.segs[at - 1];
            if (f.end(at - 1) == s.start and p.natural_end > t) return .{ .seg = at - 1, .sample = p.cursor + (t - p.start) };
        }
        return .{ .seg = at, .sample = s.cursor + (t - s.start) };
    }

    /// The frame to show at output sample `t`. Call with increasing `t`.
    pub fn choose(f: *Follower, t: Sample) Choice {
        defer f.prev_t = t;
        if (f.audible(t)) |a| {
            f.silent_from = null;
            const s = f.segs[a.seg];
            const src = f.manifest.sources[s.source_index];
            const key: Key = if (src.frameAt(a.sample)) |fi| .{ .source_index = s.source_index, .frame_index = @intCast(fi) } else .black;
            f.last = key;
            return .{ .key = key, .source_id = src.source_id, .source_sample = a.sample };
        }
        const from = f.silent_from orelse blk: {
            const i = f.lastStarted(t);
            const since = if (i) |k| f.end(k) else t;
            f.silent_from = since;
            break :blk since;
        };
        if (t - from >= f.opts.silence_black) f.last = .black;
        return .{ .key = f.last };
    }
};

fn event(id: c.EventId, actual: Sample, src: c.SourceId, cursor: Sample, tr: c.Transition) c.RenderEvent {
    return .{ .event_id = id, .observation_end = 0, .ready_sample = actual, .due_sample = actual, .actual_sample = actual, .source_id = src, .transition = tr, .fallback = .none, .source_cursor = cursor, .gain = 1 };
}

test "follower agrees with the timeline on the fixture's selections" {
    const gpa = std.testing.allocator;
    var fx = try @import("fixture").tiny.generate(gpa);
    defer fx.deinit();
    const loaded = try fx.collection();
    const events = try @import("timeline.zig").readEvents(fx.arena.allocator(), fx.get("selections.jsonl").?);
    var tl = try @import("timeline.zig").Timeline.build(gpa, loaded.manifest, events, .{});
    defer tl.deinit(gpa);
    var f: Follower = .init(loaded.manifest, .{});
    var next: usize = 0;
    var t: Sample = 0;
    while (t < 48_000) : (t += 800) {
        // Events reach the video thread once their block has rendered.
        while (next < events.len and events[next].actual_sample <= t) : (next += 1) f.add(events[next]);
        const got = f.choose(t);
        if (tl.attackIn(t - 800, t) == null) {
            if (tl.at(t)) |a| {
                try std.testing.expectEqual(@as(?c.SourceId, a.source_id), got.source_id);
                try std.testing.expectEqual(a.source_sample, got.source_sample);
            } else try std.testing.expectEqual(@as(?c.SourceId, null), got.source_id);
        }
    }
}

test "silence holds, then goes black after 250 ms" {
    const src: c.Source = .{ .source_id = 7, .hash = "", .path = "", .pcm_start = 0, .pcm_end = 48_000, .time_base = .{ .num = 1, .den = 48_000 }, .audio_pts_origin = 0, .video_pts_origin = 0 };
    const manifest: c.Manifest = .{ .sources = &.{src} };
    var f: Follower = .init(manifest, .{});
    f.add(event(1, 1000, 7, 0, .attack));
    f.add(event(2, 2000, 7, 1000, .fade_out));
    try std.testing.expectEqual(@as(?c.SourceId, 7), f.choose(1500).source_id);
    try std.testing.expectEqual(@as(?c.SourceId, null), f.choose(3000).source_id);
    try std.testing.expectEqual(@as(?c.SourceId, null), f.choose(2096 + 12_000).source_id);
    try std.testing.expect(f.choose(2096 + 12_000).key.isBlack());
}
