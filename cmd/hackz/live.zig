//! `hackz live`: the instrument on a real device (M6).
//!
//! Threads: the device's I/O thread runs the engine callback; a worker
//! answers attack and body jobs; a writer streams trace.jsonl and the
//! input/output WAVs; the main thread shows video and a status line.
//!
//! On exit (duration reached, Ctrl-C, window closed or Escape) it writes
//! report.json and summary.txt with the testkit/live.md measurements
//! taken automatically: callback wall time, device overloads (underruns),
//! late attacks, the device configuration and an estimate of the analog
//! round trip from the latencies the devices report.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("contracts");
const audio = @import("audio");
const video = @import("video");
const build_options = @import("build_options");
const collection_dir = @import("collection_dir.zig");
const wav = @import("wav.zig");
const replay = @import("replay.zig");
const ca = audio.coreaudio;
const live = audio.live;
const search = @import("search");
const Sample = c.Sample;
const Status = c.run_report.Status;

pub const DeviceKind = enum { auto, coreaudio, fake };
pub const Stress = enum { none, @"rapid-cuts" };

pub const Options = struct {
    collection_dir: []const u8 = "",
    out_dir: ?[]const u8 = null,
    device: DeviceKind = .auto,
    /// Device id, UID or name substring; null is the system default.
    input: ?[]const u8 = null,
    output: ?[]const u8 = null,
    input_channel: u32 = 0,
    buffer: u32 = 64,
    /// Seconds; 0 runs until Ctrl-C, Escape or the window is closed.
    duration: f64 = 0,
    stress: Stress = .none,
    input_file: ?[]const u8 = null,
    /// Borrow proxy frames from another collection (see replay).
    proxies: ?[]const u8 = null,
    /// Stall video decoding for `len` seconds starting at `at` seconds.
    stall_video: ?struct { at: f64, len: f64 } = null,
    video: bool = true,
    record: bool = true,
    list_devices: bool = false,
    /// Speaker echo guard, dB of the output peak below which mic blocks
    /// are ignored. Null: on at -12 dB for built-in speakers, else off.
    feedback_guard_db: ?f32 = null,
    feedback_guard_off: bool = false,
    seed: u64 = 0x5C4A_4B1E_0000_0006,
    settings: c.engine.Settings = .{},
    /// Print a status line every this many seconds (0: never).
    status_every: f64 = 2,
};

pub const usage =
    \\  live   <collection> [options]                     real-time instrument (M6)
    \\           --list-devices            print audio devices and exit
    \\           --input <id|uid|name>     microphone (default: system input)
    \\           --output <id|uid|name>    headphones (default: system output)
    \\           --input-channel <n>       input channel, from 0 (default 0)
    \\           --buffer <frames>         device buffer (default 64)
    \\           --duration <s>            stop after s seconds (default: Ctrl-C/Esc)
    \\           --stress rapid-cuts       generated hits every 50-150 ms instead of the mic
    \\           --input-file <wav>        play a WAV performance instead of the mic
    \\           --proxies <collection>    borrow proxy frames (matched by source hash)
    \\           --stall-video <at>:<len>  stall video decoding (seconds), e.g. 600:2
    \\           --no-video --no-record    no window; no in.wav/out.wav
    \\           --device fake             wall-clock fake device (CI, no audio hardware)
    \\           --gate <lin> --gain <lin> --continuity <0..1>
    \\           --mode beats|scramble|units|ideal  how sound is picked (default beats:
    \\                                     the original's way, whole sixteenth notes)
    \\           --feedback-guard <dB>|off ignore mic blocks quieter than the output peak
    \\                                     minus dB (default -12 on built-in speakers)
    \\           --out <run-dir>           default runs/live-<unix time>
    \\
;

var stop_requested: std.atomic.Value(bool) = .init(false);

fn onSigint(_: std.posix.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
}

fn installSigint() void {
    if (builtin.os.tag == .windows) return;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSigint },
        .mask = std.posix.sigemptyset(),
        // A second Ctrl-C kills the process the usual way.
        .flags = std.posix.SA.RESETHAND,
    };
    std.posix.sigaction(.INT, &act, null);
}

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn dbfs(x: f64) f64 {
    return if (x <= 0) -200 else 20 * @log10(x);
}

// -- device listing ------------------------------------------------------

pub fn listDevices(gpa: std.mem.Allocator, out: *std.Io.Writer) !u8 {
    if (!ca.supported) {
        try out.writeAll("No Core Audio on this platform. `--device fake` runs on a wall-clock fake device.\n");
        return 0;
    }
    const devices = ca.listDevices(gpa) catch |err| return caFail(out, "listing devices", err);
    defer gpa.free(devices);
    try out.writeAll("  id  in out    rate  buffer (min-max)  transport     name  [uid]\n");
    for (devices) |*d| {
        const mark: []const u8 = if (d.default_input and d.default_output) " (default in+out)" else if (d.default_input) " (default in)" else if (d.default_output) " (default out)" else "";
        try out.print("{d:>4} {d:>3} {d:>3} {d:>7.0}  {d:>4} ({d}-{d})  {s:<12}  {s}{s}  [{s}]\n", .{ d.id, d.inputs, d.outputs, d.rate, d.buffer_frames, d.buffer_min, d.buffer_max, d.transportName(), d.name(), mark, d.uid() });
    }
    try out.writeAll("\nPick with --input / --output by id, uid or part of the name. Wired headphones and a\n" ++
        "built-in or USB mic work; Bluetooth headphones add 100+ ms and fail the latency target.\n");
    return 0;
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    for (0..hay.len - needle.len + 1) |i| if (std.ascii.eqlIgnoreCase(hay[i..][0..needle.len], needle)) return true;
    return false;
}

fn caFail(out: *std.Io.Writer, what: []const u8, err: anyerror) !u8 {
    var buf: [128]u8 = undefined;
    try out.print("Core Audio failed while {s}: {s}", .{ what, @errorName(err) });
    if (err == error.CoreAudio) try out.print(" ({s})", .{ca.lastError(&buf)});
    if (err == error.SampleRateMismatch) try out.print(": {s} runs at {d:.0} Hz and would not switch to 48000 Hz. Bluetooth headsets drop to 16-24 kHz while their microphone is in use; pick another --input (e.g. BuiltInMicrophoneDevice)", .{ ca.mismatch.device[0..ca.mismatch.len], ca.mismatch.rate });
    try out.writeAll("\n");
    return 1;
}

// -- trace writer --------------------------------------------------------

const WavStream = struct {
    file: std.Io.File,
    w: std.Io.File.Writer,
    buf: [1 << 16]u8 = undefined,
    samples: u64 = 0,

    fn create(self: *WavStream, io: std.Io, dir: std.Io.Dir, name: []const u8) !void {
        self.file = try dir.createFile(io, name, .{});
        self.w = self.file.writerStreaming(io, &self.buf);
        try self.w.interface.writeAll(&header(0));
    }

    fn header(samples: u64) [44]u8 {
        var h: [44]u8 = undefined;
        const data_len: u32 = @intCast(@min(samples * 2, std.math.maxInt(u32) - 36));
        @memcpy(h[0..4], "RIFF");
        std.mem.writeInt(u32, h[4..8], 36 + data_len, .little);
        @memcpy(h[8..16], "WAVEfmt ");
        std.mem.writeInt(u32, h[16..20], 16, .little);
        std.mem.writeInt(u16, h[20..22], 1, .little);
        std.mem.writeInt(u16, h[22..24], 1, .little);
        std.mem.writeInt(u32, h[24..28], c.sample_rate, .little);
        std.mem.writeInt(u32, h[28..32], c.sample_rate * 2, .little);
        std.mem.writeInt(u16, h[32..34], 2, .little);
        std.mem.writeInt(u16, h[34..36], 16, .little);
        @memcpy(h[36..40], "data");
        std.mem.writeInt(u32, h[40..44], data_len, .little);
        return h;
    }

    fn write(self: *WavStream, xs: []const f32) !void {
        for (xs) |x| try self.w.interface.writeInt(i16, wav.toI16(x), .little);
        self.samples += xs.len;
    }

    fn finish(self: *WavStream, io: std.Io) !void {
        try self.w.interface.flush();
        try self.file.writePositionalAll(io, &header(self.samples), 0);
        self.file.close(io);
    }
};

const TraceWriter = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    rt: *live.Runtime,
    worker_records: *live.RecordRing,
    trace_file: std.Io.File,
    trace_w: std.Io.File.Writer,
    trace_buf: [1 << 16]u8 = undefined,
    in_wav: ?WavStream = null,
    out_wav: ?WavStream = null,
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    /// Every render event, for the report.
    events: std.ArrayList(c.RenderEvent) = .empty,
    records: u64 = 0,
    /// Audio blocks that skipped ahead of the previous one (device gaps).
    audio_gaps: u64 = 0,
    next_audio: Sample = 0,
    failed: ?anyerror = null,

    fn loop(self: *TraceWriter) void {
        while (true) {
            const stopping = self.stop.load(.acquire);
            const n = self.drain() catch |err| {
                self.failed = err;
                // Keep emptying the rings so the callback never sees them full.
                while (self.rt.records.pop()) |_| {}
                while (self.worker_records.pop()) |_| {}
                while (self.rt.audio.pop()) |_| {}
                if (stopping) return;
                std.Io.sleep(self.io, .fromMilliseconds(20), .awake) catch {};
                continue;
            };
            if (stopping and n == 0) return;
            if (n == 0) std.Io.sleep(self.io, .fromMilliseconds(20), .awake) catch {};
        }
    }

    fn drain(self: *TraceWriter) !usize {
        var n: usize = 0;
        const w = &self.trace_w.interface;
        while (self.rt.records.pop()) |r| : (n += 1) {
            switch (r.payload) {
                .render => |e| try self.events.append(self.gpa, e),
                else => {},
            }
            switch (r.payload) {
                inline else => |p| try c.jsonl.write(w, p),
            }
            self.records += 1;
        }
        while (self.worker_records.pop()) |r| : (n += 1) {
            switch (r.payload) {
                inline else => |p| try c.jsonl.write(w, p),
            }
            self.records += 1;
        }
        while (self.rt.audio.pop()) |b| : (n += 1) {
            if (b.start != self.next_audio) self.audio_gaps += 1;
            self.next_audio = b.start + c.block_frames;
            if (self.in_wav) |*s| try s.write(&b.in);
            if (self.out_wav) |*s| try s.write(&b.out);
        }
        return n;
    }

    fn finish(self: *TraceWriter) !void {
        try self.trace_w.interface.flush();
        self.trace_file.close(self.io);
        if (self.in_wav) |*s| try s.finish(self.io);
        if (self.out_wav) |*s| try s.finish(self.io);
    }
};

// -- video ---------------------------------------------------------------

const RefreshLine = struct { output_sample: Sample, source_id: i64, frame_index: i64, held: bool };

const Video = struct {
    gpa: std.mem.Allocator,
    loaded: *const c.engine.Loaded,
    follower: video.follow.Follower,
    decoder: ?video.pack.FrameDecoder = null,
    rgb: []u8 = &.{},
    dims: video.pack.Dims = .{ .width = 0, .height = 0 },
    window: ?video.window.Window = null,
    window_error: ?anyerror = null,
    shown: video.player.Key = .black,
    log: std.ArrayList(RefreshLine) = .empty,
    decode_timing: live.Histogram = .{},
    refreshes: u64 = 0,
    decodes: u64 = 0,
    decode_errors: u64 = 0,
    /// Refreshes that kept an older frame because decoding was stalled.
    held: u64 = 0,
    /// Refreshes that started more than one refresh period late.
    late_refreshes: u64 = 0,
    stall_recovered: ?struct { at_sample: Sample, target: video.player.Key, shown: video.player.Key } = null,
    was_stalled: bool = false,

    fn init(gpa: std.mem.Allocator, loaded: *const c.engine.Loaded, want_window: bool) Video {
        var v: Video = .{ .gpa = gpa, .loaded = loaded, .follower = .init(loaded.manifest, .{}) };
        const dims = video.pack.collectionDims(loaded.manifest, loaded.frames) catch return v;
        v.dims = dims;
        v.decoder = video.pack.FrameDecoder.init(gpa, dims) catch return v;
        v.rgb = gpa.alloc(u8, dims.rgbBytes()) catch {
            v.decoder = null;
            return v;
        };
        if (want_window and video.window.supported) {
            v.window = video.window.Window.open(gpa, "hackz live", dims.width, dims.height) catch |err| blk: {
                v.window_error = err;
                break :blk null;
            };
        }
        return v;
    }

    fn hasVideo(v: *const Video) bool {
        return v.decoder != null;
    }

    fn refresh(v: *Video, io: std.Io, t: Sample, stalled: bool) void {
        v.refreshes += 1;
        const choice = v.follower.choose(t);
        var held = false;
        if (!std.meta.eql(choice.key, v.shown)) {
            if (stalled) {
                held = true;
                v.held += 1;
            } else if (v.show(io, choice.key)) {
                v.shown = choice.key;
            } else held = true;
        }
        if (v.was_stalled and !stalled and v.stall_recovered == null) {
            v.stall_recovered = .{ .at_sample = t, .target = choice.key, .shown = v.shown };
        }
        v.was_stalled = stalled;
        const k = v.shown;
        v.log.append(v.gpa, .{
            .output_sample = t,
            .source_id = if (k.isBlack()) -1 else @intCast(v.loaded.manifest.sources[k.source_index].source_id),
            .frame_index = if (k.isBlack()) -1 else @intCast(k.frame_index),
            .held = held,
        }) catch {};
    }

    fn show(v: *Video, io: std.Io, key: video.player.Key) bool {
        const dec = &(v.decoder orelse return false);
        if (key.isBlack()) {
            if (v.window) |*w| w.show(null);
            return true;
        }
        const src = v.loaded.manifest.sources[key.source_index];
        const begin = nowNs(io);
        const bytes = video.pack.frameBytes(v.loaded.frames, src.frames[key.frame_index]) catch {
            v.decode_errors += 1;
            return false;
        };
        dec.decode(bytes, v.rgb) catch {
            v.decode_errors += 1;
            return false;
        };
        v.decodes += 1;
        v.decode_timing.add(@intCast(nowNs(io) - begin));
        if (v.window) |*w| w.show(v.rgb);
        return true;
    }

    fn deinit(v: *Video) void {
        if (v.window) |*w| w.close();
        if (v.decoder) |*d| d.deinit();
        if (v.rgb.len > 0) v.gpa.free(v.rgb);
        v.log.deinit(v.gpa);
    }
};

// -- run -----------------------------------------------------------------

const Device = union(enum) {
    fake: *live.FakeDevice,
    coreaudio: *ca.Session,
};

pub fn run(gpa: std.mem.Allocator, io: std.Io, opts: Options, out: *std.Io.Writer) !u8 {
    if (opts.list_devices) return listDevices(gpa, out);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();

    const kind: DeviceKind = switch (opts.device) {
        .auto => if (ca.supported) .coreaudio else .fake,
        else => |k| k,
    };
    if (kind == .coreaudio and !ca.supported) {
        try out.writeAll("Core Audio is macOS only; use --device fake here.\n");
        return 2;
    }

    // Collection and engine.
    const loaded = try a.create(c.engine.Loaded);
    loaded.* = collection_dir.load(a, io, opts.collection_dir) catch |err| {
        try out.print("cannot load collection {s}: {s}\n", .{ opts.collection_dir, @errorName(err) });
        return 1;
    };
    if (opts.proxies) |donor| _ = replay.borrowProxies(a, io, loaded, donor) catch |err| {
        try out.print("cannot borrow proxies from {s}: {s}\n", .{ donor, @errorName(err) });
        return 1;
    };
    const ctx: c.engine.Context = .{ .collection = loaded, .settings = opts.settings };
    const engine = try a.create(audio.Engine);
    engine.* = try audio.Engine.init(gpa, &ctx);
    defer engine.deinit(gpa);

    const out_dir_path = opts.out_dir orelse try std.fmt.allocPrint(a, "runs/live-{d}", .{@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s)});
    try cwd.createDirPath(io, out_dir_path);
    var out_dir = try cwd.openDir(io, out_dir_path, .{});
    defer out_dir.close(io);

    var inputs: std.ArrayList(c.run_report.InputHash) = .empty;
    {
        var d = try cwd.openDir(io, opts.collection_dir, .{});
        defer d.close(io);
        try inputs.append(a, .{ .path = try std.fs.path.join(a, &.{ opts.collection_dir, "manifest.json" }), .hash = try replay.hashHex(a, try d.readFileAlloc(io, "manifest.json", a, .limited(1 << 30))) });
    }

    // Runtime and input source.
    const rt = try live.Runtime.init(gpa, io, engine);
    defer rt.deinit(gpa);
    rt.record_audio = opts.record;
    if (opts.input_file) |path| {
        const bytes = try cwd.readFileAlloc(io, path, a, .limited(1 << 32));
        try inputs.append(a, .{ .path = path, .hash = try replay.hashHex(a, bytes) });
        rt.input = .{ .file = try wav.decode(a, bytes) };
    } else if (opts.stress == .@"rapid-cuts") {
        var starts: std.ArrayList(usize) = .empty;
        var room: std.ArrayList(usize) = .empty;
        for (loaded.fragments) |f| {
            if (f.kind != .attack) continue;
            const s = loaded.manifest.source(f.source_id) orelse continue;
            const left = s.len() - f.source_sample;
            if (left < 2400) continue;
            try starts.append(a, @intCast(s.pcm_start + f.source_sample));
            try room.append(a, @intCast(left));
        }
        rt.input = .{ .stress = .init(loaded.pcm, starts.items, room.items, opts.seed) };
    }

    // Mode.beats: the callback does everything; the worker idles.
    var beats_index: ?audio.beats.Index = null;
    defer if (beats_index) |*bi| bi.deinit(gpa);
    if (opts.settings.mode == .beats) {
        beats_index = try audio.beats.Index.build(gpa, loaded);
        const bi = &beats_index.?;
        if (bi.reps.len == 0) {
            try out.writeAll("--mode beats found nothing audible to cut into units in this collection\n");
            return 64;
        }
        try out.print("beats: {d:.1} BPM, {d} sixteenth-long units of {d:.0} ms (8 start offsets per sixteenth), {d} distinct sounds\n", .{ bi.bpm, bi.units.len, @as(f64, @floatFromInt(bi.slice_len)) / 48.0, bi.reps.len });
        const p = try a.create(audio.beats.Player);
        p.* = .init(bi, loaded.manifest.sources, opts.settings);
        rt.beats = p;
    }

    // Mode.ideal: frames go to the ideal matcher, not the engine's core.
    var ideal_col: ?search.Collection = null;
    defer if (ideal_col) |*col| col.deinit(gpa);
    var ideal_live: ?*audio.ideal.Live = null;
    if (opts.settings.mode == .ideal) {
        const has_body = for (loaded.fragments) |f| {
            if (f.kind == .body and f.features_ref >= 0) break true;
        } else false;
        if (!has_body) {
            try out.writeAll("--mode ideal needs a collection indexed with descriptors (hackz index without --no-describe)\n");
            return 64;
        }
        ideal_col = try search.Collection.build(gpa, loaded.fragments, loaded.manifest.sources);
        const l = try a.create(audio.ideal.Live);
        l.* = .{ .matcher = .{ .col = &ideal_col.?, .loaded = loaded }, .output_gain = opts.settings.output_gain };
        ideal_live = l;
        rt.ideal = l;
    }

    // Worker.
    const worker_records = try a.create(live.RecordRing);
    worker_records.* = .{};
    var worker: live.Worker = .{
        .core = &engine.core,
        .bank = &engine.bank,
        .active = opts.settings.active_groups,
        .index = if (engine.indexed) |ix| ix.attack_index else null,
        .body = engine.opts.body,
        .records = worker_records,
        .ideal = ideal_live,
        .io = io,
        .callbacks_seen = &rt.callbacks_seen,
    };

    // Writer.
    const writer = try a.create(TraceWriter);
    writer.* = .{ .gpa = gpa, .io = io, .rt = rt, .worker_records = worker_records, .trace_file = try out_dir.createFile(io, "trace.jsonl", .{}), .trace_w = undefined };
    writer.trace_w = writer.trace_file.writerStreaming(io, &writer.trace_buf);
    defer writer.events.deinit(gpa);
    if (opts.record) {
        writer.in_wav = .{ .file = undefined, .w = undefined };
        try writer.in_wav.?.create(io, out_dir, "in.wav");
        writer.out_wav = .{ .file = undefined, .w = undefined };
        try writer.out_wav.?.create(io, out_dir, "out.wav");
    }

    // Device.
    var device: Device = undefined;
    var devices: []ca.Device = &.{};
    defer if (devices.len > 0) gpa.free(devices);
    switch (kind) {
        .fake => {
            const f = try a.create(live.FakeDevice);
            f.* = .{ .rt = rt };
            device = .{ .fake = f };
        },
        .coreaudio => {
            devices = ca.listDevices(gpa) catch |err| return caFail(out, "listing devices", err);
            const in_dev = ca.findDevice(devices, opts.input, true) catch {
                try out.print("no input device matches \"{s}\" (see hackz live --list-devices)\n", .{opts.input orelse "system default"});
                return 64;
            };
            const out_dev = ca.findDevice(devices, opts.output, false) catch {
                try out.print("no output device matches \"{s}\" (see hackz live --list-devices)\n", .{opts.output orelse "system default"});
                return 64;
            };
            const s = ca.Session.open(gpa, rt, .{ .input = in_dev, .output = out_dev, .input_channel = opts.input_channel, .buffer_frames = opts.buffer }) catch |err| return caFail(out, "opening the devices", err);
            device = .{ .coreaudio = s };
            const speakers = out_dev.transport == ca.fourcc("bltn") and containsIgnoreCase(out_dev.name(), "speaker");
            if (!opts.feedback_guard_off and rt.input == .device) {
                if (opts.feedback_guard_db) |db| {
                    rt.feedback_guard = std.math.pow(f32, 10, db / 20);
                } else if (speakers) rt.feedback_guard = std.math.pow(f32, 10, -12.0 / 20.0);
            }
        },
        .auto => unreachable,
    }
    defer switch (device) {
        .coreaudio => |s| s.close(gpa),
        .fake => {},
    };

    var vid = Video.init(gpa, loaded, opts.video);
    defer vid.deinit();

    // Header.
    try printHeader(out, opts, kind, device, &vid, out_dir_path);
    try out.flush();

    installSigint();
    try worker.start();
    writer.thread = try std.Thread.spawn(.{}, TraceWriter.loop, .{writer});
    const started = nowNs(io);
    var start_failed = false;
    switch (device) {
        .fake => |f| try f.start(),
        .coreaudio => |s| s.start() catch |err| {
            start_failed = true;
            _ = try caFail(out, "starting the devices", err);
        },
    }

    // Main loop: video refreshes and the status line.
    const refresh_ns: i96 = 16_666_667;
    var next_refresh = started;
    var next_status = started + @as(i96, @intFromFloat(opts.status_every * 1e9));
    var stopped_by: []const u8 = "duration";
    var stall_snapshot: ?StallSnapshot = null;
    var stall_result: ?StallSnapshot = null;
    if (start_failed) stopped_by = "the device failed to start";
    while (!start_failed) {
        const now = nowNs(io);
        const elapsed_s = @as(f64, @floatFromInt(now - started)) / 1e9;
        if (stop_requested.load(.acquire)) {
            stopped_by = "Ctrl-C";
            break;
        }
        if (opts.duration > 0 and elapsed_s >= opts.duration) break;
        if (vid.window) |*w| if (!w.pump()) {
            stopped_by = "window closed";
            break;
        };

        // Where playback is: the newest rendered sample, advanced by the
        // time since it was rendered, minus what is still in the output path.
        const delay: i64 = switch (device) {
            .fake => 0,
            .coreaudio => |s| s.outputDelayFrames(),
        };
        const end = rt.rendered_end.load(.acquire);
        const since_ns = @max(0, @as(i64, @intCast(now)) - rt.rendered_ns.load(.acquire));
        const t: Sample = @max(0, @min(end, end + @divFloor(since_ns * 48, 1_000_000)) - delay);

        while (rt.events.pop()) |e| vid.follower.add(e);
        var stalled = false;
        if (opts.stall_video) |st| {
            stalled = elapsed_s >= st.at and elapsed_s < st.at + st.len;
            if (stalled and stall_snapshot == null) stall_snapshot = .take(rt, device, t);
            if (!stalled and stall_snapshot != null and stall_result == null) {
                var r = stall_snapshot.?;
                r.end_sample = t;
                r.overloads = deviceOverloads(device) - r.overloads;
                r.starved = deviceStarved(device) - r.starved;
                stall_result = r;
            }
        }
        if (vid.hasVideo() and now >= next_refresh) {
            if (now - next_refresh > refresh_ns) {
                vid.late_refreshes += 1;
                next_refresh = now;
            }
            next_refresh += refresh_ns;
            vid.refresh(io, t, stalled);
        }
        if (opts.status_every > 0 and now >= next_status) {
            next_status += @intFromFloat(opts.status_every * 1e9);
            try printStatus(out, rt, device, elapsed_s);
            try out.flush();
        }
        const wake = if (vid.hasVideo()) @min(next_refresh, next_status) else next_status;
        const wait = @max(@as(i96, 1_000_000), @min(wake - nowNs(io), 20_000_000));
        std.Io.sleep(io, .fromNanoseconds(wait), .awake) catch {};
    }
    const ran_s = @as(f64, @floatFromInt(nowNs(io) - started)) / 1e9;

    // Stop in dependency order: device, worker, writer.
    switch (device) {
        .fake => |f| f.join(),
        .coreaudio => |s| s.stop(),
    }
    worker.join();
    writer.stop.store(true, .release);
    if (writer.thread) |th| th.join();
    try writer.finish();
    while (rt.events.pop()) |_| {}

    try out.print("\nstopped ({s}) after {d:.1} s; writing {s}/report.json\n\n", .{ stopped_by, ran_s, out_dir_path });
    try out.flush();
    return report(a, io, out_dir, out_dir_path, out, .{
        .opts = opts,
        .kind = kind,
        .device = device,
        .rt = rt,
        .worker = &worker,
        .writer = writer,
        .vid = &vid,
        .ran_s = ran_s,
        .stopped_by = stopped_by,
        .stall = stall_result,
        .inputs = inputs.items,
    });
}

const StallSnapshot = struct {
    start_sample: Sample,
    end_sample: Sample = 0,
    overloads: u64,
    starved: u64,

    fn take(_: *live.Runtime, device: Device, t: Sample) StallSnapshot {
        return .{ .start_sample = t, .overloads = deviceOverloads(device), .starved = deviceStarved(device) };
    }
};

fn deviceOverloads(device: Device) u64 {
    return switch (device) {
        .fake => |f| f.late.load(.monotonic),
        .coreaudio => |s| s.counters.overloads.load(.monotonic),
    };
}

fn deviceStarved(device: Device) u64 {
    return switch (device) {
        .fake => 0,
        .coreaudio => |s| s.counters.starved_blocks.load(.monotonic),
    };
}

fn printHeader(out: *std.Io.Writer, opts: Options, kind: DeviceKind, device: Device, vid: *const Video, dir: []const u8) !void {
    try out.print("hackz live {s} ({s})  collection {s}\n", .{ build_options.version, build_options.commit, opts.collection_dir });
    switch (device) {
        .fake => try out.writeAll("device: fake (wall-clock paced, no audio hardware)\n"),
        .coreaudio => |s| {
            try out.print("input:  {s} [{d}] ch {d}, {s}, {d:.0} Hz, buffer {d}, latency {d} + stream {d} + safety {d} frames\n", .{ s.input.device.name(), s.input.device.id, opts.input_channel, s.input.device.transportName(), s.input.rate, s.input.buffer_frames, s.input.latency, s.input.stream_latency, s.input.safety });
            try out.print("output: {s} [{d}] {d} ch, {s}, {d:.0} Hz, buffer {d}, latency {d} + stream {d} + safety {d} frames\n", .{ s.output.device.name(), s.output.device.id, s.output.channels, s.output.device.transportName(), s.output.rate, s.output.buffer_frames, s.output.latency, s.output.stream_latency, s.output.safety });
            try out.print("mode:   {s}; estimated attack latency {d:.1} ms (analog in to analog out)\n", .{ if (s.duplex) "duplex (one device)" else "two devices (input ring)", s.roundTripFrames(@intCast(c.schedule_offset)) / 48.0 });
            if (s.rt.feedback_guard) |k| try out.print("feedback guard: on at {d:.0} dB (mic quieter than the speakers' echo is ignored; --feedback-guard off disables)\n", .{dbfs(k)});
            if (s.output.device.isBluetooth() or s.input.device.isBluetooth()) try out.writeAll("WARNING: a Bluetooth device is in the path; expect 100+ ms. Use wired headphones.\n");
        },
    }
    _ = kind;
    const src: []const u8 = if (opts.input_file) |p| p else switch (opts.stress) {
        .@"rapid-cuts" => "stress rapid-cuts (generated hits, mic ignored)",
        .none => "microphone",
    };
    try out.print("input source: {s}\nmode: {s}{s}\n", .{ src, @tagName(opts.settings.mode), switch (opts.settings.mode) {
        .ideal => " (each 10 ms of input plays 10 ms + 8 ms later)",
        .beats => " (each sixteenth-note slice of input is answered one slice later by the source sixteenth that sounds most like it)",
        else => "",
    } });
    if (vid.window != null) {
        try out.print("video: window {d}x{d} (Esc or close it to stop)\n", .{ vid.dims.width, vid.dims.height });
    } else if (vid.hasVideo()) {
        try out.print("video: headless{s}\n", .{if (vid.window_error) |_| " (window failed to open)" else ""});
    } else try out.writeAll("video: none (collection has no frames)\n");
    try out.print("run dir: {s}\n", .{dir});
    if (opts.duration > 0) try out.print("running for {d:.0} s; Ctrl-C stops early\n\n", .{opts.duration}) else try out.writeAll("running; Ctrl-C (or Esc in the window) stops and writes the report\n\n");
}

fn printStatus(out: *std.Io.Writer, rt: *live.Runtime, device: Device, elapsed: f64) !void {
    const max_ns = rt.status.max_ns.swap(0, .monotonic);
    const peak: f32 = @bitCast(rt.status.input_peak_bits.swap(0, .monotonic));
    try out.print("{d:>6.0} s  callbacks {d}  slowest {d:.0} us  over 0.4 ms {d}  underruns {d}  onsets {d}  input peak {d:.0} dBFS\n", .{
        elapsed,
        rt.callbacks_seen.load(.monotonic),
        @as(f64, @floatFromInt(max_ns)) / 1000.0,
        rt.status.slow.load(.monotonic),
        deviceOverloads(device),
        rt.status.onsets.load(.monotonic),
        dbfs(peak),
    });
}

// -- report --------------------------------------------------------------

const Ctx = struct {
    opts: Options,
    kind: DeviceKind,
    device: Device,
    rt: *live.Runtime,
    worker: *live.Worker,
    writer: *TraceWriter,
    vid: *Video,
    ran_s: f64,
    stopped_by: []const u8,
    stall: ?StallSnapshot,
    inputs: []const c.run_report.InputHash,
};

const Checks = std.ArrayList(c.run_report.Check);

fn add(a: std.mem.Allocator, checks: *Checks, name: []const u8, status: Status, comptime fmt: []const u8, args: anytype) !void {
    try checks.append(a, .{ .name = name, .status = status, .detail = try std.fmt.allocPrint(a, fmt, args) });
}

fn pct(a: std.mem.Allocator, name: []const u8, clk: c.run_report.Clock, p: live.Percentiles) !c.run_report.Percentiles {
    return .{ .name = try a.dupe(u8, name), .clock = clk, .count = p.count, .p50 = p.p50, .p95 = p.p95, .p99 = p.p99, .max = p.max };
}

/// Raw numbers behind the report, for diagnosis (live.json).
const Raw = struct {
    ran_s: f64,
    stopped_by: []const u8,
    device: []const u8,
    input_source: []const u8,
    duplex: ?bool = null,
    input_device: ?[]const u8 = null,
    output_device: ?[]const u8 = null,
    input_transport: ?[]const u8 = null,
    output_transport: ?[]const u8 = null,
    sample_rate: [2]f64 = .{ 0, 0 },
    buffer_frames: [2]u32 = .{ 0, 0 },
    latency_frames: [2]u32 = .{ 0, 0 },
    stream_latency_frames: [2]u32 = .{ 0, 0 },
    safety_frames: [2]u32 = .{ 0, 0 },
    io_frames_min: u32 = 0,
    io_frames_max: u32 = 0,
    effective_output_rate: f64 = 0,
    estimated_latency_ms: ?f64 = null,
    mean_ring_fill_frames: f64 = 0,
    callbacks: u64,
    io_cycles: u64 = 0,
    callbacks_over_400us: u64,
    callback_ns: live.Percentiles,
    io_cycle_ns: ?live.Percentiles = null,
    overloads: u64,
    discontinuities: u64 = 0,
    startup_discontinuities: u64 = 0,
    startup_flushed_samples: u64 = 0,
    drift_ppm: f64 = 0,
    starved_blocks: u64 = 0,
    drift_dropped_samples: u64 = 0,
    ring_overflow_samples: u64 = 0,
    gap_blocks: u64,
    input_peak_dbfs: f64,
    input_rms_dbfs: f64,
    input_clipped_samples: u64,
    output_peak_dbfs: f64,
    core: audio.core.Stats,
    worker_attacks: u64,
    worker_bodies: u64,
    worker_decisions_dropped: u64,
    trace_records: u64,
    records_dropped: u64,
    worker_records_dropped: u64,
    events_dropped: u64,
    audio_dropped: u64,
    recorder_overflow: u64,
    audio_gaps_in_recording: u64,
    attacks: u64,
    late_attacks: u64,
    attack_fallbacks: u64,
    late_bodies: u64,
    stale_played: u64,
    misplaced_attacks: u64,
    video_refreshes: u64,
    video_decodes: u64,
    video_decode_errors: u64,
    video_held: u64,
    video_late_refreshes: u64,
    video_decode_ns: live.Percentiles,
    stress_hits: u64 = 0,
};

fn report(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, dir_path: []const u8, out: *std.Io.Writer, x: Ctx) !u8 {
    var checks: Checks = .empty;
    var pcts: std.ArrayList(c.run_report.Percentiles) = .empty;
    var misses: c.run_report.Misses = .{};
    const rt = x.rt;
    const core = rt.engine.core.stats;
    const real = x.kind == .coreaudio;
    const stressed = x.opts.stress == .@"rapid-cuts";
    const mic = x.opts.input_file == null and !stressed;

    // Render events.
    var attacks: u64 = 0;
    var late_attacks: u64 = 0;
    var fallbacks: u64 = 0;
    var late_bodies: u64 = 0;
    var stale_played: u64 = 0;
    var misplaced: u64 = 0;
    var stall_late: u64 = 0;
    var slack: std.ArrayList(u64) = .empty;
    for (x.writer.events.items) |e| {
        const late = e.ready_sample > e.due_sample;
        if (e.transition == .attack or e.fallback == .attack_deadline) {
            if (e.transition == .attack) attacks += 1;
            if (e.fallback == .attack_deadline) fallbacks += 1;
            if (late) late_attacks += 1;
            if (x.stall) |st| if (late and e.due_sample >= st.start_sample and e.due_sample < st.end_sample) {
                stall_late += 1;
            };
            if (e.transition == .attack) {
                try slack.append(a, @intCast(@max(0, e.slack())));
                if ((e.placementError() orelse 0) != 0) misplaced += 1;
            }
        } else if (late) late_bodies += 1;
        if (late and e.fallback == .none and e.transition != .dropped) stale_played += 1;
    }
    misses.late_attacks = late_attacks;
    misses.late_bodies = late_bodies;
    misses.fallbacks = fallbacks;

    const overloads = deviceOverloads(x.device);
    misses.underruns = overloads;
    misses.frame_misses = x.vid.held;
    const cb = rt.timing.percentiles();
    try pcts.append(a, try pct(a, "callback_wall_ns", .wall, cb));
    try pcts.append(a, try pct(a, "attack_slack_samples", .simulated, live.percentiles(u64, slack.items)));

    // Device configuration.
    var raw: Raw = .{
        .ran_s = x.ran_s,
        .stopped_by = x.stopped_by,
        .device = @tagName(x.kind),
        .input_source = if (x.opts.input_file) |p| p else if (stressed) "stress rapid-cuts" else "microphone",
        .callbacks = rt.callbacks_seen.load(.monotonic),
        .callbacks_over_400us = rt.timing.countAbove(live.Status.deadline_ns),
        .callback_ns = cb,
        .overloads = overloads,
        .gap_blocks = rt.gap_blocks,
        .input_peak_dbfs = dbfs(rt.input_peak),
        .input_rms_dbfs = dbfs(if (rt.input_samples == 0) 0 else @sqrt(rt.input_sum_sq / @as(f64, @floatFromInt(rt.input_samples)))),
        .input_clipped_samples = rt.input_clipped,
        .output_peak_dbfs = dbfs(rt.output_peak),
        .core = core,
        .worker_attacks = x.worker.solved.load(.monotonic),
        .worker_bodies = x.worker.body_solved.load(.monotonic),
        .worker_decisions_dropped = x.worker.decisions_dropped.load(.monotonic),
        .trace_records = x.writer.records,
        .records_dropped = rt.records_dropped,
        .worker_records_dropped = x.worker.records_dropped,
        .events_dropped = rt.events_dropped,
        .audio_dropped = rt.audio_dropped,
        .recorder_overflow = rt.recorder_overflow,
        .audio_gaps_in_recording = x.writer.audio_gaps,
        .attacks = attacks,
        .late_attacks = late_attacks,
        .attack_fallbacks = fallbacks,
        .late_bodies = late_bodies,
        .stale_played = stale_played,
        .misplaced_attacks = misplaced,
        .video_refreshes = x.vid.refreshes,
        .video_decodes = x.vid.decodes,
        .video_decode_errors = x.vid.decode_errors,
        .video_held = x.vid.held,
        .video_late_refreshes = x.vid.late_refreshes,
        .video_decode_ns = x.vid.decode_timing.percentiles(),
        .stress_hits = switch (rt.input) {
            .stress => |s| s.hits,
            else => 0,
        },
    };
    switch (x.device) {
        .fake => |f| {
            try add(a, &checks, "device", .unverified, "fake wall-clock device, no audio hardware; {d} callbacks released late", .{f.late.load(.monotonic)});
        },
        .coreaudio => |s| {
            const io_p = s.io_timing.percentiles();
            raw.duplex = s.duplex;
            raw.input_device = s.input.device.name();
            raw.output_device = s.output.device.name();
            raw.input_transport = s.input.device.transportName();
            raw.output_transport = s.output.device.transportName();
            raw.sample_rate = .{ s.input.rate, s.output.rate };
            raw.buffer_frames = .{ s.input.buffer_frames, s.output.buffer_frames };
            raw.latency_frames = .{ s.input.latency, s.output.latency };
            raw.stream_latency_frames = .{ s.input.stream_latency, s.output.stream_latency };
            raw.safety_frames = .{ s.input.safety, s.output.safety };
            raw.io_frames_min = s.counters.min_frames.load(.monotonic);
            raw.io_frames_max = s.counters.max_frames.load(.monotonic);
            raw.io_cycles = s.counters.io_cycles.load(.monotonic);
            raw.io_cycle_ns = io_p;
            raw.discontinuities = s.counters.discontinuities.load(.monotonic);
            raw.startup_discontinuities = s.counters.startup_discontinuities.load(.monotonic);
            raw.startup_flushed_samples = s.counters.startup_flushed.load(.monotonic);
            raw.starved_blocks = s.counters.starved_blocks.load(.monotonic);
            raw.drift_dropped_samples = s.counters.drift_dropped.load(.monotonic);
            raw.ring_overflow_samples = s.counters.ring_overflow.load(.monotonic);
            raw.mean_ring_fill_frames = s.meanRingFill();
            if (raw.callbacks > 0) raw.drift_ppm = 1e6 * @as(f64, @floatFromInt(raw.drift_dropped_samples)) / @as(f64, @floatFromInt(raw.callbacks * c.block_frames));
            const est_ms = s.roundTripFrames(@intCast(c.schedule_offset)) / 48.0;
            raw.estimated_latency_ms = est_ms;
            try pcts.append(a, try pct(a, "io_cycle_wall_ns", .wall, io_p));

            // The rate the output actually ran at, by the wall clock: a
            // device can report 48 kHz and still cycle slower.
            const effective = @as(f64, @floatFromInt(raw.io_cycles * raw.io_frames_max)) / x.ran_s;
            raw.effective_output_rate = effective;
            const rate_ok = s.input.rate == 48_000 and s.output.rate == 48_000 and @abs(effective - 48_000) < 480;
            const buf_ok = s.input.buffer_frames == x.opts.buffer and s.output.buffer_frames == x.opts.buffer and raw.io_frames_max == x.opts.buffer;
            try add(a, &checks, "device", if (rate_ok and buf_ok) .pass else .fail, "in: {s} ({s}) {d:.0} Hz buffer {d}; out: {s} ({s}) {d:.0} Hz buffer {d}; I/O cycles of {d}-{d} frames at {d:.0} Hz by the wall clock; {s}", .{
                s.input.device.name(),  s.input.device.transportName(),  s.input.rate,  s.input.buffer_frames,
                s.output.device.name(), s.output.device.transportName(), s.output.rate, s.output.buffer_frames,
                raw.io_frames_min,      raw.io_frames_max,               effective,     if (s.duplex) "duplex" else "two devices",
            });
            const bt = s.input.device.isBluetooth() or s.output.device.isBluetooth();
            try add(a, &checks, "live_latency_estimate_below_15ms", if (bt or est_ms > 15) .fail else .pass, "estimate {d:.2} ms = input path {d} + input buffer {d} + schedule {d} + output buffer {d} + output path {d} frames + ring {d:.1} (device-reported; not a measurement, see analog_latency_p95_15ms){s}", .{
                est_ms, s.input.pathFrames(), s.input.buffer_frames, c.schedule_offset, s.output.buffer_frames, s.output.pathFrames(), s.meanRingFill(), if (bt) "; Bluetooth in the path" else "",
            });
            for ([_]struct { []const u8, *const ca.Side }{ .{ "input", &s.input }, .{ "output", &s.output } }) |side| {
                const ms = @as(f64, @floatFromInt(side[1].pathFrames())) / 48.0;
                if (ms > 5) try add(a, &checks, "latency_hint", .unverified, "the {s} device ({s}) alone reports {d:.1} ms of latency; pick a lower-latency device (a USB audio interface or wired headphones) to reach 15 ms", .{ side[0], side[1].device.name(), ms });
            }
            const losses = raw.discontinuities + raw.starved_blocks + raw.ring_overflow_samples;
            try add(a, &checks, "device_stream_continuity", if (losses == 0) .pass else .fail, "{d} timestamp discontinuities, {d} engine blocks starved of input, {d} input samples lost to a full ring, {d} trimmed for clock drift ({d:.0} ppm; two devices only), mean ring fill {d:.1} frames; at start-up {d} timestamp skips and {d} backlog samples dropped", .{ raw.discontinuities, raw.starved_blocks, raw.ring_overflow_samples, raw.drift_dropped_samples, raw.drift_ppm, raw.mean_ring_fill_frames, raw.startup_discontinuities, raw.startup_flushed_samples });
        },
    }

    // Callback deadline (testkit/live.md): judged under the stress load.
    {
        const p99_us = cb.p99 / 1000.0;
        const status: Status = if (!real or !stressed) .unverified else if (cb.p99 < 400_000) .pass else .fail;
        try add(a, &checks, "live_callback_p99_below_0.4ms", status, "p50 {d:.0} us, p95 {d:.0} us, p99 {d:.0} us, max {d:.0} us over {d} callbacks; {d} over 0.4 ms{s}", .{
            cb.p50 / 1000.0,                                                                                 cb.p95 / 1000.0, p99_us, cb.max / 1000.0, cb.count, raw.callbacks_over_400us,
            if (!real) "; fake device" else if (!stressed) "; judged only with --stress rapid-cuts" else "",
        });
    }

    // Underruns and late attacks.
    {
        const late_pct = if (attacks == 0) 0 else 100.0 * @as(f64, @floatFromInt(late_attacks)) / @as(f64, @floatFromInt(attacks));
        const bad = overloads > 0 or late_pct >= 1.0;
        const full = x.ran_s >= 1800 and stressed and x.opts.stall_video != null;
        const status: Status = if (!real) .unverified else if (bad) .fail else if (full) .pass else .unverified;
        try add(a, &checks, "live_zero_underruns_30min", status, "{d} device overloads, {d} of {d} attacks late ({d:.2}%) over {d:.0} s{s}", .{
            overloads,                                                                                                                             late_attacks, attacks, late_pct, x.ran_s,
            if (!real) "; fake device" else if (bad or full) "" else "; passes only after 1800 s of --stress rapid-cuts with --stall-video 600:2",
        });
    }
    try add(a, &checks, "stale_decisions_never_play", if (stale_played == 0) .pass else .fail, "{d} late decisions played without a fallback", .{stale_played});
    try add(a, &checks, "attack_placement_exact", if (attacks == 0) .unverified else if (misplaced == 0) .pass else .fail, "{d} of {d} attacks off their due sample", .{ misplaced, attacks });

    // Engine hand-offs.
    {
        const dropped = rt.records_dropped + x.worker.records_dropped + rt.events_dropped + rt.audio_dropped + rt.recorder_overflow + raw.worker_decisions_dropped + core.jobs_dropped;
        try add(a, &checks, "handoffs_complete", if (dropped == 0) .pass else .fail, "jobs dropped {d}, decisions dropped {d}, trace records dropped {d} (callback) + {d} (worker), video events dropped {d}, audio blocks dropped {d}, recorder overflows {d}", .{
            core.jobs_dropped, raw.worker_decisions_dropped, rt.records_dropped, x.worker.records_dropped, rt.events_dropped, rt.audio_dropped, rt.recorder_overflow,
        });
        const worker_ok = core.fallbacks == 0 or attacks == 0 or @as(f64, @floatFromInt(core.fallbacks)) / @as(f64, @floatFromInt(attacks + core.fallbacks)) < 0.01;
        // On the fake device the scheduler is whatever machine runs it
        // (often a shared CI runner): report, never fail.
        const worker_status: Status = if (attacks + core.fallbacks == 0) .unverified else if (worker_ok) .pass else if (real) .fail else .unverified;
        if (rt.beats) |b| {
            try add(a, &checks, "worker_on_time", if (b.slices == 0) .unverified else if (b.dropped == 0) .pass else if (real) .fail else .unverified, "mode beats: {d} slices heard ({d} silent), {d} units played, {d} dropped", .{ b.slices, b.silent_slices, b.events, b.dropped });
        } else if (rt.ideal) |l| {
            const bad = l.late + l.jobs_dropped;
            try add(a, &checks, "worker_on_time", if (l.frames == 0) .unverified else if (bad == 0) .pass else if (real) .fail else .unverified, "mode ideal: {d} frames of 10 ms, {d} events played, {d} decisions late (dropped, audio continued), {d} jobs dropped", .{ l.frames, l.events, l.late, l.jobs_dropped });
        } else try add(a, &checks, "worker_on_time", worker_status, "{d} onsets: {d} attacks played the worker's choice, {d} fell back to a resident at the deadline; body jobs {d}: {d} cuts, {d} continues, {d} late, {d} stale", .{
            core.onsets, core.attacks_on_time, core.fallbacks, core.body_jobs, core.body_cuts, core.body_continues, core.late_bodies, core.stale_bodies,
        });
    }

    // Onsets: the trigger's, or in ideal mode (no trigger) the sounds that
    // started from silence.
    const onsets = if (rt.ideal != null) attacks else core.onsets;

    // Input level: silence from the mic usually means no permission.
    if (mic and real) {
        const silent = rt.input_peak < 0.0003; // -70 dBFS
        try add(a, &checks, "input_signal", if (silent) .fail else .pass, "input peak {d:.1} dBFS, rms {d:.1} dBFS, {d} clipped samples, {d} onsets{s}", .{
            raw.input_peak_dbfs, raw.input_rms_dbfs, rt.input_clipped, onsets,
            if (silent)
                "; the microphone delivered silence: allow your terminal app under System Settings > Privacy & Security > Microphone, check --input, then rerun"
            else if (onsets == 0)
                try std.fmt.allocPrint(a, "; no onsets: the input never cleared the gate ({d:.1} dBFS); lower it with --gate, e.g. --gate {d:.4}", .{ dbfs(x.opts.settings.gate_threshold), rt.input_peak / 4 })
            else
                "",
        });
    } else {
        try add(a, &checks, "input_signal", .unverified, "input replaced by {s}; peak {d:.1} dBFS, {d} onsets", .{ if (mic) "silence (fake device)" else raw.input_source, raw.input_peak_dbfs, onsets });
    }

    if (rt.feedback_guard) |k| try add(a, &checks, "feedback_guard", .unverified, "on at {d:.0} dB: {d} of {d} mic blocks were quieter than the output's echo level and were ignored", .{ dbfs(k), rt.guarded_blocks, raw.callbacks });

    // Video.
    const vid = x.vid;
    if (!vid.hasVideo()) {
        try add(a, &checks, "video_follow", .unverified, "collection has no video", .{});
    } else {
        const d = vid.decode_timing.percentiles();
        try pcts.append(a, try pct(a, "video_decode_ns", .wall, d));
        const ok = vid.decode_errors == 0 and d.p95 < 16_000_000 and vid.follower.unknown_sources == 0;
        try add(a, &checks, "video_follow", if (ok) .pass else .fail, "{d} refreshes, {d} decodes (p95 {d:.1} ms), {d} decode errors, {d} held during a stall, {d} late refreshes, {s}", .{
            vid.refreshes,                                                                                 vid.decodes, d.p95 / 1e6, vid.decode_errors, vid.held, vid.late_refreshes,
            if (vid.window != null) "window" else if (vid.window_error) |e| @errorName(e) else "headless",
        });
        if (x.opts.stall_video) |st| {
            if (x.stall) |s| {
                const r = vid.stall_recovered;
                const matched = r != null and std.meta.eql(r.?.target, r.?.shown);
                const audio_ok = s.overloads == 0 and s.starved == 0 and stall_late == 0;
                try add(a, &checks, "video_stall_recovery", if (matched and audio_ok) .pass else .fail, "{d:.0} s stall at {d:.0} s: first frame after it {s} the audio cursor; during it {d} overloads, {d} starved blocks, {d} late attacks", .{
                    st.len, st.at, if (r == null) "never came" else if (matched) "matched" else "did not match", s.overloads, s.starved, stall_late,
                });
            } else try add(a, &checks, "video_stall_recovery", .unverified, "run ended before the stall at {d:.0} s finished", .{st.at});
        }
    }

    // Still needs hardware or people.
    for (replay.unrun_checks) |u| {
        var seen = false;
        for (checks.items) |ch| seen = seen or std.mem.eql(u8, ch.name, u[0]);
        if (!seen) try add(a, &checks, u[0], .unverified, "{s}", .{u[1]});
    }

    // Files.
    var evidence: std.ArrayList([]const u8) = .empty;
    try evidence.appendSlice(a, &.{ "report.json", "summary.txt", "live.json", "trace.jsonl" });
    if (x.opts.record) try evidence.appendSlice(a, &.{ "in.wav", "out.wav" });
    if (vid.hasVideo()) {
        try evidence.append(a, "video.jsonl");
        var w: std.Io.Writer.Allocating = .init(a);
        for (vid.log.items) |l| try w.writer.print("{{\"type\":\"video_refresh\",\"output_sample\":{d},\"source_id\":{d},\"frame_index\":{d},\"held\":{}}}\n", .{ l.output_sample, l.source_id, l.frame_index, l.held });
        try dir.writeFile(io, .{ .sub_path = "video.jsonl", .data = w.written() });
    }
    {
        var w: std.Io.Writer.Allocating = .init(a);
        try c.jsonl.writeDocument(&w.writer, raw);
        try dir.writeFile(io, .{ .sub_path = "live.json", .data = w.written() });
    }

    const rep: c.RunReport = .{
        .commit = build_options.commit,
        .machine = machine(a),
        .mode = .live,
        .seed = x.opts.seed,
        .inputs = x.inputs,
        .percentiles = pcts.items,
        .misses = misses,
        .evidence = evidence.items,
        .checks = checks.items,
    };
    {
        var w: std.Io.Writer.Allocating = .init(a);
        try c.jsonl.writeDocument(&w.writer, rep);
        try dir.writeFile(io, .{ .sub_path = "report.json", .data = w.written() });
    }

    // summary.txt: the same table hackz report prints, plus the raw numbers.
    var sw: std.Io.Writer.Allocating = .init(a);
    const s = &sw.writer;
    try s.print("hackz live  commit {s}  {s} {s}  ran {d:.1} s ({s})  mode {s}\n", .{ build_options.commit, rep.machine.os, rep.machine.cpu, x.ran_s, x.stopped_by, @tagName(x.opts.settings.mode) });
    for (rep.checks) |ch| {
        const mark = switch (ch.status) {
            .pass => "PASS ",
            .fail => "FAIL ",
            .unverified => "-    ",
        };
        try s.print("  {s} {s}  {s}\n", .{ mark, ch.name, ch.detail });
    }
    for (rep.percentiles) |p| try s.print("  {s} ({s}, n={d}): p50 {d} p95 {d} p99 {d} max {d}\n", .{ p.name, @tagName(p.clock), p.count, p.p50, p.p95, p.p99, p.max });
    try s.print("overall: {s}\n\nraw numbers: live.json; files in {s}\n", .{ @tagName(rep.overall()), dir_path });
    try dir.writeFile(io, .{ .sub_path = "summary.txt", .data = sw.written() });
    try out.writeAll(sw.written());
    return if (rep.overall() == .fail) 1 else 0;
}

fn machine(a: std.mem.Allocator) c.run_report.Machine {
    var cpu: []const u8 = builtin.cpu.model.name;
    if (builtin.os.tag == .macos) {
        const sys = struct {
            extern "c" fn sysctlbyname(name: [*:0]const u8, oldp: ?*anyopaque, oldlenp: ?*usize, newp: ?*anyopaque, newlen: usize) c_int;
        };
        var buf: [128]u8 = undefined;
        var len: usize = buf.len;
        if (sys.sysctlbyname("machdep.cpu.brand_string", &buf, &len, null, 0) == 0 and len > 1) {
            cpu = a.dupe(u8, std.mem.sliceTo(buf[0..len], 0)) catch cpu;
        }
    }
    return .{ .os = @tagName(builtin.os.tag), .arch = @tagName(builtin.cpu.arch), .cpu = cpu, .zig_version = builtin.zig_version_string };
}

test "live run on the fake device writes a report" {
    // Exercised end to end by ci/live-fake.sh; here only argument defaults.
    const o: Options = .{};
    try std.testing.expectEqual(@as(u32, 64), o.buffer);
}
