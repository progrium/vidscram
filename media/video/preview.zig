//! M4: render the picture a replay would show, from its render events.
//!
//! `renderPreview` drives the player at the display refresh rate, decodes
//! every frame the player asks for, reads each shown frame's identity
//! barcode back from its pixels, and optionally pipes the frames to FFmpeg
//! with the run's audio to make an MP4. What the MP4 shows is what the
//! simulated display showed, holds included, so a late decoder is visible.

const std = @import("std");
const c = @import("contracts");
const Sample = c.Sample;
const pack = @import("pack.zig");
const barcode = @import("barcode.zig");
const timeline = @import("timeline.zig");
const player = @import("player.zig");

pub const PreviewOptions = struct {
    /// Player and decoder model. refresh_hz is the MP4 frame rate.
    player: player.Options = .{},
    timeline: timeline.Options = .{},
    /// Barcode layout to verify shown frames with, or null to skip.
    barcode: ?barcode.Layout = .fixture,
    /// MP4 file name in out_dir, or null to skip FFmpeg.
    mp4: ?[]const u8 = "preview.mp4",
    /// WAV file in out_dir to use as the soundtrack, if present.
    audio: ?[]const u8 = "out.wav",
    /// Per-refresh records as JSON lines in out_dir, or null.
    refresh_log: ?[]const u8 = "video.jsonl",
    /// Output length in samples. Default: the audio length if the WAV
    /// exists, else the end of the last segment plus the black-out delay.
    duration: ?Sample = null,
    /// Upscale small proxies (nearest neighbour) to at least this width
    /// in the MP4 so barcodes stay readable.
    min_mp4_width: u32 = 640,
    ffmpeg: []const u8 = "ffmpeg",
};

/// One display refresh. source_id and frame_index are -1 for black.
pub const RefreshRecord = struct {
    pub const jsonl_type = "video_refresh";
    output_sample: Sample,
    source_id: i64,
    frame_index: i64,
    /// The display held an older frame because this one was not decoded.
    held: bool,
};

pub const PreviewStats = struct {
    width: u32,
    height: u32,
    refreshes: []RefreshRecord,
    /// Refreshes that showed a new frame.
    frames_shown: u64,
    /// Refreshes that held the previous frame on a decoder miss.
    frames_held: u64,
    /// Decoded frames never shown plus requests superseded before decoding.
    obsolete_dropped: u64,
    player: player.Stats,
    /// Shown frames whose barcode was read and compared.
    identity_checked: u64,
    identity_mismatches: u64,
    /// First mismatch, for the report. Owned by the stats.
    first_mismatch: ?[]const u8,
    /// Cuts (attacks and crossfades) and their display latency.
    cuts: player.CutLatency,
    mp4_written: bool,

    pub fn deinit(s: *PreviewStats, gpa: std.mem.Allocator) void {
        gpa.free(s.refreshes);
        if (s.first_mismatch) |m| gpa.free(m);
        gpa.free(s.cuts.samples);
        s.* = undefined;
    }
};

const DecodeCtx = struct {
    loaded: *const c.engine.Loaded,
    dec: pack.FrameDecoder,

    fn decode(ptr: *anyopaque, key: player.Key, rgb: []u8) anyerror!void {
        const self: *DecodeCtx = @ptrCast(@alignCast(ptr));
        const s = self.loaded.manifest.sources[key.source_index];
        const bytes = try pack.frameBytes(self.loaded.frames, s.frames[key.frame_index]);
        try self.dec.decode(bytes, rgb);
    }
};

/// Number of sample frames in a PCM WAV, or null if not a WAV.
fn wavFrames(bytes: []const u8) ?Sample {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return null;
    var pos: usize = 12;
    var block_align: u32 = 0;
    while (pos + 8 <= bytes.len) {
        const id = bytes[pos..][0..4];
        const len = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
        if (std.mem.eql(u8, id, "fmt ") and pos + 8 + 14 <= bytes.len) block_align = std.mem.readInt(u16, bytes[pos + 8 + 12 ..][0..2], .little);
        if (std.mem.eql(u8, id, "data")) {
            if (block_align == 0) return null;
            const avail: u32 = @intCast(@min(len, bytes.len - pos - 8));
            return avail / block_align;
        }
        pos += 8 + len + (len & 1);
    }
    return null;
}

pub fn renderPreview(
    gpa: std.mem.Allocator,
    io: std.Io,
    loaded: *const c.engine.Loaded,
    events: []const c.RenderEvent,
    out_dir: std.Io.Dir,
    opts: PreviewOptions,
) !PreviewStats {
    if (loaded.frames.len == 0) return error.MissingFrames;
    const dims = try pack.collectionDims(loaded.manifest, loaded.frames);
    const frame_bytes = dims.rgbBytes();

    var tl = try timeline.Timeline.build(gpa, loaded.manifest, events, opts.timeline);
    defer tl.deinit(gpa);

    var audio_present = false;
    var duration: Sample = blk: {
        if (opts.duration) |d| break :blk d;
        var end: Sample = 0;
        for (tl.segments) |s| end = @max(end, s.end);
        break :blk end + opts.player.silence_black;
    };
    if (opts.audio) |name| {
        if (out_dir.readFileAlloc(io, name, gpa, .limited(1 << 31))) |wav| {
            defer gpa.free(wav);
            if (wavFrames(wav)) |n| {
                audio_present = true;
                if (opts.duration == null) duration = n;
            }
        } else |_| {}
    }

    var ctx: DecodeCtx = .{ .loaded = loaded, .dec = try .init(gpa, dims) };
    defer ctx.dec.deinit();
    var pl = try player.Player.init(gpa, &tl, loaded.manifest, opts.player, frame_bytes, &ctx, DecodeCtx.decode);
    defer pl.deinit();

    // FFmpeg reads raw frames on stdin.
    var child: ?std.process.Child = null;
    defer if (child) |*ch| ch.kill(io);
    var pipe_buf: [1 << 16]u8 = undefined;
    var pipe: ?std.Io.File.Writer = null;
    if (opts.mp4) |mp4| {
        const a = gpa;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        const size = try std.fmt.allocPrint(a, "{d}x{d}", .{ dims.width, dims.height });
        defer a.free(size);
        const rate = try std.fmt.allocPrint(a, "{d}", .{opts.player.refresh_hz});
        defer a.free(rate);
        const scale = if (dims.width < opts.min_mp4_width)
            try std.fmt.allocPrint(a, "scale={d}:-2:flags=neighbor", .{opts.min_mp4_width})
        else
            try a.dupe(u8, "scale=trunc(iw/2)*2:trunc(ih/2)*2");
        defer a.free(scale);
        try argv.appendSlice(a, &.{ opts.ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", size, "-framerate", rate, "-i", "pipe:0" });
        if (audio_present) try argv.appendSlice(a, &.{ "-i", opts.audio.? });
        try argv.appendSlice(a, &.{ "-map", "0:v" });
        if (audio_present) try argv.appendSlice(a, &.{ "-map", "1:a", "-c:a", "aac", "-b:a", "192k" });
        try argv.appendSlice(a, &.{ "-vf", scale, "-c:v", "libx264", "-preset", "veryfast", "-crf", "18", "-pix_fmt", "yuv420p", "-movflags", "+faststart", mp4 });
        child = try std.process.spawn(io, .{ .argv = argv.items, .cwd = .{ .dir = out_dir }, .stdin = .pipe, .stdout = .ignore, .stderr = .inherit });
        pipe = child.?.stdin.?.writerStreaming(io, &pipe_buf);
    }
    const black = try gpa.alloc(u8, frame_bytes);
    defer gpa.free(black);
    @memset(black, 0);

    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var records: std.ArrayList(RefreshRecord) = .empty;
    errdefer records.deinit(gpa);
    var refreshes: std.ArrayList(player.Refresh) = .empty;
    defer refreshes.deinit(gpa);

    var identity_checked: u64 = 0;
    var identity_mismatches: u64 = 0;
    var first_mismatch: ?[]const u8 = null;
    errdefer if (first_mismatch) |m| gpa.free(m);
    var frames_shown: u64 = 0;
    var prev_shown: player.Key = .black;

    while (pl.refreshTime(pl.refresh_index) < duration) {
        const r = try pl.step();
        try refreshes.append(gpa, r);
        const held = r.shown != r.target;
        if (!r.shown.isBlack() and r.shown != prev_shown) frames_shown += 1;
        prev_shown = r.shown;
        const rec: RefreshRecord = if (r.shown.isBlack())
            .{ .output_sample = r.output_sample, .source_id = -1, .frame_index = -1, .held = held }
        else
            .{ .output_sample = r.output_sample, .source_id = loaded.manifest.sources[r.shown.source_index].source_id, .frame_index = r.shown.frame_index, .held = held };
        try records.append(gpa, rec);
        if (opts.refresh_log != null) try c.jsonl.write(&log.writer, rec);

        const px = pl.screenPixels();
        if (px) |pixels| if (opts.barcode) |layout| {
            identity_checked += 1;
            const code = barcode.read(layout, pixels, dims.width, dims.height);
            const want = layout.encode(@intCast(rec.source_id), @intCast(rec.frame_index));
            if (code != want) {
                identity_mismatches += 1;
                if (first_mismatch == null) first_mismatch = try std.fmt.allocPrint(gpa, "refresh at output sample {d}: barcode {x} != source {d} frame {d} ({x})", .{ r.output_sample, code, rec.source_id, rec.frame_index, want });
            }
        };
        if (pipe) |*p| try p.interface.writeAll(px orelse black);
    }

    var mp4_written = false;
    if (child) |*ch| {
        try pipe.?.interface.flush();
        ch.stdin.?.close(io);
        ch.stdin = null;
        const term = try ch.wait(io);
        child = null;
        if (!term.success()) return error.FfmpegFailed;
        mp4_written = true;
    }
    if (opts.refresh_log) |name| try out_dir.writeFile(io, .{ .sub_path = name, .data = log.written() });

    const st = pl.finish();
    const cuts = try player.cutLatency(gpa, &tl, refreshes.items, opts.player.stalls, c.sample_rate / opts.player.refresh_hz);
    return .{
        .width = dims.width,
        .height = dims.height,
        .refreshes = try records.toOwnedSlice(gpa),
        .frames_shown = frames_shown,
        .frames_held = st.held,
        .obsolete_dropped = st.obsolete_decoded + st.obsolete_requests,
        .player = st,
        .identity_checked = identity_checked,
        .identity_mismatches = identity_mismatches,
        .first_mismatch = first_mismatch,
        .cuts = cuts,
        .mp4_written = mp4_written,
    };
}

test "tiny fixture preview: every shown frame carries the right barcode" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try @import("fixture").tiny.generate(gpa);
    defer fx.deinit();
    const loaded = try fx.collection();
    const events = try timeline.readEvents(fx.arena.allocator(), fx.get("selections.jsonl").?);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var st = try renderPreview(gpa, io, &loaded, events, tmp.dir, .{ .mp4 = null, .audio = null, .duration = 48_000 });
    defer st.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 160), st.width);
    try std.testing.expectEqual(@as(usize, 60), st.refreshes.len);
    try std.testing.expect(st.identity_checked > 10);
    try std.testing.expectEqual(@as(u64, 0), st.identity_mismatches);
    try std.testing.expectEqual(@as(u64, 0), st.cuts.never_shown);
    const log = try tmp.dir.readFileAlloc(io, "video.jsonl", gpa, .unlimited);
    defer gpa.free(log);
    try std.testing.expectEqual(@as(usize, 60), std.mem.count(u8, log, "\n"));
}

test "wav length" {
    var hdr: [44 + 8]u8 = undefined;
    @memcpy(hdr[0..4], "RIFF");
    @memcpy(hdr[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, hdr[16..20], 16, .little);
    std.mem.writeInt(u16, hdr[32..34], 2, .little);
    @memcpy(hdr[36..40], "data");
    std.mem.writeInt(u32, hdr[40..44], 8, .little);
    try std.testing.expectEqual(@as(?Sample, 4), wavFrames(&hdr));
}
