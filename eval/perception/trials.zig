//! Paired audio examples and selection traces from one evaluated
//! partition (plan §3 B1, spec §9 "Listening test").
//!
//! Output, as in-memory files:
//!
//!   trials.jsonl          one blinded A/B trial per line: target clip and
//!                         two level-matched 50 ms alternatives
//!   trials_key.jsonl      which alternative the perceptual scorer chose,
//!                         with both scorers' distances and cue costs.
//!                         Keep it away from listeners.
//!   selections.jsonl      per query: the perceptual choice from the 3.5 ms
//!                         attack, at 5 ms and at 50 ms, with cue costs
//!   trials/*.wav          clips for trials.jsonl
//!   changes/*.wav         target, 5 ms choice and 50 ms choice for
//!                         queries whose choice changed
//!
//! Trials are drawn only from queries where the perceptual scorer and the
//! log-mel baseline chose different recordings from the same pool.

const std = @import("std");
const c = @import("contracts");
const dsp = @import("dsp");
const b1 = @import("b1.zig");
const baseline = @import("baseline.zig");
const wav = @import("wav.zig");

pub const File = struct {
    path: []const u8,
    bytes: []const u8,
};

pub const Options = struct {
    max_trials: usize = 60,
    max_changes: usize = 24,
    seed: u64 = 0xB1_7A1,
    preset: dsp.Preset = .percussion,
};

/// Alternatives play the first 50 ms of the chosen fragment (spec §9).
pub const alternative_len = 2400;
const fade_in = 24; // 0.5 ms
const fade_out = 96; // 2 ms

pub const Trial = struct {
    pub const jsonl_type = "trial";
    trial_id: u32,
    target: []const u8,
    a: []const u8,
    b: []const u8,
    preset: dsp.Preset,
    evidence_ms: f32,
    alternative_ms: f32,
};

pub const Side = enum { a, b };

pub const TrialKey = struct {
    pub const jsonl_type = "trial_key";
    trial_id: u32,
    perceptual: Side,
    query: []const u8,
    query_class: []const u8,
    perceptual_pick: []const u8,
    perceptual_pick_class: []const u8,
    logmel_pick: []const u8,
    logmel_pick_class: []const u8,
    /// Perceptual distance and cue costs of each alternative.
    perceptual_pick_distance: f32,
    perceptual_pick_costs: c.Costs,
    logmel_pick_distance: f32,
    logmel_pick_costs: c.Costs,
    /// Log-mel distance of each alternative.
    perceptual_pick_logmel: f32,
    logmel_pick_logmel: f32,
};

pub const Choice = struct {
    pick: ?[]const u8 = null,
    class: ?[]const u8 = null,
    right: bool = false,
    distance: c.Cost = .omitted,
    costs: c.Costs = .{},
};

pub const Selection = struct {
    pub const jsonl_type = "selection";
    query: []const u8,
    class: []const u8,
    attack_3_5_ms: Choice,
    body_5_ms: Choice,
    body_50_ms: Choice,
    changed_5_to_50_ms: bool,
};

fn rms(x: []const f32) f32 {
    var e: f32 = 0;
    for (x) |s| e += s * s;
    return @sqrt(e / @as(f32, @floatFromInt(@max(x.len, 1))));
}

/// Copy a clip with short fades. With `match_rms`, scale it to that level
/// (at most +24 dB) and keep peaks under full scale.
fn clip(a: std.mem.Allocator, src: []const f32, match_rms: ?f32) ![]f32 {
    const out = try a.dupe(f32, src);
    if (match_rms) |want| {
        const have = rms(out);
        var gain: f32 = if (have > 1e-9) @min(want / have, 16) else 1;
        var peak: f32 = 0;
        for (out) |s| peak = @max(peak, @abs(s));
        if (peak * gain > 0.99) gain = 0.99 / peak;
        for (out) |*s| s.* *= gain;
    }
    for (0..@min(fade_in, out.len)) |i| out[i] *= @as(f32, @floatFromInt(i)) / fade_in;
    for (0..@min(fade_out, out.len)) |i| out[out.len - 1 - i] *= @as(f32, @floatFromInt(i)) / fade_out;
    return out;
}

const Builder = struct {
    a: std.mem.Allocator,
    corpus: *const b1.Corpus,
    ev: *const b1.Evaluation,
    files: std.ArrayList(File) = .empty,

    fn addWav(self: *Builder, path: []const u8, samples: []const f32) !void {
        try self.files.append(self.a, .{ .path = path, .bytes = try wav.encode(self.a, samples) });
    }

    fn alternative(self: *Builder, index_i: u32, target_rms: f32) ![]f32 {
        const p = self.ev.index[index_i];
        const r = self.corpus.recordings[p.rec];
        return clip(self.a, r.samples[r.onset..][0..alternative_len], target_rms);
    }

    fn target(self: *Builder, q: b1.Prepared) !struct { samples: []f32, rms50: f32 } {
        const r = self.corpus.recordings[q.rec];
        const start = r.onset - @min(r.onset, 240);
        const end = @min(r.samples.len, r.onset + 7200);
        return .{ .samples = try clip(self.a, r.samples[start..end], null), .rms50 = rms(r.samples[r.onset..][0..alternative_len]) };
    }

    fn name(self: *Builder, index_i: u32) []const u8 {
        return self.corpus.recordings[self.ev.index[index_i].rec].name;
    }

    fn className(self: *Builder, index_i: u32) []const u8 {
        return self.corpus.classes[self.ev.index[index_i].class];
    }
};

/// Build every output file for one evaluated partition. Allocations live
/// in `a` (use an arena).
pub fn build(a: std.mem.Allocator, corpus: *const b1.Corpus, ev: *const b1.Evaluation, opts: Options) ![]File {
    var b: Builder = .{ .a = a, .corpus = corpus, .ev = ev };
    var rng = c.SplitMix64.init(opts.seed);
    const w = dsp.presetWeights(opts.preset);
    const dp = b1.default_prefix;
    const last = b1.n_hops - 1;

    // Trials: disagreements at the 3.5 ms attack, taken class by class.
    var trials: std.Io.Writer.Allocating = .init(a);
    var keys: std.Io.Writer.Allocating = .init(a);
    const taken = try a.alloc(bool, ev.queries.len);
    @memset(taken, false);
    var trial_id: u32 = 0;
    var progress = true;
    while (progress and trial_id < opts.max_trials) {
        progress = false;
        for (0..corpus.classes.len) |class| {
            if (trial_id >= opts.max_trials) break;
            for (ev.queries, ev.picks, 0..) |q, pk, qi| {
                if (taken[qi] or q.class != class) continue;
                const pp = pk.attack[dp][0] orelse continue;
                const lp = pk.attack[dp][1] orelse continue;
                if (pp == lp) continue;
                taken[qi] = true;
                progress = true;
                trial_id += 1;

                const t = try b.target(q);
                const perceptual_side: Side = if (rng.next() & 1 == 0) .a else .b;
                const stem = try std.fmt.allocPrint(a, "trials/t{d:0>3}", .{trial_id});
                const paths = .{
                    .target = try std.fmt.allocPrint(a, "{s}_target.wav", .{stem}),
                    .a = try std.fmt.allocPrint(a, "{s}_a.wav", .{stem}),
                    .b = try std.fmt.allocPrint(a, "{s}_b.wav", .{stem}),
                };
                try b.addWav(paths.target, t.samples);
                try b.addWav(if (perceptual_side == .a) paths.a else paths.b, try b.alternative(pp, t.rms50));
                try b.addWav(if (perceptual_side == .a) paths.b else paths.a, try b.alternative(lp, t.rms50));

                try c.jsonl.write(&trials.writer, Trial{
                    .trial_id = trial_id,
                    .target = paths.target,
                    .a = paths.a,
                    .b = paths.b,
                    .preset = opts.preset,
                    .evidence_ms = 3.5,
                    .alternative_ms = 50,
                });
                const ps = dsp.attackScore(&q.attack[dp], &ev.index[pp].attack[dp]).?;
                const ls = dsp.attackScore(&q.attack[dp], &ev.index[lp].attack[dp]).?;
                try c.jsonl.write(&keys.writer, TrialKey{
                    .trial_id = trial_id,
                    .perceptual = perceptual_side,
                    .query = corpus.recordings[q.rec].name,
                    .query_class = corpus.classes[q.class],
                    .perceptual_pick = b.name(pp),
                    .perceptual_pick_class = b.className(pp),
                    .logmel_pick = b.name(lp),
                    .logmel_pick_class = b.className(lp),
                    .perceptual_pick_distance = ps.distance,
                    .perceptual_pick_costs = ps.costs,
                    .logmel_pick_distance = ls.distance,
                    .logmel_pick_costs = ls.costs,
                    .perceptual_pick_logmel = baseline.l2(&q.logmel[dp], &ev.index[pp].logmel[dp]),
                    .logmel_pick_logmel = baseline.l2(&q.logmel[dp], &ev.index[lp].logmel[dp]),
                });
                break;
            }
        }
    }

    // Selections of the perceptual scorer over time, and paired audio for
    // the first queries whose choice changed between 5 ms and 50 ms.
    var selections: std.Io.Writer.Allocating = .init(a);
    var changes: u32 = 0;
    for (ev.queries, ev.picks) |q, pk| {
        var sel: Selection = .{
            .query = corpus.recordings[q.rec].name,
            .class = corpus.classes[q.class],
            .attack_3_5_ms = .{},
            .body_5_ms = .{},
            .body_50_ms = .{},
            .changed_5_to_50_ms = false,
        };
        if (pk.attack[dp][0]) |i| {
            const s = dsp.attackScore(&q.attack[dp], &ev.index[i].attack[dp]).?;
            sel.attack_3_5_ms = .{ .pick = b.name(i), .class = b.className(i), .right = ev.index[i].class == q.class, .distance = .of(s.distance), .costs = s.costs };
        }
        inline for (.{ 0, last }, .{ "body_5_ms", "body_50_ms" }) |h, field| {
            if (pk.body[h][0]) |i| {
                var ch: Choice = .{ .pick = b.name(i), .class = b.className(i), .right = ev.index[i].class == q.class };
                // A held choice has no fresh score at this hop.
                if (dsp.bodyScore(&q.body[h], &ev.index[i].body[h], w)) |s| {
                    ch.distance = .of(s.distance);
                    ch.costs = s.costs;
                }
                @field(sel, field) = ch;
            }
        }
        const early = pk.body[0][0];
        const late = pk.body[last][0];
        sel.changed_5_to_50_ms = early != null and late != null and early.? != late.?;
        try c.jsonl.write(&selections.writer, sel);

        if (sel.changed_5_to_50_ms and changes < opts.max_changes) {
            changes += 1;
            const t = try b.target(q);
            const stem = try std.fmt.allocPrint(a, "changes/c{d:0>3}", .{changes});
            try b.addWav(try std.fmt.allocPrint(a, "{s}_target.wav", .{stem}), t.samples);
            try b.addWav(try std.fmt.allocPrint(a, "{s}_5ms.wav", .{stem}), try b.alternative(early.?, t.rms50));
            try b.addWav(try std.fmt.allocPrint(a, "{s}_50ms.wav", .{stem}), try b.alternative(late.?, t.rms50));
        }
    }

    try b.files.append(a, .{ .path = "trials.jsonl", .bytes = trials.written() });
    try b.files.append(a, .{ .path = "trials_key.jsonl", .bytes = keys.written() });
    try b.files.append(a, .{ .path = "selections.jsonl", .bytes = selections.written() });
    return b.files.toOwnedSlice(a);
}

pub fn countTrials(files: []const File) usize {
    for (files) |f| {
        if (std.mem.eql(u8, f.path, "trials.jsonl")) return std.mem.count(u8, f.bytes, "\n");
    }
    return 0;
}

test "trials are blinded, level matched and keyed" {
    const corpus_mod = @import("corpus.zig");
    var corpus = try corpus_mod.generate(std.testing.allocator, .{ .sources = 8, .performers = 6, .hits_per_source = 2, .hits_per_performer = 3 });
    defer corpus.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ev = try b1.evaluate(a, &corpus, .{});
    const files = try build(a, &corpus, &ev, .{ .max_trials = 6, .max_changes = 2 });

    var by_name: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (files) |f| try by_name.put(a, f.path, f.bytes);
    const n = countTrials(files);
    try std.testing.expect(n > 0 and n <= 6);
    try std.testing.expectEqual(n, std.mem.count(u8, by_name.get("trials_key.jsonl").?, "\n"));
    try std.testing.expectEqual(ev.queries.len, std.mem.count(u8, by_name.get("selections.jsonl").?, "\n"));
    // The listener-facing file never says which side is which.
    try std.testing.expect(std.mem.indexOf(u8, by_name.get("trials.jsonl").?, "perceptual") == null);

    var lines = std.mem.tokenizeScalar(u8, by_name.get("trials.jsonl").?, '\n');
    while (lines.next()) |line| {
        const t = try c.jsonl.parse(Trial, a, line);
        const xa = try wav.decode(a, by_name.get(t.a).?);
        const xb = try wav.decode(a, by_name.get(t.b).?);
        try std.testing.expectEqual(@as(usize, alternative_len), xa.len);
        try std.testing.expectEqual(@as(usize, alternative_len), xb.len);
        // Level matched within 1 dB unless a clip hit a gain or peak limit.
        const ratio = rms(xa) / rms(xb);
        try std.testing.expect(ratio > 0.25 and ratio < 4);
        try std.testing.expect(by_name.get(t.target) != null);
    }
    var key_lines = std.mem.tokenizeScalar(u8, by_name.get("trials_key.jsonl").?, '\n');
    while (key_lines.next()) |line| {
        const k = try c.jsonl.parse(TrialKey, a, line);
        // Each scorer prefers its own pick by its own distance.
        try std.testing.expect(k.perceptual_pick_distance <= k.logmel_pick_distance);
        try std.testing.expect(k.logmel_pick_logmel <= k.perceptual_pick_logmel);
        try std.testing.expect(!std.mem.eql(u8, k.perceptual_pick, k.logmel_pick));
    }
}
