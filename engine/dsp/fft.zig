//! Fixed-size radix-2 FFT. Tables are built at compile time, so a
//! transform needs no setup, no state and no allocator.

const std = @import("std");

pub fn Fft(comptime n: usize) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(n) and n >= 4);
    return struct {
        pub const size = n;
        pub const bins = n / 2 + 1;

        const Tables = struct {
            cos: [n / 2]f32,
            sin: [n / 2]f32,
            rev: [n]u16,
        };

        const tables: Tables = blk: {
            @setEvalBranchQuota(200 * n);
            var t: Tables = undefined;
            for (0..n / 2) |k| {
                const a = 2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n));
                t.cos[k] = @floatCast(@cos(a));
                t.sin[k] = @floatCast(@sin(a));
            }
            const bits = std.math.log2_int(usize, n);
            for (0..n) |i| {
                var r: usize = 0;
                for (0..bits) |b| r |= ((i >> b) & 1) << (bits - 1 - b);
                t.rev[i] = r;
            }
            break :blk t;
        };

        /// In-place forward transform of re + i·im.
        pub fn forward(re: *[n]f32, im: *[n]f32) void {
            for (0..n) |i| {
                const j = tables.rev[i];
                if (j > i) {
                    std.mem.swap(f32, &re[i], &re[j]);
                    std.mem.swap(f32, &im[i], &im[j]);
                }
            }
            var half: usize = 1;
            while (half < n) : (half *= 2) {
                const step = n / (2 * half);
                var start: usize = 0;
                while (start < n) : (start += 2 * half) {
                    for (0..half) |k| {
                        const wr = tables.cos[k * step];
                        const wi = -tables.sin[k * step];
                        const a = start + k;
                        const b = a + half;
                        const tr = re[b] * wr - im[b] * wi;
                        const ti = re[b] * wi + im[b] * wr;
                        re[b] = re[a] - tr;
                        im[b] = im[a] - ti;
                        re[a] += tr;
                        im[a] += ti;
                    }
                }
            }
        }

        /// Power spectrum of a real signal already placed in `re` (the
        /// rest zero-padded). `im` is scratch. `scale` multiplies every
        /// |X|²; pass 2 / (n · Σw²) to make the bins sum to roughly the
        /// mean square of the windowed signal.
        pub fn power(re: *[n]f32, im: *[n]f32, scale: f32, out: *[bins]f32) void {
            @memset(im, 0);
            forward(re, im);
            for (out, re[0..bins], im[0..bins]) |*p, r, i| p.* = scale * (r * r + i * i);
        }
    };
}

test "a sine lands in its bin and Parseval holds" {
    const F = Fft(64);
    var re: [64]f32 = undefined;
    var im: [64]f32 = undefined;
    var ms: f32 = 0;
    for (&re, 0..) |*x, i| {
        x.* = @sin(2.0 * std.math.pi * 5.0 * @as(f32, @floatFromInt(i)) / 64.0);
        ms += x.* * x.* / 64.0;
    }
    var p: [F.bins]f32 = undefined;
    F.power(&re, &im, 2.0 / (64.0 * 64.0), &p);
    var sum: f32 = 0;
    var peak: usize = 0;
    for (p, 0..) |v, i| {
        sum += v;
        if (v > p[peak]) peak = i;
    }
    try std.testing.expectEqual(@as(usize, 5), peak);
    try std.testing.expectApproxEqAbs(ms, sum, 1e-4);
}
