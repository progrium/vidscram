//! Collection contract: the immutable directory produced by `hackz index`.
//!
//! manifest.json holds one `Manifest`. fragments.jsonl (or the binary
//! attacks.idx / body.idx that replace it) holds one `Fragment` per
//! searchable point. Positions inside a source are `source_sample`
//! offsets from that source's first PCM sample; the position in the
//! contiguous audio.pcm is `pcm_start + source_sample`.

const std = @import("std");
const t = @import("types.zig");

/// Bump when the manifest or fragment layout changes. Readers reject any
/// other value.
pub const version: u32 = 1;

/// Bump when descriptor code changes in a way that changes vectors.
/// Owned by perception (B); collections built with another feature
/// version are rejected, never silently mixed.
/// 2: the body index vector became the cue-weighted L1 layout
/// (`dsp.body.indexVector`).
pub const feature_version: u32 = 2;

/// Rational time base of a source's original presentation timestamps.
pub const TimeBase = struct {
    num: u32,
    den: u32,
};

/// One proxy frame in frames.pack. `pts` is in the source time base and
/// measured on the original video timeline (before any offset removal).
pub const FrameRef = struct {
    pts: i64,
    byte_offset: u64,
    byte_len: u32,
};

/// How frames.pack entries are encoded.
pub const ProxyCodec = enum { rgb24, jpeg };

pub const Source = struct {
    source_id: t.SourceId,
    /// Source group bit used by Query.active_groups (0..63).
    group: u6 = 0,
    /// Path of the original media relative to the imported media root.
    path: []const u8,
    /// "sha256:<64 hex>" of the original media file bytes.
    hash: []const u8,
    /// Bounds in audio.pcm: [pcm_start, pcm_end). Sources never overlap
    /// and fragments never cross a bound.
    pcm_start: t.Sample,
    pcm_end: t.Sample,
    time_base: TimeBase,
    /// Original PTS (in time_base) of source_sample 0, i.e. the first
    /// decoded audio sample. Preserves the stream offset.
    audio_pts_origin: i64,
    /// Original PTS (in time_base) of the first video frame.
    video_pts_origin: i64,
    /// Proxy frames in presentation order.
    frames: []const FrameRef = &.{},
    /// Proxy encoding and size. 0 means unknown (readers may infer).
    proxy_codec: ProxyCodec = .rgb24,
    proxy_width: u32 = 0,
    proxy_height: u32 = 0,

    pub fn len(self: Source) t.Sample {
        return self.pcm_end - self.pcm_start;
    }

    /// Original-timeline PTS (rounded down, in time_base) of a source sample.
    pub fn ptsOfSample(self: Source, source_sample: t.Sample) i64 {
        const num: i128 = @as(i128, source_sample) * self.time_base.den;
        const den: i128 = @as(i128, t.sample_rate) * self.time_base.num;
        return self.audio_pts_origin + @as(i64, @intCast(@divFloor(num, den)));
    }

    /// Index of the proxy frame whose presentation interval contains the
    /// given source sample, or null before the first frame.
    pub fn frameAt(self: Source, source_sample: t.Sample) ?usize {
        const pts = self.ptsOfSample(source_sample);
        var lo: usize = 0;
        var hi: usize = self.frames.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.frames[mid].pts <= pts) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) null else lo - 1;
    }
};

pub const Manifest = struct {
    version: u32 = version,
    feature_version: u32 = feature_version,
    sample_rate: u32 = t.sample_rate,
    sources: []const Source,

    pub const Error = error{
        IncompatibleCollectionVersion,
        IncompatibleFeatureVersion,
        IncompatibleSampleRate,
        BadSourceBounds,
    };

    /// Reject anything this build cannot use. Call before preloading.
    pub fn validate(self: Manifest) Error!void {
        if (self.version != version) return error.IncompatibleCollectionVersion;
        if (self.feature_version != feature_version) return error.IncompatibleFeatureVersion;
        if (self.sample_rate != t.sample_rate) return error.IncompatibleSampleRate;
        var prev_end: t.Sample = 0;
        for (self.sources) |s| {
            if (s.pcm_start < prev_end or s.pcm_end <= s.pcm_start) return error.BadSourceBounds;
            if (s.time_base.num == 0 or s.time_base.den == 0) return error.BadSourceBounds;
            prev_end = s.pcm_end;
        }
    }

    pub fn source(self: Manifest, id: t.SourceId) ?Source {
        for (self.sources) |s| if (s.source_id == id) return s;
        return null;
    }
};

/// One searchable point. Fixed size, usable directly in index arrays.
pub const Fragment = extern struct {
    pub const jsonl_type = "fragment";

    fragment_id: t.FragmentId,
    source_id: t.SourceId,
    kind: t.Kind,
    _pad: [3]u8 = .{ 0, 0, 0 },
    /// Playback start for attacks (the backtracked rising edge); end of
    /// the observation window for bodies (spec §6: play forward from it).
    source_sample: t.Sample,
    /// Record index into perception.bin (dsp.body.Features, 152 bytes
    /// each), or -1 when absent.
    features_ref: i64 = -1,
    vector: t.Vector,
    _pad2: [4]u8 = @splat(0),
};

test "pts mapping keeps the stream offset" {
    const s: Source = .{
        .source_id = 0,
        .path = "a.mkv",
        .hash = "sha256:00",
        .pcm_start = 0,
        .pcm_end = 48_000,
        .time_base = .{ .num = 1, .den = 1000 },
        .audio_pts_origin = 40,
        .video_pts_origin = 0,
        .frames = &.{
            .{ .pts = 0, .byte_offset = 0, .byte_len = 1 },
            .{ .pts = 33, .byte_offset = 1, .byte_len = 1 },
            .{ .pts = 67, .byte_offset = 2, .byte_len = 1 },
        },
    };
    try std.testing.expectEqual(@as(i64, 40), s.ptsOfSample(0));
    try std.testing.expectEqual(@as(i64, 41), s.ptsOfSample(48));
    try std.testing.expectEqual(@as(?usize, 1), s.frameAt(0));
    try std.testing.expectEqual(@as(?usize, 2), s.frameAt(48 * 27));
}

test "manifest rejects incompatible versions" {
    const m: Manifest = .{ .version = version + 1, .sources = &.{} };
    try std.testing.expectError(error.IncompatibleCollectionVersion, m.validate());
    const f: Manifest = .{ .feature_version = feature_version + 1, .sources = &.{} };
    try std.testing.expectError(error.IncompatibleFeatureVersion, f.validate());
}
