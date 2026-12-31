//! A profile and a density written: the bytes PNG's third edition, JFIF 1.02
//! and ICC.1 lay down, read back as they were given, and refused where the
//! format or the pixels do not take them.

const std = @import("std");
const testing = std.testing;
const aperture = @import("../aperture.zig");
const shakedown = @import("shakedown");
const exif = @import("../exif.zig");
const Density = aperture.Density;

/// A profile of `len` bytes for pixels of `space`, as far as its header goes:
/// its length, its colour space and its signature. The rest counts up, so a
/// part out of place shows.
fn profileOf(gpa: std.mem.Allocator, len: usize, space: *const [4]u8) ![]u8 {
    const p = try gpa.alloc(u8, len);
    for (p, 0..) |*b, i| b.* = @truncate(i ^ (i >> 8));
    std.mem.writeInt(u32, p[0..4], @intCast(len), .big);
    p[16..20].* = space.*;
    p[36..40].* = "acsp".*;
    return p;
}

/// Two by two pixels, each its own colour.
fn colours(format: aperture.PixelFormat, pixels: []const u8) aperture.View {
    return .{ .width = .literal(2), .height = .literal(2), .format = format, .stride = format.rowBytes(2), .pixels = pixels };
}

const rgb = [12]u8{ 255, 0, 0, 0, 255, 0, 0, 0, 255, 9, 9, 9 };

fn density(comptime x: u32, comptime y: u32, unit: Density.Unit) Density {
    return .{ .x = .literal(x), .y = .literal(y), .unit = unit };
}

test "a PNG's density is a pHYs chunk after its header, to the metre or a pixel's shape" {
    const Case = struct { given: Density, data: *const [9]u8 };
    for ([_]Case{
        // 300 to 0.0254 m is 11811.02 to a metre: 0x2e23.
        .{ .given = density(300, 72, .inch), .data = "\x00\x00\x2e\x23\x00\x00\x0b\x13\x01" },
        .{ .given = density(2, 1, .metre), .data = "\x00\x00\x00\x02\x00\x00\x00\x01\x01" },
        .{ .given = density(4, 3, .aspect), .data = "\x00\x00\x00\x04\x00\x00\x00\x03\x00" },
    }) |case| {
        var file: std.Io.Writer.Allocating = .init(testing.allocator);
        defer file.deinit();
        try aperture.png.encode(testing.allocator, &file.writer, colours(.rgb8, &rgb), .{ .density = case.given });
        // The signature's 8 bytes, IHDR's 25, then the chunk's length.
        try testing.expectEqualSlices(u8, "\x00\x00\x00\x09pHYs", file.written()[33..41]);
        try testing.expectEqualSlices(u8, case.data, file.written()[41..50]);
        var r: std.Io.Reader = .fixed(file.written());
        var d: aperture.png.Decoder = try .init(testing.allocator, &r, .{});
        defer d.deinit();
        const want = if (case.given.unit == .aspect) case.given else case.given.in(.metre).?;
        try testing.expectEqual(@as(?Density, want), d.info().density);
    }
}

test "a JPEG's density is JFIF's, in the unit that holds it" {
    const Case = struct { given: ?Density, data: *const [5]u8 };
    for ([_]Case{
        .{ .given = null, .data = "\x00\x00\x01\x00\x01" },
        .{ .given = density(300, 72, .inch), .data = "\x01\x01\x2c\x00\x48" },
        .{ .given = density(118, 118, .centimetre), .data = "\x02\x00\x76\x00\x76" },
        // Whole to the centimetre; else to the nearest to the inch.
        .{ .given = density(11800, 200, .metre), .data = "\x02\x00\x76\x00\x02" },
        .{ .given = density(11811, 2835, .metre), .data = "\x01\x01\x2c\x00\x48" },
        // Too many for an inch's 16 bits: 100000 to 2.54 cm is 39370.1.
        .{ .given = density(100_000, 100_000, .inch), .data = "\x02\x99\xca\x99\xca" },
        .{ .given = density(4, 3, .aspect), .data = "\x00\x00\x04\x00\x03" },
    }) |case| {
        var file: std.Io.Writer.Allocating = .init(testing.allocator);
        defer file.deinit();
        try aperture.jpeg.encode(testing.allocator, &file.writer, colours(.rgb8, &rgb), .{ .density = case.given });
        // SOI, APP0 and its length, "JFIF" and a zero, version 1.1.
        try testing.expectEqualSlices(u8, "\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01" ++ case.data ++ "\x00\x00", file.written()[0..20]);
    }
}

test "a density a format cannot hold is refused before a byte is written" {
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    const image = colours(.rgb8, &rgb);
    const most = Density.Count.maximum;
    // Past pHYs's 31 bits once to the metre.
    try testing.expectError(error.UnsupportedDensity, aperture.png.encode(testing.allocator, &file.writer, image, .{ .density = .{ .x = .literal(1), .y = .literal(most), .unit = .inch } }));
    // Past JFIF's 16 either way, and under one to the inch.
    for ([_]Density{ density(1, 200_000, .inch), density(1, 65536, .centimetre), density(65536, 1, .aspect), density(1, 1, .metre) }) |given| {
        try testing.expectError(error.UnsupportedDensity, aperture.jpeg.encode(testing.allocator, &file.writer, image, .{ .density = given }));
    }
    try testing.expectEqual(@as(usize, 0), file.written().len);
}

test "a profile is read back as it was written, whole or in parts" {
    // One segment of a JPEG holds 65519 bytes: one short of it, all of it,
    // one past it, and three segments.
    for ([_]usize{ 128, 65518, 65519, 65520, 131_039 }) |len| {
        const profile = try profileOf(testing.allocator, len, "RGB ");
        defer testing.allocator.free(profile);
        const image = colours(.rgb8, &rgb);

        var png: std.Io.Writer.Allocating = .init(testing.allocator);
        defer png.deinit();
        try aperture.png.encode(testing.allocator, &png.writer, image, .{ .icc = profile });
        try expectProfile(aperture.png, png.written(), profile);

        var rows: std.Io.Writer.Allocating = .init(testing.allocator);
        defer rows.deinit();
        var e: aperture.png.Encoder = try .init(testing.allocator, &rows.writer, .{ .width = image.width, .height = image.height, .format = .rgb8 }, .{ .icc = profile, .density = density(5, 6, .metre) });
        defer e.deinit();
        try e.writeRows(image.pixels, image.stride);
        const written = try e.finish();
        try testing.expectEqual(@as(u64, rows.written().len), written.raw());
        try expectProfile(aperture.png, rows.written(), profile);

        var jpeg: std.Io.Writer.Allocating = .init(testing.allocator);
        defer jpeg.deinit();
        try aperture.jpeg.encode(testing.allocator, &jpeg.writer, image, .{ .icc = profile });
        try expectProfile(aperture.jpeg, jpeg.written(), profile);
        // After APP0's 20 bytes: APP2, its length, its tag, 1 of so many.
        const first = @min(len, 65519);
        const count: u8 = @intCast((len + 65518) / 65519);
        const head = jpeg.written()[20..38];
        try testing.expectEqualSlices(u8, "\xff\xe2", head[0..2]);
        try testing.expectEqual(@as(u16, @intCast(first + 16)), std.mem.readInt(u16, head[2..4], .big));
        try testing.expectEqualSlices(u8, "ICC_PROFILE\x00", head[4..16]);
        try testing.expectEqualSlices(u8, &.{ 1, count }, head[16..18]);
    }
}

fn expectProfile(comptime format: type, file: []const u8, profile: []const u8) !void {
    var r: std.Io.Reader = .fixed(file);
    var d: format.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    try testing.expectEqualSlices(u8, profile, d.info().icc.?);
    var image = try d.decode(testing.io, .rgb8);
    image.deinit();
}

test "a profile that is not the pixels' is refused before a byte is written" {
    const other = try profileOf(testing.allocator, 200, "CMYK");
    defer testing.allocator.free(other);
    const gray = try profileOf(testing.allocator, 200, "GRAY");
    defer testing.allocator.free(gray);
    // One byte past what JPEG's 255 segments hold.
    const long = try profileOf(testing.allocator, 255 * 65519 + 1, "RGB ");
    defer testing.allocator.free(long);
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    const image = colours(.rgb8, &rgb);
    for ([_][]const u8{ "", "no profile", other, gray, gray[0..199] }) |profile| {
        try testing.expectError(error.UnsupportedProfile, aperture.png.encode(testing.allocator, &file.writer, image, .{ .icc = profile }));
        try testing.expectError(error.UnsupportedProfile, aperture.jpeg.encode(testing.allocator, &file.writer, image, .{ .icc = profile }));
        try testing.expectError(error.UnsupportedProfile, aperture.png.Encoder.init(testing.allocator, &file.writer, .{ .width = image.width, .height = image.height, .format = .rgb8 }, .{ .icc = profile }));
    }
    try testing.expectError(error.UnsupportedProfile, aperture.jpeg.encode(testing.allocator, &file.writer, image, .{ .icc = long }));
    try testing.expectEqual(@as(usize, 0), file.written().len);
}

test "a PNG's colour type stays its profile's: gray pixels of a colour format as colour, gray ones never a palette" {
    const in_rgb = try profileOf(testing.allocator, 128, "RGB ");
    defer testing.allocator.free(in_rgb);
    const in_gray = try profileOf(testing.allocator, 128, "GRAY");
    defer testing.allocator.free(in_gray);
    const Case = struct { image: aperture.View, icc: ?[]const u8, colour: aperture.png.Colour };
    const gray_rgb: [12]u8 = @splat(7);
    const gray_alpha = [8]u8{ 7, 255, 7, 0, 9, 128, 7, 255 };
    for ([_]Case{
        .{ .image = colours(.rgb8, &gray_rgb), .icc = null, .colour = .gray },
        .{ .image = colours(.rgb8, &gray_rgb), .icc = in_rgb, .colour = .palette },
        .{ .image = colours(.graya8, &gray_alpha), .icc = null, .colour = .palette },
        .{ .image = colours(.graya8, &gray_alpha), .icc = in_gray, .colour = .gray_alpha },
        .{ .image = colours(.gray8, gray_rgb[0..4]), .icc = in_gray, .colour = .gray },
    }) |case| {
        var file: std.Io.Writer.Allocating = .init(testing.allocator);
        defer file.deinit();
        try aperture.png.encode(testing.allocator, &file.writer, case.image, .{ .icc = case.icc });
        // IHDR's colour type: after the signature, 8 bytes of chunk head,
        // two sides and the depth.
        try testing.expectEqual(@backingInt(case.colour), file.written()[25]);
        var r: std.Io.Reader = .fixed(file.written());
        var back = try aperture.decode(testing.allocator, testing.io, &r, case.image.format, .{});
        defer back.deinit();
        try testing.expectEqualSlices(u8, case.image.pixels, back.pixels);
    }
}

test "writing a profile gives its memory back when memory runs out" {
    const profile = try profileOf(testing.allocator, 1000, "RGB ");
    defer testing.allocator.free(profile);
    try testing.checkAllAllocationFailures(testing.allocator, writeOnce, .{profile});
}

fn writeOnce(gpa: std.mem.Allocator, profile: []const u8) !void {
    // The writer allocates from elsewhere: its failures are WriteFailed.
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    const image = colours(.rgb8, &rgb);
    try aperture.png.encode(gpa, &file.writer, image, .{ .icc = profile });
    var e: aperture.png.Encoder = try .init(gpa, &file.writer, .{ .width = image.width, .height = image.height, .format = .rgb8 }, .{ .icc = profile });
    defer e.deinit();
    try e.writeRows(image.pixels, image.stride);
    _ = try e.finish();
}

test "an EXIF block of any bytes says something or nothing" {
    try shakedown.check(testing.allocator, {}, struct {
        fn run(_: void, case: *shakedown.Case) !void {
            const gen = shakedown.gen;
            // Any bytes, but for a directory at 8, or anywhere, whose first
            // three entries are of tags that are read, their types and counts
            // right.
            var block: [80]u8 = undefined;
            for (&block) |*b| b.* = gen.int(case.source, u8);
            const endian: std.lang.Endian = if (gen.boolean(case.source)) .little else .big;
            block[0..2].* = if (endian == .little) "II".* else "MM".*;
            std.mem.writeInt(u16, block[2..4], 42, endian);
            std.mem.writeInt(u32, block[4..8], if (gen.boolean(case.source)) 8 else gen.int(case.source, u32), endian);
            std.mem.writeInt(u16, block[8..10], gen.intRange(case.source, u16, 0, 8), endian);
            for ([_]u16{ 0x0112, 0x011A, 0x011B }, 0..) |tag, i| {
                const entry = block[10 + i * 12 ..][0..12];
                std.mem.writeInt(u16, entry[0..2], tag, endian);
                std.mem.writeInt(u16, entry[2..4], if (tag == 0x0112) 3 else 5, endian);
                std.mem.writeInt(u32, entry[4..8], 1, endian);
                // Where a rational lies: about the block's end, or anywhere.
                if (tag != 0x0112 and gen.boolean(case.source)) std.mem.writeInt(u32, entry[8..12], gen.intRange(case.source, u32, 0, 90), endian);
            }
            const given = block[0..gen.intRange(case.source, usize, 0, block.len)];
            // An offset or a count followed past the block would stop here.
            _ = exif.orientation(given);
            _ = exif.densityBeside(null, given);
        }
    }.run, .{ .cases = 1000, .seed = 0xe41f });
}

/// An EXIF block of a directory with one entry, the orientation (6), and
/// bytes after it that no tag names, `len` in all.
fn exifOf(gpa: std.mem.Allocator, len: usize) ![]u8 {
    const b = try gpa.alloc(u8, len);
    for (b, 0..) |*c, i| c.* = @truncate(i ^ (i >> 8));
    b[0..26].* = "MM\x00\x2a\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x06\x00\x00\x00\x00\x00\x00".*;
    return b;
}

const packet = "<?xpacket begin='\u{FEFF}' id='W5M0MpCehiHzreSzNTczkc9d'?><x:xmpmeta xmlns:x='adobe:ns:meta/'/><?xpacket end='w'?>";

/// What `Decoder.info` says of `file` before a pixel is read.
fn withInfo(comptime format: type, file: []const u8, context: anytype, comptime check: fn (@TypeOf(context), aperture.Info) anyerror!void) !void {
    var r: std.Io.Reader = .fixed(file);
    var d: format.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    try check(context, d.info());
    var image = try d.decode(testing.io, .rgb8);
    image.deinit();
}

const Beside = struct {
    exif: ?[]const u8,
    xmp: ?[]const u8,

    fn check(want: Beside, info: aperture.Info) anyerror!void {
        try testing.expectEqualDeep(want.exif, info.exif);
        try testing.expectEqualDeep(want.xmp, info.xmp);
        try testing.expectEqual(if (want.exif == null) aperture.Orientation.normal else .rotate_90, info.orientation);
        try testing.expect(!info.text_dropped);
    }
};

test "EXIF and XMP are read back as they were written, alone and together, from each format" {
    for ([_]usize{ 26, 27, 65527 }) |len| {
        const block = try exifOf(testing.allocator, len);
        defer testing.allocator.free(block);
        const image = colours(.rgb8, &rgb);
        for ([_]Beside{ .{ .exif = null, .xmp = null }, .{ .exif = block, .xmp = null }, .{ .exif = null, .xmp = packet }, .{ .exif = block, .xmp = packet } }) |want| {
            var file: std.Io.Writer.Allocating = .init(testing.allocator);
            defer file.deinit();
            try aperture.png.encode(testing.allocator, &file.writer, image, .{ .exif = want.exif, .xmp = want.xmp });
            try withInfo(aperture.png, file.written(), want, Beside.check);

            file.clearRetainingCapacity();
            var e: aperture.png.Encoder = try .init(testing.allocator, &file.writer, .{ .width = image.width, .height = image.height, .format = .rgb8 }, .{ .exif = want.exif, .xmp = want.xmp });
            defer e.deinit();
            try e.writeRows(image.pixels, image.stride);
            const written = try e.finish();
            try testing.expectEqual(@as(u64, file.written().len), written.raw());
            try withInfo(aperture.png, file.written(), want, Beside.check);

            file.clearRetainingCapacity();
            try aperture.jpeg.encode(testing.allocator, &file.writer, image, .{ .exif = want.exif, .xmp = want.xmp, .density = density(72, 72, .inch) });
            try withInfo(aperture.jpeg, file.written(), want, Beside.check);

            file.clearRetainingCapacity();
            try aperture.webp.encode(testing.allocator, &file.writer, image, .{ .exif = want.exif, .xmp = want.xmp });
            try withInfo(aperture.webp, file.written(), want, Beside.check);
        }
    }
}

test "EXIF or XMP a format cannot hold is refused before a byte is written" {
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    const gpa = testing.allocator;
    const image = colours(.rgb8, &rgb);
    const long = try exifOf(gpa, 65528);
    defer gpa.free(long);
    try testing.expectError(error.UnsupportedExif, aperture.jpeg.encode(gpa, &file.writer, image, .{ .exif = long }));
    // JPEG's prefix, which `Info.exif` never has, and no block at all.
    for ([_][]const u8{ "", "Exif\x00\x00MM\x00\x2a\x00\x00\x00\x08\x00\x00", long[0..9] }) |bad| {
        try testing.expectError(error.UnsupportedExif, aperture.png.encode(gpa, &file.writer, image, .{ .exif = bad }));
        try testing.expectError(error.UnsupportedExif, aperture.jpeg.encode(gpa, &file.writer, image, .{ .exif = bad }));
        try testing.expectError(error.UnsupportedExif, aperture.webp.encode(gpa, &file.writer, image, .{ .exif = bad }));
    }
    try testing.expectError(error.UnsupportedXmp, aperture.jpeg.encode(gpa, &file.writer, image, .{ .xmp = long[0..65505] }));
    for ([_][]const u8{ "\xff\xfe", "a\x00" }) |bad| try testing.expectError(error.UnsupportedXmp, aperture.png.encode(gpa, &file.writer, image, .{ .xmp = bad }));
    for ([_]aperture.Text{
        .{ .keyword = "", .text = "" },
        .{ .keyword = "\u{20AC}", .text = "" },
        .{ .keyword = "XML:com.adobe.xmp", .text = packet },
        .{ .keyword = "a", .text = "\x00" },
        .{ .keyword = "a", .text = "", .language = "e n" },
    }) |bad| try testing.expectError(error.UnsupportedText, aperture.png.encode(gpa, &file.writer, image, .{ .text = &.{ .{ .keyword = "ok", .text = "ok" }, bad } }));
    try testing.expectEqual(@as(usize, 0), file.written().len);
    // The most a segment holds is written.
    try aperture.jpeg.encode(gpa, &file.writer, image, .{ .exif = long[0..65527], .xmp = long[0..65504] });
}

const long_text: [3000]u8 = @splat('x');
const long_wide: [1500][2]u8 = @splat("\u{3b1}".*);

const texts = [_]aperture.Text{
    .{ .keyword = "Title", .text = "Two by two" },
    .{ .keyword = "Título", .text = "à la carte\n\xc2\xa0" },
    .{ .keyword = "Title", .text = "" },
    .{ .keyword = "Author", .text = "Дмитрий" },
    .{ .keyword = "Comment", .text = "Zwei", .language = "de-CH", .translated = "Bemerkung \u{2713}" },
    .{ .keyword = "Long", .text = &long_text },
    .{ .keyword = "Long", .text = @ptrCast(&long_wide), .language = "el" },
};

fn expectTexts(want: []const aperture.Text, info: aperture.Info) anyerror!void {
    try testing.expectEqual(want.len, info.text.len);
    for (want, info.text) |w, got| {
        try testing.expectEqualStrings(w.keyword, got.keyword);
        try testing.expectEqualStrings(w.text, got.text);
        try testing.expectEqualStrings(w.language, got.language);
        try testing.expectEqualStrings(w.translated, got.translated);
    }
    try testing.expect(!info.text_dropped and info.xmp == null);
}

test "a PNG's texts are read back in their order, each in the plainest chunk that holds it" {
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    try aperture.png.encode(testing.allocator, &file.writer, colours(.rgb8, &rgb), .{ .text = &texts });
    try withInfo(aperture.png, file.written(), @as([]const aperture.Text, &texts), expectTexts);
    var at: usize = 33;
    for ([_]*const [4]u8{ "tEXt", "tEXt", "tEXt", "iTXt", "iTXt", "zTXt", "iTXt" }) |name| {
        try testing.expectEqualStrings(name, file.written()[at + 4 ..][0..4]);
        at += 12 + std.mem.readInt(u32, file.written()[at..][0..4], .big);
    }
    // Six thousand bytes of text that repeat take few.
    try testing.expect(at < 600);
}

/// The chunks of `name` in `file` moved to before its IEND, as some writers
/// place them.
fn movedLast(gpa: std.mem.Allocator, file: []const u8, name: *const [4]u8) ![]u8 {
    const out = try gpa.alloc(u8, file.len);
    errdefer gpa.free(out);
    @memcpy(out[0..8], file[0..8]);
    var n: usize = 8;
    for ([_]bool{ false, true }) |last| {
        var at: usize = 8;
        while (at < file.len) {
            const len = 12 + std.mem.readInt(u32, file[at..][0..4], .big);
            const chunk = file[at..][0..len];
            at += len;
            const moved = std.mem.eql(u8, chunk[4..8], name) or std.mem.eql(u8, chunk[4..8], "IEND");
            if (moved != last) continue;
            @memcpy(out[n..][0..len], chunk);
            n += len;
        }
    }
    return out;
}

test "what a PNG has after its pixels is read by readRest, the pixels read or not" {
    const gpa = testing.allocator;
    const block = try exifOf(gpa, 40);
    defer gpa.free(block);
    var file: std.Io.Writer.Allocating = .init(gpa);
    defer file.deinit();
    const image = colours(.rgb8, &rgb);
    try aperture.png.encode(gpa, &file.writer, image, .{ .text = texts[0..3], .exif = block });
    const text_last = try movedLast(gpa, file.written(), "tEXt");
    defer gpa.free(text_last);
    const both_last = try movedLast(gpa, text_last, "eXIf");
    defer gpa.free(both_last);

    const How = enum { decode, some_rows, all_rows, frame, no_pixels };
    for (std.enums.values(How)) |how| {
        var r: std.Io.Reader = .fixed(both_last);
        var d: aperture.png.Decoder = try .init(gpa, &r, .{});
        defer d.deinit();
        try testing.expect(d.info().exif == null and d.info().text.len == 0);
        var rows: [12]u8 = undefined;
        switch (how) {
            .decode => {
                var got = try d.decode(testing.io, .rgb8);
                got.deinit();
            },
            .some_rows, .all_rows => {
                const n: usize = if (how == .some_rows) 1 else 2;
                try testing.expectEqual(@as(u32, @intCast(n)), try d.readRows(testing.io, rows[0 .. n * 6], .fromRaw(6), .rgb8));
            },
            .frame => try testing.expect(try d.nextFrame(testing.io, .{ .width = image.width, .height = image.height, .format = .rgb8, .stride = .fromRaw(6), .pixels = &rows }) != null),
            .no_pixels => {},
        }
        // A bare call has nothing left to read.
        try d.readRest(testing.io);
        try d.readRest(testing.io);
        try expectTexts(texts[0..3], d.info());
        try testing.expectEqualSlices(u8, block, d.info().exif.?);
        try testing.expectEqual(aperture.Orientation.rotate_90, d.info().orientation);
        // The pixels are past: refused, or no more of them.
        switch (how) {
            .no_pixels, .decode => try testing.expectError(error.Truncated, d.decode(testing.io, .rgb8)),
            .some_rows, .all_rows => try testing.expectEqual(@as(u32, 0), try d.readRows(testing.io, &rows, .fromRaw(6), .rgb8)),
            .frame => {},
        }
    }
}

test "a text that is damaged or passes a limit is left out, and the image is read" {
    const gpa = testing.allocator;
    var file: std.Io.Writer.Allocating = .init(gpa);
    defer file.deinit();
    try aperture.png.encode(gpa, &file.writer, colours(.rgb8, &rgb), .{ .text = &texts });
    // Of the seven, by the bytes they may take: a keyword, a text and 64 to
    // each, the long ones inflated.
    const each = @sizeOf(aperture.Text);
    for ([_]struct { most: u32, kept: usize, first: []const u8 = "Two by two" }{
        .{ .most = 0, .kept = 0 },
        .{ .most = each + 4, .kept = 0 },
        // The first is a byte too long, and the third, a keyword alone, fits.
        .{ .most = each + 14, .kept = 1, .first = "" },
        .{ .most = each + 15, .kept = 1 },
        .{ .most = 1 << 20, .kept = 7 },
    }) |case| {
        var r: std.Io.Reader = .fixed(file.written());
        var d: aperture.png.Decoder = try .init(gpa, &r, .{ .limits = .{ .metadata = .fromRaw(case.most) } });
        defer d.deinit();
        try testing.expectEqual(case.kept, d.info().text.len);
        try testing.expectEqual(case.kept < 7, d.info().text_dropped);
        if (case.kept > 0) try testing.expectEqualStrings(case.first, d.info().text[0].text);
        var got = try d.decode(testing.io, .rgb8);
        got.deinit();
    }

    // Each compressed text's first byte of data changed, its CRC made again.
    const damaged = try gpa.dupe(u8, file.written());
    defer gpa.free(damaged);
    const at = std.mem.find(u8, damaged, "zTXt").?;
    damaged[at + 4 + "Long\x00\x00".len] ^= 0xff;
    const len = std.mem.readInt(u32, damaged[at - 4 ..][0..4], .big);
    std.mem.writeInt(u32, damaged[at + 4 + len ..][0..4], std.hash.Crc32.hash(damaged[at..][0 .. 4 + len]), .big);
    var r: std.Io.Reader = .fixed(damaged);
    var d: aperture.png.Decoder = try .init(gpa, &r, .{});
    defer d.deinit();
    try testing.expectEqual(@as(usize, 6), d.info().text.len);
    try testing.expect(d.info().text_dropped);
    var got = try d.decode(testing.io, .rgb8);
    got.deinit();
}

test "EXIF, XMP and texts give their memory back when it runs out, read or written" {
    const block = try exifOf(testing.allocator, 200);
    defer testing.allocator.free(block);
    try testing.checkAllAllocationFailures(testing.allocator, writeAndRead, .{block});
}

fn writeAndRead(gpa: std.mem.Allocator, block: []const u8) !void {
    // The writer allocates from elsewhere: its failures are WriteFailed.
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    try aperture.png.encode(gpa, &file.writer, colours(.rgb8, &rgb), .{ .exif = block, .xmp = packet, .text = &texts });
    var r: std.Io.Reader = .fixed(file.written());
    var d: aperture.png.Decoder = try .init(gpa, &r, .{});
    defer d.deinit();
    try d.readRest(testing.io);
    // Memory that runs out is OutOfMemory, never a text left out.
    try testing.expect(!d.info().text_dropped and d.info().text.len == texts.len and d.info().xmp != null);
}

/// A text chunk of any data, its CRC right, before a PNG's pixels or after
/// them: the image is read, and the text kept is UTF-8 within the limit.
fn anyTextChunk(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const gen = shakedown.gen;
    const gpa = case.gpa;
    var file: std.Io.Writer.Allocating = .init(gpa);
    try aperture.png.encode(gpa, &file.writer, colours(.rgb8, &rgb), .{ .text = &.{.{ .keyword = "Long", .text = &long_text }} });
    const zlib = zlib: {
        const at = std.mem.find(u8, file.written(), "zTXt").?;
        break :zlib file.written()[at + 4 + "Long\x00\x00".len ..][0 .. std.mem.readInt(u32, file.written()[at - 4 ..][0..4], .big) - "Long\x00\x00".len];
    };
    var without: std.Io.Writer.Allocating = .init(gpa);
    try aperture.png.encode(gpa, &without.writer, colours(.rgb8, &rgb), .{});
    const bare = without.written();

    var out: std.ArrayList(u8) = .empty;
    const after = gen.boolean(s);
    // Before IDAT, or before IEND, whose chunk is the last 12 bytes.
    const at = if (after) bare.len - 12 else std.mem.find(u8, bare, "IDAT").? - 4;
    try out.appendSlice(gpa, bare[0..at]);
    for (0..gen.intRange(s, usize, 1, 6)) |_| {
        const start = out.items.len;
        try out.appendSlice(gpa, &@as([4]u8, @splat(0)));
        const names = [_][]const u8{ "tEXt", "zTXt", "iTXt" };
        try out.appendSlice(gpa, names[gen.intRange(s, usize, 0, names.len - 1)]);
        const heads = [_][]const u8{ "K\x00", "K\x00\x00", "K\x00\x00\x00\x00\x00", "K\x00\x01\x00en\x00k\x00", "XML:com.adobe.xmp\x00\x00\x00\x00\x00", "" };
        try out.appendSlice(gpa, heads[gen.intRange(s, usize, 0, heads.len - 1)]);
        if (gen.boolean(s)) try out.appendSlice(gpa, zlib) else try out.appendSlice(gpa, try gen.string(s, gpa, .{ .kind = .bytes, .max_len = 90, .average = 30 }));
        for (0..gen.intRange(s, usize, 0, 2)) |_| {
            if (out.items.len > start + 8) out.items[gen.intRange(s, usize, start + 8, out.items.len - 1)] ^= gen.int(s, u8);
        }
        std.mem.writeInt(u32, out.items[start..][0..4], @intCast(out.items.len - start - 8), .big);
        var crc: [4]u8 = undefined;
        std.mem.writeInt(u32, &crc, std.hash.Crc32.hash(out.items[start + 4 ..]), .big);
        try out.appendSlice(gpa, &crc);
    }
    try out.appendSlice(gpa, bare[at..]);

    const most = gen.intRange(s, u32, 0, 8000);
    var r: std.Io.Reader = .fixed(out.items);
    var d: aperture.png.Decoder = try .init(testing.allocator, &r, .{ .limits = .{ .metadata = .fromRaw(most) } });
    defer d.deinit();
    var image = try d.decode(testing.io, .rgb8);
    defer image.deinit();
    try testing.expectEqualSlices(u8, &rgb, image.pixels);
    try d.readRest(testing.io);
    var kept: usize = if (d.info().xmp) |x| x.len else 0;
    for (d.info().text) |t| {
        for ([_][]const u8{ t.keyword, t.text, t.language, t.translated }) |part| {
            try testing.expect(std.unicode.utf8ValidateSlice(part));
            kept += part.len;
        }
    }
    try testing.expect(kept <= most);
}

test "fuzz: a text chunk of any data costs a PNG no pixel" {
    try shakedown.check(testing.allocator, {}, anyTextChunk, .{ .cases = 1500, .seed = 0x7e87 });
}
