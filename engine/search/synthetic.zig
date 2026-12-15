//! Seeded synthetic collections for tests and benchmarks (plan §3, C1).
//!
//! Stand-in until perception (B) produces real descriptors. Each source
//! has its own centre in descriptor space and its hops follow a smooth
//! AR(1) walk around it, so neighbouring hops are close and different
//! sources overlap, as real recordings do. Every value comes from the
//! pinned SplitMix64, so a seed always gives the same collection.

const std = @import("std");
const c = @import("contracts");

pub const Config = struct {
    seed: u64 = 0xC1_5EA2C4,
    sources: u32 = 200,
    /// Source i belongs to group i % groups.
    groups: u7 = 8,
    body_per_source: u32 = 600,
    attacks_per_source: u32 = 600,
};

/// 120,000 body vectors and 120,000 attack vectors (plan §3, C1). Attack
/// count is a deliberate upper bound; real collections hold far fewer.
pub const c1: Config = .{};

pub const Corpus = struct {
    sources: []c.Source,
    fragments: []c.Fragment,

    pub fn deinit(self: *Corpus, gpa: std.mem.Allocator) void {
        gpa.free(self.sources);
        gpa.free(self.fragments);
        self.* = undefined;
    }
};

/// Approximately standard normal (Irwin–Hall, 4 terms), exact operations only.
pub fn gauss(rng: *c.SplitMix64) f32 {
    var s: f64 = 0;
    for (0..4) |_| s += rng.signed();
    return @floatCast(s * std.math.sqrt(3.0 / 4.0));
}

fn sourceHash(seed: u64, id: c.SourceId) [32]u8 {
    var buf: [12]u8 = undefined;
    std.mem.writeInt(u64, buf[0..8], seed, .little);
    std.mem.writeInt(u32, buf[8..12], id, .little);
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&buf, &h, .{});
    return h;
}

pub fn generate(gpa: std.mem.Allocator, cfg: Config) !Corpus {
    const sources = try gpa.alloc(c.Source, cfg.sources);
    errdefer gpa.free(sources);
    const per = cfg.body_per_source + cfg.attacks_per_source;
    const fragments = try gpa.alloc(c.Fragment, @as(usize, cfg.sources) * per);
    errdefer gpa.free(fragments);

    var rng = c.SplitMix64.init(cfg.seed);
    const src_len: c.Sample = @as(c.Sample, @max(cfg.body_per_source, cfg.attacks_per_source) + 2) * c.types.body_hop;
    var n: usize = 0;
    for (sources, 0..) |*s, i| {
        const id: c.SourceId = @intCast(i);
        s.* = .{
            .source_id = id,
            .group = @intCast(i % cfg.groups),
            .path = "",
            .hash = "",
            .pcm_start = @as(c.Sample, @intCast(i)) * src_len,
            .pcm_end = @as(c.Sample, @intCast(i + 1)) * src_len,
            .time_base = .{ .num = 1, .den = 1000 },
            .audio_pts_origin = 0,
            .video_pts_origin = 0,
        };
        const h = sourceHash(cfg.seed, id);

        var centre: [c.types.body_dims]f32 = undefined;
        for (&centre) |*x| x.* = 0.8 * gauss(&rng);
        var x = centre;
        for (0..cfg.body_per_source) |j| {
            for (&x, centre) |*v, m| v.* = m + 0.85 * (v.* - m) + 0.5 * gauss(&rng);
            const at: c.Sample = @as(c.Sample, @intCast(j + 1)) * c.types.body_hop;
            fragments[n] = .{
                .fragment_id = .derive(h, at, c.collection.feature_version, .body),
                .source_id = id,
                .kind = .body,
                .source_sample = at,
                .vector = .init(&x),
            };
            n += 1;
        }

        var tilt: f32 = gauss(&rng);
        for (0..cfg.attacks_per_source) |j| {
            tilt = 0.7 * tilt + 0.7 * gauss(&rng);
            const at: c.Sample = @as(c.Sample, @intCast(j)) * c.types.body_hop + 17;
            fragments[n] = .{
                .fragment_id = .derive(h, at, c.collection.feature_version, .attack),
                .source_id = id,
                .kind = .attack,
                .source_sample = at,
                .vector = .init(&attackVector(&rng, tilt)),
            };
            n += 1;
        }
    }
    return .{ .sources = sources, .fragments = fragments };
}

/// An attack descriptor shaped like spec §4: eight band values summing to
/// one, three rise values, one brightness, each group scaled by its
/// weight in the attack score so plain L1 implements it.
pub fn attackVector(rng: *c.SplitMix64, tilt: f32) [c.types.attack_dims]f32 {
    var v: [c.types.attack_dims]f32 = undefined;
    var sum: f32 = 0;
    for (0..8) |b| {
        const centre: f32 = @as(f32, @floatFromInt(b)) / 7.0 - 0.5;
        v[b] = @exp(1.5 * tilt * centre + 0.4 * gauss(rng));
        sum += v[b];
    }
    var bright: f32 = 0;
    for (0..8) |b| {
        v[b] /= sum;
        bright += v[b] * @as(f32, @floatFromInt(b)) / 7.0;
    }
    for (0..8) |b| v[b] *= 0.50 * 0.5; // half the L1 between profiles, weight 0.50
    for (8..11) |r| v[r] = std.math.clamp(0.6 + 0.25 * gauss(rng), 0, 1) * 0.35 / 3.0;
    v[11] = bright * 0.15;
    return v;
}

/// Held-out queries: half perturb a stored row (a performer imitating a
/// sound in the collection), half are fresh draws from the generating
/// process. Returned as `n * dims` floats.
pub fn queries(gpa: std.mem.Allocator, corpus: Corpus, kind: c.Kind, n: usize, seed: u64) ![]f32 {
    const dims = kind.dims();
    const out = try gpa.alloc(f32, n * dims);
    var rng = c.SplitMix64.init(seed);
    var rows: usize = 0;
    for (corpus.fragments) |f| rows += @intFromBool(f.kind == kind);
    for (0..n) |i| {
        const q = out[i * dims ..][0..dims];
        if (i % 2 == 0 and rows > 0) {
            var j: usize = @intCast(rng.next() % corpus.fragments.len);
            while (corpus.fragments[j].kind != kind) j = (j + 1) % corpus.fragments.len;
            const f = corpus.fragments[j];
            const noise: f32 = if (kind == .body) 0.3 else 0.01;
            for (q, f.vector.slice()) |*x, v| x.* = v + noise * gauss(&rng);
        } else switch (kind) {
            .body => for (q) |*x| {
                x.* = 1.2 * gauss(&rng);
            },
            .attack => @memcpy(q, &attackVector(&rng, gauss(&rng))),
        }
    }
    return out;
}

/// Stand-in for perception's exhaustive scorer (spec §5) until B's
/// features land. It sees each row through a seeded per-row offset and
/// weights the cue groups differently from the retrieval metric, so the
/// retrieval shortlist and the perceptual winner can disagree the way
/// real features do. Its recall numbers test the harness, not the
/// features: they are reported as a proxy and never as a pass.
pub const ProxyPerceptual = struct {
    dims: u8,
    /// `rows * dims` per-row offsets.
    offsets: []f32,

    pub fn init(gpa: std.mem.Allocator, rows: usize, dims: u8, seed: u64, amount: f32) !ProxyPerceptual {
        const offsets = try gpa.alloc(f32, rows * dims);
        var rng = c.SplitMix64.init(seed);
        for (offsets) |*x| x.* = amount * gauss(&rng);
        return .{ .dims = dims, .offsets = offsets };
    }

    pub fn deinit(self: *ProxyPerceptual, gpa: std.mem.Allocator) void {
        gpa.free(self.offsets);
        self.* = undefined;
    }

    fn weight(self: ProxyPerceptual, d: usize) f32 {
        if (self.dims != c.types.body_dims) return 1;
        return if (d < 24) 1.0 else if (d < 30) 0.5 else 2.0;
    }

    /// Perceptual distance between `query` and stored row `row` whose
    /// retrieval vector is `stored`.
    pub fn score(self: ProxyPerceptual, row: usize, stored: []const f32, query: []const f32) f32 {
        var s: f32 = 0;
        const off = self.offsets[row * self.dims ..][0..self.dims];
        for (stored, off, query, 0..) |x, o, q, d| s += self.weight(d) * @abs(x + o - q);
        return s;
    }
};
