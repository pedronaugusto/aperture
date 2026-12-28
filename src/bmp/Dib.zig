//! A device-independent bitmap, as Windows documents it (BITMAPFILEHEADER,
//! BITMAPCOREHEADER, BITMAPINFOHEADER, BITMAPV4HEADER, BITMAPV5HEADER, "Bitmap
//! Compression") and as OS/2 has its longer header: what a BMP holds after its
//! file header, and an icon's picture without one. Its headers, bit masks,
//! colours and rows, stored as they are or run-length coded.

const std = @import("std");
const pixel = @import("../pixel.zig");
const Image = @import("../Image.zig");
const Info = @import("../Info.zig");
const Source = @import("../Source.zig");
const plain = @import("../plain.zig");

const Dib = @This();

/// The file header's length: "BM", the file's length, four bytes of zero, and
/// where the pixels start.
const file_header_len = 14;
/// The headers' lengths, which tell them apart.
const core_len = 12;
const info_len = 40;
/// BITMAPINFOHEADER with its masks inside, without alpha's and with it.
const masked_len = 52;
const alpha_masked_len = 56;
const os2_len = 64;
const v4_len = 108;
const v5_len = 124;

width: Image.Dimension,
height: Image.Dimension,
/// Where the file has its size.
at: u64,
bottom_up: bool,
/// A picture of an icon, whose mask stands in for alpha that is zero
/// everywhere.
is_icon: bool,
/// 1, 2, 4, 8, 16, 24 or 32.
bits: u8,
coding: Coding = .plain,
/// Red, green, blue and alpha, in a pixel of 16, 24 or 32 bits.
masks: [4]Mask = @splat(.{}),
colours: [256][4]u8 = @splat(.{ 0, 0, 0, 255 }),
count: usize = 0,
colour: Info.Colour = .{},
density: ?Info.Density = null,
/// Run-length coding: the rows given, rows still to leave as they are, where the next one
/// read starts, and whether the image's end was read.
given: usize = 0,
leave: usize = 0,
start: usize = 0,
ended: bool = false,

const Coding = enum { plain, rle8, rle4 };

/// The bits of a pixel that hold one sample; none where it has no such one.
const Mask = struct {
    shift: u5 = 0,
    /// The most the sample holds: every one of its bits.
    max: u32 = 0,

    /// The bits of `m`, which are to be side by side.
    fn of(m: u32) ?Mask {
        if (m == 0) return .{};
        const shift: u5 = @intCast(@ctz(m));
        const max = m >> shift;
        return if (max & (max +% 1) != 0) null else .{ .shift = shift, .max = max };
    }

    /// The sample as so much of `full`; `without` where there is none.
    fn sample(m: Mask, p: u32, comptime T: type, without: T) T {
        if (m.max == 0) return without;
        const full: u64 = std.math.maxInt(T);
        // As most masks are, and with no division.
        if (m.max == full) return @intCast(p >> m.shift & m.max);
        return @intCast(((p >> m.shift & m.max) * full + m.max / 2) / m.max);
    }
};

pub const format: Info.Format = .bmp;

/// Read a BMP's two headers, its masks and its colours, up to its pixels.
pub fn init(src: *Source) plain.CodecError!Dib {
    var h: [file_header_len]u8 = undefined;
    try src.take(&h);
    if (!std.mem.eql(u8, h[0..2], "BM")) return src.fail(error.Invalid, .signature, 0);
    return bitmap(src, std.mem.readInt(u32, h[10..14], .little));
}

/// Read an icon's picture up to its pixels: the bitmap, its height that of the
/// colours and of the mask after them together, and the fourth byte of a pixel
/// of 32 bits its alpha.
pub fn icon(src: *Source) plain.CodecError!Dib {
    return bitmap(src, null);
}

/// The bitmap from its header on, a file's pixels at byte `pixels` of it.
fn bitmap(src: *Source, pixels: ?u64) plain.CodecError!Dib {
    const base = src.offset;
    var h: [v5_len]u8 = @splat(0);
    try src.take(h[0..4]);
    const len = std.mem.readInt(u32, h[0..4], .little);
    switch (len) {
        core_len, info_len, masked_len, alpha_masked_len, os2_len, v4_len, v5_len => {},
        else => return src.fail(error.Unsupported, .bmp_header, base),
    }
    try src.take(h[4..len]);
    const core = len == core_len;
    const width: i64 = if (core) std.mem.readInt(u16, h[4..6], .little) else std.mem.readInt(i32, h[4..8], .little);
    const height: i64 = if (core) std.mem.readInt(u16, h[6..8], .little) else std.mem.readInt(i32, h[8..12], .little);
    const bits = std.mem.readInt(u16, if (core) h[10..12] else h[14..16], .little);
    // A height below zero is one stored from the top.
    const rows = if (pixels == null) @divTrunc(height, 2) else height;
    var d: Dib = .{
        .width = try plain.side(src, std.math.cast(u64, width) orelse 0, base + 4),
        .height = try plain.side(src, @abs(rows), base + 4),
        .at = base + 4,
        .bottom_up = height > 0,
        .is_icon = pixels == null,
        .bits = switch (bits) {
            1, 2, 4, 8, 16, 24, 32 => @intCast(bits),
            // JPEG's and PNG's own, which `read` names; and 64, of GDI+.
            0, 64 => 0,
            else => return src.fail(error.Invalid, .bmp_depth, base),
        },
    };
    const compression = if (core) 0 else std.mem.readInt(u32, h[16..20], .little);
    try d.compressed(src, compression, len, pixels == null, base);
    if (d.bits == 0) return src.fail(error.Unsupported, .bmp_depth, base);
    if (d.bits > 8) try d.readMasks(src, compression, h[0..len], pixels == null, base);
    if (!core) d.density = Info.Density.stored(std.mem.readInt(u32, h[24..28], .little), std.mem.readInt(u32, h[28..32], .little), .metre);
    if (len >= v4_len) d.colour = colourOf(&h, len == v5_len);

    const listed = if (core) 0 else std.mem.readInt(u32, h[32..36], .little);
    try d.readColours(src, listed, if (core) 3 else 4, pixels, base);
    return d;
}

/// How the rows are stored, by the header's number for it, which Windows and
/// OS/2 give different meanings past 2.
fn compressed(d: *Dib, src: *const Source, compression: u32, len: u32, is_icon: bool, base: u64) error{ Invalid, Unsupported }!void {
    const fits = switch (compression) {
        0 => true,
        1, 2 => blk: {
            if (is_icon) return src.fail(error.Unsupported, .bmp_compression, base);
            d.coding = if (compression == 1) .rle8 else .rle4;
            // Never from the top.
            break :blk d.bottom_up and d.bits == @as(u8, if (compression == 1) 8 else 4);
        },
        // Bit masks; OS/2's are Huffman's code and RLE of 24 bits.
        3, 6 => if (len == os2_len) return src.fail(error.Unsupported, .bmp_compression, base) else d.bits == 16 or d.bits == 32,
        // JPEG, PNG, and three of CMYK, all for printers.
        4, 5, 11, 12, 13 => return src.fail(error.Unsupported, .bmp_compression, base),
        else => false,
    };
    // Of 0 or 64 bits, it is the depth that is not read.
    if (!fits and d.bits != 0) return src.fail(error.Invalid, .bmp_compression, base);
}

/// The masks of a pixel of 16, 24 or 32 bits: the usual ones, or those the
/// header has, or that follow the shortest that may name them.
fn readMasks(d: *Dib, src: *Source, compression: u32, h: []const u8, is_icon: bool, base: u64) plain.CodecError!void {
    var masks: [4]u32 = if (d.bits == 16) .{ 0x7c00, 0x03e0, 0x001f, 0 } else .{ 0xff0000, 0x00ff00, 0x0000ff, 0 };
    if (compression == 0) {
        if (is_icon and d.bits == 32) masks[3] = 0xff000000;
    } else {
        var after: [16]u8 = @splat(0);
        const given: []const u8 = if (h.len == info_len) blk: {
            // 6 has alpha's too.
            try src.take(after[0..if (compression == 6) 16 else 12]);
            break :blk &after;
        } else h[info_len..];
        for (&masks, 0..) |*m, i| m.* = if (given.len >= i * 4 + 4) std.mem.readInt(u32, given[i * 4 ..][0..4], .little) else 0;
    }
    var taken: u32 = if (d.bits == 16) 0xffff0000 else 0;
    for (masks, &d.masks) |m, *mask| {
        if (m & taken != 0) return src.fail(error.Invalid, .bmp_masks, base);
        taken |= m;
        mask.* = Mask.of(m) orelse return src.fail(error.Invalid, .bmp_masks, base);
    }
    if (masks[0] | masks[1] | masks[2] == 0) return src.fail(error.Invalid, .bmp_masks, base);
}

/// What a V4 or a V5 header says of its samples: that they are sRGB's, by name
/// or as Windows's own default, and with V5 the intent.
fn colourOf(h: *const [v5_len]u8, v5: bool) Info.Colour {
    // LCS_sRGB and LCS_WINDOWS_COLOR_SPACE, characters in a number.
    const space = std.mem.readInt(u32, h[56..60], .little);
    if (space != std.mem.readInt(u32, "sRGB", .big) and space != std.mem.readInt(u32, "Win ", .big)) return .{};
    return .{
        .srgb = true,
        .intent = if (!v5) null else switch (std.mem.readInt(u32, h[108..112], .little)) {
            // LCS_GM_BUSINESS, GRAPHICS, IMAGES and ABS_COLORIMETRIC.
            1 => .saturation,
            2 => .relative_colorimetric,
            4 => .perceptual,
            8 => .absolute_colorimetric,
            else => null,
        },
    };
}

/// The colours, `listed` of them or as many as the depth has where that is
/// none, each of `size` bytes; then up to the pixels. Beside pixels that are
/// colours themselves they are advice, and read past.
fn readColours(d: *Dib, src: *Source, listed: u32, size: u8, pixels: ?u64, base: u64) plain.CodecError!void {
    const indexed = d.bits <= 8;
    const full: u64 = if (indexed) @as(u64, 1) << @intCast(d.bits) else 0;
    var count: u64 = if (listed == 0) full else listed;
    if (pixels) |at| {
        // A file's list ends where its pixels start, whatever it says.
        const room = std.math.sub(u64, at, src.offset) catch return src.fail(error.Invalid, .bmp_offset, 10);
        count = @min(count, room / size);
    }
    if (indexed) {
        if (count == 0) return src.fail(error.Invalid, .bmp_palette, base);
        d.count = @intCast(@min(count, d.colours.len));
        for (d.colours[0..d.count]) |*c| {
            var b: [4]u8 = undefined;
            try src.take(b[0..size]);
            c.* = .{ b[2], b[1], b[0], 255 };
        }
        count -= d.count;
    }
    try src.skip(if (pixels) |at| at - src.offset else count * size);
}

/// Whether a sample has more bits than 8.
fn wide(d: *const Dib) bool {
    for (d.masks) |m| if (m.max > 255) return true;
    return false;
}

fn alpha(d: *const Dib) bool {
    return d.masks[3].max != 0;
}

/// The bytes of a stored row `width` pixels wide, padded to four.
pub fn rowBytes(width: Image.Dimension, bits: u8) usize {
    const pixels: usize = width.raw();
    return (pixels * bits + 31) / 32 * 4;
}

pub fn header(d: *const Dib) plain.Header {
    return .{
        .width = d.width,
        .height = d.height,
        .native = if (d.bits <= 8) .indexed8 else if (d.wide()) (if (d.alpha()) .rgba16 else .rgb16) else if (d.alpha()) .rgba8 else .rgb8,
        .at = d.at,
        .bottom_up = d.bottom_up,
        .zero_alpha_is_none = d.alpha() and !d.is_icon,
        .stored = if (d.coding == .plain) rowBytes(d.width, d.bits) else 0,
        .colour = d.colour,
        .density = d.density,
    };
}

pub fn palette(d: *const Dib) []const [4]u8 {
    return d.colours[0..d.count];
}

pub fn row(d: *Dib, src: *Source, stored: []u8, out: []u8) plain.RowError!void {
    if (d.coding != .plain) return d.runs(src, out);
    try src.take(stored);
    const width: usize = d.width.raw();
    if (d.bits <= 8) {
        const bits: u4 = @intCast(d.bits);
        const each = 8 / @as(usize, bits);
        const mask: u8 = @intCast((@as(u16, 1) << bits) - 1);
        // The first pixel in a byte's high bits.
        for (0..width) |x| out[x] = stored[x / each] >> @intCast(8 - bits - x % each * bits) & mask;
        return;
    }
    const n: usize = d.bits / 8;
    const has_alpha = d.alpha();
    const is_wide = d.wide();
    const channels: usize = if (has_alpha) 4 else 3;
    for (0..width) |x| {
        var b: [4]u8 = @splat(0);
        @memcpy(b[0..n], stored[x * n ..][0..n]);
        const p = std.mem.readInt(u32, &b, .little);
        for (d.masks[0..channels], x * channels..) |m, i| {
            // A colour without a mask is none of it.
            if (is_wide) pixel.putLe(out[i * 2 ..][0..2], m.sample(p, u16, 0)) else out[i] = m.sample(p, u8, 0);
        }
    }
}

/// A row of indices from its runs: a count and what is repeated, or a zero and
/// then the row's end (0), the image's (1), a move right and up (2), or how many
/// stored as they are. What no run gives is index 0. A run's pixels past the
/// row's end are dropped, as files have them and other decoders drop them; more
/// of them stored, or a move past it, is refused. The last row, once full, ends
/// the image: files leave out the mark that says so.
fn runs(d: *Dib, src: *Source, out: []u8) plain.RowError!void {
    @memset(out, 0);
    d.given += 1;
    const last = d.given == d.height.raw();
    if (d.ended) return;
    if (d.leave > 0) {
        d.leave -= 1;
        return;
    }
    var x = d.start;
    d.start = 0;
    while (!last or x < out.len) {
        const at = src.offset;
        const count = try src.byte();
        const what = try src.byte();
        if (count > 0) {
            const within = @min(count, out.len - x);
            for (out[x..][0..within], 0..) |*o, i| o.* = if (d.coding == .rle8) what else nibble(what, i);
            x += within;
            continue;
        }
        switch (what) {
            0 => return,
            1 => {
                d.ended = true;
                return;
            },
            2 => {
                const right = try src.byte();
                const up = try src.byte();
                if (right > out.len - x) return src.fail(error.Invalid, .pixel_data, at);
                x += right;
                if (up == 0) continue;
                d.start = x;
                d.leave = up - 1;
                return;
            },
            else => {
                if (what > out.len - x) return src.fail(error.Invalid, .pixel_data, at);
                const pixels = out[x..][0..what];
                const bytes = if (d.coding == .rle8) @as(usize, what) else (@as(usize, what) + 1) / 2;
                var held: [255]u8 = undefined;
                try src.take(held[0..bytes]);
                // One to make them even, which the file may end without.
                if (bytes % 2 != 0) _ = try src.next();
                for (pixels, 0..) |*o, i| o.* = if (d.coding == .rle8) held[i] else nibble(held[i / 2], i);
                x += what;
            },
        }
    }
}

/// The high four bits for an even pixel, the low for an odd.
fn nibble(b: u8, i: usize) u8 {
    return if (i % 2 == 0) b >> 4 else b & 15;
}

pub fn end(_: *Dib, _: *Source) plain.RowError!void {}

test "a mask is bits side by side, and its sample is scaled to all of the format's" {
    const testing = std.testing;
    const five = Mask.of(0x7c00).?;
    try testing.expectEqual(Mask{ .shift = 10, .max = 31 }, five);
    try testing.expectEqual(@as(u8, 132), five.sample(16 << 10 | 0x3ff, u8, 0));
    try testing.expectEqual(@as(u16, 65535), five.sample(0xffff, u16, 0));
    try testing.expectEqual(@as(u16, 65535), Mask.of(0xffffffff).?.sample(0xffffffff, u16, 0));
    try testing.expectEqual(@as(u8, 9), Mask.of(0).?.sample(0xffffffff, u8, 9));
    try testing.expectEqual(@as(?Mask, null), Mask.of(0x0f0f));
    try testing.expectEqual(@as(?Mask, null), Mask.of(0x80000001));
}
