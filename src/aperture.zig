//! aperture: image codecs. Decoders read from a `std.Io.Reader`, the
//! header before any pixel, and charge every allocation and every unit of
//! work to `Limits` before spending it. PNG, JPEG, GIF and WebP both
//! ways, the plain formats both ways, and Radiance HDR and OpenEXR both ways, as light in floats; each a namespace
//! lazy analysis drops when unused.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const pixel_ = @import("pixel.zig");

pub const PixelFormat = pixel_.PixelFormat;
pub const Info = @import("Info.zig");
pub const Format = Info.Format;
pub const Orientation = Info.Orientation;
/// The pixels to an inch, a centimetre or a metre, or the shape of one.
pub const Density = Info.Density;
/// A text beside a PNG's pixels, under a keyword.
pub const Text = Info.Text;
pub const Limits = @import("Limits.zig");
pub const Image = @import("Image.zig");
pub const View = Image.View;
pub const Mutable = Image.Mutable;
pub const Dimension = Image.Dimension;
/// A rectangle of an image's pixels, as `View.crop` and a frame's place take it.
pub const Rect = Image.Rect;
pub const CropError = Image.CropError;
/// A picture of light: linear samples in floats.
pub const FloatImage = @import("FloatImage.zig");
pub const Diagnostic = @import("Diagnostic.zig");
/// The canvas animation frames are composited onto.
pub const Frames = @import("Frames.zig");

/// PNG, both ways.
pub const png = @import("png.zig");
/// GIF, both ways.
pub const gif = @import("gif.zig");
/// JPEG, both ways.
pub const jpeg = @import("jpeg.zig");
/// WebP, both ways.
pub const webp = @import("webp.zig");
/// BMP, both ways.
pub const bmp = @import("bmp.zig");
/// ICO, both ways: icons of several pictures.
pub const ico = @import("ico.zig");
/// QOI, both ways.
pub const qoi = @import("qoi.zig");
/// PBM, PGM, PPM and PAM, both ways.
pub const pnm = @import("pnm.zig");
/// Radiance HDR, both ways: a picture of light.
pub const hdr = @import("hdr.zig");
/// OpenEXR, both ways: a picture of light.
pub const exr = @import("exr.zig");
/// TIFF, both ways.
pub const tiff = @import("tiff.zig");
/// TGA, both ways.
pub const tga = @import("tga.zig");

const resize_ = @import("resize.zig");
pub const ResizeOptions = resize_.Options;
pub const ResizeFilter = resize_.Filter;
pub const ResizeError = resize_.Error;
/// `src` scaled to `dst`'s size, in `dst`'s format: separable, in
/// premultiplied alpha, in linear light on request.
pub const resize = resize_.resize;

const quantize_ = @import("quantize.zig");
pub const QuantizeOptions = quantize_.Options;
pub const QuantizeError = quantize_.Error;
/// How `quantize` takes a pixel's alpha.
pub const QuantizeAlpha = quantize_.Alpha;
/// An image's colours reduced to a palette of at most 256 entries, as an
/// `indexed8` image, dithered on request.
pub const quantize = quantize_.quantize;

/// The format `prefix` (a file's first 12 bytes or more) starts as, if
/// aperture knows it. Never `tga`: its first bytes are lengths and small
/// numbers that many another file begins with, and it has no other sign there.
pub fn detect(prefix: []const u8) ?Format {
    if (std.mem.startsWith(u8, prefix, "\x89PNG\r\n\x1a\n")) return .png;
    if (std.mem.startsWith(u8, prefix, "\xff\xd8\xff")) return .jpeg;
    if (std.mem.startsWith(u8, prefix, "GIF87a") or std.mem.startsWith(u8, prefix, "GIF89a")) return .gif;
    if (prefix.len >= 12 and std.mem.eql(u8, prefix[0..4], "RIFF") and std.mem.eql(u8, prefix[8..12], "WEBP")) return .webp;
    if (std.mem.startsWith(u8, prefix, "qoif")) return .qoi;
    if (std.mem.startsWith(u8, prefix, "#?RADIANCE\n") or std.mem.startsWith(u8, prefix, "#?RGBE\n")) return .hdr;
    if (std.mem.startsWith(u8, prefix, "\x76\x2f\x31\x01")) return .exr;
    // Its order of bytes, then 42, or 43 where its offsets are of 64 bits.
    for ([_][]const u8{ "II\x2a\x00", "MM\x00\x2a", "II\x2b\x00\x08\x00\x00\x00", "MM\x00\x2b\x00\x08\x00\x00" }) |start| {
        if (std.mem.startsWith(u8, prefix, start)) return .tiff;
    }
    if (isPnm(prefix)) return .pnm;
    // An icon's type, with a picture in it.
    if (prefix.len >= 6 and std.mem.eql(u8, prefix[0..4], "\x00\x00\x01\x00") and !std.mem.eql(u8, prefix[4..6], "\x00\x00")) return .ico;
    // Two letters are too few to go by: the four bytes after the file's length
    // are to be zero.
    if (prefix.len >= 10 and std.mem.eql(u8, prefix[0..2], "BM") and std.mem.eql(u8, prefix[6..10], &.{ 0, 0, 0, 0 })) return .bmp;
    return null;
}

/// Netpbm's two characters are too few to go by: what its headers have after
/// them is asked for too, white space and then a number or a comment, or a
/// PAM's line end.
fn isPnm(prefix: []const u8) bool {
    if (prefix.len < 4 or prefix[0] != 'P') return false;
    const space = std.ascii.isWhitespace;
    return switch (prefix[1]) {
        '1'...'6' => space(prefix[2]) and (space(prefix[3]) or std.ascii.isDigit(prefix[3]) or prefix[3] == '#'),
        '7' => prefix[2] == '\n',
        else => false,
    };
}

/// What `decode` may spend on an image, and where it says why it refused
/// one.
pub const DecodeOptions = struct {
    /// The format, where the caller knows it, as from a file's name: the only
    /// way to a TGA. Null, it is told from the first bytes.
    format: ?Format = null,
    limits: Limits = .{},
    diagnostic: ?*Diagnostic = null,
};

/// What `info` can fail with, whichever format the image is in.
pub const InfoError = png.InitError || gif.InitError || jpeg.InitError || webp.InitError || qoi.InitError || pnm.InitError || tga.InitError || bmp.InitError || ico.InitError || hdr.InitError || exr.InitError || tiff.InitError;

/// What an image's header says, whichever format it is in (told as `decode` tells
/// it, and `reader`'s buffer as `decode` needs it): what its format's own
/// `Decoder.info` gives, before a pixel is read. `reader` stands past the header
/// after it, so a `decode` begins from the start again.
///
/// Most formats have all of it before the pixels. Of three it may stand after them,
/// and `reader` is told to discard what is between, which a file's steps over: a
/// WebP's EXIF and XMP and the count of its frames, an ICO's best picture, a TIFF's
/// directory. A TIFF alone is held in memory up to there, as its directory may name
/// anything before it.
///
/// What it borrows, the profile, EXIF, XMP and texts, is allocated from `arena`, as
/// is whatever reading them took, all within `Limits.memory`; nothing else frees it.
pub fn info(arena: Allocator, reader: *Io.Reader, options: DecodeOptions) InfoError!Info {
    switch (try formatOf(reader, options)) {
        inline .webp, .ico, .tiff => |f| return @field(@This(), @tagName(f)).info(arena, reader, .{ .limits = options.limits, .diagnostic = options.diagnostic }),
        inline else => |f| {
            const d: @field(@This(), @tagName(f)).Decoder = try .init(arena, reader, .{ .limits = options.limits, .diagnostic = options.diagnostic });
            return d.info();
        },
    }
}

/// What `decode` can fail with, whichever format the image is in.
/// `DecodeOptions.diagnostic` says where the bytes were refused and why.
pub const DecodeError = png.InitError || png.ReadError || gif.InitError || gif.ReadError || jpeg.InitError || jpeg.ReadError || webp.InitError || webp.ReadError || qoi.InitError || qoi.ReadError || pnm.InitError || pnm.ReadError || tga.InitError || tga.ReadError || bmp.InitError || bmp.ReadError || ico.InitError || ico.ReadError || hdr.InitError || hdr.ReadError || exr.InitError || exr.ReadError || tiff.InitError || tiff.ReadError;

/// One-shot: the format from the first bytes, or as `options` names it, its
/// header, then the whole image (an icon's largest) converted to `want`. `io` is checked for a
/// cancel once per band of the image's rows (`error.Canceled`). The first
/// bytes are peeked where the format is not named, so then
/// `reader`'s buffer holds at least 12, unless it is the whole input
/// (`Reader.fixed`), which may be shorter; a format's own `Decoder` needs
/// a buffer of at least a byte.
/// A picture of light (`Info.float`) is given as `render` shows it.
pub fn decode(gpa: Allocator, io: Io, reader: *Io.Reader, want: PixelFormat, options: DecodeOptions) DecodeError!Image {
    switch (try formatOf(reader, options)) {
        // Each format's namespace is named as the format is.
        inline else => |f| {
            var d: @field(@This(), @tagName(f)).Decoder = try .init(gpa, reader, .{ .limits = options.limits, .diagnostic = options.diagnostic });
            defer d.deinit();
            return d.decode(io, want);
        },
    }
}

/// The format of what `reader` has next, or as `options` names it.
fn formatOf(reader: *Io.Reader, options: DecodeOptions) error{ Invalid, ReadFailed }!Format {
    if (options.format) |named| return named;
    const prefix = reader.peek(12) catch |err| switch (err) {
        error.EndOfStream => reader.buffered(),
        error.ReadFailed => return error.ReadFailed,
    };
    return detect(prefix) orelse {
        if (options.diagnostic) |d| d.* = .{ .offset = .fromRaw(0), .reason = .signature };
        return error.Invalid;
    };
}

/// `decode`, as light: a float picture's own samples, and any other image's
/// with sRGB's curve taken off, from 0 to 1, multiplied by alpha.
pub fn decodeFloat(gpa: Allocator, io: Io, reader: *Io.Reader, want: FloatImage.Format, options: DecodeOptions) DecodeError!FloatImage {
    switch (try formatOf(reader, options)) {
        inline else => |f| {
            var d: @field(@This(), @tagName(f)).Decoder = try .init(gpa, reader, .{ .limits = options.limits, .diagnostic = options.diagnostic });
            defer d.deinit();
            const header = d.info();
            if (@hasDecl(@TypeOf(d), "decodeFloat")) if (header.float != null) return d.decodeFloat(io, want);
            const size = FloatImage.sizeOf(want, header.width, header.height);
            if (size == null or aegis.units.Bytes(usize).fromRaw(size.?).compare(options.limits.memory) == .gt) {
                if (options.diagnostic) |p| p.* = .{ .offset = .fromRaw(0), .reason = .limit };
                return error.TooLarge;
            }
            var image = try d.decode(io, .rgba16);
            defer image.deinit();
            var light: FloatImage = try .alloc(gpa, want, image.width, image.height);
            render_.toLight(light.mutable(), image.view()) catch aegis.assert.never("the light is of the image's size");
            return light;
        },
    }
}

const render_ = @import("render.zig");
pub const RenderOptions = render_.Options;
pub const RenderError = render_.Error;
/// A picture of light as a screen is given it: `exposure` stops brighter,
/// clipped at white, encoded with sRGB's curve.
pub const render = render_.render;

const convert_ = @import("convert.zig");
pub const ConvertOptions = convert_.Options;
pub const Transfer = convert_.Transfer;
pub const ConvertError = convert_.Error;
/// Every pixel of `src` into `dst`'s format: samples widened exactly or
/// narrowed to nearest, colour to gray by BT.601 luma, premultiplied both
/// ways, sRGB decoded or encoded and a background composited on request.
pub const convert = convert_.convert;

const orient_ = @import("orient.zig");
pub const OrientError = orient_.Error;
/// `src` turned and mirrored as an EXIF orientation says it is to be seen.
pub const orient = orient_.orient;
/// Whether an orientation swaps width and height.
pub const transposes = orient_.transposes;

const exif_ = @import("exif.zig");
/// Sets the orientation an EXIF block names, in place: to `.normal` before it is
/// written beside pixels `orient` turned. False where it names none.
pub const setOrientation = exif_.setOrientation;

test {
    _ = pixel_;
    _ = png;
    _ = gif;
    _ = jpeg;
    _ = webp;
    _ = qoi;
    _ = pnm;
    _ = tga;
    _ = bmp;
    _ = ico;
    _ = hdr;
    _ = exr;
    _ = tiff;
    _ = FloatImage;
    _ = render_;
    _ = @import("Source.zig");
    _ = @import("plain.zig");
    _ = Image;
    _ = Info;
    _ = resize_;
    _ = quantize_;
    _ = Frames;
    _ = convert_;
    _ = orient_;
    _ = exif_;
    _ = @import("icc.zig");
    _ = @import("extent.zig");
}
