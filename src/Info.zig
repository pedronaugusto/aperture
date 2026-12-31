//! What a header says about an image, read before any pixel.

const std = @import("std");
const aegis = @import("aegis");
const Image = @import("Image.zig");
const pixel = @import("pixel.zig");
const FloatImage = @import("FloatImage.zig");

/// A format aperture decodes. `detect` names each from a file's first bytes but
/// `tga`, which nothing at a file's start tells.
pub const Format = enum { png, jpeg, gif, webp, qoi, pnm, tga, bmp, ico, hdr, exr, tiff };

/// EXIF orientation: how the stored pixels are turned and mirrored from
/// the way the image is meant to be seen. aperture applies it only when
/// asked (`orient`).
pub const Orientation = enum(u3) {
    normal,
    mirror_horizontal,
    rotate_180,
    mirror_vertical,
    transpose,
    rotate_90,
    transverse,
    rotate_270,
};

/// How a file stores its colour (JPEG's components): before any pixel, so
/// a caller knows what conversion decoding makes.
pub const ColourModel = struct {
    kind: Kind,
    /// CMYK or YCCK stored inverted, as Adobe's writers store them (an
    /// Adobe marker present).
    inverted: bool = false,

    pub const Kind = enum { gray, ycbcr, rgb, cmyk, ycck };
};

/// How many pixels the image is meant to be shown or printed at, across and
/// down: so many to a length, or the shape of one pixel.
pub const Density = struct {
    x: Count,
    y: Count,
    unit: Unit,

    /// Pixels to a unit: 1 to 2^31 - 1, the most PNG's field holds.
    pub const Count = aegis.int.Ranged(u32, 1, (1 << 31) - 1);

    pub const Unit = enum {
        /// No length: `x` to `y` is the density across to the density down,
        /// so a pixel is `y` wide where it is `x` high.
        aspect,
        inch,
        centimetre,
        metre,

        /// The unit in tenths of a millimetre, which every one is a whole
        /// number of.
        fn length(u: Unit) u64 {
            return switch (u) {
                .aspect => aegis.assert.never("a pixel's shape is no length"),
                .inch => 254,
                .centimetre => 100,
                .metre => 10_000,
            };
        }
    };

    /// The same density to another unit, each count to the nearest whole one;
    /// null where a count comes to none or passes a `Count`, or where a
    /// length is asked of a pixel's shape.
    pub fn in(d: Density, unit: Unit) ?Density {
        if (d.unit == unit) return d;
        if (unit == .aspect) return .{ .x = d.x, .y = d.y, .unit = .aspect };
        if (d.unit == .aspect) return null;
        return .{
            .x = converted(d.x, d.unit, unit) orelse return null,
            .y = converted(d.y, d.unit, unit) orelse return null,
            .unit = unit,
        };
    }

    fn converted(count: Count, from: Unit, to: Unit) ?Count {
        const n = count.widen(u64);
        const whole = (2 * n * to.length() + from.length()) / (2 * from.length());
        return Count.init(std.math.cast(u32, whole) orelse return null) catch null;
    }

    /// What a file's fields say: nothing where a count is none or past a
    /// `Count`, or where they say only that the pixels are square, as an
    /// encoder told no density writes.
    pub fn stored(x: u32, y: u32, unit: Unit) ?Density {
        if (unit == .aspect and x == y) return null;
        return .{ .x = Count.init(x) catch return null, .y = Count.init(y) catch return null, .unit = unit };
    }
};

/// The light a float picture holds, which `decodeFloat` gives.
pub const Float = struct {
    /// The format that holds every sample as it is stored.
    format: FloatImage.Format,
    /// The colours of its white and primaries, where the file names them; it is
    /// taken as sRGB's else. Its samples are linear.
    primaries: ?Colour.Primaries = null,
};

/// What a file says its samples mean, and of a float picture what `decode`'s
/// do, handed on: aperture takes them as
/// sRGB's and applies none of it. Where a file says several, PNG has the first
/// of these count: `cicp`, the ICC profile, `srgb`, then `gamma` with
/// `primaries`.
pub const Colour = struct {
    /// H.273's code points (PNG's cICP).
    cicp: ?CodePoints = null,
    /// The samples are sRGB's (PNG's sRGB, a QOI's or a BMP's colour space).
    srgb: bool = false,
    /// The samples are encoded with sRGB's curve, and `primaries` are other than
    /// sRGB's: what `decode` gives of a float picture that names its own.
    srgb_curve: bool = false,
    /// How colours a display lacks are to be shown, where the file says it
    /// beside sRGB.
    intent: ?Intent = null,
    /// The power the samples were encoded with, in hundred-thousandths
    /// (PNG's gAMA): 45455 for 1/2.2, 100000 for linear samples (a QOI's).
    gamma: ?u32 = null,
    /// The colours of the samples' white and primaries (PNG's cHRM).
    primaries: ?Primaries = null,

    /// Private: of a float picture as `render` shows it: sRGB's curve, in the
    /// picture's own primaries, or sRGB's where it names none.
    pub fn rendered(own: ?Primaries) Colour {
        const p = own orelse return .{ .srgb = true };
        const srgb: Primaries = .{ .white = .{ 31270, 32900 }, .red = .{ 64000, 33000 }, .green = .{ 30000, 60000 }, .blue = .{ 15000, 6000 } };
        return if (std.meta.eql(p, srgb)) .{ .srgb = true } else .{ .srgb_curve = true, .primaries = p };
    }

    /// ITU-T H.273's numbers for a colour space.
    pub const CodePoints = struct { primaries: u8, transfer: u8, matrix: u8, full_range: bool };

    /// ICC's rendering intents, in its order.
    pub const Intent = enum(u8) { perceptual, relative_colorimetric, saturation, absolute_colorimetric };

    /// CIE 1931 x and y, in hundred-thousandths.
    pub const Primaries = struct { white: [2]u32, red: [2]u32, green: [2]u32, blue: [2]u32 };
};

/// A text a file carries beside its pixels, under a keyword: UTF-8, whatever
/// the file has it in. PNG names some keywords (Title, Author, Description,
/// Copyright, Creation Time, Software, Comment) and lets a program have its
/// own.
pub const Text = struct {
    keyword: []const u8,
    text: []const u8,
    /// The text's language as BCP 47 tags it, and the keyword in it, where
    /// the file says them.
    language: []const u8 = "",
    translated: []const u8 = "",
};

format: Format,
width: Image.Dimension,
height: Image.Dimension,
/// The pixel format that holds every sample the file stores without loss, or
/// for a CMYK or YCCK JPEG, the RGB it decodes to.
native: pixel.PixelFormat,
/// The file holds light, not colour as a screen shows it (HDR): `decodeFloat`
/// gives that, and `decode` what `render` makes of it, in `native` at best.
float: ?Float = null,
/// An animation's frames, where the header counts them; null for a still
/// image, and for a GIF, whose frames are counted only by reading them.
frames: ?u32 = null,
/// Times an animation plays (0 forever), where the file says.
loops: ?u32 = null,
orientation: Orientation = .normal,
/// The stored colour model, for a format that has more than one (JPEG):
/// decoding converts YCbCr to RGB, and CMYK and YCCK to RGB.
colour_model: ?ColourModel = null,
/// The ICC profile, decompressed, borrowed from the decoder: aperture
/// assumes sRGB and hands the profile on.
icc: ?[]const u8 = null,
/// What else the file says its samples mean.
colour: Colour = .{},
/// The pixels to a length, in the unit the file stores.
density: ?Density = null,
/// The EXIF block, borrowed from the decoder: TIFF's structure, from its
/// byte order ("II" or "MM") on, whatever the format puts before it.
/// `orientation` is read from it, and `density` where the format's own field
/// names no length.
exif: ?[]const u8 = null,
/// The XMP packet, borrowed from the decoder, as the file has it (JPEG, PNG,
/// WebP). Of a JPEG's whose packet goes on in segments of extended XMP, the
/// first.
xmp: ?[]const u8 = null,
/// A PNG's texts in the file's order, borrowed from the decoder; those after
/// the pixels once `png.Decoder.readRest` has read them.
text: []const Text = &.{},
/// A text or an XMP packet was left out: past `Limits.metadata` or `memory`, or
/// not as PNG has it.
text_dropped: bool = false,

test "a density in another unit is the nearest whole count" {
    const testing = std.testing;
    const Case = struct { from: Density, unit: Density.Unit, to: ?[2]u32 };
    for ([_]Case{
        // 72 to 0.0254 m is 2834.6 to a metre, and back 72.009 to an inch.
        .{ .from = .{ .x = .literal(72), .y = .literal(300), .unit = .inch }, .unit = .metre, .to = .{ 2835, 11811 } },
        .{ .from = .{ .x = .literal(2835), .y = .literal(11811), .unit = .metre }, .unit = .inch, .to = .{ 72, 300 } },
        .{ .from = .{ .x = .literal(118), .y = .literal(1), .unit = .centimetre }, .unit = .metre, .to = .{ 11800, 100 } },
        .{ .from = .{ .x = .literal(100), .y = .literal(50), .unit = .inch }, .unit = .centimetre, .to = .{ 39, 20 } },
        // Less than half a pixel to a centimetre is none.
        .{ .from = .{ .x = .literal(100), .y = .literal(49), .unit = .metre }, .unit = .centimetre, .to = null },
        .{ .from = .{ .x = .literal((1 << 31) - 1), .y = .literal(1), .unit = .centimetre }, .unit = .metre, .to = null },
        .{ .from = .{ .x = .literal(2), .y = .literal(1), .unit = .aspect }, .unit = .inch, .to = null },
        .{ .from = .{ .x = .literal(200), .y = .literal(100), .unit = .inch }, .unit = .aspect, .to = .{ 200, 100 } },
    }) |case| {
        const got = case.from.in(case.unit);
        const want = case.to orelse {
            try testing.expectEqual(@as(?Density, null), got);
            continue;
        };
        try testing.expectEqual(want, [2]u32{ got.?.x.raw(), got.?.y.raw() });
        try testing.expectEqual(case.unit, got.?.unit);
    }
    // A shape that is square, and a count of none, say nothing.
    try testing.expectEqual(@as(?Density, null), Density.stored(3, 3, .aspect));
    try testing.expectEqual(@as(?Density, null), Density.stored(0, 1, .inch));
    try testing.expectEqual(@as(?Density, null), Density.stored(1, 1 << 31, .inch));
    try testing.expectEqual(@as(?Density, .{ .x = .literal(2), .y = .literal(1), .unit = .aspect }), Density.stored(2, 1, .aspect));
}
