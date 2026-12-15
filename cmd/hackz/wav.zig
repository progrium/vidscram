//! Mono 16-bit 48 kHz WAV, the only format replay accepts and writes.

const std = @import("std");
const c = @import("contracts");

pub const Error = error{ NotWav, UnsupportedWav, TruncatedWav };

/// Decode to floats in [-1, 1). Rejects anything but PCM s16 mono 48 kHz.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) (Error || std.mem.Allocator.Error)![]f32 {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.NotWav;
    var pos: usize = 12;
    var fmt_ok = false;
    while (pos + 8 <= bytes.len) {
        const id = bytes[pos..][0..4];
        const len = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
        const body_start = pos + 8;
        if (body_start + len > bytes.len) return error.TruncatedWav;
        const body = bytes[body_start..][0..len];
        if (std.mem.eql(u8, id, "fmt ")) {
            if (len < 16) return error.UnsupportedWav;
            const format = std.mem.readInt(u16, body[0..2], .little);
            const channels = std.mem.readInt(u16, body[2..4], .little);
            const rate = std.mem.readInt(u32, body[4..8], .little);
            const bits = std.mem.readInt(u16, body[14..16], .little);
            if (format != 1 or channels != 1 or rate != c.sample_rate or bits != 16) return error.UnsupportedWav;
            fmt_ok = true;
        } else if (std.mem.eql(u8, id, "data")) {
            if (!fmt_ok) return error.UnsupportedWav;
            const out = try gpa.alloc(f32, len / 2);
            for (out, 0..) |*x, i| x.* = @as(f32, @floatFromInt(std.mem.readInt(i16, body[i * 2 ..][0..2], .little))) / 32768.0;
            return out;
        }
        pos = body_start + len + (len & 1);
    }
    return error.TruncatedWav;
}

/// Encode floats as s16 with clamping and round-half-away.
pub fn encode(gpa: std.mem.Allocator, samples: []const f32) ![]u8 {
    const data_len: u32 = @intCast(samples.len * 2);
    const out = try gpa.alloc(u8, 44 + data_len);
    var w: std.Io.Writer = .fixed(out);
    try w.writeAll("RIFF");
    try w.writeInt(u32, 36 + data_len, .little);
    try w.writeAll("WAVEfmt ");
    try w.writeInt(u32, 16, .little);
    try w.writeInt(u16, 1, .little);
    try w.writeInt(u16, 1, .little);
    try w.writeInt(u32, c.sample_rate, .little);
    try w.writeInt(u32, c.sample_rate * 2, .little);
    try w.writeInt(u16, 2, .little);
    try w.writeInt(u16, 16, .little);
    try w.writeAll("data");
    try w.writeInt(u32, data_len, .little);
    for (samples) |x| try w.writeInt(i16, toI16(x), .little);
    return out;
}

pub fn toI16(x: f32) i16 {
    const v = @max(-1.0, @min(1.0, x)) * 32767.0;
    return @intFromFloat(if (v >= 0) @floor(v + 0.5) else @ceil(v - 0.5));
}

test "wav round trip" {
    const gpa = std.testing.allocator;
    const in = [_]f32{ 0, 0.5, -0.5, 1, -1 };
    const bytes = try encode(gpa, &in);
    defer gpa.free(bytes);
    const back = try decode(gpa, bytes);
    defer gpa.free(back);
    for (in, back) |a, b| try std.testing.expectApproxEqAbs(a, b, 1.0 / 32767.0);
}

test "wav rejects other formats" {
    const gpa = std.testing.allocator;
    const bytes = try encode(gpa, &[_]f32{0});
    defer gpa.free(bytes);
    std.mem.writeInt(u32, bytes[24..28], 44_100, .little);
    try std.testing.expectError(error.UnsupportedWav, decode(gpa, bytes));
}
