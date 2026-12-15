//! D1 spike: can the picture follow arbitrary cuts? (plan §3)
//!
//!   zig build d1 -Doptimize=ReleaseFast [-- --minutes 10 --out zig-out/d1]
//!
//! 1. Generate numbered footage: two sources (60% / 40% of the length) at
//!    640×360 with a 32-cell identity barcode, big frame numbers, and a
//!    flash frame for every audio click. Source A is H.264 in Matroska at
//!    30 fps with its video 100 ms after its audio; source B is H.264 in
//!    QuickTime at 25 fps with its audio 40 ms after its video.
//! 2. Import with the real importer at 640×360 and 320×180.
//! 3. Verify every proxy: barcode = (source, table index), PTS on the
//!    frame grid, and every click in the imported PCM lands on a flash frame.
//! 4. Measure JPEG decode wall time per frame at both sizes.
//! 5. Drive the player from a seeded trace with rapid cuts, bursts of
//!    several cuts per refresh, crossfades, fades to silence, dropped
//!    events and a two-second decoder stall; compare decode-on-demand with
//!    a bounded cache plus speculative decoding.
//! 6. Render a one-minute audiovisual preview around the stall (M4).
//!
//! Writes report.md, results.json and evidence into --out.

const std = @import("std");
const c = @import("contracts");
const video = @import("video");
const media_import = @import("media_import");
const Sample = c.Sample;
const barcode = video.barcode;
const player = video.player;

const W = 640;
const H = 360;
const sr = 48_000;

const SourceSpec = struct {
    name: []const u8,
    container: []const u8,
    fps: u32,
    /// Offsets of each stream's first sample/frame on the media timeline, ms.
    video_offset_ms: u32,
    audio_offset_ms: u32,
    seconds: u32,
};

const Click = struct {
    /// Media-timeline time in ms.
    t_ms: u32,
};

fn clicksFor(spec: SourceSpec, rng: *c.SplitMix64, a: std.mem.Allocator) ![]Click {
    var out: std.ArrayList(Click) = .empty;
    var t: u32 = 1000 + @max(spec.audio_offset_ms, spec.video_offset_ms);
    const end = spec.seconds * 1000 - 1000;
    while (t < end) {
        // Containers store PTS in whole ms (Matroska) or ticks, so a frame
        // boundary can move by up to 1 ms. Keep clicks 2 ms clear of one.
        while (flashFrame(spec, t - 2) != flashFrame(spec, t + 2)) t += 1;
        try out.append(a, .{ .t_ms = t });
        t += 400 + @as(u32, @intCast(rng.next() % 1100));
    }
    return out.items;
}

/// Index of the frame on screen at media time t_ms.
fn flashFrame(spec: SourceSpec, t_ms: u32) u32 {
    // frame i spans [off + i/fps, off + (i+1)/fps)
    return @intCast(@divFloor(@as(u64, t_ms - spec.video_offset_ms) * spec.fps, 1000));
}

// Seven-segment digits for the human-readable frame number.
const segs = [10]u7{ 0b1111110, 0b0110000, 0b1101101, 0b1111001, 0b0110011, 0b1011011, 0b1011111, 0b1110000, 0b1111111, 0b1111011 };

fn rect(rgb: []u8, x0: usize, y0: usize, w: usize, h: usize, col: [3]u8) void {
    for (y0..@min(H, y0 + h)) |y| for (x0..@min(W, x0 + w)) |x| {
        rgb[(y * W + x) * 3 ..][0..3].* = col;
    };
}

fn digit(rgb: []u8, x: usize, y: usize, d: u8, col: [3]u8) void {
    const s = segs[d];
    const L = 36;
    const T = 7;
    if (s & 0b1000000 != 0) rect(rgb, x + T, y, L, T, col); // a
    if (s & 0b0100000 != 0) rect(rgb, x + L + T, y + T, T, L, col); // b
    if (s & 0b0010000 != 0) rect(rgb, x + L + T, y + 2 * T + L, T, L, col); // c
    if (s & 0b0001000 != 0) rect(rgb, x + T, y + 2 * (T + L), L, T, col); // d
    if (s & 0b0000100 != 0) rect(rgb, x, y + 2 * T + L, T, L, col); // e
    if (s & 0b0000010 != 0) rect(rgb, x, y + T, T, L, col); // f
    if (s & 0b0000001 != 0) rect(rgb, x + T, y + T + L, L, T, col); // g
}

fn drawFrame(rgb: []u8, source_id: u32, index: u32, flash: bool) void {
    const bg: [3]u8 = if (flash) .{ 240, 210, 40 } else .{ @intCast(30 + (index % 60)), 40, @intCast(70 + source_id * 60) };
    @memset(rgb, 0);
    rect(rgb, 0, 0, W, H, bg);
    barcode.draw(.d1, barcode.Layout.d1.encode(source_id, index), rgb, W, H);
    // Source letter as a block, then six digits of the frame index.
    rect(rgb, 40, 140, 40, 100, if (source_id == 0) .{ 220, 60, 60 } else .{ 60, 200, 90 });
    var n = index;
    var k: usize = 6;
    while (k > 0) : (k -= 1) {
        digit(rgb, 110 + (k - 1) * 80, 140, @intCast(n % 10), .{ 255, 255, 255 });
        n /= 10;
    }
}

fn wavBytes(a: std.mem.Allocator, samples: []const i16) ![]u8 {
    const data_len: u32 = @intCast(samples.len * 2);
    const out = try a.alloc(u8, 44 + data_len);
    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], 36 + data_len, .little);
    @memcpy(out[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little);
    std.mem.writeInt(u16, out[20..22], 1, .little);
    std.mem.writeInt(u16, out[22..24], 1, .little);
    std.mem.writeInt(u32, out[24..28], sr, .little);
    std.mem.writeInt(u32, out[28..32], sr * 2, .little);
    std.mem.writeInt(u16, out[32..34], 2, .little);
    std.mem.writeInt(u16, out[34..36], 16, .little);
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], data_len, .little);
    for (samples, 0..) |s, i| std.mem.writeInt(i16, out[44 + i * 2 ..][0..2], s, .little);
    return out;
}

fn generateSource(a: std.mem.Allocator, io: std.Io, dir: []const u8, spec: SourceSpec, id: u32, clicks: []const Click) !void {
    // Audio: silence with a 5 ms 1 kHz click at each click time.
    const audio_len: usize = @as(usize, spec.seconds) * sr - @as(usize, spec.audio_offset_ms) * 48;
    const pcm = try a.alloc(i16, audio_len);
    defer a.free(pcm);
    @memset(pcm, 0);
    for (clicks) |ck| {
        const at: usize = (ck.t_ms - spec.audio_offset_ms) * 48;
        for (0..240) |i| {
            const ph = @as(f64, @floatFromInt(i)) * 1000.0 / sr;
            pcm[at + i] = @intFromFloat(@round(16000.0 * @sin(2.0 * std.math.pi * ph)));
        }
        // Mark the very first sample so the onset is exact.
        pcm[at] = 12000;
    }
    const wav_path = try std.fmt.allocPrint(a, "{s}/{s}.wav", .{ dir, spec.name });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = wav_path, .data = try wavBytes(a, pcm) });

    const out = try std.fmt.allocPrint(a, "{s}/media/{s}.{s}", .{ dir, spec.name, spec.container });
    const rate = try std.fmt.allocPrint(a, "{d}", .{spec.fps});
    const a_off = try std.fmt.allocPrint(a, "{d}.{d:0>3}", .{ spec.audio_offset_ms / 1000, spec.audio_offset_ms % 1000 });
    const setpts = try std.fmt.allocPrint(a, "setpts=PTS+{d}.{d:0>3}/TB", .{ spec.video_offset_ms / 1000, spec.video_offset_ms % 1000 });
    var child = try std.process.spawn(io, .{ .argv = &.{
        "ffmpeg",     "-nostdin", "-v",  "error",  "-y",   "-f",       "rawvideo", "-pix_fmt", "rgb24",     "-s",   "640x360", "-r",      rate,      "-i",       "pipe:0",
        "-itsoffset", a_off,      "-i",  wav_path, "-map", "0:v",      "-map",     "1:a",      "-vf",       setpts, "-c:v",    "libx264", "-preset", "veryfast", "-crf",
        "20",         "-g",       "120", "-bf",    "2",    "-pix_fmt", "yuv420p",  "-c:a",     "pcm_s16le", out,
    }, .stdin = .pipe });
    defer child.kill(io);
    var buf: [1 << 16]u8 = undefined;
    var w = child.stdin.?.writerStreaming(io, &buf);
    const frame = try a.alloc(u8, W * H * 3);
    defer a.free(frame);
    const nframes = spec.seconds * spec.fps;
    var ci: usize = 0;
    for (0..nframes) |i| {
        const idx: u32 = @intCast(i);
        while (ci < clicks.len and flashFrame(spec, clicks[ci].t_ms) < idx) ci += 1;
        const flash = ci < clicks.len and flashFrame(spec, clicks[ci].t_ms) == idx;
        drawFrame(frame, id, idx, flash);
        try w.interface.writeAll(frame);
    }
    try w.interface.flush();
    child.stdin.?.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    if (!term.success()) return error.FfmpegFailed;
}

const Loaded = struct {
    manifest: c.Manifest,
    pcm: []const i16,
    pack: []const u8,
};

fn loadCollection(a: std.mem.Allocator, io: std.Io, dir: []const u8) !Loaded {
    const cwd = std.Io.Dir.cwd();
    const mj = try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ dir, "manifest.json" }), a, .limited(1 << 30));
    const pcm_bytes = try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ dir, "audio.pcm" }), a, .limited(1 << 32));
    const pack_bytes = try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ dir, "frames.pack" }), a, .limited(1 << 34));
    const l = try c.engine.Loaded.parse(a, mj, pcm_bytes, "");
    try l.validate();
    return .{ .manifest = l.manifest, .pcm = l.pcm, .pack = pack_bytes };
}

const Pct = struct { p50: f64, p95: f64, p99: f64, max: f64, mean: f64 };

fn pctNs(v: []u64) Pct {
    std.sort.pdq(u64, v, {}, std.sort.asc(u64));
    var sum: f64 = 0;
    for (v) |x| sum += @floatFromInt(x);
    const at = struct {
        fn f(s: []const u64, p: usize) f64 {
            const i = @min(s.len - 1, (s.len * p + 99) / 100 -| 1);
            return @as(f64, @floatFromInt(s[i])) / 1e6;
        }
    }.f;
    return .{ .p50 = at(v, 50), .p95 = at(v, 95), .p99 = at(v, 99), .max = @as(f64, @floatFromInt(v[v.len - 1])) / 1e6, .mean = sum / @as(f64, @floatFromInt(v.len)) / 1e6 };
}

const Verify = struct {
    frames: u64 = 0,
    barcode_ok: u64 = 0,
    pts_ok: u64 = 0,
    clicks: u64 = 0,
    clicks_found: u64 = 0,
    flash_ok: u64 = 0,
    first_error: ?[]const u8 = null,
    decode_ms: Pct = undefined,
};

/// Check every proxy and every click of a collection imported from the
/// generated sources.
fn verifyCollection(a: std.mem.Allocator, io: std.Io, col: Loaded, specs: []const SourceSpec, clicks: []const []const Click, dims: video.pack.Dims) !Verify {
    var v: Verify = .{};
    var dec = try video.pack.FrameDecoder.init(a, dims);
    defer dec.deinit();
    const rgb = try a.alloc(u8, dims.rgbBytes());
    var times: std.ArrayList(u64) = .empty;
    for (col.manifest.sources, specs, 0..) |s, spec, si| {
        const tb = s.time_base;
        for (s.frames, 0..) |f, i| {
            v.frames += 1;
            const bytes = try video.pack.frameBytes(col.pack, f);
            const t0 = std.Io.Timestamp.now(io, .awake);
            try dec.decode(bytes, rgb);
            try times.append(a, @intCast(t0.untilNow(io, .awake).nanoseconds));
            const code = barcode.read(.d1, rgb, dims.width, dims.height);
            if (code == barcode.Layout.d1.encode(@intCast(si), @intCast(i))) v.barcode_ok += 1 else if (v.first_error == null) {
                v.first_error = try std.fmt.allocPrint(a, "source {d} frame {d}: barcode says source {d} frame {d}", .{ si, i, barcode.Layout.d1.sourceOf(code), barcode.Layout.d1.indexOf(code) });
            }
            // Expected presentation time: offset + i/fps, within one tick.
            const want_num: i128 = (@as(i128, spec.video_offset_ms) * spec.fps + @as(i128, @intCast(i)) * 1000) * tb.den; // ms·fps·den
            const got_num: i128 = @as(i128, f.pts) * tb.num * 1000 * spec.fps;
            const tick: i128 = @as(i128, tb.num) * 1000 * spec.fps;
            if (@abs(got_num - want_num) <= tick) v.pts_ok += 1 else if (v.first_error == null) {
                v.first_error = try std.fmt.allocPrint(a, "source {d} frame {d}: pts {d} off the frame grid", .{ si, i, f.pts });
            }
        }
        // Clicks: find each onset in the imported PCM, then the frame there.
        const pcm = col.pcm[@intCast(s.pcm_start)..@intCast(s.pcm_end)];
        for (clicks[si]) |ck| {
            v.clicks += 1;
            const want: usize = (ck.t_ms - spec.audio_offset_ms) * 48;
            // Search a ±20 ms window for the first loud sample.
            const lo = want -| 960;
            var found: ?usize = null;
            for (lo..@min(pcm.len, want + 960)) |k| if (@abs(pcm[k]) > 8000) {
                found = k;
                break;
            };
            const k = found orelse continue;
            if (k != want) {
                if (v.first_error == null) v.first_error = try std.fmt.allocPrint(a, "source {d}: click at {d} ms found at sample {d}, want {d}", .{ si, ck.t_ms, k, want });
                continue;
            }
            v.clicks_found += 1;
            const fi = s.frameAt(@intCast(k)) orelse continue;
            try dec.decode(try video.pack.frameBytes(col.pack, s.frames[fi]), rgb);
            // Flash background is yellow; sample below the barcode band.
            const dw: usize = dims.width;
            const px = rgb[((@as(usize, dims.height) / 2) * dw + dw - 8) * 3 ..][0..3];
            const yellow = px[0] > 180 and px[1] > 150 and px[2] < 120;
            if (yellow and fi == flashFrame(spec, ck.t_ms)) v.flash_ok += 1 else if (v.first_error == null) {
                v.first_error = try std.fmt.allocPrint(a, "source {d}: click at {d} ms shows frame {d} (flash {any}), want flash frame {d}", .{ si, ck.t_ms, fi, yellow, flashFrame(spec, ck.t_ms) });
            }
        }
    }
    v.decode_ms = pctNs(times.items);
    return v;
}

/// Seeded trace with rapid cuts (plan §3 D1).
fn makeTrace(a: std.mem.Allocator, m: c.Manifest, total: Sample, seed: u64) ![]c.RenderEvent {
    var rng = c.SplitMix64.init(seed);
    var out: std.ArrayList(c.RenderEvent) = .empty;
    // A pool of attack points per source so hits repeat like a performer's.
    var pools: [2][48]Sample = undefined;
    for (&pools, 0..) |*pool, si| for (pool) |*p| {
        const len = m.sources[si].len();
        p.* = @intCast(rng.next() % @as(u64, @intCast(len - 5 * sr)));
    };
    var id: c.EventId = 1;
    var t: Sample = sr;
    while (t < total) {
        // Attack, sometimes in a burst of several cuts within 10 ms.
        const burst: usize = if (rng.next() % 20 == 0) 2 + @as(usize, @intCast(rng.next() % 3)) else 1;
        var src: u32 = 0;
        var cur: Sample = 0;
        for (0..burst) |b| {
            src = @intCast(rng.next() % 2);
            cur = pools[src][rng.next() % 48];
            const at = t + @as(Sample, @intCast(b)) * @as(Sample, @intCast(64 + rng.next() % 160));
            try out.append(a, .{ .event_id = id, .observation_end = at - 384 + 168, .ready_sample = at - 89 - @as(Sample, @intCast(rng.next() % 60)), .due_sample = at, .actual_sample = at, .source_id = src, .transition = .attack, .fallback = .none, .source_cursor = cur, .gain = 1 });
            id += 1;
            if (b + 1 == burst) t = at;
        }
        // Body: continue / crossfade decisions every 50 ms.
        const kind = rng.next() % 10;
        const seg_len: Sample = if (kind < 3) 1920 + @as(Sample, @intCast(rng.next() % 3840)) else if (kind < 8) 5760 + @as(Sample, @intCast(rng.next() % 23040)) else 28800 + @as(Sample, @intCast(rng.next() % 115200));
        var pos: Sample = 0;
        var seg_start = t;
        var seg_cur = cur;
        while (pos + 2400 < seg_len) {
            pos += 2400;
            const at = t + pos;
            const r = rng.next() % 20;
            if (r == 0) {
                // Crossfade jump to a new position.
                src = @intCast(rng.next() % 2);
                seg_cur = pools[src][rng.next() % 48] + @as(Sample, @intCast(rng.next() % sr));
                seg_start = at;
                try out.append(a, .{ .event_id = id, .observation_end = at - 344, .ready_sample = at - 300, .due_sample = at, .actual_sample = at, .source_id = src, .transition = .crossfade, .fallback = .none, .source_cursor = seg_cur, .gain = 1 });
            } else if (r == 1) {
                try out.append(a, .{ .event_id = id, .observation_end = at - 344, .ready_sample = at + 64, .due_sample = at, .actual_sample = -1, .source_id = src, .transition = .dropped, .fallback = .body_deadline, .source_cursor = seg_cur, .gain = 1 });
            } else if (r < 6) {
                try out.append(a, .{ .event_id = id, .observation_end = at - 344, .ready_sample = at - 300, .due_sample = at, .actual_sample = at, .source_id = src, .transition = .@"continue", .fallback = .none, .source_cursor = seg_cur + (at - seg_start), .gain = 1 });
            }
            id += 1;
        }
        t += seg_len;
        // Sometimes fade to silence; some gaps exceed the 250 ms black-out.
        if (rng.next() % 4 == 0) {
            try out.append(a, .{ .event_id = id, .observation_end = t - 344, .ready_sample = t - 300, .due_sample = t, .actual_sample = t, .source_id = src, .transition = .fade_out, .fallback = .none, .source_cursor = seg_cur + (t - seg_start), .gain = 1 });
            id += 1;
            t += 96 + @as(Sample, @intCast(rng.next() % 38400));
        }
    }
    return out.items;
}

const SimResult = struct {
    name: []const u8,
    proxy: []const u8,
    cache_frames: u32,
    speculate: bool,
    decode_cost_samples: Sample,
    stats: player.Stats,
    on_target_pct: f64,
    cut_targeted: u64,
    cut_superseded: u64,
    cut_never_shown: u64,
    cut_during_stall: u64,
    cut_ms_p50: f64,
    cut_ms_p95: f64,
    cut_ms_max: f64,
    stall_recovery_ms: f64,
    stall_resumed_on_target: bool,
    identity_checked: u64,
    identity_mismatches: u64,
    decoded_cache_mb: f64,
};

const IdentityCtx = struct {
    col: *const Loaded,
    dec: video.pack.FrameDecoder,

    fn decode(ptr: *anyopaque, key: player.Key, rgb: []u8) anyerror!void {
        const self: *IdentityCtx = @ptrCast(@alignCast(ptr));
        const s = self.col.manifest.sources[key.source_index];
        try self.dec.decode(try video.pack.frameBytes(self.col.pack, s.frames[key.frame_index]), rgb);
    }
};

fn simulate(a: std.mem.Allocator, col: *const Loaded, dims: video.pack.Dims, proxy: []const u8, tl: *const video.timeline.Timeline, total: Sample, name: []const u8, opts: player.Options, pixels: bool, stall: player.Stall) !SimResult {
    var ctx: IdentityCtx = .{ .col = col, .dec = try .init(a, dims) };
    defer ctx.dec.deinit();
    var pl = try player.Player.init(a, tl, col.manifest, opts, if (pixels) dims.rgbBytes() else 0, if (pixels) &ctx else null, if (pixels) IdentityCtx.decode else null);
    defer pl.deinit();
    var refreshes: std.ArrayList(player.Refresh) = .empty;
    var checked: u64 = 0;
    var mismatches: u64 = 0;
    var recovery: ?Sample = null;
    var resumed_ok = false;
    const stall_end = stall.start + stall.len;
    while (pl.refreshTime(pl.refresh_index) < total) {
        const r = try pl.step();
        try refreshes.append(a, r);
        if (pixels) if (pl.screenPixels()) |px| {
            checked += 1;
            const s = col.manifest.sources[r.shown.source_index];
            if (barcode.read(.d1, px, dims.width, dims.height) != barcode.Layout.d1.encode(s.source_id, r.shown.frame_index)) mismatches += 1;
        };
        if (recovery == null and r.output_sample >= stall_end and r.shown == r.target) {
            recovery = r.output_sample - stall_end;
            resumed_ok = true;
        }
    }
    const st = pl.finish();
    const lat = try player.cutLatency(a, tl, refreshes.items, opts.stalls, 800);
    const ms = struct {
        fn f(x: Sample) f64 {
            return @as(f64, @floatFromInt(x)) / 48.0;
        }
    }.f;
    return .{
        .name = name,
        .proxy = proxy,
        .cache_frames = opts.cache_frames,
        .speculate = opts.speculate,
        .decode_cost_samples = opts.decode_cost,
        .stats = st,
        .on_target_pct = 100.0 * @as(f64, @floatFromInt(st.on_target)) / @as(f64, @floatFromInt(st.refreshes)),
        .cut_targeted = lat.targeted,
        .cut_superseded = lat.superseded,
        .cut_never_shown = lat.never_shown,
        .cut_during_stall = lat.during_stall,
        .cut_ms_p50 = ms(player.percentile(lat.samples, 50)),
        .cut_ms_p95 = ms(player.percentile(lat.samples, 95)),
        .cut_ms_max = ms(if (lat.samples.len > 0) lat.samples[lat.samples.len - 1] else 0),
        .stall_recovery_ms = ms(recovery orelse -1),
        .stall_resumed_on_target = resumed_ok,
        .identity_checked = checked,
        .identity_mismatches = mismatches,
        .decoded_cache_mb = @as(f64, @floatFromInt(@max(2, opts.cache_frames) * dims.rgbBytes())) / 1e6,
    };
}

/// Crude audio for the preview: the dominant audible fragment, no fades.
fn renderAudio(a: std.mem.Allocator, col: *const Loaded, tl: *const video.timeline.Timeline, from: Sample, len: Sample) ![]i16 {
    const out = try a.alloc(i16, @intCast(len));
    for (out, 0..) |*o, i| {
        const t = from + @as(Sample, @intCast(i));
        o.* = if (tl.at(t)) |au| col.pcm[@intCast(col.manifest.sources[au.source_index].pcm_start + au.source_sample)] else 0;
    }
    return out;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(a);
    var minutes: u32 = 10;
    var out_dir: []const u8 = "zig-out/d1";
    var skip_gen = false;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--minutes")) {
            i += 1;
            minutes = try std.fmt.parseInt(u32, argv[i], 10);
        } else if (std.mem.eql(u8, argv[i], "--out")) {
            i += 1;
            out_dir = argv[i];
        } else if (std.mem.eql(u8, argv[i], "--reuse")) {
            skip_gen = true;
        } else return error.Usage;
    }
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, try std.fs.path.join(a, &.{ out_dir, "media" }));
    const log = std.debug.print;

    const total_s = minutes * 60;
    const specs = [_]SourceSpec{
        .{ .name = "A", .container = "mkv", .fps = 30, .video_offset_ms = 100, .audio_offset_ms = 0, .seconds = total_s * 6 / 10 },
        .{ .name = "B", .container = "mov", .fps = 25, .video_offset_ms = 0, .audio_offset_ms = 40, .seconds = total_s * 4 / 10 },
    };
    var rng = c.SplitMix64.init(0x5C4A_4B1E_0000_00D1);
    var clicks: [2][]Click = undefined;
    for (&clicks, specs) |*ck, s| ck.* = try clicksFor(s, &rng, a);

    // 1. Generate.
    var t0 = std.Io.Timestamp.now(io, .awake);
    if (!skip_gen) for (specs, 0..) |s, si| {
        log("generating source {s}: {d} s at {d} fps\n", .{ s.name, s.seconds, s.fps });
        try generateSource(a, io, out_dir, s, @intCast(si), clicks[si]);
    };
    const gen_s = @as(f64, @floatFromInt(t0.untilNow(io, .awake).nanoseconds)) / 1e9;

    // 2. Import at two proxy sizes.
    const media = try std.fs.path.join(a, &.{ out_dir, "media" });
    const sizes = [_]struct { name: []const u8, w: u32, h: u32 }{ .{ .name = "640x360", .w = 640, .h = 360 }, .{ .name = "320x180", .w = 320, .h = 180 } };
    var imports: [2]media_import.Summary = undefined;
    var import_s: [2]f64 = undefined;
    var cols: [2]Loaded = undefined;
    var verifies: [2]Verify = undefined;
    for (sizes, 0..) |sz, k| {
        log("importing at {s}\n", .{sz.name});
        const dir = try std.fmt.allocPrint(a, "{s}/collection-{s}", .{ out_dir, sz.name });
        t0 = std.Io.Timestamp.now(io, .awake);
        imports[k] = try media_import.importDir(init.gpa, io, media, dir, .{ .proxy_width = sz.w, .proxy_height = sz.h });
        import_s[k] = @as(f64, @floatFromInt(t0.untilNow(io, .awake).nanoseconds)) / 1e9;
        cols[k] = try loadCollection(a, io, dir);
        log("verifying {d} frames\n", .{imports[k].frames});
        verifies[k] = try verifyCollection(a, io, cols[k], &specs, &clicks, .{ .width = @intCast(sz.w), .height = @intCast(sz.h) });
        if (verifies[k].first_error) |e| log("  first error: {s}\n", .{e});
    }

    // 3. Trace and simulations.
    const total: Sample = @as(Sample, total_s) * sr;
    const events = try makeTrace(a, cols[0].manifest, total - 2 * sr, 0x5C4A_4B1E_0000_D1D1);
    {
        var tw: std.Io.Writer.Allocating = .init(a);
        for (events) |e| try c.jsonl.write(&tw.writer, e);
        try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ out_dir, "trace.jsonl" }), .data = tw.written() });
    }
    var tl = try video.timeline.Timeline.build(a, cols[0].manifest, events, .{});
    var counts: struct { attack: u64 = 0, crossfade: u64 = 0, cont: u64 = 0, fade: u64 = 0, dropped: u64 = 0, same_refresh: u64 = 0 } = .{};
    var prev_attack: Sample = -100000;
    for (events) |e| switch (e.transition) {
        .attack => {
            counts.attack += 1;
            if (@divFloor(e.actual_sample, 800) == @divFloor(prev_attack, 800)) counts.same_refresh += 1;
            prev_attack = e.actual_sample;
        },
        .crossfade => counts.crossfade += 1,
        .@"continue" => counts.cont += 1,
        .fade_out => counts.fade += 1,
        .dropped => counts.dropped += 1,
    };
    const stall: player.Stall = .{ .start = @divFloor(total, 2), .len = 2 * sr };
    const cost = struct {
        fn f(p99_ms: f64, mult: f64) Sample {
            return @intFromFloat(@ceil(p99_ms * mult * 48.0));
        }
    }.f;
    var sims: std.ArrayList(SimResult) = .empty;
    for (sizes, 0..) |sz, k| {
        const dims: video.pack.Dims = .{ .width = @intCast(sz.w), .height = @intCast(sz.h) };
        const p99 = verifies[k].decode_ms.p99;
        const stalls: []const player.Stall = &.{stall};
        const configs = [_]struct { name: []const u8, cache: u32, spec: bool, mult: f64, pixels: bool }{
            .{ .name = "on-demand", .cache = 2, .spec = false, .mult = 1, .pixels = k == 0 },
            .{ .name = "cache+speculate", .cache = 32, .spec = true, .mult = 1, .pixels = k == 0 },
            .{ .name = "on-demand, 8x decode cost", .cache = 2, .spec = false, .mult = 8, .pixels = false },
            .{ .name = "cache+speculate, 8x decode cost", .cache = 32, .spec = true, .mult = 8, .pixels = false },
        };
        for (configs) |cf| {
            log("simulating {s} {s}\n", .{ sz.name, cf.name });
            const r = try simulate(a, &cols[k], dims, sz.name, &tl, total, cf.name, .{ .decode_cost = cost(p99, cf.mult), .cache_frames = cf.cache, .speculate = cf.spec, .stalls = stalls }, cf.pixels, stall);
            try sims.append(a, r);
        }
    }

    // 4. M4: one-minute audiovisual preview around the stall.
    log("rendering preview\n", .{});
    const pv_from = stall.start - 20 * sr;
    const pv_len: Sample = 60 * sr;
    var shifted: std.ArrayList(c.RenderEvent) = .empty;
    for (events) |e| {
        if (e.actual_sample >= 0 and (e.actual_sample < pv_from or e.actual_sample >= pv_from + pv_len)) continue;
        var s = e;
        s.ready_sample -= pv_from;
        s.due_sample -= pv_from;
        s.observation_end -= pv_from;
        if (s.actual_sample >= 0) s.actual_sample -= pv_from;
        try shifted.append(a, s);
    }
    // Carry in the selection that was playing when the excerpt starts.
    if (tl.at(pv_from)) |au| {
        try shifted.insert(a, 0, .{ .event_id = 0, .observation_end = 0, .ready_sample = -1000, .due_sample = 0, .actual_sample = 0, .source_id = au.source_id, .transition = .@"continue", .fallback = .none, .source_cursor = au.source_sample, .gain = 1 });
    }
    var out = try cwd.openDir(io, out_dir, .{});
    defer out.close(io);
    try out.writeFile(io, .{ .sub_path = "preview.wav", .data = try wavBytes(a, try renderAudio(a, &cols[0], &tl, pv_from, pv_len)) });
    const loaded0: c.engine.Loaded = .{ .manifest = cols[0].manifest, .pcm = cols[0].pcm, .fragments = &.{}, .frames = cols[0].pack };
    var pv = try video.renderPreview(init.gpa, io, &loaded0, shifted.items, out, .{
        .player = .{ .decode_cost = cost(verifies[0].decode_ms.p99, 1), .stalls = &.{.{ .start = 20 * sr, .len = 2 * sr }} },
        .barcode = .d1,
        .mp4 = "preview.mp4",
        .audio = "preview.wav",
        .refresh_log = "preview-video.jsonl",
    });
    defer pv.deinit(init.gpa);
    const mp4_size = (try out.statFile(io, "preview.mp4", .{})).size;

    // 5. Report.
    var rep: std.Io.Writer.Allocating = .init(a);
    const w = &rep.writer;
    try w.print("# D1 · Can the picture follow arbitrary cuts?\n\nGenerated by `zig build d1 -Doptimize=ReleaseFast` ({d} minutes of footage). Machine: {s}-{s}, {d} CPUs. All timings below are wall-clock on this machine unless marked simulated.\n\n", .{ minutes, @tagName(@import("builtin").cpu.arch), @tagName(@import("builtin").os.tag), std.Thread.getCpuCount() catch 0 });
    try w.writeAll("## Footage\n\n| Source | Container | Video | fps | Video offset | Audio offset | Frames | Clicks |\n|---|---|---|---:|---:|---:|---:|---:|\n");
    for (specs, 0..) |s, si| try w.print("| {s} | {s} | H.264, GOP 120, 2 B-frames | {d} | {d} ms | {d} ms | {d} | {d} |\n", .{ s.name, s.container, s.fps, s.video_offset_ms, s.audio_offset_ms, s.seconds * s.fps, clicks[si].len });
    try w.print("\nGeneration took {d:.0} s.\n\n## Import and frame identity\n\n| Proxy | Import wall | frames.pack | per 10 min | Frames | Barcode = table index | PTS on frame grid | Clicks at exact sample | Click → flash frame |\n|---|---:|---:|---:|---:|---:|---:|---:|---:|\n", .{gen_s});
    for (sizes, 0..) |sz, k| {
        const v = verifies[k];
        const mb = @as(f64, @floatFromInt(imports[k].pack_bytes)) / 1e6;
        try w.print("| {s} | {d:.0} s | {d:.0} MB | {d:.0} MB | {d} | {d}/{d} | {d}/{d} | {d}/{d} | {d}/{d} |\n", .{ sz.name, import_s[k], mb, mb * 10.0 / @as(f64, @floatFromInt(minutes)), imports[k].frames, v.barcode_ok, v.frames, v.pts_ok, v.frames, v.clicks_found, v.clicks, v.flash_ok, v.clicks });
    }
    for (verifies, 0..) |v, k| if (v.first_error) |e| try w.print("\nFirst error at {s}: {s}\n", .{ sizes[k].name, e });
    try w.writeAll("\n## Decode cost (wall, one thread, ReleaseFast)\n\n| Proxy | mean | p50 | p95 | p99 | max |\n|---|---:|---:|---:|---:|---:|\n");
    for (sizes, 0..) |sz, k| {
        const d = verifies[k].decode_ms;
        try w.print("| {s} | {d:.2} ms | {d:.2} ms | {d:.2} ms | {d:.2} ms | {d:.2} ms |\n", .{ sz.name, d.mean, d.p50, d.p95, d.p99, d.max });
    }
    try w.print("\n## Trace\n\n{d} events over {d} minutes: {d} attacks ({d} in the same 60 Hz refresh as the previous attack), {d} crossfades, {d} continues, {d} fades to silence, {d} dropped. Decoder stalled for 2 s at {d} s. Display refresh 60 Hz, phase 0.\n\n", .{ events.len, minutes, counts.attack, counts.same_refresh, counts.crossfade, counts.cont, counts.fade, counts.dropped, @divFloor(stall.start, sr) });
    try w.writeAll("## Simulated frame scheduling\n\nSimulated time (output samples), deterministic. Decode cost = measured p99 for the proxy size, or 8× that as a load stress. *Cut latency* runs from a cut's `actual_sample` to the first refresh that shows its frame; it includes waiting for the next refresh (up to 16.7 ms) and excludes physical display lag. *Superseded* cuts were replaced by a later cut before any refresh. Cuts made during the stall (or one refresh before it) are counted separately and left out of the latency columns. *Obsolete* counts decoded frames never shown plus requests replaced before decoding.\n\n| Proxy | Mode | Decode cost | Cache | On target | Held (miss) | Cut p50 | Cut p95 | Cut max | Superseded | Never shown | Cuts in stall | Obsolete | Stall recovery | Identity checked | Mismatches |\n|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|\n");
    for (sims.items) |s| {
        try w.print("| {s} | {s} | {d:.2} ms | {d} ({d:.0} MB) | {d:.2}% | {d} | {d:.1} ms | {d:.1} ms | {d:.1} ms | {d} | {d} | {d} | {d} | {d:.1} ms{s} | {d} | {d} |\n", .{
            s.proxy,                                              s.name,              @as(f64, @floatFromInt(s.decode_cost_samples)) / 48.0,     s.cache_frames,     s.decoded_cache_mb,    s.on_target_pct, s.stats.held, s.cut_ms_p50, s.cut_ms_p95, s.cut_ms_max, s.cut_superseded, s.cut_never_shown, s.cut_during_stall,
            s.stats.obsolete_decoded + s.stats.obsolete_requests, s.stall_recovery_ms, if (s.stall_resumed_on_target) "" else " (not on target)", s.identity_checked, s.identity_mismatches,
        });
    }
    try w.print("\n## M4 preview\n\n`preview.mp4` ({d:.1} MB): one minute around the stall at 60 fps with `preview.wav` (dominant fragment only, no fades). {d} refreshes, {d} new frames shown, {d} held, {d} obsolete; identity checked on {d} shown refreshes with {d} mismatches. Cut latency p95 {d:.1} ms.\n", .{
        @as(f64, @floatFromInt(mp4_size)) / 1e6, pv.refreshes.len, pv.frames_shown, pv.frames_held, pv.obsolete_dropped, pv.identity_checked, pv.identity_mismatches, @as(f64, @floatFromInt(player.percentile(pv.cuts.samples, 95))) / 48.0,
    });
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ out_dir, "report.md" }), .data = rep.written() });

    var js: std.Io.Writer.Allocating = .init(a);
    try js.writer.print("{f}\n", .{std.json.fmt(.{
        .minutes = minutes,
        .imports = imports,
        .import_seconds = import_s,
        .verify = .{ verifies[0], verifies[1] },
        .events = events.len,
        .sims = sims.items,
        .preview = .{ .refreshes = pv.refreshes.len, .frames_shown = pv.frames_shown, .frames_held = pv.frames_held, .obsolete = pv.obsolete_dropped, .identity_checked = pv.identity_checked, .identity_mismatches = pv.identity_mismatches, .mp4_bytes = mp4_size },
    }, .{ .whitespace = .indent_2 })});
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ out_dir, "results.json" }), .data = js.written() });
    log("{s}", .{rep.written()});
}
