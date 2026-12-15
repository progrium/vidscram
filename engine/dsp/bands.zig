//! Frequency scales, band tables and a biquad. Tables are fixed-size and
//! `TriBank.init` can run at compile time.

const std = @import("std");

pub const sample_rate: f32 = 48_000;

/// ERB-rate (spec §5): 21.4 · log10(1 + 0.00437 f).
pub fn erbRate(hz: f32) f32 {
    return 21.4 * std.math.log10(1.0 + 0.00437 * hz);
}

pub fn mel(hz: f32) f32 {
    return 2595.0 * std.math.log10(1.0 + hz / 700.0);
}

pub const Scale = enum {
    erb,
    mel,

    pub fn of(s: Scale, hz: f32) f32 {
        return switch (s) {
            .erb => erbRate(hz),
            .mel => mel(hz),
        };
    }
};

/// `n_bands` triangular bands with 50% overlap, equally spaced on a
/// warped axis between lo_hz and hi_hz, sampled at the FFT bin centers.
/// With this overlap every bin feeds at most two neighbouring bands, so
/// the table is one (band, weight) pair per bin.
pub fn TriBank(comptime n_bands: usize, comptime n_bins: usize) type {
    return struct {
        const Self = @This();
        pub const bands = n_bands;

        /// First and one-past-last bin with any weight.
        first: u16,
        end: u16,
        /// Segment of the warped axis the bin falls in, 0..n_bands. Segment
        /// s is the rising slope of band s and the falling slope of band
        /// s-1; `frac` is the position inside the segment.
        seg: [n_bins]u8,
        frac: [n_bins]f32,

        pub fn init(scale: Scale, lo_hz: f32, hi_hz: f32, fft_size: usize) Self {
            var self: Self = .{ .first = 0, .end = 0, .seg = @splat(0), .frac = @splat(0) };
            const lo = scale.of(lo_hz);
            const hi = scale.of(hi_hz);
            const step = (hi - lo) / @as(f32, @floatFromInt(n_bands + 1));
            var first: ?usize = null;
            for (0..n_bins) |k| {
                const hz = @as(f32, @floatFromInt(k)) * sample_rate / @as(f32, @floatFromInt(fft_size));
                const pos = (scale.of(hz) - lo) / step; // in [0, n_bands + 1)
                if (pos < 0 or pos >= @as(f32, @floatFromInt(n_bands + 1))) continue;
                if (first == null) first = k;
                self.end = @intCast(k + 1);
                const seg = @floor(pos);
                self.seg[k] = @intFromFloat(seg);
                self.frac[k] = pos - seg;
            }
            self.first = @intCast(first orelse 0);
            return self;
        }

        /// Pool a power spectrum into band energies.
        pub fn apply(self: *const Self, power: *const [n_bins]f32, out: *[n_bands]f32) void {
            @memset(out, 0);
            for (self.first..self.end) |k| {
                const s = self.seg[k];
                const f = self.frac[k];
                if (s < n_bands) out[s] += f * power[k];
                if (s > 0) out[s - 1] += (1.0 - f) * power[k];
            }
        }
    };
}

/// Transposed direct form II biquad (RBJ cookbook coefficients).
pub const Biquad = struct {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
    z1: f32 = 0,
    z2: f32 = 0,

    pub const Kind = enum { lowpass, highpass, bandpass };

    pub fn init(kind: Kind, hz: f32, q: f32) Biquad {
        const w = 2.0 * std.math.pi * hz / sample_rate;
        const cw = @cos(w);
        const alpha = @sin(w) / (2.0 * q);
        const a0 = 1.0 + alpha;
        const b: [3]f32 = switch (kind) {
            .lowpass => .{ (1.0 - cw) / 2.0, 1.0 - cw, (1.0 - cw) / 2.0 },
            .highpass => .{ (1.0 + cw) / 2.0, -(1.0 + cw), (1.0 + cw) / 2.0 },
            .bandpass => .{ alpha, 0, -alpha },
        };
        return .{ .b0 = b[0] / a0, .b1 = b[1] / a0, .b2 = b[2] / a0, .a1 = -2.0 * cw / a0, .a2 = (1.0 - alpha) / a0 };
    }

    pub fn reset(self: *Biquad) void {
        self.z1 = 0;
        self.z2 = 0;
    }

    pub inline fn step(self: *Biquad, x: f32) f32 {
        const y = self.b0 * x + self.z1;
        self.z1 = self.b1 * x - self.a1 * y + self.z2;
        self.z2 = self.b2 * x - self.a2 * y;
        return y;
    }
};

test "triangular bank partitions a flat spectrum" {
    const Bank = TriBank(24, 513);
    const bank = comptime blk: {
        @setEvalBranchQuota(1_000_000);
        break :blk Bank.init(.erb, 80, 16_000, 1024);
    };
    const flat: [513]f32 = @splat(1);
    var out: [24]f32 = undefined;
    bank.apply(&flat, &out);
    var total: f32 = 0;
    for (out) |e| {
        try std.testing.expect(e > 0);
        total += e;
    }
    // Interior bins contribute weight 1 in total; edge slopes lose a little.
    const covered: f32 = @floatFromInt(bank.end - bank.first);
    try std.testing.expect(total <= covered and total > 0.9 * covered);
    // Bands widen with frequency.
    try std.testing.expect(out[23] > out[0]);
}

test "highpass removes a low tone and keeps a high one" {
    var hp = Biquad.init(.highpass, 4000, std.math.sqrt1_2);
    var lo_e: f32 = 0;
    var hi_e: f32 = 0;
    for (0..4800) |i| {
        const y = hp.step(@sin(2.0 * std.math.pi * 200.0 * @as(f32, @floatFromInt(i)) / sample_rate));
        if (i > 480) lo_e += y * y;
    }
    hp.reset();
    for (0..4800) |i| {
        const y = hp.step(@sin(2.0 * std.math.pi * 12000.0 * @as(f32, @floatFromInt(i)) / sample_rate));
        if (i > 480) hi_e += y * y;
    }
    try std.testing.expect(lo_e < 1e-3 * hi_e);
}
