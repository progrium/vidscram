//! Trace-driven video player (spec §8) with a simulated frame decoder.
//!
//! The audio clock is master. For each display refresh at output sample T
//! the player asks the timeline what is audible, advances that selection's
//! source cursor to T and picks the proxy frame whose presentation
//! interval contains it. A new attack that started since the previous
//! refresh wins for one refresh even if something else is audible at T.
//! After 250 ms of silence the picture fades to black; shorter gaps hold.
//!
//! Frames come from a decoder that runs beside the display. It decodes in
//! priority order: the frame the display needs now, the frame predicted
//! for the next refresh from decisions already made, and the first frame
//! of every scheduled attack as soon as its decision is ready. A newer
//! request replaces an older one of the same kind; superseded requests are
//! dropped, never queued for catch-up. When the needed frame is not
//! decoded the display holds its last frame and counts a miss. Decoded
//! frames sit in a bounded LRU cache; the frame on screen is pinned.
//!
//! Everything runs on simulated output-sample time with a fixed decode
//! cost, so a run is deterministic and its counts are reproducible.
//! Physical display lag (scan-out, panel, projector) is not modeled.

const std = @import("std");
const c = @import("contracts");
const Sample = c.Sample;
const Timeline = @import("timeline.zig").Timeline;

/// A proxy frame, or black.
pub const Key = packed struct(u64) {
    frame_index: u32,
    source_index: u32,

    pub const black: Key = @bitCast(@as(u64, std.math.maxInt(u64)));

    pub fn isBlack(k: Key) bool {
        return k == black;
    }
};

/// The decoder cannot run during [start, start + len) (spec §9.5: stall
/// video decoding for two seconds).
pub const Stall = struct {
    start: Sample,
    len: Sample,
};

pub const Options = struct {
    refresh_hz: u32 = 60,
    /// Output sample of refresh 0.
    phase: Sample = 0,
    /// Simulated decode time of one proxy frame, in samples.
    decode_cost: Sample = 144,
    /// Decoded frames kept, including the one on screen. At least 2.
    cache_frames: u32 = 16,
    /// Decode the next refresh's frame and scheduled attacks early.
    speculate: bool = true,
    stalls: []const Stall = &.{},
    /// Silence longer than this fades to black (spec §8: 250 ms).
    silence_black: Sample = 12_000,
};

pub const Refresh = struct {
    output_sample: Sample,
    /// Frame the display should show (black when silent or before video).
    target: Key,
    /// Frame actually shown. Differs from target only on a miss (held).
    shown: Key,
    /// Timeline segment the target came from, or -1.
    segment: i32,
};

pub const Stats = struct {
    refreshes: u64 = 0,
    /// Refreshes that showed their target frame (black included).
    on_target: u64 = 0,
    /// Refreshes that showed black.
    black: u64 = 0,
    /// Refreshes that held an older frame because the target was not
    /// decoded yet.
    held: u64 = 0,
    /// Frames decoded.
    decodes: u64 = 0,
    /// Decoded frames evicted or left over without ever being shown.
    obsolete_decoded: u64 = 0,
    /// Requests replaced by a newer one before the decoder started them.
    obsolete_requests: u64 = 0,
    cache_hits: u64 = 0,
};

/// Called when a frame finishes decoding, with the frame's pixel buffer.
pub const DecodeFn = *const fn (ctx: *anyopaque, key: Key, rgb: []u8) anyerror!void;

const Priority = enum(u2) { now = 0, next = 1, speculative = 2 };

const Request = struct {
    key: Key,
    priority: Priority,
    issued: Sample,
};

const Slot = struct {
    key: Key = .black,
    last_used: u64 = 0,
    shown: bool = false,
    rgb: []u8 = &.{},
};

pub const Player = struct {
    gpa: std.mem.Allocator,
    tl: *const Timeline,
    manifest: c.Manifest,
    opts: Options,
    decode_ctx: ?*anyopaque,
    decode_fn: ?DecodeFn,

    slots: []Slot,
    screen: ?usize = null,
    use_clock: u64 = 0,
    queue: std.ArrayList(Request) = .empty,
    job: ?struct { key: Key, done_at: Sample } = null,
    /// Last time the decoder model was advanced to.
    decoder_time: Sample = 0,
    /// Next segment whose ready time has not been seen (speculation).
    next_ready: usize = 0,
    /// Segments sorted by ready time, for speculation.
    by_ready: []u32,

    refresh_index: u64 = 0,
    prev_t: Sample = std.math.minInt(Sample),
    last_target: Key = .black,
    last_segment: i32 = -1,
    stats: Stats = .{},

    /// `frame_bytes` > 0 allocates pixel buffers and calls `decode_fn`
    /// for every decode; 0 runs the schedule only.
    pub fn init(
        gpa: std.mem.Allocator,
        tl: *const Timeline,
        manifest: c.Manifest,
        opts: Options,
        frame_bytes: usize,
        decode_ctx: ?*anyopaque,
        decode_fn: ?DecodeFn,
    ) !Player {
        const n = @max(2, opts.cache_frames);
        const slots = try gpa.alloc(Slot, n);
        errdefer gpa.free(slots);
        @memset(slots, .{});
        var allocated: usize = 0;
        errdefer for (slots[0..allocated]) |s| gpa.free(s.rgb);
        if (frame_bytes > 0) for (slots) |*s| {
            s.rgb = try gpa.alloc(u8, frame_bytes);
            allocated += 1;
        };
        const by_ready = try gpa.alloc(u32, tl.segments.len);
        for (by_ready, 0..) |*b, i| b.* = @intCast(i);
        std.sort.pdq(u32, by_ready, tl, struct {
            fn lt(t: *const Timeline, a: u32, b: u32) bool {
                const ra = t.segments[a].ready;
                const rb = t.segments[b].ready;
                return ra < rb or (ra == rb and a < b);
            }
        }.lt);
        var q: std.ArrayList(Request) = .empty;
        try q.ensureTotalCapacity(gpa, 8);
        return .{
            .gpa = gpa,
            .tl = tl,
            .manifest = manifest,
            .opts = opts,
            .decode_ctx = decode_ctx,
            .decode_fn = decode_fn,
            .slots = slots,
            .by_ready = by_ready,
            .queue = q,
        };
    }

    pub fn deinit(p: *Player) void {
        for (p.slots) |s| if (s.rgb.len > 0) p.gpa.free(s.rgb);
        p.gpa.free(p.slots);
        p.gpa.free(p.by_ready);
        p.queue.deinit(p.gpa);
        p.* = undefined;
    }

    pub fn refreshTime(p: *const Player, r: u64) Sample {
        const n: i128 = @as(i128, r) * c.sample_rate;
        return p.opts.phase + @as(Sample, @intCast(@divFloor(n, p.opts.refresh_hz)));
    }

    /// Frame on screen, or null for black. Valid until the next `step`.
    pub fn screenPixels(p: *const Player) ?[]const u8 {
        const s = p.screen orelse return null;
        if (p.slots[s].key.isBlack()) return null;
        return p.slots[s].rgb;
    }

    fn keyFor(p: *const Player, source_index: u32, source_sample: Sample) Key {
        const s = p.manifest.sources[source_index];
        const fi = s.frameAt(source_sample) orelse return .black;
        return .{ .source_index = source_index, .frame_index = @intCast(fi) };
    }

    /// The frame the display should show at refresh time t.
    fn target(p: *Player, t: Sample) struct { key: Key, segment: i32 } {
        const tl = p.tl;
        if (tl.attackIn(p.prev_t, t)) |i| {
            const s = tl.segments[i];
            const at = @min(t, s.end - 1);
            return .{ .key = p.keyFor(s.source_index, s.cursor + (at - s.start)), .segment = @intCast(i) };
        }
        if (tl.at(t)) |a| return .{ .key = p.keyFor(a.source_index, a.source_sample), .segment = @intCast(a.segment) };
        const since = tl.silentSince(t).?;
        if (t - since >= p.opts.silence_black) return .{ .key = .black, .segment = -1 };
        return .{ .key = p.last_target, .segment = p.last_segment };
    }

    fn findSlot(p: *const Player, key: Key) ?usize {
        for (p.slots, 0..) |s, i| if (s.key == key and !key.isBlack()) return i;
        return null;
    }

    fn pending(p: *const Player, key: Key) bool {
        if (p.job) |j| if (j.key == key) return true;
        for (p.queue.items) |r| if (r.key == key) return true;
        return false;
    }

    fn request(p: *Player, key: Key, priority: Priority, at: Sample) void {
        if (key.isBlack() or p.findSlot(key) != null or p.pending(key)) return;
        // One outstanding request per priority except speculation; a newer
        // request makes the older one obsolete.
        var i: usize = 0;
        while (i < p.queue.items.len) {
            const r = p.queue.items[i];
            if (r.priority == priority and priority != .speculative) {
                _ = p.queue.orderedRemove(i);
                p.stats.obsolete_requests += 1;
            } else i += 1;
        }
        // Bounded speculation: drop the oldest speculative request.
        if (p.queue.items.len >= 8) {
            for (p.queue.items, 0..) |r, j| if (r.priority == .speculative) {
                _ = p.queue.orderedRemove(j);
                p.stats.obsolete_requests += 1;
                break;
            };
            if (p.queue.items.len >= 8) return;
        }
        p.queue.appendAssumeCapacity(.{ .key = key, .priority = priority, .issued = at });
        p.startJob(at);
    }

    /// Decoder finish time for work starting at `start`, skipping stalls.
    fn workEnd(p: *const Player, start: Sample, cost: Sample) Sample {
        var t = start;
        var remaining = cost;
        for (p.opts.stalls) |s| {
            const s_end = s.start + s.len;
            if (s_end <= t) continue;
            if (s.start >= t + remaining) break;
            if (s.start > t) remaining -= s.start - t;
            t = s_end;
        }
        return t + remaining;
    }

    fn startJob(p: *Player, now: Sample) void {
        if (p.job != null or p.queue.items.len == 0) return;
        var best: usize = 0;
        for (p.queue.items, 0..) |r, i| {
            const b = p.queue.items[best];
            if (@backingInt(r.priority) < @backingInt(b.priority) or (r.priority == b.priority and r.issued > b.issued and r.priority != .speculative)) best = i;
        }
        const r = p.queue.orderedRemove(best);
        p.job = .{ .key = r.key, .done_at = p.workEnd(@max(now, r.issued), p.opts.decode_cost) };
    }

    fn evictSlot(p: *Player) usize {
        var best: ?usize = null;
        for (p.slots, 0..) |s, i| {
            if (p.screen == i) continue;
            if (s.key.isBlack()) return i;
            if (best == null or s.last_used < p.slots[best.?].last_used) best = i;
        }
        const i = best.?;
        if (!p.slots[i].shown) p.stats.obsolete_decoded += 1;
        return i;
    }

    fn advanceDecoder(p: *Player, to: Sample) !void {
        while (p.job) |j| {
            if (j.done_at > to) break;
            const i = p.evictSlot();
            p.slots[i] = .{ .key = j.key, .last_used = p.use_clock, .shown = false, .rgb = p.slots[i].rgb };
            p.use_clock += 1;
            p.stats.decodes += 1;
            if (p.decode_fn) |f| try f(p.decode_ctx.?, j.key, p.slots[i].rgb);
            p.job = null;
            p.decoder_time = j.done_at;
            p.startJob(j.done_at);
        }
        p.decoder_time = @max(p.decoder_time, to);
    }

    fn firstFrame(p: *const Player, seg: u32) Key {
        const s = p.tl.segments[seg];
        return p.keyFor(s.source_index, s.cursor);
    }

    /// Run one refresh. Returns what it showed.
    pub fn step(p: *Player) !Refresh {
        const t = p.refreshTime(p.refresh_index);
        // Decisions that became ready since the last refresh: start their
        // first frame early.
        while (p.next_ready < p.by_ready.len) {
            const seg = p.by_ready[p.next_ready];
            const s = p.tl.segments[seg];
            if (s.ready > t) break;
            p.next_ready += 1;
            if (!p.opts.speculate or s.end <= t) continue;
            const at = @max(s.ready, p.decoder_time);
            try p.advanceDecoder(at);
            if (s.transition == .attack or s.transition == .crossfade) p.request(p.firstFrame(seg), .speculative, at);
        }
        try p.advanceDecoder(t);

        const tg = p.target(t);
        p.last_target = tg.key;
        p.last_segment = tg.segment;
        var shown: Key = undefined;
        if (tg.key.isBlack()) {
            p.screen = null;
            shown = .black;
            p.stats.black += 1;
        } else if (p.findSlot(tg.key)) |i| {
            if (p.screen != i) p.stats.cache_hits += @intFromBool(p.slots[i].shown);
            p.screen = i;
            p.slots[i].shown = true;
            p.slots[i].last_used = p.use_clock;
            p.use_clock += 1;
            shown = tg.key;
        } else {
            shown = if (p.screen) |i| p.slots[i].key else .black;
            p.stats.held += 1;
            p.request(tg.key, .now, t);
        }
        if (shown == tg.key) p.stats.on_target += 1;

        // Predict the next refresh from decisions made so far.
        if (p.opts.speculate) {
            const tn = p.refreshTime(p.refresh_index + 1);
            if (p.tl.predict(tn, t)) |a| p.request(p.keyFor(a.source_index, a.source_sample), .next, t);
        }

        p.prev_t = t;
        p.refresh_index += 1;
        p.stats.refreshes += 1;
        return .{ .output_sample = t, .target = tg.key, .shown = shown, .segment = tg.segment };
    }

    /// Count decoded frames that were never shown.
    pub fn finish(p: *Player) Stats {
        for (p.slots) |s| {
            if (!s.key.isBlack() and !s.shown) p.stats.obsolete_decoded += 1;
        }
        return p.stats;
    }
};

pub const CutLatency = struct {
    /// Attack and crossfade segments that some refresh targeted.
    targeted: u64 = 0,
    /// Cuts superseded within one refresh, so no refresh targeted them.
    superseded: u64 = 0,
    /// Targeted cuts whose frame never reached the screen.
    never_shown: u64 = 0,
    /// Cuts made while the decoder was stalled (or one refresh before),
    /// left out of `samples` and the counts above.
    during_stall: u64 = 0,
    /// Output samples from each cut's actual_sample to the first refresh
    /// that showed a frame of it, sorted.
    samples: []Sample,
};

/// Latency from each cut (attack or crossfade) to its first shown frame.
/// Cuts that start within a stall, or within `stall_margin` before one,
/// are only counted in `during_stall`.
pub fn cutLatency(gpa: std.mem.Allocator, tl: *const Timeline, refreshes: []const Refresh, stalls: []const Stall, stall_margin: Sample) !CutLatency {
    const n = tl.segments.len;
    const first_target = try gpa.alloc(i64, n);
    defer gpa.free(first_target);
    const first_shown = try gpa.alloc(Sample, n);
    defer gpa.free(first_shown);
    @memset(first_target, -1);
    @memset(first_shown, -1);
    for (refreshes) |r| {
        if (r.segment < 0) continue;
        const s: usize = @intCast(r.segment);
        if (first_target[s] < 0) first_target[s] = r.output_sample;
        if (first_shown[s] < 0 and r.shown == r.target) first_shown[s] = r.output_sample;
    }
    var out: CutLatency = .{ .samples = &.{} };
    var lat: std.ArrayList(Sample) = .empty;
    errdefer lat.deinit(gpa);
    const last_t = if (refreshes.len > 0) refreshes[refreshes.len - 1].output_sample else 0;
    for (tl.segments, 0..) |s, i| {
        if (s.transition != .attack and s.transition != .crossfade) continue;
        if (s.start > last_t) continue;
        const in_stall = for (stalls) |st| {
            if (s.start >= st.start - stall_margin and s.start < st.start + st.len) break true;
        } else false;
        if (in_stall) {
            out.during_stall += 1;
            continue;
        }
        if (first_target[i] < 0) {
            out.superseded += 1;
            continue;
        }
        out.targeted += 1;
        if (first_shown[i] < 0) {
            out.never_shown += 1;
            continue;
        }
        try lat.append(gpa, first_shown[i] - s.start);
    }
    std.sort.pdq(Sample, lat.items, {}, std.sort.asc(Sample));
    out.samples = try lat.toOwnedSlice(gpa);
    return out;
}

pub fn percentile(sorted: []const Sample, p: u32) Sample {
    if (sorted.len == 0) return 0;
    const idx = (sorted.len * p + 99) / 100;
    return sorted[@min(sorted.len - 1, idx -| 1)];
}

test "tiny selections: picture follows every played event" {
    const gpa = std.testing.allocator;
    var fx = try @import("fixture").tiny.generate(gpa);
    defer fx.deinit();
    const loaded = try fx.collection();
    const events = try @import("timeline.zig").readEvents(fx.arena.allocator(), fx.get("selections.jsonl").?);
    var tl = try Timeline.build(gpa, loaded.manifest, events, .{});
    defer tl.deinit(gpa);
    var p = try Player.init(gpa, &tl, loaded.manifest, .{}, 0, null, null);
    defer p.deinit();
    var shown_src1 = false;
    var refreshes: [60]Refresh = undefined;
    for (&refreshes) |*r| {
        r.* = try p.step();
        if (!r.shown.isBlack() and r.shown.source_index == 1) shown_src1 = true;
    }
    try std.testing.expect(shown_src1);
    const st = p.finish();
    try std.testing.expectEqual(@as(u64, 60), st.refreshes);
    // Nothing has played before event 1 at 7584: black.
    try std.testing.expect(refreshes[0].shown.isBlack());
    const lat = try cutLatency(gpa, &tl, &refreshes, &.{}, 0);
    defer gpa.free(lat.samples);
    try std.testing.expectEqual(@as(u64, 0), lat.never_shown);
    // Every cut shows within one refresh plus one decode.
    for (lat.samples) |s| try std.testing.expect(s <= 800 + 144);
}

test "a decoder stall holds the picture and resumes at the current cursor" {
    const gpa = std.testing.allocator;
    var fx = try @import("fixture").tiny.generate(gpa);
    defer fx.deinit();
    const loaded = try fx.collection();
    const src0 = loaded.manifest.sources[0];
    // One long selection: src0 from 0 for its whole length.
    const ev = [_]c.RenderEvent{.{ .event_id = 1, .observation_end = 0, .ready_sample = 0, .due_sample = 0, .actual_sample = 0, .source_id = 0, .transition = .attack, .fallback = .none, .source_cursor = 0, .gain = 1 }};
    var tl = try Timeline.build(gpa, loaded.manifest, &ev, .{});
    defer tl.deinit(gpa);
    var p = try Player.init(gpa, &tl, loaded.manifest, .{ .stalls = &.{.{ .start = 8000, .len = 16000 }} }, 0, null, null);
    defer p.deinit();
    var held_in_stall: u64 = 0;
    var first_after: ?Refresh = null;
    for (0..60) |_| {
        const r = try p.step();
        if (r.output_sample >= 8000 + 800 and r.output_sample < 24000 and r.shown != r.target) held_in_stall += 1;
        if (r.output_sample >= 24000 and first_after == null and r.shown == r.target) first_after = r;
    }
    try std.testing.expect(held_in_stall > 0);
    const fa = first_after.?;
    try std.testing.expectEqual(p.keyFor(0, fa.output_sample), fa.shown);
    _ = src0;
}
