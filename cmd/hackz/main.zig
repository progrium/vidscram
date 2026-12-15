//! `hackz` command line. Subcommands are wired by the integration lane
//! as the engine lanes land; until then they report "not implemented"
//! with exit code 2 so scripts can tell a stub from a failure.

const std = @import("std");
const build_options = @import("build_options");
pub const contracts = @import("contracts");
pub const audio = @import("audio");
pub const clock = @import("clock");
pub const dsp = @import("dsp");
pub const search = @import("search");
pub const media_import = @import("media_import");
pub const video = @import("video");

const usage =
    \\usage: hackz <command> [args]
    \\
    \\  index  <media-dir> --out <collection>      build a collection
    \\  replay <collection> <performance.wav> --out <run>
    \\  live   <collection> [--buffer 64]          macOS only
    \\  report <run>                               write report.json
    \\  version                                    print version info
    \\
;

const Command = enum { index, replay, live, report, version, help };

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buf: [1024]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    const out = &fw.interface;
    defer out.flush() catch {};

    if (args.len < 2) {
        try out.writeAll(usage);
        return 64;
    }
    const cmd = std.meta.stringToEnum(Command, args[1]) orelse {
        try out.print("unknown command: {s}\n{s}", .{ args[1], usage });
        return 64;
    };
    switch (cmd) {
        .help => try out.writeAll(usage),
        .version => try out.print(
            "hackz {s}\nzig {s}\ncollection v{d} features v{d} report v{d}\n",
            .{ build_options.version, @import("builtin").zig_version_string, contracts.collection.version, contracts.collection.feature_version, contracts.run_report.version },
        ),
        else => {
            try out.print("hackz {s}: not implemented yet\n", .{@tagName(cmd)});
            return 2;
        },
    }
    return 0;
}

test {
    std.testing.refAllDecls(@This());
}
