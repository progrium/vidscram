//! Listening-test analysis (spec §9): preference for the perceptual
//! scorer's alternative, with a 95% interval from resampling both
//! listeners and targets. Ties count as half a vote.
//!
//! Judgments are JSON lines, one per listener and trial:
//!
//!   {"type":"judgment","listener":"L03","trial_id":17,"choice":"a"}
//!
//! `choice` is "a", "b" or "tie". The answer key is the runner's
//! trials_key.jsonl.

const std = @import("std");
const c = @import("contracts");
const trials = @import("trials.zig");

pub const Status = c.run_report.Status;

pub const Choice = enum { a, b, tie };

pub const Judgment = struct {
    pub const jsonl_type = "judgment";
    listener: []const u8,
    trial_id: u32,
    choice: Choice,
};

pub const Options = struct {
    seed: u64 = 0xB1_C1,
    resamples: usize = 2000,
    min_listeners: usize = 12,
    min_trials_per_listener: usize = 60,
    target: f32 = 0.60,
};

pub const Preference = struct {
    listeners: usize,
    trials: usize,
    judgments: usize,
    fewest_trials_per_listener: usize,
    /// Share of votes for the perceptual scorer's alternative.
    preference: f32,
    ci_low: f32,
    ci_high: f32,
    /// pass: enough data, preference ≥ target and the interval above 0.5.
    /// unverified: too few listeners or trials. Never pass on thin data.
    status: Status,
};

/// Analyze judgments against the answer key. Unknown trial ids are
/// ignored; a listener's repeated judgment of a trial replaces the first.
pub fn analyze(a: std.mem.Allocator, key_jsonl: []const u8, judgments_jsonl: []const u8, opts: Options) !Preference {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var trial_ids: std.AutoArrayHashMapUnmanaged(u32, trials.Side) = .empty;
    var lines = std.mem.tokenizeScalar(u8, key_jsonl, '\n');
    while (lines.next()) |line| {
        const k = try c.jsonl.parse(trials.TrialKey, arena, line);
        try trial_ids.put(arena, k.trial_id, k.perceptual);
    }
    var listeners: std.StringArrayHashMapUnmanaged(void) = .empty;
    var parsed: std.ArrayList(Judgment) = .empty;
    lines = std.mem.tokenizeScalar(u8, judgments_jsonl, '\n');
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        const j = try c.jsonl.parse(Judgment, arena, line);
        if (!trial_ids.contains(j.trial_id)) continue;
        try listeners.put(arena, j.listener, {});
        try parsed.append(arena, j);
    }
    const n_l = listeners.count();
    const n_t = trial_ids.count();
    var out: Preference = .{ .listeners = n_l, .trials = n_t, .judgments = 0, .fewest_trials_per_listener = 0, .preference = 0, .ci_low = 0, .ci_high = 0, .status = .unverified };
    if (n_l == 0 or n_t == 0) return out;

    // vote[l][t]: 1 perceptual, 0.5 tie, 0 baseline, NaN not judged.
    const vote = try arena.alloc(f32, n_l * n_t);
    @memset(vote, std.math.nan(f32));
    for (parsed.items) |j| {
        const l = listeners.getIndex(j.listener).?;
        const t = trial_ids.getIndex(j.trial_id).?;
        const side = trial_ids.values()[t];
        vote[l * n_t + t] = switch (j.choice) {
            .tie => 0.5,
            .a => if (side == .a) 1 else 0,
            .b => if (side == .b) 1 else 0,
        };
    }
    var sum: f64 = 0;
    var fewest: usize = std.math.maxInt(usize);
    for (0..n_l) |l| {
        var per: usize = 0;
        for (vote[l * n_t ..][0..n_t]) |v| {
            if (std.math.isNan(v)) continue;
            per += 1;
            sum += v;
        }
        out.judgments += per;
        fewest = @min(fewest, per);
    }
    out.fewest_trials_per_listener = fewest;
    out.preference = @floatCast(sum / @as(f64, @floatFromInt(out.judgments)));

    // Bootstrap over listeners and targets together.
    var rng = c.SplitMix64.init(opts.seed);
    const reps = try arena.alloc(f32, opts.resamples);
    const pick_t = try arena.alloc(usize, n_t);
    for (reps) |*r| {
        for (pick_t) |*t| t.* = rng.next() % n_t;
        var s: f64 = 0;
        var n: f64 = 0;
        for (0..n_l) |_| {
            const l = rng.next() % n_l;
            for (pick_t) |t| {
                const v = vote[l * n_t + t];
                if (std.math.isNan(v)) continue;
                s += v;
                n += 1;
            }
        }
        r.* = if (n > 0) @floatCast(s / n) else out.preference;
    }
    std.mem.sort(f32, reps, {}, std.sort.asc(f32));
    out.ci_low = reps[@intFromFloat(0.025 * @as(f64, @floatFromInt(reps.len)))];
    out.ci_high = reps[@min(reps.len - 1, @as(usize, @intFromFloat(0.975 * @as(f64, @floatFromInt(reps.len)))))];

    if (n_l >= opts.min_listeners and fewest >= opts.min_trials_per_listener) {
        out.status = if (out.preference >= opts.target and out.ci_low > 0.5) .pass else .fail;
    }
    return out;
}

fn fakeStudy(a: std.mem.Allocator, n_listeners: usize, n_trials: usize, p_perceptual: f64, seed: u64) !struct { key: []u8, judgments: []u8 } {
    var rng = c.SplitMix64.init(seed);
    var key: std.Io.Writer.Allocating = .init(a);
    var jud: std.Io.Writer.Allocating = .init(a);
    const sides = try a.alloc(trials.Side, n_trials);
    defer a.free(sides);
    for (sides, 1..) |*s, id| {
        s.* = if (rng.next() & 1 == 0) .a else .b;
        try c.jsonl.write(&key.writer, trials.TrialKey{
            .trial_id = @intCast(id),
            .perceptual = s.*,
            .query = "q",
            .query_class = "kick",
            .perceptual_pick = "p",
            .perceptual_pick_class = "kick",
            .logmel_pick = "l",
            .logmel_pick_class = "kick",
            .perceptual_pick_distance = 0,
            .perceptual_pick_costs = .{},
            .logmel_pick_distance = 0,
            .logmel_pick_costs = .{},
            .perceptual_pick_logmel = 0,
            .logmel_pick_logmel = 0,
        });
    }
    for (0..n_listeners) |l| {
        var name_buf: [8]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "L{d:0>2}", .{l});
        for (sides, 1..) |s, id| {
            const for_perceptual = rng.float() < p_perceptual;
            const other: Choice = if (s == .a) .b else .a;
            const same: Choice = if (s == .a) .a else .b;
            try c.jsonl.write(&jud.writer, Judgment{ .listener = name, .trial_id = @intCast(id), .choice = if (for_perceptual) same else other });
        }
    }
    return .{ .key = try key.toOwnedSlice(), .judgments = try jud.toOwnedSlice() };
}

test "a clear preference passes, chance fails, thin data stays unverified" {
    const gpa = std.testing.allocator;
    {
        const s = try fakeStudy(gpa, 12, 60, 0.75, 1);
        defer gpa.free(s.key);
        defer gpa.free(s.judgments);
        const p = try analyze(gpa, s.key, s.judgments, .{ .resamples = 400 });
        try std.testing.expectEqual(@as(usize, 720), p.judgments);
        try std.testing.expect(p.preference > 0.68 and p.preference < 0.82);
        try std.testing.expect(p.ci_low < p.preference and p.preference < p.ci_high);
        try std.testing.expectEqual(Status.pass, p.status);
    }
    {
        const s = try fakeStudy(gpa, 12, 60, 0.5, 2);
        defer gpa.free(s.key);
        defer gpa.free(s.judgments);
        const p = try analyze(gpa, s.key, s.judgments, .{ .resamples = 400 });
        try std.testing.expectEqual(Status.fail, p.status);
    }
    {
        const s = try fakeStudy(gpa, 3, 20, 0.9, 3);
        defer gpa.free(s.key);
        defer gpa.free(s.judgments);
        const p = try analyze(gpa, s.key, s.judgments, .{ .resamples = 400 });
        try std.testing.expect(p.preference > 0.8);
        try std.testing.expectEqual(Status.unverified, p.status);
    }
}

test "ties count as half and unknown trials are ignored" {
    const gpa = std.testing.allocator;
    const s = try fakeStudy(gpa, 1, 2, 1.0, 4);
    defer gpa.free(s.key);
    defer gpa.free(s.judgments);
    const judgments =
        \\{"type":"judgment","listener":"x","trial_id":1,"choice":"tie"}
        \\{"type":"judgment","listener":"x","trial_id":2,"choice":"tie"}
        \\{"type":"judgment","listener":"x","trial_id":99,"choice":"a"}
        \\
    ;
    const p = try analyze(gpa, s.key, judgments, .{ .resamples = 50 });
    try std.testing.expectEqual(@as(usize, 2), p.judgments);
    try std.testing.expectEqual(@as(f32, 0.5), p.preference);
}
