//! `zig build fixtures` entry point: writes every fixture into the
//! directory given as the only argument.

const std = @import("std");
const tiny = @import("tiny.zig");
const long = @import("long.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 3 and (std.mem.eql(u8, args[1], "--long") or std.mem.eql(u8, args[1], "--short"))) {
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(io, args[2]);
        var out = try cwd.openDir(io, args[2], .{});
        defer out.close(io);
        if (std.mem.eql(u8, args[1], "--short")) return long.write(init.gpa, io, out, long.short);
        return long.write(init.gpa, io, out, long.full);
    }
    if (args.len != 2) {
        std.debug.print("usage: gen-fixtures <out-dir> | --golden | --long <out-dir> | --short <out-dir>\n", .{});
        return error.Usage;
    }
    var fx = try tiny.generate(init.gpa);
    defer fx.deinit();

    if (std.mem.eql(u8, args[1], "--golden")) {
        var buf: [4096]u8 = undefined;
        var fw: std.Io.File.Writer = .init(.stdout(), io, &buf);
        const w = &fw.interface;
        try w.writeAll(
            \\//! SHA-256 of every generated fixture file. These pin the generator: a
            \\//! change here is a fixture version change and must be called out to all
            \\//! lanes. Regenerate with `zig build fixtures-golden`.
            \\
            \\pub const tiny = [_][2][]const u8{
            \\
        );
        for (fx.files) |f| {
            var h: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(f.bytes, &h, .{});
            try w.print("    .{{ \"{s}\", \"{s}\" }},\n", .{ f.path, &std.fmt.bytesToHex(h, .lower) });
        }
        try w.writeAll("};\n");
        try w.flush();
        return;
    }

    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, args[1]);
    var out = try cwd.openDir(io, args[1], .{});
    defer out.close(io);
    for (fx.files) |f| {
        if (std.fs.path.dirname(f.path)) |d| try out.createDirPath(io, d);
        try out.writeFile(io, .{ .sub_path = f.path, .data = f.bytes });
    }
}
