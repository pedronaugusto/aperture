//! The inverse DCT, libjpeg's "islow" (jidctint.c): Loeffler, Ligtenberg
//! and Moschytz's factorization in 13-bit fixed point, columns then rows,
//! each step's integer arithmetic as libjpeg's (an `int` between the
//! passes, a `long` within them), so the samples are libjpeg-turbo's bit
//! for bit. A sample is the result's low 10 bits as a signed value, plus
//! 128, clamped to 0..255: libjpeg's range-limit table, wraparound and all.
//! Of a block's 8 by 8 samples 4 by 4, 2 by 2 or one, for a smaller image, are
//! its reduced transforms' (jidctred.c), in the same arithmetic.

const const_bits = 13;
const pass1_bits = 2;

const fix_0_298631336 = 2446;
const fix_0_390180644 = 3196;
const fix_0_541196100 = 4433;
const fix_0_765366865 = 6270;
const fix_0_899976223 = 7373;
const fix_1_175875602 = 9633;
const fix_1_501321110 = 12299;
const fix_1_847759065 = 15137;
const fix_1_961570560 = 16069;
const fix_2_053119869 = 16819;
const fix_2_562915447 = 20995;
const fix_3_072711026 = 25172;

/// Eight 32-bit lanes: a pass's columns, or its rows, side by side.
const Lanes = @Vector(8, i32);

/// `v` in every lane of a `T`.
inline fn all(comptime T: type, comptime v: comptime_int) T {
    return if (@typeInfo(T) == .vector) @splat(v) else v;
}

/// `x` over 2 to the `n`, halves rounded up.
inline fn descale(x: anytype, comptime n: comptime_int) @TypeOf(x) {
    const T = @TypeOf(x);
    return (x +% all(T, 1 << (n - 1))) >> if (@typeInfo(T) == .vector) @splat(n) else n;
}

/// libjpeg's (int) cast of a long: the low 32 bits.
fn int(x: i64) i32 {
    return @truncate(x);
}

/// The sample for an IDCT output `x` (centred on 0).
fn limit(x: i64) u8 {
    const wrapped: i10 = @truncate(x);
    const v = @as(i32, wrapped) + 128;
    return @intCast(@max(0, @min(255, v)));
}

/// One pass's butterfly over `in[0..8]` (a column's or a row's values, or
/// eight of them in lanes), its eight results before descaling, in output
/// order. The arithmetic wraps: a sum on the way may pass its lane, and the
/// result is right as long as it fits one itself.
inline fn butterfly(comptime T: type, in: [8]T) [8]T {
    const times = struct {
        inline fn of(x: T, comptime c: comptime_int) T {
            return x *% all(T, c);
        }
    }.of;
    var z2 = in[2];
    var z3 = in[6];
    var z1 = times(z2 +% z3, fix_0_541196100);
    var tmp2 = z1 -% times(z3, fix_1_847759065);
    var tmp3 = z1 +% times(z2, fix_0_765366865);
    z2 = in[0];
    z3 = in[4];
    var tmp0 = times(z2 +% z3, 1 << const_bits);
    var tmp1 = times(z2 -% z3, 1 << const_bits);
    const tmp10 = tmp0 +% tmp3;
    const tmp13 = tmp0 -% tmp3;
    const tmp11 = tmp1 +% tmp2;
    const tmp12 = tmp1 -% tmp2;

    tmp0 = in[7];
    tmp1 = in[5];
    tmp2 = in[3];
    tmp3 = in[1];
    z1 = tmp0 +% tmp3;
    z2 = tmp1 +% tmp2;
    z3 = tmp0 +% tmp2;
    var z4 = tmp1 +% tmp3;
    const z5 = times(z3 +% z4, fix_1_175875602);
    tmp0 = times(tmp0, fix_0_298631336);
    tmp1 = times(tmp1, fix_2_053119869);
    tmp2 = times(tmp2, fix_3_072711026);
    tmp3 = times(tmp3, fix_1_501321110);
    z1 = times(z1, -fix_0_899976223);
    z2 = times(z2, -fix_2_562915447);
    z3 = times(z3, -fix_1_961570560) +% z5;
    z4 = times(z4, -fix_0_390180644) +% z5;
    tmp0 +%= z1 +% z3;
    tmp1 +%= z2 +% z4;
    tmp2 +%= z2 +% z3;
    tmp3 +%= z1 +% z4;
    return .{ tmp10 +% tmp3, tmp11 +% tmp2, tmp12 +% tmp1, tmp13 +% tmp0, tmp13 -% tmp0, tmp12 -% tmp1, tmp11 -% tmp2, tmp10 -% tmp3 };
}

/// The 8x8 samples of `coefs` (natural order) dequantized by `quant`,
/// into `out`, rows `stride` apart.
pub fn islow(coefs: *const [64]i16, quant: *const [64]u16, out: []u8, stride: usize) void {
    if (flat(coefs, quant)) |level| {
        for (0..8) |row| out[row * stride ..][0..8].* = @splat(level);
    } else if (!lanes(coefs, quant, out, stride)) exact(coefs, quant, out, stride);
}

/// The samples of `coefs`, `side` by `side` of them: 8, 4, 2 or 1.
pub fn of(side: u4, coefs: *const [64]i16, quant: *const [64]u16, out: []u8, stride: usize) void {
    switch (side) {
        8 => islow(coefs, quant, out, stride),
        4 => reduced(4, coefs, quant, out, stride),
        2 => reduced(2, coefs, quant, out, stride),
        else => out[0] = limit(descale(@as(i64, int(@as(i64, coefs[0]) * quant[0])), 3)),
    }
}

/// `n` by `n` samples. The columns that a pass of `n` results has no weight for
/// are not taken.
fn reduced(comptime n: u4, coefs: *const [64]i16, quant: *const [64]u16, out: []u8, stride: usize) void {
    if (flat(coefs, quant)) |level| {
        for (0..n) |row| @memset(out[row * stride ..][0..n], level);
        return;
    }
    // Left of the point beside `const_bits`, in each pass.
    const more = if (n == 4) 1 else 2;
    var work: [n][8]i64 = undefined;
    for (if (n == 4) [_]usize{ 0, 1, 2, 3, 5, 6, 7 } else [_]usize{ 0, 1, 3, 5, 7 }) |col| {
        var in: [8]i64 = undefined;
        for (0..8) |r| in[r] = int(@as(i64, coefs[r * 8 + col]) * quant[r * 8 + col]);
        for (&work, shrunk(n, in)) |*w, o| w[col] = int(descale(o, const_bits - pass1_bits + more));
    }
    for (&work, 0..) |*w, row| {
        w[if (n == 4) 4 else 2] = 0;
        for (out[row * stride ..][0..n], shrunk(n, w.*)) |*s, o| s.* = limit(descale(o, const_bits + pass1_bits + 3 + more));
    }
}

/// jidctred.c's passes: 4 results of the 8 values but the fifth, or 2 of the
/// first and the odd ones.
inline fn shrunk(comptime n: u4, in: [8]i64) [n]i64 {
    if (n == 2) {
        const even = in[0] << (const_bits + 2);
        const odd = in[7] * -5906 + in[5] * 6967 + in[3] * -10426 + in[1] * 29692;
        return .{ even + odd, even - odd };
    }
    const middle = in[0] << (const_bits + 1);
    const even = in[2] * fix_1_847759065 - in[6] * fix_0_765366865;
    const inner = in[7] * -1730 + in[5] * 11893 + in[3] * -17799 + in[1] * 8697;
    const outer = in[7] * -4176 + in[5] * -4926 + in[3] * fix_0_899976223 + in[1] * fix_2_562915447;
    return .{ middle + even + outer, middle - even + inner, middle - even - inner, middle + even - outer };
}

/// The one sample of a block whose DC alone is not 0, or null for another.
fn flat(coefs: *const [64]i16, quant: *const [64]u16) ?u8 {
    var ac: @Vector(64, i16) = coefs.*;
    ac[0] = 0;
    if (@reduce(.Or, ac) != 0) return null;
    const dc = @as(i32, coefs[0]) * quant[0];
    // Past 16 bits the first pass may not fit an `int`.
    if (@as(i16, @truncate(dc)) != dc) return null;
    return limit(descale(dc, 3));
}

/// Both passes, eight lanes each; false, with nothing written, for a block
/// that 32 bits may not hold: a pass's results are at most 61,212 times its
/// largest input, so inputs of 16 bits are held, and no picture that an
/// encoder wrote has others.
fn lanes(coefs: *const [64]i16, quant: *const [64]u16, out: []u8, stride: usize) bool {
    var in: [8]Lanes = undefined;
    for (&in, 0..) |*v, r| {
        const c: @Vector(8, i16) = coefs[r * 8 ..][0..8].*;
        const q: @Vector(8, u16) = quant[r * 8 ..][0..8].*;
        v.* = @as(Lanes, c) * @as(Lanes, q);
    }
    if (!fits(&in)) return false;
    var mid = butterfly(Lanes, in);
    for (&mid) |*v| v.* = descale(v.*, const_bits - pass1_bits);
    if (!fits(&mid)) return false;
    // Each lane a row of the block from here on.
    for (&in, transposed(narrowed(mid))) |*v, column| v.* = column;
    const done = butterfly(Lanes, in);
    var samples: [8]Lanes = undefined;
    for (&samples, done) |*v, o| {
        // The low 10 bits, signed.
        const low = (descale(o, const_bits + pass1_bits + 3) << @splat(22)) >> @splat(22);
        v.* = @min(@max(low + all(Lanes, 128), all(Lanes, 0)), all(Lanes, 255));
    }
    for (transposed(narrowed(samples)), 0..) |row, y| out[y * stride ..][0..8].* = @as(@Vector(8, u8), @intCast(row));
    return true;
}

/// Whether every lane is a 16-bit integer.
inline fn fits(v: *const [8]Lanes) bool {
    var past: @Vector(8, u32) = @splat(0);
    for (v) |x| past |= @bitCast(x +% all(Lanes, 1 << 15));
    return @reduce(.Or, past) >> 16 == 0;
}

/// Lanes that fit 16 bits, as those.
inline fn narrowed(v: [8]Lanes) [8]@Vector(8, i16) {
    var out: [8]@Vector(8, i16) = undefined;
    for (&out, v) |*o, x| o.* = @truncate(x);
    return out;
}

/// Lane `i` of vector `k` to lane `k` of vector `i`: each vector dealt into
/// the one four after it, three times.
inline fn transposed(m: [8]@Vector(8, i16)) [8]@Vector(8, i16) {
    const low = [8]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1), 2, ~@as(i32, 2), 3, ~@as(i32, 3) };
    const high = [8]i32{ 4, ~@as(i32, 4), 5, ~@as(i32, 5), 6, ~@as(i32, 6), 7, ~@as(i32, 7) };
    var from = m;
    inline for (0..3) |_| {
        var to: [8]@Vector(8, i16) = undefined;
        inline for (0..4) |i| {
            to[2 * i] = @shuffle(i16, from[i], from[i + 4], low);
            to[2 * i + 1] = @shuffle(i16, from[i], from[i + 4], high);
        }
        from = to;
    }
    return from;
}

/// libjpeg's arithmetic as it writes it, for any coefficients at all.
fn exact(coefs: *const [64]i16, quant: *const [64]u16, out: []u8, stride: usize) void {
    var work: [64]i32 = undefined;
    for (0..8) |col| {
        var in: [8]i64 = undefined;
        // libjpeg dequantizes in `int`: a coefficient times its step.
        for (0..8) |r| in[r] = int(@as(i64, coefs[r * 8 + col]) * quant[r * 8 + col]);
        const o = butterfly(i64, in);
        for (0..8) |r| work[r * 8 + col] = int(descale(o[r], const_bits - pass1_bits));
    }
    for (0..8) |row| {
        var in: [8]i64 = undefined;
        for (0..8) |c| in[c] = work[row * 8 + c];
        const o = butterfly(i64, in);
        for (0..8) |c| out[row * stride + c] = limit(descale(o[c], const_bits + pass1_bits + 3));
    }
}

test "every block has the samples of libjpeg's own arithmetic, whichever way it is taken" {
    const std = @import("std");
    var prng: std.Random.DefaultPrng = .init(0x1d7);
    const random = prng.random();
    var by: struct { flat: usize = 0, lanes: usize = 0, exact: usize = 0 } = .{};
    for (0..20_000) |i| {
        var coefs: [64]i16 = @splat(0);
        var quant: [64]u16 = undefined;
        // Steps of 8 bits and of 16, coefficients of few bits and of all.
        const deep = i % 7 == 0;
        for (&quant) |*q| q.* = if (deep) random.int(u16) else random.int(u8);
        const bits = random.intRangeAtMost(u4, 0, 15);
        for (0..random.uintAtMost(usize, 64)) |_| {
            const c = &coefs[if (i % 3 == 0) 0 else random.uintLessThan(usize, 64)];
            c.* = random.int(i16) >> bits;
        }
        // The largest sums of 16-bit inputs, both signs.
        if (i % 11 == 0) {
            quant = @splat(1);
            for (&coefs) |*c| c.* = if (random.boolean()) 32767 else -32768;
        }
        var got: [8 * 9]u8 = @splat(0);
        var want: [8 * 9]u8 = @splat(0);
        exact(&coefs, &quant, &want, 9);
        if (flat(&coefs, &quant) != null) by.flat += 1 else if (lanes(&coefs, &quant, &got, 9)) by.lanes += 1 else by.exact += 1;
        islow(&coefs, &quant, &got, 9);
        try std.testing.expectEqualSlices(u8, &want, &got);
    }
    try std.testing.expect(by.flat > 100 and by.lanes > 1000 and by.exact > 1000);
}

test "a pass of the largest 16-bit inputs fits its lanes" {
    const std = @import("std");
    // Each result's weights, by the pass of a 1 in each input: the most that
    // inputs of 16 bits can add up to, and the rounding after.
    var most: [8]i64 = @splat(0);
    for (0..8) |k| {
        var in: [8]i64 = @splat(0);
        in[k] = 1;
        for (&most, butterfly(i64, in)) |*m, w| m.* += @intCast(@abs(w));
    }
    for (most) |m| try std.testing.expect((m << 15) + (1 << 17) <= std.math.maxInt(i32));
}

test "a block of DC alone is flat at its level; the range wraps as libjpeg's table does" {
    const std = @import("std");
    var coefs: [64]i16 = @splat(0);
    var quant: [64]u16 = @splat(1);
    var out: [64]u8 = undefined;
    coefs[0] = 80; // 80 * 8 / 8 / 8 = 10 above the centre
    islow(&coefs, &quant, &out, 8);
    for (out) |s| try std.testing.expectEqual(@as(u8, 138), s);
    // Far past the range: wrapped to 10 bits before the clamp.
    coefs[0] = 600 * 8;
    quant[0] = 1;
    islow(&coefs, &quant, &out, 8);
    for (out) |s| try std.testing.expectEqual(@as(u8, 0), s);
}
