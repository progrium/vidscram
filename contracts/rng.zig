//! Pinned PRNG for every seeded artifact (fixtures, synthetic vectors,
//! noise in causality tests). SplitMix64 is implemented here rather than
//! taken from std so that outputs never change with a compiler upgrade.

pub const SplitMix64 = struct {
    state: u64,

    pub fn init(seed: u64) SplitMix64 {
        return .{ .state = seed };
    }

    pub fn next(self: *SplitMix64) u64 {
        self.state +%= 0x9E3779B97F4A7C15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }

    /// Uniform in [0, 1) with 53 bits; uses only exact operations.
    pub fn float(self: *SplitMix64) f64 {
        return @as(f64, @floatFromInt(self.next() >> 11)) * (1.0 / 9007199254740992.0);
    }

    /// Uniform in [-1, 1).
    pub fn signed(self: *SplitMix64) f64 {
        return self.float() * 2.0 - 1.0;
    }
};

test "splitmix reference values" {
    const std = @import("std");
    var r = SplitMix64.init(0);
    try std.testing.expectEqual(@as(u64, 0xE220A8397B1DCDAF), r.next());
    try std.testing.expectEqual(@as(u64, 0x6E789E6AA1B965F4), r.next());
}
