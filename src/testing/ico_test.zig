//! ICO: directories and bitmaps written out from Windows's documentation, and
//! PNGs through aperture's own encoder, whose pixels are known.

const std = @import("std");
const testing = std.testing;
const aperture = @import("../aperture.zig");
const ico = aperture.ico;

/// A picture and what the directory says of it.
const Entry = struct { width: u8, height: u8, bits: u16, bytes: []const u8 };

fn icon(gpa: std.mem.Allocator, entries: []const Entry) ![]u8 {
    var file: std.Io.Writer.Allocating = .init(gpa);
    errdefer file.deinit();
    const w = &file.writer;
    for ([_]u16{ 0, 1, @intCast(entries.len) }) |v| try w.writeInt(u16, v, .little);
    var at: usize = 6 + entries.len * 16;
    for (entries) |e| {
        try w.writeAll(&.{ e.width, e.height, 0, 0, 1, 0 });
        try w.writeInt(u16, e.bits, .little);
        try w.writeInt(u32, @intCast(e.bytes.len), .little);
        try w.writeInt(u32, @intCast(at), .little);
        at += e.bytes.len;
    }
    for (entries) |e| try w.writeAll(e.bytes);
    return file.toOwnedSlice();
}

/// A BITMAPINFOHEADER of one plane, its height the colours' and the mask's.
fn header(comptime width: u8, comptime height: u8, comptime bits: u8) *const [40]u8 {
    return "\x28\x00\x00\x00" ++ [_]u8{ width, 0, 0, 0, height * 2, 0, 0, 0, 1, 0, bits, 0 } ++ @as([24]u8, @splat(0));
}

/// Two by two in 24 bits, from the bottom up, and a mask of the top right
/// pixel and the bottom left.
const masked = header(2, 2, 24) ++
    "\x01\x02\x03\x04\x05\x06\x00\x00" ++ "\x07\x08\x09\x0a\x0b\x0c\x00\x00" ++
    "\x80\x00\x00\x00" ++ "\x40\x00\x00\x00";
const masked_pixels = [16]u8{ 9, 8, 7, 255, 0, 0, 0, 0, 0, 0, 0, 0, 6, 5, 4, 255 };

/// Two by one in 32 bits, the first half clear, and a mask of the second.
const clear = header(2, 1, 32) ++ "\x01\x02\x03\x80\x04\x05\x06\xff" ++ "\x40\x00\x00\x00";

/// One by one, the same but without any alpha.
const alphaless = header(1, 1, 32) ++ "\x01\x02\x03\x00" ++ "\x00\x00\x00\x00";

/// One by one in 8 bits, its compression 1.
const run_lengths = header(1, 1, 8)[0..16] ++ "\x01" ++ header(1, 1, 8)[17..];

/// A header of two colours listed, and those.
fn listing(comptime width: u8, comptime height: u8, comptime bits: u8) *const [48]u8 {
    return header(width, height, bits)[0..32] ++ "\x02\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ "\x01\x02\x03\x00" ++ "\x04\x05\x06\x00";
}

/// Two by one in 1, 4 and 8 bits: the second colour and the first, one of them
/// masked.
const of_1_bit = listing(2, 1, 1) ++ "\x80\x00\x00\x00" ++ "\x40\x00\x00\x00";
const of_4_bits = listing(2, 1, 4) ++ "\x10\x00\x00\x00" ++ "\x40\x00\x00\x00";
const of_8_bits = listing(2, 1, 8) ++ "\x01\x00\x00\x00" ++ "\x40\x00\x00\x00";

/// One by one in 16 bits, five a colour: all of red.
const of_16_bits = header(1, 1, 16) ++ "\x00\x7c\x00\x00" ++ "\x00\x00\x00\x00";

/// One by one in 24 bits, the list before them read past.
const advised = listing(1, 1, 24) ++ "\x07\x08\x09\x00" ++ "\x00\x00\x00\x00";

/// One by one in 24 bits, with 2^32 - 1 colours listed that are not there.
const many_colours = header(1, 1, 24)[0..32] ++ "\xff\xff\xff\xff" ++ "\x00\x00\x00\x00" ++ "\x01\x02\x03\x00" ++ "\x00\x00\x00\x00";

fn pngOf(gpa: std.mem.Allocator, image: aperture.View, options: aperture.png.EncodeOptions) ![]u8 {
    var file: std.Io.Writer.Allocating = .init(gpa);
    errdefer file.deinit();
    try aperture.png.encode(gpa, &file.writer, image, options);
    return file.toOwnedSlice();
}

const rgb = [12]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
const rgb_view: aperture.View = .{ .width = .literal(4), .height = .literal(1), .format = .rgb8, .stride = .fromRaw(12), .pixels = &rgb };

test "a bitmap's mask makes a pixel clear, and gives way to alpha of its own" {
    const Case = struct { width: u8, height: u8, bytes: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .width = 2, .height = 2, .bytes = masked, .want = &masked_pixels },
        .{ .width = 2, .height = 1, .bytes = clear, .want = &.{ 3, 2, 1, 128, 6, 5, 4, 255 } },
        // So a mask that is not there is not missed.
        .{ .width = 2, .height = 1, .bytes = clear[0..48], .want = &.{ 3, 2, 1, 128, 6, 5, 4, 255 } },
        .{ .width = 1, .height = 1, .bytes = alphaless, .want = &.{ 3, 2, 1, 255 } },
        .{ .width = 2, .height = 1, .bytes = of_1_bit, .want = &.{ 6, 5, 4, 255, 0, 0, 0, 0 } },
        .{ .width = 2, .height = 1, .bytes = of_4_bits, .want = &.{ 6, 5, 4, 255, 0, 0, 0, 0 } },
        .{ .width = 2, .height = 1, .bytes = of_8_bits, .want = &.{ 6, 5, 4, 255, 0, 0, 0, 0 } },
        .{ .width = 1, .height = 1, .bytes = of_16_bits, .want = &.{ 255, 0, 0, 255 } },
        .{ .width = 1, .height = 1, .bytes = advised, .want = &.{ 9, 8, 7, 255 } },
    }) |case| {
        const file = try icon(testing.allocator, &.{.{ .width = case.width, .height = case.height, .bits = 0, .bytes = case.bytes }});
        defer testing.allocator.free(file);
        try testing.expectEqual(@as(?aperture.Format, .ico), aperture.detect(file));
        var r: std.Io.Reader = .fixed(file);
        var d: ico.Decoder = try .init(testing.allocator, &r, .{});
        defer d.deinit();
        try testing.expectEqual(aperture.PixelFormat.rgba8, d.info().native);
        // As often as it is asked for, in any format but by a palette.
        for (0..2) |_| {
            var image = try d.decode(testing.io, .rgba8);
            defer image.deinit();
            try testing.expectEqualSlices(u8, case.want, image.pixels);
        }
        try testing.expectError(error.Unsupported, d.decode(testing.io, .indexed8));
        var other = try d.decode(testing.io, .bgra8);
        defer other.deinit();
        for (0..case.want.len / 4) |i| {
            const p = case.want[i * 4 ..][0..4];
            try testing.expectEqualSlices(u8, &.{ p[2], p[1], p[0], p[3] }, other.pixels[i * 4 ..][0..4]);
        }
    }
}

test "the directory is listed, the best picture is the largest and then the deepest, and any is decoded" {
    const profile = blk: {
        var p: [128]u8 = @splat(0);
        p[3] = 128;
        p[16..20].* = "RGB ".*;
        p[36..40].* = "acsp".*;
        break :blk p;
    };
    const deep = try pngOf(testing.allocator, rgb_view, .{ .reduce = false, .icc = &profile, .density = .{ .x = .literal(3), .y = .literal(4), .unit = .metre } });
    defer testing.allocator.free(deep);
    const file = try icon(testing.allocator, &.{
        .{ .width = 2, .height = 2, .bits = 24, .bytes = masked },
        .{ .width = 0, .height = 0, .bits = 8, .bytes = alphaless },
        .{ .width = 0, .height = 0, .bits = 32, .bytes = deep },
        .{ .width = 0, .height = 0, .bits = 32, .bytes = alphaless },
    });
    defer testing.allocator.free(file);
    var r: std.Io.Reader = .fixed(file);
    var d: ico.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    try testing.expectEqual(@as(usize, 4), d.pictures.len);
    try testing.expectEqual([3]u32{ 2, 2, 24 }, [3]u32{ d.pictures[0].width.raw(), d.pictures[0].height.raw(), d.pictures[0].bits });
    try testing.expectEqual(@as(u32, 256), d.pictures[1].width.raw());
    try testing.expectEqual(@as(usize, 2), d.best);
    // By its own header, not the directory's.
    const info = d.info();
    try testing.expectEqual(aperture.Format.ico, info.format);
    try testing.expectEqual([2]u32{ 4, 1 }, [2]u32{ info.width.raw(), info.height.raw() });
    try testing.expectEqual(aperture.PixelFormat.rgb8, info.native);
    try testing.expectEqual(@as(u32, 4), info.density.?.y.raw());
    try testing.expectEqualSlices(u8, &profile, info.icc.?);

    var best = try d.decode(testing.io, .rgb8);
    defer best.deinit();
    try testing.expectEqualSlices(u8, &rgb, best.pixels);
    var first = try d.decodePicture(testing.io, 0, .rgba8);
    defer first.deinit();
    try testing.expectEqualSlices(u8, &masked_pixels, first.pixels);
    // `info`'s are its own still.
    try testing.expectEqualSlices(u8, &profile, d.info().icc.?);
}

test "a picture that is an animated PNG is its still" {
    const moving = @embedFile("animated-red-blue.apng");
    const file = try icon(testing.allocator, &.{.{ .width = 64, .height = 48, .bits = 32, .bytes = moving }});
    defer testing.allocator.free(file);
    var r: std.Io.Reader = .fixed(file);
    var d: ico.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    try testing.expectEqual(@as(?u32, null), d.info().frames);
    try testing.expectEqual(@as(?u32, null), d.info().loops);
    var image = try d.decode(testing.io, .rgba8);
    defer image.deinit();
    r = .fixed(moving);
    var still = try aperture.decode(testing.allocator, testing.io, &r, .rgba8, .{});
    defer still.deinit();
    try testing.expectEqualSlices(u8, still.pixels, image.pixels);
}

test "a directory or a picture that breaks its rules is refused, placed from the file's start" {
    const deep = try pngOf(testing.allocator, rgb_view, .{});
    defer testing.allocator.free(deep);
    // One PNG at 22: its signature's 8 bytes, then IHDR, whose CRC is its last
    // four of 25.
    const good = try icon(testing.allocator, &.{.{ .width = 4, .height = 1, .bits = 32, .bytes = deep }});
    defer testing.allocator.free(good);
    const Case = struct { at: usize, byte: u8, err: aperture.DecodeError, reason: aperture.Diagnostic.Reason, offset: u64 };
    for ([_]Case{
        .{ .at = 2, .byte = 2, .err = error.Invalid, .reason = .signature, .offset = 0 },
        .{ .at = 4, .byte = 0, .err = error.Invalid, .reason = .ico_directory, .offset = 4 },
        // Bytes that start inside the directory, and two that end past the file.
        .{ .at = 18, .byte = 21, .err = error.Invalid, .reason = .ico_directory, .offset = 6 },
        .{ .at = 18, .byte = 23, .err = error.Truncated, .reason = .truncated, .offset = 6 },
        .{ .at = 17, .byte = 1, .err = error.Truncated, .reason = .truncated, .offset = 6 },
        .{ .at = 22 + 29, .byte = deep[29] ^ 1, .err = error.Corrupt, .reason = .png_crc, .offset = 22 + 8 },
        // No longer a PNG: a bitmap whose header is of no length known.
        .{ .at = 22, .byte = 0, .err = error.Unsupported, .reason = .bmp_header, .offset = 22 },
    }) |case| {
        const bad = try testing.allocator.dupe(u8, good);
        defer testing.allocator.free(bad);
        bad[case.at] = case.byte;
        var diagnostic: aperture.Diagnostic = .{};
        var r: std.Io.Reader = .fixed(bad);
        try testing.expectError(case.err, ico.Decoder.init(testing.allocator, &r, .{ .diagnostic = &diagnostic }));
        try testing.expectEqual(case.reason, diagnostic.reason);
        try testing.expectEqual(case.offset, diagnostic.offset.raw());
    }
    // Every part of a file is short of its picture.
    for (0..good.len) |n| {
        var r: std.Io.Reader = .fixed(good[0..n]);
        try testing.expectError(error.Truncated, ico.Decoder.init(testing.allocator, &r, .{}));
    }
}

test "a mask or colours the picture needs and has not are Truncated, and run lengths are not an icon's" {
    for ([_]struct { bytes: []const u8, err: aperture.DecodeError }{
        .{ .bytes = masked[0 .. masked.len - 5], .err = error.Truncated },
        .{ .bytes = alphaless[0..44], .err = error.Truncated },
        .{ .bytes = run_lengths, .err = error.Unsupported },
        .{ .bytes = many_colours, .err = error.Truncated },
    }) |case| {
        const file = try icon(testing.allocator, &.{.{ .width = 1, .height = 1, .bits = 0, .bytes = case.bytes }});
        defer testing.allocator.free(file);
        var r: std.Io.Reader = .fixed(file);
        try testing.expectError(case.err, aperture.decode(testing.allocator, testing.io, &r, .rgba8, .{}));
    }
}

test "the file, its pictures and what is decoded are held to the limits, and given back when memory runs out" {
    const deep = try pngOf(testing.allocator, rgb_view, .{});
    defer testing.allocator.free(deep);
    const file = try icon(testing.allocator, &.{
        .{ .width = 4, .height = 1, .bits = 32, .bytes = deep },
        .{ .width = 2, .height = 2, .bits = 24, .bytes = masked },
    });
    defer testing.allocator.free(file);
    try testing.checkAllAllocationFailures(testing.allocator, everyPicture, .{file});
    const Case = struct { limits: aperture.Limits, offset: u64 };
    for ([_]Case{
        .{ .limits = .{ .frames = .fromRaw(1) }, .offset = 4 },
        .{ .limits = .{ .memory = .fromRaw(file.len - 1) }, .offset = 0 },
        .{ .limits = .{ .memory = .fromRaw(file.len) }, .offset = 4 },
        // The PNG's own refusal, at its IHDR.
        .{ .limits = .{ .pixels = .fromRaw(3) }, .offset = 38 + 8 },
    }) |case| {
        var diagnostic: aperture.Diagnostic = .{};
        var r: std.Io.Reader = .fixed(file);
        try testing.expectError(error.TooLarge, ico.Decoder.init(testing.allocator, &r, .{ .limits = case.limits, .diagnostic = &diagnostic }));
        try testing.expectEqual(aperture.Diagnostic.Reason.limit, diagnostic.reason);
        try testing.expectEqual(case.offset, diagnostic.offset.raw());
    }
}

fn everyPicture(gpa: std.mem.Allocator, file: []const u8) !void {
    var r: std.Io.Reader = .fixed(file);
    var d: ico.Decoder = try .init(gpa, &r, .{});
    defer d.deinit();
    for (0..d.pictures.len) |i| {
        var image = try d.decodePicture(testing.io, i, .rgb8);
        image.deinit();
    }
}

test "pictures are written in their order, each a PNG in RGBA, and come back" {
    const wide: [256 * 2]u8 = @splat(9);
    const palette = [_][4]u8{ .{ 1, 2, 3, 0 }, .{ 4, 5, 6, 255 } };
    const pictures = [_]aperture.View{
        .{ .width = .literal(256), .height = .literal(2), .format = .gray8, .stride = .fromRaw(256), .pixels = &wide },
        .{ .width = .literal(2), .height = .literal(1), .format = .indexed8, .stride = .fromRaw(2), .pixels = &.{ 1, 0 }, .palette = &palette },
    };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try ico.encode(testing.allocator, &out.writer, &pictures);
    const file = out.written();
    try testing.expectEqualSlices(u8, "\x00\x00\x01\x00\x02\x00" ++ "\x00\x02\x00\x00\x01\x00\x20\x00", file[0..14]);
    try testing.expectEqualSlices(u8, "\x02\x01\x00\x00\x01\x00\x20\x00", file[22..30]);
    var r: std.Io.Reader = .fixed(file);
    var d: ico.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    // The first starts after the directory, the second after it, to the end.
    try testing.expectEqual(@as(u32, 38), d.pictures[0].at);
    try testing.expectEqual(d.pictures[0].at + d.pictures[0].len, d.pictures[1].at);
    try testing.expectEqual(file.len, d.pictures[1].at + d.pictures[1].len);
    // IHDR's depth and colour type: 8 bits, RGBA.
    try testing.expectEqualSlices(u8, "\x08\x06", file[38 + 24 ..][0..2]);
    var second = try d.decodePicture(testing.io, 1, .rgba8);
    defer second.deinit();
    try testing.expectEqualSlices(u8, &.{ 4, 5, 6, 255, 1, 2, 3, 0 }, second.pixels);
    var first = try d.decode(testing.io, .gray8);
    defer first.deinit();
    try testing.expectEqualSlices(u8, &wide, first.pixels);
}

test "an icon of nothing, or of a picture past 256 pixels, is refused before a byte is written" {
    const row: [257]u8 = @splat(0);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(error.NoPictures, ico.encode(testing.allocator, &out.writer, &.{}));
    try testing.expectError(error.TooLarge, ico.encode(testing.allocator, &out.writer, &.{.{ .width = .literal(257), .height = .literal(1), .format = .gray8, .stride = .fromRaw(257), .pixels = &row }}));
    try testing.expectError(error.TooLarge, ico.encode(testing.allocator, &out.writer, &.{.{ .width = .literal(1), .height = .literal(257), .format = .gray8, .stride = .fromRaw(1), .pixels = &row }}));
    try testing.expectEqual(@as(usize, 0), out.written().len);
}

test "a changed icon gives an image or a named error" {
    const shakedown = @import("shakedown");
    try shakedown.check(testing.allocator, {}, struct {
        fn run(_: void, case: *shakedown.Case) !void {
            const gen = shakedown.gen;
            const deep = try pngOf(case.gpa, rgb_view, .{});
            const file = try icon(case.gpa, &.{
                .{ .width = 4, .height = 1, .bits = 32, .bytes = deep },
                .{ .width = 2, .height = 2, .bits = 24, .bytes = masked },
                .{ .width = 2, .height = 1, .bits = 32, .bytes = clear },
            });
            for (0..gen.intRange(case.source, usize, 1, 5)) |_| file[gen.intRange(case.source, usize, 0, file.len - 1)] = gen.int(case.source, u8);
            var r: std.Io.Reader = .fixed(file[0..gen.intRange(case.source, usize, file.len / 2, file.len)]);
            var d = ico.Decoder.init(testing.allocator, &r, .{ .limits = .{ .memory = .literal("4MiB") } }) catch return;
            defer d.deinit();
            for (0..d.pictures.len) |i| {
                var image = d.decodePicture(testing.io, i, .bgra8) catch continue;
                image.deinit();
            }
        }
    }.run, .{ .cases = 500, .seed = 0x1c0 });
}
