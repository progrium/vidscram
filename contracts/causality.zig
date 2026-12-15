//! Causality test harness (plan §2).
//!
//! Run an engine twice over the same input, once intact and once with
//! every sample from `cut` onward replaced by seeded noise. Everything the
//! engine emitted while only samples before `cut` had been delivered, and
//! every output sample before `cut`, must be bit-identical. Every emitted
//! record must also have observation_end <= samples delivered so far.
//!
//! Engine shape: see engine.zig. `ctx` is passed to E.init unchanged.
//!
//! processBlock is called after the block's input has been delivered, so
//! rec.delivered_end == block_start + block_frames during the call.

const std = @import("std");
const t = @import("types.zig");
const Query = @import("query.zig").Query;
const RenderEvent = @import("render_event.zig").RenderEvent;
const Candidate = @import("candidate.zig").Candidate;
const SplitMix64 = @import("rng.zig").SplitMix64;
const engine = @import("engine.zig");

pub const Payload = union(enum) {
    query: Query,
    candidate: Candidate,
    render: RenderEvent,

    fn eql(a: Payload, b: Payload) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .query => |q| std.mem.eql(u8, std.mem.asBytes(&q), std.mem.asBytes(&b.query)),
            .candidate => |c| c.eql(b.candidate),
            .render => |r| std.mem.eql(u8, std.mem.asBytes(&r), std.mem.asBytes(&b.render)),
        };
    }

    fn observationEnd(p: Payload) ?t.Sample {
        return switch (p) {
            .query => |q| q.observation_end,
            .render => |r| r.observation_end,
            .candidate => null,
        };
    }
};

pub const Record = struct {
    /// Samples delivered when the record was emitted.
    emitted_at: t.Sample,
    payload: Payload,
};

/// Preallocated record sink. Never allocates after init.
pub const Recorder = struct {
    records: []Record,
    len: usize = 0,
    overflow: bool = false,
    delivered_end: t.Sample = 0,

    pub fn init(gpa: std.mem.Allocator, capacity: usize) !Recorder {
        return .{ .records = try gpa.alloc(Record, capacity) };
    }

    pub fn deinit(self: *Recorder, gpa: std.mem.Allocator) void {
        gpa.free(self.records);
    }

    pub fn emit(self: *Recorder, p: Payload) void {
        if (self.len == self.records.len) {
            self.overflow = true;
            return;
        }
        self.records[self.len] = .{ .emitted_at = self.delivered_end, .payload = p };
        self.len += 1;
    }

    pub fn items(self: *const Recorder) []const Record {
        return self.records[0..self.len];
    }
};

pub const Result = struct {
    /// Records compared (emitted before cut).
    compared: usize,
    output_samples_compared: usize,
};

pub const Failure = error{
    /// A record claims evidence that had not been delivered yet.
    FutureObservation,
    /// A record emitted before the cut differs between runs.
    DecisionChanged,
    /// Different number of records emitted before the cut.
    DecisionCountChanged,
    /// Output before the cut differs between runs.
    OutputChanged,
    RecorderOverflow,
};

/// Replace input[cut..] with seeded uniform noise in [-1, 1).
pub fn scrambleFuture(input: []f32, cut: usize, seed: u64) void {
    var rng = SplitMix64.init(seed);
    for (input[cut..]) |*s| s.* = @floatCast(rng.signed());
}

/// Feed `input` through a fresh engine in 64-frame blocks. Exposed so
/// replay and the harness drive engines identically.
pub fn run(comptime E: type, gpa: std.mem.Allocator, ctx: *const engine.Context, input: []const f32, output: []f32, rec: *Recorder) !void {
    return runUntil(E, gpa, ctx, input, output, rec, input.len);
}

/// `run`, stopping before the block that starts at `end` (rounded up to a
/// block boundary). `output[end..]` is left untouched.
fn runUntil(comptime E: type, gpa: std.mem.Allocator, ctx: *const engine.Context, input: []const f32, output: []f32, rec: *Recorder, end: usize) !void {
    var e = try E.init(gpa, ctx);
    defer e.deinit(gpa);
    const bf = t.block_frames;
    std.debug.assert(input.len % bf == 0 and output.len == input.len);
    var i: usize = 0;
    while (i < input.len and i < end) : (i += bf) {
        rec.delivered_end = @intCast(i + bf);
        e.processBlock(@intCast(i), input[i..][0..bf], output[i..][0..bf], rec);
    }
    if (rec.overflow) return error.RecorderOverflow;
    try checkObservations(rec.items());
}

fn checkObservations(records: []const Record) Failure!void {
    for (records) |r| {
        if (r.payload.observationEnd()) |oe| if (oe > r.emitted_at) return error.FutureObservation;
    }
}

/// Generous record budget: a few records per block.
pub fn recorder_capacity(samples: usize) usize {
    return 4096 + 8 * (samples / t.block_frames);
}

/// Check one engine for causality at one cut point. `input.len` must be a
/// multiple of block_frames.
pub fn expectCausal(comptime E: type, gpa: std.mem.Allocator, ctx: *const engine.Context, input: []const f32, cut: usize, seed: u64) !Result {
    const out_a = try gpa.alloc(f32, input.len);
    defer gpa.free(out_a);
    var rec_a = try Recorder.init(gpa, recorder_capacity(input.len));
    defer rec_a.deinit(gpa);
    try run(E, gpa, ctx, input, out_a, &rec_a);
    return expectCausalAgainst(E, gpa, ctx, input, out_a, rec_a.items(), cut, seed);
}

/// `expectCausal` against a finished intact run of `input` (`ref_out`,
/// `ref_records`), for callers that already have one. Only records emitted
/// before the cut and output before it are compared, and those are settled
/// once the block ending at the cut has been processed, so the scrambled
/// run stops there: a cut costs cut/input.len of one run, not two runs.
pub fn expectCausalAgainst(comptime E: type, gpa: std.mem.Allocator, ctx: *const engine.Context, input: []const f32, ref_out: []const f32, ref_records: []const Record, cut: usize, seed: u64) !Result {
    try checkObservations(ref_records);
    const scrambled = try gpa.dupe(f32, input);
    defer gpa.free(scrambled);
    scrambleFuture(scrambled, cut, seed);

    const out_b = try gpa.alloc(f32, input.len);
    defer gpa.free(out_b);
    var rec_b = try Recorder.init(gpa, recorder_capacity(cut + t.block_frames));
    defer rec_b.deinit(gpa);
    try runUntil(E, gpa, ctx, scrambled, out_b, &rec_b, cut);

    const c: t.Sample = @intCast(cut);
    const rec_a = ref_records;
    const rec_bs = rec_b.items();
    var n: usize = 0;
    var ia: usize = 0;
    var ib: usize = 0;
    while (true) {
        const a_live = ia < rec_a.len and rec_a[ia].emitted_at <= c;
        const b_live = ib < rec_bs.len and rec_bs[ib].emitted_at <= c;
        if (a_live != b_live) return error.DecisionCountChanged;
        if (!a_live) break;
        if (!rec_a[ia].payload.eql(rec_bs[ib].payload)) return error.DecisionChanged;
        ia += 1;
        ib += 1;
        n += 1;
    }
    if (!std.mem.eql(u8, std.mem.sliceAsBytes(ref_out[0..cut]), std.mem.sliceAsBytes(out_b[0..cut])))
        return error.OutputChanged;
    return .{ .compared = n, .output_samples_compared = cut };
}

// ---------------------------------------------------------------------------
// Harness self-test with a toy engine and a deliberately cheating one.

/// Minimal reference engine: emits an attack query once block energy
/// crosses a threshold, and a render event scheduled schedule_offset later.
const ToyEngine = struct {
    next_id: t.EventId = 1,
    armed: bool = true,
    /// Test-only: total input length; when set, the engine cheats by
    /// reading past the end of the block it was given.
    peek_len: ?usize = null,

    pub fn init(_: std.mem.Allocator, _: *const engine.Context) !ToyEngine {
        return .{};
    }
    pub fn deinit(_: *ToyEngine, _: std.mem.Allocator) void {}

    pub fn processBlock(self: *ToyEngine, block_start: t.Sample, input: *const [t.block_frames]f32, output: *[t.block_frames]f32, rec: *Recorder) void {
        output.* = input.*; // stand-in for rendering
        var onset: ?usize = null;
        for (input, 0..) |s, k| if (@abs(s) > 0.5) {
            onset = k;
            break;
        };
        // A cheating engine looks one block into the future.
        if (self.peek_len) |total| {
            const next_end: usize = @intCast(block_start + 2 * t.block_frames);
            if (onset == null and next_end <= total) {
                const ahead: [*]const f32 = input;
                for (ahead[t.block_frames .. 2 * t.block_frames]) |s| if (@abs(s) > 0.5) {
                    onset = 0;
                };
            }
        }
        if (onset) |k| {
            if (!self.armed) return;
            self.armed = false;
            const on = block_start + @as(t.Sample, @intCast(k));
            const obs = block_start + t.block_frames;
            rec.emit(.{ .query = .{
                .event_id = self.next_id,
                .observation_end = obs,
                .onset_sample = on,
                .deadline = on + t.schedule_offset,
                .active_groups = .all,
                .kind = .attack,
                .vector = .init(&@as([t.attack_dims]f32, @splat(0))),
            } });
            rec.emit(.{ .render = .{
                .event_id = self.next_id,
                .observation_end = obs,
                .ready_sample = obs,
                .due_sample = on + t.schedule_offset,
                .actual_sample = on + t.schedule_offset,
                .source_id = 0,
                .transition = .attack,
                .fallback = .none,
                .source_cursor = 0,
                .gain = 1,
            } });
            self.next_id += 1;
        } else self.armed = true;
    }
};

const empty_collection: engine.Loaded = .{ .manifest = .{ .sources = &.{} }, .pcm = &.{}, .fragments = &.{} };
const empty_ctx: engine.Context = .{ .collection = &empty_collection };

fn testInput(buf: []f32) void {
    @memset(buf, 0);
    for ([_]usize{ 1000, 3000, 5000 }) |p| buf[p] = 0.9;
}

test "causal engine passes at every block boundary" {
    var input: [64 * 128]f32 = undefined;
    testInput(&input);
    var cut: usize = 0;
    while (cut <= input.len) : (cut += t.block_frames) {
        _ = try expectCausal(ToyEngine, std.testing.allocator, &empty_ctx, &input, cut, 0xC0FFEE);
    }
}

const CheatingEngine = struct {
    inner: ToyEngine,
    pub fn init(gpa: std.mem.Allocator, ctx: *const engine.Context) !CheatingEngine {
        var e: CheatingEngine = .{ .inner = try ToyEngine.init(gpa, ctx) };
        e.inner.peek_len = 64 * 128;
        return e;
    }
    pub fn deinit(_: *CheatingEngine, _: std.mem.Allocator) void {}
    pub fn processBlock(self: *CheatingEngine, bs: t.Sample, in: *const [t.block_frames]f32, out: *[t.block_frames]f32, rec: *Recorder) void {
        self.inner.processBlock(bs, in, out, rec);
    }
};

test "harness catches an engine that reads the future" {
    var input: [64 * 128]f32 = undefined;
    testInput(&input);
    // Somewhere the cheater fires one block early on intact input but not
    // on noise (or the reverse), so its pre-cut decisions differ.
    var caught = false;
    var cut: usize = 0;
    while (cut <= input.len) : (cut += t.block_frames) {
        _ = expectCausal(CheatingEngine, std.testing.allocator, &empty_ctx, &input, cut, 0xC0FFEE) catch {
            caught = true;
            break;
        };
    }
    try std.testing.expect(caught);
}
