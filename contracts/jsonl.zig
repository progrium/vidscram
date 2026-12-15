//! JSON-lines trace format used outside the callback.
//!
//! Every line is one flat object whose first key is "type", set to the
//! record's `jsonl_type`, followed by the record's fields in declaration
//! order. Padding fields (names starting with "_") are omitted. Readers
//! ignore unknown fields so lanes may append fields without breaking
//! older readers; removing or renaming a field is a contract change.

const std = @import("std");

/// Write one record and a trailing newline.
pub fn write(w: *std.Io.Writer, value: anytype) !void {
    const T = @TypeOf(value);
    var s: std.json.Stringify = .{ .writer = w, .options = .{} };
    try s.beginObject();
    try s.objectField("type");
    try s.write(T.jsonl_type);
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        if (comptime name[0] == '_') continue;
        try s.objectField(name);
        try s.write(@field(value, name));
    }
    try s.endObject();
    try w.writeByte('\n');
}

/// The "type" of a line, without parsing the rest.
pub fn lineType(arena: std.mem.Allocator, line: []const u8) ![]const u8 {
    const Head = struct { type: []const u8 };
    const h = try std.json.parseFromSliceLeaky(Head, arena, line, .{ .ignore_unknown_fields = true });
    return h.type;
}

/// Parse one line into T. Fails with error.WrongRecordType if the line is
/// another record type. Strings in the result point into `arena`.
pub fn parse(comptime T: type, arena: std.mem.Allocator, line: []const u8) !T {
    if (!std.mem.eql(u8, try lineType(arena, line), T.jsonl_type)) return error.WrongRecordType;
    return std.json.parseFromSliceLeaky(T, arena, line, .{ .ignore_unknown_fields = true });
}

/// Write a whole JSON document (manifest.json, report.json, expected.json).
pub fn writeDocument(w: *std.Io.Writer, value: anytype) !void {
    try w.print("{f}\n", .{std.json.fmt(value, .{ .whitespace = .indent_2 })});
}
