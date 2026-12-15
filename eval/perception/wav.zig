//! Minimal WAV codec for evaluation material: reads 16-bit PCM or 32-bit
//! float at 48 kHz (any channel count, mixed to mono) and writes mono
//! 16-bit PCM. Resampling is FFmpeg's job; other rates are rejected.

const std = @import("std");
const c = @import("contracts");

pub const Error = error{ NotWav, UnsupportedFormat, UnsupportedSampleRate, Truncated };

pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) (Error || std.mem.Allocator.Error)![]f32 {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.NotWav;
    var at: usize = 12;
    var format: u16 = 0;
    var channels: u16 = 0;
    var rate: u32 = 0;
    var bits: u16 = 0;
    while (at + 8 <= bytes.len) {
        const id = bytes[at..][0..4];
        const size = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
        const body = bytes[at + 8 ..];
        if (std.mem.eql(u8, id, "fmt ")) {
            if (size < 16 or body.len < 16) return error.Truncated;
            format = std.mem.readInt(u16, body[0..2], .little);
            channels = std.mem.readInt(u16, body[2..4], .little);
            rate = std.mem.readInt(u32, body[4..8], .little);
            bits = std.mem.readInt(u16, body[14..16], .little);
            // WAVE_FORMAT_EXTENSIBLE keeps the real format in the sub-format GUID.
            if (format == 0xFFFE and size >= 26 and body.len >= 26) format = std.mem.readInt(u16, body[24..26], .little);
        } else if (std.mem.eql(u8, id, "data")) {
            if (channels == 0) return error.NotWav;
            if (rate != c.sample_rate) return error.UnsupportedSampleRate;
            const pcm16 = format == 1 and bits == 16;
            const float32 = format == 3 and bits == 32;
            if (!pcm16 and !float32) return error.UnsupportedFormat;
            const data = body[0..@min(size, body.len)];
            const width: usize = bits / 8;
            const frames = data.len / (width * channels);
            const out = try gpa.alloc(f32, frames);
            for (out, 0..) |*o, i| {
                var acc: f32 = 0;
                for (0..channels) |ch| {
                    const s = data[(i * channels + ch) * width ..][0..width];
                    acc += if (pcm16)
                        @as(f32, @floatFromInt(std.mem.readInt(i16, s[0..2], .little))) * (1.0 / 32768.0)
                    else
                        @as(f32, @bitCast(std.mem.readInt(u32, s[0..4], .little)));
                }
                o.* = acc / @as(f32, @floatFromInt(channels));
            }
            return out;
        }
        at += 8 + size + (size & 1);
    }
    return error.Truncated;
}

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
    for (samples) |s| {
        const v = std.math.clamp(s, -1.0, 1.0) * 32767.0;
        try w.writeInt(i16, @intFromFloat(@round(v)), .little);
    }
    return out;
}

test "wav round trip and rejected formats" {
    const gpa = std.testing.allocator;
    const x = [_]f32{ 0, 0.5, -0.5, 1, -1 };
    const bytes = try encode(gpa, &x);
    defer gpa.free(bytes);
    const y = try decode(gpa, bytes);
    defer gpa.free(y);
    for (x, y) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-4);

    const bad = try gpa.dupe(u8, bytes);
    defer gpa.free(bad);
    std.mem.writeInt(u32, bad[24..28], 44_100, .little);
    try std.testing.expectError(error.UnsupportedSampleRate, decode(gpa, bad));
    try std.testing.expectError(error.NotWav, decode(gpa, "hello, not a wav"));
}
