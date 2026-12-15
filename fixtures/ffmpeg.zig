//! Pinned FFmpeg options for the fixture's .mkv containers. No imports:
//! build.zig reads this file directly.
//!
//! Lossless all-intra FFV1 video and PCM audio keep pixels and samples
//! exact. The video offset is applied with setpts (rawvideo input ignores
//! -itsoffset for the first input in FFmpeg 6) and the audio offset with
//! -itsoffset, so the container carries a known stream offset. Matroska
//! time base is 1/1000. Verified with FFmpeg 6.1.1.
//! Placeholders: {v_off} {a_off} {rgb} {wav} {out}.

pub const args = [_][]const u8{
    "-nostdin",   "-hide_banner", "-loglevel", "error",     "-y",
    "-f",         "rawvideo",     "-pix_fmt",  "rgb24",     "-s",
    "160x90",     "-r",           "30",        "-i",        "{rgb}",
    "-itsoffset", "{a_off}",      "-i",        "{wav}",     "-map",
    "0:v",        "-map",         "1:a",       "-vf",       "setpts=PTS+{v_off}/TB",
    "-c:v",       "ffv1",         "-level",    "3",         "-g",
    "1",          "-pix_fmt",     "bgr0",      "-c:a",      "pcm_s16le",
    "-fflags",    "+bitexact",    "-flags:v",  "+bitexact", "-flags:a",
    "+bitexact",  "-f",           "matroska",  "{out}",
};

pub const Container = struct {
    stem: []const u8,
    video_offset_s: []const u8,
    audio_offset_s: []const u8,
};

pub const containers = [_]Container{
    .{ .stem = "src0", .video_offset_s = "0", .audio_offset_s = "0.040" },
    .{ .stem = "src1", .video_offset_s = "0.100", .audio_offset_s = "0" },
};
