//! Rolling input history that always exposes its newest samples as one
//! contiguous slice, so descriptors can read "the last N samples" without
//! copying. Fixed storage, no allocation.

const std = @import("std");
const c = @import("contracts");

pub fn History(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        /// Every sample is stored twice, `capacity` apart, so any window
        /// of up to `capacity` samples is contiguous.
        buf: [2 * capacity]f32 = @splat(0),
        pos: usize = 0,
        /// Total samples pushed: the engine-clock position of the next one.
        total: c.Sample = 0,

        pub fn push(self: *Self, block: []const f32) void {
            for (block) |x| {
                self.buf[self.pos] = x;
                self.buf[self.pos + capacity] = x;
                self.pos = (self.pos + 1) % capacity;
            }
            self.total += @intCast(block.len);
        }

        /// Forget everything (after an input gap). `at` is the position of
        /// the next sample.
        pub fn reset(self: *Self, at: c.Sample) void {
            self.* = .{ .total = at };
        }

        /// The newest `n` samples, oldest first. Samples from before the
        /// start or the last reset read as zero.
        pub fn tail(self: *const Self, n: usize) []const f32 {
            std.debug.assert(n <= capacity);
            return self.buf[self.pos + capacity - n ..][0..n];
        }

        /// Samples [begin, end) on the engine clock, or null when they
        /// are no longer (or not yet) held.
        pub fn range(self: *const Self, begin: c.Sample, end: c.Sample) ?[]const f32 {
            if (begin > end or end > self.total or begin < self.total - @as(c.Sample, capacity)) return null;
            const back: usize = @intCast(self.total - begin);
            const len: usize = @intCast(end - begin);
            return self.buf[self.pos + capacity - back ..][0..len];
        }
    };
}

test "tail and range stay contiguous across the wrap" {
    var h: History(8) = .{};
    var next: f32 = 0;
    for (0..5) |_| {
        var block: [3]f32 = undefined;
        for (&block) |*x| {
            x.* = next;
            next += 1;
        }
        h.push(&block);
    }
    try std.testing.expectEqualSlices(f32, &.{ 10, 11, 12, 13, 14 }, h.tail(5));
    try std.testing.expectEqualSlices(f32, &.{ 8, 9, 10 }, h.range(8, 11).?);
    try std.testing.expect(h.range(6, 9) == null); // too old
    try std.testing.expect(h.range(14, 16) == null); // not delivered yet
    h.reset(100);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0 }, h.tail(2));
}
