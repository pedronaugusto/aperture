//! TIFF: files libtiff wrote in every coding, layout and kind of sample, read as
//! the pixels they were made of; files made here for what libtiff refuses to
//! write; and aperture's own, read back.

const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const gen = shakedown.gen;
const aperture = @import("../aperture.zig");
const tiff = aperture.tiff;

const Entry = struct { name: []const u8, file: []const u8, verdict: []const u8 };

const Corpus = struct {
    body: []const u8,

    fn open() Corpus {
        const all = @embedFile("tiff.corpus");
        return .{ .body = all[std.mem.find(u8, all, "\n\n").? + 2 ..] };
    }

    fn next(c: *Corpus) ?Entry {
        if (c.body.len == 0) return null;
        var fields: [3][]const u8 = undefined;
        for (&fields) |*f| {
            const n = std.mem.readInt(u32, c.body[0..4], .little);
            f.* = c.body[4..][0..n];
            c.body = c.body[4 + n ..];
        }
        return .{ .name = fields[0], .file = fields[1], .verdict = fields[2] };
    }
};

/// An RGBA picture of 16 bits, its pixels not set.
fn blank(width: aperture.Dimension, height: aperture.Dimension) !aperture.Image {
    const stride = aperture.PixelFormat.rgba16.rowBytes(width.raw());
    return .{ .gpa = testing.allocator, .width = width, .height = height, .format = .rgba16, .stride = stride, .pixels = try testing.allocator.alloc(u8, (try stride.mul(height.raw())).raw()) };
}

fn expectVerdict(want: []const u8, width: u32, height: u32, pixels: []const u8) !void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(pixels, &digest, .{});
    var buf: [100]u8 = undefined;
    try testing.expectEqualStrings(want, try std.mem.print(&buf, "{d} {d} {x}", .{ width, height, &digest }));
}

test "files libtiff wrote are the pixels they were made of, bit for bit" {
    var corpus: Corpus = .open();
    var files: usize = 0;
    while (corpus.next()) |entry| {
        errdefer std.debug.print("{s}\n", .{entry.name});
        files += 1;
        try testing.expectEqual(@as(?aperture.Format, .tiff), aperture.detect(entry.file));
        var r: std.Io.Reader = .fixed(entry.file);
        if (std.mem.startsWith(u8, entry.name, "float")) {
            var got = try aperture.decodeFloat(testing.allocator, testing.io, &r, .rgba32f, .{});
            defer got.deinit();
            try expectVerdict(entry.verdict, got.width.raw(), got.height.raw(), got.pixels);
            // As `render` shows it.
            var shown = try blank(got.width, got.height);
            defer shown.deinit();
            try aperture.render(shown.mutable(), got.view(), .{});
            r = .fixed(entry.file);
            var image = try aperture.decode(testing.allocator, testing.io, &r, .rgba16, .{});
            defer image.deinit();
            try testing.expectEqualSlices(u8, shown.pixels, image.pixels);
            continue;
        }
        var got = try aperture.decode(testing.allocator, testing.io, &r, .rgba16, .{});
        defer got.deinit();
        try expectVerdict(entry.verdict, got.width.raw(), got.height.raw(), got.pixels);
        // Its own format holds all of it.
        r = .fixed(entry.file);
        var d: tiff.Decoder = try .init(testing.allocator, &r, .{});
        defer d.deinit();
        var native = try d.decode(testing.io, d.info().native);
        defer native.deinit();
        var again = try blank(native.width, native.height);
        defer again.deinit();
        try aperture.convert(again.mutable(), native.view(), .{});
        try testing.expectEqualSlices(u8, got.pixels, again.pixels);
        // Of whole numbers it has no light but what it shows.
        try testing.expectError(error.Unsupported, d.decodeFloatPage(testing.io, 0, .rgba16f));
    }
    try testing.expectEqual(@as(usize, 77), files);
}

/// A TIFF put together a field at a time.
const Made = struct {
    const Field = struct { tag: u16, kind: u16 = 4, count: u32 = 1, value: u32 };

    out: std.Io.Writer.Allocating,

    /// A file whose first 8 bytes say its directory lies at `first`.
    fn init(first: u32) !Made {
        var m: Made = .{ .out = .init(testing.allocator) };
        try m.out.writer.writeAll("II\x2a\x00");
        try m.out.writer.writeInt(u32, first, .little);
        return m;
    }

    fn deinit(m: *Made) void {
        m.out.deinit();
    }

    /// A directory here.
    fn directory(m: *Made, fields: []const Field, next: u32) !void {
        const w = &m.out.writer;
        try w.writeInt(u16, @intCast(fields.len), .little);
        for (fields) |f| {
            try w.writeInt(u16, f.tag, .little);
            try w.writeInt(u16, f.kind, .little);
            try w.writeInt(u32, f.count, .little);
            try w.writeInt(u32, f.value, .little);
        }
        try w.writeInt(u32, next, .little);
    }

    fn decoder(m: *Made, r: *std.Io.Reader, options: tiff.DecodeOptions) tiff.InitError!tiff.Decoder {
        r.* = .fixed(m.out.written());
        return .init(testing.allocator, r, options);
    }
};

/// Two pixels by two of gray in 8 bits, one strip of four bytes at 8.
const small = [_]Made.Field{
    .{ .tag = 256, .value = 2 }, .{ .tag = 257, .value = 2 }, .{ .tag = 258, .value = 8 }, .{ .tag = 259, .value = 1 }, .{ .tag = 262, .value = 1 },
    .{ .tag = 273, .value = 8 }, .{ .tag = 277, .value = 1 }, .{ .tag = 278, .value = 2 }, .{ .tag = 279, .value = 4 },
};

/// `small` with `field` in place of its own, or beside them.
fn with(field: Made.Field) [small.len + 1]Made.Field {
    var out: [small.len + 1]Made.Field = undefined;
    out[0..small.len].* = small;
    // One that says nothing, where none is added.
    out[small.len] = .{ .tag = 65000, .value = 0 };
    for (out[0..small.len]) |*f| if (f.tag == field.tag) {
        f.* = field;
        return out;
    };
    out[small.len] = field;
    return out;
}

fn madeOf(fields: []const Made.Field) !Made {
    var m: Made = try .init(12);
    errdefer m.deinit();
    try m.out.writer.writeAll(&.{ 10, 20, 30, 40 });
    try m.directory(fields, 0);
    return m;
}

test "a field that is missing, breaks its rules or is not read is refused by name" {
    const Case = struct { field: Made.Field, err: tiff.ReadError, reason: aperture.Diagnostic.Reason };
    // A tag of `small` renamed is one that is missing.
    for ([_]Case{
        .{ .field = .{ .tag = 256, .value = 0 }, .err = error.Invalid, .reason = .dimensions },
        .{ .field = .{ .tag = 257, .kind = 2, .value = 2 }, .err = error.Invalid, .reason = .tiff_field },
        .{ .field = .{ .tag = 258, .value = 24 }, .err = error.Unsupported, .reason = .tiff_samples },
        .{ .field = .{ .tag = 258, .value = 300 }, .err = error.Unsupported, .reason = .tiff_samples },
        .{ .field = .{ .tag = 258, .kind = 3, .count = 2, .value = 0x0004_0008 }, .err = error.Unsupported, .reason = .tiff_samples },
        .{ .field = .{ .tag = 259, .value = 6 }, .err = error.Unsupported, .reason = .tiff_compression },
        .{ .field = .{ .tag = 259, .value = 1 << 16 }, .err = error.Invalid, .reason = .tiff_compression },
        // Fax codings are of one bit.
        .{ .field = .{ .tag = 259, .value = 4 }, .err = error.Unsupported, .reason = .tiff_samples },
        .{ .field = .{ .tag = 262, .value = 8 }, .err = error.Unsupported, .reason = .tiff_colour },
        .{ .field = .{ .tag = 262, .value = 2 }, .err = error.Invalid, .reason = .tiff_samples },
        // A palette that is not there.
        .{ .field = .{ .tag = 262, .value = 3 }, .err = error.Invalid, .reason = .tiff_field },
        .{ .field = .{ .tag = 273, .value = 60000 }, .err = error.Truncated, .reason = .tiff_block },
        .{ .field = .{ .tag = 278, .value = 0 }, .err = error.Invalid, .reason = .tiff_field },
        // Two strips, of which one is listed; and one of too few bytes.
        .{ .field = .{ .tag = 278, .value = 1 }, .err = error.Invalid, .reason = .tiff_block },
        .{ .field = .{ .tag = 279, .value = 3 }, .err = error.Truncated, .reason = .tiff_block },
        .{ .field = .{ .tag = 339, .value = 2 }, .err = error.Unsupported, .reason = .tiff_samples },
        .{ .field = .{ .tag = 339, .value = 3 }, .err = error.Unsupported, .reason = .tiff_samples },
        // Tiles without a height.
        .{ .field = .{ .tag = 322, .value = 16 }, .err = error.Invalid, .reason = .tiff_field },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case.field});
        var m = try madeOf(&with(case.field));
        defer m.deinit();
        var diagnostic: aperture.Diagnostic = .{};
        var r: std.Io.Reader = .fixed(m.out.written());
        try testing.expectError(case.err, aperture.decode(testing.allocator, testing.io, &r, .gray8, .{ .diagnostic = &diagnostic }));
        try testing.expectEqual(case.reason, diagnostic.reason);
    }
}

test "what a file leaves out has its value, a strip without bytes is black, and one without a count goes on" {
    const Case = struct { field: Made.Field, want: [4]u8 };
    for ([_]Case{
        .{ .field = .{ .tag = 65001, .value = 0 }, .want = .{ 10, 20, 30, 40 } },
        .{ .field = .{ .tag = 279, .value = 0 }, .want = .{ 0, 0, 0, 0 } },
        // A count of a type that no reader reads is none.
        .{ .field = .{ .tag = 279, .kind = 12, .value = 0 }, .want = .{ 10, 20, 30, 40 } },
        // Fewer rows to a strip than fit u32, more than the page has.
        .{ .field = .{ .tag = 278, .value = 0xffff_ffff }, .want = .{ 10, 20, 30, 40 } },
        .{ .field = .{ .tag = 262, .value = 0 }, .want = .{ 245, 235, 225, 215 } },
    }) |case| {
        var m = try madeOf(&with(case.field));
        defer m.deinit();
        var r: std.Io.Reader = .fixed(m.out.written());
        var image = try aperture.decode(testing.allocator, testing.io, &r, .gray8, .{});
        defer image.deinit();
        try testing.expectEqualSlices(u8, &case.want, image.pixels);
    }
}

test "a page's orientation and its density are the file's" {
    for (1..9) |v| {
        var m = try madeOf(&with(.{ .tag = 274, .value = @intCast(v) }));
        defer m.deinit();
        var r: std.Io.Reader = undefined;
        var d = try m.decoder(&r, .{});
        defer d.deinit();
        const names = [_]aperture.Info.Orientation{ .normal, .mirror_horizontal, .rotate_180, .mirror_vertical, .transpose, .rotate_90, .transverse, .rotate_270 };
        try testing.expectEqual(names[v - 1], d.info().orientation);
    }
    const Case = struct { ratio: [2]u32, unit: u32, want: ?aperture.Density };
    for ([_]Case{
        .{ .ratio = .{ 300, 1 }, .unit = 2, .want = .{ .x = .literal(300), .y = .literal(300), .unit = .inch } },
        .{ .ratio = .{ 7201, 100 }, .unit = 2, .want = .{ .x = .literal(72), .y = .literal(72), .unit = .inch } },
        .{ .ratio = .{ 118, 1 }, .unit = 3, .want = .{ .x = .literal(118), .y = .literal(118), .unit = .centimetre } },
        .{ .ratio = .{ 2835, 100 }, .unit = 3, .want = .{ .x = .literal(2835), .y = .literal(2835), .unit = .metre } },
        // Square pixels of no size, none, and one over nothing.
        .{ .ratio = .{ 1, 1 }, .unit = 1, .want = null },
        .{ .ratio = .{ 0, 1 }, .unit = 2, .want = null },
        .{ .ratio = .{ 5, 0 }, .unit = 2, .want = null },
    }) |case| {
        var m: Made = try .init(20);
        defer m.deinit();
        try m.out.writer.writeAll(&.{ 10, 20, 30, 40 });
        for (case.ratio) |v| try m.out.writer.writeInt(u32, v, .little);
        try m.directory(&(small ++ [_]Made.Field{ .{ .tag = 282, .kind = 5, .value = 12 }, .{ .tag = 283, .kind = 5, .value = 12 }, .{ .tag = 296, .value = case.unit } }), 0);
        var r: std.Io.Reader = undefined;
        var d = try m.decoder(&r, .{});
        defer d.deinit();
        try testing.expectEqualDeep(case.want, d.info().density);
    }
}

test "every page is read by its number, and a chain that comes back is refused" {
    const len = 2 + (12 * small.len) + 4;
    var m: Made = try .init(12);
    defer m.deinit();
    try m.out.writer.writeAll(&.{ 10, 20, 30, 40 });
    try m.directory(&small, 12 + len);
    var narrow = small;
    narrow[0].value = 1;
    try m.directory(&narrow, 60000);
    var r: std.Io.Reader = undefined;
    {
        // What the last one points at is not there: it is the last.
        var d = try m.decoder(&r, .{});
        defer d.deinit();
        try testing.expectEqual(@as(usize, 2), d.pages);
        try testing.expectEqual(@as(u32, 1), (try d.pageInfo(1)).width.raw());
        var second = try d.decodePage(testing.io, 1, .gray8);
        defer second.deinit();
        try testing.expectEqualSlices(u8, &.{ 10, 20 }, second.pixels);
    }
    var diagnostic: aperture.Diagnostic = .{};
    try testing.expectError(error.TooLarge, m.decoder(&r, .{ .limits = .{ .frames = .fromRaw(1) }, .diagnostic = &diagnostic }));
    try testing.expectEqual(aperture.Diagnostic.Reason.limit, diagnostic.reason);
    // Back to the first.
    std.mem.writeInt(u32, m.out.written()[12 + len + len - 4 ..][0..4], 12, .little);
    try testing.expectError(error.Invalid, m.decoder(&r, .{ .diagnostic = &diagnostic }));
    try testing.expectEqual(aperture.Diagnostic.Reason.tiff_directory, diagnostic.reason);
}

test "a page is held to the limits, its blocks' pixels and the file's bytes counted" {
    var m = try madeOf(&small);
    defer m.deinit();
    var r: std.Io.Reader = undefined;
    try testing.expectError(error.TooLarge, m.decoder(&r, .{ .limits = .{ .pixels = .fromRaw(3) } }));
    try testing.expectError(error.TooLarge, m.decoder(&r, .{ .limits = .{ .work = .fromRaw(3) } }));
    try testing.expectError(error.TooLarge, m.decoder(&r, .{ .limits = .{ .memory = .fromRaw(m.out.written().len - 1) } }));
    // One tile of 2^40 pixels for a page of four.
    var tiled = try madeOf(&(small ++ [_]Made.Field{ .{ .tag = 322, .value = 1 << 20 }, .{ .tag = 323, .value = 1 << 20 } }));
    defer tiled.deinit();
    try testing.expectError(error.TooLarge, tiled.decoder(&r, .{}));
    // Its pages' places, the picture, the strip and two rows of it.
    var d = try m.decoder(&r, .{ .limits = .{ .memory = .fromRaw(m.out.written().len + 32 + 4 + 4 + 2 + 2) } });
    defer d.deinit();
    try testing.expectError(error.TooLarge, d.decode(testing.io, .rgba16));
    // What a decode that ended took is given back.
    for (0..3) |_| {
        var image = try d.decode(testing.io, .gray8);
        image.deinit();
    }
}

test "every allocation refused gives back what it had, and a file cut anywhere is refused" {
    var corpus: Corpus = .open();
    while (corpus.next()) |entry| {
        try testing.checkAllAllocationFailures(testing.allocator, struct {
            fn run(gpa: std.mem.Allocator, file: []const u8) !void {
                var r: std.Io.Reader = .fixed(file);
                var got = try aperture.decode(gpa, testing.io, &r, .rgba8, .{});
                got.deinit();
            }
        }.run, .{entry.file});
    }
    var m = try madeOf(&small);
    defer m.deinit();
    const whole = m.out.written();
    for (0..whole.len) |n| {
        var r: std.Io.Reader = .fixed(whole[0..n]);
        // The four bytes that say where the next page is may be missing.
        if (aperture.decode(testing.allocator, testing.io, &r, .gray8, .{ .format = .tiff })) |got| {
            var image = got;
            image.deinit();
            try testing.expect(n >= whole.len - 4);
        } else |err| try testing.expect(err == error.Truncated or err == error.Invalid);
    }
}

/// A file of the corpus with bytes changed: pictures, or a refusal by name,
/// within the memory limit.
fn damaged(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var corpus: Corpus = .open();
    for (0..gen.intRange(s, usize, 0, 76)) |_| _ = corpus.next();
    const file = try case.gpa.dupe(u8, corpus.next().?.file);
    // The directory is where the numbers are, and it is the file's last part.
    const late = gen.boolean(s);
    for (0..gen.intRange(s, usize, 1, 6)) |_| {
        const at = gen.intRange(s, usize, if (late) file.len -| 260 else 4, file.len - 1);
        file[at] = if (gen.boolean(s)) gen.int(s, u8) else file[at] ^ (@as(u8, 1) << gen.int(s, u3));
    }
    var r: std.Io.Reader = .fixed(file);
    readAll(&r) catch |err| switch (err) {
        error.Invalid, error.Truncated, error.TooLarge, error.Unsupported => {},
        else => return err,
    };
}

/// Every page's picture, and its light where it has any.
fn readAll(r: *std.Io.Reader) !void {
    var d: tiff.Decoder = try .init(testing.allocator, r, .{ .limits = .{ .memory = .literal("16MiB"), .pixels = .fromRaw(1 << 20) } });
    defer d.deinit();
    for (0..@min(d.pages, 4)) |i| {
        const info = try d.pageInfo(i);
        var image = try d.decodePage(testing.io, i, info.native);
        image.deinit();
        if (info.float == null) continue;
        var light = try d.decodeFloatPage(testing.io, i, .rgba16f);
        light.deinit();
    }
}

test "fuzz: damaged TIFFs are pictures or refused by name, within the memory limit" {
    try shakedown.check(testing.allocator, {}, damaged, .{ .cases = 6000, .seed = 0x71ff });
}

const formats = std.enums.values(aperture.PixelFormat);

/// Up to three pages of any format, by any compression, written and read back.
fn written(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var e: tiff.Encoder = .init(testing.allocator, &out.writer);
    defer e.deinit();
    var pages: [3]aperture.View = undefined;
    const count = gen.intRange(s, usize, 1, 3);
    for (pages[0..count]) |*page| {
        page.* = try picture(case);
        try e.addPage(page.*, chosen(s));
    }
    try e.finish();

    var r: std.Io.Reader = .fixed(out.written());
    var d: tiff.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    try testing.expectEqual(count, d.pages);
    for (pages[0..count], 0..) |page, i| {
        var got = try d.decodePage(testing.io, i, .rgba16);
        defer got.deinit();
        try testing.expectEqual(page.width, got.width);
        try testing.expectEqual(page.height, got.height);
        var want = try blank(page.width, page.height);
        defer want.deinit();
        try aperture.convert(want.mutable(), page, .{});
        try testing.expectEqualSlices(u8, want.pixels, got.pixels);
    }
}

fn chosen(s: *shakedown.Source) tiff.EncodeOptions {
    return .{ .compression = gen.enumValue(s, tiff.Compression), .predictor = gen.boolean(s) };
}

fn picture(case: *shakedown.Case) !aperture.View {
    const s = case.source;
    const format = gen.oneOf(s, aperture.PixelFormat, formats);
    // Past a strip now and then.
    const width = gen.intRange(s, u32, 1, if (gen.intRange(s, u8, 0, 9) == 0) 700 else 40);
    const height = gen.intRange(s, u32, 1, if (width > 40) 60 else 40);
    const stride = format.rowBytes(width);
    const pixels = try case.gpa.alloc(u8, (try stride.mul(height)).raw());
    const kind = gen.intRange(s, u8, 0, 2);
    const seed = gen.int(s, u32);
    var prng: std.Random.DefaultPrng = .init(seed);
    for (pixels, 0..) |*p, i| p.* = switch (kind) {
        0 => prng.random().int(u8),
        1 => @truncate(i / 7),
        else => @truncate(seed),
    };
    if (format == .rgba8_premultiplied or format == .bgra8_premultiplied) {
        var at: usize = 0;
        while (at < pixels.len) : (at += 4) for (pixels[at..][0..3]) |*c| {
            c.* = @min(c.*, pixels[at + 3]);
        };
    }
    const palette = try case.gpa.alloc([4]u8, 256);
    const clear = gen.boolean(s);
    for (palette) |*c| c.* = .{ prng.random().int(u8), prng.random().int(u8), prng.random().int(u8), if (clear) prng.random().int(u8) else 255 };
    return .{ .width = try .init(width), .height = try .init(height), .format = format, .stride = stride, .pixels = pixels, .palette = if (format == .indexed8) palette else null };
}

test "any pictures written as a TIFF's pages are the same again" {
    try shakedown.check(testing.allocator, {}, written, .{ .cases = 500, .seed = 0x7e57 });
}

/// Any floats written, and read back bit for bit.
fn lightWritten(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const format = gen.enumValue(s, aperture.FloatImage.Format);
    const width = gen.intRange(s, u32, 1, 40);
    const height = gen.intRange(s, u32, 1, 30);
    const bytes = try case.gpa.alloc(u8, format.rowBytes(width).raw() * height);
    var prng: std.Random.DefaultPrng = .init(gen.int(s, u32));
    prng.random().bytes(bytes);
    var image: aperture.FloatImage.Mutable = .{ .width = try .init(width), .height = try .init(height), .format = format, .stride = format.rowBytes(width), .pixels = bytes };
    if (gen.boolean(s)) for (0..height) |y| for (0..width) |x| switch (format) {
        .rgba16f => image.row(y)[8 * x + 6 ..][0..2].* = @bitCast(@as(f16, 1)),
        .rgba32f => image.row(y)[16 * x + 12 ..][0..4].* = @bitCast(@as(f32, 1)),
    };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try tiff.encodeFloat(testing.allocator, &out.writer, image.view(), chosen(s));
    var r: std.Io.Reader = .fixed(out.written());
    var back = try aperture.decodeFloat(testing.allocator, testing.io, &r, .rgba32f, .{});
    defer back.deinit();
    for (0..height) |y| for (0..width) |x| for (image.view().get(x, y), back.view().get(x, y)) |v, got| {
        if (std.math.isNan(v)) try testing.expect(std.math.isNan(got)) else try testing.expectEqual(@as(u32, @bitCast(v)), @as(u32, @bitCast(got)));
    };
}

test "any light written as a TIFF is its floats again" {
    try shakedown.check(testing.allocator, {}, lightWritten, .{ .cases = 400, .seed = 0xf10a7 });
}

/// Three by two of RGB.
const rgb = [18]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18 };
const rgb_view: aperture.View = .{ .width = .literal(3), .height = .literal(2), .format = .rgb8, .stride = .fromRaw(9), .pixels = &rgb };

test "a page's directory stands before its pixels, and the next page's place in it" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var e: tiff.Encoder = .init(testing.allocator, &out.writer);
    defer e.deinit();
    try testing.expectError(error.NoPages, e.finish());
    try e.addPage(rgb_view, .{ .compression = .none });
    // Whether there is another is not known yet.
    try testing.expectEqual(@as(usize, 0), out.written().len);
    try e.addPage(rgb_view, .{ .compression = .packbits });
    try e.finish();
    // Nine fields, their three depths, and 18 bytes.
    const page = 2 + (9 * 12) + 4 + 6 + 18;
    try testing.expectEqualSlices(u8, "II\x2a\x00\x08\x00\x00\x00" ++ "\x09\x00" ++
        "\x00\x01\x04\x00\x01\x00\x00\x00\x03\x00\x00\x00" ++ "\x01\x01\x04\x00\x01\x00\x00\x00\x02\x00\x00\x00" ++
        "\x02\x01\x03\x00\x03\x00\x00\x00\x7a\x00\x00\x00" ++ "\x03\x01\x03\x00\x01\x00\x00\x00\x01\x00\x00\x00" ++
        "\x06\x01\x03\x00\x01\x00\x00\x00\x02\x00\x00\x00" ++ "\x11\x01\x04\x00\x01\x00\x00\x00\x80\x00\x00\x00" ++
        "\x15\x01\x03\x00\x01\x00\x00\x00\x03\x00\x00\x00" ++ "\x16\x01\x04\x00\x01\x00\x00\x00\x02\x00\x00\x00" ++
        "\x17\x01\x04\x00\x01\x00\x00\x00\x12\x00\x00\x00" ++ [_]u8{ 8 + page, 0, 0, 0 } ++
        "\x08\x00\x08\x00\x08\x00" ++ rgb, out.written()[0 .. 8 + page]);
}

test "profile, XMP and density written are read again, and what does not fit is refused" {
    var profile: [131]u8 = @splat(7);
    profile[0..4].* = .{ 0, 0, 0, 131 };
    profile[16..20].* = "RGB ".*;
    profile[36..40].* = "acsp".*;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for ([_]aperture.Density{
        .{ .x = .literal(300), .y = .literal(150), .unit = .inch },
        .{ .x = .literal(2835), .y = .literal(5670), .unit = .metre },
        .{ .x = .literal(118), .y = .literal(118), .unit = .centimetre },
        .{ .x = .literal(1), .y = .literal(2), .unit = .aspect },
    }) |density| {
        out.clearRetainingCapacity();
        try tiff.encode(testing.allocator, &out.writer, rgb_view, .{ .icc = &profile, .xmp = "<x:xmpmeta/>", .density = density });
        var r: std.Io.Reader = .fixed(out.written());
        var d: tiff.Decoder = try .init(testing.allocator, &r, .{});
        defer d.deinit();
        try testing.expectEqualSlices(u8, &profile, d.info().icc.?);
        try testing.expectEqualStrings("<x:xmpmeta/>", d.info().xmp.?);
        try testing.expectEqualDeep(@as(?aperture.Density, density), d.info().density);
        try testing.expectEqual(aperture.PixelFormat.rgb8, d.info().native);
    }
    profile[16..20].* = "GRAY".*;
    out.clearRetainingCapacity();
    try testing.expectError(error.UnsupportedProfile, tiff.encode(testing.allocator, &out.writer, rgb_view, .{ .icc = &profile }));
    const light: aperture.FloatImage.View = .{ .width = .literal(1), .height = .literal(1), .format = .rgba16f, .stride = .fromRaw(8), .pixels = &@as([8]u8, @splat(0)) };
    try testing.expectError(error.UnsupportedProfile, tiff.encodeFloat(testing.allocator, &out.writer, light, .{ .icc = &profile }));
    try testing.expectEqual(@as(usize, 0), out.written().len);
}

test "a writer gives back what it had where an allocation is refused, and says where its output fails" {
    for (std.enums.values(tiff.Compression)) |compression| {
        try testing.checkAllAllocationFailures(testing.allocator, struct {
            fn run(gpa: std.mem.Allocator, how: tiff.Compression) !void {
                var room: [4096]u8 = undefined;
                var w: std.Io.Writer = .fixed(&room);
                var e: tiff.Encoder = .init(gpa, &w);
                defer e.deinit();
                for (0..2) |_| try e.addPage(rgb_view, .{ .compression = how });
                const light: aperture.FloatImage.View = .{ .width = .literal(1), .height = .literal(1), .format = .rgba16f, .stride = .fromRaw(8), .pixels = &@as([8]u8, @splat(0)) };
                try e.addFloatPage(light, .{ .compression = how });
                try e.finish();
            }
        }.run, .{compression});
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try tiff.encode(testing.allocator, &out.writer, rgb_view, .{ .compression = compression });
        var room: [4096]u8 = undefined;
        for (0..out.written().len) |n| {
            var w: std.Io.Writer = .fixed(room[0..n]);
            try testing.expectError(error.WriteFailed, tiff.encode(testing.allocator, &w, rgb_view, .{ .compression = compression }));
        }
    }
}
