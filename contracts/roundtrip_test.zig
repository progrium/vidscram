//! Contract round-trip tests: every record survives JSONL (or JSON for
//! documents) encode → decode → encode byte-for-byte, and ring records
//! survive a ring unchanged.

const std = @import("std");
const c = @import("contracts.zig");

fn roundTripLine(value: anytype) !void {
    const T = @TypeOf(value);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var a: std.Io.Writer.Allocating = .init(arena);
    try c.jsonl.write(&a.writer, value);
    const line1 = a.written();
    try std.testing.expect(std.mem.indexOfScalar(u8, line1[0 .. line1.len - 1], '\n') == null);
    try std.testing.expect(std.mem.startsWith(u8, line1, "{\"type\":\"" ++ T.jsonl_type ++ "\""));

    const back = try c.jsonl.parse(T, arena, std.mem.trimEnd(u8, line1, "\n"));
    var b: std.Io.Writer.Allocating = .init(arena);
    try c.jsonl.write(&b.writer, back);
    try std.testing.expectEqualStrings(line1, b.written());
}

fn sampleVector(n: usize, seed: u64) c.Vector {
    var rng = c.SplitMix64.init(seed);
    var buf: [c.types.max_dims]f32 = undefined;
    for (buf[0..n]) |*x| x.* = @floatCast(rng.float());
    return .init(buf[0..n]);
}

test "query round trip" {
    const q: c.Query = .{
        .event_id = 42,
        .observation_end = 7232,
        .onset_sample = 7200,
        .deadline = 7200 + 384,
        .active_groups = .{ .bits = 0b101 },
        .kind = .attack,
        .vector = sampleVector(12, 1),
    };
    try std.testing.expect(q.isWellFormed());
    try roundTripLine(q);
    var body = q;
    body.kind = .body;
    body.vector = sampleVector(32, 2);
    try roundTripLine(body);
}

test "candidate round trip with omitted cues" {
    const cand: c.Candidate = .{
        .event_id = 42,
        .fragment_id = .{ .value = 0xFEDC_BA98_7654_3210 },
        .source_id = 1,
        .kind = .body,
        .source_sample = 9600,
        .retrieval_distance = 0.125,
        .perceptual_distance = .of(0.25),
        .costs = .{ .timbre = .of(0.1), .dynamics = .of(0.2), .texture = .of(0.3) },
    };
    try roundTripLine(cand);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var a: std.Io.Writer.Allocating = .init(arena_state.allocator());
    try c.jsonl.write(&a.writer, cand);
    try std.testing.expect(std.mem.indexOf(u8, a.written(), "\"fragment_id\":\"fedcba9876543210\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, a.written(), "\"pitch\":null") != null);
    const back = try c.jsonl.parse(c.Candidate, arena_state.allocator(), std.mem.trimEnd(u8, a.written(), "\n"));
    try std.testing.expect(back.eql(cand));
}

test "render event round trip keeps due and actual exact" {
    const e: c.RenderEvent = .{
        .event_id = 7,
        .observation_end = 7368,
        .ready_sample = 7495,
        .due_sample = 7584,
        .actual_sample = 7584,
        .source_id = 0,
        .transition = .attack,
        .fallback = .none,
        .source_cursor = 4800,
        .gain = 0.75,
    };
    try roundTripLine(e);
    try std.testing.expectEqual(@as(c.Sample, 89), e.slack());
    try std.testing.expectEqual(@as(?c.Sample, 0), e.placementError());
    var dropped = e;
    dropped.transition = .dropped;
    dropped.fallback = .stale_event;
    dropped.actual_sample = -1;
    try roundTripLine(dropped);
    try std.testing.expectEqual(@as(?c.Sample, null), dropped.placementError());
}

test "fragment round trip" {
    const h = @as([32]u8, @splat(3));
    try roundTripLine(c.Fragment{
        .fragment_id = .derive(h, 4800, c.collection.feature_version, .attack),
        .source_id = 0,
        .kind = .attack,
        .source_sample = 4800,
        .vector = sampleVector(12, 3),
    });
}

test "wrong record type is rejected" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.WrongRecordType, c.jsonl.parse(c.Query, arena_state.allocator(), "{\"type\":\"render_event\"}"));
}

fn roundTripDoc(comptime T: type, value: T) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var a: std.Io.Writer.Allocating = .init(arena);
    try c.jsonl.writeDocument(&a.writer, value);
    const back = try std.json.parseFromSliceLeaky(T, arena, a.written(), .{ .ignore_unknown_fields = true });
    var b: std.Io.Writer.Allocating = .init(arena);
    try c.jsonl.writeDocument(&b.writer, back);
    try std.testing.expectEqualStrings(a.written(), b.written());
}

test "manifest round trip and validation" {
    const m: c.Manifest = .{ .sources = &.{
        .{ .source_id = 0, .path = "src0.mkv", .hash = "sha256:ab", .pcm_start = 0, .pcm_end = 48000, .time_base = .{ .num = 1, .den = 1000 }, .audio_pts_origin = 40, .video_pts_origin = 0, .frames = &.{.{ .pts = 0, .byte_offset = 0, .byte_len = 43200 }} },
        .{ .source_id = 1, .group = 1, .path = "src1.mkv", .hash = "sha256:cd", .pcm_start = 48000, .pcm_end = 96000, .time_base = .{ .num = 1, .den = 1000 }, .audio_pts_origin = 0, .video_pts_origin = 10 },
    } };
    try m.validate();
    try roundTripDoc(c.Manifest, m);
}

test "run report round trip" {
    try roundTripDoc(c.RunReport, .{
        .commit = "0123abc",
        .machine = .{ .os = "linux", .arch = "x86_64", .zig_version = "0.17.1" },
        .mode = .replay,
        .seed = 0x5C4A4B1E,
        .inputs = &.{.{ .path = "performance.wav", .hash = "sha256:00" }},
        .percentiles = &.{
            .{ .name = "attack_slack", .clock = .simulated, .count = 4, .p50 = 89, .p95 = 89, .p99 = 89, .max = 89 },
            .{ .name = "callback", .clock = .wall, .count = 1000, .p50 = 12000, .p95 = 20000, .p99 = 31000, .max = 90000 },
        },
        .evidence = &.{ "out.wav", "trace.jsonl" },
        .checks = &.{ .{ .name = "causality", .status = .pass }, .{ .name = "device_timing", .detail = "no Mac runner" } },
    });
}

test "ring carries render events unchanged" {
    var r: c.Ring(c.RenderEvent, 8) = .{};
    const e: c.RenderEvent = .{ .event_id = 1, .observation_end = 1, .ready_sample = 2, .due_sample = 3, .actual_sample = 3, .source_id = 0, .transition = .attack, .fallback = .none, .source_cursor = 0, .gain = 1 };
    try std.testing.expect(r.push(e));
    try std.testing.expectEqual(e, r.pop().?);
}
