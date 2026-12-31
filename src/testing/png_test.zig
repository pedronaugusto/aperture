//! PNG through aperture's own encoder and decoder: every pixel format
//! round-trips, reduced or not, in every mode; the decoder refuses what
//! breaks PNG's rules with the reason named, and charges the limits before
//! it allocates.

const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const aperture = @import("../aperture.zig");
const pixel = @import("../pixel.zig");
const aegis = @import("aegis");

/// An image of `format` whose pixels the generator draws, kept to what the
/// format holds (gray where gray, opaque where no alpha).
fn randomImage(gpa: std.mem.Allocator, r: std.Random, format: aperture.PixelFormat, w: u32, h: u32, kind: u2) !aperture.Image {
    const stride = format.rowBytes(w);
    const pixels = try gpa.alloc(u8, (try stride.mul(h)).raw());
    switch (kind) {
        0 => r.bytes(pixels),
        // Flat areas and runs, where reduction and filters matter.
        1 => for (pixels, 0..) |*b, i| {
            b.* = @truncate(i / 7);
        },
        // Every sample an 8-bit one widened (16-bit formats reduce).
        2 => for (pixels, 0..) |*b, i| {
            b.* = @truncate((i / 2) *% 37);
        },
        3 => @memset(pixels, 0xff),
    }
    if (premultiplied(format)) {
        var i: usize = 0;
        while (i < pixels.len) : (i += 4) pixels[i..][0..4].* = pixel.premultiply(pixels[i..][0..4].*);
    }
    var palette: ?[]const [4]u8 = null;
    if (format == .indexed8) {
        const p = try gpa.alloc([4]u8, 256);
        for (p) |*e| r.bytes(e);
        palette = p;
    }
    return .{ .gpa = gpa, .width = try .init(w), .height = try .init(h), .format = format, .stride = stride, .pixels = pixels, .palette = palette };
}

/// Whether a format's colours are multiplied by its alpha: the alpha last,
/// whichever colour is first, so both are drawn and compared alike.
fn premultiplied(format: aperture.PixelFormat) bool {
    return format == .rgba8_premultiplied or format == .bgra8_premultiplied;
}

fn encoded(gpa: std.mem.Allocator, image: aperture.View, options: aperture.png.EncodeOptions) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try aperture.png.encode(gpa, &out.writer, image, options);
    return out.toOwnedSlice();
}

fn decoded(gpa: std.mem.Allocator, bytes: []const u8, want: aperture.PixelFormat, options: aperture.DecodeOptions) !aperture.Image {
    var r: std.Io.Reader = .fixed(bytes);
    return aperture.decode(gpa, testing.io, &r, want, options);
}

test "every pixel format round-trips through PNG, reduced or not, in every mode" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(0xa9e7);
    for (std.enums.values(aperture.PixelFormat)) |format| for ([_][2]u32{ .{ 1, 1 }, .{ 3, 2 }, .{ 17, 9 }, .{ 64, 33 } }) |size| for (0..4) |kind| {
        const image = try randomImage(gpa, prng.random(), format, size[0], size[1], @intCast(kind));
        for (std.enums.values(aperture.png.EncodeMode)) |mode| for ([_]bool{ false, true }) |reduce| {
            const bytes = try encoded(gpa, image.view(), .{ .mode = mode, .reduce = reduce });
            const back = try decoded(gpa, bytes, format, .{});
            try testing.expectEqual(image.width, back.width);
            try testing.expectEqual(image.height, back.height);
            if (premultiplied(format)) {
                // Straight in the file: a colour of alpha 0 is lost, and the
                // rest come back within rounding.
                for (image.pixels, back.pixels, 0..) |a, b, i| {
                    if (i % 4 != 3 and image.pixels[i - i % 4 + 3] == 0) continue;
                    try testing.expect(@max(a, b) - @min(a, b) <= 1);
                }
            } else {
                try testing.expectEqualSlices(u8, image.pixels, back.pixels);
            }
            if (format == .indexed8) try testing.expectEqualSlices([4]u8, image.palette.?, back.palette.?);
        };
    };
}

test "a PNG is written at the level and with the filter asked for" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(0x1e4e1);
    // Gray of 4 bits, a palette, and colour of 8 and 16 bits.
    for ([_]aperture.PixelFormat{ .gray8, .indexed8, .rgb8, .rgba16 }, 0..) |format, kind| {
        const image = try randomImage(gpa, prng.random(), format, 70, 40, 1);
        if (kind == 0) for (image.pixels, 0..) |*p, i| {
            p.* = @intCast(17 * ((i / 7) % 16));
        };
        for (std.enums.values(aperture.png.Filter)) |filter| for ([_]aperture.png.Level{ .literal(0), .literal(1), .literal(9), .literal(12) }) |level| {
            const options: aperture.png.EncodeOptions = .{ .level = level, .filter = filter };
            var rows: std.Io.Writer.Allocating = .init(gpa);
            var e: aperture.png.Encoder = try .init(gpa, &rows.writer, .{ .width = image.width, .height = image.height, .format = format, .palette = image.palette }, options);
            defer e.deinit();
            try e.writeRows(image.pixels, image.stride);
            _ = try e.finish();
            for ([_][]const u8{ try encoded(gpa, image.view(), options), rows.written() }) |file| {
                const back = try decoded(gpa, file, format, .{});
                try testing.expectEqualSlices(u8, image.pixels, back.pixels);
                for (try filtersOf(gpa, file)) |f| switch (filter) {
                    .least => try testing.expect(f < 5),
                    else => try testing.expectEqual(@backingInt(filter), f),
                };
            }
        };
        const plain = try filtersOf(gpa, try encoded(gpa, image.view(), .{}));
        if (kind < 2) try testing.expect(std.mem.allEqual(u8, plain, 0));
    }
}

/// The filter byte of each row of a PNG that is not interlaced.
fn filtersOf(gpa: std.mem.Allocator, file: []const u8) ![]u8 {
    var packed_: std.ArrayList(u8) = .empty;
    var at: usize = 8;
    while (at < file.len) {
        const len = std.mem.readInt(u32, file[at..][0..4], .big);
        if (std.mem.eql(u8, file[at + 4 ..][0..4], "IDAT")) try packed_.appendSlice(gpa, file[at + 8 ..][0..len]);
        at += 12 + len;
    }
    var r: std.Io.Reader = .fixed(file);
    var d: aperture.png.Decoder = try .init(gpa, &r, .{});
    defer d.deinit();
    const row = 1 + d.header.rowBytes(d.header.width.raw());
    const raw = try gpa.alloc(u8, row * d.header.height.raw());
    var in: std.Io.Reader = .fixed(packed_.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var z: std.compress.flate.Decompress = .init(&in, .zlib, &window);
    try z.reader.readSliceAll(raw);
    const out = try gpa.alloc(u8, d.header.height.raw());
    for (out, 0..) |*f, y| f.* = raw[y * row];
    return out;
}

test "a reduced image is smaller and decodes to the same pixels in the source's format" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(5);
    // Gray, opaque, 8-bit content in RGBA16.
    var image = try randomImage(gpa, prng.random(), .rgba16, 40, 30, 3);
    const full = try encoded(gpa, image.view(), .{ .reduce = false });
    const small = try encoded(gpa, image.view(), .{});
    try testing.expect(small.len < full.len);
    var d: aperture.png.Decoder = undefined;
    var r: std.Io.Reader = .fixed(small);
    d = try .init(gpa, &r, .{});
    try testing.expectEqual(aperture.PixelFormat.gray8, d.info().native);
}

test "an indexed image is reduced to a depth that holds every index, those past its palette too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    for ([_][2]u8{ .{ 1, 1 }, .{ 2, 2 }, .{ 5, 4 }, .{ 16, 8 } }) |case| {
        const last, const depth = case;
        const indices = [_]u8{ 0, 1, 0, last };
        const view: aperture.View = .{ .width = .literal(2), .height = .literal(2), .format = .indexed8, .stride = .fromRaw(2), .pixels = &indices, .palette = &.{ .{ 10, 20, 30, 255 }, .{ 40, 50, 60, 255 } } };
        const bytes = try encoded(gpa, view, .{});
        try testing.expectEqual(depth, bytes[24]);
        const back = try decoded(gpa, bytes, .indexed8, .{});
        try testing.expectEqualSlices(u8, &indices, back.pixels);
        try testing.expectEqualSlices([4]u8, view.palette.?, back.palette.?);
    }
}

test "a file that is not a PNG, or whose header breaks PNG's rules, is refused with the reason" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(9);
    var image = try randomImage(gpa, prng.random(), .rgb8, 5, 5, 0);
    const good = try encoded(gpa, image.view(), .{});
    var diag: aperture.Diagnostic = .{};

    const not_png = try gpa.dupe(u8, good);
    not_png[1] = 'Q';
    try testing.expectError(error.Invalid, decoded(gpa, not_png, .rgb8, .{ .diagnostic = &diag }));
    try testing.expectEqual(aperture.Diagnostic.Reason.signature, diag.reason);

    // Colour type 1, with IHDR's CRC made right: the colour is refused.
    const colour = try gpa.dupe(u8, good);
    colour[8 + 8 + 9] = 1;
    fixCrc(colour, 8);
    try testing.expectError(error.Invalid, decoded(gpa, colour, .rgb8, .{ .diagnostic = &diag }));
    try testing.expectEqual(aperture.Diagnostic.Reason.png_colour, diag.reason);

    // A CRC not its chunk's.
    const crc = try gpa.dupe(u8, good);
    crc[8 + 8 + 13] ^= 1;
    try testing.expectError(error.Corrupt, decoded(gpa, crc, .rgb8, .{ .diagnostic = &diag }));
    try testing.expectEqual(aperture.Diagnostic.Reason.png_crc, diag.reason);

    // Every cut short of the whole file is refused, never read past.
    for (0..good.len - 12) |n| {
        if (decoded(gpa, good[0..n], .rgb8, .{})) |_| return error.TestUnexpectedResult else |err| switch (err) {
            error.Truncated, error.Invalid => {},
            else => return err,
        }
    }
}

test "an image past the pixel or memory limit is refused before its pixels are allocated" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(11);
    var image = try randomImage(gpa, prng.random(), .rgba8, 64, 64, 1);
    const bytes = try encoded(gpa, image.view(), .{});
    var diag: aperture.Diagnostic = .{};
    try testing.expectError(error.TooLarge, decoded(gpa, bytes, .rgba8, .{ .limits = .{ .pixels = .fromRaw(64 * 64 - 1) }, .diagnostic = &diag }));
    try testing.expectEqual(aperture.Diagnostic.Reason.limit, diag.reason);
    try testing.expectError(error.TooLarge, decoded(gpa, bytes, .rgba8, .{ .limits = .{ .memory = .fromRaw(64 * 64 * 4) } }));
    var ok = try decoded(testing.allocator, bytes, .rgba8, .{ .limits = .{ .memory = .fromRaw(64 * 64 * 4 * 3) } });
    ok.deinit();
}

test "pixel data past a band inflates whole into its rows, a cancel checked between bands" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(17);
    // 640 rows of 640 RGBA pixels: about 1.6 MiB of filtered rows, two bands.
    var image = try randomImage(gpa, prng.random(), .rgba8, 640, 640, 0);
    const bytes = try encoded(gpa, image.view(), .{ .mode = .fast });
    var whole = try decoded(testing.allocator, bytes, .rgba8, .{});
    defer whole.deinit();
    try testing.expectEqualSlices(u8, image.pixels, whole.pixels);
    // A cancel at any check is the caller's, and the decode stops there.
    var checks: u32 = 0;
    while (true) : (checks += 1) {
        const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{.{
            .at = .{ .nth = .{ .call = .checkCancel, .n = checks + 1 } },
            .fault = .cancel,
        }} });
        defer fio.deinit();
        var r: std.Io.Reader = .fixed(bytes);
        if (aperture.decode(testing.allocator, fio.io(), &r, .rgba8, .{})) |back| {
            var b = back;
            b.deinit();
            break;
        } else |err| try testing.expectEqual(error.Canceled, err);
    }
    // One check before each band at least.
    try testing.expect(checks >= 2);
}

test "tRNS's colour key is its samples' low bits, as many as the image's depth" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // Two pixels, and which of them the key makes clear.
    const Case = struct { format: aperture.PixelFormat, reduce: bool, pixels: []const u8, depth: u8, key: []const u8, clear: [2]bool };
    const cases = [_]Case{
        .{ .format = .gray8, .reduce = true, .pixels = &.{ 255, 0 }, .depth = 1, .key = "\xff\xff", .clear = .{ true, false } },
        .{ .format = .gray8, .reduce = false, .pixels = &.{ 255, 254 }, .depth = 8, .key = "\x01\xff", .clear = .{ true, false } },
        .{ .format = .rgb8, .reduce = false, .pixels = &.{ 255, 255, 255, 255, 255, 0 }, .depth = 8, .key = "\xff\xff\xff\xff\xff\xff", .clear = .{ true, false } },
        // Every bit of a 16-bit sample counts.
        .{ .format = .gray16, .reduce = false, .pixels = &.{ 0xff, 0x00, 0xff, 0x01 }, .depth = 16, .key = "\x01\xff", .clear = .{ false, true } },
    };
    for (cases) |case| {
        const view: aperture.View = .{ .width = .literal(2), .height = .literal(1), .format = case.format, .stride = case.format.rowBytes(2), .pixels = case.pixels };
        const plain = try encoded(gpa, view, .{ .reduce = case.reduce });
        try testing.expectEqual(case.depth, plain[24]);
        // tRNS before IDAT.
        const at = std.mem.find(u8, plain, "IDAT").? - 4;
        const keyed = try std.mem.concat(gpa, u8, &.{ plain[0..at], &.{ 0, 0, 0, @intCast(case.key.len) }, "tRNS", case.key, &.{ 0, 0, 0, 0 }, plain[at..] });
        fixCrc(keyed, at);
        const image = try decoded(gpa, keyed, .rgba8, .{});
        for (case.clear, 0..) |clear, i| try testing.expectEqual(@as(u8, if (clear) 0 else 255), image.pixels[i * 4 + 3]);
    }
}

test "an ICC profile is inflated whole, to the metadata limit and no further" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // The zlib stream of a clear column's rows in `fast` mode: Sub's filter
    // byte and four zeros each, some hundred times what it compresses to.
    const height = 20_000;
    const length = 5 * height;
    const pixels = try gpa.alloc(u8, 4 * height);
    @memset(pixels, 0);
    const column: aperture.View = .{ .width = .literal(1), .height = .literal(height), .format = .rgba8, .stride = .fromRaw(4), .pixels = pixels };
    const file = try encoded(gpa, column, .{ .mode = .fast, .reduce = false });
    const at = std.mem.find(u8, file, "IDAT").? - 4;
    const stream = file[at + 8 ..][0..std.mem.readInt(u32, file[at..][0..4], .big)];
    const profile = try gpa.alloc(u8, length);
    for (profile, 0..) |*b, i| b.* = @intFromBool(i % 5 == 0);
    try testing.expect(stream.len * 4 < length / 4);

    const flipped = try gpa.dupe(u8, stream);
    flipped[flipped.len - 1] ^= 1;
    const Case = struct { stream: []const u8, limit: u32, refused: ?anyerror };
    for ([_]Case{
        .{ .stream = stream, .limit = length, .refused = null },
        .{ .stream = stream, .limit = length - 1, .refused = error.TooLarge },
        .{ .stream = flipped, .limit = length, .refused = error.Corrupt },
        .{ .stream = stream[0 .. stream.len - 1], .limit = length, .refused = error.Invalid },
    }) |case| {
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(3 + case.stream.len), .big);
        // Its name, "p", and its compression method, 0.
        const with = try std.mem.concat(gpa, u8, &.{ file[0..at], &len, "iCCP", "p\x00\x00", case.stream, &.{ 0, 0, 0, 0 }, file[at..] });
        fixCrc(with, at);
        var r: std.Io.Reader = .fixed(with);
        const result = aperture.png.Decoder.init(testing.allocator, &r, .{ .limits = .{ .metadata = .fromRaw(case.limit) } });
        if (case.refused) |err| {
            try testing.expectError(err, result);
            continue;
        }
        var d = try result;
        defer d.deinit();
        try testing.expectEqualSlices(u8, profile, d.info().icc.?);
    }
}

/// A chunk of `kind` holding `data`, its CRC made.
fn chunkOf(gpa: std.mem.Allocator, kind: *const [4]u8, data: []const u8) ![]u8 {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    const chunk = try std.mem.concat(gpa, u8, &.{ &len, kind, data, &.{ 0, 0, 0, 0 } });
    fixCrc(chunk, 0);
    return chunk;
}

/// A PNG of one gray pixel with `chunks` after its IHDR.
fn withChunks(gpa: std.mem.Allocator, chunks: []const []const u8) ![]u8 {
    const dot: aperture.View = .{ .width = .literal(1), .height = .literal(1), .format = .gray8, .stride = .fromRaw(1), .pixels = &.{7} };
    const file = try encoded(gpa, dot, .{});
    // The signature's 8 bytes and IHDR's 25.
    return std.mem.concat(gpa, u8, &.{ file[0..33], try std.mem.concat(gpa, u8, chunks), file[33..] });
}

/// EXIF of an orientation of 6 (a quarter turn right).
const turned = "MM\x00\x2a\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x06\x00\x00";

test "what a PNG's chunks say of its colour, density and EXIF is handed on as PNG lays it out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // sRGB's primaries, as PNG's own table gives them for cHRM.
    var primaries: [32]u8 = undefined;
    for ([_]u32{ 31270, 32900, 64000, 33000, 30000, 60000, 15000, 6000 }, 0..) |v, i| std.mem.writeInt(u32, primaries[i * 4 ..][0..4], v, .big);
    const file = try withChunks(gpa, &.{
        try chunkOf(gpa, "cICP", &.{ 9, 16, 0, 1 }),
        try chunkOf(gpa, "sRGB", &.{1}),
        try chunkOf(gpa, "gAMA", &.{ 0, 0, 0xb1, 0x8f }),
        try chunkOf(gpa, "cHRM", &primaries),
        try chunkOf(gpa, "pHYs", &.{ 0, 0, 0x0b, 0x13, 0, 0, 0x2e, 0x23, 1 }),
        try chunkOf(gpa, "eXIf", turned),
        // The first of each is the file's.
        try chunkOf(gpa, "gAMA", &.{ 0, 1, 0x86, 0xa0 }),
        try chunkOf(gpa, "sRGB", &.{3}),
        try chunkOf(gpa, "pHYs", &.{ 0, 0, 0, 1, 0, 0, 0, 2, 0 }),
        try chunkOf(gpa, "eXIf", "II"),
    });
    var r: std.Io.Reader = .fixed(file);
    var d: aperture.png.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    const info = d.info();
    try testing.expectEqual(aperture.Info.Colour{
        .cicp = .{ .primaries = 9, .transfer = 16, .matrix = 0, .full_range = true },
        .srgb = true,
        .intent = .relative_colorimetric,
        .gamma = 45455,
        .primaries = .{ .white = .{ 31270, 32900 }, .red = .{ 64000, 33000 }, .green = .{ 30000, 60000 }, .blue = .{ 15000, 6000 } },
    }, info.colour);
    try testing.expectEqual(@as(?aperture.Density, .{ .x = .literal(2835), .y = .literal(11811), .unit = .metre }), info.density);
    try testing.expectEqualSlices(u8, turned, info.exif.?);
    try testing.expectEqual(aperture.Orientation.rotate_90, info.orientation);
    var image = try d.decode(testing.io, .gray8);
    defer image.deinit();
    try testing.expectEqualSlices(u8, &.{7}, image.pixels);
}

test "a PNG's chunk that is not as PNG has it says nothing, and the image decodes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const file = try withChunks(gpa, &.{
        try chunkOf(gpa, "cICP", &.{ 9, 16, 0, 2 }),
        try chunkOf(gpa, "cICP", &.{ 9, 16, 0 }),
        try chunkOf(gpa, "sRGB", &.{4}),
        try chunkOf(gpa, "sRGB", ""),
        try chunkOf(gpa, "gAMA", &.{ 0, 0, 0, 0 }),
        try chunkOf(gpa, "gAMA", &.{ 0, 0, 0, 1, 0 }),
        try chunkOf(gpa, "cHRM", &@as([31]u8, @splat(1))),
        try chunkOf(gpa, "cHRM", &@as([40]u8, @splat(1))),
        try chunkOf(gpa, "pHYs", &.{ 0, 0, 0, 1, 0, 0, 0, 2, 2 }),
        try chunkOf(gpa, "pHYs", &.{ 0, 0, 0, 0, 0, 0, 0, 2, 1 }),
        // Square pixels, of no length.
        try chunkOf(gpa, "pHYs", &.{ 0, 0, 0, 1, 0, 0, 0, 1, 0 }),
        try chunkOf(gpa, "eXIf", ""),
    });
    var r: std.Io.Reader = .fixed(file);
    var d: aperture.png.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    const info = d.info();
    try testing.expectEqual(aperture.Info.Colour{}, info.colour);
    try testing.expectEqual(@as(?aperture.Density, null), info.density);
    try testing.expectEqual(aperture.Orientation.normal, info.orientation);
    var image = try d.decode(testing.io, .gray8);
    defer image.deinit();
    try testing.expectEqualSlices(u8, &.{7}, image.pixels);
}

test "a PNG's EXIF is held to the metadata limit, and freed when memory runs out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const file = try withChunks(gpa, &.{try chunkOf(gpa, "eXIf", turned)});
    var diagnostic: aperture.Diagnostic = .{};
    var r: std.Io.Reader = .fixed(file);
    try testing.expectError(error.TooLarge, aperture.png.Decoder.init(testing.allocator, &r, .{ .limits = .{ .metadata = .fromRaw(turned.len - 1) }, .diagnostic = &diagnostic }));
    try testing.expectEqual(aperture.Diagnostic.Reason.limit, diagnostic.reason);
    try testing.expectEqual(@as(u64, 33), diagnostic.offset.raw());
    try testing.checkAllAllocationFailures(testing.allocator, decodeOnce, .{file});
}

/// One decode of `file`, for an allocator that fails.
fn decodeOnce(gpa: std.mem.Allocator, file: []const u8) !void {
    var r: std.Io.Reader = .fixed(file);
    var image = try aperture.decode(gpa, testing.io, &r, .rgba8, .{});
    image.deinit();
}

test "decode reads through a buffer of 12 bytes, and a Decoder through one of a byte" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(15);
    const image = try randomImage(gpa, prng.random(), .rgb8, 9, 7, 0);
    const calls = [_]testing.Reader.Call{.{ .buffer = try encoded(gpa, image.view(), .{}) }};
    var buffer: [12]u8 = undefined;
    var r: testing.Reader = .init(&buffer, &calls);
    const whole = try aperture.decode(gpa, testing.io, &r.interface, .rgb8, .{});
    try testing.expectEqualSlices(u8, image.pixels, whole.pixels);

    var byte: [1]u8 = undefined;
    var r1: testing.Reader = .init(&byte, &calls);
    var d: aperture.png.Decoder = try .init(gpa, &r1.interface, .{});
    defer d.deinit();
    const again = try d.decode(testing.io, .rgb8);
    try testing.expectEqualSlices(u8, image.pixels, again.pixels);
}

test "decoding allocates nothing it does not free" {
    var prng: std.Random.DefaultPrng = .init(13);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var image = try randomImage(arena.allocator(), prng.random(), .graya16, 9, 7, 0);
    const bytes = try encoded(arena.allocator(), image.view(), .{});
    var back = try decoded(testing.allocator, bytes, .rgba8, .{});
    back.deinit();
}

/// Recompute the CRC of the chunk at `at` after its data changed.
fn fixCrc(bytes: []u8, at: usize) void {
    const warp = @import("warp");
    const len = std.mem.readInt(u32, bytes[at..][0..4], .big);
    const crc = warp.crc32(0, bytes[at + 4 ..][0 .. 4 + len]);
    std.mem.writeInt(u32, bytes[at + 8 + len ..][0..4], crc, .big);
}

/// Any bytes, and encoded images cut and flipped: the decoder answers with
/// an image or a named error, never a crash, and never allocates past its
/// memory limit.
fn anyBytes(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var input: []u8 = undefined;
    if (shakedown.gen.boolean(s)) {
        input = try shakedown.gen.string(s, case.gpa, .{ .kind = .bytes, .max_len = 400, .average = 60 });
        if (input.len >= 8 and shakedown.gen.boolean(s)) @memcpy(input[0..8], "\x89PNG\r\n\x1a\n");
    } else {
        var prng: std.Random.DefaultPrng = .init(shakedown.gen.int(s, u64));
        const format = shakedown.gen.enumValue(s, aperture.PixelFormat);
        var image = try randomImage(case.gpa, prng.random(), format, shakedown.gen.intRange(s, u32, 1, 40), shakedown.gen.intRange(s, u32, 1, 40), shakedown.gen.int(s, u2));
        input = try encoded(case.gpa, image.view(), .{ .mode = shakedown.gen.enumValue(s, aperture.png.EncodeMode) });
        for (0..shakedown.gen.intRange(s, usize, 0, 4)) |_| input[shakedown.gen.intRange(s, usize, 8, input.len - 1)] ^= @as(u8, 1) << shakedown.gen.int(s, u3);
        if (shakedown.gen.boolean(s)) input = input[0..shakedown.gen.intRange(s, usize, 0, input.len)];
    }
    const want = shakedown.gen.enumValue(s, aperture.PixelFormat);
    var r: std.Io.Reader = .fixed(input);
    if (aperture.decode(testing.allocator, testing.io, &r, want, .{ .limits = .{ .memory = .literal("8MiB") } })) |image| {
        var i = image;
        i.deinit();
    } else |err| switch (err) {
        error.Invalid, error.Corrupt, error.Truncated, error.TooLarge, error.Unsupported => {},
        else => return err,
    }
}

test "fuzz: any bytes and damaged PNGs decode or are refused by name, within the memory limit" {
    try shakedown.check(testing.allocator, {}, anyBytes, .{ .cases = 2000, .seed = 0x9e6 });
}

test "readRows streams the rows decode gives, in any number at a time, at any stride" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(21);
    for ([_]aperture.PixelFormat{ .rgba8, .gray16, .indexed8, .graya8 }) |format| for ([_][2]u32{ .{ 1, 1 }, .{ 70, 45 }, .{ 300, 9 } }) |size| {
        const image = try randomImage(gpa, prng.random(), format, size[0], size[1], 1);
        const bytes = try encoded(gpa, image.view(), .{});
        const whole = try decoded(gpa, bytes, format, .{});
        for ([_]u32{ 1, 2, 7, 1000 }) |batch| {
            var r: std.Io.Reader = .fixed(bytes);
            var d: aperture.png.Decoder = try .init(testing.allocator, &r, .{});
            defer d.deinit();
            const row = format.rowBytes(size[0]).raw();
            const stride = row + 3;
            const buf = try gpa.alloc(u8, stride * batch);
            var y: u32 = 0;
            while (y < size[1]) {
                const n = try d.readRows(testing.io, buf, .fromRaw(stride), format);
                try testing.expect(n > 0);
                for (0..n) |i| try testing.expectEqualSlices(u8, whole.view().row(y + i), buf[i * stride ..][0..row]);
                y += n;
            }
            try testing.expectEqual(@as(u32, 0), try d.readRows(testing.io, buf, .fromRaw(stride), format));
        }
    };
}

test "a PNG's pixels are read once: decode, readRows and nextFrame after them are Truncated" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(23);
    const image = try randomImage(gpa, prng.random(), .rgb8, 6, 5, 0);
    const bytes = try encoded(gpa, image.view(), .{});
    const buf = try gpa.alloc(u8, image.pixels.len);
    const out: aperture.Mutable = .{ .width = image.width, .height = image.height, .format = .rgb8, .stride = image.stride, .pixels = buf };
    const First = enum { decode, some_rows, frame };
    for (std.enums.values(First)) |first| {
        var r: std.Io.Reader = .fixed(bytes);
        var d: aperture.png.Decoder = try .init(testing.allocator, &r, .{});
        defer d.deinit();
        switch (first) {
            .decode => {
                var whole = try d.decode(testing.io, .rgb8);
                whole.deinit();
            },
            .some_rows => try testing.expectEqual(@as(u32, 2), try d.readRows(testing.io, buf[0 .. 2 * 18], .fromRaw(18), .rgb8)),
            .frame => _ = (try d.nextFrame(testing.io, out)).?,
        }
        try testing.expectError(error.Truncated, d.decode(testing.io, .gray8));
        switch (first) {
            .decode => {
                try testing.expectError(error.Truncated, d.readRows(testing.io, buf, .fromRaw(18), .rgb8));
                try testing.expectError(error.Truncated, d.nextFrame(testing.io, out));
            },
            // The refused call took nothing from the rows.
            .some_rows => {
                try testing.expectEqual(@as(u32, 3), try d.readRows(testing.io, buf, .fromRaw(18), .rgb8));
                try testing.expectEqualSlices(u8, image.pixels[2 * 18 ..], buf[0 .. 3 * 18]);
            },
            .frame => try testing.expectEqual(@as(?aperture.png.FrameInfo, null), try d.nextFrame(testing.io, out)),
        }
    }
}

test "readRows refuses pixel data cut short or running past the rows, as decode does" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(22);
    const image = try randomImage(gpa, prng.random(), .rgb8, 40, 40, 0);
    const bytes = try encoded(gpa, image.view(), .{});
    for ([_]usize{ 60, 200, bytes.len - 13 }) |cut| {
        var r: std.Io.Reader = .fixed(bytes[0..cut]);
        var d: aperture.png.Decoder = try .init(testing.allocator, &r, .{});
        defer d.deinit();
        const buf = try gpa.alloc(u8, 40 * 3 * 40);
        if (d.readRows(testing.io, buf, .fromRaw(120), .rgb8)) |_| return error.TestUnexpectedResult else |err| try testing.expect(err == error.Truncated or err == error.Invalid);
    }
}

test "the row-by-row encoder writes a PNG that decodes to the rows given, in bands of any height" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(31);
    for ([_]aperture.PixelFormat{ .rgba8, .rgb16, .gray8, .indexed8 }) |format| for ([_]u32{ 1, 3, 64 }) |band| {
        const image = try randomImage(gpa, prng.random(), format, 50, 70, 1);
        var file: std.Io.Writer.Allocating = .init(gpa);
        var e: aperture.png.Encoder = try .init(testing.allocator, &file.writer, .{ .width = image.width, .height = image.height, .format = format, .palette = image.palette }, .{});
        defer e.deinit();
        var y: u32 = 0;
        while (y < 70) : (y += band) {
            const n = @min(band, 70 - y);
            try e.writeRows(image.pixels[y * image.stride.raw() ..][0 .. n * image.stride.raw()], image.stride);
        }
        const written: aegis.units.Bytes(u64) = try e.finish();
        try testing.expectEqual(@as(u64, file.written().len), written.raw());
        const back = try decoded(gpa, file.written(), format, .{});
        try testing.expectEqualSlices(u8, image.pixels, back.pixels);
    };
}

test "finishing before every row is written is refused" {
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    var e: aperture.png.Encoder = try .init(testing.allocator, &file.writer, .{ .width = .literal(2), .height = .literal(2), .format = .gray8 }, .{});
    defer e.deinit();
    try e.writeRows(&.{ 1, 2 }, .fromRaw(2));
    try testing.expectError(error.RowsMissing, e.finish());
}
