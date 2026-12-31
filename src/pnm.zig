//! Netpbm's formats both ways, as its own manual pages have them: PBM, PGM and
//! PPM, in digits or in bytes (P1 to P6), and PAM (P7) for gray and RGB with
//! and without alpha.
//!
//! Samples are scaled to all of 8 bits from the maximum the file gives, or to
//! all of 16 where that passes 255; one above the maximum is refused. A comment
//! runs from a `#` to its line's end anywhere before the bytes of the pixels,
//! and reads as that end, as Netpbm's own library reads it. A header longer than
//! 1 MiB, its comments and white space counted, is refused: from a stream one
//! might never end. A file may hold several images one after another: a decoder
//! reads one, and leaves the reader at the next.

const std = @import("std");
const Io = std.Io;
const pixel = @import("pixel.zig");
const Image = @import("Image.zig");
const Info = @import("Info.zig");
const Source = @import("Source.zig");
const plain = @import("plain.zig");

/// PAM's names for what its samples are, and how many of them a pixel has.
const TupleType = enum(u3) {
    BLACKANDWHITE,
    GRAYSCALE,
    BLACKANDWHITE_ALPHA,
    GRAYSCALE_ALPHA,
    RGB,
    RGB_ALPHA,

    fn depth(t: TupleType) u3 {
        return switch (t) {
            .BLACKANDWHITE, .GRAYSCALE => 1,
            .BLACKANDWHITE_ALPHA, .GRAYSCALE_ALPHA => 2,
            .RGB => 3,
            .RGB_ALPHA => 4,
        };
    }
};

/// Private: the decoder's side of the formats.
pub const Codec = struct {
    width: Image.Dimension,
    height: Image.Dimension,
    /// Where the file has its size.
    at: u64,
    form: Form,
    /// The samples of a pixel: gray, gray and alpha, RGB, or RGBA.
    channels: u3,
    /// The value of the most light.
    max: u16,

    pub const Form = enum {
        /// P1: a digit a pixel, 1 for black.
        bit_digits,
        /// P2 and P3: a number a sample.
        numbers,
        /// P4: a bit a pixel, 1 for black, each row from a byte of its own.
        bits,
        /// P5, P6 and P7: a byte a sample, or two with the high one first.
        bytes,
    };

    pub const format: Info.Format = .pnm;

    pub fn init(src: *Source) plain.CodecError!Codec {
        var magic: [2]u8 = undefined;
        try src.take(&magic);
        if (magic[0] != 'P') return src.fail(error.Invalid, .signature, 0);
        return switch (magic[1]) {
            '1' => anymap(src, .bit_digits, 1),
            '2' => anymap(src, .numbers, 1),
            '3' => anymap(src, .numbers, 3),
            '4' => anymap(src, .bits, 1),
            '5' => anymap(src, .bytes, 1),
            '6' => anymap(src, .bytes, 3),
            '7' => arbitrary(src),
            else => src.fail(error.Invalid, .signature, 0),
        };
    }

    /// The rest of a P1's to a P6's header: its width, its height and, but
    /// for one of bits, its maximum, with one white space after the last.
    fn anymap(src: *Source, form: Form, channels: u3) plain.CodecError!Codec {
        const after = try character(src, .pnm_header) orelse return src.fail(error.Truncated, .truncated, src.offset);
        if (!std.ascii.isWhitespace(after)) return src.fail(error.Invalid, .signature, 0);
        const at = src.offset;
        const width = try number(src, .pnm_header);
        const height = try number(src, .pnm_header);
        const max_at = src.offset;
        const max = if (form == .bits or form == .bit_digits) 1 else try number(src, .pnm_header);
        return .{
            .width = try plain.side(src, width, at),
            .height = try plain.side(src, height, at),
            .at = at,
            .form = form,
            .channels = channels,
            .max = try maximum(src, max, max_at),
        };
    }

    fn maximum(src: *const Source, n: u64, at: u64) error{Invalid}!u16 {
        if (n == 0) return src.fail(error.Invalid, .pnm_header, at);
        return std.math.cast(u16, n) orelse src.fail(error.Invalid, .pnm_header, at);
    }

    /// The rest of a P7's: a line for each field, in any order, to ENDHDR.
    fn arbitrary(src: *Source) plain.CodecError!Codec {
        const Field = enum { WIDTH, HEIGHT, DEPTH, MAXVAL };
        var fields: std.EnumArray(Field, ?u64) = .initFill(null);
        var tuple: ?TupleType = null;
        var buffer: [max_line]u8 = undefined;
        // "P7" has a line of its own.
        if ((try line(src, &buffer)).len != 0) return src.fail(error.Invalid, .signature, 0);
        const at = src.offset;
        while (true) {
            const start = src.offset;
            const text = try line(src, &buffer);
            if (text.len == 0) continue;
            var words = std.mem.tokenizeAny(u8, text, &std.ascii.whitespace);
            const name = words.next() orelse continue;
            if (std.mem.eql(u8, name, "ENDHDR")) break;
            const value = words.next() orelse return src.fail(error.Invalid, .pnm_header, start);
            if (std.mem.eql(u8, name, "TUPLTYPE")) {
                // Two lines of it, or two words, are one name of both, and
                // none that is known.
                if (tuple != null or words.next() != null) return src.fail(error.Unsupported, .pnm_tuple, start);
                tuple = std.meta.stringToEnum(TupleType, value) orelse return src.fail(error.Unsupported, .pnm_tuple, start);
                continue;
            }
            const field = std.meta.stringToEnum(Field, name) orelse return src.fail(error.Invalid, .pnm_header, start);
            const n = decimal(value) orelse return src.fail(error.Invalid, .pnm_header, start);
            // Each once, and a number alone.
            if (fields.get(field) != null or words.next() != null) return src.fail(error.Invalid, .pnm_header, start);
            fields.set(field, n);
        }
        const depth = fields.get(.DEPTH) orelse return src.fail(error.Invalid, .pnm_header, at);
        // Without a name, as many samples as gray, gray and alpha, RGB and
        // RGBA have are those.
        const channels: u3 = if (tuple) |t| t.depth() else switch (depth) {
            1...4 => @intCast(depth),
            0 => return src.fail(error.Invalid, .pnm_header, at),
            else => return src.fail(error.Unsupported, .pnm_tuple, at),
        };
        if (depth != channels) return src.fail(error.Invalid, .pnm_tuple, at);
        return .{
            .width = try plain.side(src, fields.get(.WIDTH) orelse return src.fail(error.Invalid, .pnm_header, at), at),
            .height = try plain.side(src, fields.get(.HEIGHT) orelse return src.fail(error.Invalid, .pnm_header, at), at),
            .at = at,
            .form = .bytes,
            .channels = channels,
            .max = try maximum(src, fields.get(.MAXVAL) orelse 0, at),
        };
    }

    fn wide(c: *const Codec) bool {
        return c.max > 255;
    }

    pub fn header(c: *const Codec) plain.Header {
        const width = c.width.widen(usize);
        return .{
            .width = c.width,
            .height = c.height,
            .native = switch (c.channels) {
                1 => if (c.wide()) .gray16 else .gray8,
                2 => if (c.wide()) .graya16 else .graya8,
                3 => if (c.wide()) .rgb16 else .rgb8,
                else => if (c.wide()) .rgba16 else .rgba8,
            },
            .at = c.at,
            .stored = switch (c.form) {
                .bit_digits, .numbers => 0,
                .bits => (width + 7) / 8,
                .bytes => width * c.channels * @as(usize, if (c.wide()) 2 else 1),
            },
        };
    }

    pub fn palette(_: *const Codec) []const [4]u8 {
        return &.{};
    }

    pub fn row(c: *Codec, src: *Source, stored: []u8, out: []u8) plain.RowError!void {
        const width = c.width.widen(usize);
        const samples = width * c.channels;
        const at = src.offset;
        try src.take(stored);
        for (0..samples) |i| switch (c.form) {
            .bit_digits => switch (try graphic(src, .pixel_data)) {
                '0' => out[i] = 255,
                '1' => out[i] = 0,
                else => return src.fail(error.Invalid, .pixel_data, src.offset - 1),
            },
            .numbers => {
                const start = src.offset;
                const n = try number(src, .pixel_data);
                try c.put(src, out, i, std.math.lossyCast(u32, n), start);
            },
            .bits => out[i] = if ((stored[i / 8] << @intCast(i % 8)) & 0x80 != 0) 0 else 255,
            .bytes => if (c.wide()) {
                try c.put(src, out, i, std.mem.readInt(u16, stored[i * 2 ..][0..2], .big), at + i * 2);
            } else try c.put(src, out, i, stored[i], at + i),
        };
    }

    /// Sample `i` of a row, `n` of the maximum, as so much of 8 bits or of 16.
    fn put(c: *const Codec, src: *const Source, out: []u8, i: usize, n: u32, at: u64) error{Invalid}!void {
        if (n > c.max) return src.fail(error.Invalid, .pixel_data, at);
        const max: u32 = c.max;
        // 65535 squared, and half of it again, is under 2^32.
        if (c.wide()) pixel.putLe(out[i * 2 ..][0..2], @intCast((n * 65535 + max / 2) / max)) else out[i] = @intCast((n * 255 + max / 2) / max);
    }

    pub fn end(_: *Codec, _: *Source) plain.RowError!void {}
};

/// The most bytes of a header, from the file's first to its pixels: far more
/// than any comment a program writes.
const max_header = 1 << 20;

/// Refuses a header that goes on past `max_header`.
fn bounded(src: *const Source) error{Invalid}!void {
    if (src.offset >= max_header) return src.fail(error.Invalid, .pnm_header, max_header);
}

/// Where text is read: the header, which is held to a length, or the pixels,
/// which are as long as the image.
const Part = enum { pnm_header, pixel_data };

/// The next character, a comment as the end of its line; null at the input's
/// end.
fn character(src: *Source, comptime part: Part) error{ ReadFailed, Invalid }!?u8 {
    var comment = false;
    while (true) {
        if (part == .pnm_header) try bounded(src);
        const b = try src.next() orelse return null;
        if (comment) {
            if (b == '\n' or b == '\r') return b;
        } else if (b == '#') comment = true else return b;
    }
}

/// The next character that is no white space.
fn graphic(src: *Source, comptime part: Part) (Source.Error || error{Invalid})!u8 {
    while (true) {
        const b = try character(src, part) orelse return src.fail(error.Truncated, .truncated, src.offset);
        if (!std.ascii.isWhitespace(b)) return b;
    }
}

/// A number in decimal and the white space that ends it, one past a u64 as
/// the most it holds. The input's end ends a number of the pixels too, as the
/// last of a file edited by hand.
fn number(src: *Source, comptime part: Part) (Source.Error || error{Invalid})!u64 {
    var c = try graphic(src, part);
    const at = src.offset - 1;
    var n: u64 = 0;
    while (true) {
        if (!std.ascii.isDigit(c)) return switch (part) {
            .pnm_header => src.fail(error.Invalid, .pnm_header, at),
            .pixel_data => src.fail(error.Invalid, .pixel_data, at),
        };
        n = n *| 10 +| (c - '0');
        c = try character(src, part) orelse return if (part == .pixel_data) n else src.fail(error.Truncated, .truncated, src.offset);
        if (std.ascii.isWhitespace(c)) return n;
    }
}

/// `text` as a number in decimal; null where it is none.
fn decimal(text: []const u8) ?u64 {
    var n: u64 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n *| 10 +| (c - '0');
    }
    return n;
}

/// The longest line of a PAM's header: more than any field needs. A comment may
/// be longer.
const max_line = 256;

/// The next line of a PAM's header without the white space around it; empty
/// where it is a comment.
fn line(src: *Source, buffer: *[max_line]u8) plain.CodecError![]const u8 {
    const at = src.offset;
    var n: usize = 0;
    while (true) {
        try bounded(src);
        const b = try src.byte();
        if (b == '\n') break;
        if (n < max_line) buffer[n] = b;
        n +|= 1;
    }
    if (n > 0 and buffer[0] == '#') return "";
    if (n > max_line) return src.fail(error.Invalid, .pnm_header, at);
    return std.mem.trim(u8, buffer[0..n], &std.ascii.whitespace);
}

/// Reads a PBM, PGM, PPM or PAM: its header at `init`, then the pixels.
pub const Decoder = plain.Decoder(Codec);
pub const DecodeOptions = plain.Options;
pub const InitError = plain.InitError;
pub const ReadError = plain.ReadError;

pub const EncodeError = error{WriteFailed};

/// Write `image` as the plainest of the formats that holds it, in bytes: gray as
/// a PGM (P5), colour as a PPM (P6), and either with alpha as a PAM (P7), with
/// 16-bit samples kept. An `indexed8` image is written as its colours. Allocates
/// nothing.
pub fn encode(writer: *Io.Writer, image: Image.View) EncodeError!void {
    const alpha = image.hasAlpha();
    const colour = image.format.hasColour();
    const wide = image.format.wide();
    const width = image.width.raw();
    const height = image.height.raw();
    const max: u16 = if (wide) 65535 else 255;
    if (alpha) {
        const tuple: TupleType = if (colour) .RGB_ALPHA else .GRAYSCALE_ALPHA;
        try writer.print("P7\nWIDTH {d}\nHEIGHT {d}\nDEPTH {d}\nMAXVAL {d}\nTUPLTYPE {s}\nENDHDR\n", .{ width, height, tuple.depth(), max, @tagName(tuple) });
    } else try writer.print("P{d}\n{d} {d}\n{d}\n", .{ @as(u8, if (colour) 6 else 5), width, height, max });
    for (0..height) |y| {
        const row = image.row(y);
        for (0..width) |x| {
            const v = pixel.get(image.format, row, x, image.palette);
            for (v, 0..) |sample, i| {
                // Gray is the first; alpha the last.
                if (if (i == 3) !alpha else i > 0 and !colour) continue;
                if (wide) try writer.writeInt(u16, sample, .big) else try writer.writeByte(pixel.narrow(sample));
            }
        }
    }
}
