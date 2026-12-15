//! What is audible at each output sample, rebuilt from render events.
//!
//! Video follows `actual_sample` (SCHEMA.md): every played event starts a
//! segment at its actual sample with its source and cursor. A segment
//! lasts until the next played event, the end of its source, or, for a
//! `fade_out`, the end of the fade. Dropped events never play. Between
//! segments the output is silent.

const std = @import("std");
const c = @import("contracts");
const Sample = c.Sample;

pub const Segment = struct {
    /// Output sample where the segment becomes audible (actual_sample).
    start: Sample,
    /// Exclusive end: next played event, source end or fade end.
    end: Sample,
    /// End if no later event cut it (source end or fade end). Used for
    /// causal prediction, where later events are not yet known.
    natural_end: Sample,
    /// When the decision reached the renderer (ready_sample).
    ready: Sample,
    source_index: u32,
    source_id: c.SourceId,
    /// Source sample audible at `start`.
    cursor: Sample,
    gain: f32,
    transition: c.Transition,
    event_id: c.EventId,
};

pub const Audible = struct {
    segment: u32,
    source_index: u32,
    source_id: c.SourceId,
    source_sample: Sample,
};

pub const Options = struct {
    /// Length of a fade_out (spec §6: 2 ms).
    fade_samples: Sample = 96,
    /// Length of a crossfade; the incoming side becomes the louder
    /// contributor halfway through.
    crossfade_samples: Sample = 96,
};

pub const Error = error{ UnknownSource, CursorOutOfBounds, OutOfMemory };

pub const Timeline = struct {
    segments: []Segment,
    opts: Options,

    pub fn deinit(tl: *Timeline, gpa: std.mem.Allocator) void {
        gpa.free(tl.segments);
        tl.* = undefined;
    }

    pub fn build(gpa: std.mem.Allocator, manifest: c.Manifest, events: []const c.RenderEvent, opts: Options) Error!Timeline {
        var segs: std.ArrayList(Segment) = .empty;
        errdefer segs.deinit(gpa);
        for (events) |e| {
            if (e.transition == .dropped or e.actual_sample < 0) continue;
            const si = for (manifest.sources, 0..) |s, i| {
                if (s.source_id == e.source_id) break i;
            } else return error.UnknownSource;
            const src = manifest.sources[si];
            if (e.source_cursor < 0 or e.source_cursor >= src.len()) return error.CursorOutOfBounds;
            var natural = e.actual_sample + (src.len() - e.source_cursor);
            if (e.transition == .fade_out) natural = @min(natural, e.actual_sample + opts.fade_samples);
            try segs.append(gpa, .{
                .start = e.actual_sample,
                .end = natural,
                .natural_end = natural,
                .ready = e.ready_sample,
                .source_index = @intCast(si),
                .source_id = e.source_id,
                .cursor = e.source_cursor,
                .gain = e.gain,
                .transition = e.transition,
                .event_id = e.event_id,
            });
        }
        // Output order; events emitted out of order keep emission order on ties.
        std.sort.insertion(Segment, segs.items, {}, struct {
            fn lt(_: void, a: Segment, b: Segment) bool {
                return a.start < b.start;
            }
        }.lt);
        for (segs.items[0..segs.items.len -| 1], segs.items[1..]) |*s, n| s.end = @min(s.end, n.start);
        return .{ .segments = try segs.toOwnedSlice(gpa), .opts = opts };
    }

    /// Index of the last segment starting at or before `t`.
    pub fn lastStarted(tl: Timeline, t: Sample) ?usize {
        var lo: usize = 0;
        var hi: usize = tl.segments.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (tl.segments[mid].start <= t) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) null else lo - 1;
    }

    fn audibleIn(tl: Timeline, i: usize, t: Sample) Audible {
        const s = tl.segments[i];
        return .{ .segment = @intCast(i), .source_index = s.source_index, .source_id = s.source_id, .source_sample = s.cursor + (t - s.start) };
    }

    /// The dominant audible fragment at output sample `t`, or null when
    /// silent. During the first half of a crossfade the outgoing side is
    /// louder and wins.
    pub fn at(tl: Timeline, t: Sample) ?Audible {
        const i = tl.lastStarted(t) orelse return null;
        const s = tl.segments[i];
        if (t >= s.end) return null;
        if (s.transition == .crossfade and i > 0 and t - s.start < @divFloor(tl.opts.crossfade_samples, 2)) {
            const p = tl.segments[i - 1];
            if (p.end == s.start and p.natural_end > t) {
                return .{ .segment = @intCast(i - 1), .source_index = p.source_index, .source_id = p.source_id, .source_sample = p.cursor + (t - p.start) };
            }
        }
        return tl.audibleIn(i, t);
    }

    /// What `at(t)` would return if only events ready by `known` existed.
    /// Used to request frames before they are due without peeking at
    /// decisions that have not been made yet.
    pub fn predict(tl: Timeline, t: Sample, known: Sample) ?Audible {
        var i = tl.lastStarted(t) orelse return null;
        while (true) : (i -= 1) {
            const s = tl.segments[i];
            if (s.ready <= known) {
                // A later known segment would have been found first, so
                // this one runs to its natural end.
                var end = s.natural_end;
                for (tl.segments[i + 1 ..]) |n| {
                    if (n.ready <= known) {
                        end = @min(end, n.start);
                        break;
                    }
                }
                return if (t < end) tl.audibleIn(i, t) else null;
            }
            if (i == 0) return null;
        }
    }

    /// Latest attack segment starting in (from, to], if any.
    pub fn attackIn(tl: Timeline, from: Sample, to: Sample) ?usize {
        var i = tl.lastStarted(to) orelse return null;
        while (tl.segments[i].start > from) : (i -= 1) {
            const s = tl.segments[i];
            if (s.transition == .attack and s.end > s.start) return i;
            if (i == 0) break;
        }
        return null;
    }

    /// Output sample where the most recent silence before `t` began, or
    /// null if `t` is audible. Silence before the first segment starts at 0.
    pub fn silentSince(tl: Timeline, t: Sample) ?Sample {
        const i = tl.lastStarted(t) orelse return 0;
        const s = tl.segments[i];
        return if (t < s.end) null else s.end;
    }
};

test "segments follow actual_sample and skip dropped events" {
    const gpa = std.testing.allocator;
    var fx = try @import("fixture").tiny.generate(gpa);
    defer fx.deinit();
    const loaded = try fx.collection();
    const events = try readEvents(fx.arena.allocator(), fx.get("selections.jsonl").?);
    var tl = try Timeline.build(gpa, loaded.manifest, events, .{});
    defer tl.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 7), tl.segments.len);
    try std.testing.expectEqual(@as(?Audible, null), tl.at(7583));
    const a = tl.at(7584).?;
    try std.testing.expectEqual(@as(Sample, 4800), a.source_sample);
    try std.testing.expectEqual(@as(Sample, 4800 + 100), tl.at(7684).?.source_sample);
    // Crossfade into src0 at 35345: outgoing src1 wins for the first 1 ms.
    try std.testing.expectEqual(@as(c.SourceId, 1), tl.at(35345 + 10).?.source_id);
    try std.testing.expectEqual(@as(c.SourceId, 0), tl.at(35345 + 48).?.source_id);
    // fade_out ends exactly on src0's last sample.
    try std.testing.expectEqual(@as(Sample, 47999), tl.at(36449 + 95).?.source_sample);
    try std.testing.expectEqual(@as(?Audible, null), tl.at(36449 + 96));
    try std.testing.expectEqual(@as(?Sample, 36449 + 96), tl.silentSince(40000));
    // Prediction before event 3 is ready keeps playing event 2's hat.
    try std.testing.expectEqual(@as(c.SourceId, 0), tl.predict(19400, 19000).?.source_id);
    try std.testing.expectEqual(@as(c.SourceId, 1), tl.predict(19400, 19168).?.source_id);
}

/// Parse render_event lines, ignoring other record types.
pub fn readEvents(arena: std.mem.Allocator, jsonl_bytes: []const u8) ![]c.RenderEvent {
    var out: std.ArrayList(c.RenderEvent) = .empty;
    var it = std.mem.tokenizeScalar(u8, jsonl_bytes, '\n');
    while (it.next()) |line| {
        const ty = try c.jsonl.lineType(arena, line);
        if (!std.mem.eql(u8, ty, c.RenderEvent.jsonl_type)) continue;
        try out.append(arena, try c.jsonl.parse(c.RenderEvent, arena, line));
    }
    return out.items;
}
