//! WebP writing, lossless: a VP8L bitstream (vp8l_encode.zig) in its RIFF
//! container, the extended one (VP8X) where something goes beside the image.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pixel = @import("../pixel.zig");
const Image = @import("../Image.zig");
const exif = @import("../exif.zig");
const icc = @import("../icc.zig");
const container = @import("container.zig");
const vp8l_encode = @import("vp8l/encode.zig");

pub const Mode = vp8l_encode.Mode;

pub const Options = struct {
    mode: Mode = .default,
    /// The ICC profile of the pixels, as `Info.icc` gives a file's (ICCP): one
    /// of RGB, which a WebP's pixels are, gray or not.
    icc: ?[]const u8 = null,
    /// The EXIF block, as `Info.exif` gives a file's. What it says of the
    /// orientation holds for the pixels written: where they were turned,
    /// `aperture.setOrientation` makes it `.normal`.
    exif: ?[]const u8 = null,
    /// The XMP packet, as `Info.xmp` gives a file's.
    xmp: ?[]const u8 = null,
};

pub const Error = error{
    OutOfMemory,
    WriteFailed,
    /// Wider or taller than 16384 pixels, the most a WebP holds, or with what
    /// goes beside them more than its 4 GiB.
    TooLarge,
    /// `icc` is no whole ICC profile, or not one of RGB.
    UnsupportedProfile,
    /// `exif` does not start as an EXIF block does.
    UnsupportedExif,
};

/// The most pixels along a side.
const max_side = 16384;

/// Writes `image` as a lossless WebP, which holds 8 bits a sample: any 8-bit
/// image comes back as it is, the colour of its clear pixels too, and one of
/// 16 bits narrowed to the nearest. The pixels are gathered in memory, and the
/// file, whose size goes before it, is written at the end.
pub fn encode(gpa: Allocator, writer: *Io.Writer, image: Image.View, options: Options) Error!void {
    const width = image.width.raw();
    const height = image.height.raw();
    if (width > max_side or height > max_side) return error.TooLarge;
    if (options.icc) |profile| if (!icc.suits(profile, .rgb8)) return error.UnsupportedProfile;
    if (options.exif) |block| if (!exif.suits(block)) return error.UnsupportedExif;

    const argb = try gpa.alloc(u32, @as(usize, width) * height);
    defer gpa.free(argb);
    var transparent = false;
    for (0..height) |y| {
        const row = image.row(y);
        for (argb[y * width ..][0..width], 0..) |*p, x| {
            const c = pixel.narrowed(pixel.get(image.format, row, x, image.palette));
            p.* = @as(u32, c[3]) << 24 | @as(u32, c[0]) << 16 | @as(u32, c[1]) << 8 | c[2];
            transparent = transparent or c[3] != 255;
        }
    }
    const bitstream = try vp8l_encode.encode(gpa, .{ .argb = argb, .width = width, .height = height }, options.mode);
    defer gpa.free(bitstream);

    const extended = options.icc != null or options.exif != null or options.xmp != null;
    // "WEBP", then each chunk.
    var size: u64 = 4 + chunkSize(bitstream);
    if (extended) size += 8 + 10;
    for ([_]?[]const u8{ options.icc, options.exif, options.xmp }) |beside| if (beside) |payload| {
        size += chunkSize(payload);
    };
    if (size > container.max_payload) return error.TooLarge;
    try writer.writeAll("RIFF");
    try writer.writeInt(u32, @intCast(size), .little);
    try writer.writeAll("WEBP");
    if (extended) {
        try writer.writeAll("VP8X");
        try writer.writeInt(u32, 10, .little);
        var flags: u32 = 0;
        if (options.icc != null) flags |= container.flag_icc;
        if (transparent) flags |= container.flag_alpha;
        if (options.exif != null) flags |= container.flag_exif;
        if (options.xmp != null) flags |= container.flag_xmp;
        try writer.writeInt(u32, flags, .little);
        try writer.writeInt(u24, @intCast(width - 1), .little);
        try writer.writeInt(u24, @intCast(height - 1), .little);
    }
    if (options.icc) |profile| try writeChunk(writer, "ICCP", profile);
    try writeChunk(writer, "VP8L", bitstream);
    if (options.exif) |block| try writeChunk(writer, "EXIF", block);
    if (options.xmp) |packet| try writeChunk(writer, "XMP ", packet);
}

/// A chunk's bytes in the file: its header, `payload`, and a byte where that
/// is odd.
fn chunkSize(payload: []const u8) u64 {
    return 8 + @as(u64, payload.len) + (payload.len & 1);
}

/// `payload` within what a chunk holds.
fn writeChunk(writer: *Io.Writer, tag: *const [4]u8, payload: []const u8) Io.Writer.Error!void {
    try writer.writeAll(tag);
    try writer.writeInt(u32, @intCast(payload.len), .little);
    try writer.writeAll(payload);
    if (payload.len & 1 != 0) try writer.writeByte(0);
}
