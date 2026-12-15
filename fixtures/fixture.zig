//! Fixture module. Other lanes import it as `fixture` to get expected
//! positions, layouts and the in-memory generator:
//!
//!     const fx = @import("fixture");
//!     var tiny = try fx.tiny.generate(gpa);
//!     defer tiny.deinit();
//!     const wav = tiny.get("performance.wav").?;

const std = @import("std");
pub const tiny = @import("tiny.zig");
pub const golden = @import("golden.zig");
pub const long = @import("long.zig");
/// Pinned FFmpeg options for the .mkv containers (also read by build.zig).
pub const ffmpeg = @import("ffmpeg.zig");

test {
    std.testing.refAllDecls(@This());
}

test "tiny fixture bytes match the golden hashes" {
    var fx = try tiny.generate(std.testing.allocator);
    defer fx.deinit();
    try std.testing.expectEqual(golden.tiny.len, fx.files.len);
    for (golden.tiny) |g| {
        const bytes = fx.get(g[0]) orelse return error.MissingFixtureFile;
        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &h, .{});
        const hex = std.fmt.bytesToHex(h, .lower);
        std.testing.expectEqualStrings(g[1], &hex) catch |err| {
            std.debug.print("fixture file {s} changed\n", .{g[0]});
            return err;
        };
    }
}
