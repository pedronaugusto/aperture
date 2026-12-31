//! TIFF written: little-endian, strips of about 64 KiB, each page's directory
//! before its pixels. A page says where the next one's directory lies, so one is
//! held, packed, until it is known whether there is a next.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const warp = @import("warp");
const pixel = @import("../pixel.zig");
const plain = @import("../plain.zig");
const icc = @import("../icc.zig");
const Image = @import("../Image.zig");
const FloatImage = @import("../FloatImage.zig");
const Info = @import("../Info.zig");

pub const Compression = enum {
    none,
    packbits,
    lzw,
    deflate,
};

/// Of a page: each has its own.
pub const Options = struct {
    /// Without loss, every one. LZW is the one the most programs read.
    compression: Compression = .deflate,
    /// Pack what each sample differs from the one before it, under LZW and
    /// Deflate: smaller for all but drawings of few colours. Of a palette's
    /// indices never.
    predictor: bool = true,
    density: ?Info.Density = null,
    /// The ICC profile of the pixels, as `Info.icc` gives a file's. The page's
    /// colour space is the image's own then.
    icc: ?[]const u8 = null,
    /// The XMP packet, as `Info.xmp` gives a file's.
    xmp: ?[]const u8 = null,
};

pub const PageError = error{
    WriteFailed,
    OutOfMemory,
    /// The file passes the 4 GiB a TIFF's offsets reach.
    TooLarge,
    /// `icc` is no whole ICC profile, or not one of the pixels' colour space.
    UnsupportedProfile,
};

pub const FinishError = error{
    WriteFailed,
    /// `finish` before any page.
    NoPages,
};

pub const EncodeError = PageError;

/// About how many bytes of pixels a strip holds.
const strip_bytes = 1 << 16;

/// Writes `image` as a TIFF of one page: an opaque `indexed8` image with its
/// palette, else gray or RGB in 8 bits or 16, with alpha where a pixel is not
/// opaque, multiplied where the format is.
pub fn encode(gpa: Allocator, writer: *Io.Writer, image: Image.View, options: Options) EncodeError!void {
    var e: Encoder = .init(gpa, writer);
    defer e.deinit();
    try e.addPage(image, options);
    e.finish() catch |err| return alone(err);
}

/// Writes `image` as a TIFF of one page of floats, 16 bits each or 32 as its
/// format is, with alpha where a pixel is not opaque.
pub fn encodeFloat(gpa: Allocator, writer: *Io.Writer, image: FloatImage.View, options: Options) EncodeError!void {
    var e: Encoder = .init(gpa, writer);
    defer e.deinit();
    try e.addFloatPage(image, options);
    e.finish() catch |err| return alone(err);
}

fn alone(err: FinishError) error{WriteFailed} {
    return switch (err) {
        error.WriteFailed => error.WriteFailed,
        error.NoPages => aegis.assert.never("the one page was added"),
    };
}

/// A TIFF of any number of pages, of any sizes and formats.
pub const Encoder = struct {
    gpa: Allocator,
    writer: *Io.Writer,
    /// Private: the last page, packed; where it lies in the file, and where in it
    /// the next one's place is to stand.
    held: []u8 = &.{},
    at: u32 = header_len,
    link: usize = 0,

    const header_len = 8;

    pub fn init(gpa: Allocator, writer: *Io.Writer) Encoder {
        return .{ .gpa = gpa, .writer = writer };
    }

    pub fn deinit(e: *Encoder) void {
        e.gpa.free(e.held);
        e.* = undefined;
    }

    /// The next page, as `encode` writes one. A call that fails for the page adds
    /// nothing.
    pub fn addPage(e: *Encoder, image: Image.View, options: Options) PageError!void {
        if (options.icc) |profile| if (!icc.suits(profile, image.format)) return error.UnsupportedProfile;
        try e.add(.{ .image = .{ .image = image, .to = storedAs(image) } }, options);
    }

    /// The next page, as `encodeFloat` writes one.
    pub fn addFloatPage(e: *Encoder, image: FloatImage.View, options: Options) PageError!void {
        if (options.icc) |profile| if (!icc.suits(profile, .rgb8)) return error.UnsupportedProfile;
        var alpha = false;
        for (0..image.height.raw()) |y| for (0..image.width.raw()) |x| {
            alpha = alpha or image.get(x, y)[3] != 1;
        };
        try e.add(.{ .light = .{ .image = image, .alpha = alpha } }, options);
    }

    /// Write what is left of the file.
    pub fn finish(e: *Encoder) FinishError!void {
        if (e.held.len == 0) return error.NoPages;
        try e.release(0);
    }

    fn add(e: *Encoder, source: Source, options: Options) PageError!void {
        // The held one ends where this begins, on an even byte.
        const at = if (e.held.len == 0) e.at else std.math.cast(u32, @as(u64, e.at) + e.held.len) orelse return error.TooLarge;
        const page, const link = try written(e.gpa, source, options, at);
        errdefer e.gpa.free(page);
        if (e.held.len > 0) try e.release(at);
        e.gpa.free(e.held);
        e.held = page;
        e.link = link;
        e.at = at;
    }

    /// Writes the held page, the next at `next`.
    fn release(e: *Encoder, next: u32) error{WriteFailed}!void {
        if (e.at == header_len) try e.writer.writeAll("II\x2a\x00\x08\x00\x00\x00");
        std.mem.writeInt(u32, e.held[e.link..][0..4], next, .little);
        try e.writer.writeAll(e.held);
    }
};

/// Where a page's rows come from.
const Source = union(enum) {
    image: struct { image: Image.View, to: pixel.PixelFormat },
    light: struct { image: FloatImage.View, alpha: bool },

    fn size(s: Source) [2]u32 {
        return switch (s) {
            inline else => |v| .{ v.image.width.raw(), v.image.height.raw() },
        };
    }

    fn samples(s: Source) u8 {
        return switch (s) {
            .light => |v| if (v.alpha) 4 else 3,
            .image => |v| switch (v.to) {
                .gray8, .gray16, .indexed8 => 1,
                .graya8, .graya16 => 2,
                .rgb8, .rgb16 => 3,
                .rgba8, .rgba16, .rgba8_premultiplied => 4,
                .bgra8, .bgra8_premultiplied => aegis.assert.never("stored with red first (storedAs)"),
            },
        };
    }

    /// The bytes of a sample.
    fn width(s: Source) u8 {
        return switch (s) {
            .light => |v| switch (v.image.format) {
                .rgba16f => 2,
                .rgba32f => 4,
            },
            .image => |v| if (v.to.wide()) 2 else 1,
        };
    }

    /// Row `y` as it is stored.
    fn row(s: Source, y: usize, out: []u8) void {
        switch (s) {
            .image => |v| pixel.convertRow(v.to, out, v.image.format, v.image.row(y), v.image.width.raw(), v.image.palette),
            .light => |v| {
                const n = s.samples();
                for (0..v.image.width.raw()) |x| for (v.image.get(x, y)[0..n], 0..) |f, c| {
                    const i = (x * n) + c;
                    switch (v.image.format) {
                        .rgba16f => std.mem.writeInt(u16, out[2 * i ..][0..2], @bitCast(@as(f16, @floatCast(f))), .little),
                        .rgba32f => std.mem.writeInt(u32, out[4 * i ..][0..4], @bitCast(f), .little),
                    }
                };
            },
        }
    }
};

/// The format `image`'s pixels are stored in.
fn storedAs(image: Image.View) pixel.PixelFormat {
    const alpha = image.hasAlpha();
    return switch (image.format) {
        .indexed8 => if (alpha) .rgba8 else .indexed8,
        .graya8 => if (alpha) .graya8 else .gray8,
        .graya16 => if (alpha) .graya16 else .gray16,
        .rgba8, .bgra8 => if (alpha) .rgba8 else .rgb8,
        .rgba16 => if (alpha) .rgba16 else .rgb16,
        .rgba8_premultiplied, .bgra8_premultiplied => if (alpha) .rgba8_premultiplied else .rgb8,
        .gray8, .gray16, .rgb8, .rgb16 => image.format,
    };
}

const Kind = enum(u16) {
    byte = 1,
    short = 3,
    long = 4,
    rational = 5,
    raw = 7,

    fn size(k: Kind) usize {
        return switch (k) {
            .byte, .raw => 1,
            .short => 2,
            .long => 4,
            .rational => 8,
        };
    }
};

/// A directory's fields, given in the order of their tags.
const Fields = struct {
    const Entry = struct {
        tag: u16,
        kind: Kind,
        count: u32,
        /// The value, or where it lies among those beside the directory.
        value: u32,
        beside: bool,
    };

    entries: [18]Entry = undefined,
    len: usize = 0,
    /// The values past four bytes, each on an even byte.
    values: Io.Writer.Allocating,

    fn put(f: *Fields, tag: u16, kind: Kind, value: u32) void {
        f.entries[f.len] = .{ .tag = tag, .kind = kind, .count = 1, .value = value, .beside = false };
        f.len += 1;
    }

    /// `bytes`, the values of a field as the file has them.
    fn putMany(f: *Fields, tag: u16, kind: Kind, bytes: []const u8) error{ OutOfMemory, TooLarge }!void {
        const count = std.math.cast(u32, bytes.len / kind.size()) orelse return error.TooLarge;
        var entry: Entry = .{ .tag = tag, .kind = kind, .count = count, .value = 0, .beside = bytes.len > 4 };
        if (entry.beside) {
            entry.value = std.math.cast(u32, f.values.written().len) orelse return error.TooLarge;
            f.values.writer.writeAll(bytes) catch return error.OutOfMemory;
            f.values.writer.splatByteAll(0, bytes.len % 2) catch return error.OutOfMemory;
        } else {
            var four: [4]u8 = @splat(0);
            @memcpy(four[0..bytes.len], bytes);
            entry.value = std.mem.readInt(u32, &four, .little);
        }
        f.entries[f.len] = entry;
        f.len += 1;
    }

    /// One value of 16 bits for each of `n` samples.
    fn putShorts(f: *Fields, tag: u16, value: u8, n: usize) error{ OutOfMemory, TooLarge }!void {
        var bytes: [8]u8 = @splat(0);
        for (0..n) |i| bytes[2 * i] = value;
        try f.putMany(tag, .short, bytes[0 .. 2 * n]);
    }
};

/// The page at `at` in the file, an even number of bytes, and where in it the
/// next one's place stands.
fn written(gpa: Allocator, source: Source, options: Options, at: u32) error{ OutOfMemory, TooLarge }!struct { []u8, usize } {
    const width, const height = source.size();
    const samples = source.samples();
    const row_bytes = std.math.mul(usize, @as(usize, width) * samples, source.width()) catch return error.TooLarge;
    const rows: u32 = @intCast(@min(@max(strip_bytes / row_bytes, 1), height));

    var strips: Io.Writer.Allocating = .init(gpa);
    defer strips.deinit();
    const count = std.math.divCeil(u32, height, rows) catch aegis.assert.never("a strip has a row at least");
    // Where each begins among them, and its length.
    const places = try gpa.alloc(u8, @as(usize, count) * 8);
    defer gpa.free(places);
    const offsets, const lengths = .{ places[0 .. places.len / 2], places[places.len / 2 ..] };
    var packer: Packer = try .init(gpa, source, options, .{ .row_bytes = row_bytes, .rows = rows });
    defer packer.deinit();
    for (0..count) |i| {
        const from = strips.written().len;
        const top = i * rows;
        const bytes = try packer.strip(source, top, @min(rows, height - top));
        strips.writer.writeAll(bytes) catch return error.OutOfMemory;
        std.mem.writeInt(u32, offsets[4 * i ..][0..4], std.math.cast(u32, from) orelse return error.TooLarge, .little);
        std.mem.writeInt(u32, lengths[4 * i ..][0..4], std.math.cast(u32, bytes.len) orelse return error.TooLarge, .little);
    }

    var f: Fields = .{ .values = .init(gpa) };
    defer f.values.deinit();
    try describe(&f, source, options, .{ .rows = rows, .places = places, .predictor = packer.predictor });
    // The number of fields, themselves, where the next page is; then their values,
    // and the strips.
    const link = 2 + (12 * f.len);
    const values_at = link + 4;
    const strips_at = values_at + f.values.written().len;
    const len = std.math.add(usize, strips_at, strips.written().len) catch return error.TooLarge;
    const whole = len + (len % 2);
    if (std.math.maxInt(u32) - at < whole) return error.TooLarge;
    const page = try gpa.alloc(u8, whole);
    @memset(page[len..], 0);
    std.mem.writeInt(u16, page[0..2], @intCast(f.len), .little);
    for (f.entries[0..f.len], 0..) |*entry, i| {
        const to = page[2 + (12 * i) ..][0..12];
        std.mem.writeInt(u16, to[0..2], entry.tag, .little);
        std.mem.writeInt(u16, to[2..4], @backingInt(entry.kind), .little);
        std.mem.writeInt(u32, to[4..8], entry.count, .little);
        const first: u32 = @intCast(at + strips_at);
        const value = if (entry.beside) at + @as(u32, @intCast(values_at)) + entry.value else if (entry.tag == strip_offsets) first else entry.value;
        std.mem.writeInt(u32, to[8..12], value, .little);
        // The strips' places are the file's.
        if (entry.beside and entry.tag == strip_offsets) {
            const values = f.values.written()[entry.value..][0 .. 4 * @as(usize, count)];
            for (0..count) |k| {
                const own = values[4 * k ..][0..4];
                std.mem.writeInt(u32, own, first + std.mem.readInt(u32, own, .little), .little);
            }
        }
    }
    @memset(page[link..][0..4], 0);
    @memcpy(page[values_at..strips_at], f.values.written());
    @memcpy(page[strips_at..len], strips.written());
    return .{ page, link };
}

const strip_offsets = 273;

const Strips = struct { rows: u32, places: []const u8, predictor: u8 };

fn describe(f: *Fields, source: Source, options: Options, strips: Strips) error{ OutOfMemory, TooLarge }!void {
    const width, const height = source.size();
    const samples = source.samples();
    f.put(256, .long, width);
    f.put(257, .long, height);
    try f.putShorts(258, source.width() * 8, samples);
    f.put(259, .short, switch (options.compression) {
        .none => 1,
        .lzw => 5,
        .deflate => 8,
        .packbits => 32773,
    });
    const mapped = source == .image and source.image.to == .indexed8;
    // A palette, RGB, or gray with 0 black.
    f.put(262, .short, if (mapped) 3 else if (samples >= 3) 2 else 1);
    try f.putMany(strip_offsets, .long, strips.places[0 .. strips.places.len / 2]);
    f.put(277, .short, samples);
    f.put(278, .long, strips.rows);
    try f.putMany(279, .long, strips.places[strips.places.len / 2 ..]);
    if (options.density) |d| {
        // To the metre is to the centimetre, over 100.
        const below: u32 = if (d.unit == .metre) 100 else 1;
        for ([_]u16{ 282, 283 }, [_]Info.Density.Count{ d.x, d.y }) |tag, n| {
            var bytes: [8]u8 = undefined;
            std.mem.writeInt(u32, bytes[0..4], n.raw(), .little);
            std.mem.writeInt(u32, bytes[4..8], below, .little);
            try f.putMany(tag, .rational, &bytes);
        }
        f.put(296, .short, switch (d.unit) {
            .aspect => 1,
            .inch => 2,
            .centimetre, .metre => 3,
        });
    }
    if (strips.predictor != 1) f.put(317, .short, strips.predictor);
    if (mapped) {
        var all: [256][4]u8 = undefined;
        const colours = plain.colours(source.image.image, &all);
        var map: [3 * 256 * 2]u8 = @splat(0);
        for (colours, 0..) |c, i| for (c[0..3], 0..) |v, k| pixel.putLe(map[2 * ((k * 256) + i) ..][0..2], pixel.widen(v));
        try f.putMany(320, .short, &map);
    }
    // Alpha, multiplied in or not.
    const multiplied = source == .light or source.image.to == .rgba8_premultiplied;
    if (samples == 2 or samples == 4) f.put(338, .short, if (multiplied) 1 else 2);
    if (source == .light) try f.putShorts(339, 3, samples);
    if (options.xmp) |packet| try f.putMany(700, .byte, packet);
    if (options.icc) |profile| try f.putMany(34675, .raw, profile);
}

/// Packs strips, one after another.
const Packer = struct {
    gpa: Allocator,
    compression: Compression,
    /// As the field says it: 1 none, 2 of whole numbers, 3 of floats.
    predictor: u8,
    row_bytes: usize,
    /// A strip's rows, a row put aside, and a strip packed.
    rows: []u8,
    aside: []u8,
    out: []u8,
    deflate: ?warp.Compressor,
    lzw: ?*warp.lzw.Compress,

    const Size = struct { row_bytes: usize, rows: u32 };

    fn init(gpa: Allocator, source: Source, options: Options, size: Size) error{OutOfMemory}!Packer {
        const len = std.math.mul(usize, size.row_bytes, size.rows) catch return error.OutOfMemory;
        const indexed = source == .image and source.image.to == .indexed8;
        const differs = options.predictor and !indexed and (options.compression == .lzw or options.compression == .deflate);
        const rows = try gpa.alloc(u8, len);
        errdefer gpa.free(rows);
        const aside = try gpa.alloc(u8, if (differs and source == .light) size.row_bytes else 0);
        errdefer gpa.free(aside);
        const out = try gpa.alloc(u8, switch (options.compression) {
            .none => 0,
            // One byte more for each 128 of a row, and one for what is left.
            .packbits => len + (((size.row_bytes / 128) + 1) * size.rows),
            .lzw => warp.lzw.Compress.bound(len, .tiff),
            .deflate => warp.Compressor.bound(len, .{}),
        });
        errdefer gpa.free(out);
        var deflate: ?warp.Compressor = if (options.compression == .deflate) try .init(gpa, .{ .level = 6, .max_input = .fromRaw(len) }) else null;
        errdefer if (deflate) |*z| z.deinit();
        const lzw: ?*warp.lzw.Compress = if (options.compression == .lzw) try gpa.create(warp.lzw.Compress) else null;
        if (lzw) |l| l.* = warp.lzw.Compress.init(.tiff) catch aegis.assert.never("TIFF's own options are valid");
        return .{
            .gpa = gpa,
            .compression = options.compression,
            .predictor = if (!differs) 1 else if (source == .light) 3 else 2,
            .row_bytes = size.row_bytes,
            .rows = rows,
            .aside = aside,
            .out = out,
            .deflate = deflate,
            .lzw = lzw,
        };
    }

    fn deinit(p: *Packer) void {
        if (p.lzw) |l| p.gpa.destroy(l);
        if (p.deflate) |*z| z.deinit();
        p.gpa.free(p.out);
        p.gpa.free(p.aside);
        p.gpa.free(p.rows);
        p.* = undefined;
    }

    /// `count` rows from `top` on, packed; until the next call.
    fn strip(p: *Packer, source: Source, top: usize, count: usize) error{OutOfMemory}![]const u8 {
        const rows = p.rows[0 .. count * p.row_bytes];
        for (0..count) |y| {
            const row = rows[y * p.row_bytes ..][0..p.row_bytes];
            source.row(top + y, row);
            switch (p.predictor) {
                2 => if (source.width() == 2) differences(u16, row, source.samples()) else differences(u8, row, source.samples()),
                3 => {
                    // The highest bytes of all samples, then the next.
                    @memcpy(p.aside, row);
                    const each = source.width();
                    const n = row.len / each;
                    for (0..n) |i| for (0..each) |k| {
                        row[((each - 1 - k) * n) + i] = p.aside[(i * each) + k];
                    };
                    differences(u8, row, source.samples());
                },
                else => {},
            }
        }
        switch (p.compression) {
            .none => return rows,
            .deflate => {
                const n = p.deflate.?.compress(rows, p.out, .{}) catch aegis.assert.never("a stream fits its bound");
                return p.out[0..n];
            },
            .lzw => {
                const l = p.lzw.?;
                l.reset();
                const step = l.write(rows, p.out) catch aegis.assert.never("every byte is a literal of 8 bits");
                aegis.assert.invariant(step.in_len == rows.len, "a stream fits its bound");
                const end = l.finish(p.out[step.out_len..]) catch aegis.assert.never("not finished before");
                aegis.assert.invariant(end.done, "a stream fits its bound");
                return p.out[0 .. step.out_len + end.out_len];
            },
            .packbits => {
                // A row's packets are its own.
                var out: Io.Writer = .fixed(p.out);
                for (0..count) |y| packed_(&out, rows[y * p.row_bytes ..][0..p.row_bytes]) catch aegis.assert.never("a row's packets fit its bound");
                return out.buffered();
            },
        }
    }
};

/// Each sample but a row's first pixel's becomes what it is more than the one
/// `step` before it.
fn differences(comptime T: type, row: []u8, step: usize) void {
    const n = @sizeOf(T);
    var at = row.len / n;
    while (at > step) {
        at -= 1;
        const own = row[at * n ..][0..n];
        std.mem.writeInt(T, own, std.mem.readInt(T, own, .little) -% std.mem.readInt(T, row[(at - step) * n ..][0..n], .little), .little);
    }
}

/// A row by PackBits: a run of three alike or more is one packet, of up to 128,
/// what lies between them others.
fn packed_(out: *Io.Writer, row: []const u8) error{WriteFailed}!void {
    var at: usize = 0;
    var from: usize = 0;
    while (at < row.len) {
        const most = @min(128, row.len - at);
        const run = std.mem.findNone(u8, row[at..][0..most], row[at..][0..1]) orelse most;
        if (run < 3) {
            at += run;
            continue;
        }
        try literals(out, row[from..at]);
        try out.writeAll(&.{ @intCast(257 - run), row[at] });
        at += run;
        from = at;
    }
    try literals(out, row[from..]);
}

fn literals(out: *Io.Writer, bytes: []const u8) error{WriteFailed}!void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = @min(rest.len, 128);
        try out.writeByte(@intCast(n - 1));
        try out.writeAll(rest[0..n]);
        rest = rest[n..];
    }
}
