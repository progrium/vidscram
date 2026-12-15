//! One immutable index generation for one kind (attack or body).
//!
//! Layout: rows are grouped into blocks of `block_rows`. Inside a block the
//! vectors are stored dimension-major, so dimension d of the block's rows
//! is `block_rows` contiguous floats. A SIMD kernel then computes
//! `block_rows` distances at once with one vector register per partial
//! sum and no horizontal reduction. Each row's distance is still summed
//! in dimension order 0, 1, …, dims-1, exactly as the scalar reference
//! does, so every kernel returns bitwise identical distances and the same
//! ranking on every CPU (no FMA contraction, no reassociation).
//!
//! Padding rows at the end of the last block hold NaN. NaN compares false
//! against every threshold, so padding can never be selected.
//!
//! Every byte is allocated in `build`. Nothing allocates after that, and
//! an index generation never changes while queries run: build a new one
//! off-thread and swap the pointer between queries.

const std = @import("std");
const c = @import("contracts");

/// Rows per block. 16 f32 lanes is two AVX/AVX2 registers, one AVX-512
/// register or four NEON registers; the independent partial sums keep the
/// add chain from becoming the bottleneck.
pub const block_rows = 32;

pub const Block = @Vector(block_rows, f32);

/// Where a row came from. Kept apart from the vectors so that the scan
/// streams only vector bytes.
pub const RowInfo = extern struct {
    fragment_id: c.FragmentId,
    source_sample: c.Sample,
    source_id: c.SourceId,
    group: u8,
    _pad: [3]u8 = @splat(0),
};

pub const BuildError = error{
    OutOfMemory,
    WrongKind,
    WrongDims,
    NonFiniteVector,
    UnknownSource,
    DuplicateFragment,
};

pub const Index = struct {
    kind: c.Kind,
    dims: u8,
    /// Real rows (excluding padding).
    len: u32,
    /// `blocks * dims * block_rows` floats, dimension-major per block.
    vectors: []align(64) f32,
    /// The same vectors rounded to f16, same layout. Half the bytes for
    /// the bandwidth-bound scan; `exact` reranks its shortlist.
    half: []align(64) f16,
    /// Row-major f32 copy (`len * dims`): the scalar reference scans it
    /// and the half-precision path reranks from it (two cache lines per
    /// row instead of `dims`).
    exact: []f32,
    /// False if any value lies outside the f16 range; half-precision
    /// searches then fall back to the f32 scan.
    half_ok: bool,
    /// One entry per real row, in row order.
    rows: []RowInfo,
    /// OR of `1 << group` over the rows of each block. A block whose bits
    /// miss the query's active groups is skipped without reading vectors.
    block_groups: []u64,
    /// Row numbers sorted by (source_id, source_sample) for continuation
    /// lookups.
    by_position: []u32,

    pub fn blocks(self: *const Index) usize {
        return self.block_groups.len;
    }

    /// Bytes resident for this generation.
    pub fn bytes(self: *const Index) usize {
        return self.vectors.len * @sizeOf(f32) + self.half.len * @sizeOf(f16) +
            self.exact.len * @sizeOf(f32) + self.rows.len * @sizeOf(RowInfo) +
            self.block_groups.len * @sizeOf(u64) + self.by_position.len * @sizeOf(u32);
    }

    /// Bytes the f32 scan streams per query (vectors only).
    pub fn scanBytes(self: *const Index) usize {
        return self.vectors.len * @sizeOf(f32);
    }

    /// Bytes the half-precision scan streams per query.
    pub fn halfScanBytes(self: *const Index) usize {
        return self.half.len * @sizeOf(f16);
    }

    /// Build from fragments of one kind. `sources` supplies each source's
    /// group; every fragment's source must be listed.
    pub fn build(
        gpa: std.mem.Allocator,
        kind: c.Kind,
        fragments: []const c.Fragment,
        sources: []const c.Source,
    ) BuildError!Index {
        const dims = kind.dims();
        var n: usize = 0;
        for (fragments) |f| {
            if (f.kind != kind) continue;
            if (f.vector.len != dims) return error.WrongDims;
            for (f.vector.slice()) |x| if (!std.math.isFinite(x)) return error.NonFiniteVector;
            n += 1;
        }
        const nblocks = (n + block_rows - 1) / block_rows;

        const vectors = try gpa.alignedAlloc(f32, .@"64", nblocks * dims * block_rows);
        errdefer gpa.free(vectors);
        @memset(vectors, std.math.nan(f32));
        const half = try gpa.alignedAlloc(f16, .@"64", vectors.len);
        errdefer gpa.free(half);
        const exact = try gpa.alloc(f32, n * dims);
        errdefer gpa.free(exact);
        const rows = try gpa.alloc(RowInfo, n);
        errdefer gpa.free(rows);
        const block_groups = try gpa.alloc(u64, nblocks);
        errdefer gpa.free(block_groups);
        @memset(block_groups, 0);
        const by_position = try gpa.alloc(u32, n);
        errdefer gpa.free(by_position);

        var r: usize = 0;
        for (fragments) |f| {
            if (f.kind != kind) continue;
            const group = groupOf(sources, f.source_id) orelse return error.UnknownSource;
            rows[r] = .{
                .fragment_id = f.fragment_id,
                .source_sample = f.source_sample,
                .source_id = f.source_id,
                .group = group,
            };
            const b = r / block_rows;
            const lane = r % block_rows;
            const base = b * dims * block_rows;
            for (f.vector.slice(), 0..) |x, d| vectors[base + d * block_rows + lane] = x;
            @memcpy(exact[r * dims ..][0..dims], f.vector.slice());
            block_groups[b] |= @as(u64, 1) << @intCast(group);
            by_position[r] = @intCast(r);
            r += 1;
        }

        const Ctx = struct {
            rows: []const RowInfo,
            fn lessThan(ctx: @This(), a: u32, b: u32) bool {
                const x = ctx.rows[a];
                const y = ctx.rows[b];
                if (x.source_id != y.source_id) return x.source_id < y.source_id;
                return x.source_sample < y.source_sample;
            }
        };
        var half_ok = true;
        for (half, vectors) |*h, x| {
            h.* = @floatCast(x);
            if (std.math.isInf(h.*)) half_ok = false;
        }

        std.mem.sort(u32, by_position, Ctx{ .rows = rows }, Ctx.lessThan);
        for (1..@max(n, 1)) |i| {
            const x = rows[by_position[i]];
            const y = rows[by_position[i - 1]];
            if (x.source_id == y.source_id and x.source_sample == y.source_sample) return error.DuplicateFragment;
        }

        return .{
            .kind = kind,
            .dims = dims,
            .len = @intCast(n),
            .vectors = vectors,
            .half = half,
            .exact = exact,
            .half_ok = half_ok,
            .rows = rows,
            .block_groups = block_groups,
            .by_position = by_position,
        };
    }

    pub fn deinit(self: *Index, gpa: std.mem.Allocator) void {
        gpa.free(self.vectors);
        gpa.free(self.half);
        gpa.free(self.exact);
        gpa.free(self.rows);
        gpa.free(self.block_groups);
        gpa.free(self.by_position);
        self.* = undefined;
    }

    /// Value of dimension `d` of row `r`.
    pub fn at(self: *const Index, r: usize, d: usize) f32 {
        return self.vectors[(r / block_rows) * self.dims * block_rows + d * block_rows + r % block_rows];
    }

    /// Copy row `r`'s vector out (tests, tools; not the hot path).
    pub fn vectorOf(self: *const Index, r: usize) c.Vector {
        var v: c.Vector = .{ .len = self.dims };
        for (0..self.dims) |d| v.v[d] = self.at(r, d);
        return v;
    }

    /// Row stored at exactly (source_id, source_sample), if any.
    /// O(log n); used for the current continuation (spec §6).
    pub fn rowAt(self: *const Index, source_id: c.SourceId, source_sample: c.Sample) ?u32 {
        var lo: usize = 0;
        var hi: usize = self.by_position.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const x = self.rows[self.by_position[mid]];
            const before = x.source_id < source_id or (x.source_id == source_id and x.source_sample < source_sample);
            if (before) lo = mid + 1 else hi = mid;
        }
        if (lo == self.by_position.len) return null;
        const row = self.by_position[lo];
        const x = self.rows[row];
        return if (x.source_id == source_id and x.source_sample == source_sample) row else null;
    }
};

fn groupOf(sources: []const c.Source, id: c.SourceId) ?u8 {
    for (sources) |s| if (s.source_id == id) return s.group;
    return null;
}
