//! Frame identity barcodes for numbered test footage.
//!
//! The fixture layout (fixtures/tiny.zig, fixtures/long.zig) draws a
//! 16-bit code, MSB first, in 16 equal cells across the top ninth of the
//! frame: (source_id << 12) | frame_index, white = 1, black = 0. The D1
//! layout uses 32 cells for (source_id << 24) | frame_index so ten-minute
//! sources fit. Both read back after scaling and lossy coding because the
//! sample point is the middle of each cell and the threshold is mid-gray.

const std = @import("std");

pub const Layout = struct {
    cells: u6,
    index_bits: u5,

    pub const fixture: Layout = .{ .cells = 16, .index_bits = 12 };
    pub const d1: Layout = .{ .cells = 32, .index_bits = 24 };

    pub fn encode(l: Layout, source_id: u32, frame_index: u32) u32 {
        return (source_id << l.index_bits) | (frame_index & l.indexMask());
    }

    pub fn indexMask(l: Layout) u32 {
        return (@as(u32, 1) << l.index_bits) - 1;
    }

    pub fn sourceOf(l: Layout, code: u32) u32 {
        return code >> l.index_bits;
    }

    pub fn indexOf(l: Layout, code: u32) u32 {
        return code & l.indexMask();
    }

    /// Height of the barcode band in pixels.
    pub fn bandHeight(_: Layout, height: usize) usize {
        return @max(1, height / 9);
    }
};

/// Read the code from a packed rgb24 frame.
pub fn read(l: Layout, rgb: []const u8, width: usize, height: usize) u32 {
    const band = l.bandHeight(height);
    const y = band / 2;
    var code: u32 = 0;
    for (0..l.cells) |cell| {
        const x = (2 * cell + 1) * width / (2 * @as(usize, l.cells));
        const px = rgb[(y * width + x) * 3 ..][0..3];
        const lum = @as(u32, px[0]) + px[1] + px[2];
        code = (code << 1) | @intFromBool(lum >= 3 * 128);
    }
    return code;
}

/// Draw the code into a packed rgb24 frame (band rows only).
pub fn draw(l: Layout, code: u32, rgb: []u8, width: usize, height: usize) void {
    const band = l.bandHeight(height);
    for (0..band) |y| for (0..width) |x| {
        const cell = x * l.cells / width;
        const bit = (code >> @intCast(l.cells - 1 - cell)) & 1;
        const v: u8 = if (bit == 1) 255 else 0;
        rgb[(y * width + x) * 3 ..][0..3].* = .{ v, v, v };
    };
}

test "round trip at fixture and proxy sizes" {
    const gpa = std.testing.allocator;
    for ([_][2]usize{ .{ 160, 90 }, .{ 32, 18 }, .{ 640, 360 } }) |dims| {
        const buf = try gpa.alloc(u8, dims[0] * dims[1] * 3);
        defer gpa.free(buf);
        @memset(buf, 40);
        for ([_]Layout{ .fixture, .d1 }) |l| {
            if (l.cells > dims[0]) continue;
            const code = l.encode(1, 1234);
            draw(l, code, buf, dims[0], dims[1]);
            try std.testing.expectEqual(code, read(l, buf, dims[0], dims[1]));
        }
    }
}
