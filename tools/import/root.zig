//! Importer: FFmpeg-driven decode to 48 kHz mono PCM with preserved PTS
//! and independently decodable JPEG proxy frames.
//!
//! For each media file, in name order:
//!
//!   ffprobe   stream time bases and start PTS (the stream offsets)
//!   ffmpeg    first audio stream → mono s16le 48 kHz, appended to audio.pcm
//!   ffmpeg    first video stream → baseline JPEG proxies (640×360 by
//!             default, letterboxed), appended to frames.pack, plus a
//!             framecrc listing of the same packets for their PTS and sizes
//!
//! Video is decoded with `-copyts -fps_mode passthrough` so every decoded
//! frame keeps its original-timeline PTS and no frames are duplicated or
//! dropped to fill gaps; `-enc_time_base demux` keeps the stream's own
//! time base. The audio origin is rescaled into that time base.
//!
//! Writes manifest.json, audio.pcm, frames.pack, and (M3) fragments.jsonl
//! plus perception.bin from the shared extractor `dsp.describeSourceI16`,
//! the same causal code the engine runs live. Reimporting identical media
//! gives byte-identical fragments and features.
//! Subprocesses and file I/O only: never call this from the audio thread.

const std = @import("std");
pub const contracts = @import("contracts");
const c = contracts;
const dsp = @import("dsp");
const Sample = c.Sample;

pub const Options = struct {
    ffmpeg: []const u8 = "ffmpeg",
    ffprobe: []const u8 = "ffprobe",
    /// Proxy size; sources are scaled to fit and letterboxed.
    proxy_width: u32 = 640,
    proxy_height: u32 = 360,
    /// FFmpeg mjpeg quantizer, 2 (best) … 31.
    jpeg_quality: u8 = 5,
    /// Import video proxies. Off gives an audio-only collection.
    video: bool = true,
    /// Index attack and body fragments with the shared extractor.
    describe: bool = true,
};

pub const media_extensions = [_][]const u8{ ".wav", ".mkv", ".mp4", ".mov", ".m4v", ".webm", ".avi", ".mpg", ".mpeg", ".ts", ".mts", ".flv", ".wmv", ".ogv" };

pub fn isMedia(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return false;
    const ext = std.fs.path.extension(name);
    for (media_extensions) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

pub const Stream = struct {
    index: u32,
    time_base: c.collection.TimeBase,
    start_pts: i64,
};

pub const Probe = struct {
    video: ?Stream = null,
    audio: ?Stream = null,
};

pub const Error = error{
    FfprobeFailed,
    FfmpegFailed,
    NoAudioStream,
    BadTimeBase,
    BadFrameList,
    ProxySizeMismatch,
    NotJpeg,
    PtsNotIncreasing,
    OddPcmLength,
};

fn parseTimeBase(s: []const u8) !c.collection.TimeBase {
    const slash = std.mem.indexOfScalar(u8, s, '/') orelse return error.BadTimeBase;
    const num = std.fmt.parseInt(u32, std.mem.trim(u8, s[0..slash], " "), 10) catch return error.BadTimeBase;
    const den = std.fmt.parseInt(u32, std.mem.trim(u8, s[slash + 1 ..], " "), 10) catch return error.BadTimeBase;
    if (num == 0 or den == 0) return error.BadTimeBase;
    return .{ .num = num, .den = den };
}

/// Streams of a media file: the first audio and first video stream
/// (cover art excluded).
pub fn probe(gpa: std.mem.Allocator, io: std.Io, opts: Options, path: []const u8) !Probe {
    const res = try std.process.run(gpa, io, .{ .argv = &.{
        opts.ffprobe,    "-v",                                                                          "error", "-of", "json",
        "-show_entries", "stream=index,codec_type,time_base,start_pts:stream_disposition=attached_pic", path,
    } });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (!res.term.success()) return error.FfprobeFailed;
    const J = struct {
        streams: []const struct {
            index: u32,
            codec_type: []const u8 = "",
            time_base: []const u8 = "",
            start_pts: ?i64 = null,
            disposition: struct { attached_pic: u8 = 0 } = .{},
        } = &.{},
    };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const j = try std.json.parseFromSliceLeaky(J, arena.allocator(), res.stdout, .{ .ignore_unknown_fields = true });
    var out: Probe = .{};
    for (j.streams) |s| {
        const st: Stream = .{ .index = s.index, .time_base = parseTimeBase(s.time_base) catch continue, .start_pts = s.start_pts orelse 0 };
        if (std.mem.eql(u8, s.codec_type, "audio") and out.audio == null) out.audio = st;
        if (std.mem.eql(u8, s.codec_type, "video") and out.video == null and s.disposition.attached_pic == 0) out.video = st;
    }
    return out;
}

/// Rescale a PTS between time bases, rounding to nearest (ties away from 0).
pub fn rescale(pts: i64, from: c.collection.TimeBase, to: c.collection.TimeBase) i64 {
    const n: i128 = @as(i128, pts) * from.num * to.den;
    const d: i128 = @as(i128, from.den) * to.num;
    const q = @divTrunc(n, d);
    const r = @rem(n, d);
    if (2 * @abs(r) >= d) return @intCast(if (n < 0) q - 1 else q + 1);
    return @intCast(q);
}

/// Run a child, streaming its stdout into `w`. Returns bytes written.
fn pipeChild(io: std.Io, argv: []const []const u8, w: *std.Io.Writer) !u64 {
    var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .pipe, .stderr = .inherit });
    defer child.kill(io);
    var buf: [1 << 16]u8 = undefined;
    var r = child.stdout.?.readerStreaming(io, &buf);
    const n = r.interface.streamRemaining(w) catch |err| switch (err) {
        error.ReadFailed => return r.err.?,
        error.WriteFailed => return error.WriteFailed,
    };
    const term = try child.wait(io);
    if (!term.success()) return error.FfmpegFailed;
    return n;
}

pub const FrameLine = struct { pts: i64, size: u32 };

/// Parse FFmpeg's framecrc output: "#tb 0: num/den" and one
/// "stream, dts, pts, duration, size, crc" line per packet.
pub fn parseFrameCrc(arena: std.mem.Allocator, text: []const u8) !struct { time_base: c.collection.TimeBase, frames: []FrameLine } {
    var tb: ?c.collection.TimeBase = null;
    var frames: std.ArrayList(FrameLine) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "#tb 0:")) {
            tb = try parseTimeBase(line["#tb 0:".len..]);
            continue;
        }
        if (line[0] == '#') continue;
        var f = std.mem.splitScalar(u8, line, ',');
        var fields: [5][]const u8 = undefined;
        for (&fields) |*x| x.* = std.mem.trim(u8, f.next() orelse return error.BadFrameList, " ");
        if (!std.mem.eql(u8, fields[0], "0")) continue;
        try frames.append(arena, .{
            .pts = std.fmt.parseInt(i64, fields[2], 10) catch return error.BadFrameList,
            .size = std.fmt.parseInt(u32, fields[4], 10) catch return error.BadFrameList,
        });
    }
    return .{ .time_base = tb orelse return error.BadFrameList, .frames = frames.items };
}

fn hashFile(io: std.Io, dir: std.Io.Dir, path: []const u8) ![32]u8 {
    const f = try dir.openFile(io, path, .{});
    defer f.close(io);
    var buf: [1 << 16]u8 = undefined;
    var r = f.readerStreaming(io, &buf);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    while (true) {
        const chunk = r.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return r.err.?,
        };
        h.update(chunk);
        r.interface.toss(chunk.len);
    }
    return h.finalResult();
}

pub const SourceTiming = struct {
    /// Wall time spent in each stage, nanoseconds.
    hash_ns: u64 = 0,
    audio_ns: u64 = 0,
    describe_ns: u64 = 0,
    video_ns: u64 = 0,
};

pub const Summary = struct {
    sources: usize = 0,
    pcm_samples: Sample = 0,
    frames: usize = 0,
    pack_bytes: u64 = 0,
    attack_fragments: usize = 0,
    body_fragments: usize = 0,
    feature_records: usize = 0,
    timing: SourceTiming = .{},
};

fn elapsedNs(io: std.Io, t0: std.Io.Timestamp) u64 {
    return @intCast(t0.untilNow(io, .awake).nanoseconds);
}

/// Build a collection in `out_path` from every media file directly in
/// `media_path` (see `media_extensions`), sorted by name.
pub fn importDir(gpa: std.mem.Allocator, io: std.Io, media_path: []const u8, out_path: []const u8, opts: Options) !Summary {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();

    var names: std.ArrayList([]const u8) = .empty;
    {
        var media = try cwd.openDir(io, media_path, .{ .iterate = true });
        defer media.close(io);
        var it = media.iterate();
        while (try it.next(io)) |e| {
            if (e.kind != .file and e.kind != .sym_link) continue;
            if (isMedia(e.name)) try names.append(arena, try arena.dupe(u8, e.name));
        }
    }
    std.sort.pdq([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    const paths = try arena.alloc([]const u8, names.items.len);
    for (paths, names.items) |*p, n| p.* = try std.fs.path.join(arena, &.{ media_path, n });
    return importFiles(gpa, io, paths, names.items, out_path, opts);
}

/// Build a collection from explicit files. `names` are the paths recorded
/// in the manifest (relative to the media root).
pub fn importFiles(gpa: std.mem.Allocator, io: std.Io, paths: []const []const u8, names: []const []const u8, out_path: []const u8, opts: Options) !Summary {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, out_path);
    var out = try cwd.openDir(io, out_path, .{});
    defer out.close(io);

    const pcm_file = try out.createFile(io, "audio.pcm", .{});
    defer pcm_file.close(io);
    var pcm_buf: [1 << 16]u8 = undefined;
    var pcm_w = pcm_file.writerStreaming(io, &pcm_buf);
    const pack_file = try out.createFile(io, "frames.pack", .{ .read = true });
    defer pack_file.close(io);
    var pack_buf: [1 << 16]u8 = undefined;
    var pack_w = pack_file.writerStreaming(io, &pack_buf);

    const frag_file = try out.createFile(io, "fragments.jsonl", .{});
    defer frag_file.close(io);
    var frag_buf: [1 << 16]u8 = undefined;
    var frag_w = frag_file.writerStreaming(io, &frag_buf);
    const feat_file = try out.createFile(io, "perception.bin", .{});
    defer feat_file.close(io);
    var feat_buf: [1 << 16]u8 = undefined;
    var feat_w = feat_file.writerStreaming(io, &feat_buf);
    var pcm_scratch: std.Io.Writer.Allocating = .init(gpa);
    defer pcm_scratch.deinit();

    var sum: Summary = .{};
    var sources: std.ArrayList(c.Source) = .empty;
    const crc_name = ".import-frames.crc";
    const crc_path = try std.fs.path.join(arena, &.{ out_path, crc_name });
    defer out.deleteFile(io, crc_name) catch {};
    const scale = try std.fmt.allocPrint(arena, "scale={0d}:{1d}:force_original_aspect_ratio=decrease,pad={0d}:{1d}:(ow-iw)/2:(oh-ih)/2,setsar=1", .{ opts.proxy_width, opts.proxy_height });
    const quality = try std.fmt.allocPrint(arena, "{d}", .{opts.jpeg_quality});

    for (paths, names, 0..) |path, name, i| {
        var t0 = std.Io.Timestamp.now(io, .awake);
        const hash = try hashFile(io, cwd, path);
        sum.timing.hash_ns += elapsedNs(io, t0);
        const pr = try probe(arena, io, opts, path);
        const a = pr.audio orelse return error.NoAudioStream;

        // Audio.
        t0 = std.Io.Timestamp.now(io, .awake);
        const amap = try std.fmt.allocPrint(arena, "0:{d}", .{a.index});
        pcm_scratch.clearRetainingCapacity();
        const pcm_bytes = try pipeChild(io, &.{ opts.ffmpeg, "-nostdin", "-v", "error", "-i", path, "-map", amap, "-vn", "-ac", "1", "-ar", "48000", "-c:a", "pcm_s16le", "-f", "s16le", "pipe:1" }, &pcm_scratch.writer);
        try pcm_w.interface.writeAll(pcm_scratch.written());
        sum.timing.audio_ns += elapsedNs(io, t0);
        if (pcm_bytes % 2 != 0) return error.OddPcmLength;
        const pcm_start = sum.pcm_samples;
        sum.pcm_samples += @intCast(pcm_bytes / 2);

        // Fragments and perceptual features (M3).
        if (opts.describe) {
            t0 = std.Io.Timestamp.now(io, .awake);
            const raw = pcm_scratch.written();
            const samples = try gpa.alloc(i16, raw.len / 2);
            defer gpa.free(samples);
            for (samples, 0..) |*x, k| x.* = std.mem.readInt(i16, raw[k * 2 ..][0..2], .little);
            var desc = try dsp.describeSourceI16(gpa, @intCast(i), hash, samples);
            defer desc.deinit(gpa);
            const base: i64 = @intCast(sum.feature_records);
            for (desc.fragments) |f| {
                var g = f;
                if (g.features_ref >= 0) g.features_ref += base;
                try c.jsonl.write(&frag_w.interface, g);
                if (g.kind == .attack) sum.attack_fragments += 1 else sum.body_fragments += 1;
            }
            try feat_w.interface.writeAll(std.mem.sliceAsBytes(desc.features));
            sum.feature_records += desc.features.len;
            sum.timing.describe_ns += elapsedNs(io, t0);
        }

        var src: c.Source = .{
            .source_id = @intCast(i),
            .group = @intCast(@min(i, 63)),
            .path = name,
            .hash = try std.fmt.allocPrint(arena, "sha256:{s}", .{&c.types.hexDigest(hash)}),
            .pcm_start = pcm_start,
            .pcm_end = sum.pcm_samples,
            .time_base = a.time_base,
            .audio_pts_origin = a.start_pts,
            .video_pts_origin = a.start_pts,
        };

        // Video proxies.
        if (pr.video != null and opts.video) {
            const v = pr.video.?;
            t0 = std.Io.Timestamp.now(io, .awake);
            const vmap = try std.fmt.allocPrint(arena, "0:{d}", .{v.index});
            const tee = try std.fmt.allocPrint(arena, "[f=mjpeg]pipe\\:1|[f=framecrc]{s}", .{crc_path});
            try pack_w.interface.flush();
            const pack_start = try pack_file.length(io);
            const vbytes = try pipeChild(io, &.{
                opts.ffmpeg, "-nostdin",    "-v",               "error", "-copyts", "-i",  path,   "-map",  vmap,   "-an",
                "-fps_mode", "passthrough", "-enc_time_base:v", "demux", "-vf",     scale, "-c:v", "mjpeg", "-q:v", quality,
                "-pix_fmt",  "yuvj420p",    "-f",               "tee",   tee,
            }, &pack_w.interface);
            try pack_w.interface.flush();
            sum.timing.video_ns += elapsedNs(io, t0);

            const crc = try cwd.readFileAlloc(io, crc_path, arena, .limited(1 << 30));
            const list = try parseFrameCrc(arena, crc);
            const frames = try arena.alloc(c.collection.FrameRef, list.frames.len);
            var off = pack_start;
            for (frames, list.frames, 0..) |*f, l, k| {
                if (k > 0 and l.pts <= list.frames[k - 1].pts) return error.PtsNotIncreasing;
                f.* = .{ .pts = l.pts, .byte_offset = off, .byte_len = l.size };
                off += l.size;
            }
            if (off - pack_start != vbytes) return error.BadFrameList;
            // Every range must hold one whole JPEG.
            for (frames) |f| {
                var head: [2]u8 = undefined;
                var tail: [2]u8 = undefined;
                _ = try pack_file.readPositionalAll(io, &head, f.byte_offset);
                _ = try pack_file.readPositionalAll(io, &tail, f.byte_offset + f.byte_len - 2);
                if (!std.mem.eql(u8, &head, &.{ 0xFF, 0xD8 }) or !std.mem.eql(u8, &tail, &.{ 0xFF, 0xD9 })) return error.NotJpeg;
            }
            src.time_base = list.time_base;
            src.audio_pts_origin = rescale(a.start_pts, a.time_base, list.time_base);
            src.video_pts_origin = if (frames.len > 0) frames[0].pts else src.audio_pts_origin;
            src.frames = frames;
            src.proxy_codec = .jpeg;
            src.proxy_width = opts.proxy_width;
            src.proxy_height = opts.proxy_height;
            sum.frames += frames.len;
            sum.pack_bytes += vbytes;
        }
        try sources.append(arena, src);
        sum.sources += 1;
    }
    try pcm_w.interface.flush();
    try pack_w.interface.flush();
    try frag_w.interface.flush();
    try feat_w.interface.flush();

    const manifest: c.Manifest = .{ .sources = sources.items };
    try manifest.validate();
    var doc: std.Io.Writer.Allocating = .init(arena);
    try c.jsonl.writeDocument(&doc.writer, manifest);
    try out.writeFile(io, .{ .sub_path = "manifest.json", .data = doc.written() });
    return sum;
}

test "rescale rounds to nearest" {
    const ms: c.collection.TimeBase = .{ .num = 1, .den = 1000 };
    const k48: c.collection.TimeBase = .{ .num = 1, .den = 48000 };
    try std.testing.expectEqual(@as(i64, 40), rescale(1920, k48, ms));
    try std.testing.expectEqual(@as(i64, 1920), rescale(40, ms, k48));
    try std.testing.expectEqual(@as(i64, 1), rescale(24, k48, ms)); // 0.5 ms rounds up
    try std.testing.expectEqual(@as(i64, -1), rescale(-24, k48, ms));
}

test "framecrc parsing" {
    const text =
        \\#software: Lavf60.16.100
        \\#tb 0: 1/1000
        \\#media_type 0: video
        \\0,        100,        100,       33,     3689, 0xc473aa89, S=1,        8
        \\0,        133,        133,       33,     3829, 0x15e5f5ba, S=1,        8
        \\
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const l = try parseFrameCrc(arena.allocator(), text);
    try std.testing.expectEqual(@as(u32, 1000), l.time_base.den);
    try std.testing.expectEqual(@as(usize, 2), l.frames.len);
    try std.testing.expectEqual(@as(i64, 133), l.frames[1].pts);
    try std.testing.expectEqual(@as(u32, 3829), l.frames[1].size);
}

fn haveFfmpeg(io: std.Io) bool {
    const r = std.process.run(std.testing.allocator, io, .{ .argv = &.{ "ffmpeg", "-version" } }) catch return false;
    std.testing.allocator.free(r.stdout);
    std.testing.allocator.free(r.stderr);
    return r.term.success();
}

test "importing the tiny fixture's containers keeps samples and offsets" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    if (!haveFfmpeg(io)) return error.SkipZigTest;
    const fixture = @import("fixture");
    var fx = try fixture.tiny.generate(gpa);
    defer fx.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const a = fx.arena.allocator();
    const media = try std.fs.path.join(a, &.{ root, "media" });
    try tmp.dir.createDirPath(io, "media");
    // Encode the .mkv containers exactly as `zig build fixtures` does.
    for (fixture.ffmpeg.containers) |ct| {
        const rgb = try std.fmt.allocPrint(a, "{s}.rgb", .{ct.stem});
        const wav = try std.fmt.allocPrint(a, "{s}.wav", .{ct.stem});
        try tmp.dir.writeFile(io, .{ .sub_path = rgb, .data = fx.get(rgb).? });
        try tmp.dir.writeFile(io, .{ .sub_path = wav, .data = fx.get(wav).? });
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, "ffmpeg");
        for (fixture.ffmpeg.args) |arg| {
            if (std.mem.indexOf(u8, arg, "{v_off}")) |at| {
                try argv.append(a, try std.fmt.allocPrint(a, "{s}{s}{s}", .{ arg[0..at], ct.video_offset_s, arg[at + "{v_off}".len ..] }));
            } else if (std.mem.eql(u8, arg, "{a_off}")) {
                try argv.append(a, ct.audio_offset_s);
            } else if (std.mem.eql(u8, arg, "{rgb}")) {
                try argv.append(a, try std.fs.path.join(a, &.{ root, rgb }));
            } else if (std.mem.eql(u8, arg, "{wav}")) {
                try argv.append(a, try std.fs.path.join(a, &.{ root, wav }));
            } else if (std.mem.eql(u8, arg, "{out}")) {
                try argv.append(a, try std.fmt.allocPrint(a, "{s}/{s}.mkv", .{ media, ct.stem }));
            } else try argv.append(a, arg);
        }
        const r = try std.process.run(gpa, io, .{ .argv = argv.items });
        gpa.free(r.stdout);
        gpa.free(r.stderr);
        try std.testing.expect(r.term.success());
    }
    const out = try std.fs.path.join(a, &.{ root, "collection" });
    const sum = try importDir(gpa, io, media, out, .{});
    try std.testing.expectEqual(@as(usize, 2), sum.sources);

    const manifest_json = try tmp.dir.readFileAlloc(io, "collection/manifest.json", a, .unlimited);
    const pcm = try tmp.dir.readFileAlloc(io, "collection/audio.pcm", a, .unlimited);
    const loaded = try c.engine.Loaded.parse(a, manifest_json, pcm, "");
    try loaded.validate();
    const want = try fx.collection();
    for (loaded.manifest.sources, want.manifest.sources) |got, exp| {
        try std.testing.expectEqual(exp.pcm_start, got.pcm_start);
        try std.testing.expectEqual(exp.pcm_end, got.pcm_end);
        try std.testing.expectEqual(exp.audio_pts_origin, got.audio_pts_origin);
        try std.testing.expectEqual(exp.video_pts_origin, got.video_pts_origin);
        try std.testing.expectEqual(exp.time_base, got.time_base);
        try std.testing.expectEqual(exp.frames.len, got.frames.len);
        for (got.frames, exp.frames) |g, e| try std.testing.expectEqual(e.pts, g.pts);
        try std.testing.expectEqual(c.collection.ProxyCodec.jpeg, got.proxy_codec);
        try std.testing.expectEqual(@as(u32, 640), got.proxy_width);
    }
    // PCM is bit-exact with the canonical WAVs.
    try std.testing.expectEqualSlices(i16, want.pcm, loaded.pcm);

    // M3: every src0 kick and hat is indexed as an attack at its edge, and
    // a second import gives byte-identical fragments and features.
    const frags = try tmp.dir.readFileAlloc(io, "collection/fragments.jsonl", a, .unlimited);
    const feats = try tmp.dir.readFileAlloc(io, "collection/perception.bin", a, .unlimited);
    try std.testing.expect(sum.attack_fragments > 0 and sum.body_fragments > 0);
    try std.testing.expectEqual(sum.feature_records * @sizeOf(dsp.body.Features), feats.len);
    const with_frags = try c.engine.Loaded.parse(a, manifest_json, pcm, frags);
    try with_frags.validate();
    for ([_]Sample{ 4800, 14400, 24000, 33600 }) |edge| {
        const found = for (with_frags.fragments) |f| {
            if (f.source_id == 0 and f.kind == .attack and f.source_sample == edge) break true;
        } else false;
        try std.testing.expect(found);
    }
    for (with_frags.fragments) |f| {
        try std.testing.expect(f.features_ref >= 0 and @as(usize, @intCast(f.features_ref)) < sum.feature_records);
    }
    const out2 = try std.fs.path.join(a, &.{ root, "collection2" });
    _ = try importDir(gpa, io, media, out2, .{ .video = false });
    const frags2 = try tmp.dir.readFileAlloc(io, "collection2/fragments.jsonl", a, .unlimited);
    const feats2 = try tmp.dir.readFileAlloc(io, "collection2/perception.bin", a, .unlimited);
    try std.testing.expectEqualStrings(frags, frags2);
    try std.testing.expectEqualSlices(u8, feats, feats2);
}
