//! QOI both ways, as its specification (1.0, 2022) has it: 8-bit RGB or RGBA,
//! each pixel a run of the last, one of the 64 seen before it, a difference
//! from the last, or itself.
//!
//! Decoding asks for what every encoder writes: a run that ends with the
//! image, and the eight bytes that end the file.

const std = @import("std");
const Io = std.Io;
const pixel = @import("pixel.zig");
const Image = @import("Image.zig");
const Info = @import("Info.zig");
const Source = @import("Source.zig");
const plain = @import("plain.zig");

const signature = "qoif";
const end_marker = "\x00\x00\x00\x00\x00\x00\x00\x01";

/// The two bytes that hold a whole pixel, and the two bits that begin any
/// other.
const op_rgb = 0xfe;
const op_rgba = 0xff;
const op_index = 0b00;
const op_diff = 0b01;
const op_luma = 0b10;
const op_run = 0b11;

/// The longest run: 63 and 64 would be the bytes of `op_rgb` and `op_rgba`.
const max_run = 62;

/// The pixel before the first.
const before: [4]u8 = .{ 0, 0, 0, 255 };

/// Where a pixel is kept among the 64 seen.
fn place(p: [4]u8) u6 {
    return @truncate(p[0] *% 3 +% p[1] *% 5 +% p[2] *% 7 +% p[3] *% 11);
}

/// Private: the decoder's side of the format.
pub const Codec = struct {
    width: Image.Dimension,
    height: Image.Dimension,
    alpha: bool,
    linear: bool,
    seen: [64][4]u8 = @splat(@splat(0)),
    last: [4]u8 = before,
    /// Pixels of `last` still to give.
    run: u8 = 0,

    pub const format: Info.Format = .qoi;

    pub fn init(src: *Source) plain.CodecError!Codec {
        var h: [14]u8 = undefined;
        try src.take(&h);
        if (!std.mem.eql(u8, h[0..4], signature)) return src.fail(error.Invalid, .signature, 0);
        if ((h[12] != 3 and h[12] != 4) or h[13] > 1) return src.fail(error.Invalid, .qoi_header, 12);
        return .{
            .width = try plain.side(src, std.mem.readInt(u32, h[4..8], .big), 4),
            .height = try plain.side(src, std.mem.readInt(u32, h[8..12], .big), 4),
            .alpha = h[12] == 4,
            .linear = h[13] == 1,
        };
    }

    pub fn header(c: *const Codec) plain.Header {
        return .{
            .width = c.width,
            .height = c.height,
            .native = if (c.alpha) .rgba8 else .rgb8,
            .at = 4,
            .colour = if (c.linear) .{ .gamma = 100_000 } else .{ .srgb = true },
        };
    }

    pub fn palette(_: *const Codec) []const [4]u8 {
        return &.{};
    }

    pub fn row(c: *Codec, src: *Source, _: []u8, out: []u8) plain.RowError!void {
        const n: usize = if (c.alpha) 4 else 3;
        var at: usize = 0;
        while (at < out.len) : (at += n) {
            if (c.run > 0) c.run -= 1 else try c.next(src);
            @memcpy(out[at..][0..n], c.last[0..n]);
        }
    }

    /// The next chunk: `last` its pixel, and `run` how many more there are.
    fn next(c: *Codec, src: *Source) plain.RowError!void {
        const b = try src.byte();
        const p = &c.last;
        const low: u6 = @truncate(b);
        if (b == op_rgb) {
            try src.take(p[0..3]);
        } else if (b == op_rgba) {
            try src.take(p);
        } else switch (@as(u2, @truncate(b >> 6))) {
            op_index => p.* = c.seen[low],
            // Each two bits' difference, less 2.
            op_diff => for (p[0..3], [3]u3{ 4, 2, 0 }) |*v, shift| {
                v.* = v.* +% ((b >> shift) & 3) -% 2;
            },
            // Green's difference less 32, then red's and blue's from it,
            // less 8.
            op_luma => {
                const second = try src.byte();
                const green = @as(u8, low) -% 32;
                p[0] = p[0] +% green +% (second >> 4) -% 8;
                p[1] = p[1] +% green;
                p[2] = p[2] +% green +% (second & 15) -% 8;
            },
            op_run => c.run = low,
        }
        c.seen[place(p.*)] = p.*;
    }

    pub fn end(c: *Codec, src: *Source) plain.RowError!void {
        const at = src.offset;
        var marker: [end_marker.len]u8 = undefined;
        if (c.run > 0) return src.fail(error.Invalid, .pixel_data, at);
        try src.take(&marker);
        if (!std.mem.eql(u8, &marker, end_marker)) return src.fail(error.Invalid, .pixel_data, at);
    }
};

/// Reads a QOI: its header at `init`, then the pixels.
pub const Decoder = plain.Decoder(Codec);
pub const DecodeOptions = plain.Options;
pub const InitError = plain.InitError;
pub const ReadError = plain.ReadError;

pub const EncodeOptions = struct {
    /// Say that the samples are linear, not sRGB's. They are written as they
    /// are either way.
    linear: bool = false,
};

pub const EncodeError = error{WriteFailed};

/// Write `image` as a QOI, chunk for chunk as the specification's own encoder
/// does: four channels where it has alpha, three where it has none, 16-bit
/// samples narrowed to 8. Allocates nothing.
pub fn encode(writer: *Io.Writer, image: Image.View, options: EncodeOptions) EncodeError!void {
    const alpha = image.hasAlpha();
    try writer.writeAll(signature);
    try writer.writeInt(u32, image.width.raw(), .big);
    try writer.writeInt(u32, image.height.raw(), .big);
    try writer.writeAll(&.{ if (alpha) 4 else 3, @intFromBool(options.linear) });
    var seen: [64][4]u8 = @splat(@splat(0));
    var last = before;
    var run: u8 = 0;
    for (0..image.height.raw()) |y| {
        const row = image.row(y);
        for (0..image.width.raw()) |x| {
            const p = pixel.narrowed(pixel.get(image.format, row, x, image.palette));
            if (std.mem.eql(u8, &p, &last)) {
                run += 1;
                if (run == max_run) try writeRun(writer, &run);
                continue;
            }
            try writeRun(writer, &run);
            const i = place(p);
            if (std.mem.eql(u8, &seen[i], &p)) {
                try writer.writeByte(i);
            } else {
                seen[i] = p;
                try writePixel(writer, last, p);
            }
            last = p;
        }
    }
    try writeRun(writer, &run);
    try writer.writeAll(end_marker);
}

/// The run so far, if there is one.
fn writeRun(writer: *Io.Writer, run: *u8) EncodeError!void {
    if (run.* == 0) return;
    try writer.writeByte((op_run << 6) | (run.* - 1));
    run.* = 0;
}

/// `p` in the fewest bytes, `last` before it.
fn writePixel(writer: *Io.Writer, last: [4]u8, p: [4]u8) EncodeError!void {
    if (p[3] != last[3]) return writer.writeAll(&.{ op_rgba, p[0], p[1], p[2], p[3] });
    // Each difference with its bias, so that what fits is a range from 0.
    const red = p[0] -% last[0];
    const green = p[1] -% last[1];
    const blue = p[2] -% last[2];
    if (red +% 2 < 4 and green +% 2 < 4 and blue +% 2 < 4) {
        return writer.writeByte(@as(u8, op_diff << 6) | ((red +% 2) << 4) | ((green +% 2) << 2) | (blue +% 2));
    }
    const red_past = red -% green +% 8;
    const blue_past = blue -% green +% 8;
    if (green +% 32 < 64 and red_past < 16 and blue_past < 16) {
        return writer.writeAll(&.{ @as(u8, op_luma << 6) | (green +% 32), (red_past << 4) | blue_past });
    }
    return writer.writeAll(&.{ op_rgb, p[0], p[1], p[2] });
}
