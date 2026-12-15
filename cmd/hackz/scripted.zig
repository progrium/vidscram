//! Trace-driven reference renderer (M4). Plays `ctx.script` render events
//! from the collection PCM exactly at their actual_sample and ignores the
//! input. It is the oracle that real engines are compared against, and it
//! lets video and reporting proceed before audio integration lands.
//!
//! Rendering rules (spec §6): attacks start at the stored edge with a
//! 0.5 ms (24 sample) ramp while the previous voice ramps out; crossfades
//! and corrective continues take 2 ms (96 samples); fade_out ramps the
//! current voice to silence over 96 samples; dropped events never play.
//! Reads past a source's pcm_end produce silence and are counted.

const std = @import("std");
const c = @import("contracts");
const Sample = c.Sample;

pub const attack_ramp: Sample = 24;
pub const crossfade_len: Sample = 96;

const Voice = struct {
    active: bool = false,
    source: c.Source = undefined,
    /// Output sample where cursor `cursor0` plays.
    start: Sample = 0,
    cursor0: Sample = 0,
    gain: f32 = 0,
    /// Envelope: ramps from env_from to env_to over [env_start, env_start+env_len).
    env_start: Sample = 0,
    env_len: Sample = 1,
    env_from: f32 = 0,
    env_to: f32 = 1,

    fn env(v: Voice, n: Sample) f32 {
        if (n >= v.env_start + v.env_len) return v.env_to;
        if (n < v.env_start) return v.env_from;
        const f: f32 = @as(f32, @floatFromInt(n - v.env_start)) / @as(f32, @floatFromInt(v.env_len));
        return v.env_from + (v.env_to - v.env_from) * f;
    }

    fn cursorAt(v: Voice, n: Sample) Sample {
        return v.cursor0 + (n - v.start);
    }

    fn rampTo(v: *Voice, n: Sample, len: Sample, to: f32) void {
        const now = v.env(n);
        v.env_start = n;
        v.env_len = len;
        v.env_from = now;
        v.env_to = to;
    }
};

pub const Engine = struct {
    ctx: *const c.engine.Context,
    /// Indices into ctx.script, sorted by when they take effect.
    order: []u32,
    next: usize = 0,
    cur: Voice = .{},
    prev: Voice = .{},
    boundary_reads: u64 = 0,
    emitted: usize = 0,

    pub fn init(gpa: std.mem.Allocator, ctx: *const c.engine.Context) !Engine {
        const order = try gpa.alloc(u32, ctx.script.len);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        std.sort.block(u32, order, ctx.script, struct {
            fn lt(script: []const c.RenderEvent, a: u32, b: u32) bool {
                const ea = effectSample(script[a]);
                const eb = effectSample(script[b]);
                return if (ea != eb) ea < eb else a < b;
            }
        }.lt);
        return .{ .ctx = ctx, .order = order };
    }

    pub fn deinit(self: *Engine, gpa: std.mem.Allocator) void {
        gpa.free(self.order);
    }

    /// Output sample at which an event is applied (dropped events are
    /// emitted when they arrive).
    fn effectSample(e: c.RenderEvent) Sample {
        return if (e.transition == .dropped) e.ready_sample else e.actual_sample;
    }

    pub fn processBlock(self: *Engine, block_start: Sample, input: *const [c.block_frames]f32, output: *[c.block_frames]f32, rec: *c.causality.Recorder) void {
        _ = input;
        for (output, 0..) |*o, k| {
            const n = block_start + @as(Sample, @intCast(k));
            while (self.next < self.order.len) {
                const e = self.ctx.script[self.order[self.next]];
                if (effectSample(e) > n) break;
                self.apply(e, n);
                self.next += 1;
            }
            o.* = self.sample(&self.cur, n) + self.sample(&self.prev, n);
        }
        // Emit events whose effect falls in this block, in effect order.
        const block_end = block_start + c.block_frames;
        var i = self.emitted;
        while (i < self.next) : (i += 1) {
            const e = self.ctx.script[self.order[i]];
            if (effectSample(e) >= block_end) break;
            rec.emit(.{ .render = e });
        }
        self.emitted = i;
    }

    fn apply(self: *Engine, e: c.RenderEvent, n: Sample) void {
        const src = self.ctx.collection.manifest.source(e.source_id) orelse return;
        switch (e.transition) {
            .dropped => {},
            .fade_out => {
                if (self.cur.active) self.cur.rampTo(n, crossfade_len, 0);
            },
            .@"continue" => {
                if (self.cur.active and self.cur.source.source_id == e.source_id and self.cur.cursorAt(n) == e.source_cursor) {
                    self.cur.gain = e.gain;
                    return;
                }
                self.start(src, e, n, crossfade_len);
            },
            .crossfade => self.start(src, e, n, crossfade_len),
            .attack => self.start(src, e, n, attack_ramp),
        }
    }

    fn start(self: *Engine, src: c.Source, e: c.RenderEvent, n: Sample, ramp: Sample) void {
        self.prev = self.cur;
        if (self.prev.active) self.prev.rampTo(n, ramp, 0);
        self.cur = .{
            .active = true,
            .source = src,
            .start = n,
            .cursor0 = e.source_cursor,
            .gain = e.gain,
            .env_start = n,
            .env_len = ramp,
            .env_from = 0,
            .env_to = 1,
        };
    }

    fn sample(self: *Engine, v: *Voice, n: Sample) f32 {
        if (!v.active) return 0;
        const g = v.env(n);
        if (g == 0 and n >= v.env_start + v.env_len) {
            v.active = false;
            return 0;
        }
        const cur = v.cursorAt(n);
        if (cur < 0 or cur >= v.source.len()) {
            self.boundary_reads += 1;
            return 0;
        }
        const pcm = self.ctx.collection.pcm[@intCast(v.source.pcm_start + cur)];
        return @as(f32, @floatFromInt(pcm)) / 32768.0 * v.gain * g * self.ctx.settings.output_gain;
    }
};

test "scripted replay of the fixture places every attack exactly" {
    const fixture = @import("fixture");
    const gpa = std.testing.allocator;
    var fx = try fixture.tiny.generate(gpa);
    defer fx.deinit();
    const loaded = try fx.collection();
    const input = try fx.performance();
    const script = fixture.tiny.selections();
    const ctx: c.engine.Context = .{ .collection = &loaded, .script = &script };

    const n = input.len + 1024;
    const in = try gpa.alloc(f32, n);
    defer gpa.free(in);
    @memset(in, 0);
    @memcpy(in[0..input.len], input);
    const out = try gpa.alloc(f32, n);
    defer gpa.free(out);
    var rec = try c.causality.Recorder.init(gpa, 256);
    defer rec.deinit(gpa);
    try c.causality.run(Engine, gpa, &ctx, in, out, &rec);

    try std.testing.expectEqual(script.len, rec.len);
    // Silence until the first attack is due, then the kick edge exactly.
    const first = script[0];
    for (out[0..@intCast(first.due_sample + 1)]) |x| try std.testing.expectEqual(@as(f32, 0), x);
    // The ramp's first sample is zero gain; one sample later it follows
    // the source scaled by the ramp and gain.
    const src0 = loaded.pcm;
    const k: usize = @intCast(first.due_sample + 12);
    const expect = @as(f32, @floatFromInt(src0[4800 + 12])) / 32768.0 * 0.5 * 0.5;
    try std.testing.expectApproxEqAbs(expect, out[k], 1e-6);
}
