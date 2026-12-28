//! BMP encoding: rows from the bottom up, as every reader takes them, in the
//! smallest header that says what the pixels are.

const std = @import("std");
const Io = std.Io;
const pixel = @import("../pixel.zig");
const Image = @import("../Image.zig");
const Info = @import("../Info.zig");
const plain = @import("../plain.zig");
const Dib = @import("Dib.zig");

pub const Options = struct {
    /// The pixels to a length, to the nearest whole one to the metre.
    density: ?Info.Density = null,
};

pub const Error = error{
    WriteFailed,
    /// A file longer than the 2^32 - 1 bytes its header can say.
    TooLarge,
    /// `density` comes to no pixel to the metre, or to more than BMP's field
    /// holds; or it is a pixel's shape alone, for which BMP has no field.
    UnsupportedDensity,
};

/// Write `image` as a BMP: gray and an opaque `indexed8` image in 8 bits with
/// their colours listed, other opaque ones in 24, and one with alpha in 32 with
/// a V4 header, whose masks say which byte alpha is; 16-bit samples narrowed to
/// 8. An image that is clear in every pixel reads back opaque, here and
/// elsewhere, as a BMP has no way to say it is. Allocates nothing.
pub fn encode(writer: *Io.Writer, image: Image.View, options: Options) Error!void {
    const density: [2]u32 = if (options.density) |given| blk: {
        const d = given.in(.metre) orelse return error.UnsupportedDensity;
        break :blk .{ d.x.raw(), d.y.raw() };
    } else .{ 0, 0 };
    const alpha = image.hasAlpha();
    const listed = !alpha and (image.format == .indexed8 or !image.format.hasColour());
    var all: [256][4]u8 = undefined;
    const colours: []const [4]u8 = if (!listed) &.{} else if (image.format == .indexed8) plain.colours(image, &all) else grays(&all);
    const bits: u8 = if (alpha) 32 else if (listed) 8 else 24;
    const header_len: u32 = if (alpha) 108 else 40;

    const width = image.width.widen(u32);
    const height = image.height.widen(u32);
    const stride = Dib.rowBytes(image.width, bits);
    const start = 14 + header_len + @as(u32, @intCast(colours.len)) * 4;
    // 2^26 bytes to a row and 2^24 rows are within a u64.
    const pixels = @as(u64, stride) * height;
    const len = std.math.cast(u32, start + pixels) orelse return error.TooLarge;

    try writer.writeAll("BM");
    for ([_]u32{ len, 0, start }) |v| try writer.writeInt(u32, v, .little);
    for ([_]u32{ header_len, width, height }) |v| try writer.writeInt(u32, v, .little);
    // One plane.
    try writer.writeInt(u16, 1, .little);
    try writer.writeInt(u16, bits, .little);
    // Plain, or by bit masks (3); the pixels' length; the density; and how many
    // colours are listed, all of them of note.
    for ([_]u32{ if (alpha) 3 else 0, len - start, density[0], density[1], @intCast(colours.len), 0 }) |v| try writer.writeInt(u32, v, .little);
    if (alpha) {
        // The masks of red, green, blue and alpha, then "sRGB" as a number,
        // and endpoints and gammas sRGB has no need of.
        for ([_]u32{ 0x00ff0000, 0x0000ff00, 0x000000ff, 0xff000000, 0x73524742 }) |v| try writer.writeInt(u32, v, .little);
        try writer.splatByteAll(0, 48);
    }
    for (colours) |c| try writer.writeAll(&.{ c[2], c[1], c[0], 0 });

    const padding = stride - @as(usize, width) * (bits / 8);
    for (0..height) |i| {
        const row = image.row(height - 1 - i);
        if (image.format == .indexed8 and listed) try writer.writeAll(row) else for (0..width) |x| {
            const v = pixel.narrowed(pixel.get(image.format, row, x, image.palette));
            const stored: [4]u8 = .{ v[2], v[1], v[0], v[3] };
            // Gray's is its own index, whichever of the three is taken.
            try writer.writeAll(stored[0 .. bits / 8]);
        }
        try writer.splatByteAll(0, padding);
    }
}

/// Every gray, its index its value.
fn grays(all: *[256][4]u8) []const [4]u8 {
    for (all, 0..) |*c, i| {
        const v: u8 = @intCast(i);
        c.* = .{ v, v, v, 255 };
    }
    return all;
}
