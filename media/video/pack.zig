//! frames.pack access: proxy formats, frame identity and table checks.
//!
//! frames.pack is a concatenation of independently decodable proxy
//! images. The manifest's per-source `frames` table maps each frame's
//! original-timeline PTS to its byte range. Two proxy formats exist:
//!
//!   jpeg   baseline JPEG written by `hackz index` (640×360 by default).
//!   rgb24  raw packed frames, used by the generated fixtures.
//!
//! The manifest names the codec and size per source (`proxy_codec`,
//! `proxy_width`, `proxy_height`). Older manifests leave the size at 0:
//! then a JPEG's size comes from its SOF segment and a raw frame's is
//! inferred as 16:9 from its byte length.

const std = @import("std");
const c = @import("contracts");
const jpeg = @import("jpeg.zig");

pub const Format = enum { jpeg, rgb24 };

pub const Dims = struct {
    width: u16,
    height: u16,

    pub fn rgbBytes(d: Dims) usize {
        return @as(usize, d.width) * d.height * 3;
    }
};

pub const Error = jpeg.Error || error{ FrameOutOfBounds, UnknownProxySize, MixedProxySizes, NoFrames };

pub fn formatOf(bytes: []const u8) Format {
    return if (bytes.len >= 2 and bytes[0] == 0xFF and bytes[1] == 0xD8) .jpeg else .rgb24;
}

/// Size of one proxy frame. `raw_dims` overrides the 16:9 inference.
pub fn dimsOf(bytes: []const u8, raw_dims: ?Dims) Error!Dims {
    switch (formatOf(bytes)) {
        .jpeg => {
            const i = try jpeg.info(bytes);
            return .{ .width = i.width, .height = i.height };
        },
        .rgb24 => {
            if (raw_dims) |d| {
                if (d.rgbBytes() != bytes.len) return error.UnknownProxySize;
                return d;
            }
            if (bytes.len % 3 != 0) return error.UnknownProxySize;
            const px = bytes.len / 3;
            // width = 16k, height = 9k → px = 144k².
            if (px % 144 != 0) return error.UnknownProxySize;
            const k = std.math.sqrt(px / 144);
            if (144 * k * k != px) return error.UnknownProxySize;
            return .{ .width = @intCast(16 * k), .height = @intCast(9 * k) };
        },
    }
}

/// A frame's bytes inside frames.pack.
pub fn frameBytes(pack: []const u8, f: c.collection.FrameRef) Error![]const u8 {
    if (f.byte_offset + f.byte_len > pack.len) return error.FrameOutOfBounds;
    return pack[@intCast(f.byte_offset)..][0..f.byte_len];
}

/// The common proxy size of a collection. Every source with frames must
/// agree; decoded frames are checked against it again.
pub fn collectionDims(m: c.Manifest, pack: []const u8) Error!Dims {
    var out: ?Dims = null;
    for (m.sources) |s| {
        if (s.frames.len == 0) continue;
        const declared: ?Dims = if (s.proxy_width > 0 and s.proxy_height > 0)
            .{ .width = @intCast(s.proxy_width), .height = @intCast(s.proxy_height) }
        else
            null;
        const d = try dimsOf(try frameBytes(pack, s.frames[0]), declared);
        if (declared) |dd| if (!std.meta.eql(dd, d)) return error.MixedProxySizes;
        if (out) |o| if (!std.meta.eql(o, d)) return error.MixedProxySizes;
        out = d;
    }
    return out orelse error.NoFrames;
}

/// Decodes proxy frames of one size into rgb24. Holds fixed scratch.
pub const FrameDecoder = struct {
    dims: Dims,
    jpeg: jpeg.Decoder,

    pub fn init(gpa: std.mem.Allocator, dims: Dims) !FrameDecoder {
        return .{ .dims = dims, .jpeg = try jpeg.Decoder.init(gpa, dims.width, dims.height) };
    }

    pub fn deinit(d: *FrameDecoder) void {
        d.jpeg.deinit();
    }

    pub fn decode(d: *FrameDecoder, bytes: []const u8, rgb: []u8) Error!void {
        switch (formatOf(bytes)) {
            .jpeg => {
                const i = try d.jpeg.decode(bytes, rgb);
                if (i.width != d.dims.width or i.height != d.dims.height) return error.MixedProxySizes;
            },
            .rgb24 => {
                if (bytes.len != d.dims.rgbBytes()) return error.MixedProxySizes;
                @memcpy(rgb[0..bytes.len], bytes);
            },
        }
    }
};

pub const TableError = error{ EmptyFrame, FrameOutOfBounds, OverlappingFrames, PtsNotIncreasing, FirstPtsMismatch };

/// Check one source's frame table: byte ranges inside the pack and
/// disjoint, PTS strictly increasing, first PTS equal to
/// video_pts_origin.
pub fn checkTable(s: c.Source, pack_len: u64) TableError!void {
    if (s.frames.len == 0) return;
    if (s.frames[0].pts != s.video_pts_origin) return error.FirstPtsMismatch;
    for (s.frames, 0..) |f, i| {
        if (f.byte_len == 0) return error.EmptyFrame;
        if (f.byte_offset + f.byte_len > pack_len) return error.FrameOutOfBounds;
        if (i > 0) {
            const p = s.frames[i - 1];
            if (f.pts <= p.pts) return error.PtsNotIncreasing;
            if (f.byte_offset < p.byte_offset + p.byte_len) return error.OverlappingFrames;
        }
    }
}

test "16:9 inference matches the fixture sizes" {
    const tiny: Dims = try dimsOf(&@as([160 * 90 * 3]u8, @splat(0)), null);
    try std.testing.expectEqual(Dims{ .width = 160, .height = 90 }, tiny);
    const long: Dims = try dimsOf(&@as([32 * 18 * 3]u8, @splat(0)), null);
    try std.testing.expectEqual(Dims{ .width = 32, .height = 18 }, long);
    try std.testing.expectError(error.UnknownProxySize, dimsOf(&@as([100]u8, @splat(0)), null));
}
