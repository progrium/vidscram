//! Preallocated single-producer/single-consumer ring for fixed-size
//! contract records inside the engine (spec §7). No allocation, no locks;
//! push fails instead of blocking so the callback never waits.

const std = @import("std");

pub fn Ring(comptime T: type, comptime capacity: usize) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(capacity));
    return struct {
        const Self = @This();

        buf: [capacity]T = undefined,
        head: std.atomic.Value(usize) = .init(0), // next write, producer-owned
        tail: std.atomic.Value(usize) = .init(0), // next read, consumer-owned

        /// Producer side. Returns false when full; the caller counts the drop.
        pub fn push(self: *Self, item: T) bool {
            const h = self.head.load(.monotonic);
            const tl = self.tail.load(.acquire);
            if (h -% tl == capacity) return false;
            self.buf[h & (capacity - 1)] = item;
            self.head.store(h +% 1, .release);
            return true;
        }

        /// Consumer side.
        pub fn pop(self: *Self) ?T {
            const tl = self.tail.load(.monotonic);
            const h = self.head.load(.acquire);
            if (h == tl) return null;
            const item = self.buf[tl & (capacity - 1)];
            self.tail.store(tl +% 1, .release);
            return item;
        }

        pub fn len(self: *const Self) usize {
            return self.head.load(.acquire) -% self.tail.load(.acquire);
        }
    };
}

test "ring preserves order and reports full" {
    var r: Ring(u32, 4) = .{};
    for (0..4) |i| try std.testing.expect(r.push(@intCast(i)));
    try std.testing.expect(!r.push(99));
    for (0..4) |i| try std.testing.expectEqual(@as(?u32, @intCast(i)), r.pop());
    try std.testing.expectEqual(@as(?u32, null), r.pop());
}
