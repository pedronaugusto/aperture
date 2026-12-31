//! What a TIFF says of itself: its byte order, where each page's directory lies,
//! and of a directory's fields what a page is and where its pixels are (TIFF
//! 6.0; BigTIFF, whose offsets are of 64 bits). The file is held whole: a
//! directory may lie anywhere in it, and most lie after the pixels. Every offset
//! and count is held to the file before it is used.

const std = @import("std");
const Image = @import("../Image.zig");
const Info = @import("../Info.zig");
const Diagnostic = @import("../Diagnostic.zig");
const pixel = @import("../pixel.zig");

pub const Error = error{ Invalid, Unsupported, Truncated };

/// A file and what its first bytes say.
pub const File = struct {
    bytes: []const u8,
    endian: std.lang.Endian,
    /// BigTIFF: offsets and counts of 64 bits.
    big: bool,
    /// Where the first directory lies.
    first: u64,
    diagnostic: ?*Diagnostic,
    /// Where `bytes` are the file's first alone: the furthest byte that was asked
    /// for past them, and nothing that came of its lack holds.
    wanted: ?*u64 = null,

    pub fn open(bytes: []const u8, diagnostic: ?*Diagnostic) Error!File {
        var f: File = .{ .bytes = bytes, .endian = .little, .big = false, .first = 0, .diagnostic = diagnostic };
        if (bytes.len < 8) return f.fail(error.Truncated, .truncated, bytes.len);
        if (std.mem.eql(u8, bytes[0..2], "MM")) f.endian = .big else if (!std.mem.eql(u8, bytes[0..2], "II")) return f.fail(error.Invalid, .signature, 0);
        switch (f.int(u16, 2)) {
            42 => f.first = f.int(u32, 4),
            43 => {
                f.big = true;
                if (bytes.len < 16) return f.fail(error.Truncated, .truncated, bytes.len);
                // The bytes of an offset, and nothing.
                if (f.int(u16, 4) != 8 or f.int(u16, 6) != 0) return f.fail(error.Invalid, .signature, 4);
                f.first = f.int(u64, 8);
            },
            else => return f.fail(error.Invalid, .signature, 2),
        }
        return f;
    }

    /// `err`, with the diagnostic set to `reason` at byte `at`.
    pub fn fail(f: *const File, err: anytype, reason: Diagnostic.Reason, at: u64) @TypeOf(err) {
        if (f.diagnostic) |p| p.* = .{ .offset = .fromRaw(at), .reason = reason };
        return err;
    }

    /// The number at `at`, which lies in the file.
    fn int(f: *const File, comptime T: type, at: usize) T {
        return std.mem.readInt(T, f.bytes[at..][0..@sizeOf(T)], f.endian);
    }

    /// `len` bytes from `at` on, or null where they pass the file.
    pub fn slice(f: *const File, at: u64, len: u64) ?[]const u8 {
        if (at > f.bytes.len or len > f.bytes.len - at) {
            f.want(at +| len);
            return null;
        }
        return f.bytes[@intCast(at)..][0..@intCast(len)];
    }

    fn want(f: *const File, end: u64) void {
        if (f.wanted) |w| w.* = @max(w.*, end);
    }

    /// The directory at `at`.
    pub fn directory(f: *const File, at: u64) Error!Directory {
        const word: usize = if (f.big) 8 else 2;
        const each: usize = if (f.big) 20 else 12;
        const link: usize = if (f.big) 8 else 4;
        const head = f.slice(at, word) orelse return f.fail(error.Truncated, .tiff_directory, at);
        const start: usize = @intCast(at);
        const count: u64 = if (f.big) f.int(u64, start) else f.int(u16, start);
        const rest = f.bytes[start + head.len ..];
        // The link to the next is left out by some writers.
        if (count > rest.len / each) f.want(start + head.len +| (count *| each));
        if (count == 0 or count > rest.len / each) return f.fail(error.Invalid, .tiff_directory, at);
        const entries = rest[0 .. @as(usize, @intCast(count)) * each];
        const after = start + head.len + entries.len;
        const next: u64 = if (f.slice(after, link) == null) 0 else if (f.big) f.int(u64, after) else f.int(u32, after);
        return .{ .file = f, .at = at, .entries = entries, .next = next };
    }
};

/// What the values of a field are.
const Type = enum(u16) {
    byte = 1,
    ascii = 2,
    short = 3,
    long = 4,
    rational = 5,
    undefined = 7,
    ifd = 13,
    long8 = 16,
    ifd8 = 18,
    _,

    fn size(t: Type) u8 {
        return switch (t) {
            .byte, .ascii, .undefined => 1,
            .short => 2,
            .long, .ifd => 4,
            .rational, .long8, .ifd8 => 8,
            // Signed numbers and floats, which no field read here is.
            _ => 0,
        };
    }
};

/// A field's values, within the file.
pub const Field = struct {
    kind: Type,
    endian: std.lang.Endian,
    data: []const u8,

    pub fn count(v: Field) usize {
        return v.data.len / v.kind.size();
    }

    /// Value `i` of whole numbers, or null where there is none.
    pub fn get(v: Field, i: usize) ?u64 {
        if (i >= v.count()) return null;
        return switch (v.kind) {
            .byte => v.data[i],
            .short => std.mem.readInt(u16, v.data[i * 2 ..][0..2], v.endian),
            .long, .ifd => std.mem.readInt(u32, v.data[i * 4 ..][0..4], v.endian),
            .long8, .ifd8 => std.mem.readInt(u64, v.data[i * 8 ..][0..8], v.endian),
            else => null,
        };
    }

    /// A rational's two numbers; a whole one is over 1.
    fn ratio(v: Field) ?[2]u64 {
        if (v.kind != .rational) return .{ std.math.cast(u32, v.get(0) orelse return null) orelse return null, 1 };
        const below = std.mem.readInt(u32, v.data[4..8], v.endian);
        return if (below == 0) null else .{ std.mem.readInt(u32, v.data[0..4], v.endian), below };
    }

    fn whole(v: Field) bool {
        const r = v.ratio() orelse return true;
        return r[0] % r[1] == 0;
    }

    /// `times` a rational, to the nearest whole number.
    fn rounded(v: Field, times: u32) ?u32 {
        const r = v.ratio() orelse return null;
        return std.math.cast(u32, ((r[0] * times) + (r[1] / 2)) / r[1]);
    }
};

pub const Directory = struct {
    file: *const File,
    /// Where it lies in the file.
    at: u64,
    /// Its fields: 12 bytes each, 20 of a BigTIFF.
    entries: []const u8,
    /// Where the next page's lies; none for the last.
    next: u64,

    /// The field `tag`; null without one, and where its values are of a type
    /// that no field here has or pass the file.
    fn field(d: Directory, tag: u16) ?Field {
        const f = d.file;
        const each: usize = if (f.big) 20 else 12;
        const room: usize = if (f.big) 8 else 4;
        var rest = d.entries;
        while (rest.len > 0) : (rest = rest[each..]) {
            if (std.mem.readInt(u16, rest[0..2], f.endian) != tag) continue;
            const kind: Type = @fromBackingInt(std.mem.readInt(u16, rest[2..4], f.endian));
            const n: u64 = if (f.big) std.mem.readInt(u64, rest[4..12], f.endian) else std.mem.readInt(u32, rest[4..8], f.endian);
            if (kind.size() == 0 or n == 0) return null;
            const len = std.math.mul(u64, n, kind.size()) catch return null;
            const held = rest[each - room .. each];
            const data = if (len <= room) held[0..@intCast(len)] else f.slice(if (f.big) std.mem.readInt(u64, held[0..8], f.endian) else std.mem.readInt(u32, held[0..4], f.endian), len) orelse return null;
            return .{ .kind = kind, .endian = f.endian, .data = data };
        }
        return null;
    }

    fn number(d: Directory, tag: u16) ?u64 {
        const v = d.field(tag) orelse return null;
        return v.get(0);
    }

    /// The one value every sample has of `tag`, `without` where the file says
    /// none.
    fn alike(d: Directory, tag: u16, without: u64) Error!u64 {
        const v = d.field(tag) orelse return without;
        const first = v.get(0) orelse return d.fail(error.Invalid, .tiff_field);
        for (1..v.count()) |i| if (v.get(i) != first) return d.fail(error.Unsupported, .tiff_samples);
        return first;
    }

    fn fail(d: Directory, err: anytype, reason: Diagnostic.Reason) @TypeOf(err) {
        return d.file.fail(err, reason, d.at);
    }
};

pub const Compression = enum(u16) {
    none = 1,
    ccitt_rows = 2,
    ccitt_group3 = 3,
    ccitt_group4 = 4,
    lzw = 5,
    jpeg = 7,
    deflate = 8,
    packbits = 32773,
    /// Deflate under its first number.
    deflate_old = 32946,
    _,
};

/// What a page's samples are.
pub const Model = enum {
    /// Gray, 0 white.
    inverted,
    gray,
    rgb,
    palette,
    cmyk,
    /// Of JPEG alone, whose decoding makes RGB of it.
    ycbcr,

    pub fn colours(m: Model) u8 {
        return switch (m) {
            .inverted, .gray, .palette => 1,
            .rgb, .ycbcr => 3,
            .cmyk => 4,
        };
    }
};

/// A page: what its directory comes to.
pub const Page = struct {
    at: u64,
    width: Image.Dimension,
    height: Image.Dimension,
    model: Model,
    /// Of a pixel, and of each the bits.
    samples: u16,
    bits: u8,
    float: bool,
    alpha: enum { none, straight, premultiplied },
    /// Each kind of sample stands apart from the others.
    separate: bool,
    compression: Compression,
    predictor: enum { none, horizontal, float },
    /// Compressed bytes begin at their lowest bit.
    reversed: bool,
    /// CCITT's group 3, its rows of both kinds.
    mixed: bool,
    /// The pixels of a block, which is a strip or a tile. The last strip ends with
    /// the page; a tile never does.
    block: [2]u32,
    tiled: bool,
    offsets: Field,
    counts: ?Field,
    /// JPEG's tables, shared by every block.
    tables: ?[]const u8,
    /// A palette's colours: every red, every green, every blue.
    map: ?Field,
    orientation: Info.Orientation,
    density: ?Info.Density,
    icc: ?[]const u8,
    xmp: ?[]const u8,

    pub fn read(d: Directory) Error!Page {
        const width = try side(d, 256);
        const height = try side(d, 257);
        const compression: Compression = @fromBackingInt(std.math.cast(u16, d.number(259) orelse 1) orelse return d.fail(error.Invalid, .tiff_compression));
        const coded = switch (compression) {
            .ccitt_rows, .ccitt_group3, .ccitt_group4 => true,
            .none, .lzw, .jpeg, .deflate, .packbits, .deflate_old => false,
            _ => return d.fail(error.Unsupported, .tiff_compression),
        };
        const model: Model = switch (d.number(262) orelse if (coded) 0 else return d.fail(error.Invalid, .tiff_field)) {
            0 => .inverted,
            1 => .gray,
            2 => .rgb,
            3 => .palette,
            5 => .cmyk,
            6 => .ycbcr,
            else => return d.fail(error.Unsupported, .tiff_colour),
        };
        const samples = std.math.cast(u16, d.number(277) orelse 1) orelse return d.fail(error.Invalid, .tiff_samples);
        const bits = std.math.cast(u8, try d.alike(258, 1)) orelse return d.fail(error.Unsupported, .tiff_samples);
        const float = switch (try d.alike(339, 1)) {
            // Whole numbers, or not said what.
            1, 4 => false,
            3 => true,
            else => return d.fail(error.Unsupported, .tiff_samples),
        };
        if (samples < model.colours()) return d.fail(error.Invalid, .tiff_samples);
        const read_here = if (float) (bits == 16 or bits == 32 or bits == 64) and (model == .gray or model == .rgb) else if (compression == .jpeg) bits == 8 and model != .palette else if (coded) bits == 1 and samples == 1 and model.colours() == 1 else bits >= 1 and bits <= 16 and (model != .palette or bits <= 8) and model != .ycbcr;
        if (!read_here) return d.fail(error.Unsupported, .tiff_samples);
        // Inks other than cyan, magenta, yellow and black.
        if (model == .cmyk and (d.number(332) orelse 1) != 1) return d.fail(error.Unsupported, .tiff_colour);
        const predictor = std.math.cast(u8, if (compression == .lzw or compression == .deflate or compression == .deflate_old) d.number(317) orelse 1 else 1) orelse 0;
        switch (predictor) {
            1 => {},
            2 => if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return d.fail(error.Unsupported, .tiff_samples),
            3 => if (!float) return d.fail(error.Invalid, .tiff_samples),
            else => return d.fail(error.Invalid, .tiff_field),
        }
        const options = d.number(292) orelse 0;
        // CCITT's rows stored as they are, which no reader is known to read.
        if (compression == .ccitt_group3 and options & 2 != 0) return d.fail(error.Unsupported, .tiff_compression);
        if (compression == .ccitt_group4 and (d.number(293) orelse 0) & 2 != 0) return d.fail(error.Unsupported, .tiff_compression);
        const separate = samples > 1 and switch (d.number(284) orelse 1) {
            1 => false,
            2 => true,
            else => return d.fail(error.Invalid, .tiff_field),
        };
        const tiled = d.field(322) != null;
        const block: [2]u32 = if (tiled) .{
            std.math.cast(u32, d.number(322) orelse 0) orelse 0,
            std.math.cast(u32, d.number(323) orelse 0) orelse 0,
        } else .{ width.raw(), @intCast(@min(d.number(278) orelse height.raw(), height.raw())) };
        if (block[0] == 0 or block[1] == 0) return d.fail(error.Invalid, .tiff_field);
        const map = if (model == .palette) d.field(320) orelse return d.fail(error.Invalid, .tiff_field) else null;
        if (map) |m| if (m.kind != .short or m.count() != @as(usize, 3) << @intCast(bits)) return d.fail(error.Invalid, .tiff_field);
        return .{
            .at = d.at,
            .width = width,
            .height = height,
            .model = model,
            .samples = samples,
            .bits = bits,
            .float = float,
            .alpha = if (samples == model.colours() or model == .cmyk or model == .palette) .none else switch (d.number(338) orelse 0) {
                1 => .premultiplied,
                2 => .straight,
                else => .none,
            },
            .separate = separate,
            .compression = compression,
            .predictor = switch (predictor) {
                2 => .horizontal,
                3 => .float,
                else => .none,
            },
            .reversed = d.number(266) == 2,
            .mixed = options & 1 != 0,
            .block = block,
            .tiled = tiled,
            .offsets = d.field(if (tiled and d.field(324) != null) 324 else 273) orelse return d.fail(error.Invalid, .tiff_field),
            .counts = d.field(if (tiled and d.field(325) != null) 325 else 279),
            .tables = if (d.field(347)) |t| t.data else null,
            .map = map,
            .orientation = switch (d.number(274) orelse 1) {
                1...8 => |v| @fromBackingInt(@intCast(v - 1)),
                else => .normal,
            },
            .density = densityOf(d),
            .icc = if (d.field(34675)) |t| t.data else null,
            .xmp = if (d.field(700)) |t| t.data else null,
        };
    }

    fn side(d: Directory, tag: u16) Error!Image.Dimension {
        const n = d.number(tag) orelse return d.fail(error.Invalid, .tiff_field);
        return Image.Dimension.init(std.math.cast(u32, n) orelse 0) catch d.fail(error.Invalid, .dimensions);
    }

    fn densityOf(d: Directory) ?Info.Density {
        const across = d.field(282) orelse return null;
        const down = d.field(283) orelse return null;
        const unit: Info.Density.Unit = switch (d.number(296) orelse 2) {
            1 => .aspect,
            2 => .inch,
            3 => .centimetre,
            else => return null,
        };
        // To the metre where it is no whole number to the centimetre.
        const metre = unit == .centimetre and !(across.whole() and down.whole());
        const times: u32 = if (metre) 100 else 1;
        return Info.Density.stored(across.rounded(times) orelse return null, down.rounded(times) orelse return null, if (metre) .metre else unit);
    }

    /// The format that holds what the page does; of a float one, what it is shown
    /// in at best.
    pub fn native(p: *const Page) pixel.PixelFormat {
        const wide = p.float or p.bits > 8;
        return switch (p.model) {
            .palette => .indexed8,
            .gray, .inverted => switch (p.alpha) {
                .none => if (wide) .gray16 else .gray8,
                .straight => if (wide) .graya16 else .graya8,
                // Divided by its alpha, it takes more bits than it has.
                .premultiplied => .graya16,
            },
            .rgb, .ycbcr => switch (p.alpha) {
                .none => if (wide) .rgb16 else .rgb8,
                .straight => if (wide) .rgba16 else .rgba8,
                .premultiplied => if (p.bits == 8) .rgba8_premultiplied else .rgba16,
            },
            .cmyk => if (wide) .rgb16 else .rgb8,
        };
    }

    pub fn info(p: *const Page) Info {
        return .{
            .format = .tiff,
            .width = p.width,
            .height = p.height,
            .native = p.native(),
            .float = if (p.float) .{ .format = if (p.bits == 16) .rgba16f else .rgba32f } else null,
            .colour = if (p.float) .rendered(null) else .{},
            .orientation = p.orientation,
            .density = p.density,
            .icc = p.icc,
            .xmp = p.xmp,
        };
    }
};

test "a file's first bytes, in both orders and both sizes" {
    const testing = std.testing;
    var diagnostic: Diagnostic = .{};
    const little: File = try .open("II\x2a\x00\x08\x00\x00\x00", &diagnostic);
    try testing.expectEqual(@as(u64, 8), little.first);
    const big: File = try .open("MM\x00\x2b\x00\x08\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00", &diagnostic);
    try testing.expect(big.big and big.first == 256);
    for ([_]struct { []const u8, Error }{
        .{ "II\x2a\x00\x08\x00\x00", error.Truncated },
        .{ "IM\x2a\x00\x08\x00\x00\x00", error.Invalid },
        .{ "MM\x2a\x00\x08\x00\x00\x00", error.Invalid },
        .{ "II\x2b\x00\x08\x00\x00\x00", error.Truncated },
        .{ "II\x2b\x00\x04\x00\x00\x00\x10\x00\x00\x00\x00\x00\x00\x00", error.Invalid },
    }) |c| try testing.expectError(c[1], File.open(c[0], &diagnostic));
}

test "a directory and its fields are held to the file" {
    const testing = std.testing;
    // A width of 3, a field of 5 bytes at 8, one at 2^32 - 1, one of a type
    // unknown, and the link.
    const bytes = "II\x2a\x00\x0e\x00\x00\x00five!\x00\x04\x00" ++
        "\x00\x01\x03\x00\x01\x00\x00\x00\x03\x00\x00\x00" ++ "\x01\x01\x07\x00\x05\x00\x00\x00\x08\x00\x00\x00" ++
        "\x02\x01\x07\x00\x05\x00\x00\x00\xff\xff\xff\xff" ++ "\x03\x01\x63\x00\x01\x00\x00\x00\x00\x00\x00\x00" ++ "\x2a\x00\x00\x00";
    const file: File = try .open(bytes, null);
    const d = try file.directory(file.first);
    try testing.expectEqual(@as(u64, 42), d.next);
    try testing.expectEqual(@as(?u64, 3), d.number(256));
    try testing.expectEqualStrings("five!", d.field(257).?.data);
    for ([_]u16{ 258, 259, 260 }) |tag| try testing.expectEqual(@as(?Field, null), d.field(tag));
    // Without the link it is the last; cut before its fields it is none.
    var short = file;
    short.bytes = bytes[0 .. bytes.len - 4];
    try testing.expectEqual(@as(u64, 0), (try short.directory(14)).next);
    short.bytes = bytes[0 .. bytes.len - 5];
    try testing.expectError(error.Invalid, short.directory(14));
    try testing.expectError(error.Truncated, file.directory(bytes.len - 1));
    try testing.expectError(error.Truncated, file.directory(std.math.maxInt(u64)));
}
