//! Core Audio device adapter (lane A, M6): microphone in, engine output
//! to headphones, in 64-frame blocks on the device's own I/O thread.
//!
//! The frameworks are opened with dlopen at run time rather than linked,
//! so the macOS binary cross-compiles from Linux without an SDK. Only the
//! plain C HAL API is used: AudioObject properties and AudioDevice I/O
//! procs on the devices' virtual (Float32) format.
//!
//! One device with both directions (an audio interface) runs a single
//! duplex I/O proc: input block n and output block n in the same call, as
//! on the engine's duplex clock. Two devices (built-in microphone and
//! headphones) each get an I/O proc; input crosses to the output thread
//! through a lock-free ring, which adds the ring's fill to the latency.
//! The ring is kept short: it is primed with one buffer and trimmed when
//! the two clocks drift apart. Every adjustment is counted.
//!
//! Nothing in the I/O procs allocates, locks or logs.

const std = @import("std");
const builtin = @import("builtin");
const contracts = @import("contracts");
const live = @import("live.zig");
const block = contracts.block_frames;

pub const supported = builtin.os.tag == .macos;

pub const ObjectId = u32;
pub const OSStatus = i32;

pub fn fourcc(comptime s: *const [4]u8) u32 {
    return @as(u32, s[0]) << 24 | @as(u32, s[1]) << 16 | @as(u32, s[2]) << 8 | s[3];
}

pub const Address = extern struct { selector: u32, scope: u32, element: u32 = 0 };

pub const system_object: ObjectId = 1;
pub const scope_global = fourcc("glob");
pub const scope_input = fourcc("inpt");
pub const scope_output = fourcc("outp");

const sel = struct {
    const devices = fourcc("dev#");
    const default_input = fourcc("dIn ");
    const default_output = fourcc("dOut");
    const name = fourcc("lnam");
    const uid = fourcc("uid ");
    const stream_config = fourcc("slay");
    const nominal_rate = fourcc("nsrt");
    const buffer_size = fourcc("fsiz");
    const buffer_range = fourcc("fsz#");
    const latency = fourcc("ltnc");
    const safety = fourcc("saft");
    const streams = fourcc("stm#");
    const virtual_format = fourcc("sfmt");
    const overload = fourcc("over");
    const transport = fourcc("tran");
};

pub const TimeStamp = extern struct {
    sample_time: f64,
    host_time: u64,
    rate_scalar: f64,
    word_clock_time: u64,
    smpte: [24]u8,
    flags: u32,
    reserved: u32,

    pub const sample_time_valid: u32 = 1;
};

pub const Buffer = extern struct { channels: u32, bytes: u32, data: ?*anyopaque };
pub const BufferList = extern struct {
    count: u32,
    first: [1]Buffer,

    pub fn buffers(l: anytype) switch (@TypeOf(l)) {
        *BufferList => [*]Buffer,
        else => [*]const Buffer,
    } {
        return @ptrCast(&l.first);
    }
};
const ValueRange = extern struct { min: f64, max: f64 };
const StreamFormat = extern struct {
    sample_rate: f64,
    format_id: u32,
    format_flags: u32,
    bytes_per_packet: u32,
    frames_per_packet: u32,
    bytes_per_frame: u32,
    channels_per_frame: u32,
    bits_per_channel: u32,
    reserved: u32,
};

comptime {
    std.debug.assert(@sizeOf(TimeStamp) == 64);
    std.debug.assert(@sizeOf(Buffer) == 16);
    std.debug.assert(@offsetOf(BufferList, "first") == 8);
    std.debug.assert(@sizeOf(StreamFormat) == 40);
}

pub const IOProc = *const fn (ObjectId, *const TimeStamp, ?*const BufferList, *const TimeStamp, ?*BufferList, *const TimeStamp, ?*anyopaque) callconv(.c) OSStatus;
const ListenerProc = *const fn (ObjectId, u32, [*]const Address, ?*anyopaque) callconv(.c) OSStatus;

const Api = struct {
    getSize: *const fn (ObjectId, *const Address, u32, ?*const anyopaque, *u32) callconv(.c) OSStatus,
    get: *const fn (ObjectId, *const Address, u32, ?*const anyopaque, *u32, *anyopaque) callconv(.c) OSStatus,
    set: *const fn (ObjectId, *const Address, u32, ?*const anyopaque, u32, *const anyopaque) callconv(.c) OSStatus,
    addListener: *const fn (ObjectId, *const Address, ListenerProc, ?*anyopaque) callconv(.c) OSStatus,
    removeListener: *const fn (ObjectId, *const Address, ListenerProc, ?*anyopaque) callconv(.c) OSStatus,
    createIOProcID: *const fn (ObjectId, IOProc, ?*anyopaque, *?*const anyopaque) callconv(.c) OSStatus,
    destroyIOProcID: *const fn (ObjectId, ?*const anyopaque) callconv(.c) OSStatus,
    start: *const fn (ObjectId, ?*const anyopaque) callconv(.c) OSStatus,
    stop: *const fn (ObjectId, ?*const anyopaque) callconv(.c) OSStatus,
    cfStringGetCString: *const fn (?*const anyopaque, [*]u8, isize, u32) callconv(.c) u8,
    cfRelease: *const fn (?*const anyopaque) callconv(.c) void,
};

var api_storage: Api = undefined;
var api_loaded = false;

pub const Error = error{ Unsupported, FrameworkMissing, CoreAudio, NoSuchDevice, NoInputChannels, NoOutputChannels, UnsupportedFormat, InputChannelOutOfRange, SampleRateMismatch };

/// The side and rate of the last SampleRateMismatch.
pub var mismatch: struct { device: [128]u8 = @splat(0), len: usize = 0, rate: f64 = 0 } = .{};

/// Status of the last failed Core Audio call, for error messages.
pub var last_status: OSStatus = 0;
pub var last_call: []const u8 = "";

fn api() Error!*const Api {
    if (!supported) return error.Unsupported;
    if (api_loaded) return &api_storage;
    var ca = std.DynLib.openZ("/System/Library/Frameworks/CoreAudio.framework/CoreAudio") catch return error.FrameworkMissing;
    var cf = std.DynLib.openZ("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation") catch return error.FrameworkMissing;
    const info = @typeInfo(Api).@"struct";
    inline for (info.field_names, info.field_types) |field, T| {
        const name: [:0]const u8 = comptime symbolName(field);
        const lib = if (comptime std.mem.startsWith(u8, field, "cf")) &cf else &ca;
        @field(api_storage, field) = lib.lookup(T, name) orelse return error.FrameworkMissing;
    }
    api_loaded = true;
    return &api_storage;
}

fn symbolName(comptime field: []const u8) [:0]const u8 {
    const map = .{
        .{ "getSize", "AudioObjectGetPropertyDataSize" },
        .{ "get", "AudioObjectGetPropertyData" },
        .{ "set", "AudioObjectSetPropertyData" },
        .{ "addListener", "AudioObjectAddPropertyListener" },
        .{ "removeListener", "AudioObjectRemovePropertyListener" },
        .{ "createIOProcID", "AudioDeviceCreateIOProcID" },
        .{ "destroyIOProcID", "AudioDeviceDestroyIOProcID" },
        .{ "start", "AudioDeviceStart" },
        .{ "stop", "AudioDeviceStop" },
        .{ "cfStringGetCString", "CFStringGetCString" },
        .{ "cfRelease", "CFRelease" },
    };
    inline for (map) |m| if (comptime std.mem.eql(u8, m[0], field)) return m[1];
    @compileError("no symbol for " ++ field);
}

fn check(status: OSStatus, call: []const u8) Error!void {
    if (status == 0) return;
    last_status = status;
    last_call = call;
    return error.CoreAudio;
}

/// The last failure as text, with the status shown as a four-char code
/// when it is one ('!dev', 'nope', ...).
pub fn lastError(buf: []u8) []const u8 {
    const u: u32 = @bitCast(last_status);
    const b = [4]u8{ @truncate(u >> 24), @truncate(u >> 16), @truncate(u >> 8), @truncate(u) };
    const printable = for (b) |ch| {
        if (ch < 32 or ch > 126) break false;
    } else true;
    if (printable) return std.fmt.bufPrint(buf, "{s} returned '{s}'", .{ last_call, &b }) catch last_call;
    return std.fmt.bufPrint(buf, "{s} returned {d}", .{ last_call, last_status }) catch last_call;
}

fn getValue(comptime T: type, obj: ObjectId, selector: u32, scope: u32) Error!T {
    const a = try api();
    var v: T = undefined;
    var size: u32 = @sizeOf(T);
    try check(a.get(obj, &.{ .selector = selector, .scope = scope }, 0, null, &size, @ptrCast(&v)), "AudioObjectGetPropertyData");
    return v;
}

fn setValue(comptime T: type, obj: ObjectId, selector: u32, scope: u32, v: T) Error!void {
    const a = try api();
    try check(a.set(obj, &.{ .selector = selector, .scope = scope }, 0, null, @sizeOf(T), @ptrCast(&v)), "AudioObjectSetPropertyData");
}

fn getString(obj: ObjectId, selector: u32, buf: []u8) []const u8 {
    const a = api() catch return "";
    const ref = getValue(?*const anyopaque, obj, selector, scope_global) catch return "";
    const s = ref orelse return "";
    defer a.cfRelease(s);
    if (a.cfStringGetCString(s, buf.ptr, @intCast(buf.len), 0x08000100) == 0) return ""; // UTF-8
    return std.mem.sliceTo(buf, 0);
}

/// Total channels on one side of a device, from its stream configuration.
fn channelCount(obj: ObjectId, scope: u32) u32 {
    const a = api() catch return 0;
    const addr: Address = .{ .selector = sel.stream_config, .scope = scope };
    var size: u32 = 0;
    if (a.getSize(obj, &addr, 0, null, &size) != 0 or size < @sizeOf(u32)) return 0;
    var storage: [64]Buffer align(8) = undefined;
    if (size > @sizeOf(@TypeOf(storage))) size = @sizeOf(@TypeOf(storage));
    if (a.get(obj, &addr, 0, null, &size, @ptrCast(&storage)) != 0) return 0;
    const list: *const BufferList = @ptrCast(&storage);
    var n: u32 = 0;
    const max_buffers = (size - 8) / @sizeOf(Buffer);
    for (list.buffers()[0..@min(list.count, max_buffers)]) |b| n += b.channels;
    return n;
}

fn firstStream(obj: ObjectId, scope: u32) ?ObjectId {
    const a = api() catch return null;
    var ids: [16]ObjectId = undefined;
    var size: u32 = @sizeOf(@TypeOf(ids));
    if (a.get(obj, &.{ .selector = sel.streams, .scope = scope }, 0, null, &size, @ptrCast(&ids)) != 0 or size < 4) return null;
    return ids[0];
}

pub const Device = struct {
    id: ObjectId,
    name_buf: [128]u8 = @splat(0),
    uid_buf: [128]u8 = @splat(0),
    name_len: usize = 0,
    uid_len: usize = 0,
    inputs: u32 = 0,
    outputs: u32 = 0,
    rate: f64 = 0,
    buffer_frames: u32 = 0,
    buffer_min: u32 = 0,
    buffer_max: u32 = 0,
    transport: u32 = 0,
    default_input: bool = false,
    default_output: bool = false,

    pub fn name(d: *const Device) []const u8 {
        return d.name_buf[0..d.name_len];
    }

    pub fn uid(d: *const Device) []const u8 {
        return d.uid_buf[0..d.uid_len];
    }

    pub fn transportName(d: *const Device) []const u8 {
        return transportLabel(d.transport);
    }

    pub fn isBluetooth(d: *const Device) bool {
        return d.transport == fourcc("blue") or d.transport == fourcc("blea");
    }
};

pub fn transportLabel(t: u32) []const u8 {
    const names = .{
        .{ "bltn", "built-in" }, .{ "usb ", "USB" },        .{ "blue", "Bluetooth" },   .{ "blea", "Bluetooth LE" },
        .{ "1394", "FireWire" }, .{ "pci ", "PCI" },        .{ "thun", "Thunderbolt" }, .{ "grup", "aggregate" },
        .{ "virt", "virtual" },  .{ "airp", "AirPlay" },    .{ "hdmi", "HDMI" },        .{ "dprt", "DisplayPort" },
        .{ "avb ", "AVB" },      .{ "ccwd", "Continuity" },
    };
    inline for (names) |n| if (t == comptime fourcc(n[0])) return n[1];
    return "other";
}

pub fn describe(id: ObjectId) Device {
    var d: Device = .{ .id = id };
    d.name_len = getString(id, sel.name, &d.name_buf).len;
    d.uid_len = getString(id, sel.uid, &d.uid_buf).len;
    d.inputs = channelCount(id, scope_input);
    d.outputs = channelCount(id, scope_output);
    d.rate = getValue(f64, id, sel.nominal_rate, scope_global) catch 0;
    d.buffer_frames = getValue(u32, id, sel.buffer_size, scope_global) catch 0;
    const range = getValue(ValueRange, id, sel.buffer_range, scope_global) catch ValueRange{ .min = 0, .max = 0 };
    d.buffer_min = @intFromFloat(range.min);
    d.buffer_max = @intFromFloat(range.max);
    d.transport = getValue(u32, id, sel.transport, scope_global) catch 0;
    return d;
}

/// Every audio device, with the system defaults marked.
pub fn listDevices(gpa: std.mem.Allocator) Error![]Device {
    const a = try api();
    const addr: Address = .{ .selector = sel.devices, .scope = scope_global };
    var size: u32 = 0;
    try check(a.getSize(system_object, &addr, 0, null, &size), "AudioObjectGetPropertyDataSize(devices)");
    const ids = gpa.alloc(ObjectId, size / @sizeOf(ObjectId)) catch return error.CoreAudio;
    defer gpa.free(ids);
    try check(a.get(system_object, &addr, 0, null, &size, @ptrCast(ids.ptr)), "AudioObjectGetPropertyData(devices)");
    const def_in = getValue(ObjectId, system_object, sel.default_input, scope_global) catch 0;
    const def_out = getValue(ObjectId, system_object, sel.default_output, scope_global) catch 0;
    const out = gpa.alloc(Device, ids.len) catch return error.CoreAudio;
    for (out, ids) |*d, id| {
        d.* = describe(id);
        d.default_input = id == def_in;
        d.default_output = id == def_out;
    }
    return out;
}

/// Pick a device by numeric id, exact UID or case-insensitive name
/// substring; null `spec` picks the system default. The device must have
/// channels in the wanted direction.
pub fn findDevice(devices: []const Device, spec: ?[]const u8, want_input: bool) Error!Device {
    const has = struct {
        fn f(d: *const Device, input: bool) bool {
            return if (input) d.inputs > 0 else d.outputs > 0;
        }
    }.f;
    if (spec == null) {
        for (devices) |*d| if ((if (want_input) d.default_input else d.default_output) and has(d, want_input)) return d.*;
        return error.NoSuchDevice;
    }
    const s = spec.?;
    if (std.fmt.parseInt(ObjectId, s, 10)) |id| {
        for (devices) |*d| if (d.id == id and has(d, want_input)) return d.*;
    } else |_| {}
    for (devices) |*d| if (std.mem.eql(u8, d.uid(), s) and has(d, want_input)) return d.*;
    for (devices) |*d| if (containsIgnoreCase(d.name(), s) and has(d, want_input)) return d.*;
    return error.NoSuchDevice;
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    for (0..hay.len - needle.len + 1) |i| if (std.ascii.eqlIgnoreCase(hay[i..][0..needle.len], needle)) return true;
    return false;
}

/// What one side of the path actually runs at, read back after setup.
pub const Side = struct {
    device: Device,
    rate: f64 = 0,
    buffer_frames: u32 = 0,
    /// Device and stream latency and safety offset, in frames.
    latency: u32 = 0,
    stream_latency: u32 = 0,
    safety: u32 = 0,
    channels: u32 = 0,

    /// Frames between the device's converter and the I/O proc's buffer
    /// edge, excluding the buffer itself.
    pub fn pathFrames(s: Side) u32 {
        return s.latency + s.stream_latency + s.safety;
    }
};

pub const Options = struct {
    input: Device,
    output: Device,
    /// Which input channel feeds the engine, from 0.
    input_channel: u32 = 0,
    buffer_frames: u32 = block,
    sample_rate: f64 = contracts.sample_rate,
};

/// Set the rate and buffer size, then read back what the device accepted.
fn configure(io: std.Io, dev: Device, scope: u32, opts: Options) Error!Side {
    if (dev.rate != opts.sample_rate) {
        setValue(f64, dev.id, sel.nominal_rate, scope_global, opts.sample_rate) catch {};
        // The change is asynchronous; give the device up to a second.
        var tries: u32 = 0;
        while (tries < 100) : (tries += 1) {
            if ((getValue(f64, dev.id, sel.nominal_rate, scope_global) catch 0) == opts.sample_rate) break;
            std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
        }
    }
    var want = opts.buffer_frames;
    if (dev.buffer_min > 0) want = @max(want, dev.buffer_min);
    if (dev.buffer_max > 0) want = @min(want, dev.buffer_max);
    setValue(u32, dev.id, sel.buffer_size, scope_global, want) catch {};

    var side: Side = .{ .device = dev };
    side.rate = try getValue(f64, dev.id, sel.nominal_rate, scope_global);
    side.buffer_frames = try getValue(u32, dev.id, sel.buffer_size, scope_global);
    side.latency = getValue(u32, dev.id, sel.latency, scope) catch 0;
    side.safety = getValue(u32, dev.id, sel.safety, scope) catch 0;
    side.channels = channelCount(dev.id, scope);
    if (firstStream(dev.id, scope)) |stream| {
        side.stream_latency = getValue(u32, stream, sel.latency, scope_global) catch 0;
        const fmt = getValue(StreamFormat, stream, sel.virtual_format, scope_global) catch return error.UnsupportedFormat;
        const is_float = fmt.format_flags & 1 != 0;
        if (fmt.format_id != fourcc("lpcm") or !is_float or fmt.bits_per_channel != 32) return error.UnsupportedFormat;
    }
    return side;
}

/// Single-thread FIFO for the output side.
fn Fifo(comptime cap: usize) type {
    return struct {
        buf: [cap]f32 = undefined,
        head: usize = 0,
        len: usize = 0,

        fn push(f: *@This(), x: f32) void {
            if (f.len == cap) return;
            f.buf[(f.head + f.len) % cap] = x;
            f.len += 1;
        }

        fn pop(f: *@This()) f32 {
            if (f.len == 0) return 0;
            const x = f.buf[f.head];
            f.head = (f.head + 1) % cap;
            f.len -= 1;
            return x;
        }
    };
}

/// Output cycles during which timestamp skips are start-up, not loss.
pub const settle_cycles = 100;

pub const Counters = struct {
    /// Device overload notifications ('over'): the HAL missed an I/O
    /// cycle. These are the underruns of testkit/live.md.
    overloads: std.atomic.Value(u64) = .init(0),
    /// I/O cycles whose sample time did not follow the previous one,
    /// after the first `settle_cycles`.
    discontinuities: std.atomic.Value(u64) = .init(0),
    startup_discontinuities: std.atomic.Value(u64) = .init(0),
    /// Input discarded when the output started (two devices): the backlog
    /// from the output device's start-up time.
    startup_flushed: std.atomic.Value(u64) = .init(0),
    /// Engine blocks that found too little input and ran on silence.
    starved_blocks: std.atomic.Value(u64) = .init(0),
    /// Input samples discarded to keep the two-device ring short.
    drift_dropped: std.atomic.Value(u64) = .init(0),
    /// Input samples lost because the ring was full.
    ring_overflow: std.atomic.Value(u64) = .init(0),
    io_cycles: std.atomic.Value(u64) = .init(0),
    min_frames: std.atomic.Value(u32) = .init(std.math.maxInt(u32)),
    max_frames: std.atomic.Value(u32) = .init(0),
};

pub const Session = struct {
    rt: *live.Runtime,
    opts: Options,
    input: Side,
    output: Side,
    duplex: bool,
    in_proc: ?*const anyopaque = null,
    out_proc: ?*const anyopaque = null,
    started: bool = false,

    counters: Counters = .{},
    /// Wall time of each output (or duplex) I/O cycle, in ns, including
    /// every engine block it ran. Written only by that I/O thread.
    io_timing: live.Histogram = .{},
    /// Input waiting for the engine. In two-device mode the input thread
    /// produces and the output thread consumes.
    in_ring: contracts.Ring(f32, 1 << 14) = .{},
    out_fifo: Fifo(4096) = .{},
    primed: bool = false,
    /// Sum and count of ring fill at each output cycle (two-device mode).
    fill_sum: u64 = 0,
    fill_count: u64 = 0,
    next_in_time: f64 = -1,
    next_out_time: f64 = -1,

    pub fn open(gpa: std.mem.Allocator, rt: *live.Runtime, opts: Options) Error!*Session {
        _ = try api();
        if (opts.input.inputs == 0) return error.NoInputChannels;
        if (opts.output.outputs == 0) return error.NoOutputChannels;
        if (opts.input_channel >= opts.input.inputs) return error.InputChannelOutOfRange;
        const duplex = opts.input.id == opts.output.id;
        const input = try configure(rt.io, opts.input, scope_input, opts);
        const output = if (duplex) blk: {
            var o = input;
            o.latency = getValue(u32, opts.output.id, sel.latency, scope_output) catch 0;
            o.safety = getValue(u32, opts.output.id, sel.safety, scope_output) catch 0;
            o.channels = channelCount(opts.output.id, scope_output);
            o.stream_latency = 0;
            if (firstStream(opts.output.id, scope_output)) |s| o.stream_latency = getValue(u32, s, sel.latency, scope_global) catch 0;
            break :blk o;
        } else try configure(rt.io, opts.output, scope_output, opts);
        // The engine is 48 kHz throughout; a device that will not switch
        // (Bluetooth headsets in call mode run 16 or 24 kHz) would play
        // everything at the wrong speed, so refuse to start.
        for ([_]*const Side{ &input, &output }) |side| if (side.rate != opts.sample_rate) {
            const n = side.device.name();
            mismatch.len = @min(n.len, mismatch.device.len);
            @memcpy(mismatch.device[0..mismatch.len], n[0..mismatch.len]);
            mismatch.rate = side.rate;
            return error.SampleRateMismatch;
        };
        const s = gpa.create(Session) catch return error.CoreAudio;
        s.* = .{ .rt = rt, .opts = opts, .input = input, .output = output, .duplex = duplex };
        return s;
    }

    pub fn close(s: *Session, gpa: std.mem.Allocator) void {
        s.stop();
        gpa.destroy(s);
    }

    pub fn start(s: *Session) Error!void {
        const a = try api();
        const over: Address = .{ .selector = sel.overload, .scope = scope_global };
        try check(a.addListener(s.opts.output.id, &over, overloadListener, s), "AudioObjectAddPropertyListener(overload)");
        if (!s.duplex) try check(a.addListener(s.opts.input.id, &over, overloadListener, s), "AudioObjectAddPropertyListener(overload)");
        // The output buffer's frame count is known up front; prefill one
        // block when it is not a multiple of 64 so a cycle never waits.
        if (s.output.buffer_frames % block != 0) {
            for (0..block) |_| s.out_fifo.push(0);
        }
        if (s.duplex) {
            try check(a.createIOProcID(s.opts.output.id, duplexProc, s, &s.out_proc), "AudioDeviceCreateIOProcID");
            try check(a.start(s.opts.output.id, s.out_proc), "AudioDeviceStart");
        } else {
            try check(a.createIOProcID(s.opts.input.id, inputProc, s, &s.in_proc), "AudioDeviceCreateIOProcID(input)");
            try check(a.createIOProcID(s.opts.output.id, outputProc, s, &s.out_proc), "AudioDeviceCreateIOProcID(output)");
            try check(a.start(s.opts.input.id, s.in_proc), "AudioDeviceStart(input)");
            try check(a.start(s.opts.output.id, s.out_proc), "AudioDeviceStart(output)");
        }
        s.started = true;
    }

    pub fn stop(s: *Session) void {
        const a = api() catch return;
        if (s.out_proc) |p| {
            _ = a.stop(s.opts.output.id, p);
            _ = a.destroyIOProcID(s.opts.output.id, p);
            s.out_proc = null;
        }
        if (s.in_proc) |p| {
            _ = a.stop(s.opts.input.id, p);
            _ = a.destroyIOProcID(s.opts.input.id, p);
            s.in_proc = null;
        }
        if (s.started) {
            const over: Address = .{ .selector = sel.overload, .scope = scope_global };
            _ = a.removeListener(s.opts.output.id, &over, overloadListener, s);
            if (!s.duplex) _ = a.removeListener(s.opts.input.id, &over, overloadListener, s);
            s.started = false;
        }
    }

    /// Mean frames of input waiting in the two-device ring when an output
    /// cycle starts. 0 in duplex mode.
    pub fn meanRingFill(s: *const Session) f64 {
        if (s.fill_count == 0) return 0;
        return @as(f64, @floatFromInt(s.fill_sum)) / @as(f64, @floatFromInt(s.fill_count));
    }

    /// Frames from the analog input to the analog output for a sound
    /// that is played `schedule` frames after its onset: both device
    /// paths, one buffer each side, the ring and the output prefill.
    pub fn roundTripFrames(s: *const Session, schedule: u32) f64 {
        const prefill: f64 = if (s.output.buffer_frames % block != 0) block else 0;
        return @as(f64, @floatFromInt(s.input.pathFrames() + s.input.buffer_frames + s.output.buffer_frames + s.output.pathFrames() + schedule)) + s.meanRingFill() + prefill;
    }

    /// Frames between the end of the newest rendered block and the moment
    /// it is heard: what the video must subtract to follow the audio.
    pub fn outputDelayFrames(s: *const Session) u32 {
        return s.output.buffer_frames + s.output.pathFrames();
    }

    fn noteTime(s: *Session, next: *f64, ts: *const TimeStamp, frames: u32) void {
        if (ts.flags & TimeStamp.sample_time_valid == 0) return;
        if (next.* >= 0 and @abs(ts.sample_time - next.*) >= 1) {
            // Devices settle in their first cycles; only later skips count.
            const c = if (s.counters.io_cycles.load(.monotonic) < settle_cycles) &s.counters.startup_discontinuities else &s.counters.discontinuities;
            _ = c.fetchAdd(1, .monotonic);
        }
        next.* = ts.sample_time + @as(f64, @floatFromInt(frames));
    }

    fn capture(s: *Session, list: *const BufferList, ts: *const TimeStamp) void {
        if (list.count == 0) return;
        const bufs = list.buffers();
        if (bufs[0].channels == 0) return;
        const frames = bufs[0].bytes / (4 * bufs[0].channels);
        s.noteTime(&s.next_in_time, ts, frames);
        // Find the buffer and interleave stride of the selected channel.
        var ch = s.opts.input_channel;
        const src: struct { data: [*]const f32, stride: u32 } = for (bufs[0..list.count]) |b| {
            if (ch < b.channels) {
                const data: [*]const f32 = @ptrCast(@alignCast(b.data orelse return));
                break .{ .data = data + ch, .stride = b.channels };
            }
            ch -= b.channels;
        } else return;
        for (0..frames) |i| {
            if (!s.in_ring.push(src.data[i * src.stride])) _ = s.counters.ring_overflow.fetchAdd(1, .monotonic);
        }
    }

    fn render(s: *Session, list: *BufferList, ts: *const TimeStamp) void {
        if (list.count == 0) return;
        const bufs = list.buffers();
        const frames: u32 = if (bufs[0].channels == 0) 0 else bufs[0].bytes / (4 * bufs[0].channels);
        s.noteTime(&s.next_out_time, ts, frames);
        _ = s.counters.io_cycles.fetchAdd(1, .monotonic);
        _ = s.counters.min_frames.fetchMin(frames, .monotonic);
        _ = s.counters.max_frames.fetchMax(frames, .monotonic);

        if (!s.duplex) {
            var fill = s.in_ring.len();
            if (!s.primed) {
                // Wait for one input buffer before the engine starts.
                if (fill < frames) return silence(list);
                s.primed = true;
                // Input that piled up while the output device was still
                // starting is latency, not signal: keep one buffer of it.
                const keep = @as(usize, frames) + block;
                if (fill > keep) {
                    _ = s.counters.startup_flushed.fetchAdd(fill - keep, .monotonic);
                    while (fill > keep) : (fill -= 1) _ = s.in_ring.pop();
                }
            }
            // Two free-running clocks: trim the ring when it grows past
            // two buffers and two blocks so latency cannot creep up.
            const limit = 2 * @as(usize, frames) + 2 * block;
            if (fill > limit) {
                const target = @as(usize, frames) + block;
                _ = s.counters.drift_dropped.fetchAdd(fill - target, .monotonic);
                while (fill > target) : (fill -= 1) _ = s.in_ring.pop();
            }
            s.fill_sum += s.in_ring.len();
            s.fill_count += 1;
        }

        while (s.out_fifo.len < frames) {
            var in: [block]f32 = @splat(0);
            if (s.in_ring.len() >= block) {
                for (&in) |*x| x.* = s.in_ring.pop() orelse 0;
            } else {
                _ = s.counters.starved_blocks.fetchAdd(1, .monotonic);
            }
            var out: [block]f32 = undefined;
            _ = s.rt.process(&in, &out);
            for (out) |x| s.out_fifo.push(x);
        }
        // Mono engine output on every channel of every buffer.
        for (0..frames) |i| {
            const x = s.out_fifo.pop();
            for (bufs[0..list.count]) |b| {
                const data: [*]f32 = @ptrCast(@alignCast(b.data orelse continue));
                for (0..b.channels) |c| data[i * b.channels + c] = x;
            }
        }
    }

    fn silence(list: *BufferList) void {
        for (list.buffers()[0..list.count]) |b| {
            const data: [*]u8 = @ptrCast(b.data orelse continue);
            @memset(data[0..b.bytes], 0);
        }
    }

    fn duplexProc(_: ObjectId, _: *const TimeStamp, in: ?*const BufferList, in_time: *const TimeStamp, out: ?*BufferList, out_time: *const TimeStamp, ctx: ?*anyopaque) callconv(.c) OSStatus {
        const s: *Session = @ptrCast(@alignCast(ctx.?));
        const begin = std.Io.Clock.awake.now(s.rt.io).nanoseconds;
        if (in) |l| s.capture(l, in_time);
        if (out) |l| s.render(l, out_time);
        s.io_timing.add(@intCast(std.Io.Clock.awake.now(s.rt.io).nanoseconds - begin));
        return 0;
    }

    fn inputProc(_: ObjectId, _: *const TimeStamp, in: ?*const BufferList, in_time: *const TimeStamp, _: ?*BufferList, _: *const TimeStamp, ctx: ?*anyopaque) callconv(.c) OSStatus {
        const s: *Session = @ptrCast(@alignCast(ctx.?));
        if (in) |l| s.capture(l, in_time);
        return 0;
    }

    fn outputProc(_: ObjectId, _: *const TimeStamp, _: ?*const BufferList, _: *const TimeStamp, out: ?*BufferList, out_time: *const TimeStamp, ctx: ?*anyopaque) callconv(.c) OSStatus {
        const s: *Session = @ptrCast(@alignCast(ctx.?));
        const begin = std.Io.Clock.awake.now(s.rt.io).nanoseconds;
        if (out) |l| s.render(l, out_time);
        s.io_timing.add(@intCast(std.Io.Clock.awake.now(s.rt.io).nanoseconds - begin));
        return 0;
    }

    fn overloadListener(_: ObjectId, _: u32, _: [*]const Address, ctx: ?*anyopaque) callconv(.c) OSStatus {
        const s: *Session = @ptrCast(@alignCast(ctx.?));
        _ = s.counters.overloads.fetchAdd(1, .monotonic);
        return 0;
    }
};

test "four-char codes" {
    try std.testing.expectEqual(@as(u32, 0x676c6f62), fourcc("glob"));
    try std.testing.expectEqualStrings("Bluetooth", transportLabel(fourcc("blue")));
}
