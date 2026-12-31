//! OpenEXR's blocks unpacked, all but PIZ's (piz.zig) and DWAA's (dwa.zig): what a block holds are
//! its rows, in each its channels in the order of their names, a channel's
//! samples side by side, little-endian.

const std = @import("std");
const aegis = @import("aegis");
const warp = @import("warp");
const header = @import("header.zig");

pub const Error = error{
    /// The bytes do not unpack to the block's.
    Invalid,
};

/// A part of the picture as a block holds it.
pub const Block = struct {
    part: *const header.Part,
    /// Its first pixel, and its sides.
    x: i64,
    y: i64,
    size: [2]u32,
    /// A number for each channel, for whoever unpacks the block.
    next: []usize,

    /// A channel's samples across and down.
    pub fn sidesOf(b: *const Block, c: header.Channel) [2]usize {
        return .{ @intCast(header.samplesIn(b.x, b.size[0], c.across)), @intCast(header.samplesIn(b.y, b.size[1], c.down)) };
    }

    /// Each channel's samples in each of the rows, in the order they lie.
    pub const Runs = struct {
        of: *const Block,
        row: u32 = 0,
        channel: usize = 0,
        at: usize = 0,

        pub const Run = struct { row: u32, channel: usize, at: usize, samples: usize };

        pub fn next(r: *Runs) ?Run {
            const channels = r.of.part.channels;
            while (r.row < r.of.size[1]) {
                if (r.channel == channels.len) {
                    r.channel = 0;
                    r.row += 1;
                    continue;
                }
                const i = r.channel;
                const c = channels[i];
                r.channel += 1;
                if (@mod(r.of.y + r.row, c.down) != 0) continue;
                const n: usize = @intCast(header.samplesIn(r.of.x, r.of.size[0], c.across));
                defer r.at += n * c.sample.bytes();
                return .{ .row = r.row, .channel = i, .at = r.at, .samples = n };
            }
            return null;
        }
    };

    pub fn runs(b: *const Block) Runs {
        return .{ .of = b };
    }
};

/// As `unrun`, then as `unfiltered`.
pub fn rle(in: []const u8, scratch: []u8, out: []u8) Error!void {
    try unrun(in, scratch);
    unfiltered(scratch, out);
}

/// Bytes in runs: a count below zero and that many bytes, or one of zero or more
/// and the byte that one more than it have; into the whole of `out`.
pub fn unrun(in: []const u8, out: []u8) Error!void {
    var at: usize = 0;
    var i: usize = 0;
    while (i < in.len) {
        const count: i8 = @bitCast(in[i]);
        i += 1;
        const n: usize = if (count < 0) @abs(count) else @as(usize, @intCast(count)) + 1;
        if (n > out.len - at or (if (count < 0) n else 1) > in.len - i) return error.Invalid;
        if (count < 0) {
            @memcpy(out[at..][0..n], in[i..][0..n]);
            i += n;
        } else {
            @memset(out[at..][0..n], in[i]);
            i += 1;
        }
        at += n;
    }
    if (at != out.len) return error.Invalid;
}

/// One zlib stream, then as `unfiltered`.
pub fn zip(in: []const u8, scratch: []u8, out: []u8) Error!void {
    try inflated(in, scratch);
    unfiltered(scratch, out);
}

/// `in`, one zlib stream, into the whole of `out`.
pub fn inflated(in: []const u8, out: []u8) Error!void {
    var stream = warp.Inflate.Contiguous.init(out, .{ .accept = .zlib }) catch aegis.assert.never("zlib with the default window, valid options");
    var at: usize = 0;
    while (true) {
        const step = stream.decode(in[at..], out.len +| 1) catch return error.Invalid;
        at += step.in_len;
        switch (step.status) {
            .done => return if (stream.written().len == out.len) {} else error.Invalid,
            .need_input => return error.Invalid,
            .output_full => if (stream.written().len == out.len) return error.Invalid,
            .block_end, .member_end => {},
        }
    }
}

/// Differences summed, each kept 128 higher than it is, and the two halves of
/// the bytes dealt out in turn.
fn unfiltered(bytes: []u8, out: []u8) void {
    var sum: u8 = 0;
    for (bytes, 0..) |*b, i| {
        sum = if (i == 0) b.* else sum +% b.* -% 128;
        b.* = sum;
    }
    const half = (bytes.len + 1) / 2;
    const even = bytes[0..half];
    const odd = bytes[half..];
    for (odd, even[0..odd.len], 0..) |o, e, i| out[2 * i ..][0..2].* = .{ e, o };
    if (even.len > odd.len) out[out.len - 1] = even[half - 1];
}

/// `bytes` as `unfiltered` takes them, into `out`.
pub fn filtered(bytes: []const u8, out: []u8) void {
    const half = (bytes.len + 1) / 2;
    for (bytes, 0..) |b, i| out[if (i % 2 == 0) i / 2 else half + i / 2] = b;
    var before: u8 = 128;
    for (out[0..bytes.len]) |*b| {
        const own = b.*;
        b.* = own -% before +% 128;
        before = own;
    }
}

/// The bytes PXR24 keeps of a sample: a 32-bit float loses its lowest.
fn pxrBytes(s: header.Sample) usize {
    return switch (s) {
        .uint => 4,
        .half => 2,
        .float => 3,
    };
}

/// Pixar's coding: each run's samples as differences, their bytes from the
/// highest down, each in a plane, all as one zlib stream.
pub fn pxr24(in: []const u8, scratch: []u8, out: []u8, block: *const Block) Error!void {
    var size: usize = 0;
    var count = block.runs();
    while (count.next()) |run| size += run.samples * pxrBytes(block.part.channels[run.channel].sample);
    const planes = scratch[0..size];
    try inflated(in, planes);
    var at: usize = 0;
    var runs = block.runs();
    while (runs.next()) |run| {
        const sample = block.part.channels[run.channel].sample;
        const kept = pxrBytes(sample);
        const n = run.samples;
        const from = planes[at..][0 .. kept * n];
        at += kept * n;
        var sum: u32 = 0;
        for (0..n) |i| {
            var step: u32 = 0;
            for (0..kept) |plane| step = (step << 8) | from[plane * n + i];
            if (sample == .float) step <<= 8;
            sum +%= step;
            if (sample == .half) std.mem.writeInt(u16, out[run.at + 2 * i ..][0..2], @truncate(sum), .little) else std.mem.writeInt(u32, out[run.at + 4 * i ..][0..4], sum, .little);
        }
    }
}

/// Four by four halves in 14 bytes, or in 3 where all are one (B44A), channel by
/// channel; samples of 32 bits as they are.
pub fn b44(in: []const u8, scratch: []u8, out: []u8, block: *const Block) Error!void {
    // Each channel's rows one after another, then dealt out.
    var from: usize = 0;
    var at: usize = 0;
    for (block.part.channels) |c| {
        const across, const down = block.sidesOf(c);
        const plane = scratch[at..][0 .. across * down * c.sample.bytes()];
        at += plane.len;
        if (c.sample != .half) {
            if (plane.len > in.len - from) return error.Invalid;
            @memcpy(plane, in[from..][0..plane.len]);
            from += plane.len;
            continue;
        }
        var y: usize = 0;
        while (y < down) : (y += 4) {
            var x: usize = 0;
            while (x < across) : (x += 4) {
                if (in.len - from < 3) return error.Invalid;
                var s: [16]u16 = undefined;
                if (in[from + 2] >= 13 << 2) {
                    s = @splat(signed(std.mem.readInt(u16, in[from..][0..2], .big)));
                    from += 3;
                } else {
                    if (in.len - from < 14) return error.Invalid;
                    s = unpacked14(in[from..][0..14]);
                    from += 14;
                }
                if (c.linear) for (&s) |*v| {
                    v.* = logarithm(v.*);
                };
                for (0..@min(4, down - y)) |dy| for (0..@min(4, across - x)) |dx| {
                    std.mem.writeInt(u16, plane[((y + dy) * across + x + dx) * 2 ..][0..2], s[4 * dy + dx], .little);
                };
            }
        }
    }
    byRows(scratch[0..at], out, block);
}

/// The planes of a block's channels, one after another, as its rows.
pub fn byRows(planes: []const u8, out: []u8, block: *const Block) void {
    const next = block.next;
    var at: usize = 0;
    for (block.part.channels, next) |c, *from| {
        const across, const down = block.sidesOf(c);
        from.* = at;
        at += across * down * c.sample.bytes();
    }
    var runs = block.runs();
    while (runs.next()) |run| {
        const n = run.samples * block.part.channels[run.channel].sample.bytes();
        @memcpy(out[run.at..][0..n], planes[next[run.channel]..][0..n]);
        next[run.channel] += n;
    }
}

/// A half from the order in which B44 counts them, the least first.
fn signed(v: u16) u16 {
    return if (v & 0x8000 != 0) v & 0x7fff else ~v;
}

/// The first value whole, and for each of the others 6 bits: how far it is from
/// the one above it or, in the top row, left of it, in steps of a power of 2 and
/// 32 of them more than it is.
fn unpacked14(b: *const [14]u8) [16]u16 {
    const shift: u4 = @intCast(b[2] >> 2);
    const bias = @as(u16, 0x20) << shift;
    // The 15 differences, one after another from bit 22 on.
    const bits = std.mem.readInt(u112, b, .big);
    var s: [16]u16 = undefined;
    s[0] = std.mem.readInt(u16, b[0..2], .big);
    // Down the first column, then across from column to column.
    const places = [15][2]u4{ .{ 4, 0 }, .{ 8, 4 }, .{ 12, 8 }, .{ 1, 0 }, .{ 5, 4 }, .{ 9, 8 }, .{ 13, 12 }, .{ 2, 1 }, .{ 6, 5 }, .{ 10, 9 }, .{ 14, 13 }, .{ 3, 2 }, .{ 7, 6 }, .{ 11, 10 }, .{ 15, 14 } };
    for (places, 0..) |p, i| {
        const step: u16 = @as(u6, @truncate(bits >> @intCast(84 - 6 * i)));
        s[p[0]] = s[p[1]] +% (step << shift) -% bias;
    }
    for (&s) |*v| v.* = signed(v.*);
    return s;
}

/// Of a channel kept as it looks, B44 packs the exponential of an eighth: 8
/// times the logarithm brings it back.
fn logarithm(bits: u16) u16 {
    const h: f16 = @bitCast(bits);
    if (!std.math.isFinite(h) or h < 0) return 0;
    return @bitCast(@as(f16, @floatCast(8 * @log(@as(f64, h)))));
}

test "runs of bytes, and bytes as they are, by halves and by differences" {
    const testing = std.testing;
    var scratch: [6]u8 = undefined;
    var out: [6]u8 = undefined;
    // 10, then differences of 1, 1, 0, 0, 0 (kept as 129 and 128).
    try rle(&.{ 0xfd, 10, 129, 129, 2, 128 }, &scratch, &out);
    // 10 11 12 | 12 12 12, dealt out.
    try testing.expectEqualSlices(u8, &.{ 10, 12, 11, 12, 12, 12 }, &out);
    for ([_][]const u8{ &.{}, &.{5}, &.{ 6, 1 }, &.{ 4, 1 }, &.{ 0xfa, 1, 2, 3, 4, 5 }, &.{ 0x80, 1 } }) |bad| try testing.expectError(error.Invalid, rle(bad, &scratch, &out));
    var odd: [5]u8 = .{ 1, 128, 128, 129, 128 };
    unfiltered(&odd, out[0..5]);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 1, 2, 1 }, out[0..5]);
    var again: [5]u8 = undefined;
    filtered(&.{ 1, 2, 1, 2, 1 }, &again);
    try testing.expectEqualSlices(u8, &.{ 1, 128, 128, 129, 128 }, &again);
}

test "B44's four by four values from their 14 bytes" {
    const testing = std.testing;
    // 0x8000 + 1.0 (0x3c00), steps of 1, and each difference 33 less 32.
    var b: [14]u8 = undefined;
    var bits: u112 = @as(u112, 0xbc00) << 96;
    for (0..15) |i| bits |= @as(u112, 33) << @intCast(84 - 6 * i);
    std.mem.writeInt(u112, &b, bits, .big);
    try testing.expectEqual([16]u16{ 0x3c00, 0x3c01, 0x3c02, 0x3c03, 0x3c01, 0x3c02, 0x3c03, 0x3c04, 0x3c02, 0x3c03, 0x3c04, 0x3c05, 0x3c03, 0x3c04, 0x3c05, 0x3c06 }, unpacked14(&b));
    try testing.expectEqual(@as(u16, 0xbc00), signed(0x43ff));
}
