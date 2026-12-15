//! Engine entry point shared by replay, live mode and the causality
//! harness. Replay and live feed the same engine 64-frame blocks; only the
//! device adapter differs.
//!
//!     pub const Engine = struct {
//!         pub fn init(gpa: std.mem.Allocator, ctx: *const Context) !Engine;
//!         pub fn deinit(self: *Engine, gpa: std.mem.Allocator) void;
//!         pub fn processBlock(self: *Engine, block_start: Sample,
//!             input: *const [block_frames]f32, output: *[block_frames]f32,
//!             rec: *causality.Recorder) void;
//!     };
//!
//! Allocate everything in init. processBlock must not allocate, lock, log
//! or touch files. Emit every Query, Candidate and RenderEvent through
//! `rec.emit`; replay writes them to trace.jsonl in emission order.
//! Input and output are mono floats in [-1, 1]. Output is wet only.

const std = @import("std");
const t = @import("types.zig");
const collection = @import("collection.zig");

/// A collection loaded into memory. Read-only during a run.
pub const Loaded = struct {
    manifest: collection.Manifest,
    /// audio.pcm as samples; source s occupies pcm[s.pcm_start..s.pcm_end].
    pcm: []const i16,
    /// fragments.jsonl (or the binary indexes once they exist).
    fragments: []const collection.Fragment,
    /// frames.pack bytes, or empty when video is not loaded.
    frames: []const u8 = &.{},

    pub const Error = collection.Manifest.Error || error{ PcmSizeMismatch, FragmentOutOfBounds, MissingFrames, FrameOutOfBounds };

    /// Check that every part agrees with the manifest. Call before arming.
    pub fn validate(self: Loaded) Error!void {
        try self.manifest.validate();
        const srcs = self.manifest.sources;
        const end: t.Sample = if (srcs.len == 0) 0 else srcs[srcs.len - 1].pcm_end;
        if (self.pcm.len != end) return error.PcmSizeMismatch;
        for (self.fragments) |f| {
            const s = self.manifest.source(f.source_id) orelse return error.FragmentOutOfBounds;
            if (f.source_sample < 0 or f.source_sample >= s.len()) return error.FragmentOutOfBounds;
        }
    }

    /// Additionally require every frame reference to point into `frames`.
    pub fn validateFrames(self: Loaded) Error!void {
        for (self.manifest.sources) |s| {
            if (s.frames.len > 0 and self.frames.len == 0) return error.MissingFrames;
            for (s.frames) |f| if (f.byte_offset + f.byte_len > self.frames.len) return error.FrameOutOfBounds;
        }
    }

    /// Samples of one source.
    pub fn sourcePcm(self: Loaded, s: collection.Source) []const i16 {
        return self.pcm[@intCast(s.pcm_start)..@intCast(s.pcm_end)];
    }

    /// Parse the three collection files from memory. Strings and slices
    /// point into `arena`.
    pub fn parse(arena: std.mem.Allocator, manifest_json: []const u8, pcm_bytes: []const u8, fragments_jsonl: []const u8) !Loaded {
        const manifest = try std.json.parseFromSliceLeaky(collection.Manifest, arena, manifest_json, .{ .ignore_unknown_fields = true });
        if (pcm_bytes.len % 2 != 0) return error.PcmSizeMismatch;
        const pcm = try arena.alloc(i16, pcm_bytes.len / 2);
        for (pcm, 0..) |*s, i| s.* = std.mem.readInt(i16, pcm_bytes[i * 2 ..][0..2], .little);
        var frags: std.ArrayList(collection.Fragment) = .empty;
        var it = std.mem.tokenizeScalar(u8, fragments_jsonl, '\n');
        while (it.next()) |line| try frags.append(arena, try @import("jsonl.zig").parse(collection.Fragment, arena, line));
        return .{ .manifest = manifest, .pcm = pcm, .fragments = frags.items };
    }
};

pub const Preset = enum { percussion, speech, melody };

/// How the engine picks what to play.
pub const Mode = enum {
    /// The original Scrambled Hackz scheme (engine/audio/beats.zig): the
    /// source cut into sixteenth notes, the performance cut into slices
    /// of that length, and each slice answered one slice later by the
    /// whole sixteenth that sounds most like it. The command line's
    /// default.
    beats,
    /// Re-match every 5 ms against any position in the collection; cut
    /// when something closer turns up (the continuity knob prices cuts).
    scramble,
    /// Each hit picks a source unit (an indexed onset) and re-picks it
    /// only at 5, 10, 25, 50 and 100 ms, comparing the performance since
    /// its onset with each unit's opening of the same length. After
    /// 100 ms the unit plays on. Longer stretches of the source survive.
    units,
    /// Replay only: the closest 10 ms of source for every 10 ms of input,
    /// planned with the whole performance in view. It looks ahead, so it
    /// cannot run live.
    ideal,
};

pub const Settings = struct {
    mode: Mode = .scramble,
    preset: Preset = .percussion,
    /// Continuity knob, scales cut cost (spec §6).
    continuity: f32 = 0.10,
    /// Output gain, linear.
    output_gain: f32 = 1.0,
    /// Gate threshold, linear amplitude.
    gate_threshold: f32 = 0.01,
    pitch_influence: f32 = 1.0,
    /// Source groups enabled for search.
    active_groups: t.GroupMask = .all,
};

pub const Context = struct {
    collection: *const Loaded,
    settings: Settings = .{},
    /// Scripted selections for trace-driven replay (M4). Engines that make
    /// their own decisions ignore it.
    script: []const @import("render_event.zig").RenderEvent = &.{},
};
