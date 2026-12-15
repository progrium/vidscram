//! Baseline JPEG decoder for frames.pack proxies.
//!
//! Proxies are written by the importer with FFmpeg's `mjpeg` encoder:
//! baseline sequential Huffman, 8-bit, YCbCr (yuvj420p) or grayscale, one
//! interleaved scan. Every frame is independently decodable, so a frame can
//! be decoded the moment the renderer asks for it, with no reference frames.
//!
//! The decoder owns fixed scratch planes sized at init for the largest
//! proxy. `decode` allocates nothing, so a video worker can run it without
//! an allocator. Progressive and arithmetic-coded files are rejected.

const std = @import("std");

pub const Error = error{
    InvalidJpeg,
    UnsupportedJpeg,
    FrameTooLarge,
    OutputTooSmall,
};

pub const Info = struct {
    width: u16,
    height: u16,
    components: u8,
};

/// Dimensions of a JPEG without decoding it.
pub fn info(bytes: []const u8) Error!Info {
    var p: Parser = .{ .data = bytes };
    try p.expectSoi();
    while (true) {
        const m = try p.nextMarker();
        switch (m) {
            0xC0, 0xC1 => {
                const seg = try p.segment();
                if (seg.len < 6) return error.InvalidJpeg;
                return .{
                    .height = std.mem.readInt(u16, seg[1..3], .big),
                    .width = std.mem.readInt(u16, seg[3..5], .big),
                    .components = seg[5],
                };
            },
            0xC2, 0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF => return error.UnsupportedJpeg,
            0xD9, 0xDA => return error.InvalidJpeg,
            else => _ = try p.segment(),
        }
    }
}

const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};

const lookup_bits = 9;

const Huffman = struct {
    /// Fast path: (length << 8) | symbol for every 9-bit prefix; 0 = slow.
    fast: [1 << lookup_bits]u16 = @splat(0),
    /// Largest code of each length (+1 sentinel), -1 if none.
    maxcode: [18]i32 = @splat(-1),
    /// symbols index minus first code, per length.
    valoff: [17]i32 = @splat(0),
    symbols: [256]u8 = @splat(0),
    defined: bool = false,

    fn build(h: *Huffman, counts: *const [16]u8, symbols: []const u8) Error!void {
        h.* = .{};
        @memcpy(h.symbols[0..symbols.len], symbols);
        var code: i32 = 0;
        var k: usize = 0;
        for (1..17) |len| {
            const n = counts[len - 1];
            h.valoff[len] = @as(i32, @intCast(k)) - code;
            if (n > 0) {
                for (0..n) |_| {
                    if (len <= lookup_bits) {
                        const shift: u4 = @intCast(lookup_bits - len);
                        const first: usize = @as(usize, @intCast(code)) << shift;
                        const span: usize = @as(usize, 1) << shift;
                        if (first + span > h.fast.len) return error.InvalidJpeg;
                        @memset(h.fast[first .. first + span], @as(u16, @intCast(len << 8)) | symbols[k]);
                    }
                    code += 1;
                    k += 1;
                }
                if (code > (@as(i32, 1) << @intCast(len))) return error.InvalidJpeg;
                h.maxcode[len] = code - 1;
            }
            code <<= 1;
        }
        h.maxcode[17] = std.math.maxInt(i32);
        h.defined = true;
    }
};

const Component = struct {
    id: u8 = 0,
    h: u8 = 1,
    v: u8 = 1,
    tq: u8 = 0,
    td: u8 = 0,
    ta: u8 = 0,
    /// Plane stride and height in samples (whole MCUs).
    stride: usize = 0,
    rows: usize = 0,
    dc_pred: i32 = 0,
};

const Parser = struct {
    data: []const u8,
    pos: usize = 0,

    fn expectSoi(p: *Parser) Error!void {
        if (p.data.len < 4 or p.data[0] != 0xFF or p.data[1] != 0xD8) return error.InvalidJpeg;
        p.pos = 2;
    }

    fn nextMarker(p: *Parser) Error!u8 {
        while (p.pos < p.data.len and p.data[p.pos] != 0xFF) p.pos += 1;
        while (p.pos < p.data.len and p.data[p.pos] == 0xFF) p.pos += 1;
        if (p.pos >= p.data.len) return error.InvalidJpeg;
        const m = p.data[p.pos];
        p.pos += 1;
        return m;
    }

    fn segment(p: *Parser) Error![]const u8 {
        if (p.pos + 2 > p.data.len) return error.InvalidJpeg;
        const len = std.mem.readInt(u16, p.data[p.pos..][0..2], .big);
        if (len < 2 or p.pos + len > p.data.len) return error.InvalidJpeg;
        const seg = p.data[p.pos + 2 .. p.pos + len];
        p.pos += len;
        return seg;
    }
};

const BitReader = struct {
    data: []const u8,
    pos: usize,
    acc: u64 = 0,
    count: u8 = 0,
    /// Set once a marker is reached; further bits read as zeros.
    marker: bool = false,

    inline fn fill(br: *BitReader) void {
        while (br.count <= 56) {
            var byte: u8 = 0;
            if (!br.marker and br.pos < br.data.len) {
                byte = br.data[br.pos];
                if (byte == 0xFF) {
                    const next = if (br.pos + 1 < br.data.len) br.data[br.pos + 1] else 0xD9;
                    if (next == 0x00) {
                        br.pos += 2;
                    } else {
                        br.marker = true;
                        byte = 0;
                    }
                } else br.pos += 1;
            }
            br.acc |= @as(u64, byte) << @intCast(56 - br.count);
            br.count += 8;
        }
    }

    inline fn peek(br: *BitReader, n: u6) u32 {
        return @intCast(br.acc >> @intCast(64 - @as(u8, n)));
    }

    inline fn consume(br: *BitReader, n: u6) void {
        br.acc <<= n;
        br.count -= n;
    }

    inline fn bits(br: *BitReader, n: u6) u32 {
        if (n == 0) return 0;
        if (br.count < n) br.fill();
        const v = br.peek(n);
        br.consume(n);
        return v;
    }

    inline fn decode(br: *BitReader, h: *const Huffman) Error!u8 {
        if (br.count < 16) br.fill();
        const e = h.fast[br.peek(lookup_bits)];
        if (e != 0) {
            br.consume(@intCast(e >> 8));
            return @truncate(e);
        }
        var len: u6 = lookup_bits + 1;
        while (len <= 16) : (len += 1) {
            const code: i32 = @intCast(br.peek(len));
            if (code <= h.maxcode[len]) {
                br.consume(len);
                const idx = code + h.valoff[len];
                if (idx < 0 or idx > 255) return error.InvalidJpeg;
                return h.symbols[@intCast(idx)];
            }
        }
        return error.InvalidJpeg;
    }

    inline fn extend(v: u32, s: u5) i32 {
        if (s == 0) return 0;
        const iv: i32 = @intCast(v);
        return if (v < (@as(u32, 1) << (s - 1))) iv - (@as(i32, 1) << s) + 1 else iv;
    }

    /// Skip to the next RSTn marker and reset the bit buffer.
    fn restart(br: *BitReader) Error!void {
        br.acc = 0;
        br.count = 0;
        br.marker = false;
        while (br.pos + 1 < br.data.len) : (br.pos += 1) {
            if (br.data[br.pos] == 0xFF and br.data[br.pos + 1] >= 0xD0 and br.data[br.pos + 1] <= 0xD7) {
                br.pos += 2;
                return;
            }
        }
        return error.InvalidJpeg;
    }
};

/// Cosine basis, idct_basis[x][u] = C(u)/2 · cos((2x+1)uπ/16), as columns
/// over x so a row transform is a sum of vectors.
const Vec8 = @Vector(8, f32);
const idct_cols: [8]Vec8 = blk: {
    @setEvalBranchQuota(10_000);
    var cols: [8]Vec8 = undefined;
    for (0..8) |u| {
        var col: [8]f32 = undefined;
        for (0..8) |x| {
            const cu: f64 = if (u == 0) 1.0 / @sqrt(2.0) else 1.0;
            col[x] = @floatCast(cu / 2.0 * @cos(@as(f64, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16.0));
        }
        cols[u] = col;
    }
    break :blk cols;
};

fn idctBlock(coef: *const [64]f32, out: []u8, stride: usize) void {
    var tmp: [8]Vec8 = undefined;
    // Rows: tmp[v] = Σ_u F[v][u] · basis_u
    for (0..8) |v| {
        const row = coef[v * 8 ..][0..8];
        var acc: Vec8 = idct_cols[0] * @as(Vec8, @splat(row[0]));
        inline for (1..8) |u| {
            if (row[u] != 0) acc += idct_cols[u] * @as(Vec8, @splat(row[u]));
        }
        tmp[v] = acc;
    }
    // Columns: out[y] = Σ_v basis_v[y] · tmp[v]
    inline for (0..8) |y| {
        var acc: Vec8 = tmp[0] * @as(Vec8, @splat(idct_cols[0][y]));
        inline for (1..8) |v| acc += tmp[v] * @as(Vec8, @splat(idct_cols[v][y]));
        acc += @splat(128.5);
        acc = @max(@min(acc, @as(Vec8, @splat(255.0))), @as(Vec8, @splat(0.0)));
        const px: @Vector(8, u8) = @intFromFloat(acc);
        out[y * stride ..][0..8].* = px;
    }
}

pub const Decoder = struct {
    max_width: u16,
    max_height: u16,
    /// Scratch planes, one per component, sized for max_width × max_height
    /// with 2×2 subsampling headroom.
    planes: [3][]u8,
    gpa: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator, max_width: u16, max_height: u16) !Decoder {
        const w = (@as(usize, max_width) + 15) / 16 * 16;
        const h = (@as(usize, max_height) + 15) / 16 * 16;
        var planes: [3][]u8 = undefined;
        var n: usize = 0;
        errdefer for (planes[0..n]) |pl| gpa.free(pl);
        for (&planes) |*pl| {
            pl.* = try gpa.alloc(u8, w * h);
            n += 1;
        }
        return .{ .max_width = max_width, .max_height = max_height, .planes = planes, .gpa = gpa };
    }

    pub fn deinit(d: *Decoder) void {
        for (d.planes) |pl| d.gpa.free(pl);
        d.* = undefined;
    }

    /// Decode a baseline JPEG into packed rgb24 (`width * height * 3`
    /// bytes, row-major, no padding). Returns the dimensions.
    pub fn decode(d: *Decoder, bytes: []const u8, rgb: []u8) Error!Info {
        var qt: [4][64]f32 = undefined;
        var qt_defined: [4]bool = @splat(false);
        var dc: [4]Huffman = @splat(.{});
        var ac: [4]Huffman = @splat(.{});
        var comps: [3]Component = @splat(.{});
        var ncomp: usize = 0;
        var width: u16 = 0;
        var height: u16 = 0;
        var restart_interval: u16 = 0;
        var scanned = false;

        var p: Parser = .{ .data = bytes };
        try p.expectSoi();
        while (true) {
            const m = try p.nextMarker();
            switch (m) {
                0xD8 => return error.InvalidJpeg,
                0xD9 => break,
                0xDB => {
                    var seg = try p.segment();
                    while (seg.len > 0) {
                        const pq = seg[0] >> 4;
                        const tq = seg[0] & 15;
                        if (tq > 3) return error.InvalidJpeg;
                        const n: usize = if (pq == 0) 64 else 128;
                        if (seg.len < 1 + n) return error.InvalidJpeg;
                        for (0..64) |k| {
                            const v: u16 = if (pq == 0) seg[1 + k] else std.mem.readInt(u16, seg[1 + 2 * k ..][0..2], .big);
                            qt[tq][k] = @floatFromInt(v);
                        }
                        qt_defined[tq] = true;
                        seg = seg[1 + n ..];
                    }
                },
                0xC4 => {
                    var seg = try p.segment();
                    while (seg.len > 0) {
                        if (seg.len < 17) return error.InvalidJpeg;
                        const tc = seg[0] >> 4;
                        const th = seg[0] & 15;
                        if (tc > 1 or th > 3) return error.InvalidJpeg;
                        const counts = seg[1..17];
                        var total: usize = 0;
                        for (counts) |c| total += c;
                        if (total > 256 or seg.len < 17 + total) return error.InvalidJpeg;
                        const table = if (tc == 0) &dc[th] else &ac[th];
                        try table.build(counts, seg[17 .. 17 + total]);
                        seg = seg[17 + total ..];
                    }
                },
                0xDD => {
                    const seg = try p.segment();
                    if (seg.len < 2) return error.InvalidJpeg;
                    restart_interval = std.mem.readInt(u16, seg[0..2], .big);
                },
                0xC0, 0xC1 => {
                    const seg = try p.segment();
                    if (seg.len < 6 or seg[0] != 8) return error.UnsupportedJpeg;
                    height = std.mem.readInt(u16, seg[1..3], .big);
                    width = std.mem.readInt(u16, seg[3..5], .big);
                    ncomp = seg[5];
                    if (width == 0 or height == 0) return error.UnsupportedJpeg;
                    if (ncomp != 1 and ncomp != 3) return error.UnsupportedJpeg;
                    if (seg.len < 6 + 3 * ncomp) return error.InvalidJpeg;
                    if (width > d.max_width or height > d.max_height) return error.FrameTooLarge;
                    for (comps[0..ncomp], 0..) |*c, i| {
                        c.* = .{ .id = seg[6 + 3 * i], .h = seg[7 + 3 * i] >> 4, .v = seg[7 + 3 * i] & 15, .tq = seg[8 + 3 * i] };
                        if (c.h < 1 or c.h > 2 or c.v < 1 or c.v > 2 or c.tq > 3) return error.UnsupportedJpeg;
                    }
                },
                0xC2, 0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF => return error.UnsupportedJpeg,
                0xDA => {
                    if (ncomp == 0) return error.InvalidJpeg;
                    const seg = try p.segment();
                    const ns = seg[0];
                    if (ns != ncomp or seg.len < 1 + 2 * ns + 3) return error.UnsupportedJpeg;
                    for (0..ns) |i| {
                        const id = seg[1 + 2 * i];
                        const c = for (comps[0..ncomp]) |*c| {
                            if (c.id == id) break c;
                        } else return error.InvalidJpeg;
                        c.td = seg[2 + 2 * i] >> 4;
                        c.ta = seg[2 + 2 * i] & 15;
                        if (c.td > 3 or c.ta > 3 or !dc[c.td].defined or !ac[c.ta].defined or !qt_defined[c.tq]) return error.InvalidJpeg;
                    }
                    p.pos = try d.scan(bytes, p.pos, comps[0..ncomp], &qt, &dc, &ac, width, height, restart_interval);
                    scanned = true;
                },
                0xD0...0xD7, 0x01 => {},
                else => _ = try p.segment(),
            }
        }
        if (!scanned) return error.InvalidJpeg;
        const n = @as(usize, width) * height * 3;
        if (rgb.len < n) return error.OutputTooSmall;
        d.toRgb(comps[0..ncomp], width, height, rgb[0..n]);
        return .{ .width = width, .height = height, .components = @intCast(ncomp) };
    }

    fn scan(
        d: *Decoder,
        bytes: []const u8,
        start: usize,
        comps: []Component,
        qt: *const [4][64]f32,
        dc: *const [4]Huffman,
        ac: *const [4]Huffman,
        width: u16,
        height: u16,
        restart_interval: u16,
    ) Error!usize {
        var hmax: usize = 1;
        var vmax: usize = 1;
        for (comps) |c| {
            hmax = @max(hmax, c.h);
            vmax = @max(vmax, c.v);
        }
        // A single-component scan is non-interleaved: one block per MCU.
        if (comps.len == 1) {
            comps[0].h = 1;
            comps[0].v = 1;
            hmax = 1;
            vmax = 1;
        }
        const mcux = (@as(usize, width) + 8 * hmax - 1) / (8 * hmax);
        const mcuy = (@as(usize, height) + 8 * vmax - 1) / (8 * vmax);
        for (comps, 0..) |*c, i| {
            c.stride = mcux * c.h * 8;
            c.rows = mcuy * c.v * 8;
            c.dc_pred = 0;
            if (c.stride * c.rows > d.planes[i].len) return error.FrameTooLarge;
        }

        var br: BitReader = .{ .data = bytes, .pos = start };
        var coef: [64]f32 = undefined;
        var todo: usize = restart_interval;
        for (0..mcuy) |my| {
            for (0..mcux) |mx| {
                if (restart_interval != 0) {
                    if (todo == 0) {
                        try br.restart();
                        for (comps) |*c| c.dc_pred = 0;
                        todo = restart_interval;
                    }
                    todo -= 1;
                }
                for (comps, 0..) |*c, ci| {
                    const q = &qt[c.tq];
                    for (0..c.v) |by| {
                        for (0..c.h) |bx| {
                            @memset(&coef, 0);
                            const t = try br.decode(&dc[c.td]);
                            if (t > 16) return error.InvalidJpeg;
                            c.dc_pred += BitReader.extend(br.bits(@intCast(t)), @intCast(t));
                            coef[0] = @as(f32, @floatFromInt(c.dc_pred)) * q[0];
                            var k: usize = 1;
                            while (k < 64) {
                                const rs = try br.decode(&ac[c.ta]);
                                const r = rs >> 4;
                                const s: u5 = @intCast(rs & 15);
                                if (s == 0) {
                                    if (r != 15) break;
                                    k += 16;
                                    continue;
                                }
                                k += r;
                                if (k > 63) return error.InvalidJpeg;
                                coef[zigzag[k]] = @as(f32, @floatFromInt(BitReader.extend(br.bits(s), s))) * q[k];
                                k += 1;
                            }
                            const x0 = (mx * c.h + bx) * 8;
                            const y0 = (my * c.v + by) * 8;
                            idctBlock(&coef, d.planes[ci][y0 * c.stride + x0 ..], c.stride);
                        }
                    }
                }
            }
        }
        // Resume marker parsing at the first marker after the entropy data.
        var pos = br.pos;
        while (pos + 1 < bytes.len) : (pos += 1) {
            if (bytes[pos] == 0xFF and bytes[pos + 1] != 0 and !(bytes[pos + 1] >= 0xD0 and bytes[pos + 1] <= 0xD7)) return pos;
        }
        return error.InvalidJpeg;
    }

    fn toRgb(d: *Decoder, comps: []const Component, width: u16, height: u16, rgb: []u8) void {
        const w: usize = width;
        if (comps.len == 1) {
            const y = d.planes[0];
            for (0..height) |row| {
                for (0..w) |x| {
                    const v = y[row * comps[0].stride + x];
                    rgb[(row * w + x) * 3 ..][0..3].* = .{ v, v, v };
                }
            }
            return;
        }
        var hmax: usize = 1;
        var vmax: usize = 1;
        for (comps) |c| {
            hmax = @max(hmax, c.h);
            vmax = @max(vmax, c.v);
        }
        const cy = comps[0];
        const cb = comps[1];
        const cr = comps[2];
        for (0..height) |row| {
            const yrow = d.planes[0][(row * cy.v / vmax) * cy.stride ..];
            const brow = d.planes[1][(row * cb.v / vmax) * cb.stride ..];
            const rrow = d.planes[2][(row * cr.v / vmax) * cr.stride ..];
            const out = rgb[row * w * 3 ..];
            for (0..w) |x| {
                const Y: i32 = yrow[x * cy.h / hmax];
                const B: i32 = @as(i32, brow[x * cb.h / hmax]) - 128;
                const R: i32 = @as(i32, rrow[x * cr.h / hmax]) - 128;
                // JFIF full-range YCbCr, 16.16 fixed point.
                const r = Y + ((91881 * R + 32768) >> 16);
                const g = Y - ((22554 * B + 46802 * R - 32768) >> 16);
                const b = Y + ((116130 * B + 32768) >> 16);
                out[x * 3 ..][0..3].* = .{ clamp8(r), clamp8(g), clamp8(b) };
            }
        }
    }
};

inline fn clamp8(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

/// Walk one JPEG from SOI to EOI and return its length. Used to check
/// that frames.pack byte ranges hold exactly one complete image.
pub fn imageLength(bytes: []const u8) Error!usize {
    var p: Parser = .{ .data = bytes };
    try p.expectSoi();
    while (true) {
        const m = try p.nextMarker();
        switch (m) {
            0xD9 => return p.pos,
            0xD0...0xD7, 0x01 => {},
            0xDA => {
                _ = try p.segment();
                // Entropy-coded data: skip stuffed bytes and RSTn.
                while (p.pos + 1 < bytes.len) : (p.pos += 1) {
                    if (bytes[p.pos] == 0xFF and bytes[p.pos + 1] != 0 and !(bytes[p.pos + 1] >= 0xD0 and bytes[p.pos + 1] <= 0xD7)) break;
                } else return error.InvalidJpeg;
            },
            else => _ = try p.segment(),
        }
    }
}

test "rejects garbage" {
    var d = try Decoder.init(std.testing.allocator, 16, 16);
    defer d.deinit();
    var out: [16 * 16 * 3]u8 = undefined;
    try std.testing.expectError(error.InvalidJpeg, d.decode("not a jpeg", &out));
    try std.testing.expectError(error.InvalidJpeg, d.decode(&.{ 0xFF, 0xD8, 0xFF, 0xD9 }, &out));
}

test "idct of a dc-only block is flat" {
    var coef: [64]f32 = @splat(0);
    coef[0] = 8 * 10; // DC = 8·(mean − 128) → mean 138
    var out: [64]u8 = undefined;
    idctBlock(&coef, &out, 8);
    for (out) |v| try std.testing.expectEqual(@as(u8, 138), v);
}
