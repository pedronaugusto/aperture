//! A component's samples brought to the image's size, and the components
//! turned to output colour, as libjpeg-turbo does by default: its "fancy"
//! (triangle) upsampling for 2:1 across, down or both, with its alternating
//! rounding; a box for other whole ratios (and for a component of two
//! samples' width or less); the rows above the first and below the last
//! taken as the first and last; and YCbCr to RGB (or YCCK to CMYK) through
//! its 16-bit fixed-point tables.

const std = @import("std");

/// A component's samples: `width` by `height` of them, rows `stride`
/// apart, each standing for `across` by `down` pixels of the image.
pub const Plane = struct {
    samples: []const u8,
    stride: usize,
    width: usize,
    height: usize,
    across: u4,
    down: u4,
    /// Whether what lies between two samples is made of both: libjpeg does so but
    /// where a block is one sample.
    smooth: bool = true,

    fn row(p: Plane, y: usize) []const u8 {
        return p.samples[y * p.stride ..][0..p.stride];
    }

    /// Row `y` of the samples, the first and last repeated past the edges.
    fn clamped(p: Plane, y: isize) []const u8 {
        return p.row(@intCast(std.math.clamp(y, 0, @as(isize, @intCast(p.height)) - 1)));
    }
};

/// Whether `h` by `v` sampling can be brought to `hmax` by `vmax`: libjpeg
/// refuses a ratio that is not a whole number too.
pub fn supported(h: u4, v: u4, hmax: u4, vmax: u4) bool {
    return hmax % h == 0 and vmax % v == 0;
}

/// Row `y` of the image as `p` gives it: `into.len` samples of it, made in
/// `into`, or the plane's own where they are the image's already.
pub fn line(p: Plane, y: usize, into: []u8) []const u8 {
    const hx = p.across;
    const vx = p.down;
    if (hx == 1 and vx == 1) return p.row(y)[0..into.len];
    // The nearer row of two, and the one past it.
    const near = p.row(y / vx);
    if (!p.smooth) {
        box(near, hx, into);
    } else if (vx == 2 and (hx == 1 or (hx == 2 and p.width > 2))) {
        const below = y % 2 == 1;
        const far = p.clamped(@as(isize, @intCast(y / 2)) + @as(isize, if (below) 1 else -1));
        // libjpeg's h1v2 is fancy at every width.
        if (hx == 1) fancyDown(near, far, if (below) 2 else 1, into) else fancyBoth(near, far, p.width, into);
    } else if (hx == 2 and vx == 1 and p.width > 2) {
        fancyAcross(near, p.width, into);
    } else box(near, hx, into);
    return into;
}

/// Samples taken at once.
const lanes = 16;
const Bytes = @Vector(lanes, u8);
const Words = @Vector(lanes, u16);

fn words(in: []const u8, at: usize) Words {
    return @as(Bytes, in[at..][0..lanes].*);
}

/// `even` and `odd`, each sum over 2 to the `shift`, taken by turns.
fn paired(even: Words, odd: Words, comptime shift: u4) [2 * lanes]u8 {
    const mask = comptime blk: {
        var m: [2 * lanes]i32 = undefined;
        for (&m, 0..) |*o, i| o.* = if (i % 2 == 0) i / 2 else ~@as(i32, i / 2);
        break :blk m;
    };
    const a: Bytes = @intCast(even >> @splat(shift));
    const b: Bytes = @intCast(odd >> @splat(shift));
    return @shuffle(u8, a, b, mask);
}

/// Each sample `n` times across, as far as `dst` reaches.
fn box(in: []const u8, n: usize, dst: []u8) void {
    for (dst, 0..) |*o, x| o.* = in[x / n];
}

/// jdsample.c's h1v2_fancy_upsample: 3/4 of the nearer row and 1/4 of the
/// further.
fn fancyDown(near: []const u8, far: []const u8, bias: u16, dst: []u8) void {
    var x: usize = 0;
    while (x + lanes <= dst.len) : (x += lanes) {
        const sum = words(near, x) * @as(Words, @splat(3)) + words(far, x) + @as(Words, @splat(bias));
        dst[x..][0..lanes].* = @as(Bytes, @intCast(sum >> @splat(2)));
    }
    while (x < dst.len) : (x += 1) dst[x] = @intCast((@as(u16, near[x]) * 3 + far[x] + bias) >> 2);
}

/// jdsample.c's h2v1_fancy_upsample: 3/4 of the nearer sample and 1/4 of
/// the further, rounding alternately down and up; the edge samples kept.
fn fancyAcross(in: []const u8, width: usize, dst: []u8) void {
    var out: [2]u8 = undefined;
    var c: usize = 0;
    while (c < width) : (c += 1) {
        // Between the edges, as many at once as their neighbours reach.
        while (c > 0 and c + lanes < width and 2 * (c + lanes) <= dst.len) : (c += lanes) {
            const three = words(in, c) * @as(Words, @splat(3));
            dst[2 * c ..][0 .. 2 * lanes].* = paired(three + words(in, c - 1) + @as(Words, @splat(1)), three + words(in, c + 1) + @as(Words, @splat(2)), 2);
        }
        const v: u16 = in[c];
        if (c == 0) {
            out = .{ in[0], @intCast((v * 3 + in[1] + 2) >> 2) };
        } else if (c == width - 1) {
            out = .{ @intCast((v * 3 + in[c - 1] + 1) >> 2), in[c] };
        } else {
            out = .{ @intCast((v * 3 + in[c - 1] + 1) >> 2), @intCast((v * 3 + in[c + 1] + 2) >> 2) };
        }
        for (0..2) |k| if (2 * c + k < dst.len) {
            dst[2 * c + k] = out[k];
        };
    }
}

/// jdsample.c's h2v2_fancy_upsample: the triangle filter down (3/4 of the
/// nearer row `in0`, 1/4 of `in1`) and across, 9/16, 3/16, 3/16, 1/16.
fn fancyBoth(in0: []const u8, in1: []const u8, width: usize, dst: []u8) void {
    const sum = struct {
        fn at(a: []const u8, b: []const u8, c: usize) u16 {
            return @as(u16, a[c]) * 3 + b[c];
        }
    }.at;
    const sums = struct {
        fn at(a: []const u8, b: []const u8, c: usize) Words {
            return words(a, c) * @as(Words, @splat(3)) + words(b, c);
        }
    }.at;
    var out: [2]u8 = undefined;
    var c: usize = 0;
    while (c < width) : (c += 1) {
        while (c > 0 and c + lanes < width and 2 * (c + lanes) <= dst.len) : (c += lanes) {
            const three = sums(in0, in1, c) * @as(Words, @splat(3));
            dst[2 * c ..][0 .. 2 * lanes].* = paired(three + sums(in0, in1, c - 1) + @as(Words, @splat(8)), three + sums(in0, in1, c + 1) + @as(Words, @splat(7)), 4);
        }
        const this = sum(in0, in1, c);
        if (c == 0) {
            out = .{ @intCast((this * 4 + 8) >> 4), @intCast((this * 3 + sum(in0, in1, 1) + 7) >> 4) };
        } else if (c == width - 1) {
            out = .{ @intCast((this * 3 + sum(in0, in1, c - 1) + 8) >> 4), @intCast((this * 4 + 7) >> 4) };
        } else {
            out = .{ @intCast((this * 3 + sum(in0, in1, c - 1) + 8) >> 4), @intCast((this * 3 + sum(in0, in1, c + 1) + 7) >> 4) };
        }
        for (0..2) |k| if (2 * c + k < dst.len) {
            dst[2 * c + k] = out[k];
        };
    }
}

const scale_bits = 16;
const one_half: i32 = 1 << (scale_bits - 1);

fn fix(comptime v: f64) i32 {
    return @intFromFloat(@floor(v * (1 << scale_bits) + 0.5));
}

/// jdcolor.c's tables: Cr's part of red, Cb's of blue (rounded), and
/// their parts of green (unrounded, summed then shifted).
const tables = blk: {
    @setEvalBranchQuota(10_000);
    var t: struct { cr_r: [256]i32, cb_b: [256]i32, cr_g: [256]i32, cb_g: [256]i32 } = undefined;
    for (0..256) |i| {
        const x: i32 = @as(i32, @intCast(i)) - 128;
        t.cr_r[i] = (fix(1.40200) * x + one_half) >> scale_bits;
        t.cb_b[i] = (fix(1.77200) * x + one_half) >> scale_bits;
        t.cr_g[i] = -fix(0.71414) * x;
        t.cb_g[i] = -fix(0.34414) * x + one_half;
    }
    break :blk t;
};

fn clamp(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

/// YCbCr to RGB.
pub fn rgb(y: u8, cb: u8, cr: u8) [3]u8 {
    const yy: i32 = y;
    return .{
        clamp(yy + tables.cr_r[cr]),
        clamp(yy + ((tables.cb_g[cb] + tables.cr_g[cr]) >> scale_bits)),
        clamp(yy + tables.cb_b[cb]),
    };
}

/// `rgb` of each pixel of a row, three bytes a pixel into `out`.
pub fn rgbRow(y: []const u8, cb: []const u8, cr: []const u8, out: []u8) void {
    var x: usize = 0;
    while (x + lanes <= y.len) : (x += lanes) {
        const luma: Shorts = @as(Bytes, y[x..][0..lanes].*);
        const b = @as(Shorts, @as(Bytes, cb[x..][0..lanes].*)) - @as(Shorts, @splat(128));
        const r = @as(Shorts, @as(Bytes, cr[x..][0..lanes].*)) - @as(Shorts, @splat(128));
        // Each weight less its whole part, which is added by itself, fits 16
        // bits, and its product with a sample 32.
        const red = luma + r + weighed(r, fix(1.40200) - one, b, 0);
        const green = luma - r + weighed(r, one - fix(0.71414), b, -fix(0.34414));
        const blue = luma + b + b + weighed(r, 0, b, fix(1.77200) - 2 * one);
        out[3 * x ..][0 .. 3 * lanes].* = threes(clamped8(red), clamped8(green), clamped8(blue));
    }
    while (x < y.len) : (x += 1) out[3 * x ..][0..3].* = rgb(y[x], cb[x], cr[x]);
}

const one: i32 = 1 << scale_bits;
const Shorts = @Vector(lanes, i16);

/// `r` and `b`, each by its weight, their sum rounded to a whole number.
fn weighed(r: Shorts, comptime of_r: i16, b: Shorts, comptime of_b: i16) Shorts {
    const Wide = @Vector(lanes, i32);
    const sum = @as(Wide, r) * @as(Wide, @splat(of_r)) + @as(Wide, b) * @as(Wide, @splat(of_b)) + @as(Wide, @splat(one_half));
    return @intCast(sum >> @splat(scale_bits));
}

fn clamped8(v: Shorts) Bytes {
    return @intCast(@min(@max(v, @as(Shorts, @splat(0))), @as(Shorts, @splat(255))));
}

/// A byte of each in turn.
fn threes(a: Bytes, b: Bytes, c: Bytes) [3 * lanes]u8 {
    const joined, const last = comptime blk: {
        var ab: [2 * lanes]i32 = undefined;
        for (&ab, 0..) |*m, i| m.* = if (i < lanes) i else ~@as(i32, i - lanes);
        var all: [3 * lanes]i32 = undefined;
        for (&all, 0..) |*m, i| m.* = switch (i % 3) {
            0 => i / 3,
            1 => lanes + i / 3,
            else => ~@as(i32, i / 3),
        };
        break :blk .{ ab, all };
    };
    return @shuffle(u8, @shuffle(u8, a, b, joined), c, last);
}

/// YCCK's first three to CMY: the complement of their RGB, unclamped
/// before it as libjpeg's is.
pub fn cmy(y: u8, cb: u8, cr: u8) [3]u8 {
    const yy: i32 = y;
    return .{
        clamp(255 - (yy + tables.cr_r[cr])),
        clamp(255 - (yy + ((tables.cb_g[cb] + tables.cr_g[cr]) >> scale_bits))),
        clamp(255 - (yy + tables.cb_b[cb])),
    };
}

test "YCbCr's neutral axis is gray, and its extremes clamp" {
    try std.testing.expectEqual([3]u8{ 128, 128, 128 }, rgb(128, 128, 128));
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rgb(0, 128, 128));
    try std.testing.expectEqual(@as(u8, 255), rgb(255, 128, 255)[0]);
}

test "fancy upsampling keeps a flat row flat and its edges" {
    const in = [_]u8{ 10, 10, 10, 10 };
    var out: [8]u8 = undefined;
    fancyAcross(&in, 4, &out);
    for (out) |s| try std.testing.expectEqual(@as(u8, 10), s);
    const ramp = [_]u8{ 0, 40, 80 };
    var o2: [6]u8 = undefined;
    fancyAcross(&ramp, 3, &o2);
    try std.testing.expectEqualSlices(u8, &.{ 0, 10, 30, 50, 70, 80 }, &o2);
}

test "a row of colour is its pixels', for every pair of chroma samples" {
    // Every Cb by every Cr, 20 pixels a row: one vector and what is left.
    var y: [20]u8 = undefined;
    for (0..256) |cb| for (0..256) |cr| {
        for (&y, 0..) |*v, i| v.* = @truncate(i * 13 + cb + cr);
        var out: [3 * 20]u8 = undefined;
        rgbRow(&y, &@as([20]u8, @splat(@intCast(cb))), &@as([20]u8, @splat(@intCast(cr))), &out);
        for (y, 0..) |v, x| try std.testing.expectEqual(rgb(v, @intCast(cb), @intCast(cr)), out[3 * x ..][0..3].*);
    };
}

test "a row brought to the image's size is each sample's own sum, at every width" {
    var prng: std.Random.DefaultPrng = .init(0x5a3);
    var samples: [2 * 80]u8 = undefined;
    prng.random().bytes(&samples);
    // The brightest too, whose sums are the largest.
    @memset(samples[20..60], 255);
    @memset(samples[100..140], 255);
    for (3..80) |width| for ([_]usize{ 2 * width - 1, 2 * width }) |len| {
        var got: [160]u8 = undefined;
        const near = samples[0..80];
        const far = samples[80..];
        fancyAcross(near, width, got[0..len]);
        for (got[0..len], 0..) |g, i| {
            const c = i / 2;
            const beside = if (i % 2 == 0) c -| 1 else @min(c + 1, width - 1);
            // The edges are kept, which these sums give too.
            const sum = @as(u16, near[c]) * 3 + near[beside];
            try std.testing.expectEqual((sum + 1 + i % 2) >> 2, g);
        }
        fancyBoth(near, far, width, got[0..len]);
        for (got[0..len], 0..) |g, i| {
            const c = i / 2;
            const beside = if (i % 2 == 0) c -| 1 else @min(c + 1, width - 1);
            const sum = (@as(u16, near[c]) * 3 + far[c]) * 3 + @as(u16, near[beside]) * 3 + far[beside];
            try std.testing.expectEqual((sum + 8 - i % 2) >> 4, g);
        }
        for ([_]u16{ 1, 2 }) |bias| {
            fancyDown(near, far, bias, got[0..width]);
            for (got[0..width], near[0..width], far[0..width]) |g, n, f| try std.testing.expectEqual((@as(u16, n) * 3 + f + bias) >> 2, g);
        }
    };
}
