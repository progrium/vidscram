//! The three resident attacks (plan M1): preloaded attack fragments, one
//! per dominant-band group where the collection allows, each with its
//! descriptor, level and playable length. Built before arming; read-only
//! afterwards. Playback reads the collection PCM in place.

const std = @import("std");
const contracts = @import("contracts");
const t = contracts.types;
const Sample = contracts.Sample;
const bands = @import("bands.zig");
const descriptor = @import("descriptor.zig");

pub const max_residents = 3;
pub const prefix_len: usize = @intCast(t.attack_prefix);

/// A resident never plays longer than this (500 ms).
pub const max_len: Sample = 24_000;
/// Playback stops where the source stays at or below this magnitude
/// (about -54 dBFS) for `silence_run` samples.
pub const silence_level: i16 = 66;
pub const silence_run: usize = 480;

pub const Resident = struct {
    fragment_id: contracts.FragmentId,
    source_id: contracts.SourceId,
    /// Source sample of the stored attack edge.
    source_sample: Sample,
    /// Index of that sample in the collection PCM.
    pcm_index: usize,
    /// Playable samples from the edge.
    len: Sample,
    /// The playable region stops at the end of its source while audible.
    hits_boundary: bool,
    /// Samples from the edge to the end of its source.
    to_source_end: Sample,
    /// Peak magnitude of the 168-sample prefix, linear.
    peak: f32,
    group: bands.Group,
    vector: contracts.Vector,
};

pub const Match = struct { index: u8, distance: f32 };

pub const Bank = struct {
    pcm: []const i16 = &.{},
    sources: []const contracts.Source = &.{},
    residents: [max_residents]Resident = undefined,
    count: u8 = 0,

    pub fn slice(self: *const Bank) []const Resident {
        return self.residents[0..self.count];
    }

    /// Choose residents from a loaded collection: the first usable attack
    /// fragment of each band group (low, mid, high) among the active
    /// source groups, then the earliest remaining fragments if a group is
    /// empty. Deterministic for a given collection.
    pub fn fromCollection(loaded: *const contracts.engine.Loaded, active: contracts.GroupMask) Bank {
        var bank: Bank = .{ .pcm = loaded.pcm, .sources = loaded.manifest.sources };
        var taken: [max_residents]usize = undefined;
        for ([_]?bands.Group{ .low, .mid, .high, null }) |want| {
            for (loaded.fragments, 0..) |f, fi| {
                if (bank.count == max_residents) break;
                if (f.kind != .attack) continue;
                if (std.mem.indexOfScalar(usize, taken[0..bank.count], fi) != null) continue;
                const r = resident(loaded, f, active) orelse continue;
                if (want) |g| {
                    if (r.group != g) continue;
                    if (bank.hasGroup(g)) break;
                }
                taken[bank.count] = fi;
                bank.residents[bank.count] = r;
                bank.count += 1;
                if (want != null) break;
            }
        }
        return bank;
    }

    fn hasGroup(self: *const Bank, g: bands.Group) bool {
        for (self.slice()) |r| if (r.group == g) return true;
        return false;
    }

    fn resident(loaded: *const contracts.engine.Loaded, f: contracts.Fragment, active: contracts.GroupMask) ?Resident {
        const src = loaded.manifest.source(f.source_id) orelse return null;
        if (!active.has(src.group)) return null;
        if (f.source_sample < 0 or f.source_sample + t.attack_prefix > src.len()) return null;
        const start: usize = @intCast(src.pcm_start + f.source_sample);
        const limit: usize = @intCast(@min(src.pcm_end, src.pcm_start + f.source_sample + max_len));
        const pcm = loaded.pcm;

        // Playable length: up to the first long run of silence.
        var end = limit;
        var quiet: usize = 0;
        var i = start;
        while (i < limit) : (i += 1) {
            if (@abs(@as(i32, pcm[i])) <= silence_level) {
                quiet += 1;
                if (quiet == silence_run and i + 1 - silence_run >= start + prefix_len) {
                    end = i + 1 - silence_run;
                    break;
                }
            } else quiet = 0;
        }
        end = @max(end, start + prefix_len);
        const at_source_end = end == @as(usize, @intCast(src.pcm_end));

        var prefix: [prefix_len]f32 = undefined;
        var peak: f32 = 0;
        for (&prefix, pcm[start..][0..prefix_len]) |*p, s| {
            p.* = toFloat(s);
            peak = @max(peak, @abs(p.*));
        }
        if (peak == 0) return null;
        var pre: [prefix_len]f32 = undefined;
        const src_start: usize = @intCast(src.pcm_start);
        const pre_len = @min(prefix_len, start - src_start);
        for (pre[0..pre_len], pcm[start - pre_len .. start]) |*p, s| p.* = toFloat(s);

        return .{
            .fragment_id = f.fragment_id,
            .source_id = f.source_id,
            .source_sample = f.source_sample,
            .pcm_index = start,
            .len = @intCast(end - start),
            .to_source_end = src.len() - f.source_sample,
            .hits_boundary = at_source_end and @abs(@as(i32, pcm[end - 1])) > silence_level,
            .peak = peak,
            .group = bands.dominant(&prefix),
            .vector = descriptor.attackVector(&prefix, pre[0..pre_len]),
        };
    }

    /// Nearest resident by L1, ties to the lower fragment ID.
    pub fn nearest(self: *const Bank, v: contracts.Vector) ?Match {
        var best: ?Match = null;
        for (self.slice(), 0..) |r, i| {
            var d: f32 = 0;
            for (r.vector.slice(), v.slice()) |a, b| d += @abs(a - b);
            if (best == null or contracts.candidate.rank(d, r.fragment_id, best.?.distance, self.residents[best.?.index].fragment_id))
                best = .{ .index = @intCast(i), .distance = d };
        }
        return best;
    }

    /// Preselected fallback for a dominant band: the resident in the
    /// closest group, ties to the lower index.
    pub fn fallbackFor(self: *const Bank, g: bands.Group) ?u8 {
        var best: ?u8 = null;
        for (self.slice(), 0..) |r, i| {
            if (best == null or r.group.distance(g) < self.residents[best.?].group.distance(g)) best = @intCast(i);
        }
        return best;
    }

    pub fn source(self: *const Bank, id: contracts.SourceId) ?contracts.Source {
        for (self.sources) |s| if (s.source_id == id) return s;
        return null;
    }

    pub fn sample(self: *const Bank, index: u8, pos: Sample) f32 {
        const r = self.residents[index];
        return toFloat(self.pcm[r.pcm_index + @as(usize, @intCast(pos))]);
    }
};

pub fn toFloat(s: i16) f32 {
    return @as(f32, @floatFromInt(s)) / 32768.0;
}
