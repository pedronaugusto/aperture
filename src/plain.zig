//! The decoder of the plain formats (BMP, TGA, QOI, PNM): a header, then rows,
//! each decoded from the bytes after the last. A format gives its codec; the
//! limits, the cancel points, the order of the rows, the conversion and what a
//! second call gets are here, once.
//!
//! A codec has
//!
//! - `format`, an `Info.Format`;
//! - `init(src: *Source) CodecError!Codec`: reads up to the first row;
//! - `header() Header`;
//! - `palette() []const [4]u8`: an `indexed8` image's, at most 256;
//! - `row(src: *Source, stored: []u8, out: []u8) RowError!void`: the next row in
//!   the native format, `stored` being `Header.stored` bytes of its own to
//!   read one into;
//! - `end(src: *Source) RowError!void`: what follows the last row.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const pixel = @import("pixel.zig");
const Image = @import("Image.zig");
const Info = @import("Info.zig");
const Limits = @import("Limits.zig");
const Diagnostic = @import("Diagnostic.zig");
const Source = @import("Source.zig");

pub const Options = struct {
    limits: Limits = .{},
    diagnostic: ?*Diagnostic = null,
};

/// What reading a codec's header can fail with.
pub const CodecError = error{ Invalid, Unsupported, Truncated, ReadFailed };
/// What reading a row can fail with.
pub const RowError = error{ Invalid, Truncated, ReadFailed };

pub const InitError = error{
    /// Not the format, or a header that breaks its rules (the diagnostic
    /// names which).
    Invalid,
    /// A form of the format aperture does not read (the diagnostic names
    /// which).
    Unsupported,
    /// The image passes `Limits`.
    TooLarge,
    Truncated,
    ReadFailed,
};

pub const ReadError = error{
    /// The rows break the format's rules.
    Invalid,
    Truncated,
    /// The image passes `Limits.memory`.
    TooLarge,
    ReadFailed,
    OutOfMemory,
    /// `indexed8` asked for, and the image has no palette.
    Unsupported,
    /// The call's `io` was canceled: a decode checks once per band of rows,
    /// and stops there.
    Canceled,
};

/// What a codec's header comes to.
pub const Header = struct {
    width: Image.Dimension,
    height: Image.Dimension,
    /// The format `row` writes.
    native: pixel.PixelFormat,
    /// Where the file has the image's size, for a refusal of it.
    at: u64,
    /// The first row stored is the image's last.
    bottom_up: bool = false,
    /// The bytes a stored row takes, where the codec reads one whole. At most
    /// a few to a pixel, so a `usize` holds them.
    stored: usize = 0,
    /// Alpha that is zero in every pixel is none, and the image opaque. Of a
    /// `native` with alpha.
    zero_alpha_is_none: bool = false,
    colour: Info.Colour = .{},
    density: ?Info.Density = null,

    /// Which of the image's rows the `i`th stored is.
    fn place(h: Header, i: usize) usize {
        return if (h.bottom_up) h.height.widen(usize) - 1 - i else i;
    }
};

/// How often a decode checks its `io` for a cancel.
const band_rows = 64;

/// A side of `n` pixels, which the file gives at byte `at`.
pub fn side(src: *const Source, n: u64, at: u64) error{Invalid}!Image.Dimension {
    const narrow = std.math.cast(u32, n) orelse return src.fail(error.Invalid, .dimensions, at);
    return Image.Dimension.init(narrow) catch return src.fail(error.Invalid, .dimensions, at);
}

/// Refuses an image of more pixels than `limits` allows.
pub fn admit(src: *const Source, header: Header, limits: Limits) error{TooLarge}!void {
    const pixels = aegis.units.Count(Limits.Pixel, u64).fromRaw(header.width.raw()).mul(header.height.raw()) catch aegis.assert.never("2^24 by 2^24 pixels fit a u64");
    if (pixels.compare(limits.pixels) == .gt) return src.fail(error.TooLarge, .limit, header.at);
}

/// The rows `codec` reads from `src`, as an image in `want` allocated from
/// `gpa`: held to `budget` while it is made, and the caller's after. Nothing
/// is read before everything is allocated.
pub fn read(comptime Codec: type, gpa: Allocator, io: Io, budget: *aegis.bounded.Budget(usize), src: *Source, codec: *Codec, want: pixel.PixelFormat) ReadError!Image {
    const header = codec.header();
    if (want == .indexed8 and header.native != .indexed8) return error.Unsupported;
    const width = header.width.raw();
    const height = header.height.raw();
    const stride = want.rowBytes(width);
    const size = stride.mul(height) catch return src.fail(error.TooLarge, .limit, header.at);
    var held = budget.reserve(size.raw()) catch return src.fail(error.TooLarge, .limit, header.at);
    defer held.release();
    // Rows of the native format go straight into the image; of another,
    // through one of their own.
    const direct = want == header.native;
    const native_len = if (direct) 0 else header.native.rowBytes(width).raw();
    const scratch_len = header.stored + native_len;
    var held_rows = budget.reserve(scratch_len) catch return src.fail(error.TooLarge, .limit, header.at);
    defer held_rows.release();

    const pixels = try gpa.alloc(u8, size.raw());
    errdefer gpa.free(pixels);
    const palette: ?[]const [4]u8 = if (header.native == .indexed8) codec.palette() else null;
    const own_palette: ?[]const [4]u8 = if (want == .indexed8) try gpa.dupe([4]u8, codec.palette()) else null;
    errdefer if (own_palette) |p| gpa.free(p);
    const scratch = try gpa.alloc(u8, scratch_len);
    defer gpa.free(scratch);

    var image: Image = .{ .gpa = gpa, .width = header.width, .height = header.height, .format = want, .stride = stride, .pixels = pixels, .palette = own_palette };
    const out = image.mutable();
    // Until a row has alpha, each is made opaque; the first that has some
    // makes those before it clear, as they were stored.
    var has_alpha = !header.zero_alpha_is_none;
    for (0..height) |i| {
        if (i % band_rows == 0) try io.checkCancel();
        const dst = out.row(header.place(i));
        const native = if (direct) dst else scratch[header.stored..];
        try codec.row(src, scratch[0..header.stored], native);
        if (!has_alpha) {
            has_alpha = pixel.anyAlpha(header.native, native);
            if (!has_alpha) pixel.makeOpaque(header.native, native) else for (0..i) |before| {
                if (before % band_rows == 0) try io.checkCancel();
                pixel.makeClear(want, out.row(header.place(before)));
            }
        }
        if (!direct) pixel.convertRow(want, dst, header.native, native, width, palette);
    }
    try codec.end(src);
    return image;
}

/// An `indexed8` image's colours for a file that lists them, in `all`: its
/// palette, as far as an index reaches, and opaque black for every index its
/// pixels have past it, as one reads. At least one.
pub fn colours(image: Image.View, all: *[256][4]u8) []const [4]u8 {
    const palette = image.palette orelse aegis.assert.never("an indexed view carries its palette");
    const given = @min(palette.len, all.len);
    all.* = @splat(.{ 0, 0, 0, 255 });
    @memcpy(all[0..given], palette[0..given]);
    var count: usize = @max(given, 1);
    for (0..image.height.raw()) |y| count = @max(count, @as(usize, std.mem.max(u8, image.row(y))) + 1);
    return all[0..count];
}

/// The decoder of `Codec`'s format.
pub fn Decoder(comptime Codec: type) type {
    return struct {
        gpa: Allocator,
        options: Options,
        /// Private: the input, and what of it the header has said.
        src: Source,
        codec: Codec,
        /// Private: what a later `decode` gives, the pixels read or lost.
        stopped: ?ReadError = null,
        budget: aegis.bounded.Budget(usize),

        const Self = @This();

        /// Read the header and what stands before the first row. Allocates
        /// nothing.
        pub fn init(gpa: Allocator, reader: *Io.Reader, options: Options) InitError!Self {
            var src: Source = .{ .in = reader, .diagnostic = options.diagnostic };
            const codec: Codec = try .init(&src);
            try admit(&src, codec.header(), options.limits);
            return .{ .gpa = gpa, .options = options, .src = src, .codec = codec, .budget = .init(options.limits.memory.raw()) };
        }

        pub fn info(d: *const Self) Info {
            const header = d.codec.header();
            return .{
                .format = Codec.format,
                .width = header.width,
                .height = header.height,
                .native = header.native,
                .colour = header.colour,
                .density = header.density,
            };
        }

        /// The whole image in `want`, allocated from the decoder's allocator;
        /// `io` is checked for a cancel once per band of rows. The pixels are
        /// read from the input once: after an error in them (a cancel too), a
        /// later call gives that error, and after they were given,
        /// `Truncated`, the input holding no more of them. The image is held
        /// to `Limits.memory` while it is made, and is the caller's after.
        pub fn decode(d: *Self, io: Io, want: pixel.PixelFormat) ReadError!Image {
            if (d.stopped) |err| return err;
            const from = d.src.offset;
            const image = read(Codec, d.gpa, io, &d.budget, &d.src, &d.codec, want) catch |err| {
                switch (err) {
                    // Refused before a byte was read: another format, or more
                    // memory, may do.
                    error.TooLarge, error.OutOfMemory, error.Unsupported => {},
                    error.Canceled => if (d.src.offset != from) {
                        d.stopped = err;
                    },
                    error.Invalid, error.Truncated, error.ReadFailed => d.stopped = err,
                }
                return err;
            };
            d.stopped = error.Truncated;
            return image;
        }

        pub fn deinit(d: *Self) void {
            d.* = undefined;
        }
    };
}
