//! The callback `Core` with a real worker thread and a wall-clock paced
//! fake device. This is the shape live mode will use: the device thread
//! only touches the two preallocated rings, and the matcher runs on its
//! own thread. The Core Audio adapter (plan M6) replaces `runPaced`.
//!
//! Timing measured here is wall time on whatever machine runs it. It says
//! how the handoff behaves under a real scheduler; it is not device
//! timing, which stays unverified until a Mac with an interface runs it.

const std = @import("std");
const contracts = @import("contracts");
const Sample = contracts.Sample;
const block = contracts.block_frames;
const core_mod = @import("core.zig");
const Core = core_mod.Core;
const Bank = @import("bank.zig").Bank;
const matcher = @import("matcher.zig");

/// One callback period at 48 kHz with 64 frames, in nanoseconds.
pub const period_ns: u64 = 1_333_333;

pub const Worker = struct {
    core: *Core,
    bank: *const Bank,
    active: contracts.GroupMask = .all,
    /// Search the attack index instead of the residents when set.
    index: ?*const @import("search").Collection = null,
    /// Test hook: answer with this resident instead of the nearest.
    forced_resident: ?u8 = null,
    /// Test hook: hold every result until this many callbacks have run
    /// since the job was issued. 0 delivers immediately.
    min_callbacks: u64 = 0,
    callbacks_seen: *const std.atomic.Value(u64),
    stop: std.atomic.Value(bool) = .init(false),
    solved: std.atomic.Value(u64) = .init(0),
    thread: ?std.Thread = null,

    pub fn start(self: *Worker) !void {
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
    }

    pub fn join(self: *Worker) void {
        self.stop.store(true, .release);
        if (self.thread) |th| th.join();
        self.thread = null;
    }

    fn loop(self: *Worker) void {
        while (!self.stop.load(.acquire)) {
            const job = self.core.jobs.pop() orelse {
                std.Thread.yield() catch {};
                continue;
            };
            const issued = self.callbacks_seen.load(.acquire);
            var solved = matcher.solve(self.bank, self.index, &job, self.active);
            if (self.forced_resident) |index| solved.decision = matcher.decisionFor(&job, index);
            while (self.callbacks_seen.load(.acquire) < issued + self.min_callbacks and !self.stop.load(.acquire)) {
                std.Thread.yield() catch {};
            }
            if (solved.decision) |d| _ = self.core.decisions.push(d);
            _ = self.solved.fetchAdd(1, .monotonic);
        }
    }
};

pub const Paced = struct {
    /// Callbacks that started more than one period after their slot: the
    /// device would have underrun.
    underruns: u64 = 0,
    callbacks: u64 = 0,
};

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

/// Run the core over `input` with callbacks released on a wall-clock
/// schedule, one every `period` nanoseconds (0 runs flat out). Writes each
/// callback's duration into `callback_ns`, which must hold one entry per
/// block. `callbacks_seen` is advanced after every callback.
pub fn runPaced(
    io: std.Io,
    core: *Core,
    bank: *const Bank,
    input: []const f32,
    output: []f32,
    rec: *contracts.causality.Recorder,
    period: u64,
    callback_ns: []u64,
    callbacks_seen: *std.atomic.Value(u64),
) Paced {
    std.debug.assert(input.len % block == 0 and output.len == input.len and callback_ns.len == input.len / block);
    var result: Paced = .{};
    var slot = nowNs(io);
    var i: usize = 0;
    while (i < input.len) : (i += block) {
        if (period != 0) {
            slot += period;
            var now = nowNs(io);
            if (now > slot + period) {
                result.underruns += 1;
                slot = now; // never catch up by bunching callbacks
            }
            while (now < slot) : (now = nowNs(io)) std.atomic.spinLoopHint();
        }
        const begin = nowNs(io);
        rec.delivered_end = @intCast(i + block);
        core.process(bank, @intCast(i), input[i..][0..block], output[i..][0..block], rec);
        callback_ns[i / block] = @intCast(nowNs(io) - begin);
        _ = callbacks_seen.fetchAdd(1, .release);
        result.callbacks += 1;
    }
    return result;
}

pub const Percentiles = struct { count: u64, p50: f64, p95: f64, p99: f64, max: f64 };

/// Sorts `values` in place.
pub fn percentiles(comptime T: type, values: []T) Percentiles {
    if (values.len == 0) return .{ .count = 0, .p50 = 0, .p95 = 0, .p99 = 0, .max = 0 };
    std.mem.sort(T, values, {}, std.sort.asc(T));
    const pick = struct {
        fn at(v: []const T, q: f64) f64 {
            const idx: usize = @intFromFloat(@ceil(q * @as(f64, @floatFromInt(v.len))) - 1);
            return @floatFromInt(v[@min(idx, v.len - 1)]);
        }
    }.at;
    return .{
        .count = values.len,
        .p50 = pick(values, 0.50),
        .p95 = pick(values, 0.95),
        .p99 = pick(values, 0.99),
        .max = @floatFromInt(values[values.len - 1]),
    };
}

test "percentiles use the nearest rank" {
    var v: [100]u64 = undefined;
    for (&v, 0..) |*x, i| x.* = 100 - i;
    const p = percentiles(u64, &v);
    try std.testing.expectEqual(@as(f64, 50), p.p50);
    try std.testing.expectEqual(@as(f64, 95), p.p95);
    try std.testing.expectEqual(@as(f64, 99), p.p99);
    try std.testing.expectEqual(@as(f64, 100), p.max);
}
