//! Generated percussion for plumbing checks (plan §3, B1): drum-like
//! "sources" and beatbox-like "performers" for kick, snare and hat.
//!
//! These sounds exist so the evaluation runs end to end with known
//! labels. They are not recordings, and results on them say nothing about
//! how the scorer generalizes.

const std = @import("std");
const c = @import("contracts");
const Biquad = @import("dsp").bands.Biquad;

pub const Class = enum(u16) { kick, snare, hat };
pub const class_names = [_][]const u8{ "kick", "snare", "hat" };

pub const Voice = enum { source, performer };

/// Noise-only lead-in before the sound starts.
pub const pre_roll = 480;
pub const sound_len = 7200;
pub const total = pre_roll + sound_len;

const sr: f64 = c.sample_rate;

fn lerp(lo: f64, hi: f64, u: f64) f64 {
    return lo + (hi - lo) * u;
}

fn logLerp(lo: f64, hi: f64, u: f64) f64 {
    return lo * std.math.pow(f64, hi / lo, u);
}

/// A draw that is fixed per source or performer, then nudged ±5% per hit.
const Params = struct {
    persona: c.SplitMix64,
    hit: c.SplitMix64,

    fn u(p: *Params) f64 {
        return std.math.clamp(p.persona.float() + 0.05 * p.hit.signed(), 0, 1);
    }
};

/// Render one hit. `persona_seed` fixes the instrument or the performer's
/// way of making the sound; `hit_seed` varies the take.
pub fn render(out: *[total]f32, class: Class, voice: Voice, persona_seed: u64, hit_seed: u64) void {
    var p: Params = .{
        .persona = .init(persona_seed ^ (0x9E37 *% (@as(u64, @backingInt(class)) + 1))),
        .hit = .init(hit_seed),
    };
    var noise = c.SplitMix64.init(hit_seed ^ 0xA5A5_5A5A_0F0F_F0F0);
    // Sources are clean recordings; performers bring room noise.
    const floor: f64 = if (voice == .source) 2.5e-4 else logLerp(1e-3, 8e-3, p.u());
    for (out) |*x| x.* = @floatCast(floor * noise.signed());
    const level = if (voice == .source) lerp(0.25, 0.8, p.hit.float()) else logLerp(0.08, 0.8, p.hit.float());
    const y = out[pre_roll..];

    switch (voice) {
        .source => switch (class) {
            .kick => {
                const f_end = logLerp(45, 70, p.u());
                const f_start = logLerp(120, 250, p.u());
                const sweep = logLerp(0.008, 0.025, p.u());
                const decay = logLerp(0.05, 0.15, p.u());
                const click = lerp(0, 0.8, p.u());
                var phase = lerp(0, 0.25, p.u());
                for (y, 0..) |*o, i| {
                    const t = @as(f64, @floatFromInt(i)) / sr;
                    phase += (f_end + (f_start - f_end) * @exp(-t / sweep)) / sr;
                    const v = @exp(-t / decay) * @sin(2 * std.math.pi * phase) + click * @exp(-t / 0.001) * noise.signed();
                    o.* += @floatCast(level * v);
                }
            },
            .snare => {
                const f = logLerp(160, 250, p.u());
                const tone_level = lerp(0.3, 0.6, p.u());
                const tone_decay = logLerp(0.03, 0.06, p.u());
                var bp = Biquad.init(.bandpass, @floatCast(logLerp(1200, 7000, p.u())), 0.7);
                const decay = logLerp(0.04, 0.12, p.u());
                for (y, 0..) |*o, i| {
                    const t = @as(f64, @floatFromInt(i)) / sr;
                    const n: f64 = bp.step(@floatCast(noise.signed()));
                    const v = tone_level * @exp(-t / tone_decay) * @sin(2 * std.math.pi * f * t) + 1.5 * @exp(-t / decay) * n;
                    o.* += @floatCast(level * v);
                }
            },
            .hat => {
                var hp = Biquad.init(.highpass, @floatCast(logLerp(3000, 9000, p.u())), 0.7);
                const decay = logLerp(0.01, 0.06, p.u());
                const rise = lerp(0, 0.0005, p.u());
                for (y, 0..) |*o, i| {
                    const t = @as(f64, @floatFromInt(i)) / sr;
                    const ramp = if (rise > 0) @min(1.0, t / rise) else 1.0;
                    const n: f64 = hp.step(@floatCast(noise.signed()));
                    o.* += @floatCast(level * ramp * @exp(-t / decay) * n);
                }
            },
        },
        .performer => switch (class) {
            // "b": a lip thump under a short low-passed plosive burst.
            .kick => {
                const f_end = logLerp(60, 100, p.u());
                const f_start = logLerp(150, 300, p.u());
                const sweep = logLerp(0.01, 0.03, p.u());
                const decay = logLerp(0.03, 0.08, p.u());
                var lp = Biquad.init(.lowpass, @floatCast(logLerp(2000, 9000, p.u())), 0.7);
                const burst = lerp(0.3, 1.5, p.u());
                const burst_len = logLerp(0.003, 0.008, p.u());
                const rise = logLerp(0.0005, 0.002, p.u());
                var phase: f64 = 0;
                for (y, 0..) |*o, i| {
                    const t = @as(f64, @floatFromInt(i)) / sr;
                    phase += (f_end + (f_start - f_end) * @exp(-t / sweep)) / sr;
                    const n: f64 = lp.step(@floatCast(noise.signed()));
                    const v = @exp(-t / decay) * @sin(2 * std.math.pi * phase) + burst * @exp(-t / burst_len) * n;
                    o.* += @floatCast(level * @min(1.0, t / rise) * v);
                }
            },
            // "pf" / "k": band-passed noise, sometimes with a little voice.
            .snare => {
                var bp = Biquad.init(.bandpass, @floatCast(logLerp(800, 6000, p.u())), @floatCast(logLerp(0.4, 1.5, p.u())));
                const rise = logLerp(0.001, 0.005, p.u());
                const decay = logLerp(0.04, 0.1, p.u());
                const tone_level = lerp(0, 0.25, p.u());
                const f = logLerp(150, 300, p.u());
                for (y, 0..) |*o, i| {
                    const t = @as(f64, @floatFromInt(i)) / sr;
                    const n: f64 = bp.step(@floatCast(noise.signed()));
                    const v = 1.5 * n + tone_level * @sin(2 * std.math.pi * f * t);
                    o.* += @floatCast(level * @min(1.0, t / rise) * @exp(-t / decay) * v);
                }
            },
            // "ts": high-passed noise that swells in over a few milliseconds.
            .hat => {
                var hp = Biquad.init(.highpass, @floatCast(logLerp(2500, 7000, p.u())), 0.7);
                const rise = logLerp(0.002, 0.008, p.u());
                const decay = logLerp(0.03, 0.08, p.u());
                for (y, 0..) |*o, i| {
                    const t = @as(f64, @floatFromInt(i)) / sr;
                    const n: f64 = hp.step(@floatCast(noise.signed()));
                    o.* += @floatCast(level * @min(1.0, t / rise) * @exp(-t / decay) * n);
                }
            },
        },
    }
    for (out) |*x| x.* = std.math.clamp(x.*, -1, 1);
}

test "rendering is deterministic and the sound starts after the pre-roll" {
    var a: [total]f32 = undefined;
    var b: [total]f32 = undefined;
    for (std.enums.values(Class)) |class| for (std.enums.values(Voice)) |voice| {
        render(&a, class, voice, 3, 9);
        render(&b, class, voice, 3, 9);
        try std.testing.expectEqualSlices(f32, &a, &b);
        render(&b, class, voice, 3, 10);
        try std.testing.expect(!std.mem.eql(f32, &a, &b));
        var pre: f32 = 0;
        var post: f32 = 0;
        for (a[0..pre_roll]) |x| pre = @max(pre, @abs(x));
        for (a[pre_roll..][0..960]) |x| post = @max(post, @abs(x));
        try std.testing.expect(pre < 0.01 and post > 2 * pre);
    };
}
