//! CCITT's facsimile codings as TIFF has them: runs of white and of black by the
//! codes of T.4's tables 2 and 3, a row at a time (compression 2, and 3's
//! one-dimensional rows), or each row by where its colours change beside the
//! row above (T.4's two-dimensional rows, and T.6's, compression 4). A row is
//! written as bits, the first pixel the highest, black 1.

const std = @import("std");

pub const Coding = union(enum) {
    /// Compression 2: runs alone, each row from a byte on.
    rows,
    /// Compression 3: an end-of-line code before each row, and where `mixed` a
    /// bit after it, 0 for a row told by the one above.
    group3: struct { mixed: bool },
    /// Compression 4.
    group4,
};

pub const Error = error{Invalid};

/// `out.len / rows` bytes for each of `rows` rows of `width` pixels, from `in`.
/// Rows of some other length, an unknown code, or an end before the last row is
/// `Invalid`; what follows the last row is not looked at.
pub fn decode(in: []const u8, out: []u8, width: u32, rows: u32, coding: Coding) Error!void {
    var bits: Bits = .{ .in = in };
    const stride = out.len / rows;
    @memset(out, 0);
    // Above the first row there is a white one.
    var above: ?[]const u8 = null;
    for (0..rows) |y| {
        const row: Row = .{ .bits = out[y * stride ..][0..stride], .width = width };
        const told = switch (coding) {
            .rows => blk: {
                bits.at = std.mem.alignForward(usize, bits.at, 8);
                break :blk false;
            },
            .group3 => |g| blk: {
                bits.endOfLine();
                break :blk g.mixed and try bits.take(1) == 0;
            },
            .group4 => true,
        };
        if (told) try beside(&bits, row, above) else try alone(&bits, row);
        above = row.bits;
    }
}

const Row = struct {
    bits: []u8,
    width: u32,

    /// Pixels `from` to `to` black, all white before.
    fn fill(r: Row, from: u32, to: u32) void {
        if (from >= to) return;
        const first = from / 8;
        const last = (to - 1) / 8;
        const head = @as(u8, 0xff) >> @intCast(from % 8);
        const tail = @as(u8, 0xff) << @intCast(7 - ((to - 1) % 8));
        if (first == last) {
            r.bits[first] |= head & tail;
            return;
        }
        r.bits[first] |= head;
        @memset(r.bits[first + 1 .. last], 0xff);
        r.bits[last] |= tail;
    }
};

/// A row as runs of white and of black in turn.
fn alone(bits: *Bits, row: Row) Error!void {
    var at: u32 = 0;
    var black = false;
    while (at < row.width) : (black = !black) {
        const run = try bits.run(black);
        if (run > row.width - at) return error.Invalid;
        if (black) row.fill(at, at + run);
        at += run;
    }
}

/// The first pixel from `from` on that is not of the colour, or `width`.
fn past(above: ?[]const u8, from: u32, width: u32, black: bool) u32 {
    const bits = above orelse return if (black) @min(from, width) else width;
    var at = from;
    while (at < width) {
        const same: u8 = if (black) 0xff else 0;
        const other = (bits[at / 8] ^ same) & (@as(u8, 0xff) >> @intCast(at % 8));
        if (other != 0) return @min((at / 8 * 8) + @clz(other), width);
        at = (at / 8 + 1) * 8;
    }
    return width;
}

/// A row by where it changes beside the one above.
fn beside(bits: *Bits, row: Row, above: ?[]const u8) Error!void {
    const width = row.width;
    var at: u32 = 0;
    var start = true;
    var black = false;
    while (at < width) {
        const mode = try bits.mode();
        switch (mode) {
            .across => {
                for ([_]bool{ black, !black }) |colour| {
                    const run = try bits.run(colour);
                    if (run > width - at) return error.Invalid;
                    if (colour) row.fill(at, at + run);
                    at += run;
                }
            },
            .pass, .beside => {
                // Where the row above goes over to the other colour, after a
                // pixel of this one, right of here.
                const from = if (start) 0 else at + 1;
                const same = if (start) true else past(above, at, width, black) != at;
                const change = past(above, if (same) from else past(above, from, width, !black), width, black);
                const to: i64 = if (mode == .pass) past(above, change, width, !black) else @as(i64, change) + mode.beside;
                if (to < at or to > width) return error.Invalid;
                if (black) row.fill(at, @intCast(to));
                at = @intCast(to);
                if (mode != .pass) black = !black;
            },
        }
        start = false;
    }
}

const Mode = union(enum) {
    /// Past both changes of the row above.
    pass,
    /// Two runs by their codes.
    across,
    /// A change as many pixels right of the one above.
    beside: i8,
};

const Bits = struct {
    in: []const u8,
    /// The next bit.
    at: usize = 0,

    /// The next `n` bits, those past the end zeros; none taken.
    fn peek(b: *const Bits, comptime n: u5) u16 {
        var v: u32 = 0;
        for (0..3) |i| v = (v << 8) | if (b.at / 8 + i < b.in.len) @as(u32, b.in[b.at / 8 + i]) else 0;
        return @intCast((v >> @intCast(24 - n - (b.at % 8))) & ((1 << n) - 1));
    }

    fn skip(b: *Bits, n: usize) Error!void {
        if (n > (b.in.len * 8) -| b.at) return error.Invalid;
        b.at += n;
    }

    fn take(b: *Bits, comptime n: u5) Error!u16 {
        const v = b.peek(n);
        try b.skip(n);
        return v;
    }

    /// Past an end-of-line code, eleven zeros or more and a one, if there is one.
    fn endOfLine(b: *Bits) void {
        if (b.peek(11) != 0) return;
        const end = b.in.len * 8;
        while (b.at < end and b.peek(1) == 0) b.at += 1;
        b.at = @min(b.at + 1, end);
    }

    /// A run's length: whole sixty-fourths of it by codes of their own, then the
    /// rest.
    fn run(b: *Bits, black: bool) Error!u32 {
        var sum: u32 = 0;
        while (true) {
            const code = (if (black) &black_codes else &white_codes)[b.peek(longest)];
            if (code.len == 0) return error.Invalid;
            try b.skip(code.len);
            sum += code.run;
            // The widest row is 2^24 pixels, so a sum past it is refused before
            // it can pass a u32.
            if (sum > 1 << 25) return error.Invalid;
            if (code.run < 64) return sum;
        }
    }

    fn mode(b: *Bits) Error!Mode {
        const v = b.peek(7);
        const found: struct { usize, Mode } = switch (@clz(@as(u7, @intCast(v)))) {
            0 => .{ 1, .{ .beside = 0 } },
            1 => .{ 3, .{ .beside = if (v & 0x10 != 0) 1 else -1 } },
            2 => .{ 3, .across },
            3 => .{ 4, .pass },
            4 => .{ 6, .{ .beside = if (v & 2 != 0) 2 else -2 } },
            5 => .{ 7, .{ .beside = if (v & 1 != 0) 3 else -3 } },
            else => return error.Invalid,
        };
        try b.skip(found[0]);
        return found[1];
    }
};

/// The longest code of a run.
const longest = 13;
/// A code's length, none for bits that begin no code, and the run it is of.
const Code = struct { run: u16 = 0, len: u4 = 0 };
const Codes = [1 << longest]Code;

const white_codes = lookup(&white_ends, &white_tens);
const black_codes = lookup(&black_ends, &black_tens);

fn lookup(comptime ends: []const []const u8, comptime tens: []const []const u8) Codes {
    @setEvalBranchQuota(100_000);
    var out: Codes = @splat(.{});
    for (ends, 0..) |code, i| enter(&out, code, i);
    for (tens, 1..) |code, i| enter(&out, code, 64 * i);
    for (long, 28..) |code, i| enter(&out, code, 64 * i);
    return out;
}

fn enter(out: *Codes, code: []const u8, run: u16) void {
    var v: usize = 0;
    for (code) |c| v = (v * 2) + (c - '0');
    const free = longest - code.len;
    @memset(out[v << free ..][0 .. 1 << free], .{ .run = run, .len = code.len });
}

/// T.4's table 2: runs of 0 to 63.
const white_ends = [64][]const u8{
    "00110101", "000111",   "0111",     "1000",     "1011",     "1100",     "1110",     "1111",
    "10011",    "10100",    "00111",    "01000",    "001000",   "000011",   "110100",   "110101",
    "101010",   "101011",   "0100111",  "0001100",  "0001000",  "0010111",  "0000011",  "0000100",
    "0101000",  "0101011",  "0010011",  "0100100",  "0011000",  "00000010", "00000011", "00011010",
    "00011011", "00010010", "00010011", "00010100", "00010101", "00010110", "00010111", "00101000",
    "00101001", "00101010", "00101011", "00101100", "00101101", "00000100", "00000101", "00001010",
    "00001011", "01010010", "01010011", "01010100", "01010101", "00100100", "00100101", "01011000",
    "01011001", "01011010", "01011011", "01001010", "01001011", "00110010", "00110011", "00110100",
};
const black_ends = [64][]const u8{
    "0000110111",   "010",          "11",           "10",           "011",          "0011",         "0010",         "00011",
    "000101",       "000100",       "0000100",      "0000101",      "0000111",      "00000100",     "00000111",     "000011000",
    "0000010111",   "0000011000",   "0000001000",   "00001100111",  "00001101000",  "00001101100",  "00000110111",  "00000101000",
    "00000010111",  "00000011000",  "000011001010", "000011001011", "000011001100", "000011001101", "000001101000", "000001101001",
    "000001101010", "000001101011", "000011010010", "000011010011", "000011010100", "000011010101", "000011010110", "000011010111",
    "000001101100", "000001101101", "000011011010", "000011011011", "000001010100", "000001010101", "000001010110", "000001010111",
    "000001100100", "000001100101", "000001010010", "000001010011", "000000100100", "000000110111", "000000111000", "000000100111",
    "000000101000", "000001011000", "000001011001", "000000101011", "000000101100", "000001011010", "000001100110", "000001100111",
};
/// Table 3: runs of 64, 128 and on to 1728.
const white_tens = [27][]const u8{
    "11011",     "10010",     "010111",    "0110111",   "00110110",  "00110111",  "01100100",  "01100101",  "01101000",
    "01100111",  "011001100", "011001101", "011010010", "011010011", "011010100", "011010101", "011010110", "011010111",
    "011011000", "011011001", "011011010", "011011011", "010011000", "010011001", "010011010", "011000",    "010011011",
};
const black_tens = [27][]const u8{
    "0000001111",    "000011001000",  "000011001001",  "000001011011",  "000000110011",  "000000110100",  "000000110101",  "0000001101100", "0000001101101",
    "0000001001010", "0000001001011", "0000001001100", "0000001001101", "0000001110010", "0000001110011", "0000001110100", "0000001110101", "0000001110110",
    "0000001110111", "0000001010010", "0000001010011", "0000001010100", "0000001010101", "0000001011010", "0000001011011", "0000001100100", "0000001100101",
};
/// Of either colour: 1792 to 2560.
const long = [13][]const u8{
    "00000001000",  "00000001100",  "00000001101",  "000000010010", "000000010011", "000000010100", "000000010101",
    "000000010110", "000000010111", "000000011100", "000000011101", "000000011110", "000000011111",
};

test "no code of a run begins another" {
    for ([_][2][]const []const u8{ .{ &white_ends, &white_tens }, .{ &black_ends, &black_tens } }, [_]*const Codes{ &white_codes, &black_codes }) |lists, codes| {
        // Each code's share of the table is its own.
        var share: usize = 0;
        for (lists ++ [1][]const []const u8{&long}) |list| for (list) |code| {
            share += @as(usize, 1) << @intCast(longest - code.len);
        };
        var taken: usize = 0;
        for (codes) |c| taken += @intFromBool(c.len > 0);
        try std.testing.expectEqual(share, taken);
    }
}

test "rows by their runs, and by the row above" {
    const testing = std.testing;
    // 8 pixels: 3 white, 2 black, 3 white; then the same moved one right by its
    // changes; then all white, past both.
    var out: [3]u8 = undefined;
    // 1000 11 1000; then 011 011 1; then 0001 1.
    try decode(&.{ 0b1000_1110, 0b0000_0000 }, out[0..1], 8, 1, .rows);
    try testing.expectEqual(@as(u8, 0b00011000), out[0]);
    // Across (001) with the first row's two runs, and level with the end.
    try decode(&.{ 0b0011_0001, 0b1_1_011_011, 0b1_0001_1_00 }, &out, 8, 3, .group4);
    try testing.expectEqualSlices(u8, &.{ 0b00011000, 0b00001100, 0 }, &out);
    // The input ends, a run is too long, no code.
    try testing.expectError(error.Invalid, decode(&.{0b0011_0001}, &out, 8, 3, .group4));
    try testing.expectError(error.Invalid, decode(&.{ 0b10011_000, 0 }, out[0..1], 7, 1, .rows));
    try testing.expectError(error.Invalid, decode(&.{ 0, 0, 0 }, out[0..1], 7, 1, .group4));
}
