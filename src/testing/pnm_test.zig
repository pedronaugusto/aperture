//! Netpbm's formats, by files written out from its manual pages.

const std = @import("std");
const testing = std.testing;
const aperture = @import("../aperture.zig");
const pnm = aperture.pnm;

/// Decodes `file` in its native format, and holds it to `native` and `pixels`.
fn expect(file: []const u8, width: u32, height: u32, native: aperture.PixelFormat, pixels: []const u8) !void {
    var r: std.Io.Reader = .fixed(file);
    var d: pnm.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    const info = d.info();
    try testing.expectEqual([2]u32{ width, height }, [2]u32{ info.width.raw(), info.height.raw() });
    try testing.expectEqual(native, info.native);
    var image = try d.decode(testing.io, native);
    defer image.deinit();
    try testing.expectEqualSlices(u8, pixels, image.pixels);
    try testing.expectEqual(@as(?aperture.Format, .pnm), aperture.detect(file[0..@min(12, file.len)]));
}

test "digits: 1 is black, samples are scaled from the maximum, and comments stand anywhere" {
    // pbm(5): a row's digits need no space between them.
    try expect("P1\n# a letter\n3 2\n101\n0 1 0\n", 3, 2, .gray8, &.{ 0, 255, 0, 255, 0, 255 });
    // 15 is the most light: 7 of it is 119 of 255.
    try expect("P2 # one\n2 # two\n1\n15\n7 15", 2, 1, .gray8, &.{ 119, 255 });
    try expect("P3\n1 2 255\n255 0 7\n1 2 3\n", 1, 2, .rgb8, &.{ 255, 0, 7, 1, 2, 3 });
    // A maximum past 255 is 16 bits: 500 of 1000 is 32768 (0x8000) of 65535.
    try expect("P2\n2 1\n1000\n500 1000\n", 2, 1, .gray16, &.{ 0x00, 0x80, 0xff, 0xff });
}

test "bytes: bits from the high one with each row on its own byte, two bytes a sample past 255" {
    // Ten wide: the last six bits of a row's second byte are nothing.
    try expect("P4\n10 2\n" ++ "\xaa\xbf" ++ "\x0f\x40", 10, 2, .gray8, &.{ 0, 255, 0, 255, 0, 255, 0, 255, 0, 255, 255, 255, 255, 255, 0, 0, 0, 0, 255, 0 });
    try expect("P5\n3 1\n255\n" ++ "\x00\x23\xff", 3, 1, .gray8, &.{ 0, 0x23, 255 });
    try expect("P6\n1 1\n65535\n" ++ "\x12\x34\x00\x01\xff\xff", 1, 1, .rgb16, &.{ 0x34, 0x12, 0x01, 0x00, 0xff, 0xff });
    // One white space ends the maximum, and the next byte is a pixel's though
    // it be another, or the sign of a comment.
    try expect("P5 2 1 255 " ++ " #", 2, 1, .gray8, " #");
}

test "a PAM's fields come in any order, and its tuple type is what its samples are" {
    try expect("P7\nTUPLTYPE RGB_ALPHA\n# made by hand\n\nMAXVAL 255\nDEPTH 4\nHEIGHT 1\nWIDTH 1\nENDHDR\n\x01\x02\x03\x04", 1, 1, .rgba8, &.{ 1, 2, 3, 4 });
    try expect("P7\nWIDTH 2\nHEIGHT 1\nDEPTH 1\nMAXVAL 1\nTUPLTYPE BLACKANDWHITE\nENDHDR\n\x01\x00", 2, 1, .gray8, &.{ 255, 0 });
    try expect("P7\nWIDTH 1\nHEIGHT 1\nDEPTH 2\nMAXVAL 65535\nTUPLTYPE GRAYSCALE_ALPHA\nENDHDR\n\x01\x02\x03\x04", 1, 1, .graya16, &.{ 2, 1, 4, 3 });
    // Without a type, by the depth.
    try expect("P7\nWIDTH 1\nHEIGHT 1\nDEPTH 3\nMAXVAL 255\nENDHDR\n\x07\x08\x09", 1, 1, .rgb8, &.{ 7, 8, 9 });
}

test "what breaks the format's rules is refused, with the reason and the place" {
    const Case = struct { file: []const u8, err: aperture.DecodeError, reason: aperture.Diagnostic.Reason, offset: u64 };
    for ([_]Case{
        .{ .file = "P8 1 1 1 1 1 1", .err = error.Invalid, .reason = .signature, .offset = 0 },
        .{ .file = "P51 1 255 1", .err = error.Invalid, .reason = .signature, .offset = 0 },
        .{ .file = "P5 1x 1 255 1", .err = error.Invalid, .reason = .pnm_header, .offset = 3 },
        .{ .file = "P5 -1 1 255 1", .err = error.Invalid, .reason = .pnm_header, .offset = 3 },
        .{ .file = "P5 0 1 255 1", .err = error.Invalid, .reason = .dimensions, .offset = 3 },
        .{ .file = "P5 1 99999999999999999999999 255 1", .err = error.Invalid, .reason = .dimensions, .offset = 3 },
        .{ .file = "P5 1 1 0 1", .err = error.Invalid, .reason = .pnm_header, .offset = 7 },
        .{ .file = "P5 1 1 65536 1", .err = error.Invalid, .reason = .pnm_header, .offset = 7 },
        .{ .file = "P5 1 1 255", .err = error.Truncated, .reason = .truncated, .offset = 10 },
        // A sample past the maximum, in bytes and in digits, and no digit.
        .{ .file = "P5 2 1 9 \x09\x0a", .err = error.Invalid, .reason = .pixel_data, .offset = 10 },
        .{ .file = "P2 1 1 9 10 ", .err = error.Invalid, .reason = .pixel_data, .offset = 9 },
        .{ .file = "P1 1 1 2 ", .err = error.Invalid, .reason = .pixel_data, .offset = 7 },
        .{ .file = "P7\nWIDTH 1\nWIDTH 1\nENDHDR\n", .err = error.Invalid, .reason = .pnm_header, .offset = 11 },
        .{ .file = "P7\nWIDTH 1\nHEIGHT 1\nENDHDR\n", .err = error.Invalid, .reason = .pnm_header, .offset = 3 },
        .{ .file = "P7\nDEEP 1\nENDHDR\n", .err = error.Invalid, .reason = .pnm_header, .offset = 3 },
        .{ .file = "P7\nTUPLTYPE CMYK\nENDHDR\n", .err = error.Unsupported, .reason = .pnm_tuple, .offset = 3 },
        .{ .file = "P7\nWIDTH 1\nHEIGHT 1\nDEPTH 5\nMAXVAL 1\nENDHDR\n", .err = error.Unsupported, .reason = .pnm_tuple, .offset = 3 },
        .{ .file = "P7\nWIDTH 1\nHEIGHT 1\nDEPTH 3\nMAXVAL 1\nTUPLTYPE GRAYSCALE\nENDHDR\n", .err = error.Invalid, .reason = .pnm_tuple, .offset = 3 },
        .{ .file = "P7\nWIDTH " ++ &@as([260]u8, @splat('0')) ++ "1\n", .err = error.Invalid, .reason = .pnm_header, .offset = 3 },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.file});
        var r: std.Io.Reader = .fixed(case.file);
        var diagnostic: aperture.Diagnostic = .{};
        try testing.expectError(case.err, once(&r, &diagnostic));
        try testing.expectEqual(case.reason, diagnostic.reason);
        try testing.expectEqual(case.offset, diagnostic.offset.raw());
    }
}

fn once(r: *std.Io.Reader, diagnostic: *aperture.Diagnostic) !void {
    var d: pnm.Decoder = try .init(testing.allocator, r, .{ .diagnostic = diagnostic });
    defer d.deinit();
    var image = try d.decode(testing.io, d.info().native);
    image.deinit();
}

test "a header is held to 1 MiB, whatever fills it" {
    const most = 1 << 20;
    const Fill = struct { start: []const u8, with: []const u8 };
    const file = try testing.allocator.alloc(u8, most + 64);
    defer testing.allocator.free(file);
    // A comment, many short ones, white space, a number of zeros; and a PAM's
    // comment, comments, and empty lines.
    for ([_]Fill{
        .{ .start = "P5 #", .with = "x" },
        .{ .start = "P5 ", .with = "#\n" },
        .{ .start = "P5 ", .with = " " },
        .{ .start = "P5 ", .with = "0" },
        .{ .start = "P7\n#", .with = "x" },
        .{ .start = "P7\n", .with = "#\n" },
        .{ .start = "P7\n", .with = "\n" },
    }) |fill| {
        @memcpy(file[0..fill.start.len], fill.start);
        for (file[fill.start.len..], 0..) |*b, i| b.* = fill.with[i % fill.with.len];
        var r: std.Io.Reader = .fixed(file);
        var diagnostic: aperture.Diagnostic = .{};
        try testing.expectError(error.Invalid, pnm.Decoder.init(testing.allocator, &r, .{ .diagnostic = &diagnostic }));
        try testing.expectEqual(aperture.Diagnostic.Reason.pnm_header, diagnostic.reason);
        try testing.expectEqual(@as(u64, most), diagnostic.offset.raw());
        // No byte past the most is read.
        try testing.expectEqual(@as(usize, 64), r.bufferedLen());
    }

    // One of exactly so many bytes, and one more.
    const rest = "\n1 1 255 ";
    for ([_]usize{ most, most + 1 }) |len| {
        @memset(file[0..len], 'x');
        file[0..4].* = "P5 #".*;
        @memcpy(file[len - rest.len ..][0..rest.len], rest);
        file[len] = 7;
        var r: std.Io.Reader = .fixed(file[0 .. len + 1]);
        const decoded = aperture.decode(testing.allocator, testing.io, &r, .gray8, .{ .format = .pnm });
        if (len > most) {
            try testing.expectError(error.Invalid, decoded);
            continue;
        }
        var image = try decoded;
        defer image.deinit();
        try testing.expectEqualSlices(u8, &.{7}, image.pixels);
    }
}

test "white space among the pixels is not held to the header's length" {
    const file = try testing.allocator.alloc(u8, (1 << 20) + 64);
    defer testing.allocator.free(file);
    @memset(file, ' ');
    file[0..9].* = "P2 1 1 9 ".*;
    file[file.len - 1] = '9';
    try expect(file, 1, 1, .gray8, &.{255});
}

test "images one after another are read one decoder at a time" {
    var r: std.Io.Reader = .fixed("P5 1 1 255 \x05" ++ "P6 1 1 255 \x06\x07\x08");
    for ([_][]const u8{ &.{5}, &.{ 6, 7, 8 } }) |want| {
        var d: pnm.Decoder = try .init(testing.allocator, &r, .{});
        defer d.deinit();
        var image = try d.decode(testing.io, d.info().native);
        defer image.deinit();
        try testing.expectEqualSlices(u8, want, image.pixels);
    }
    try testing.expectError(error.EndOfStream, r.takeByte());
}

test "an image is written in the plainest format that holds it, its samples whole" {
    const palette = [_][4]u8{ .{ 1, 2, 3, 255 }, .{ 4, 5, 6, 255 } };
    const Case = struct { format: aperture.PixelFormat, pixels: []const u8, file: []const u8 };
    for ([_]Case{
        .{ .format = .gray8, .pixels = &.{ 9, 10 }, .file = "P5\n2 1\n255\n\x09\x0a" },
        .{ .format = .bgra8, .pixels = &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, .file = "P7\nWIDTH 2\nHEIGHT 1\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n\x03\x02\x01\x04\x07\x06\x05\x08" },
        .{ .format = .graya16, .pixels = &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, .file = "P7\nWIDTH 2\nHEIGHT 1\nDEPTH 2\nMAXVAL 65535\nTUPLTYPE GRAYSCALE_ALPHA\nENDHDR\n\x02\x01\x04\x03\x06\x05\x08\x07" },
        .{ .format = .rgb16, .pixels = &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }, .file = "P6\n2 1\n65535\n\x02\x01\x04\x03\x06\x05\x08\x07\x0a\x09\x0c\x0b" },
        .{ .format = .indexed8, .pixels = &.{ 1, 0 }, .file = "P6\n2 1\n255\n\x04\x05\x06\x01\x02\x03" },
    }) |case| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try pnm.encode(&out.writer, .{ .width = .literal(2), .height = .literal(1), .format = case.format, .stride = case.format.rowBytes(2), .pixels = case.pixels, .palette = &palette });
        try testing.expectEqualSlices(u8, case.file, out.written());
    }
}

test "text that begins as a PNM's two characters do is not taken for one" {
    for ([_][]const u8{ "P1 is the first", "P2P sharing", "P7 332\n#XVVERSION", "P6", "P9\n1 1 1 1 1", "Plain text" }) |text| {
        try testing.expectEqual(@as(?aperture.Format, null), aperture.detect(text));
    }
}
