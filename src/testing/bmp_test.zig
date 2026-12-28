//! BMP, by files written out from Windows's documentation of its headers and
//! of its run-length coding.

const std = @import("std");
const testing = std.testing;
const aperture = @import("../aperture.zig");
const bmp = aperture.bmp;

/// What a file's headers say; `more` stands between them and the pixels: masks
/// and colours.
const Head = struct {
    /// The bitmap's header's length: 12, 40, 52, 56, 64, 108 or 124.
    len: u32 = 40,
    width: i32,
    height: i32,
    bits: u16,
    compression: u32 = 0,
    density: [2]u32 = .{ 0, 0 },
    listed: u32 = 0,
    masks: [4]u32 = .{ 0, 0, 0, 0 },
    space: []const u8 = "",
    intent: u32 = 0,
    more: []const u8 = "",
    /// Where the pixels start, less where they do.
    off: i32 = 0,

    fn file(h: Head, gpa: std.mem.Allocator, pixels: []const u8) ![]u8 {
        var b: [14 + 124]u8 = @splat(0);
        const start: i32 = @intCast(14 + h.len + h.more.len);
        b[0..2].* = "BM".*;
        std.mem.writeInt(i32, b[10..14], start + h.off, .little);
        const d = b[14..];
        std.mem.writeInt(u32, d[0..4], h.len, .little);
        if (h.len == 12) {
            std.mem.writeInt(u16, d[4..6], @intCast(h.width), .little);
            std.mem.writeInt(u16, d[6..8], @intCast(h.height), .little);
            std.mem.writeInt(u16, d[8..10], 1, .little);
            std.mem.writeInt(u16, d[10..12], h.bits, .little);
        } else {
            std.mem.writeInt(i32, d[4..8], h.width, .little);
            std.mem.writeInt(i32, d[8..12], h.height, .little);
            std.mem.writeInt(u16, d[12..14], 1, .little);
            std.mem.writeInt(u16, d[14..16], h.bits, .little);
            std.mem.writeInt(u32, d[16..20], h.compression, .little);
            std.mem.writeInt(u32, d[24..28], h.density[0], .little);
            std.mem.writeInt(u32, d[28..32], h.density[1], .little);
            std.mem.writeInt(u32, d[32..36], h.listed, .little);
            for (h.masks, 0..) |m, i| std.mem.writeInt(u32, d[40 + i * 4 ..][0..4], m, .little);
            // The space's name is a number's characters, the last first.
            for (h.space, 0..) |c, i| d[59 - i] = c;
            std.mem.writeInt(u32, d[108..112], h.intent, .little);
        }
        return std.mem.concat(gpa, u8, &.{ b[0 .. 14 + h.len], h.more, pixels });
    }
};

/// Decodes the file in its native format, or an indexed one in RGB, and holds
/// it to `native` and `want`.
fn expect(h: Head, pixels: []const u8, native: aperture.PixelFormat, want: []const u8) !void {
    const file = try h.file(testing.allocator, pixels);
    defer testing.allocator.free(file);
    var r: std.Io.Reader = .fixed(file);
    var d: bmp.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    try testing.expectEqual(native, d.info().native);
    try testing.expectEqual(@as(?aperture.Format, .bmp), aperture.detect(file[0..12]));
    var image = try d.decode(testing.io, if (native == .indexed8) .rgb8 else native);
    defer image.deinit();
    try testing.expectEqualSlices(u8, want, image.pixels);
}

/// Decodes an indexed file as it is, and holds it to `want`.
fn expectIndices(h: Head, pixels: []const u8, want: []const u8) !void {
    const file = try h.file(testing.allocator, pixels);
    defer testing.allocator.free(file);
    var r: std.Io.Reader = .fixed(file);
    var image = try aperture.decode(testing.allocator, testing.io, &r, .indexed8, .{});
    defer image.deinit();
    try testing.expectEqualSlices(u8, want, image.pixels);
    try testing.expectEqualSlices([4]u8, &.{ .{ 3, 2, 1, 255 }, .{ 6, 5, 4, 255 }, .{ 9, 8, 7, 255 }, .{ 12, 11, 10, 255 } }, image.palette.?);
}

/// Four colours, blue first, and a byte of nothing.
const four = "\x01\x02\x03\x00" ++ "\x04\x05\x06\x00" ++ "\x07\x08\x09\x00" ++ "\x0a\x0b\x0c\x00";

test "indices of 1, 2, 4 and 8 bits, the first pixel in the high ones, rows from the bottom and padded to four bytes" {
    // Three by two: 1 0 1 below 0 1 1.
    try expect(.{ .width = 3, .height = 2, .bits = 1, .more = four[0..8] }, "\xa0\x00\x00\x00" ++ "\x60\x00\x00\x00", .indexed8, &.{ 3, 2, 1, 6, 5, 4, 6, 5, 4, 6, 5, 4, 3, 2, 1, 6, 5, 4 });
    // 3 2 1 0 1: 11 10 01 00, 01.
    try expect(.{ .width = 5, .height = 1, .bits = 2, .more = four }, "\xe4\x40\x00\x00", .indexed8, &.{ 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 6, 5, 4 });
    // From the top, with two of its colours listed: the third is none's.
    try expect(.{ .width = 1, .height = -3, .bits = 4, .listed = 2, .more = four[0..8] }, "\x10\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ "\x20\x00\x00\x00", .indexed8, &.{ 6, 5, 4, 3, 2, 1, 0, 0, 0 });
    try expect(.{ .width = 2, .height = 1, .bits = 8, .listed = 4, .more = four }, "\x03\x01\x00\x00", .indexed8, &.{ 12, 11, 10, 6, 5, 4 });
    // OS/2's first header lists three bytes a colour; its list ends where the
    // pixels start.
    try expect(.{ .len = 12, .width = 2, .height = 1, .bits = 8, .more = "\x01\x02\x03\x04\x05\x06" }, "\x01\x00\x00\x00", .indexed8, &.{ 6, 5, 4, 3, 2, 1 });
}

test "colours of 16, 24 and 32 bits, by the usual masks or the file's own" {
    try expect(.{ .width = 1, .height = 2, .bits = 24 }, "\x01\x02\x03\x00" ++ "\x04\x05\x06\x00", .rgb8, &.{ 6, 5, 4, 3, 2, 1 });
    // The fourth byte is nothing without a mask.
    try expect(.{ .width = 1, .height = 1, .bits = 32 }, "\x01\x02\x03\x04", .rgb8, &.{ 3, 2, 1 });
    // 0 11111 10000 00001.
    try expect(.{ .width = 1, .height = 1, .bits = 16 }, "\x01\x7e\x00\x00", .rgb8, &.{ 255, 132, 8 });
    // 5, 6 and 5 bits, after the header: 11111 100000 00001. 32 of 63 is
    // 129.5 of 255.
    const rgb565 = "\x00\xf8\x00\x00" ++ "\xe0\x07\x00\x00" ++ "\x1f\x00\x00\x00";
    try expect(.{ .width = 1, .height = 1, .bits = 16, .compression = 3, .more = rgb565 }, "\x01\xfc\x00\x00", .rgb8, &.{ 255, 130, 8 });
    // Alpha by a fourth mask: after the header (6), or in a longer one.
    const rgba = "\xff\x00\x00\x00" ++ "\x00\xff\x00\x00" ++ "\x00\x00\xff\x00" ++ "\x00\x00\x00\xff";
    try expect(.{ .width = 1, .height = 1, .bits = 32, .compression = 6, .more = rgba }, "\x01\x02\x03\x04", .rgba8, &.{ 1, 2, 3, 4 });
    const bgra: [4]u32 = .{ 0xff0000, 0xff00, 0xff, 0xff000000 };
    for ([_]u32{ 56, 108, 124 }) |len| {
        try expect(.{ .len = len, .width = 1, .height = 1, .bits = 32, .compression = 3, .masks = bgra }, "\x01\x02\x03\x04", .rgba8, &.{ 3, 2, 1, 4 });
        // Masks count for nothing where the header does not go by them.
        try expect(.{ .len = len, .width = 1, .height = 1, .bits = 32, .masks = bgra }, "\x01\x02\x03\x04", .rgb8, &.{ 3, 2, 1 });
    }
    // Ten bits a colour are kept, as 16: 1023, 512 (32799.5 of 65535) and 0.
    try expect(.{ .len = 52, .width = 1, .height = 1, .bits = 32, .compression = 3, .masks = .{ 0x3ff00000, 0xffc00, 0x3ff, 0 } }, "\x00\x00\xf8\x3f", .rgb16, &.{ 0xff, 0xff, 0x20, 0x80, 0, 0 });
}

test "alpha that is zero everywhere is none; any at all leaves every pixel its own" {
    // One by 130, two bands of rows and a part, from the bottom, each pixel
    // blue 1, green 2, red 3.
    const h: Head = .{ .len = 56, .width = 1, .height = 130, .bits = 32, .compression = 3, .masks = .{ 0xff0000, 0xff00, 0xff, 0xff000000 } };
    var stored: [130 * 4]u8 = undefined;
    for (0..130) |y| stored[y * 4 ..][0..4].* = .{ 1, 2, 3, 0 };
    const Case = struct { want: aperture.PixelFormat, whole: []const u8, clear: []const u8, half: []const u8 };
    const cases = [_]Case{
        .{ .want = .rgba8, .whole = &.{ 3, 2, 1, 255 }, .clear = &.{ 3, 2, 1, 0 }, .half = &.{ 3, 2, 1, 128 } },
        .{ .want = .bgra8_premultiplied, .whole = &.{ 1, 2, 3, 255 }, .clear = &.{ 0, 0, 0, 0 }, .half = &.{ 1, 1, 2, 128 } },
        .{ .want = .rgb8, .whole = &.{ 3, 2, 1 }, .clear = &.{ 3, 2, 1 }, .half = &.{ 3, 2, 1 } },
    };
    // No row with alpha, the last one stored, and the first.
    for ([_]usize{ 130, 129, 0 }) |with| {
        for (0..130) |y| stored[y * 4 + 3] = if (y == with) 128 else 0;
        const file = try h.file(testing.allocator, &stored);
        defer testing.allocator.free(file);
        for (cases) |case| {
            var r: std.Io.Reader = .fixed(file);
            var image = try aperture.decode(testing.allocator, testing.io, &r, case.want, .{});
            defer image.deinit();
            for (0..130) |y| {
                const want = if (with == 130) case.whole else if (y == with) case.half else case.clear;
                try testing.expectEqualSlices(u8, want, image.view().row(129 - y));
            }
        }
    }
}

test "run lengths of 8 bits and of 4, with moves and an early end; what no run gives is the first colour" {
    const eight: Head = .{ .width = 6, .height = 4, .bits = 8, .compression = 1, .more = four };
    // From the bottom: two of 1, three stored and a byte to make them even; a
    // move two rows up; one of 3; and the image's end.
    try expectIndices(eight, "\x02\x01\x00\x03\x02\x03\x01\x00" ++ "\x00\x02\x00\x02" ++ "\x01\x03\x00\x01", &.{
        0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 3,
        0, 0, 0, 0, 0, 0,
        1, 1, 2, 3, 1, 0,
    });
    // A 1 and a move one right and one up, a 2, the row's end, and a 3.
    var three = eight;
    three.width = 3;
    three.height = 3;
    try expectIndices(three, "\x01\x01\x00\x02\x01\x01" ++ "\x01\x02\x00\x00" ++ "\x01\x03\x00\x01", &.{
        3, 0, 0,
        0, 0, 2,
        1, 0, 0,
    });
    // Of 4 bits: five that alternate 1 and 2, and three stored, 3 0 1.
    try expectIndices(.{ .width = 8, .height = 1, .bits = 4, .compression = 2, .more = four }, "\x05\x12\x00\x03\x30\x10\x00\x00", &.{ 1, 2, 1, 2, 1, 3, 0, 1 });
}

test "a run past its row's end is dropped there, and no other row has any of it" {
    // Two by three from the bottom: a run of 255 in an empty row, one of 5 that
    // begins at the row's last pixel, and more runs in a full row.
    try expectIndices(.{ .width = 2, .height = 3, .bits = 8, .compression = 1, .more = four }, "\xff\x01\x00\x00" ++ "\x01\x02\x05\x03\x00\x00" ++ "\x02\x01\xff\x02\x01\x03\x00\x01", &.{
        1, 1,
        2, 3,
        1, 1,
    });
    // Of 4 bits: 1 and 2 by turns, cut after the third.
    try expectIndices(.{ .width = 3, .height = 2, .bits = 4, .compression = 2, .more = four }, "\xff\x12\x00\x00" ++ "\x00\x01", &.{
        0, 0, 0,
        1, 2, 1,
    });
}

test "runs past a row's end are each read once, and end with the file" {
    // A thousand runs of 3 in the first of two rows of one pixel.
    const runs: [2000]u8 = @splat(3);
    const h: Head = .{ .width = 1, .height = 2, .bits = 8, .compression = 1, .more = four };
    const file = try h.file(testing.allocator, &runs);
    defer testing.allocator.free(file);
    var r: std.Io.Reader = .fixed(file);
    var diagnostic: aperture.Diagnostic = .{};
    try testing.expectError(error.Truncated, aperture.decode(testing.allocator, testing.io, &r, .rgb8, .{ .diagnostic = &diagnostic }));
    try testing.expectEqual(@as(u64, file.len), diagnostic.offset.raw());
    try testing.expectEqual(@as(usize, 0), r.bufferedLen());
}

test "an image whose last row is full needs no mark of its end; one short of it is Truncated" {
    const eight: Head = .{ .width = 3, .height = 2, .bits = 8, .compression = 1, .more = four };
    const first = "\x03\x01\x00\x00";
    // By a run, by pixels stored (three, and no byte to make them even), and by
    // a move to the row's end.
    try expectIndices(eight, first ++ "\x03\x02", &.{ 2, 2, 2, 1, 1, 1 });
    try expectIndices(eight, first ++ "\x00\x03\x02\x03\x01", &.{ 2, 3, 1, 1, 1, 1 });
    try expectIndices(eight, first ++ "\x01\x02\x00\x02\x02\x00", &.{ 2, 0, 0, 1, 1, 1 });
    try expectIndices(.{ .width = 5, .height = 1, .bits = 4, .compression = 2, .more = four }, "\x00\x05\x12\x30\x10", &.{ 1, 2, 3, 0, 1 });
    // A first row that is full is no end, nor a last one of two pixels.
    for ([_][]const u8{ "\x03\x01", first, first ++ "\x02\x01", first ++ "\x02\x01\x00" }) |pixels| {
        const file = try eight.file(testing.allocator, pixels);
        defer testing.allocator.free(file);
        var r: std.Io.Reader = .fixed(file);
        var diagnostic: aperture.Diagnostic = .{};
        try testing.expectError(error.Truncated, aperture.decode(testing.allocator, testing.io, &r, .rgb8, .{ .diagnostic = &diagnostic }));
        try testing.expectEqual(@as(u64, file.len), diagnostic.offset.raw());
    }
}

test "the density is to the metre, and a V4's or a V5's colour space and intent are handed on" {
    const Case = struct { head: Head, colour: aperture.Info.Colour };
    for ([_]Case{
        .{ .head = .{ .width = 1, .height = 1, .bits = 24, .density = .{ 2835, 11811 } }, .colour = .{} },
        .{ .head = .{ .len = 108, .width = 1, .height = 1, .bits = 24, .density = .{ 2835, 11811 }, .space = "sRGB", .intent = 4 }, .colour = .{ .srgb = true } },
        .{ .head = .{ .len = 124, .width = 1, .height = 1, .bits = 24, .density = .{ 2835, 11811 }, .space = "Win ", .intent = 4 }, .colour = .{ .srgb = true, .intent = .perceptual } },
        .{ .head = .{ .len = 124, .width = 1, .height = 1, .bits = 24, .density = .{ 2835, 11811 }, .space = "MBED", .intent = 4 }, .colour = .{} },
    }) |case| {
        const file = try case.head.file(testing.allocator, "\x01\x02\x03\x00");
        defer testing.allocator.free(file);
        var r: std.Io.Reader = .fixed(file);
        var d: bmp.Decoder = try .init(testing.allocator, &r, .{});
        defer d.deinit();
        try testing.expectEqual(case.colour, d.info().colour);
        try testing.expectEqual(@as(?aperture.Density, .{ .x = .literal(2835), .y = .literal(11811), .unit = .metre }), d.info().density);
    }
}

test "what breaks the format's rules, or aperture does not read, is refused with the reason and the place" {
    const Case = struct { head: Head, pixels: []const u8 = "\x00\x00\x00\x00", err: aperture.DecodeError, reason: aperture.Diagnostic.Reason, offset: u64 = 14 };
    const masks = struct {
        fn of(r: u32, g: u32, b: u32) Head {
            return .{ .len = 52, .width = 1, .height = 1, .bits = 16, .compression = 3, .masks = .{ r, g, b, 0 } };
        }
    }.of;
    for ([_]Case{
        .{ .head = .{ .len = 16, .width = 1, .height = 1, .bits = 24 }, .err = error.Unsupported, .reason = .bmp_header },
        .{ .head = .{ .width = 0, .height = 1, .bits = 24 }, .err = error.Invalid, .reason = .dimensions, .offset = 18 },
        .{ .head = .{ .width = -1, .height = 1, .bits = 24 }, .err = error.Invalid, .reason = .dimensions, .offset = 18 },
        .{ .head = .{ .width = 1, .height = std.math.minInt(i32), .bits = 24 }, .err = error.Invalid, .reason = .dimensions, .offset = 18 },
        .{ .head = .{ .width = 1, .height = 1, .bits = 3 }, .err = error.Invalid, .reason = .bmp_depth },
        .{ .head = .{ .width = 1, .height = 1, .bits = 64 }, .err = error.Unsupported, .reason = .bmp_depth },
        .{ .head = .{ .width = 1, .height = 1, .bits = 0, .compression = 5 }, .err = error.Unsupported, .reason = .bmp_compression },
        .{ .head = .{ .len = 64, .width = 1, .height = 1, .bits = 1, .compression = 3 }, .err = error.Unsupported, .reason = .bmp_compression },
        .{ .head = .{ .width = 1, .height = 1, .bits = 24, .compression = 1 }, .err = error.Invalid, .reason = .bmp_compression },
        .{ .head = .{ .width = 1, .height = -1, .bits = 8, .compression = 1 }, .err = error.Invalid, .reason = .bmp_compression },
        .{ .head = .{ .width = 1, .height = 1, .bits = 24, .compression = 7 }, .err = error.Invalid, .reason = .bmp_compression },
        // Overlapping, with a gap, past 16 bits, and none.
        .{ .head = masks(0xf800, 0x0fe0, 0x1f), .err = error.Invalid, .reason = .bmp_masks },
        .{ .head = masks(0xf800, 0x05e0, 0x1f), .err = error.Invalid, .reason = .bmp_masks },
        .{ .head = masks(0x1f0000, 0x07e0, 0x1f), .err = error.Invalid, .reason = .bmp_masks },
        .{ .head = masks(0, 0, 0), .err = error.Invalid, .reason = .bmp_masks },
        .{ .head = .{ .width = 1, .height = 1, .bits = 8 }, .err = error.Invalid, .reason = .bmp_palette },
        .{ .head = .{ .width = 1, .height = 1, .bits = 24, .off = -1 }, .err = error.Invalid, .reason = .bmp_offset, .offset = 10 },
        .{ .head = .{ .width = 1, .height = 1, .bits = 24, .off = 5 }, .err = error.Truncated, .reason = .truncated, .offset = 54 },
        // Pixels at byte 0xffffffff.
        .{ .head = .{ .width = 1, .height = 1, .bits = 24, .off = -1 - 54 }, .err = error.Truncated, .reason = .truncated, .offset = 54 },
        // Pixels stored and a move, each one past the row.
        .{ .head = .{ .width = 2, .height = 1, .bits = 8, .compression = 1, .more = four }, .pixels = "\x00\x03\x00\x00\x00\x00", .err = error.Invalid, .reason = .pixel_data, .offset = 70 },
        .{ .head = .{ .width = 2, .height = 1, .bits = 8, .compression = 1, .more = four }, .pixels = "\x01\x00\x00\x02\x02\x00", .err = error.Invalid, .reason = .pixel_data, .offset = 72 },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case.head});
        const file = try case.head.file(testing.allocator, case.pixels);
        defer testing.allocator.free(file);
        var r: std.Io.Reader = .fixed(file);
        var diagnostic: aperture.Diagnostic = .{};
        try testing.expectError(case.err, aperture.decode(testing.allocator, testing.io, &r, .rgba8, .{ .diagnostic = &diagnostic }));
        try testing.expectEqual(case.reason, diagnostic.reason);
        try testing.expectEqual(case.offset, diagnostic.offset.raw());
    }
}

test "each kind of image as it is written" {
    const inch: aperture.Density = .{ .x = .literal(72), .y = .literal(300), .unit = .inch };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    // Opaque colour, one by two: 14 bytes, 40, and two rows of four (62).
    // 72 and 300 to an inch are 2835 and 11811 to a metre.
    try bmp.encode(&out.writer, .{ .width = .literal(1), .height = .literal(2), .format = .rgb8, .stride = .fromRaw(3), .pixels = &.{ 1, 2, 3, 4, 5, 6 } }, .{ .density = inch });
    try testing.expectEqualSlices(u8, "BM\x3e\x00\x00\x00\x00\x00\x00\x00\x36\x00\x00\x00" ++
        "\x28\x00\x00\x00\x01\x00\x00\x00\x02\x00\x00\x00\x01\x00\x18\x00\x00\x00\x00\x00\x08\x00\x00\x00" ++
        "\x13\x0b\x00\x00\x23\x2e\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
        "\x06\x05\x04\x00" ++ "\x03\x02\x01\x00", out.written());

    // Alpha: a V4 header (108), masks, and sRGB by name.
    out.clearRetainingCapacity();
    try bmp.encode(&out.writer, .{ .width = .literal(1), .height = .literal(1), .format = .rgba8, .stride = .fromRaw(4), .pixels = &.{ 1, 2, 3, 4 } }, .{});
    const alpha = out.written();
    try testing.expectEqual(@as(usize, 14 + 108 + 4), alpha.len);
    try testing.expectEqualSlices(u8, "\x6c\x00\x00\x00", alpha[14..18]);
    try testing.expectEqualSlices(u8, "\x20\x00\x03\x00\x00\x00", alpha[28..34]);
    try testing.expectEqualSlices(u8, "\x00\x00\xff\x00\x00\xff\x00\x00\xff\x00\x00\x00\x00\x00\x00\xff" ++ "BGRs", alpha[54..74]);
    try testing.expectEqualSlices(u8, "\x03\x02\x01\x04", alpha[122..]);

    // Indexed: its two colours and black for the index past them.
    out.clearRetainingCapacity();
    const palette = [_][4]u8{ .{ 1, 2, 3, 255 }, .{ 4, 5, 6, 255 } };
    try bmp.encode(&out.writer, .{ .width = .literal(2), .height = .literal(1), .format = .indexed8, .stride = .fromRaw(2), .pixels = &.{ 1, 2 }, .palette = &palette }, .{});
    try testing.expectEqualSlices(u8, "\x03\x00\x00\x00\x00\x00\x00\x00" ++ "\x03\x02\x01\x00\x06\x05\x04\x00\x00\x00\x00\x00" ++ "\x01\x02\x00\x00", out.written()[46..]);

    // Gray: every gray listed, each pixel its own.
    out.clearRetainingCapacity();
    try bmp.encode(&out.writer, .{ .width = .literal(1), .height = .literal(1), .format = .gray8, .stride = .fromRaw(1), .pixels = &.{200} }, .{});
    try testing.expectEqualSlices(u8, "\xc8\xc8\xc8\x00", out.written()[54 + 800 ..][0..4]);
    try testing.expectEqualSlices(u8, "\xc8\x00\x00\x00", out.written()[54 + 1024 ..]);
}

test "a file past 4 GiB, and a density BMP has no field for, are refused before a byte is written" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const row: [4]u8 = @splat(0);
    const one: aperture.View = .{ .width = .literal(1), .height = .literal(1), .format = .rgb8, .stride = .fromRaw(4), .pixels = &row };
    for ([_]aperture.Density{
        .{ .x = .literal(2), .y = .literal(1), .unit = .aspect },
        .{ .x = .literal(1 << 30), .y = .literal(1 << 30), .unit = .inch },
    }) |density| try testing.expectError(error.UnsupportedDensity, bmp.encode(&out.writer, one, .{ .density = density }));
    // Its size alone is looked at.
    var huge = one;
    huge.width = .literal(1 << 24);
    huge.height = .literal(1 << 24);
    try testing.expectError(error.TooLarge, bmp.encode(&out.writer, huge, .{}));
    try testing.expectEqual(@as(usize, 0), out.written().len);
}
