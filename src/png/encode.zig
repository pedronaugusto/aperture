//! PNG encoding, a whole image at a time or row by row: each row's filter
//! chosen by the least sum of absolute differences (libpng's heuristic), and
//! the rows compressed by warp as one zlib stream across IDAT chunks of at
//! most 1 MiB (row by row, 64 KiB). A whole image takes the smallest colour
//! type its pixels allow without loss (with `reduce`), rows their format's.
//! A profile, a density, EXIF, XMP and texts are written where they are given.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const warp = @import("warp");
const chunks = @import("chunks.zig");
const filter = @import("filter.zig");
const text = @import("text.zig");
const pixel = @import("../pixel.zig");
const Image = @import("../Image.zig");
const Info = @import("../Info.zig");
const exif = @import("../exif.zig");
const icc = @import("../icc.zig");
const decode = @import("decode.zig");

pub const Mode = enum {
    /// Level 2 and Sub on every row: warp's level 1 parses PNG's filtered rows
    /// slower than its level 2 does.
    fast,
    /// Level 6 and each row's filter chosen.
    default,
    /// Level 9 and each row's filter chosen.
    small,
};

/// How hard the rows are compressed: 0 stores them, 1 to 9 are zlib's scale, 10
/// to 12 search for the smallest, many times slower.
pub const Level = aegis.int.Ranged(u8, 0, 12);

/// What each row's bytes are written as: themselves, the difference from what
/// one of PNG's filters makes of the bytes left of them and above, or on each row
/// the filter whose differences are the least.
pub const Filter = enum {
    none,
    sub,
    up,
    average,
    paeth,
    least,
};

pub const Options = struct {
    /// Gives `level` and `filter` where they are null, but that indices and gray
    /// of fewer than 8 bits are then not filtered: the difference of two is
    /// nothing a row repeats.
    mode: Mode = .default,
    level: ?Level = null,
    filter: ?Filter = null,
    /// Write the smallest lossless colour type: no alpha for an opaque
    /// image, gray where every pixel is, 8 bits where every 16-bit sample
    /// is an 8-bit one widened.
    reduce: bool = true,
    /// The ICC profile of the pixels, as `Info.icc` gives a file's (iCCP). An
    /// image of colour is then written as one, gray or not, as PNG has its
    /// profile be of its colour type.
    icc: ?[]const u8 = null,
    /// The pixels to a length, to the nearest whole one to the metre, or the
    /// shape of one (pHYs).
    density: ?Info.Density = null,
    /// The EXIF block, as `Info.exif` gives a file's (eXIf). What it says of the
    /// orientation holds for the pixels written: where they were turned,
    /// `aperture.setOrientation` makes it `.normal`.
    exif: ?[]const u8 = null,
    /// The XMP packet, as `Info.xmp` gives a file's (iTXt): UTF-8.
    xmp: ?[]const u8 = null,
    /// Texts, as `Info.text` gives a file's (tEXt, zTXt and iTXt).
    text: []const Info.Text = &.{},
    /// Times an `Animation` plays, 0 for ever, as `Info.loops` gives them.
    loops: Loops = .literal(0),
};

/// Times an animation plays, 0 for ever.
pub const Loops = aegis.int.Ranged(u32, 0, std.math.maxInt(u31));

/// What writing a row can fail with.
pub const RowsError = error{ OutOfMemory, WriteFailed };

pub const Error = RowsError || DescribeError;

/// What the options can be refused for.
pub const DescribeError = error{
    OutOfMemory,
    /// `icc` is no whole ICC profile, or not one of the pixels' colour space:
    /// RGB, or gray for a gray format.
    UnsupportedProfile,
    /// `density` comes to no pixel to the metre, or to more than PNG's field
    /// holds.
    UnsupportedDensity,
    /// `exif` does not start as an EXIF block does, or is longer than a chunk
    /// holds.
    UnsupportedExif,
    /// `xmp` is not UTF-8, has a zero byte, or is longer than a chunk holds.
    UnsupportedXmp,
    /// One of `text` is not as PNG has it: a keyword of 1 to 79 printable
    /// characters of Latin-1 without a space at an end or two together, which
    /// is not XMP's; a language of letters, digits and hyphens; UTF-8 without a
    /// zero byte. Or it is longer than a chunk holds.
    UnsupportedText,
};

/// Private: what a PNG holds, its colour type and depth, and for a
/// palette its entries and, where they come from the pixels, each colour's
/// index.
pub const Target = struct {
    colour: decode.Colour,
    depth: u5,
    palette: []const [4]u8 = &.{},
    index: std.AutoHashMapUnmanaged(u32, u8) = .empty,

    /// The format's own, without a look at the pixels.
    pub fn of(shape: Shape) Target {
        const f = shape.format;
        if (f == .indexed8) return .{ .colour = .palette, .depth = 8, .palette = shape.palette orelse aegis.assert.never("an indexed image carries its palette") };
        return .{ .colour = colourOf(f.hasColour(), f.hasAlpha()), .depth = if (f.wide()) 16 else 8 };
    }

    fn deinit(t: *Target, gpa: Allocator) void {
        t.index.deinit(gpa);
    }
};

/// The fewest bits that index `n` palette entries.
fn indexDepth(n: usize) u5 {
    return if (n <= 2) 1 else if (n <= 4) 2 else if (n <= 16) 4 else 8;
}

/// One past the highest index in `image`'s (`indexed8`) pixels, which may
/// lie past its palette.
fn indexCount(image: Image.View) usize {
    var highest: u8 = 0;
    for (0..image.height.raw()) |y| highest = @max(highest, std.mem.max(u8, image.row(y)));
    return @as(usize, highest) + 1;
}

fn key(c: [4]u8) u32 {
    return std.mem.readInt(u32, &c, .little);
}

/// The smallest lossless form of `image` (with `reduce`): alpha dropped
/// where every pixel is opaque, gray where every pixel is, 8 bits where
/// every 16-bit sample is an 8-bit one widened, gray at 1, 2 or 4 bits where
/// every value is exact there, and a palette where colour or alpha leaves
/// at most 256 colours. An indexed image keeps its palette, at the fewest
/// bits that hold every entry and every index its pixels have. Beside a
/// profile (`profiled`) colour stays colour, and gray is given no palette,
/// whose colours are RGB's.
fn targetOf(gpa: Allocator, image: Image.View, reduce: bool, profiled: bool, palette_out: *std.ArrayList([4]u8)) Allocator.Error!Target {
    const f = image.format;
    if (f == .indexed8) {
        const p = image.palette orelse aegis.assert.never("an indexed view carries its palette");
        return .{ .colour = .palette, .depth = if (reduce) indexDepth(@max(p.len, indexCount(image))) else 8, .palette = p };
    }
    var alpha = f.hasAlpha();
    var colour = f.hasColour();
    var wide = f.wide();
    if (!reduce) return .{ .colour = colourOf(colour, alpha), .depth = if (wide) 16 else 8 };

    var opaque_all = true;
    var gray_all = true;
    var narrow_all = true;
    // Gray values that are not exact at 4, 2 and 1 bits.
    var gray_depth: u5 = 1;
    var colours: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer colours.deinit(gpa);
    var order: std.ArrayList([4]u8) = .empty;
    defer order.deinit(gpa);
    var many = false;
    for (0..image.height.raw()) |y| {
        const row = image.row(y);
        for (0..image.width.raw()) |x| {
            const v = pixel.get(f, row, x, image.palette);
            if (v[3] != 65535) opaque_all = false;
            if (v[0] != v[1] or v[1] != v[2]) gray_all = false;
            for (v) |sample| if (sample % 257 != 0) {
                narrow_all = false;
            };
            const c8 = pixel.narrowed(v);
            const exact: u5 = if (c8[0] % 255 == 0) 1 else if (c8[0] % 85 == 0) 2 else if (c8[0] % 17 == 0) 4 else 8;
            gray_depth = @max(gray_depth, exact);
            if (!many) {
                const g = try colours.getOrPut(gpa, key(c8));
                if (!g.found_existing) {
                    if (colours.count() > 256) many = true else try order.append(gpa, c8);
                }
            }
        }
    }
    if (opaque_all) alpha = false;
    if (gray_all and !profiled) colour = false;
    if (narrow_all) wide = false;
    if (!colour and !alpha) return .{ .colour = .gray, .depth = if (wide) 16 else gray_depth };
    if (wide or many or (profiled and !colour)) return .{ .colour = colourOf(colour, alpha), .depth = if (wide) 16 else 8 };
    // A palette: the entries with alpha first, so tRNS stops at the last.
    for (order.items) |c| if (c[3] != 255) try palette_out.append(gpa, c);
    for (order.items) |c| if (c[3] == 255) try palette_out.append(gpa, c);
    var t: Target = .{ .colour = .palette, .depth = indexDepth(palette_out.items.len), .palette = palette_out.items };
    errdefer t.deinit(gpa);
    for (palette_out.items, 0..) |c, i| try t.index.put(gpa, key(c), @intCast(i));
    return t;
}

fn colourOf(colour: bool, alpha: bool) decode.Colour {
    return if (colour) (if (alpha) .rgba else .rgb) else (if (alpha) .gray_alpha else .gray);
}

/// The chunks beside the pixels, whole, made before a byte is written, so that
/// what they refuse leaves no part of a file. They stand after IHDR and before
/// PLTE, where PNG lets each of them.
///
/// Private: `animate.zig` holds them until it writes.
pub const Described = struct {
    bytes: Io.Writer.Allocating,

    const profile_name = "ICC profile\x00\x00";

    pub fn init(gpa: Allocator, format: pixel.PixelFormat, options: Options) DescribeError!Described {
        var d: Described = .{ .bytes = .init(gpa) };
        errdefer d.bytes.deinit();
        d.make(gpa, format, options) catch |err| return switch (err) {
            // `bytes` fails to write where it has no memory.
            error.WriteFailed => error.OutOfMemory,
            else => |e| e,
        };
        return d;
    }

    fn make(d: *Described, gpa: Allocator, format: pixel.PixelFormat, options: Options) Error!void {
        const w = &d.bytes.writer;
        if (options.icc) |profile| {
            if (!icc.suits(profile, format)) return error.UnsupportedProfile;
            const data = try deflated(gpa, profile_name, profile) orelse return error.UnsupportedProfile;
            defer gpa.free(data);
            try writeChunk(w, "iCCP", data);
        }
        if (options.density) |given| {
            const density = if (given.unit == .aspect) given else given.in(.metre) orelse return error.UnsupportedDensity;
            var b: [9]u8 = undefined;
            std.mem.writeInt(u32, b[0..4], density.x.raw(), .big);
            std.mem.writeInt(u32, b[4..8], density.y.raw(), .big);
            b[8] = if (density.unit == .aspect) 0 else 1;
            try writeChunk(w, "pHYs", &b);
        }
        if (options.exif) |block| {
            if (!exif.suits(block) or block.len > chunks.max_len) return error.UnsupportedExif;
            try writeChunk(w, "eXIf", block);
        }
        if (options.xmp) |packet| {
            // Never compressed, so that a program that knows no PNG finds it.
            const head = text.xmp_keyword ++ "\x00\x00\x00\x00\x00";
            if (!text.isText(packet) or packet.len > chunks.max_len - head.len) return error.UnsupportedXmp;
            const data = try std.mem.concat(gpa, u8, &.{ head, packet });
            defer gpa.free(data);
            try writeChunk(w, "iTXt", data);
        }
        for (options.text) |t| try writeText(gpa, w, t);
    }

    /// `t` as the plainest chunk that holds it: tEXt where Latin-1 does, else
    /// iTXt; compressed where that makes a long one shorter.
    fn writeText(gpa: Allocator, w: *Io.Writer, t: Info.Text) Error!void {
        if (!text.writable(t)) return error.UnsupportedText;
        var held: [2 * text.max_keyword]u8 = undefined;
        const keyword = text.keywordOf(t.keyword, &held) orelse aegis.assert.never("a text that is writable has a keyword");
        const latin = try gpa.alloc(u8, t.text.len);
        defer gpa.free(latin);
        const plain: ?[]const u8 = if (t.language.len == 0 and t.translated.len == 0) text.toLatin(t.text, latin) else null;
        const body = plain orelse t.text;

        const head = if (plain != null)
            try std.mem.concat(gpa, u8, &.{ keyword, "\x00\x00" })
        else
            try std.mem.concat(gpa, u8, &.{ keyword, "\x00\x01\x00", t.language, "\x00", t.translated, "\x00" });
        defer gpa.free(head);
        const packed_ = if (body.len < worth_packing) null else try deflated(gpa, head, body);
        defer if (packed_) |data| gpa.free(data);
        // The head less its method, which tEXt has none of.
        const open = if (plain != null) head[0 .. keyword.len + 1] else head;
        if (packed_) |data| if (data.len < open.len + body.len) {
            return if (plain != null) writeChunk(w, "zTXt", data) else writeChunk(w, "iTXt", data);
        };
        if (plain == null) head[keyword.len + 1] = 0;
        if (body.len > chunks.max_len - open.len) return error.UnsupportedText;
        const data = try std.mem.concat(gpa, u8, &.{ open, body });
        defer gpa.free(data);
        return if (plain != null) writeChunk(w, "tEXt", data) else writeChunk(w, "iTXt", data);
    }

    /// A text shorter than this is written as it is: PNG asks that of texts
    /// under 1024 bytes.
    const worth_packing = 1024;

    /// `head`, then `data` as one zlib stream; null where a chunk may not hold
    /// it.
    fn deflated(gpa: Allocator, head: []const u8, data: []const u8) Allocator.Error!?[]u8 {
        const room = std.math.add(usize, head.len, warp.Compressor.bound(data.len, .{})) catch return null;
        if (room > chunks.max_len) return null;
        var z = try warp.Compressor.init(gpa, .{ .level = 9, .max_input = .fromRaw(data.len) });
        defer z.deinit();
        const out = try gpa.alloc(u8, room);
        errdefer gpa.free(out);
        @memcpy(out[0..head.len], head);
        const n = z.compress(data, out[head.len..], .{}) catch aegis.assert.never("a stream fits its bound");
        return try gpa.realloc(out, head.len + n);
    }

    pub fn deinit(d: *Described) void {
        d.bytes.deinit();
    }

    /// The bytes written.
    pub fn write(d: *Described, writer: *Io.Writer) error{WriteFailed}!u64 {
        try writer.writeAll(d.bytes.written());
        return d.bytes.written().len;
    }
};

/// Write `image` as a PNG.
pub fn encode(gpa: Allocator, writer: *Io.Writer, image: Image.View, options: Options) Error!void {
    var described: Described = try .init(gpa, image.format, options);
    defer described.deinit();
    var palette: std.ArrayList([4]u8) = .empty;
    defer palette.deinit(gpa);
    var t = try targetOf(gpa, image, options.reduce, options.icc != null, &palette);
    defer t.deinit(gpa);
    const stream = try deflatedRows(gpa, image, &t, .of(options, t.colour, t.depth));
    defer gpa.free(stream);

    writer.writeAll(chunks.signature) catch return error.WriteFailed;
    try writeChunk(writer, "IHDR", &headerOf(image.width, image.height, &t));
    _ = try described.write(writer);
    if (t.colour == .palette) _ = try writePalette(writer, t.palette);
    var at: usize = 0;
    while (at < stream.len) {
        const len = @min(stream.len - at, most_idat);
        try writeChunk(writer, "IDAT", stream[at..][0..len]);
        at += len;
    }
    try writeChunk(writer, "IEND", "");
}

/// The most of a whole image's stream a chunk holds.
pub const most_idat = 1 << 20;

/// IHDR's fields, of an image written without interlacing.
pub fn headerOf(width: Image.Dimension, height: Image.Dimension, t: *const Target) [13]u8 {
    var ihdr: [13]u8 = @splat(0);
    std.mem.writeInt(u32, ihdr[0..4], width.raw(), .big);
    std.mem.writeInt(u32, ihdr[4..8], height.raw(), .big);
    ihdr[8] = t.depth;
    ihdr[9] = @backingInt(t.colour);
    return ihdr;
}

/// PLTE, and tRNS up to the last entry that is not opaque: the bytes written.
pub fn writePalette(writer: *Io.Writer, entries: []const [4]u8) error{WriteFailed}!u64 {
    var plte: [256 * 3]u8 = undefined;
    var trns: [256]u8 = undefined;
    var last_clear: usize = 0;
    for (entries, 0..) |c, i| {
        @memcpy(plte[i * 3 ..][0..3], c[0..3]);
        trns[i] = c[3];
        if (c[3] != 255) last_clear = i + 1;
    }
    try writeChunk(writer, "PLTE", plte[0 .. entries.len * 3]);
    if (last_clear == 0) return 12 + 3 * entries.len;
    try writeChunk(writer, "tRNS", trns[0..last_clear]);
    return 24 + 3 * entries.len + last_clear;
}

/// The rows of `image` as `t` has them, filtered and compressed: the zlib stream,
/// the caller's to free.
pub fn deflatedRows(gpa: Allocator, image: Image.View, t: *const Target, plan: Plan) Allocator.Error![]u8 {
    const header: decode.Header = .{ .width = image.width, .height = image.height, .depth = t.depth, .colour = t.colour, .interlaced = false };
    const h = image.height.raw();
    const rb = header.rowBytes(image.width.raw());
    const filtered = try gpa.alloc(u8, @as(usize, h) * (1 + rb));
    defer gpa.free(filtered);
    const raw = try gpa.alloc(u8, 2 * rb);
    defer gpa.free(raw);
    const trial = try gpa.alloc(u8, rb);
    defer gpa.free(trial);
    var prior = raw[0..rb];
    var current = raw[rb..][0..rb];
    @memset(prior, 0);
    const bpp = header.bpp();
    for (0..h) |y| {
        packRow(image, y, t, current);
        filterRow(plan.filter, current, prior, bpp, trial, filtered[y * (1 + rb) ..][0 .. 1 + rb]);
        std.mem.swap([]u8, &prior, &current);
    }

    var z = try warp.Compressor.init(gpa, .{ .level = plan.level.widen(u4), .strategy = plan.strategy(), .max_input = .fromRaw(filtered.len) });
    defer z.deinit();
    const stream = try gpa.alloc(u8, warp.Compressor.bound(filtered.len, .{}));
    errdefer gpa.free(stream);
    const n = z.compress(filtered, stream, .{}) catch aegis.assert.never("a stream fits its bound");
    return gpa.realloc(stream, n);
}

/// `current` filtered against `prior` into `out` (its filter byte first). The
/// least is the filter whose output's bytes, read as signed, sum to the least in
/// magnitude (libpng's heuristic).
fn filterRow(given: Filter, current: []const u8, prior: []const u8, bpp: usize, trial: []u8, out: []u8) void {
    var best: filter.Type = switch (given) {
        .none, .least => .none,
        .sub => .sub,
        .up => .up,
        .average => .average,
        .paeth => .paeth,
    };
    if (given == .least) {
        var best_cost: u64 = std.math.maxInt(u64);
        for (std.enums.values(filter.Type)) |f| {
            filter.apply(f, current, prior, bpp, trial);
            var cost: u64 = 0;
            for (trial) |b| cost += @abs(@as(i8, @bitCast(b)));
            if (cost < best_cost) {
                best_cost = cost;
                best = f;
            }
        }
    }
    out[0] = @backingInt(best);
    filter.apply(best, current, prior, bpp, out[1..]);
}

/// The shape of an image an `Encoder` writes row by row, or an `Animation` frame
/// by frame.
pub const Shape = struct {
    width: Image.Dimension,
    height: Image.Dimension,
    format: pixel.PixelFormat,
    /// The palette of an `indexed8` image.
    palette: ?[]const [4]u8 = null,
};

/// Row by row, for an image that never exists whole (a frame rendered in
/// bands): the colour type is the format's own (no reduction, which needs
/// every pixel first), the rows compressed by warp's streaming deflate as
/// they come and written as IDAT chunks of at most 64 KiB.
pub const Encoder = struct {
    gpa: Allocator,
    writer: *Io.Writer,
    shape: Shape,
    filter: Filter,
    target: Target,
    header: decode.Header,
    deflate: warp.Deflate,
    /// Private: the packed row, the one before it, a filter's trial and
    /// the filtered row, in one allocation; and IDAT's staging.
    rows: []u8,
    prior: []u8,
    current: []u8,
    trial: []u8,
    filtered: []u8,
    staged: []u8,
    staged_len: usize = 0,
    rows_left: u32,
    written: u64 = 0,

    const idat_len = 1 << 16;

    pub const FinishError = RowsError || error{
        /// `finish` before every row was written.
        RowsMissing,
    };

    /// Write the signature, IHDR, the profile and the density given, and PLTE
    /// and tRNS for a palette.
    pub fn init(gpa: Allocator, writer: *Io.Writer, shape: Shape, options: Options) Error!Encoder {
        var described: Described = try .init(gpa, shape.format, options);
        defer described.deinit();
        const t: Target = .of(shape);
        const header: decode.Header = .{ .width = shape.width, .height = shape.height, .depth = t.depth, .colour = t.colour, .interlaced = false };
        const rb = header.rowBytes(shape.width.raw());
        const rows = try gpa.alloc(u8, 3 * rb + (1 + rb) + idat_len);
        errdefer gpa.free(rows);
        @memset(rows, 0);
        const plan: Plan = .of(options, t.colour, t.depth);
        var deflate = warp.Deflate.init(gpa, .{ .level = plan.level.widen(u4), .strategy = plan.strategy() }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidOptions => aegis.assert.never("any level and the default window are valid"),
        };
        errdefer deflate.deinit();
        var e: Encoder = .{
            .gpa = gpa,
            .writer = writer,
            .shape = shape,
            .filter = plan.filter,
            .target = t,
            .header = header,
            .deflate = deflate,
            .rows = rows,
            .prior = rows[0..rb],
            .current = rows[rb..][0..rb],
            .trial = rows[2 * rb ..][0..rb],
            .filtered = rows[3 * rb ..][0 .. 1 + rb],
            .staged = rows[4 * rb + 1 ..][0..idat_len],
            .rows_left = shape.height.raw(),
        };
        try e.out(chunks.signature);
        try e.writeHeader(&described);
        return e;
    }

    fn out(e: *Encoder, bytes: []const u8) RowsError!void {
        e.writer.writeAll(bytes) catch return error.WriteFailed;
        e.written += bytes.len;
    }

    fn chunk(e: *Encoder, comptime name: *const [4]u8, data: []const u8) RowsError!void {
        try writeChunk(e.writer, name, data);
        e.written += 12 + data.len;
    }

    fn writeHeader(e: *Encoder, described: *Described) RowsError!void {
        try e.chunk("IHDR", &headerOf(e.shape.width, e.shape.height, &e.target));
        e.written += try described.write(e.writer);
        if (e.target.colour == .palette) e.written += try writePalette(e.writer, e.target.palette);
    }

    /// Write the next rows: `rows` holds whole rows of the shape's format,
    /// `stride` bytes apart, top to bottom.
    pub fn writeRows(e: *Encoder, rows: []const u8, stride: aegis.units.Bytes(usize)) RowsError!void {
        const row_bytes = e.shape.format.rowBytes(e.shape.width.raw());
        aegis.assert.invariant(stride.compare(row_bytes) != .lt, "rows are a stride apart, at least a row long");
        const room: aegis.units.Bytes(usize) = .fromRaw(rows.len);
        // Less than a row is no row.
        if (room.compare(row_bytes) == .lt) return;
        const past_first = room.sub(row_bytes) catch aegis.assert.never("room holds a row (above)");
        const after = past_first.ratio(stride) catch aegis.assert.never("a stride is at least a row, never zero");
        const n: u32 = @intCast(@min(e.rows_left, after +| 1));
        for (0..n) |i| {
            const at = stride.mul(i) catch aegis.assert.never("row i starts within rows, which holds it");
            const one: Image.View = .{ .width = e.shape.width, .height = .literal(1), .format = e.shape.format, .stride = row_bytes, .pixels = rows[at.raw()..][0..row_bytes.raw()], .palette = e.shape.palette };
            packRow(one, 0, &e.target, e.current);
            filterRow(e.filter, e.current, e.prior, e.header.bpp(), e.trial, e.filtered);
            std.mem.swap([]u8, &e.prior, &e.current);
            var in = e.filtered;
            while (in.len > 0) {
                const step = e.deflate.write(in, e.staged[e.staged_len..]);
                in = in[step.in_len..];
                e.staged_len += step.out_len;
                if (e.staged_len == e.staged.len) try e.flushStaged();
            }
        }
        e.rows_left -= n;
    }

    fn flushStaged(e: *Encoder) RowsError!void {
        if (e.staged_len == 0) return;
        try e.chunk("IDAT", e.staged[0..e.staged_len]);
        e.staged_len = 0;
    }

    /// End the stream, write the last IDAT and IEND: the PNG's length as
    /// written.
    pub fn finish(e: *Encoder) FinishError!aegis.units.Bytes(u64) {
        if (e.rows_left != 0) return error.RowsMissing;
        while (true) {
            const drain = e.deflate.finish(e.staged[e.staged_len..]);
            e.staged_len += drain.out_len;
            if (drain.done) break;
            try e.flushStaged();
        }
        try e.flushStaged();
        try e.chunk("IEND", "");
        return .fromRaw(e.written);
    }

    pub fn deinit(e: *Encoder) void {
        e.deflate.deinit();
        e.gpa.free(e.rows);
        e.* = undefined;
    }
};

/// Private: how rows are filtered and compressed.
pub const Plan = struct {
    level: Level,
    filter: Filter,

    pub fn of(options: Options, colour: decode.Colour, depth: u5) Plan {
        const level: Level, const by: Filter = switch (options.mode) {
            .fast => .{ .literal(2), .sub },
            .default => .{ .literal(6), .least },
            .small => .{ .literal(9), .least },
        };
        const whole = colour != .palette and depth >= 8;
        return .{ .level = options.level orelse level, .filter = options.filter orelse if (whole) by else .none };
    }

    /// Short matches are not worth taking among differences, small and noisy.
    fn strategy(p: Plan) warp.Deflate.Strategy {
        return if (p.filter == .none) .default else .filtered;
    }
};

/// Row `y` of `image` as `t`'s samples: 16-bit ones big-endian, those
/// under 8 bits packed most significant first.
fn packRow(image: Image.View, y: usize, t: *const Target, out: []u8) void {
    const row = image.row(y);
    @memset(out, 0);
    var bits = Bits{ .out = out };
    for (0..image.width.raw()) |x| {
        if (t.colour == .palette) {
            const i: u8 = if (image.format == .indexed8) row[x] else blk: {
                const c8 = pixel.narrowed(pixel.get(image.format, row, x, image.palette));
                break :blk t.index.get(key(c8)) orelse aegis.assert.never("every colour of the image is in its palette");
            };
            bits.put(i, t.depth);
            continue;
        }
        const v = pixel.get(image.format, row, x, image.palette);
        const samples: []const u16 = switch (t.colour) {
            .gray => &.{v[0]},
            .gray_alpha => &.{ v[0], v[3] },
            .rgb => v[0..3],
            .rgba => &v,
            .palette => aegis.assert.never("a palette image's rows are its indices (above)"),
        };
        for (samples) |sample| switch (t.depth) {
            16 => {
                bits.put(@truncate(sample >> 8), 8);
                bits.put(@truncate(sample), 8);
            },
            8 => bits.put(pixel.narrow(sample), 8),
            // Gray at 1, 2 or 4 bits: the value is exact there.
            else => bits.put(@intCast(pixel.narrow(sample) / (255 / ((@as(u16, 1) << @as(u4, @intCast(t.depth))) - 1))), t.depth),
        };
    }
}

/// Samples of 1 to 8 bits written into a row, most significant first.
const Bits = struct {
    out: []u8,
    bit: usize = 0,

    fn put(b: *Bits, v: u8, depth: u5) void {
        if (depth == 8) {
            b.out[b.bit / 8] = v;
        } else {
            const shift: u3 = @intCast(8 - depth - b.bit % 8);
            b.out[b.bit / 8] |= v << shift;
        }
        b.bit += depth;
    }
};

pub fn writeChunk(writer: *Io.Writer, comptime name: *const [4]u8, data: []const u8) error{WriteFailed}!void {
    return writeChunkOf(writer, name, &.{data});
}

/// A chunk whose data is `parts`, one after another.
pub fn writeChunkOf(writer: *Io.Writer, comptime name: *const [4]u8, parts: []const []const u8) error{WriteFailed}!void {
    var len: usize = 0;
    var crc = warp.crc32(0, name);
    for (parts) |part| {
        len += part.len;
        crc = warp.crc32(crc, part);
    }
    try writer.writeInt(u32, @intCast(len), .big);
    try writer.writeAll(name);
    for (parts) |part| try writer.writeAll(part);
    try writer.writeInt(u32, crc, .big);
}
