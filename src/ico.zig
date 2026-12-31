//! ICO, Windows's icons, both ways: a directory of up to 65535 pictures, each a
//! PNG or a bitmap with a mask after its colours ("Icons", Win32, and its
//! ICONDIR and BITMAPINFOHEADER).
//!
//! The file is read whole, held to `Limits.memory`: a directory may name its
//! pictures in any order. Its own numbers for a picture's size are what tell
//! them apart before one is read (`Decoder.pictures`); a picture's own header
//! is what it is decoded by. Each is decoded on its own, any number of times.
//!
//! A bitmap's mask makes the pixels it names clear. Where its colours are 32
//! bits and any has alpha, that is the alpha, and the mask is not looked at, as
//! Windows has it. A pixel that would turn over what is under it is clear.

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
const plain = @import("plain.zig");
const png = @import("png.zig");
const Dib = @import("bmp/Dib.zig");

/// The directory's own length, and each entry's.
const directory_len = 6;
const entry_len = 16;
/// The widest and the tallest an entry says, as a byte of zero.
const max_side: Image.Dimension = .literal(256);

const png_signature = "\x89PNG\r\n\x1a\n";

/// How often a picture's masking and conversion check their `io` for a cancel.
const band_rows = 64;

pub const DecodeOptions = plain.Options;

pub const InitError = error{
    /// The directory, or the header of the picture `info` is of, breaks its
    /// rules (the diagnostic names which).
    Invalid,
    OutOfMemory,
} || png.InitError || plain.InitError;

pub const ReadError = InitError || png.ReadError || plain.ReadError;

/// A picture as the directory lists it.
pub const Picture = struct {
    width: Image.Dimension,
    height: Image.Dimension,
    /// Bits a pixel, or none where the file does not say.
    bits: u16,
    /// Private: where its bytes lie in the file, within it.
    at: u32,
    len: u32,

    /// Whether `p` is larger than `q`, or as large and deeper.
    fn better(p: Picture, q: Picture) bool {
        const mine = p.area();
        const its = q.area();
        return if (mine == its) p.bits > q.bits else mine > its;
    }

    fn area(p: Picture) u64 {
        return p.width.widen(u64) * p.height.widen(u64);
    }
};

/// Private: a PNG picture's decoder with the reader it reads through, which it
/// points to.
pub const Header = struct { reader: Io.Reader, decoder: png.Decoder };

/// What `Decoder.info` gives, `reader` read no further than the best picture's own
/// header, and past the pictures before it. What it borrows is allocated from
/// `arena`, and freed with it.
pub fn info(arena: Allocator, reader: *Io.Reader, options: DecodeOptions) InitError!Info {
    var src: Source = .{ .in = reader, .diagnostic = options.diagnostic };
    var head: [directory_len]u8 = undefined;
    try src.take(&head);
    const len = directory_len + @as(usize, std.mem.readInt(u16, head[4..6], .little)) * entry_len;
    var budget: aegis.bounded.Budget(usize) = .init(options.limits.memory.raw());
    budget.consume(len) catch return src.fail(error.TooLarge, .limit, 4);
    const list = try arena.alloc(u8, len);
    @memcpy(list[0..directory_len], &head);
    try src.take(list[directory_len..]);
    // Where the file ends is not known.
    const pictures = try Decoder.directory(arena, &budget, list, std.math.maxInt(u64), options);
    const d: Decoder = .{ .gpa = arena, .options = options, .pictures = pictures, .best = Decoder.bestOf(pictures), .file = &.{}, .about = undefined, .header = null, .budget = budget };
    const p = pictures[d.best];
    try src.skip(p.at - src.offset);
    var buffer: [64]u8 = undefined;
    var own = reader.limited(.limited(p.len), &buffer);
    const start = own.interface.peek(png_signature.len) catch |err| switch (err) {
        error.EndOfStream => "",
        error.ReadFailed => return error.ReadFailed,
    };
    if (!std.mem.eql(u8, start, png_signature)) return d.bitmapInfo(&own.interface, p);
    const one = try d.open(&own.interface, p);
    return Decoder.pngInfo(&one);
}

/// Reads an ICO: the whole file and its directory at `init`, then any of its
/// pictures.
pub const Decoder = struct {
    gpa: Allocator,
    options: DecodeOptions,
    /// Every picture the file has, in its order.
    pictures: []const Picture,
    /// Which of them `info` and `decode` are of: the largest, and of those the
    /// deepest.
    best: usize,
    /// Private: the file, and what `info` gives, with the decoder it borrows
    /// its profile and its EXIF from where the picture is a PNG.
    file: []u8,
    about: Info,
    header: ?*Header,
    budget: aegis.bounded.Budget(usize),

    /// Read the file, its directory, and the best picture's header.
    pub fn init(gpa: Allocator, reader: *Io.Reader, options: DecodeOptions) InitError!Decoder {
        var budget: aegis.bounded.Budget(usize) = .init(options.limits.memory.raw());
        const file = reader.allocRemaining(gpa, .limited(options.limits.memory.raw())) catch |err| return switch (err) {
            error.StreamTooLong => fail(options, error.TooLarge, .limit, 0),
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed => error.ReadFailed,
        };
        errdefer gpa.free(file);
        budget.consume(file.len) catch return fail(options, error.TooLarge, .limit, 0);
        const pictures = try directory(gpa, &budget, file, file.len, options);
        errdefer gpa.free(pictures);
        var d: Decoder = .{ .gpa = gpa, .options = options, .pictures = pictures, .best = bestOf(pictures), .file = file, .about = undefined, .header = null, .budget = budget };
        try d.readHeader();
        return d;
    }

    fn fail(options: DecodeOptions, err: anytype, reason: Diagnostic.Reason, at: u64) @TypeOf(err) {
        if (options.diagnostic) |p| p.* = .{ .offset = .fromRaw(at), .reason = reason };
        return err;
    }

    /// The directory's entries, each held to the file's `length`; `file` has the
    /// directory at least.
    fn directory(gpa: Allocator, budget: *aegis.bounded.Budget(usize), file: []const u8, length: u64, options: DecodeOptions) InitError![]Picture {
        if (file.len < directory_len) return fail(options, error.Truncated, .truncated, file.len);
        // Two bytes of nothing, then 1 for an icon; 2 is a cursor.
        if (!std.mem.eql(u8, file[0..4], "\x00\x00\x01\x00")) return fail(options, error.Invalid, .signature, 0);
        const count = std.mem.readInt(u16, file[4..6], .little);
        if (count == 0) return fail(options, error.Invalid, .ico_directory, 4);
        if (aegis.units.Count(Limits.Frame, u32).fromRaw(count).compare(options.limits.frames) == .gt) return fail(options, error.TooLarge, .limit, 4);
        const after = directory_len + @as(usize, count) * entry_len;
        if (file.len < after) return fail(options, error.Truncated, .truncated, file.len);
        budget.consume(@as(usize, count) * @sizeOf(Picture)) catch return fail(options, error.TooLarge, .limit, 4);
        const pictures = try gpa.alloc(Picture, count);
        errdefer gpa.free(pictures);
        for (pictures, 0..) |*p, i| {
            const at = directory_len + i * entry_len;
            const e = file[at..][0..entry_len];
            p.* = .{
                .width = sideOf(e[0]),
                .height = sideOf(e[1]),
                .bits = std.mem.readInt(u16, e[6..8], .little),
                .len = std.mem.readInt(u32, e[8..12], .little),
                .at = std.mem.readInt(u32, e[12..16], .little),
            };
            if (p.len == 0 or p.at < after) return fail(options, error.Invalid, .ico_directory, at);
            if (@as(u64, p.at) + p.len > length) return fail(options, error.Truncated, .truncated, at);
        }
        return pictures;
    }

    fn bestOf(pictures: []const Picture) usize {
        var best: usize = 0;
        for (pictures, 0..) |p, i| {
            if (p.better(pictures[best])) best = i;
        }
        return best;
    }

    fn sideOf(b: u8) Image.Dimension {
        return Image.Dimension.init(b) catch max_side;
    }

    fn bytes(d: *const Decoder, p: Picture) []const u8 {
        return d.file[p.at..][0..p.len];
    }

    fn isPng(d: *const Decoder, p: Picture) bool {
        return std.mem.startsWith(u8, d.bytes(p), png_signature);
    }

    /// What `info` gives, from the best picture's own header.
    fn readHeader(d: *Decoder) InitError!void {
        const p = d.pictures[d.best];
        if (!d.isPng(p)) {
            var reader: Io.Reader = .fixed(d.bytes(p));
            d.about = try d.bitmapInfo(&reader, p);
            return;
        }
        d.budget.consume(@sizeOf(Header)) catch return fail(d.options, error.TooLarge, .limit, p.at);
        const header = try d.gpa.create(Header);
        errdefer d.gpa.destroy(header);
        header.reader = .fixed(d.bytes(p));
        const room = d.budget.remaining();
        header.decoder = try d.open(&header.reader, p);
        errdefer header.decoder.deinit();
        // What it keeps is this decoder's too.
        d.budget.consume(room - header.decoder.budget.remaining()) catch aegis.assert.never("it had no more than what remained");
        d.about = pngInfo(&header.decoder);
        d.header = header;
    }

    fn pngInfo(one: *const png.Decoder) Info {
        var about = one.info();
        about.format = .ico;
        // An icon's picture is a still, whatever its PNG has after it.
        about.frames = null;
        about.loops = null;
        return about;
    }

    fn bitmapInfo(d: *const Decoder, reader: *Io.Reader, p: Picture) InitError!Info {
        var src = d.source(reader, p);
        const dib: Dib = try .icon(&src);
        const header = dib.header();
        try plain.admit(&src, header, d.options.limits);
        return .{ .format = .ico, .width = header.width, .height = header.height, .native = .rgba8, .colour = header.colour, .density = header.density };
    }

    fn source(d: *const Decoder, reader: *Io.Reader, p: Picture) Source {
        return .{ .in = reader, .diagnostic = d.options.diagnostic, .offset = p.at };
    }

    /// The PNG `p` is, its header read, within what memory remains.
    fn open(d: *const Decoder, reader: *Io.Reader, p: Picture) png.InitError!png.Decoder {
        var limits = d.options.limits;
        limits.memory = .fromRaw(d.budget.remaining());
        return png.Decoder.init(d.gpa, reader, .{ .limits = limits, .diagnostic = d.options.diagnostic }) catch |err| {
            d.shift(err, p);
            return err;
        };
    }

    /// A PNG's refusal is placed from its own start: placed from the file's.
    fn shift(d: *const Decoder, err: anyerror, p: Picture) void {
        const diagnostic = d.options.diagnostic orelse return;
        const own = diagnostic.offset.raw();
        switch (err) {
            // These say nothing of the bytes, and set nothing.
            error.OutOfMemory, error.Canceled, error.ReadFailed => {},
            else => diagnostic.offset = .fromRaw(own +| p.at),
        }
    }

    /// The best picture's, by its own header.
    pub fn info(d: *const Decoder) Info {
        return d.about;
    }

    /// The best picture in `want`, as `decodePicture` gives it.
    pub fn decode(d: *Decoder, io: Io, want: pixel.PixelFormat) ReadError!Image {
        return d.decodePicture(io, d.best, want);
    }

    /// Picture `index` of `pictures` in `want`, allocated from the decoder's
    /// allocator; `io` is checked for a cancel once per band of rows. It is held
    /// to `Limits` while it is made, the file and what `info` borrows counted,
    /// and is the caller's after. `indexed8` is given of a PNG that has a
    /// palette alone.
    pub fn decodePicture(d: *Decoder, io: Io, index: usize, want: pixel.PixelFormat) ReadError!Image {
        aegis.assert.invariant(index < d.pictures.len, "a picture is one of those the file has");
        const p = d.pictures[index];
        var reader: Io.Reader = .fixed(d.bytes(p));
        if (!d.isPng(p)) return d.decodeBitmap(io, &reader, p, want);
        var one = try d.open(&reader, p);
        defer one.deinit();
        return one.decode(io, want) catch |err| {
            // Another format may be asked for: no refusal of the bytes.
            if (err != error.Unsupported or want != .indexed8) d.shift(err, p);
            return err;
        };
    }

    fn decodeBitmap(d: *Decoder, io: Io, reader: *Io.Reader, p: Picture, want: pixel.PixelFormat) ReadError!Image {
        if (want == .indexed8) return error.Unsupported;
        var src = d.source(reader, p);
        var dib: Dib = try .icon(&src);
        try plain.admit(&src, dib.header(), d.options.limits);
        var image = try plain.read(Dib, d.gpa, io, &d.budget, &src, &dib, .rgba8);
        var kept = false;
        defer if (!kept) image.deinit();
        if (!dib.header().native.hasAlpha() or !try anyAlpha(io, image.view())) try mask(io, &src, image.mutable(), dib.header().bottom_up);
        if (want == .rgba8) {
            kept = true;
            return image;
        }
        // Both images at once.
        var held = d.budget.reserve(image.pixels.len) catch return src.fail(error.TooLarge, .limit, p.at);
        defer held.release();
        const stride = want.rowBytes(image.width.raw());
        const size = stride.mul(image.height.raw()) catch return src.fail(error.TooLarge, .limit, p.at);
        var held_out = d.budget.reserve(size.raw()) catch return src.fail(error.TooLarge, .limit, p.at);
        defer held_out.release();
        const pixels = try d.gpa.alloc(u8, size.raw());
        errdefer d.gpa.free(pixels);
        var out: Image = .{ .gpa = d.gpa, .width = image.width, .height = image.height, .format = want, .stride = stride, .pixels = pixels };
        for (0..image.height.raw()) |y| {
            if (y % band_rows == 0) try io.checkCancel();
            pixel.convertRow(want, out.mutable().row(y), .rgba8, image.view().row(y), image.width.raw(), null);
        }
        return out;
    }

    pub fn deinit(d: *Decoder) void {
        if (d.header) |header| {
            header.decoder.deinit();
            d.gpa.destroy(header);
        }
        d.gpa.free(d.pictures);
        d.gpa.free(d.file);
        d.* = undefined;
    }
};

/// Whether any pixel of an RGBA image has alpha.
fn anyAlpha(io: Io, image: Image.View) Io.Cancelable!bool {
    for (0..image.height.raw()) |y| {
        if (y % band_rows == 0) try io.checkCancel();
        if (pixel.anyAlpha(image.format, image.row(y))) return true;
    }
    return false;
}

/// The mask after a bitmap's colours, a bit a pixel in rows as theirs are: every
/// pixel opaque, but clear where its bit is set.
fn mask(io: Io, src: *Source, image: Image.Mutable, bottom_up: bool) ReadError!void {
    const width = image.width.widen(usize);
    const height = image.height.widen(usize);
    const padding = Dib.rowBytes(image.width, 1) - (width + 7) / 8;
    for (0..height) |i| {
        if (i % band_rows == 0) try io.checkCancel();
        const row = image.row(if (bottom_up) height - 1 - i else i);
        var eight: u8 = 0;
        for (0..width) |x| {
            if (x % 8 == 0) eight = try src.byte();
            const p = row[x * 4 ..][0..4];
            if (eight & 0x80 != 0) p.* = @splat(0) else p[3] = 255;
            eight <<= 1;
        }
        try src.skip(padding);
    }
}

pub const EncodeError = error{
    OutOfMemory,
    WriteFailed,
    /// A picture wider or taller than 256 pixels, more pictures than 65535, or a
    /// file longer than the 2^32 - 1 bytes its directory can say.
    TooLarge,
    /// An icon of no picture.
    NoPictures,
};

/// Write `pictures` as an ICO, each a PNG in 32-bit RGBA, in their order: one
/// for every size the icon is shown at. 16-bit samples are narrowed to 8.
pub fn encode(gpa: Allocator, writer: *Io.Writer, pictures: []const Image.View) EncodeError!void {
    if (pictures.len == 0) return error.NoPictures;
    const count = std.math.cast(u16, pictures.len) orelse return error.TooLarge;
    for (pictures) |p| {
        if (p.width.compare(max_side) == .gt or p.height.compare(max_side) == .gt) return error.TooLarge;
    }
    // The directory comes first and has every length, so the PNGs are made
    // before a byte is written.
    var files: Io.Writer.Allocating = .init(gpa);
    defer files.deinit();
    const ends = try gpa.alloc(usize, count);
    defer gpa.free(ends);
    for (pictures, ends) |p, *end| {
        try writePicture(gpa, &files.writer, p);
        end.* = files.written().len;
    }
    const after = directory_len + @as(u64, count) * entry_len;
    if (std.math.cast(u32, after + files.written().len) == null) return error.TooLarge;

    for ([_]u16{ 0, 1, count }) |v| try writer.writeInt(u16, v, .little);
    var start: usize = 0;
    for (pictures, ends) |p, end| {
        // 256 as zero; no colours listed.
        try writer.writeAll(&.{ @truncate(p.width.raw()), @truncate(p.height.raw()), 0, 0 });
        // One plane, of 32 bits.
        for ([_]u16{ 1, 32 }) |v| try writer.writeInt(u16, v, .little);
        for ([_]u64{ end - start, after + start }) |v| try writer.writeInt(u32, @intCast(v), .little);
        start = end;
    }
    try writer.writeAll(files.written());
}

/// A picture as a PNG in RGBA, whatever its pixels would do with less: an
/// icon's are all of 32 bits.
fn writePicture(gpa: Allocator, writer: *Io.Writer, image: Image.View) error{OutOfMemory}!void {
    const width = image.width.raw();
    const stride = pixel.PixelFormat.rowBytes(.rgba8, width);
    const size = stride.mul(image.height.raw()) catch aegis.assert.never("256 by 256 pixels fit a usize");
    const pixels = try gpa.alloc(u8, size.raw());
    defer gpa.free(pixels);
    const rgba: Image.Mutable = .{ .width = image.width, .height = image.height, .format = .rgba8, .stride = stride, .pixels = pixels };
    for (0..image.height.raw()) |y| pixel.convertRow(.rgba8, rgba.row(y), image.format, image.row(y), width, image.palette);
    png.encode(gpa, writer, rgba.view(), .{ .reduce = false }) catch |err| return switch (err) {
        // The writer is memory, which fails for want of it alone.
        error.OutOfMemory, error.WriteFailed => error.OutOfMemory,
        error.UnsupportedProfile, error.UnsupportedDensity, error.UnsupportedExif, error.UnsupportedXmp, error.UnsupportedText => aegis.assert.never("a picture is written with none of them"),
    };
}
