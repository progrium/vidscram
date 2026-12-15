//! Shared scalar types and constants for every contract.
//!
//! Clock rule: every position is an integer count of 48 kHz sample frames
//! unless a field name says otherwise (`*_pts` uses the source time base,
//! `*_ns` is measured wall time). Simulated sample time and measured wall
//! time are never mixed in one field.

const std = @import("std");

pub const sample_rate: u32 = 48_000;

/// Frames per engine callback block. Replay and live mode both feed the
/// engine in blocks of exactly this size.
pub const block_frames: u32 = 64;

/// Fixed software delay from captured input sample to scheduled output
/// sample (spec §3). due_sample = onset_sample + schedule_offset in the
/// fake device; the real device adds its measured path on top.
pub const schedule_offset: Sample = 384;

/// Samples of evidence an attack decision may use (3.5 ms, spec §5).
pub const attack_prefix: Sample = 168;

/// Body re-selection hop (5 ms, spec §6).
pub const body_hop: Sample = 240;

pub const attack_dims = 12;
pub const body_dims = 32;
pub const max_dims = body_dims;

/// A position or duration in 48 kHz sample frames. Signed so that latency
/// arithmetic (actual - due, deadline - ready) cannot underflow.
///
/// Engine clock: input sample i and output sample i share one duplex
/// counter that starts at 0 when the engine is armed. Block k covers
/// samples [64k, 64k + 64) on both sides.
pub const Sample = i64;

pub const SourceId = u32;
pub const EventId = u64;

/// Index space a vector lives in. Each kind has its own search space;
/// both use L1 distance (contract change after M2, see SCHEMA.md).
pub const Kind = enum(u8) {
    attack = 0,
    body = 1,

    pub fn dims(k: Kind) u8 {
        return switch (k) {
            .attack => attack_dims,
            .body => body_dims,
        };
    }
};

/// Stable 64-bit fragment key (spec §4): derived from the source hash,
/// source sample, feature version and index kind. Serialized in JSON as a
/// 16-digit lowercase hex string so that tools without 64-bit integers
/// (jq, JavaScript) keep it exact.
pub const FragmentId = extern struct {
    value: u64,

    pub fn derive(source_hash: [32]u8, source_sample: Sample, feature_version: u32, kind: Kind) FragmentId {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        h.update("hackz.fragment.v1");
        h.update(&source_hash);
        var buf: [8 + 4 + 1]u8 = undefined;
        std.mem.writeInt(i64, buf[0..8], source_sample, .little);
        std.mem.writeInt(u32, buf[8..12], feature_version, .little);
        buf[12] = @backingInt(kind);
        h.update(&buf);
        var out: [32]u8 = undefined;
        h.final(&out);
        return .{ .value = std.mem.readInt(u64, out[0..8], .little) };
    }

    pub fn order(a: FragmentId, b: FragmentId) std.math.Order {
        return std.math.order(a.value, b.value);
    }

    pub fn jsonStringify(self: FragmentId, jws: anytype) !void {
        var buf: [16]u8 = undefined;
        _ = std.fmt.bufPrint(&buf, "{x:0>16}", .{self.value}) catch unreachable;
        try jws.write(@as([]const u8, &buf));
    }

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !FragmentId {
        const s = try std.json.innerParse([]const u8, allocator, source, options);
        if (s.len != 16) return error.UnexpectedToken;
        const v = std.fmt.parseInt(u64, s, 16) catch return error.UnexpectedToken;
        return .{ .value = v };
    }
};

/// Bitmask of source groups (Source.group, 0..63). JSON form is a
/// 16-digit lowercase hex string, like FragmentId.
pub const GroupMask = extern struct {
    bits: u64,

    pub const all: GroupMask = .{ .bits = ~@as(u64, 0) };

    pub fn has(self: GroupMask, group: u6) bool {
        return (self.bits >> group) & 1 == 1;
    }

    pub fn jsonStringify(self: GroupMask, jws: anytype) !void {
        try (FragmentId{ .value = self.bits }).jsonStringify(jws);
    }

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !GroupMask {
        return .{ .bits = (try FragmentId.jsonParse(allocator, source, options)).value };
    }
};

/// A fixed-capacity feature vector. JSON form is an array of exactly
/// `len` numbers; unused tail entries are zero in ring records.
pub const Vector = extern struct {
    len: u8 = 0,
    _pad: [3]u8 = .{ 0, 0, 0 },
    v: [max_dims]f32 = @splat(0),

    pub fn init(values: []const f32) Vector {
        std.debug.assert(values.len <= max_dims);
        var out: Vector = .{ .len = @intCast(values.len) };
        @memcpy(out.v[0..values.len], values);
        return out;
    }

    pub fn slice(self: *const Vector) []const f32 {
        return self.v[0..self.len];
    }

    pub fn eql(a: Vector, b: Vector) bool {
        return a.len == b.len and std.mem.eql(f32, a.v[0..a.len], b.v[0..b.len]);
    }

    pub fn jsonStringify(self: Vector, jws: anytype) !void {
        try jws.write(self.v[0..self.len]);
    }

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Vector {
        if (try source.next() != .array_begin) return error.UnexpectedToken;
        var out: Vector = .{};
        while (try source.peekNextTokenType() != .array_end) {
            if (out.len == max_dims) return error.LengthMismatch;
            out.v[out.len] = try std.json.innerParse(f32, allocator, source, options);
            out.len += 1;
        }
        _ = try source.next();
        return out;
    }
};

/// An optional cost in [0, 1]. NaN means "cue omitted" (uncertain or not
/// computed); JSON form is a number or null.
pub const Cost = extern struct {
    value: f32 = std.math.nan(f32),

    pub const omitted: Cost = .{};

    pub fn of(v: f32) Cost {
        return .{ .value = v };
    }

    pub fn isValid(self: Cost) bool {
        return !std.math.isNan(self.value);
    }

    pub fn eql(a: Cost, b: Cost) bool {
        return (!a.isValid() and !b.isValid()) or a.value == b.value;
    }

    pub fn jsonStringify(self: Cost, jws: anytype) !void {
        if (self.isValid()) try jws.write(self.value) else try jws.write(null);
    }

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Cost {
        const v = try std.json.innerParse(?f32, allocator, source, options);
        return if (v) |x| .of(x) else .omitted;
    }
};

pub fn hexDigest(digest: [32]u8) [64]u8 {
    return std.fmt.bytesToHex(digest, .lower);
}

test "fragment id is stable and sensitive to every input" {
    const h = @as([32]u8, @splat(7));
    const a = FragmentId.derive(h, 4800, 1, .attack);
    try std.testing.expectEqual(a, FragmentId.derive(h, 4800, 1, .attack));
    try std.testing.expect(a.value != FragmentId.derive(h, 4801, 1, .attack).value);
    try std.testing.expect(a.value != FragmentId.derive(h, 4800, 2, .attack).value);
    try std.testing.expect(a.value != FragmentId.derive(h, 4800, 1, .body).value);
}
