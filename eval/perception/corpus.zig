//! Labeled recordings for evaluation: either generated (plumbing only) or
//! loaded from a directory of real recordings.
//!
//! A recorded corpus is a directory with a `labels.jsonl` file, one JSON
//! object per line:
//!
//!   {"path":"kicks/tr808_01.wav","class":"kick","role":"index","group":"tr808"}
//!   {"path":"takes/ana_k03.wav","class":"kick","role":"query","group":"ana","split":"held_out","onset":1312}
//!
//!   path    WAV file relative to the directory: 48 kHz, 16-bit PCM or
//!           32-bit float, one isolated hit per file.
//!   class   any label, for example kick, snare, hat.
//!   role    "index" for collection sounds, "query" for performed sounds.
//!   group   the source recording (index) or the performer (query). Splits
//!           never divide a group.
//!   split   optional "tune" or "held_out". When absent, the group name is
//!           hashed with the run seed, so about half the groups are held out.
//!   onset   optional first sample of the sound. When absent it is detected.

const std = @import("std");
const c = @import("contracts");
const synth = @import("synth.zig");
const wav = @import("wav.zig");

pub const Role = enum { index, query };
pub const Split = enum { tune, held_out };
pub const Kind = enum { generated, recorded };

/// Samples every recording keeps after its onset: the longest body
/// history plus room for onset jitter.
pub const min_tail = 2400 + 64;

pub const Recording = struct {
    name: []const u8,
    class: u16,
    role: Role,
    split: Split,
    group: []const u8,
    samples: []const f32,
    /// First sample of the sound.
    onset: usize,
};

pub const Corpus = struct {
    arena: std.heap.ArenaAllocator,
    kind: Kind,
    classes: []const []const u8,
    recordings: []const Recording,

    pub fn deinit(self: *Corpus) void {
        self.arena.deinit();
    }

    pub fn count(self: *const Corpus, role: Role, split: Split) usize {
        var n: usize = 0;
        for (self.recordings) |r| {
            if (r.role == role and r.split == split) n += 1;
        }
        return n;
    }
};

pub const GenOptions = struct {
    seed: u64 = 0xB1_5EED,
    sources: u32 = 24,
    hits_per_source: u32 = 3,
    performers: u32 = 20,
    hits_per_performer: u32 = 10,
};

/// Generated corpus. Even-numbered sources and performers are for tuning,
/// odd-numbered ones are held out. The defaults give 100 held-out queries
/// per class.
pub fn generate(gpa: std.mem.Allocator, opts: GenOptions) !Corpus {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const a = arena_state.allocator();
    var list: std.ArrayList(Recording) = .empty;
    const Plan = struct { voice: synth.Voice, role: Role, groups: u32, hits: u32, tag: []const u8 };
    const plans = [_]Plan{
        .{ .voice = .source, .role = .index, .groups = opts.sources, .hits = opts.hits_per_source, .tag = "source" },
        .{ .voice = .performer, .role = .query, .groups = opts.performers, .hits = opts.hits_per_performer, .tag = "performer" },
    };
    for (plans, 0..) |plan, pi| for (0..plan.groups) |g| {
        const group = try std.fmt.allocPrint(a, "{s}{d:0>2}", .{ plan.tag, g });
        for (std.enums.values(synth.Class)) |class| for (0..plan.hits) |h| {
            const samples = try a.create([synth.total]f32);
            const persona = opts.seed ^ (@as(u64, pi + 1) << 56) ^ (@as(u64, g) << 16);
            synth.render(samples, class, plan.voice, persona, persona ^ ((@as(u64, @backingInt(class)) + 1) << 40) ^ (h + 1));
            try list.append(a, .{
                .name = try std.fmt.allocPrint(a, "{s}_{s}_{d:0>2}", .{ group, @tagName(class), h }),
                .class = @backingInt(class),
                .role = plan.role,
                .split = if (g % 2 == 0) .tune else .held_out,
                .group = group,
                .samples = samples,
                .onset = synth.pre_roll,
            });
        };
    };
    return .{
        .arena = arena_state,
        .kind = .generated,
        .classes = &synth.class_names,
        .recordings = try list.toOwnedSlice(a),
    };
}

pub const Label = struct {
    path: []const u8,
    class: []const u8,
    role: Role,
    group: []const u8,
    split: ?Split = null,
    onset: ?usize = null,
};

/// First sample of the sound in an isolated hit: the first sample well
/// above the opening noise, walked back to where the rise leaves the
/// noise floor.
pub fn findOnset(x: []const f32) usize {
    if (x.len == 0) return 0;
    var peak: f32 = 0;
    for (x) |s| peak = @max(peak, @abs(s));
    const lead = x[0..@min(x.len, 480)];
    var e: f32 = 0;
    for (lead) |s| e += s * s;
    const noise = @sqrt(e / @as(f32, @floatFromInt(lead.len)));
    const high = @max(8 * noise, 0.05 * peak);
    const low = @max(3 * noise, 0.005 * peak);
    var i: usize = 0;
    while (i < x.len and @abs(x[i]) <= high) i += 1;
    if (i == x.len) return 0;
    // Walk back at most 5 ms to the last sample inside the noise floor.
    var k = i;
    const stop = i - @min(i, 240);
    while (k > stop and @abs(x[k - 1]) > low) k -= 1;
    return k;
}

pub const LoadError = error{ EmptyCorpus, BadLabel };

/// Load a recorded corpus. Every file is read whole; nothing is cached.
pub fn load(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8, seed: u64) !Corpus {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const a = arena_state.allocator();
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    const labels = try dir.readFileAlloc(io, "labels.jsonl", a, .unlimited);

    var classes: std.ArrayList([]const u8) = .empty;
    var list: std.ArrayList(Recording) = .empty;
    var lines = std.mem.tokenizeScalar(u8, labels, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        const label = std.json.parseFromSliceLeaky(Label, a, line, .{ .ignore_unknown_fields = true }) catch return error.BadLabel;
        const bytes = try dir.readFileAlloc(io, label.path, gpa, .unlimited);
        defer gpa.free(bytes);
        const decoded = try wav.decode(gpa, bytes);
        defer gpa.free(decoded);
        const onset = @min(label.onset orelse findOnset(decoded), decoded.len);
        // Pad with silence so every analysis window fits.
        const samples = try a.alloc(f32, @max(decoded.len, onset + min_tail));
        @memcpy(samples[0..decoded.len], decoded);
        @memset(samples[decoded.len..], 0);

        var class: ?u16 = null;
        for (classes.items, 0..) |name, i| {
            if (std.mem.eql(u8, name, label.class)) class = @intCast(i);
        }
        if (class == null) {
            class = @intCast(classes.items.len);
            try classes.append(a, label.class);
        }
        try list.append(a, .{
            .name = label.path,
            .class = class.?,
            .role = label.role,
            .split = label.split orelse splitOf(label.role, label.group, seed),
            .group = label.group,
            .samples = samples,
            .onset = onset,
        });
    }
    if (list.items.len == 0) return error.EmptyCorpus;
    return .{
        .arena = arena_state,
        .kind = .recorded,
        .classes = try classes.toOwnedSlice(a),
        .recordings = try list.toOwnedSlice(a),
    };
}

/// Deterministic split for a group without an explicit one.
pub fn splitOf(role: Role, group: []const u8, seed: u64) Split {
    const h = std.hash.Wyhash.hash(seed ^ @backingInt(role), group);
    return if (h & 1 == 0) .tune else .held_out;
}

test "generated corpus has 100 held-out queries per class and whole-group splits" {
    var corpus = try generate(std.testing.allocator, .{});
    defer corpus.deinit();
    try std.testing.expectEqual(@as(usize, 300), corpus.count(.query, .held_out));
    try std.testing.expectEqual(@as(usize, 300), corpus.count(.query, .tune));
    try std.testing.expectEqual(@as(usize, 108), corpus.count(.index, .held_out));
    for (corpus.recordings) |r| {
        try std.testing.expect(r.onset + min_tail <= r.samples.len);
        for (corpus.recordings) |o| {
            if (o.role == r.role and std.mem.eql(u8, o.group, r.group)) try std.testing.expectEqual(r.split, o.split);
        }
    }
}

test "onset detection finds the edge of generated hits" {
    var corpus = try generate(std.testing.allocator, .{ .sources = 4, .performers = 4, .hits_per_performer = 2 });
    defer corpus.deinit();
    var worst: usize = 0;
    for (corpus.recordings) |r| {
        const found = findOnset(r.samples);
        const off = if (found > r.onset) found - r.onset else r.onset - found;
        worst = @max(worst, off);
    }
    // Swelling "ts" sounds leave the noise floor a few milliseconds in.
    try std.testing.expect(worst <= 240);
}

test "a recorded corpus loads from labels.jsonl" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var hit: [synth.total]f32 = undefined;
    synth.render(&hit, .hat, .source, 1, 2);
    const bytes = try wav.encode(gpa, hit[0..2000]); // short file: padded on load
    defer gpa.free(bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.wav", .data = bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "labels.jsonl", .data =
        \\{"path":"a.wav","class":"hat","role":"index","group":"g1","split":"held_out"}
        \\{"path":"a.wav","class":"ts","role":"query","group":"p1","onset":480}
        \\
    });
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    var corpus = try load(gpa, io, path, 1);
    defer corpus.deinit();
    try std.testing.expectEqual(@as(usize, 2), corpus.recordings.len);
    try std.testing.expectEqual(@as(usize, 2), corpus.classes.len);
    try std.testing.expectEqual(Split.held_out, corpus.recordings[0].split);
    try std.testing.expectEqual(@as(usize, 480), corpus.recordings[1].onset);
    try std.testing.expect(corpus.recordings[0].onset >= 470 and corpus.recordings[0].onset <= 500);
    try std.testing.expect(corpus.recordings[0].samples.len >= corpus.recordings[0].onset + min_tail);
}

test "the import onset detector finds generated hits within 1 ms" {
    const dsp = @import("dsp");
    var corpus = try generate(std.testing.allocator, .{ .sources = 8, .performers = 8, .hits_per_performer = 4 });
    defer corpus.deinit();
    var missed: usize = 0;
    for (corpus.recordings) |r| {
        const on = try dsp.describe.findOnsets(std.testing.allocator, r.samples);
        defer std.testing.allocator.free(on);
        if (on.len == 0) {
            missed += 1;
            continue;
        }
        try std.testing.expectEqual(@as(usize, 1), on.len);
        const off = if (on[0] > r.onset) on[0] - r.onset else r.onset - on[0];
        try std.testing.expect(off <= 48);
    }
    // The quietest takes over the loudest room noise may stay under the gate.
    try std.testing.expect(missed * 50 <= corpus.recordings.len);
}
