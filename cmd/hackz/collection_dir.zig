//! Load a collection directory written by `hackz index` (or the fixture).

const std = @import("std");
const c = @import("contracts");

/// All memory comes from `arena`.
/// frames.pack is optional here; the video check reports a missing proxy.
pub fn load(arena: std.mem.Allocator, io: std.Io, dir_path: []const u8) !c.engine.Loaded {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    const limit: std.Io.Limit = .limited(1 << 32);
    const manifest = try dir.readFileAlloc(io, "manifest.json", arena, limit);
    const pcm = try dir.readFileAlloc(io, "audio.pcm", arena, limit);
    const frags = dir.readFileAlloc(io, "fragments.jsonl", arena, limit) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    var loaded = try c.engine.Loaded.parse(arena, manifest, pcm, frags);
    try loaded.validate();
    loaded.frames = dir.readFileAlloc(io, "frames.pack", arena, limit) catch |err| switch (err) {
        error.FileNotFound => &.{},
        else => return err,
    };
    return loaded;
}
