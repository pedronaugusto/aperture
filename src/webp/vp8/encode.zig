//! VP8 written, WebP's lossy format: a key frame (RFC 6386), one partition of
//! modes and one of coefficients.
//!
//! Each macroblock takes the predictions that cost least, by the squares of
//! what is lost and the bits spent, both reckoned as they will be: the
//! prediction is made from what the decoder will have, the coefficients are
//! quantized and turned back, and their bits counted by the probabilities the
//! frame has shown so far. What is chosen is kept, and written at the end by
//! the probabilities of the whole frame. Every number is whole, so a picture
//! has the same bytes from every target.

const std = @import("std");
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const vp8 = @import("../vp8.zig");
const tables = @import("tables.zig");

const bps = vp8.bps;
const y_off = vp8.y_off;
const u_off = vp8.u_off;
const v_off = vp8.v_off;

pub const Mode = @import("../vp8l/encode.zig").Mode;

/// The most pixels along a side.
pub const max_side = 16383;

/// A picture as VP8 has it: luma for every pixel, chroma for each four.
pub const Planes = struct {
    /// Both 1 to `max_side`.
    width: u32,
    height: u32,
    y: []const u8,
    u: []const u8,
    v: []const u8,
};

pub const Options = struct {
    /// 0 to 100.
    quality: u8,
    mode: Mode,
    /// The modes' bytes are fewer: their length has 19 bits, which only a
    /// picture of many millions of pixels passes. A test passes less.
    modes_end: usize = 1 << 19,
};

/// Bits in 256ths.
const Cost = u32;

/// What a bit costs that has 1 to 255 chances in 256 of being 0, if it is.
const bit_costs: [257]u16 = costs: {
    @setEvalBranchQuota(100_000);
    var c: [257]u16 = undefined;
    c[0] = 8 * 256;
    for (c[1..], 1..) |*v, p| v.* = @intFromFloat(@round(-256.0 * @log2(@as(f64, p) / 256.0)));
    break :costs c;
};

fn bitCost(bit: u1, prob: u8) Cost {
    return if (bit == 0) bit_costs[prob] else bit_costs[256 - @as(usize, prob)];
}

const max_level = 2047;
/// Levels from here on are told apart by bits whose chances never change.
const long_level = 67;

/// The sign of a level, and the bits that tell it within its kind: at chances
/// that are the same in every file.
const fixed_costs: [max_level + 1]u16 = costs: {
    @setEvalBranchQuota(1_000_000);
    var c: [max_level + 1]u16 = undefined;
    c[0] = 0;
    for (c[1..], 1..) |*v, level| v.* = @intCast(256 + switch (level) {
        1...4 => 0,
        5...6 => bitCost(level - 5, 159),
        7...10 => bitCost((level - 7) >> 1, 165) + bitCost((level - 7) & 1, 145),
        else => extra: {
            const k = categoryOf(level);
            const probs = vp8.cat3456[k];
            const rest = level - 3 - (8 << k);
            var sum: Cost = 0;
            for (probs, 0..) |p, i| sum += bitCost((rest >> (probs.len - 1 - i)) & 1, p);
            break :extra sum;
        },
    });
    break :costs c;
};

/// Of a level past 10, which of the four kinds of extra bits it has.
fn categoryOf(level: usize) usize {
    return if (level < 19) 0 else if (level < 35) 1 else if (level < 67) 2 else 3;
}

const Probas = [4 * 8 * 3 * 11]u8;

/// Which of the frame's probabilities a coefficient of a block of type `t` has,
/// at place `n`, after one of `ctx`.
fn placeOf(t: usize, n: usize, ctx: usize) usize {
    return ((t * 8 + vp8.bands[n]) * 3 + ctx) * 11;
}

/// The cost of every coefficient by the probabilities at hand.
const Costs = struct {
    /// Of there being one more, and of the block's end: by type, band, context.
    more: [4][8][3][2]u16,
    /// Of each level, `long_level` standing for all from it on.
    level: [4][8][3][long_level + 1]u16,

    fn set(c: *Costs, probas: *const Probas) void {
        for (0..4) |t| for (0..8) |b| for (0..3) |ctx| {
            const p = probas[((t * 8 + b) * 3 + ctx) * 11 ..][0..11];
            c.more[t][b][ctx] = .{ @intCast(bitCost(0, p[0])), @intCast(bitCost(1, p[0])) };
            const level = &c.level[t][b][ctx];
            level[0] = @intCast(bitCost(0, p[1]));
            const some = bitCost(1, p[1]);
            level[1] = @intCast(some + bitCost(0, p[2]));
            const several = some + bitCost(1, p[2]);
            const few = several + bitCost(0, p[3]);
            level[2] = @intCast(few + bitCost(0, p[4]));
            for (3..5) |v| level[v] = @intCast(few + bitCost(1, p[4]) + bitCost(@intCast(v - 3), p[5]));
            const many = several + bitCost(1, p[3]);
            for (5..7) |v| level[v] = @intCast(many + bitCost(0, p[6]) + bitCost(0, p[7]));
            for (7..11) |v| level[v] = @intCast(many + bitCost(0, p[6]) + bitCost(1, p[7]));
            const most = many + bitCost(1, p[6]);
            for (11..long_level + 1) |v| {
                const k = categoryOf(v);
                level[v] = @intCast(most + bitCost(@intCast(k >> 1), p[8]) + bitCost(@intCast(k & 1), p[9 + (k >> 1)]));
            }
        };
    }

    /// The bits of a block's levels, in the order they are written.
    fn block(c: *const Costs, t: usize, first_ctx: usize, first: usize, levels: *const [16]i16, last: usize) Cost {
        var ctx = first_ctx;
        var n = first;
        var sum: Cost = 0;
        var ended = false;
        while (n < last) : (n += 1) {
            const v = @abs(levels[n]);
            const b = vp8.bands[n];
            if (n == first or ctx > 0) sum += c.more[t][b][ctx][1];
            sum += c.level[t][b][ctx][@min(v, long_level)];
            sum += fixed_costs[v];
            ctx = @min(v, 2);
            ended = true;
        }
        if (n < 16 and (!ended or ctx > 0)) sum += c.more[t][vp8.bands[n]][ctx][0];
        return sum;
    }
};

/// How often each of the frame's probabilities was asked, and gave a 1.
const Counts = struct {
    asked: [4 * 8 * 3 * 11][2]u32 = @splat(.{ 0, 0 }),
};

/// Bits, each by its chances of being 0, most significant byte first.
const Output = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    /// The range less one, in [127, 254].
    range: u32 = 254,
    value: u64 = 0,
    /// Bits of `value` that are not yet settled, less 24.
    count: i32 = -24,

    fn bit(o: *Output, b: u1, prob: u32) Allocator.Error!void {
        const split = (o.range * prob) >> 8;
        if (b == 0) {
            o.range = split;
        } else {
            o.value += split + 1;
            o.range -= split + 1;
        }
        if (o.range >= 127) return;
        const shift: u5 = @intCast(7 - std.math.log2_int(u32, o.range + 1));
        o.range = ((o.range + 1) << shift) - 1;
        o.value <<= shift;
        o.count += shift;
        if (o.count >= 0) try o.settle();
    }

    /// Gives out the top byte, and a carry to those before it.
    fn settle(o: *Output) Allocator.Error!void {
        const at: u6 = @intCast(o.count + 24);
        const top: u32 = @intCast(o.value >> at);
        if (top & 0x100 != 0) {
            var i = o.bytes.items.len;
            while (i > 0) {
                i -= 1;
                o.bytes.items[i] +%= 1;
                if (o.bytes.items[i] != 0) break;
            }
        }
        try o.bytes.append(o.gpa, @truncate(top));
        o.value &= (@as(u64, 1) << at) - 1;
        o.count -= 8;
    }

    fn literal(o: *Output, v: u32, n: u5) Allocator.Error!void {
        var k = n;
        while (k > 0) {
            k -= 1;
            try o.bit(@truncate(v >> k), 128);
        }
    }

    fn flag(o: *Output, v: bool) Allocator.Error!void {
        try o.bit(@intFromBool(v), 128);
    }

    fn finish(o: *Output) Allocator.Error!void {
        for (0..32) |_| try o.bit(0, 128);
    }
};

/// The steps of one kind of block: its first coefficient's, and the others'.
const Steps = [2]i32;

/// A segment: how coarse its macroblocks are.
const Segment = struct {
    quantizer: u7,
    y1: Steps,
    y2: Steps,
    uv: Steps,
    /// The squares lost that a bit is worth, in 1024ths.
    lambda: u64,
    filter: u6,

    fn of(quantizer: u7) Segment {
        const q: usize = quantizer;
        const ac: i32 = tables.ac_table[q];
        // What the loop filter smooths is a part of a step.
        const filter = ((@as(u32, tables.ac_table[q]) >> 2) * 96) >> 6;
        return .{
            .quantizer = quantizer,
            .y1 = .{ tables.dc_table[q], ac },
            .y2 = .{ @as(i32, tables.dc_table[q]) * 2, @max(8, (ac * 101581) >> 16) },
            .uv = .{ tables.dc_table[@min(q, 117)], ac },
            .lambda = @intCast(@divFloor(@as(i64, ac) * ac * lambda_part, 1024) + 1),
            .filter = @intCast(if (filter < 2) 0 else @min(filter, 63)),
        };
    }
};

/// A bit's worth, in 1024ths of 1024ths of a step's square.
const lambda_part = 20 * 1024;

/// The levels of a block and where the last that is not 0 ends.
const Levels = struct {
    v: [16]i16 = @splat(0),
    last: usize = 0,
};

/// A macroblock as it is chosen: its modes, and its levels: sixteen of luma,
/// four each of the chromas, and the sixteen first ones of the luma by
/// themselves.
const Choice = struct {
    small: bool = false,
    modes: [16]u8 = @splat(0),
    uv_mode: u8 = 0,
    levels: [25]Levels = @splat(.{}),
};

/// What of a macroblock is kept until the frame is written.
const Kept = struct {
    small: bool,
    skip: bool,
    segment: u2,
    uv_mode: u8,
    modes: [16]u8,
};

/// Which blocks along an edge have coefficients, as the decoder reckons it.
const Edge = struct {
    y: [4]u1 = @splat(0),
    uv: [2][2]u1 = @splat(@splat(0)),
    dc: u1 = 0,
};

const Top = struct { y: [16]u8 = @splat(127), u: [8]u8 = @splat(127), v: [8]u8 = @splat(127) };

/// `planes` as a VP8 key frame, its tag first; the caller's to free.
pub fn encode(gpa: Allocator, planes: Planes, options: Options) Allocator.Error![]u8 {
    aegis.assert.invariant(planes.width > 0 and planes.width <= max_side and planes.height > 0 and planes.height <= max_side, "a side has 14 bits");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const e = try arena.allocator().create(Encoder);
    e.* = .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .planes = planes,
        .mode = options.mode,
        .across = (planes.width + 15) >> 4,
        .down = (planes.height + 15) >> 4,
    };
    defer e.levels.deinit(gpa);
    try e.prepare(options.quality);
    e.costs.set(&e.probas);
    try e.choose();
    if (options.mode == .small) {
        e.learn();
        e.knows = true;
        try e.choose();
    }
    while (true) {
        if (try e.written(options.modes_end)) |bytes| return bytes;
        e.spare = switch (e.spare) {
            .none => .fours,
            .fours => .all,
            .all => aegis.assert.never("the least modes of the largest picture take 450 KB"),
        };
        if (e.spare == .all) {
            @memset(e.map, 0);
            e.segment_count = 1;
            e.segments = @splat(.of(quantizerOf(options.quality)));
        }
        e.learn();
        try e.choose();
    }
}

/// What the modes do without, for the first partition to hold them.
const Spare = enum {
    none,
    /// No macroblock tells the modes of its four by fours.
    fours,
    /// Nor any mode but the one, a segment, or that it has no coefficients.
    all,
};

const Encoder = struct {
    gpa: Allocator,
    arena: Allocator,
    planes: Planes,
    mode: Mode,
    across: usize,
    down: usize,

    segments: [4]Segment = undefined,
    segment_count: usize = 1,
    /// Each macroblock's.
    map: []u2 = &.{},
    kept: []Kept = &.{},
    /// Every block's levels, in the order they are written: how many, and they.
    levels: std.ArrayList(i16) = .empty,

    probas: Probas = tables.coeffs_proba0,
    counts: Counts = .{},
    costs: Costs = undefined,

    spare: Spare = .none,
    /// The costs are by a whole frame's counts.
    knows: bool = false,

    tops: []Top = &.{},
    top_edges: []Edge = &.{},
    left_edge: Edge = .{},
    top_modes: []u8 = &.{},
    left_modes: [4]u8 = @splat(vp8.dc_pred),
    /// What the decoder will have around and in the macroblock, and the picture
    /// there is.
    work: [vp8.work_size]u8 = undefined,
    source: [vp8.work_size]u8 = undefined,

    fn prepare(e: *Encoder, quality: u8) Allocator.Error!void {
        const count = e.across * e.down;
        e.map = try e.arena.alloc(u2, count);
        e.kept = try e.arena.alloc(Kept, count);
        e.tops = try e.arena.alloc(Top, e.across);
        e.top_edges = try e.arena.alloc(Edge, e.across);
        e.top_modes = try e.arena.alloc(u8, 4 * e.across);
        try e.divide(quantizerOf(quality));
    }

    /// Puts each macroblock into one of up to four segments: where the picture
    /// is even, an eye sees more, and the steps are finer.
    fn divide(e: *Encoder, quantizer: u7) Allocator.Error!void {
        @memset(e.map, 0);
        e.segments = @splat(.of(quantizer));
        e.segment_count = 1;
        if (e.map.len < 16 or quantizer == 0) return;
        const busy = try e.arena.alloc(u16, e.map.len);
        var sum: u64 = 0;
        for (busy, 0..) |*b, i| {
            e.load(i % e.across, i / e.across);
            b.* = business(&e.source);
            sum += b.*;
        }
        const mean: i64 = @intCast(sum / busy.len);
        // Four centres, each moved to the middle of what is nearest to it.
        var centres: [4]i64 = undefined;
        const least: i64 = std.mem.min(u16, busy);
        const most: i64 = std.mem.max(u16, busy);
        if (most - least < 64) return;
        for (&centres, 0..) |*c, i| c.* = least + @divFloor((most - least) * (2 * @as(i64, @intCast(i)) + 1), 8);
        for (0..8) |_| {
            var total: [4]i64 = @splat(0);
            var n: [4]i64 = @splat(0);
            for (busy, e.map) |b, *m| {
                m.* = nearest(&centres, b);
                total[m.*] += b;
                n[m.*] += 1;
            }
            for (&centres, total, n) |*c, t, k| if (k > 0) {
                c.* = @divFloor(t, k);
            };
        }
        for (&e.segments, centres) |*s, c| {
            // A busyness twice as great, 256 more, is worth so many steps.
            const change = std.math.clamp(@divFloor((c - mean) * segment_steps, 256), -24, 24);
            s.* = .of(@intCast(std.math.clamp(quantizer + @divFloor(change * spread(quantizer), 64), 0, 127)));
        }
        e.segment_count = 4;
    }

    /// Makes what the counts show the measure of what a choice costs.
    fn learn(e: *Encoder) void {
        e.probas = likely(&e.counts);
        e.costs.set(&e.probas);
    }

    /// Chooses every macroblock, row by row.
    fn choose(e: *Encoder) Allocator.Error!void {
        e.counts = .{};
        e.levels.clearRetainingCapacity();
        @memset(e.tops, .{});
        @memset(e.top_edges, .{});
        @memset(e.top_modes, vp8.dc_pred);
        const first = e.spare == .none and !e.knows;
        for (0..e.down) |my| {
            e.left_edge = .{};
            e.left_modes = @splat(vp8.dc_pred);
            for (0..e.across) |mx| {
                e.load(mx, my);
                e.surround(mx, my);
                try e.macroblock(mx, my);
                const top = &e.tops[mx];
                top.y = e.work[y_off + 15 * bps ..][0..16].*;
                top.u = e.work[u_off + 7 * bps ..][0..8].*;
                top.v = e.work[v_off + 7 * bps ..][0..8].*;
            }
            // What the rows so far have shown is the best guess at the next.
            if (first and (my < 8 or my % 8 == 0)) e.learn();
        }
    }

    /// The picture's macroblock into `source`, past an edge its last pixels.
    fn load(e: *Encoder, mx: usize, my: usize) void {
        const p = e.planes;
        block16(&e.source, y_off, 16, p.y, p.width, p.height, 16 * mx, 16 * my);
        const w = (p.width + 1) / 2;
        const h = (p.height + 1) / 2;
        block16(&e.source, u_off, 8, p.u, w, h, 8 * mx, 8 * my);
        block16(&e.source, v_off, 8, p.v, w, h, 8 * mx, 8 * my);
    }

    fn block16(to: *[vp8.work_size]u8, off: usize, side: usize, plane: []const u8, width: usize, height: usize, x: usize, y: usize) void {
        const wide = @min(side, width - x);
        for (0..side) |j| {
            const row = plane[@min(y + j, height - 1) * width ..][0..width];
            const out = to[off + j * bps ..][0..side];
            @memcpy(out[0..wide], row[x..][0..wide]);
            @memset(out[wide..], row[width - 1]);
        }
    }

    /// The samples above and left of the macroblock, as the decoder has them.
    fn surround(e: *Encoder, mx: usize, my: usize) void {
        const b = &e.work;
        if (mx == 0) {
            const corner: u8 = if (my > 0) 129 else 127;
            for ([3]usize{ y_off, u_off, v_off }, [3]usize{ 16, 8, 8 }) |off, side| {
                for (0..side) |j| b[off + j * bps - 1] = 129;
                b[off - bps - 1] = corner;
            }
        } else {
            for ([3]usize{ y_off, u_off, v_off }, [3]usize{ 16, 8, 8 }) |off, side| {
                for (0..side + 1) |j| b[off + j * bps - bps - 1] = b[off + j * bps - bps + side - 1];
            }
        }
        const top = &e.tops[mx];
        b[y_off - bps ..][0..16].* = top.y;
        b[u_off - bps ..][0..8].* = top.u;
        b[v_off - bps ..][0..8].* = top.v;
        const right: [4]u8 = if (my > 0 and mx + 1 == e.across) @splat(top.y[15]) else if (my == 0) @splat(127) else e.tops[mx + 1].y[0..4].*;
        for (0..4) |k| b[y_off - bps + 16 + 4 * k * bps ..][0..4].* = right;
    }

    fn macroblock(e: *Encoder, mx: usize, my: usize) Allocator.Error!void {
        const i = my * e.across + mx;
        const segment = &e.segments[e.map[i]];
        var choice: Choice = .{};
        const as_one = e.sixteens(mx, my, segment, &choice);
        if (e.spare == .none) {
            const luma = squareOf(&e.work, y_off, 16);
            var small: Choice = .{ .small = true };
            if (e.fours(mx, segment, &small, as_one)) choice = small else setSquare(&e.work, y_off, 16, &luma);
        }
        e.chroma(mx, my, segment, &choice);
        try e.keep(mx, i, &choice);
    }

    /// The best prediction of the sixteen by sixteen as one, its levels into
    /// `choice` and what the decoder makes of it into `work`; its score.
    fn sixteens(e: *Encoder, mx: usize, my: usize, s: *const Segment, choice: *Choice) u64 {
        const top = &e.top_edges[mx];
        var best: u64 = std.math.maxInt(u64);
        var kept: [16 * 16]u8 = undefined;
        const only: ?u8 = if (e.spare == .all) vp8.dc_pred else if (e.mode == .fast) e.likeliest(mx, my, &.{y_off}, s) else null;
        for ([4]u8{ vp8.dc_pred, vp8.tm_pred, vp8.ve_pred, vp8.he_pred }) |mode| {
            if (only) |o| if (mode != o) continue;
            vp8.predict16(&e.work, y_off, vp8.checkMode(mx, my, mode));
            var levels: [25]Levels = @splat(.{});
            var coefficients: [16][16]i32 = undefined;
            var firsts: [16]i32 = undefined;
            for (&coefficients, &firsts, 0..) |*c, *dc, n| {
                c.* = forward(&e.source, &e.work, y_off + vp8.scan[n]);
                dc.* = c[0];
            }
            var rate: Cost = sixteen_costs[mode];
            const second = hadamard(&firsts);
            levels[24] = e.quantize(1, 0, top.dc + @as(usize, e.left_edge.dc), &second, s.y2, s, .second);
            rate += e.costs.block(1, top.dc + @as(usize, e.left_edge.dc), 0, &levels[24].v, levels[24].last);
            var turned: [384]i16 = @splat(0);
            vp8.wht(&whole(&levels[24], s.y2), &turned);
            var tops = top.y;
            var lefts = e.left_edge.y;
            for (&coefficients, 0..) |*c, n| {
                const ctx = tops[n % 4] + @as(usize, lefts[n / 4]);
                levels[n] = e.quantize(0, 1, ctx, c, s.y1, s, .block);
                rate += e.costs.block(0, ctx, 1, &levels[n].v, levels[n].last);
                const some: u1 = @intFromBool(levels[n].last > 1);
                tops[n % 4] = some;
                lefts[n / 4] = some;
                var back = whole(&levels[n], s.y1);
                back[0] = turned[16 * n];
                vp8.transformOne(&back, &e.work, y_off + vp8.scan[n]);
            }
            const score = scoreOf(lost(&e.source, &e.work, y_off, 16), rate, s);
            if (score >= best) continue;
            best = score;
            @memset(&choice.modes, mode);
            choice.levels[0..16].* = levels[0..16].*;
            choice.levels[24] = levels[24];
            kept = squareOf(&e.work, y_off, 16);
        }
        setSquare(&e.work, y_off, 16, &kept);
        return best;
    }

    /// The mode that predicts the blocks at `offs` best by itself, before any
    /// coefficient: the luma, or both chromas.
    fn likeliest(e: *Encoder, mx: usize, my: usize, comptime offs: []const usize, s: *const Segment) u8 {
        const luma = offs[0] == y_off;
        var best: u64 = std.math.maxInt(u64);
        var found: u8 = vp8.dc_pred;
        for ([4]u8{ vp8.dc_pred, vp8.tm_pred, vp8.ve_pred, vp8.he_pred }) |mode| {
            var loss: u64 = 0;
            for (offs) |off| {
                if (luma) vp8.predict16(&e.work, off, vp8.checkMode(mx, my, mode)) else vp8.predict8(&e.work, off, vp8.checkMode(mx, my, mode));
                loss += lost(&e.source, &e.work, off, if (luma) 16 else 8);
            }
            const score = scoreOf(loss, if (luma) sixteen_costs[mode] else chroma_costs[mode], s);
            if (score < best) best, found = .{ score, mode };
        }
        return found;
    }

    fn likeliestFour(e: *Encoder, at: usize, costs: *const [10]u16, s: *const Segment) usize {
        var best: u64 = std.math.maxInt(u64);
        var found: usize = vp8.dc_pred;
        for (costs, 0..) |cost, mode| {
            vp8.predict4(&e.work, at, @intCast(mode));
            const score = scoreOf(lost(&e.source, &e.work, at, 4), cost, s);
            if (score < best) best, found = .{ score, mode };
        }
        return found;
    }

    /// The best prediction of each four by four by itself; false where that
    /// comes to `limit` or more.
    fn fours(e: *Encoder, mx: usize, s: *const Segment, choice: *Choice, limit: u64) bool {
        var tops = e.top_edges[mx].y;
        var lefts = e.left_edge.y;
        var top_modes = e.top_modes[4 * mx ..][0..4].*;
        var left_modes = e.left_modes;
        var total = scoreOf(0, bitCost(0, 145), s);
        for (0..16) |n| {
            const at = y_off + vp8.scan[n];
            const x, const y = .{ n % 4, n / 4 };
            const ctx = tops[x] + @as(usize, lefts[y]);
            const modes = &four_costs[top_modes[x]][left_modes[y]];
            var best: u64 = std.math.maxInt(u64);
            var kept: [16]u8 = undefined;
            const only: ?usize = if (e.mode == .fast) e.likeliestFour(at, modes, s) else null;
            for (0..10) |mode| {
                if (only) |o| if (mode != o) continue;
                vp8.predict4(&e.work, at, @intCast(mode));
                const c = forward(&e.source, &e.work, at);
                const levels = e.quantize(3, 0, ctx, &c, s.y1, s, .block);
                if (levels.last > 0) vp8.transformOne(&whole(&levels, s.y1), &e.work, at);
                const rate = modes[mode] + e.costs.block(3, ctx, 0, &levels.v, levels.last);
                const score = scoreOf(lost(&e.source, &e.work, at, 4), rate, s);
                if (score >= best) continue;
                best = score;
                choice.modes[n] = @intCast(mode);
                choice.levels[n] = levels;
                kept = squareOf(&e.work, at, 4);
            }
            total += best;
            if (total >= limit) return false;
            setSquare(&e.work, at, 4, &kept);
            const some: u1 = @intFromBool(choice.levels[n].last > 0);
            tops[x] = some;
            lefts[y] = some;
            top_modes[x] = choice.modes[n];
            left_modes[y] = choice.modes[n];
        }
        return true;
    }

    /// The best prediction of both chromas.
    fn chroma(e: *Encoder, mx: usize, my: usize, s: *const Segment, choice: *Choice) void {
        var best: u64 = std.math.maxInt(u64);
        var kept: [2][64]u8 = undefined;
        const only: ?u8 = if (e.spare == .all) vp8.dc_pred else if (e.mode == .fast) e.likeliest(mx, my, &.{ u_off, v_off }, s) else null;
        for ([4]u8{ vp8.dc_pred, vp8.tm_pred, vp8.ve_pred, vp8.he_pred }) |mode| {
            if (only) |o| if (mode != o) continue;
            var levels: [8]Levels = undefined;
            var rate: Cost = chroma_costs[mode];
            var loss: u64 = 0;
            for ([2]usize{ u_off, v_off }, 0..) |off, plane| {
                vp8.predict8(&e.work, off, vp8.checkMode(mx, my, mode));
                var tops = e.top_edges[mx].uv[plane];
                var lefts = e.left_edge.uv[plane];
                for (levels[4 * plane ..][0..4], 0..) |*l, n| {
                    const x, const y = .{ n % 2, n / 2 };
                    const at = off + 4 * x + 4 * y * bps;
                    const ctx = tops[x] + @as(usize, lefts[y]);
                    const c = forward(&e.source, &e.work, at);
                    l.* = e.quantize(2, 0, ctx, &c, s.uv, s, .block);
                    rate += e.costs.block(2, ctx, 0, &l.v, l.last);
                    const some: u1 = @intFromBool(l.last > 0);
                    tops[x] = some;
                    lefts[y] = some;
                    if (l.last > 0) vp8.transformOne(&whole(l, s.uv), &e.work, at);
                }
                loss += lost(&e.source, &e.work, off, 8);
            }
            const score = scoreOf(loss, rate, s);
            if (score >= best) continue;
            best = score;
            choice.uv_mode = mode;
            choice.levels[16..24].* = levels;
            kept = .{ squareOf(&e.work, u_off, 8), squareOf(&e.work, v_off, 8) };
        }
        setSquare(&e.work, u_off, 8, &kept[0]);
        setSquare(&e.work, v_off, 8, &kept[1]);
    }

    /// The levels nearest to the coefficients that are worth their bits: `c` in
    /// the order of the square, what is given in the order they are written.
    fn quantize(e: *const Encoder, t: usize, first: usize, ctx: usize, c: *const [16]i32, steps: Steps, s: *const Segment, kind: Kind) Levels {
        if (e.mode == .small) return e.trellis(t, first, ctx, c, steps, s, kind);
        var out: Levels = .{};
        for (first..16) |n| {
            const v = c[vp8.zigzag[n]];
            const step = steps[@intFromBool(n > 0)];
            const level = @min(@divTrunc(@as(i32, @intCast(@abs(v))) + ((step * rounding) >> 8), step), max_level);
            if (level == 0) continue;
            out.v[n] = @intCast(if (v < 0) -level else level);
            out.last = n + 1;
        }
        return out;
    }

    const Kind = enum {
        block,
        /// The sixteen first coefficients of the luma, over again.
        second,

        /// Squares of a coefficient to those of the pixels, as a shift.
        fn weight(k: Kind) u6 {
            return if (k == .block) 2 else 4;
        }
    };

    /// `quantize`, by the least of what is lost and spent over the whole block:
    /// each level, or one less, with what its size does to the cost of the next.
    fn trellis(e: *const Encoder, t: usize, first: usize, first_ctx: usize, c: *const [16]i32, steps: Steps, s: *const Segment, kind: Kind) Levels {
        const State = struct { score: i64, level: i16, from: u2 };
        const far = std.math.maxInt(i64) / 4;
        var states: [16][3]State = undefined;
        const more = &e.costs.more[t];
        const level_costs = &e.costs.level[t];
        // The score of nothing at all is what the others are held against.
        var best: i64 = rateScore(more[vp8.bands[first]][first_ctx][0], s);
        var best_at: ?struct { usize, u2 } = null;
        var before: [3]i64 = @splat(far);
        before[first_ctx] = 0;
        for (first..16) |n| {
            const v = c[vp8.zigzag[n]];
            const step = steps[@intFromBool(n > 0)];
            const size: i32 = @intCast(@abs(v));
            const high = @min(@divTrunc(size + (step >> 1), step), max_level);
            const band = vp8.bands[n];
            states[n] = @splat(.{ .score = far, .level = 0, .from = 0 });
            for ([3]i32{ high, high - 1, 0 }, 0..) |level, k| {
                if (level < 0 or (k == 2 and high <= 1)) continue;
                const left: i64 = size - level * step;
                // Against leaving the coefficient out.
                const loss = lossScore(left * left - @as(i64, size) * size, kind);
                const to: u2 = @intCast(@min(level, 2));
                for (0..3) |from| {
                    if (before[from] >= far) continue;
                    var rate: Cost = if (n == first or from > 0) more[band][from][1] else 0;
                    rate += level_costs[band][from][@min(@as(usize, @intCast(level)), long_level)];
                    rate += fixed_costs[@intCast(level)];
                    const score = before[from] + loss + rateScore(rate, s);
                    if (score < states[n][to].score) states[n][to] = .{ .score = score, .level = @intCast(if (v < 0) -level else level), .from = @intCast(from) };
                }
            }
            for (&before, states[n], 0..) |*b, state, ctx| {
                b.* = state.score;
                if (ctx == 0 or state.score >= far) continue;
                const end = state.score + if (n < 15) rateScore(more[vp8.bands[n + 1]][ctx][0], s) else 0;
                if (end < best) {
                    best = end;
                    best_at = .{ n, @intCast(ctx) };
                }
            }
        }
        var out: Levels = .{};
        const end, var ctx = best_at orelse return out;
        out.last = end + 1;
        var n = end;
        while (true) : (n -= 1) {
            const state = states[n][ctx];
            out.v[n] = state.level;
            ctx = state.from;
            if (n == first) break;
        }
        return out;
    }

    /// Notes what was chosen, for the macroblocks after it and for the writing.
    fn keep(e: *Encoder, mx: usize, i: usize, choice: *const Choice) Allocator.Error!void {
        const top = &e.top_edges[mx];
        const left = &e.left_edge;
        var skip = true;
        if (e.spare == .all) skip = false;
        for (choice.levels[0..24]) |l| skip = skip and l.last == 0;
        if (!choice.small) skip = skip and choice.levels[24].last == 0;
        e.kept[i] = .{ .small = choice.small, .skip = skip, .segment = e.map[i], .uv_mode = choice.uv_mode, .modes = choice.modes };
        const top_modes = e.top_modes[4 * mx ..][0..4];
        for (0..4) |k| {
            top_modes[k] = choice.modes[12 + k];
            e.left_modes[k] = choice.modes[4 * k + 3];
        }
        if (skip) {
            top.y = @splat(0);
            top.uv = @splat(@splat(0));
            left.y = @splat(0);
            left.uv = @splat(@splat(0));
            if (!choice.small) {
                top.dc = 0;
                left.dc = 0;
            }
            return;
        }
        const first: usize = @intFromBool(!choice.small);
        if (!choice.small) {
            const some = try e.keepBlock(1, 0, top.dc + @as(usize, left.dc), &choice.levels[24]);
            top.dc = some;
            left.dc = some;
        }
        for (choice.levels[0..16], 0..) |*l, n| {
            const x, const y = .{ n % 4, n / 4 };
            const some = try e.keepBlock(if (choice.small) 3 else 0, first, top.y[x] + @as(usize, left.y[y]), l);
            top.y[x] = some;
            left.y[y] = some;
        }
        for (0..2) |plane| for (choice.levels[16 + 4 * plane ..][0..4], 0..) |*l, n| {
            const x, const y = .{ n % 2, n / 2 };
            const some = try e.keepBlock(2, 0, top.uv[plane][x] + @as(usize, left.uv[plane][y]), l);
            top.uv[plane][x] = some;
            left.uv[plane][y] = some;
        };
    }

    /// One block's levels kept, and counted; whether it has any.
    fn keepBlock(e: *Encoder, t: usize, first: usize, ctx: usize, l: *const Levels) Allocator.Error!u1 {
        const last = @max(l.last, first);
        try e.levels.append(e.gpa, @intCast(last));
        try e.levels.appendSlice(e.gpa, l.v[first..last]);
        var counter: Counter = .{ .counts = &e.counts };
        tokens(&counter, t, first, ctx, l.v[first..last]) catch |err| switch (err) {};
        return @intFromBool(l.last > first);
    }

    /// The frame, or null where its first partition is too long.
    fn written(e: *Encoder, modes_end: usize) Allocator.Error!?[]u8 {
        const gpa = e.gpa;
        const probas = settled(&e.counts);
        var modes: Output = .{ .gpa = gpa };
        defer modes.bytes.deinit(gpa);
        try e.writeHeaders(&modes, &probas);
        try e.writeModes(&modes);
        try modes.finish();
        if (modes.bytes.items.len >= modes_end) return null;

        var data: Output = .{ .gpa = gpa };
        errdefer data.bytes.deinit(gpa);
        const head = vp8.frame_header_size + modes.bytes.items.len;
        try data.bytes.appendNTimes(gpa, 0, head);
        const out = data.bytes.items;
        // A key frame, of the first profile, that is shown.
        std.mem.writeInt(u24, out[0..3], @intCast((modes.bytes.items.len << 5) | (1 << 4)), .little);
        out[3..6].* = .{ 0x9d, 0x01, 0x2a };
        std.mem.writeInt(u16, out[6..8], @intCast(e.planes.width), .little);
        std.mem.writeInt(u16, out[8..10], @intCast(e.planes.height), .little);
        @memcpy(out[vp8.frame_header_size..], modes.bytes.items);

        var writer: Writer = .{ .o = &data, .probas = &probas };
        @memset(e.top_edges, .{});
        var at: usize = 0;
        for (e.kept, 0..) |*k, i| {
            const mx = i % e.across;
            if (mx == 0) e.left_edge = .{};
            const top = &e.top_edges[mx];
            const left = &e.left_edge;
            if (k.skip) {
                const dc = .{ top.dc, left.dc };
                top.* = .{};
                left.* = .{};
                if (k.small) top.dc, left.dc = dc;
                continue;
            }
            const first: usize = @intFromBool(!k.small);
            if (!k.small) {
                const some = try e.writeBlock(&writer, 1, 0, top.dc + @as(usize, left.dc), &at);
                top.dc = some;
                left.dc = some;
            }
            for (0..16) |n| {
                const some = try e.writeBlock(&writer, if (k.small) 3 else 0, first, top.y[n % 4] + @as(usize, left.y[n / 4]), &at);
                top.y[n % 4] = some;
                left.y[n / 4] = some;
            }
            for (0..2) |plane| for (0..4) |n| {
                const some = try e.writeBlock(&writer, 2, 0, top.uv[plane][n % 2] + @as(usize, left.uv[plane][n / 2]), &at);
                top.uv[plane][n % 2] = some;
                left.uv[plane][n / 2] = some;
            };
        }
        try data.finish();
        return try data.bytes.toOwnedSlice(gpa);
    }

    fn writeBlock(e: *const Encoder, w: *Writer, t: usize, first: usize, ctx: usize, at: *usize) Allocator.Error!u1 {
        const last: usize = @intCast(e.levels.items[at.*]);
        const levels = e.levels.items[at.* + 1 ..][0 .. last - first];
        at.* += 1 + levels.len;
        try tokens(w, t, first, ctx, levels);
        return @intFromBool(last > first);
    }

    fn writeHeaders(e: *const Encoder, o: *Output, probas: *const Probas) Allocator.Error!void {
        try o.flag(false); // the colour space, which is the one there is
        try o.flag(false); // samples are to be clamped
        const several = e.segment_count > 1;
        try o.flag(several);
        if (several) {
            try o.flag(true); // the macroblocks say theirs
            try o.flag(true); // and here is what each is
            try o.flag(true); // in whole numbers, not to be added
            for (e.segments) |s| {
                try o.flag(true);
                try o.literal(s.quantizer, 7);
                try o.flag(false);
            }
            for (e.segments) |s| {
                try o.flag(true);
                try o.literal(s.filter, 6);
                try o.flag(false);
            }
            for (e.segmentProbas()) |p| {
                try o.flag(true);
                try o.literal(p, 8);
            }
        }
        try o.flag(false); // the filter that is not the simple one
        // Its level is what says whether there is any at all.
        var most: u6 = 0;
        for (e.segments) |s| most = @max(most, s.filter);
        try o.literal(if (several) most else e.segments[0].filter, 6);
        try o.literal(0, 3); // sharpness
        try o.flag(false); // no level by the kind of prediction
        try o.literal(0, 2); // one partition of coefficients
        try o.literal(e.segments[0].quantizer, 7);
        for (0..5) |_| try o.flag(false); // no kind of block apart
        try o.flag(false); // the probabilities are not kept, no frame following
        for (probas, tables.coeffs_update_proba, tables.coeffs_proba0) |p, update, default| {
            const changed = p != default;
            try o.bit(@intFromBool(changed), update);
            if (changed) try o.literal(p, 8);
        }
        try o.flag(e.spare != .all); // macroblocks say where they have none
        if (e.spare != .all) try o.literal(e.skipProba(), 8);
    }

    /// The chances in 256 that a macroblock has coefficients.
    fn skipProba(e: *const Encoder) u8 {
        var n: usize = 0;
        for (e.kept) |k| n += @intFromBool(!k.skip);
        return chance(n, e.kept.len);
    }

    fn segmentProbas(e: *const Encoder) [3]u8 {
        var n: [4]usize = @splat(0);
        for (e.kept) |k| n[k.segment] += 1;
        return .{ chance(n[0] + n[1], e.kept.len), chance(n[0], n[0] + n[1]), chance(n[2], n[2] + n[3]) };
    }

    fn writeModes(e: *Encoder, o: *Output) Allocator.Error!void {
        const several = e.segment_count > 1;
        const segment_probas = e.segmentProbas();
        const skip_proba = e.skipProba();
        @memset(e.top_modes, vp8.dc_pred);
        for (e.kept, 0..) |*k, i| {
            const mx = i % e.across;
            if (mx == 0) e.left_modes = @splat(vp8.dc_pred);
            if (several) {
                const high: u1 = @intCast(k.segment >> 1);
                try o.bit(high, segment_probas[0]);
                try o.bit(@truncate(k.segment), segment_probas[1 + @as(usize, high)]);
            }
            if (e.spare != .all) try o.bit(@intFromBool(k.skip), skip_proba);
            try o.bit(@intFromBool(!k.small), 145);
            const tops = e.top_modes[4 * mx ..][0..4];
            if (!k.small) {
                const mode = k.modes[0];
                const last = mode == vp8.tm_pred or mode == vp8.he_pred;
                try o.bit(@intFromBool(last), 156);
                if (last) try o.bit(@intFromBool(mode == vp8.tm_pred), 128) else try o.bit(@intFromBool(mode == vp8.ve_pred), 163);
                @memset(tops, mode);
                @memset(&e.left_modes, mode);
            } else for (k.modes, 0..) |mode, n| {
                const p = tables.bmodes_proba[(@as(usize, tops[n % 4]) * 10 + e.left_modes[n / 4]) * 9 ..][0..9];
                for (fourPath(mode)) |step| if (step) |s| try o.bit(s[1], p[s[0]]);
                tops[n % 4] = mode;
                e.left_modes[n / 4] = mode;
            }
            try o.bit(@intFromBool(k.uv_mode != vp8.dc_pred), 142);
            if (k.uv_mode == vp8.dc_pred) continue;
            try o.bit(@intFromBool(k.uv_mode != vp8.ve_pred), 114);
            if (k.uv_mode != vp8.ve_pred) try o.bit(@intFromBool(k.uv_mode == vp8.tm_pred), 183);
        }
    }
};

/// The questions that tell a four by four's mode: which chance each has, and
/// its answer.
fn fourPath(mode: u8) [7]?struct { usize, u1 } {
    return switch (mode) {
        vp8.dc_pred => .{ .{ 0, 0 }, null, null, null, null, null, null },
        vp8.tm_pred => .{ .{ 0, 1 }, .{ 1, 0 }, null, null, null, null, null },
        vp8.ve_pred => .{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 0 }, null, null, null, null },
        vp8.he_pred => .{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 }, .{ 3, 0 }, .{ 4, 0 }, null, null },
        vp8.rd_pred => .{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 }, .{ 3, 0 }, .{ 4, 1 }, .{ 5, 0 }, null },
        vp8.vr_pred => .{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 }, .{ 3, 0 }, .{ 4, 1 }, .{ 5, 1 }, null },
        vp8.ld_pred => .{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 }, .{ 3, 1 }, .{ 6, 0 }, null, null },
        vp8.vl_pred => .{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 }, .{ 3, 1 }, .{ 6, 1 }, .{ 7, 0 }, null },
        vp8.hd_pred => .{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 }, .{ 3, 1 }, .{ 6, 1 }, .{ 7, 1 }, .{ 8, 0 } },
        vp8.hu_pred => .{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 }, .{ 3, 1 }, .{ 6, 1 }, .{ 7, 1 }, .{ 8, 1 } },
        else => aegis.assert.never("ten modes"),
    };
}

/// The bits of each mode of a four by four, by those above and left of it.
const four_costs: [10][10][10]u16 = costs: {
    @setEvalBranchQuota(100_000);
    var c: [10][10][10]u16 = undefined;
    for (&c, 0..) |*above, a| for (above, 0..) |*left, l| for (left, 0..) |*v, mode| {
        const p = tables.bmodes_proba[(a * 10 + l) * 9 ..][0..9];
        var sum: Cost = 0;
        for (fourPath(mode)) |step| if (step) |s| {
            sum += bitCost(s[1], p[s[0]]);
        };
        v.* = @intCast(sum);
    };
    break :costs c;
};

/// Of each mode of a sixteen by sixteen, with what says that it is one; and of
/// each of the chromas'. By the modes' numbers: DC, TM, V, H.
const sixteen_costs: [4]Cost = .{
    bitCost(1, 145) + bitCost(0, 156) + bitCost(0, 163),
    bitCost(1, 145) + bitCost(1, 156) + bitCost(1, 128),
    bitCost(1, 145) + bitCost(0, 156) + bitCost(1, 163),
    bitCost(1, 145) + bitCost(1, 156) + bitCost(0, 128),
};
const chroma_costs: [4]Cost = .{
    bitCost(0, 142),
    bitCost(1, 142) + bitCost(1, 114) + bitCost(1, 183),
    bitCost(1, 142) + bitCost(0, 114),
    bitCost(1, 142) + bitCost(1, 114) + bitCost(0, 183),
};

/// The chances in 256 that a bit is 0 which was so `zeros` times of `all`.
fn chance(zeros: usize, all: usize) u8 {
    if (all == 0) return 255;
    return @intCast(std.math.clamp((@as(u64, zeros) * 256 + all / 2) / all, 1, 255));
}

/// The probabilities to write by: those that suit the counts, and the defaults
/// where saying another costs more than it spares.
fn settled(counts: *const Counts) Probas {
    var out: Probas = undefined;
    for (&out, &counts.asked, tables.coeffs_proba0, tables.coeffs_update_proba) |*p, n, default, update| {
        const own = chance(n[0], @as(usize, n[0]) + n[1]);
        const kept = @as(u64, n[0]) * bitCost(0, default) + @as(u64, n[1]) * bitCost(1, default) + bitCost(0, update);
        const said = @as(u64, n[0]) * bitCost(0, own) + @as(u64, n[1]) * bitCost(1, own) + bitCost(1, update) + 8 * 256;
        p.* = if (said < kept) own else default;
    }
    return out;
}

/// The probabilities to choose by: what the counts show, and the defaults as
/// though they had been seen a few times.
fn likely(counts: *const Counts) Probas {
    const seen = 32;
    var out: Probas = undefined;
    for (&out, &counts.asked, tables.coeffs_proba0) |*p, n, default| {
        const zeros = @as(u64, n[0]) * 256 + @as(u64, default) * seen;
        p.* = @intCast(std.math.clamp(zeros / (@as(u64, n[0]) + n[1] + seen), 1, 255));
    }
    return out;
}

/// A block's levels from `first` on, up to the last that is not 0, as the
/// answers to the questions the decoder asks.
fn tokens(to: anytype, t: usize, first: usize, first_ctx: usize, levels: []const i16) @TypeOf(to.*).Error!void {
    var at = placeOf(t, first, first_ctx);
    if (levels.len == 0) return if (first < 16) to.asked(at, 0, 0);
    try to.asked(at, 0, 1);
    for (levels, first..) |level, n| {
        const v = @abs(level);
        if (v == 0) {
            try to.asked(at, 1, 0);
            at = placeOf(t, n + 1, 0);
            continue;
        }
        try to.asked(at, 1, 1);
        if (v == 1) {
            try to.asked(at, 2, 0);
        } else {
            try to.asked(at, 2, 1);
            try large(to, at, v);
        }
        try to.known(@intFromBool(level < 0), 128);
        at = placeOf(t, n + 1, if (v == 1) 1 else 2);
        if (n < 15) try to.asked(at, 0, @intFromBool(n + 1 < first + levels.len));
    }
}

fn large(to: anytype, at: usize, v: u32) @TypeOf(to.*).Error!void {
    if (v <= 4) {
        try to.asked(at, 3, 0);
        try to.asked(at, 4, @intFromBool(v > 2));
        if (v > 2) try to.asked(at, 5, @intCast(v - 3));
        return;
    }
    try to.asked(at, 3, 1);
    if (v <= 10) {
        try to.asked(at, 6, 0);
        try to.asked(at, 7, @intFromBool(v > 6));
        if (v <= 6) return to.known(@intCast(v - 5), 159);
        try to.known(@intCast((v - 7) >> 1), 165);
        return to.known(@truncate(v - 7), 145);
    }
    const k = categoryOf(v);
    try to.asked(at, 6, 1);
    try to.asked(at, 8, @intCast(k >> 1));
    try to.asked(at, 9 + (k >> 1), @truncate(k));
    const probs = vp8.cat3456[k];
    const rest = v - 3 - (@as(u32, 8) << @intCast(k));
    for (probs, 0..) |p, i| try to.known(@truncate(rest >> @intCast(probs.len - 1 - i)), p);
}

const Counter = struct {
    counts: *Counts,

    const Error = error{};

    fn asked(c: *Counter, at: usize, which: usize, bit: u1) @This().Error!void {
        c.counts.asked[at + which][bit] += 1;
    }

    fn known(_: *Counter, _: u1, _: u8) @This().Error!void {}
};

const Writer = struct {
    o: *Output,
    probas: *const Probas,

    const Error = Allocator.Error;

    fn asked(w: *Writer, at: usize, which: usize, bit: u1) @This().Error!void {
        try w.o.bit(bit, w.probas[at + which]);
    }

    fn known(w: *Writer, bit: u1, prob: u8) @This().Error!void {
        try w.o.bit(bit, prob);
    }
};

/// The quantizer of a quality: as cwebp has it, so that a number means what
/// people know it to.
fn quantizerOf(quality: u8) u7 {
    return quantizers[quality];
}

const quantizers: [101]u7 = all: {
    @setEvalBranchQuota(100_000);
    var q: [101]u7 = undefined;
    for (&q, 0..) |*v, i| {
        const c = @as(f64, i) / 100;
        const linear = if (c < 0.75) c * 2.0 / 3.0 else 2 * c - 1;
        v.* = @intFromFloat(127 * (1 - std.math.cbrt(linear)));
    }
    break :all q;
};

/// How far the segments may lie apart: less where the steps are the finest.
fn spread(quantizer: u7) i64 {
    return @min(64, 16 + @as(i64, quantizer));
}

/// The quantizer's steps for a busyness twice as great.
const segment_steps = 4;

/// What of a step rounds up, in 256ths, where no trellis weighs it.
const rounding = 96;

/// How much a macroblock's luma varies within its fours of eight by eight: the
/// logarithm to base 2 of the least square there, in 256ths.
fn business(b: *const [vp8.work_size]u8) u16 {
    var total: u32 = 0;
    for ([4]usize{ 0, 8, 8 * bps, 8 * bps + 8 }) |o| {
        var sum: u32 = 0;
        var squares: u32 = 0;
        for (0..8) |y| for (b[y_off + o + y * bps ..][0..8]) |v| {
            sum += v;
            squares += @as(u32, v) * v;
        };
        total += squares - ((sum * sum) >> 6);
    }
    // Noise of a unit or so counts as none.
    const v = (total >> 4) + 16;
    const power = std.math.log2_int(u32, v);
    const part = ((@as(u64, v) << 8) >> power) - 256;
    return @intCast(@as(u64, power) * 256 + part);
}

fn nearest(centres: *const [4]i64, v: u16) u2 {
    var best: u2 = 0;
    for (centres, 0..) |c, i| {
        if (@abs(c - v) < @abs(centres[best] - v)) best = @intCast(i);
    }
    return best;
}

/// The squares lost and the bits spent as one number: `lossScore` and
/// `rateScore` of them.
fn scoreOf(loss: u64, rate: Cost, s: *const Segment) u64 {
    return (loss << 18) + rate * s.lambda;
}

fn rateScore(rate: Cost, s: *const Segment) i64 {
    return @intCast(rate * s.lambda);
}

fn lossScore(squares: i64, kind: Encoder.Kind) i64 {
    return squares * (@as(i64, 1) << (18 - kind.weight()));
}

/// The levels as the decoder has them, in the order of the square.
fn whole(l: *const Levels, steps: Steps) [16]i16 {
    var out: [16]i16 = @splat(0);
    for (l.v[0..l.last], 0..) |v, n| out[vp8.zigzag[n]] = @truncate(@as(i32, v) * steps[@intFromBool(n > 0)]);
    return out;
}

/// The coefficients of what is between the picture and its prediction: the
/// cosine transform the decoder's undoes, twice the size of one that keeps
/// squares.
fn forward(source: *const [vp8.work_size]u8, predicted: *const [vp8.work_size]u8, at: usize) [16]i32 {
    var t: [16]i32 = undefined;
    for (0..4) |y| {
        const a = source[at + y * bps ..][0..4];
        const b = predicted[at + y * bps ..][0..4];
        var d: [4]i32 = undefined;
        for (&d, a, b) |*v, s, p| v.* = @as(i32, s) - p;
        const sum0, const sum1 = .{ d[0] + d[3], d[1] + d[2] };
        const less0, const less1 = .{ d[0] - d[3], d[1] - d[2] };
        t[4 * y ..][0..4].* = .{ (sum0 + sum1) * 8, (less0 * outer + less1 * inner + 256) >> 9, (sum0 - sum1) * 8, (less0 * inner - less1 * outer + 256) >> 9 };
    }
    var out: [16]i32 = undefined;
    for (0..4) |x| {
        const sum0, const sum1 = .{ t[x] + t[12 + x], t[4 + x] + t[8 + x] };
        const less0, const less1 = .{ t[x] - t[12 + x], t[4 + x] - t[8 + x] };
        out[x] = (sum0 + sum1 + 8) >> 4;
        out[4 + x] = (less0 * outer + less1 * inner + 32768) >> 16;
        out[8 + x] = (sum0 - sum1 + 8) >> 4;
        out[12 + x] = (less0 * inner - less1 * outer + 32768) >> 16;
    }
    return out;
}

/// The square root of 2 times the cosine and the sine of an eighth of a half
/// turn, in 4096ths.
const outer = 5352;
const inner = 2217;

/// The sixteen first coefficients over again: `vp8.wht` undoes it.
fn hadamard(in: *const [16]i32) [16]i32 {
    var t: [16]i32 = undefined;
    for (0..4) |i| t[4 * i ..][0..4].* = signs(in[4 * i ..][0..4].*);
    var out: [16]i32 = undefined;
    for (0..4) |i| for (signs(.{ t[i], t[4 + i], t[8 + i], t[12 + i] }), 0..) |v, j| {
        out[4 * j + i] = (v + 1) >> 1;
    };
    return out;
}

fn signs(v: [4]i32) [4]i32 {
    const a, const b = .{ v[0] + v[3], v[1] + v[2] };
    const c, const d = .{ v[0] - v[3], v[1] - v[2] };
    return .{ a + b, c + d, a - b, c - d };
}

/// The squares of what is between the picture and what the decoder will have.
fn lost(a: *const [vp8.work_size]u8, b: *const [vp8.work_size]u8, at: usize, comptime side: usize) u64 {
    var sum: u32 = 0;
    for (0..side) |y| {
        const x: @Vector(side, i16) = @as(@Vector(side, u8), a[at + y * bps ..][0..side].*);
        const z: @Vector(side, i16) = @as(@Vector(side, u8), b[at + y * bps ..][0..side].*);
        const d: @Vector(side, i32) = x - z;
        sum += @reduce(.Add, @as(@Vector(side, u32), @intCast(d * d)));
    }
    return sum;
}

fn squareOf(b: *const [vp8.work_size]u8, at: usize, comptime side: usize) [side * side]u8 {
    var out: [side * side]u8 = undefined;
    for (0..side) |y| out[y * side ..][0..side].* = b[at + y * bps ..][0..side].*;
    return out;
}

fn setSquare(b: *[vp8.work_size]u8, at: usize, comptime side: usize, from: *const [side * side]u8) void {
    for (0..side) |y| b[at + y * bps ..][0..side].* = from[y * side ..][0..side].*;
}

test "the transforms come back through the decoder's, to a unit" {
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    for (0..400) |round| {
        var a: [vp8.work_size]u8 = @splat(0);
        var b: [vp8.work_size]u8 = @splat(0);
        for (0..4) |y| for (0..4) |x| {
            a[y_off + y * bps + x] = if (round < 200) r.int(u8) else @intCast(100 + 20 * x + y);
            b[y_off + y * bps + x] = if (round % 2 == 0) 128 else r.int(u8);
        };
        const c = forward(&a, &b, y_off);
        var in: [16]i16 = undefined;
        for (&in, c) |*v, w| v.* = @intCast(w);
        vp8.transformOne(&in, &b, y_off);
        for (0..4) |y| for (0..4) |x| try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(a[y_off + y * bps + x])), @as(f32, @floatFromInt(b[y_off + y * bps + x])), 1);

        var firsts: [16]i32 = undefined;
        for (&firsts) |*v| v.* = r.intRangeAtMost(i32, -2040, 2040);
        var second: [16]i16 = undefined;
        for (&second, hadamard(&firsts)) |*v, w| v.* = @intCast(w);
        var out: [384]i16 = undefined;
        vp8.wht(&second, &out);
        for (firsts, 0..) |v, n| try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(v)), @as(f32, @floatFromInt(out[16 * n])), 1);
    }
}

test "modes that take too many bytes are told in fewer" {
    const testing = std.testing;
    var random: std.Random.DefaultPrng = .init(11);
    var y: [160 * 160]u8 = undefined;
    // Slopes of many ways with noise on them: modes of every kind.
    for (&y, 0..) |*v, i| v.* = @intCast(@min(255, (i % 160) * ((i / 1600) % 4) / 3 + (i / 160) * (((i % 160) / 16) % 5) / 4 + random.random().uintLessThan(u8, 30)));
    const chroma: [80 * 80]u8 = @splat(90);
    const planes: Planes = .{ .width = 160, .height = 160, .y = &y, .u = &chroma, .v = &chroma };
    var before: usize = 1 << 19;
    for (0..3) |_| {
        const bytes = try encode(testing.allocator, planes, .{ .quality = 60, .mode = .default, .modes_end = before });
        defer testing.allocator.free(bytes);
        const modes = std.mem.readInt(u24, bytes[0..3], .little) >> 5;
        try testing.expect(modes < before);
        before = modes;
        var budget: aegis.bounded.Budget(usize) = .init(1 << 20);
        var d: vp8.Decoder = .init(testing.allocator, testing.io, &budget, bytes);
        defer d.deinit();
        const frame = try d.decode();
        var off: u64 = 0;
        for (frame.y, y) |a, b| off += @abs(@as(i32, a) - b);
        try testing.expect(off < 12 * y.len);
    }
    // The least there are: under four bits a macroblock, and the headers.
    try testing.expect(before < 100 + 160);
}

test "a quality is a quantizer, finer with every step up" {
    try std.testing.expectEqual(@as(u7, 127), quantizerOf(0));
    try std.testing.expectEqual(@as(u7, 26), quantizerOf(75));
    try std.testing.expectEqual(@as(u7, 0), quantizerOf(100));
    for (quantizers[0..100], quantizers[1..]) |a, b| try std.testing.expect(b <= a);
}
