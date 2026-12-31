//! TGA both ways, as Truevision's file format specification (2.0, 1991) has it:
//! colour-mapped, true-colour and gray images, run-length coded or not, stored
//! from any corner.
//!
//! The format has no signature at its start, so `detect` never names it: a
//! caller who knows a file is one, by its name or from where it came, says so
//! (`DecodeOptions.format`) or comes here. `signed` looks for the one at a
//! version 2 file's end.
//!
//! The fourth byte of a colour of 32 bits is its alpha, in a pixel or in the
//! colour map, whether or not the descriptor counts it: many a writer leaves the
//! count at none, and other decoders take the byte all the same. A caller who
//! knows that it means nothing decodes to a format without alpha, as `rgb8`.
//! The top bit of a colour of 16 is alpha only where the descriptor counts it.
//! Where other decoders would not see a clear image, one of either that is zero
//! throughout is no alpha, and the image opaque: a byte nothing counts, and the
//! bit of 16 even where it is counted.
//! What a version 2 file says of either past its pixels, a decoder does not see.
//! The reader is left after the pixels.

const std = @import("std");
const Io = std.Io;
const pixel = @import("pixel.zig");
const Image = @import("Image.zig");
const Info = @import("Info.zig");
const Source = @import("Source.zig");
const plain = @import("plain.zig");

const header_len = 18;
/// What ends a version 2 file, after two offsets of 4 bytes.
const signature = "TRUEVISION-XFILE.\x00";
const footer_len = 8 + signature.len;

/// What a file's image type says, less the bit for run-length coding.
pub const Kind = enum(u8) { mapped = 1, true_colour = 2, gray = 3 };
/// The bit of the image type that says packets, not pixels, are stored.
const packed_bit = 8;

/// The descriptor's bits.
const attribute_bits = 0x0f;
const right_to_left = 0x10;
const top_down = 0x20;
const interleaved = 0xc0;

/// The most pixels a packet stands for.
const max_packet = 128;

/// Private: the decoder's side of the format.
pub const Codec = struct {
    width: Image.Dimension,
    height: Image.Dimension,
    kind: Kind,
    /// Bits a pixel: 8, 15, 16, 24 or 32.
    depth: u8,
    alpha: bool,
    coded: bool,
    descriptor: u8,
    colours: [256][4]u8 = @splat(.{ 0, 0, 0, 255 }),
    /// The entries of the colour map, those before its first counted.
    count: usize = 0,
    /// The packet being read: pixels left in it, and the one it repeats.
    left: usize = 0,
    repeated: ?[4]u8 = null,

    pub const format: Info.Format = .tga;

    pub fn init(src: *Source) plain.CodecError!Codec {
        var h: [header_len]u8 = undefined;
        try src.take(&h);
        // No map, or one; past 128 a developer's own.
        if (h[1] > 1) return src.fail(error.Invalid, .tga_header, 1);
        const coded = h[2] & packed_bit != 0;
        const kind = std.enums.fromInt(Kind, h[2] & ~@as(u8, packed_bit)) orelse return switch (h[2]) {
            // No image, and two codings of version 1 none writes.
            0, 32, 33 => src.fail(error.Unsupported, .tga_type, 2),
            else => src.fail(error.Invalid, .tga_type, 2),
        };
        const depth = h[16];
        const descriptor = h[17];
        if (descriptor & interleaved != 0) return src.fail(error.Unsupported, .tga_header, 17);
        const attributes = descriptor & attribute_bits != 0;
        const known = switch (kind) {
            .mapped => depth == 8,
            .true_colour => depth == 15 or depth == 16 or depth == 24 or depth == 32,
            // Gray and its alpha, a byte each.
            .gray => depth == 8 or (depth == 16 and attributes),
        };
        if (!known) return src.fail(error.Unsupported, .tga_depth, 16);
        var c: Codec = .{
            .width = try plain.side(src, std.mem.readInt(u16, h[12..14], .little), 12),
            .height = try plain.side(src, std.mem.readInt(u16, h[14..16], .little), 12),
            .kind = kind,
            .depth = depth,
            .alpha = hasAlpha(depth, attributes),
            .coded = coded,
            .descriptor = descriptor,
        };
        // The file's own name for the image, up to 255 bytes.
        try src.skip(h[0]);
        const map: Map = .{ .first = std.mem.readInt(u16, h[3..5], .little), .len = std.mem.readInt(u16, h[5..7], .little), .depth = h[7] };
        if (h[1] == 1) try c.readMap(src, map, attributes);
        if (kind == .mapped and c.count == 0) return src.fail(error.Invalid, .tga_map, 3);
        return c;
    }

    /// Whether a stored pixel or colour of `depth` bits has alpha, by whether
    /// the descriptor counts any attribute bits.
    fn hasAlpha(depth: u8, attributes: bool) bool {
        return depth == 32 or (depth == 16 and attributes);
    }

    /// Whether alpha of `depth` bits' colours that is zero throughout is none: a
    /// byte the descriptor does not count, or the one bit of 16.
    fn zeroIsNone(depth: u8, attributes: bool) bool {
        return depth == 16 or !attributes;
    }

    const Map = struct { first: u16, len: u16, depth: u8 };

    /// The colour map: `len` entries, the first for index `first`. One beside
    /// an image that has its own colours is read past.
    fn readMap(c: *Codec, src: *Source, map: Map, attributes: bool) plain.CodecError!void {
        const entry_len: usize = switch (map.depth) {
            15, 16 => 2,
            24 => 3,
            32 => 4,
            else => return src.fail(error.Invalid, .tga_map, 3),
        };
        if (c.kind != .mapped) return src.skip(@as(u64, map.len) * entry_len);
        const has_alpha = hasAlpha(map.depth, attributes);
        var clear = has_alpha and zeroIsNone(map.depth, attributes);
        for (0..map.len) |i| {
            var b: [4]u8 = undefined;
            try src.take(b[0..entry_len]);
            // Past the 256 an index of 8 bits reaches, none asks for it.
            const at = map.first + i;
            if (at >= c.colours.len) continue;
            c.colours[at] = colourOf(b[0..entry_len], has_alpha);
            if (c.colours[at][3] != 0) clear = false;
            c.count = at + 1;
        }
        if (clear) for (&c.colours) |*colour| {
            colour[3] = 255;
        };
    }

    pub fn header(c: *const Codec) plain.Header {
        const width = c.width.widen(usize);
        return .{
            .width = c.width,
            .height = c.height,
            .native = switch (c.kind) {
                .mapped => .indexed8,
                .true_colour => if (c.alpha) .rgba8 else .rgb8,
                .gray => if (c.alpha) .graya8 else .gray8,
            },
            .at = 12,
            .bottom_up = c.descriptor & top_down == 0,
            .stored = width * c.size(),
            .zero_alpha_is_none = c.kind == .true_colour and c.alpha and zeroIsNone(c.depth, c.descriptor & attribute_bits != 0),
        };
    }

    pub fn palette(c: *const Codec) []const [4]u8 {
        return c.colours[0..c.count];
    }

    /// The bytes of a stored pixel.
    fn size(c: *const Codec) usize {
        return (@as(usize, c.depth) + 7) / 8;
    }

    pub fn row(c: *Codec, src: *Source, stored: []u8, out: []u8) plain.RowError!void {
        if (c.coded) try c.unpack(src, stored) else try src.take(stored);
        const width = c.width.widen(usize);
        const n = c.size();
        for (0..width) |x| {
            const from = if (c.descriptor & right_to_left != 0) width - 1 - x else x;
            const p = stored[from * n ..][0..n];
            switch (c.kind) {
                .mapped => out[x] = p[0],
                .gray => @memcpy(out[x * n ..][0..n], p),
                .true_colour => {
                    const v = colourOf(p, c.alpha);
                    if (c.alpha) out[x * 4 ..][0..4].* = v else out[x * 3 ..][0..3].* = v[0..3].*;
                },
            }
        }
    }

    /// A row from packets, each of up to 128 pixels stored or of one repeated.
    /// The specification would have none pass a row's end; many files' do.
    fn unpack(c: *Codec, src: *Source, stored: []u8) plain.RowError!void {
        const n = c.size();
        var rest = stored;
        while (rest.len > 0) {
            if (c.left == 0) {
                const head = try src.byte();
                c.left = @as(usize, head & 0x7f) + 1;
                c.repeated = null;
                if (head & 0x80 != 0) {
                    var p: [4]u8 = undefined;
                    try src.take(p[0..n]);
                    c.repeated = p;
                }
            }
            const now = @min(c.left, rest.len / n);
            if (c.repeated) |p| {
                for (0..now) |i| @memcpy(rest[i * n ..][0..n], p[0..n]);
            } else try src.take(rest[0 .. now * n]);
            c.left -= now;
            rest = rest[now * n ..];
        }
    }

    pub fn end(c: *Codec, src: *Source) plain.RowError!void {
        // A packet the image has no pixels for.
        if (c.left > 0) return src.fail(error.Invalid, .pixel_data, src.offset);
    }
};

/// A stored colour of 2, 3 or 4 bytes, blue in its lowest bits: five bits of
/// each colour and one of alpha, or a byte of each.
fn colourOf(p: []const u8, alpha: bool) [4]u8 {
    if (p.len == 2) {
        const v = std.mem.readInt(u16, p[0..2], .little);
        return .{ five(@truncate(v >> 10)), five(@truncate(v >> 5)), five(@truncate(v)), if (alpha and v & 0x8000 == 0) 0 else 255 };
    }
    return .{ p[2], p[1], p[0], if (alpha and p.len == 4) p[3] else 255 };
}

/// Five bits as so much of eight.
fn five(v: u5) u8 {
    return @intCast((@as(u16, v) * 255 + 15) / 31);
}

/// Reads a TGA: its header, its name and its colour map at `init`, then the
/// pixels.
pub const Decoder = plain.Decoder(Codec);
pub const DecodeOptions = plain.Options;
pub const InitError = plain.InitError;
pub const ReadError = plain.ReadError;

/// Whether `file`, all of one, ends as a TGA of version 2 does. One of version
/// 1 does not, and nothing in it says what it is.
pub fn signed(file: []const u8) bool {
    return file.len >= header_len + footer_len and std.mem.endsWith(u8, file, signature);
}

pub const EncodeOptions = struct {
    /// Code runs of a pixel as one, a row at a time. Some readers take only
    /// pixels stored one by one.
    rle: bool = true,
};

pub const EncodeError = error{
    WriteFailed,
    /// Wider or taller than 65535 pixels.
    TooLarge,
};

/// How an image's pixels are stored.
const Stored = enum {
    index,
    gray,
    bgr,
    bgra,

    fn bytes(s: Stored) usize {
        return switch (s) {
            .index, .gray => 1,
            .bgr => 3,
            .bgra => 4,
        };
    }
};

/// Write `image` as a TGA of version 2, bottom row first as most are: an opaque
/// `indexed8` image with its colour map, gray in 8 bits, colour in 24, and either
/// with alpha in 32, straight; 16-bit samples narrowed to 8. Allocates nothing.
pub fn encode(writer: *Io.Writer, image: Image.View, options: EncodeOptions) EncodeError!void {
    const width = std.math.cast(u16, image.width.raw()) orelse return error.TooLarge;
    const height = std.math.cast(u16, image.height.raw()) orelse return error.TooLarge;
    const form: Stored = if (image.hasAlpha()) .bgra else if (image.format == .indexed8) .index else if (image.format.hasColour()) .bgr else .gray;
    const kind: Kind = switch (form) {
        .index => .mapped,
        .gray => .gray,
        .bgr, .bgra => .true_colour,
    };
    var all: [256][4]u8 = undefined;
    const map: []const [4]u8 = if (form == .index) plain.colours(image, &all) else &.{};
    // No name; whether there is a map; the type.
    try writer.writeAll(&.{ 0, @intFromBool(map.len > 0), @backingInt(kind) | @as(u8, if (options.rle) packed_bit else 0) });
    // The map's first index, its length and its depth.
    try writer.writeInt(u16, 0, .little);
    try writer.writeInt(u16, @intCast(map.len), .little);
    try writer.writeByte(if (map.len > 0) 24 else 0);
    // The image's place on a screen, and its size.
    for ([_]u16{ 0, 0, width, height }) |v| try writer.writeInt(u16, v, .little);
    try writer.writeAll(&.{ @intCast(form.bytes() * 8), if (form == .bgra) 8 else 0 });
    for (map) |c| try writer.writeAll(&.{ c[2], c[1], c[0] });
    for (0..height) |i| {
        const line: Line = .{ .image = image, .row = image.row(height - 1 - i), .form = form };
        if (options.rle) try line.writePackets(writer) else for (0..width) |x| try line.write(writer, x);
    }
    // Neither an extension nor a developer's area.
    try writer.splatByteAll(0, 8);
    try writer.writeAll(signature);
}

/// A row as its pixels are stored.
const Line = struct {
    image: Image.View,
    row: []const u8,
    form: Stored,

    /// Pixel `x`, zero past its bytes.
    fn at(l: Line, x: usize) [4]u8 {
        if (l.form == .index) return .{ l.row[x], 0, 0, 0 };
        const v = pixel.narrowed(pixel.get(l.image.format, l.row, x, l.image.palette));
        return switch (l.form) {
            .gray => .{ v[0], 0, 0, 0 },
            .bgr => .{ v[2], v[1], v[0], 0 },
            else => .{ v[2], v[1], v[0], v[3] },
        };
    }

    fn write(l: Line, writer: *Io.Writer, x: usize) error{WriteFailed}!void {
        const p = l.at(x);
        try writer.writeAll(p[0..l.form.bytes()]);
    }

    /// How many pixels from `x` on are the same, as far as a packet counts.
    fn run(l: Line, x: usize) usize {
        const first: u32 = @bitCast(l.at(x));
        const width = l.image.width.widen(usize);
        const most = @min(max_packet, width - x);
        var n: usize = 1;
        while (n < most and first == @as(u32, @bitCast(l.at(x + n)))) n += 1;
        return n;
    }

    fn writePackets(l: Line, writer: *Io.Writer) error{WriteFailed}!void {
        const width = l.image.width.widen(usize);
        // The shortest run a packet of its own stores in fewer bytes than the
        // packets around it would: of single bytes, two take as many.
        const least: usize = if (l.form.bytes() == 1) 3 else 2;
        var x: usize = 0;
        while (x < width) {
            const same = l.run(x);
            if (same >= least) {
                try writer.writeByte(@intCast(0x80 | (same - 1)));
                try l.write(writer, x);
                x += same;
                continue;
            }
            var n: usize = same;
            while (n < max_packet and x + n < width) {
                const more = l.run(x + n);
                if (more >= least) break;
                n = @min(n + more, max_packet);
            }
            try writer.writeByte(@intCast(n - 1));
            for (x..x + n) |i| try l.write(writer, i);
            x += n;
        }
    }
};
