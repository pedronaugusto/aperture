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
