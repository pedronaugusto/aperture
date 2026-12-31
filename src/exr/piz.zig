//! OpenEXR's PIZ: the values that occur numbered from 0, each channel as a
//! wavelet (Haar's, whole numbers), and all of it by Huffman codes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const header = @import("header.zig");
const blocks = @import("blocks.zig");

pub const Error = blocks.Error || Allocator.Error;

/// A bit for each value of 16 bits.
const Bitmap = [8192]u8;

/// What a block is unpacked through beside its own size.
pub const working = @sizeOf(Working);

const Working = struct {
    bitmap: Bitmap,
    values: [1 << 16]u16,
    codes: Codes,
};

/// Unpacks `in` into `out`, by way of `scratch`, both the size of the block.
pub fn unpack(gpa: Allocator, in: []const u8, scratch: []align(2) u8, out: []u8, block: *const blocks.Block) Error!void {
    if (in.len < 4) return error.Invalid;
    const w = try gpa.create(Working);
    defer gpa.destroy(w);
    const least = std.mem.readInt(u16, in[0..2], .little);
    const last = std.mem.readInt(u16, in[2..4], .little);
    var at: usize = 4;
    @memset(&w.bitmap, 0);
    if (last >= w.bitmap.len) return error.Invalid;
    if (least <= last) {
        const n = @as(usize, last) - least + 1;
        if (n > in.len - at) return error.Invalid;
        @memcpy(w.bitmap[least..][0..n], in[at..][0..n]);
        at += n;
    }
    const top = numbered(&w.bitmap, &w.values);

    if (in.len - at < 4) return error.Invalid;
    const packed_len = std.mem.readInt(u32, in[at..][0..4], .little);
    at += 4;
    if (packed_len > in.len - at) return error.Invalid;
    const samples: []u16 = @ptrCast(scratch);
    try w.codes.unpack(in[at..][0..packed_len], samples);

    var start: usize = 0;
    for (block.part.channels) |c| {
        const across: usize = @intCast(header.samplesIn(block.x, block.size[0], c.across));
        const down: usize = @intCast(header.samplesIn(block.y, block.size[1], c.down));
        // A sample of 32 bits is two values side by side, each a wavelet.
        const each = c.sample.bytes() / 2;
        for (0..each) |j| wavelet(.{ .values = samples[start..][0 .. across * down * each], .at = j, .step = each, .row = across * each, .size = .{ across, down } }, top);
        start += across * down * each;
    }
    for (samples) |*s| s.* = std.mem.nativeToLittle(u16, w.values[s.*]);
    blocks.byRows(scratch, out, block);
}

/// The values `bitmap` has, in order, 0 always the first; the last one's number.
fn numbered(bitmap: *const Bitmap, values: *[1 << 16]u16) u16 {
    var n: usize = 0;
    for (0..1 << 16) |v| {
        if (v != 0 and bitmap[v >> 3] & @as(u8, 1) << @intCast(v & 7) == 0) continue;
        values[n] = @intCast(v);
        n += 1;
    }
    @memset(values[n..], 0);
    return @intCast(n - 1);
}

/// A channel's values among a block's.
const Plane = struct {
    values: []u16,
    /// Its first value, the way to the next in a row, and to the next row.
    at: usize,
    step: usize,
    row: usize,
    size: [2]usize,

    fn place(p: Plane, x: usize, y: usize) usize {
        return p.at + y * p.row + x * p.step;
    }
};

/// The wavelet undone, from the widest steps to the single ones; of values up to
/// `top`.
fn wavelet(p: Plane, top: u16) void {
    // Where every sum of two fits 16 bits, they are kept with their sign.
    if (top < 1 << 14) undo(p, small) else undo(p, large);
}

fn undo(p: Plane, comptime pair: fn (u16, u16) [2]u16) void {
    const nx, const ny = p.size;
    const least = @min(nx, ny);
    if (least < 2) return;
    var wide = std.math.floorPowerOfTwo(usize, least);
    const v = p.values;
    while (wide > 1) : (wide /= 2) {
        const half = wide / 2;
        var y: usize = 0;
        while (y + wide <= ny) : (y += wide) {
            var x: usize = 0;
            while (x + wide <= nx) : (x += wide) {
                const a = p.place(x, y);
                const b = p.place(x + half, y);
                const c = p.place(x, y + half);
                const d = p.place(x + half, y + half);
                const left = pair(v[a], v[c]);
                const right = pair(v[b], v[d]);
                v[a], v[b] = pair(left[0], right[0]);
                v[c], v[d] = pair(left[1], right[1]);
            }
            // A column left over, and below a row, pair one way alone.
            if (nx & half != 0) {
                const a = p.place(x, y);
                const c = p.place(x, y + half);
                v[a], v[c] = pair(v[a], v[c]);
            }
        }
        if (ny & half != 0) {
            var x: usize = 0;
            while (x + wide <= nx) : (x += wide) {
                const a = p.place(x, y);
                const b = p.place(x + half, y);
                v[a], v[b] = pair(v[a], v[b]);
            }
        }
    }
}

/// Two values from their mean and their difference.
fn small(mean: u16, difference: u16) [2]u16 {
    const m: i32 = @as(i16, @bitCast(mean));
    const d: i32 = @as(i16, @bitCast(difference));
    const a = m + (d & 1) + (d >> 1);
    return .{ @truncate(@as(u32, @bitCast(a))), @truncate(@as(u32, @bitCast(a - d))) };
}

/// The same where the values take all 16 bits, by modulo.
fn large(mean: u16, difference: u16) [2]u16 {
    const b = mean -% (difference >> 1);
    return .{ difference +% b -% 0x8000, b };
}

/// PIZ's Huffman codes: of up to 58 bits, for the values and, last, for a run of
/// the one before.
const Codes = struct {
    /// Each symbol's length, 0 for one without a code.
    lengths: [symbols]u8,
    /// Symbols by length, and in each length by number.
    sorted: [symbols]u32,
    /// Of each length: its first code, how many, and where in `sorted`.
    first: [max_len + 1]u64,
    count: [max_len + 1]u32,
    start: [max_len + 1]u32,
    /// The code that the next bits begin with, where it is of no more than so
    /// many: its symbol and its length, else 0.
    quick: [1 << quick_bits]u32,

    const symbols = (1 << 16) + 1;
    const max_len = 58;
    const quick_bits = 12;

    /// Of a length's six bits: past 58, a run of symbols without a code.
    const short_run = 59;
    const long_run = 63;

    fn unpack(c: *Codes, in: []const u8, out: []u16) blocks.Error!void {
        if (in.len < 20) return if (in.len == 0 and out.len == 0) {} else error.Invalid;
        const low = std.mem.readInt(u32, in[0..4], .little);
        const high = std.mem.readInt(u32, in[4..8], .little);
        const bits = std.mem.readInt(u32, in[12..16], .little);
        if (low >= symbols or high >= symbols or low > high) return error.Invalid;
        var table: Bits = .{ .bytes = in[20..], .left = (in.len - 20) * 8 };
        try c.readLengths(&table, low, high);
        try c.assign();
        const data = table.rest();
        if (bits > data.len * 8) return error.Invalid;
        var stream: Bits = .{ .bytes = data, .left = bits };
        try c.symbolsInto(&stream, high, out);
    }

    fn readLengths(c: *Codes, in: *Bits, low: u32, high: u32) blocks.Error!void {
        @memset(&c.lengths, 0);
        var i = low;
        while (i <= high) {
            const l = try in.take(6);
            if (l < short_run) {
                c.lengths[i] = @intCast(l);
                i += 1;
                continue;
            }
            const run: u32 = if (l == long_run) @as(u32, @intCast(try in.take(8))) + long_run - short_run + 2 else @intCast(l - short_run + 2);
            if (run > high + 1 - i) return error.Invalid;
            i += run;
        }
    }

    /// The codes from the lengths: the longest are the lowest, and those of one
    /// length in their symbols' order.
    fn assign(c: *Codes) blocks.Error!void {
        @memset(&c.count, 0);
        for (c.lengths) |l| c.count[l] += 1;
        c.count[0] = 0;
        var code: u64 = 0;
        var len: usize = max_len;
        while (len > 0) : (len -= 1) {
            c.first[len] = code;
            // More codes than the length has room for.
            if (code + c.count[len] > @as(u64, 1) << @intCast(len)) return error.Invalid;
            code = (code + c.count[len]) >> 1;
        }
        var at: u32 = 0;
        for (1..max_len + 1) |l| {
            c.start[l] = at;
            at += c.count[l];
        }
        var next = c.start;
        for (c.lengths, 0..) |l, s| {
            if (l == 0) continue;
            c.sorted[next[l]] = @intCast(s);
            next[l] += 1;
        }
        @memset(&c.quick, 0);
        for (1..quick_bits + 1) |l| for (0..c.count[l]) |i| {
            const shift: u4 = @intCast(quick_bits - l);
            const from = @as(usize, @intCast(c.first[l] + i)) << shift;
            @memset(c.quick[from..][0 .. @as(usize, 1) << shift], c.sorted[c.start[l] + i] << 8 | @as(u32, @intCast(l)));
        };
    }

    fn symbolsInto(c: *const Codes, in: *Bits, run_symbol: u32, out: []u16) blocks.Error!void {
        var at: usize = 0;
        while (at < out.len) {
            const ahead = in.peek();
            const s, const len = found: {
                const q = c.quick[@intCast(ahead >> (64 - quick_bits))];
                if (q != 0) break :found .{ q >> 8, @as(u6, @intCast(q & 0xff)) };
                for (quick_bits + 1..max_len + 1) |l| {
                    const code = ahead >> @intCast(64 - l);
                    if (code < c.first[l] or code - c.first[l] >= c.count[l]) continue;
                    break :found .{ c.sorted[c.start[l] + @as(usize, @intCast(code - c.first[l]))], @as(u6, @intCast(l)) };
                }
                return error.Invalid;
            };
            try in.drop(len);
            if (s != run_symbol) {
                out[at] = @intCast(s);
                at += 1;
                continue;
            }
            const n: usize = @intCast(try in.take(8));
            if (at == 0 or n > out.len - at) return error.Invalid;
            @memset(out[at..][0..n], out[at - 1]);
            at += n;
        }
    }
};

/// Bits from the highest of each byte down.
const Bits = struct {
    bytes: []const u8,
    /// Bits that may still be taken, and those already.
    left: usize,
    at: usize = 0,

    /// The next 64 bits, at least 57 of them the stream's, and none past its end
    /// but zeros.
    fn peek(b: *const Bits) u64 {
        const from = b.at / 8;
        const skip: u6 = @intCast(b.at % 8);
        if (from + 9 <= b.bytes.len) {
            const eight = std.mem.readInt(u64, b.bytes[from..][0..8], .big);
            return (eight << skip) | (@as(u64, b.bytes[from + 8]) << skip >> 8);
        }
        var near: [9]u8 = @splat(0);
        const some = b.bytes[@min(from, b.bytes.len)..];
        @memcpy(near[0..some.len], some);
        const all = std.mem.readInt(u72, &near, .big);
        return @truncate(all << skip >> 8);
    }

    fn drop(b: *Bits, n: u6) blocks.Error!void {
        if (n > b.left) return error.Invalid;
        b.at += n;
        b.left -= n;
    }

    fn take(b: *Bits, n: u6) blocks.Error!u64 {
        const v = b.peek() >> @intCast(64 - @as(u7, n));
        try b.drop(n);
        return v;
    }

    /// The bytes after the last one begun.
    fn rest(b: *const Bits) []const u8 {
        return b.bytes[(b.at + 7) / 8 ..];
    }
};

test "bits are taken across bytes, and none past the end" {
    const testing = std.testing;
    var bytes: [23]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i *% 73 +% 5);
    const all = std.mem.readInt(u184, &bytes, .big);
    for ([_]u6{ 1, 3, 7, 8, 13, 57 }) |n| {
        var b: Bits = .{ .bytes = &bytes, .left = 184 };
        var at: usize = 0;
        while (at + n <= 184) : (at += n) {
            const want: u64 = @truncate(all >> @intCast(184 - at - n));
            try testing.expectEqual(want & (@as(u64, 1) << n) - 1, try b.take(n));
        }
        if (at < 184) try testing.expectError(error.Invalid, b.take(n));
    }
}

test "a pair comes back from its mean and difference, either way" {
    const testing = std.testing;
    for ([_][2]u16{ .{ 0, 0 }, .{ 5, 2 }, .{ 2, 5 }, .{ 16383, 0 }, .{ 0, 16383 } }) |v| {
        // As the encoder has them: (a + b) >> 1 and a - b.
        const a: i32 = v[0];
        const b: i32 = v[1];
        try testing.expectEqual(v, small(@truncate(@as(u32, @bitCast((a + b) >> 1))), @truncate(@as(u32, @bitCast(a - b)))));
    }
    for ([_][2]u16{ .{ 0, 65535 }, .{ 65535, 0 }, .{ 40000, 40001 }, .{ 0, 0 } }) |v| {
        const offset = v[0] +% 0x8000;
        var mean = (@as(u32, offset) + v[1]) >> 1;
        const d = @as(i32, offset) - v[1];
        if (d < 0) mean = (mean + 0x8000) & 0xffff;
        try testing.expectEqual(v, large(@intCast(mean), @truncate(@as(u32, @bitCast(d)))));
    }
}

test "codes over their room are refused, and a symbol without one" {
    const testing = std.testing;
    const c = try testing.allocator.create(Codes);
    defer testing.allocator.destroy(c);
    @memset(&c.lengths, 0);
    @memset(c.lengths[0..3], 1);
    try testing.expectError(error.Invalid, c.assign());
    // One code of 14 bits alone: every other bit pattern is none.
    @memset(&c.lengths, 0);
    c.lengths[9] = 14;
    try c.assign();
    var out: [2]u16 = undefined;
    var zeros: Bits = .{ .bytes = &.{ 0, 0, 0, 0 }, .left = 28 };
    try c.symbolsInto(&zeros, 65536, &out);
    try testing.expectEqual([2]u16{ 9, 9 }, out);
    var ones: Bits = .{ .bytes = &.{ 0xff, 0xff }, .left = 16 };
    try testing.expectError(error.Invalid, c.symbolsInto(&ones, 65536, &out));
    var short: Bits = .{ .bytes = &.{ 0, 0 }, .left = 16 };
    try testing.expectError(error.Invalid, c.symbolsInto(&short, 65536, &out));
}
