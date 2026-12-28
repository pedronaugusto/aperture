//! TGA, by files written out from its specification's tables.

const std = @import("std");
const testing = std.testing;
const aperture = @import("../aperture.zig");
const tga = aperture.tga;

/// What a file's header says; its map and its pixels follow.
const Head = struct {
    name: u8 = 0,
    map: u8 = 0,
    kind: u8,
    first: u16 = 0,
    len: u16 = 0,
    map_depth: u8 = 0,
    width: u16,
    height: u16,
    depth: u8,
    descriptor: u8 = 0,

    fn bytes(h: Head) [18]u8 {
        var b: [18]u8 = @splat(0);
        b[0] = h.name;
        b[1] = h.map;
        b[2] = h.kind;
        std.mem.writeInt(u16, b[3..5], h.first, .little);
        std.mem.writeInt(u16, b[5..7], h.len, .little);
        b[7] = h.map_depth;
        // An image's place on a screen changes nothing.
        b[8] = 9;
        std.mem.writeInt(u16, b[12..14], h.width, .little);
        std.mem.writeInt(u16, b[14..16], h.height, .little);
        b[16] = h.depth;
        b[17] = h.descriptor;
        return b;
    }
};

const Case = struct { head: Head, rest: []const u8, native: aperture.PixelFormat, pixels: []const u8 };

fn expect(c: Case) !void {
    const file = try std.mem.concat(testing.allocator, u8, &.{ &c.head.bytes(), c.rest });
    defer testing.allocator.free(file);
    var r: std.Io.Reader = .fixed(file);
    var d: tga.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    try testing.expectEqual(c.native, d.info().native);
    try testing.expectEqual(aperture.Format.tga, d.info().format);
    r = .fixed(file);
    // Named, as nothing at its start tells it.
    try testing.expectEqual(@as(?aperture.Format, null), aperture.detect(file[0..12]));
    var image = try aperture.decode(testing.allocator, testing.io, &r, if (c.native == .indexed8) .rgba8 else c.native, .{ .format = .tga });
    defer image.deinit();
    try testing.expectEqualSlices(u8, c.pixels, image.pixels);
}

test "true colour of each depth, blue first, alpha of 32 bits always and of 16 where the descriptor counts it" {
    const one: Head = .{ .kind = 2, .width = 1, .height = 1, .depth = 24 };
    var h = one;
    try expect(.{ .head = h, .rest = "\x01\x02\x03", .native = .rgb8, .pixels = &.{ 3, 2, 1 } });
    h.depth = 32;
    for ([_]u8{ 0, 8 }) |counted| {
        h.descriptor = counted;
        try expect(.{ .head = h, .rest = "\x01\x02\x03\x04", .native = .rgba8, .pixels = &.{ 3, 2, 1, 4 } });
    }
    // 0 11111 10000 00001, low byte first: 31, 16 and 1 of 31 are 255, 131.6
    // and 8.2 of 255.
    h.depth = 15;
    h.descriptor = 0;
    try expect(.{ .head = h, .rest = "\x01\x7e", .native = .rgb8, .pixels = &.{ 255, 132, 8 } });
    h.depth = 16;
    try expect(.{ .head = h, .rest = "\x01\x7e", .native = .rgb8, .pixels = &.{ 255, 132, 8 } });
    h.descriptor = 1;
    h.width = 2;
    try expect(.{ .head = h, .rest = "\x01\x7e\x01\xfe", .native = .rgba8, .pixels = &.{ 255, 132, 8, 0, 255, 132, 8, 255 } });
}

test "alpha that is zero throughout is none where the descriptor counts none, and in 16 bits" {
    var h: Head = .{ .kind = 2, .width = 1, .height = 2, .depth = 32 };
    try expect(.{ .head = h, .rest = "\x01\x02\x03\x00\x04\x05\x06\x00", .native = .rgba8, .pixels = &.{ 6, 5, 4, 255, 3, 2, 1, 255 } });
    try expect(.{ .head = h, .rest = "\x01\x02\x03\x00\x04\x05\x06\x07", .native = .rgba8, .pixels = &.{ 6, 5, 4, 7, 3, 2, 1, 0 } });
    h.descriptor = 8;
    try expect(.{ .head = h, .rest = "\x01\x02\x03\x00\x04\x05\x06\x00", .native = .rgba8, .pixels = &.{ 6, 5, 4, 0, 3, 2, 1, 0 } });
    h.depth = 16;
    h.descriptor = 1;
    try expect(.{ .head = h, .rest = "\x01\x7e\x01\x7e", .native = .rgba8, .pixels = &.{ 255, 132, 8, 255, 255, 132, 8, 255 } });
    // A map's colours as pixels are, all of them together.
    h = .{ .map = 1, .kind = 1, .len = 2, .map_depth = 32, .width = 2, .height = 1, .depth = 8 };
    try expect(.{ .head = h, .rest = "\x01\x02\x03\x00\x04\x05\x06\x00" ++ "\x00\x01", .native = .indexed8, .pixels = &.{ 3, 2, 1, 255, 6, 5, 4, 255 } });
    h.descriptor = 8;
    try expect(.{ .head = h, .rest = "\x01\x02\x03\x00\x04\x05\x06\x00" ++ "\x00\x01", .native = .indexed8, .pixels = &.{ 3, 2, 1, 0, 6, 5, 4, 0 } });
}

test "rows from any corner come out top down and left to right" {
    // Two by two, gray, as stored.
    const Corner = struct { descriptor: u8, pixels: *const [4]u8 };
    for ([_]Corner{
        .{ .descriptor = 0x00, .pixels = &.{ 3, 4, 1, 2 } },
        .{ .descriptor = 0x10, .pixels = &.{ 4, 3, 2, 1 } },
        .{ .descriptor = 0x20, .pixels = &.{ 1, 2, 3, 4 } },
        .{ .descriptor = 0x30, .pixels = &.{ 2, 1, 4, 3 } },
    }) |corner| {
        try expect(.{ .head = .{ .kind = 3, .width = 2, .height = 2, .depth = 8, .descriptor = corner.descriptor }, .rest = "\x01\x02\x03\x04", .native = .gray8, .pixels = corner.pixels });
    }
    try expect(.{ .head = .{ .kind = 3, .width = 1, .height = 1, .depth = 16, .descriptor = 0x28 }, .rest = "\x01\x02", .native = .graya8, .pixels = &.{ 1, 2 } });
}

test "a colour map begins at the index it says, after the file's name; one beside true colour is read past" {
    const mapped: Head = .{ .name = 3, .map = 1, .kind = 1, .first = 2, .len = 2, .map_depth = 24, .width = 4, .height = 1, .depth = 8 };
    // Indices before the map and past it are opaque black.
    try expect(.{ .head = mapped, .rest = "abc" ++ "\x01\x02\x03\x04\x05\x06" ++ "\x02\x03\x00\x09", .native = .indexed8, .pixels = &.{ 3, 2, 1, 255, 6, 5, 4, 255, 0, 0, 0, 255, 0, 0, 0, 255 } });
    try expect(.{ .head = .{ .map = 1, .kind = 2, .len = 2, .map_depth = 16, .width = 1, .height = 1, .depth = 24 }, .rest = "\xff\xff\xff\xff" ++ "\x01\x02\x03", .native = .rgb8, .pixels = &.{ 3, 2, 1 } });
}

test "a colour map's entries have alpha as pixels of their depth do" {
    var h: Head = .{ .map = 1, .kind = 1, .len = 1, .map_depth = 32, .width = 1, .height = 1, .depth = 8 };
    for ([_]u8{ 0, 8 }) |counted| {
        h.descriptor = counted;
        try expect(.{ .head = h, .rest = "\x01\x02\x03\x04" ++ "\x00", .native = .indexed8, .pixels = &.{ 3, 2, 1, 4 } });
    }
    h.map_depth = 16;
    h.descriptor = 0;
    try expect(.{ .head = h, .rest = "\x01\x7e" ++ "\x00", .native = .indexed8, .pixels = &.{ 255, 132, 8, 255 } });
    h.descriptor = 1;
    h.len = 2;
    try expect(.{ .head = h, .rest = "\x01\x7e\x01\xfe" ++ "\x00", .native = .indexed8, .pixels = &.{ 255, 132, 8, 0 } });
}

test "a caller who knows a fourth byte means nothing decodes to a format without alpha" {
    const h: Head = .{ .kind = 2, .width = 1, .height = 1, .depth = 32 };
    const file = try std.mem.concat(testing.allocator, u8, &.{ &h.bytes(), "\x01\x02\x03\x00" });
    defer testing.allocator.free(file);
    var r: std.Io.Reader = .fixed(file);
    var image = try aperture.decode(testing.allocator, testing.io, &r, .rgb8, .{ .format = .tga });
    defer image.deinit();
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1 }, image.pixels);
}

test "packets store a run once or pixels as they are, and may pass a row's end" {
    // Three by two from the top: four of one, then two as they are.
    try expect(.{
        .head = .{ .kind = 10, .width = 3, .height = 2, .depth = 24, .descriptor = 0x20 },
        .rest = "\x83\x01\x02\x03" ++ "\x01\x04\x05\x06\x07\x08\x09",
        .native = .rgb8,
        .pixels = &.{ 3, 2, 1, 3, 2, 1, 3, 2, 1, 3, 2, 1, 6, 5, 4, 9, 8, 7 },
    });
    try expect(.{ .head = .{ .kind = 11, .width = 3, .height = 1, .depth = 8 }, .rest = "\x00\x05\x81\x06", .native = .gray8, .pixels = &.{ 5, 6, 6 } });
}

test "what breaks the format's rules, or aperture does not read, is refused with the reason and the place" {
    const gray: Head = .{ .kind = 3, .width = 1, .height = 1, .depth = 8 };
    const Refusal = struct { head: Head, rest: []const u8 = "\x00\x00\x00\x00", err: aperture.DecodeError, reason: aperture.Diagnostic.Reason, offset: u64 };
    var cases = [_]Refusal{
        .{ .head = gray, .err = error.Invalid, .reason = .tga_header, .offset = 1 },
        .{ .head = gray, .err = error.Invalid, .reason = .tga_type, .offset = 2 },
        .{ .head = gray, .err = error.Unsupported, .reason = .tga_type, .offset = 2 },
        .{ .head = gray, .err = error.Unsupported, .reason = .tga_depth, .offset = 16 },
        .{ .head = gray, .err = error.Unsupported, .reason = .tga_header, .offset = 17 },
        .{ .head = gray, .err = error.Invalid, .reason = .dimensions, .offset = 12 },
        // Mapped without a map, and a map of 8 bits an entry.
        .{ .head = gray, .err = error.Invalid, .reason = .tga_map, .offset = 3 },
        .{ .head = gray, .err = error.Invalid, .reason = .tga_map, .offset = 3 },
        // Two pixels in a packet, one in the image.
        .{ .head = gray, .rest = "\x81\x00", .err = error.Invalid, .reason = .pixel_data, .offset = 20 },
        .{ .head = gray, .rest = "", .err = error.Truncated, .reason = .truncated, .offset = 18 },
    };
    cases[0].head.map = 2;
    cases[1].head.kind = 4;
    cases[2].head.kind = 0;
    cases[3].head.depth = 16;
    cases[4].head.descriptor = 0x40;
    cases[5].head.height = 0;
    cases[6].head.kind = 1;
    cases[7].head.kind = 1;
    cases[7].head.map = 1;
    cases[7].head.len = 1;
    cases[7].head.map_depth = 8;
    cases[8].head.kind = 11;
    for (cases) |case| {
        const file = try std.mem.concat(testing.allocator, u8, &.{ &case.head.bytes(), case.rest });
        defer testing.allocator.free(file);
        var r: std.Io.Reader = .fixed(file);
        var diagnostic: aperture.Diagnostic = .{};
        try testing.expectError(case.err, aperture.decode(testing.allocator, testing.io, &r, .rgba8, .{ .format = .tga, .diagnostic = &diagnostic }));
        try testing.expectEqual(case.reason, diagnostic.reason);
        try testing.expectEqual(case.offset, diagnostic.offset.raw());
    }
}

const four_zeros = "\x00\x00\x00\x00";
const nine_zeros = four_zeros ++ four_zeros ++ "\x00";
const footer = four_zeros ++ four_zeros ++ "TRUEVISION-XFILE.\x00";

test "each kind of image as it is written, stored pixel by pixel and in packets" {
    const palette = [_][4]u8{ .{ 1, 2, 3, 255 }, .{ 4, 5, 6, 255 } };
    const gray = [8]u8{ 1, 1, 2, 3, 7, 7, 7, 7 };
    const Written = struct { format: aperture.PixelFormat, width: u8, pixels: []const u8, rle: bool, file: []const u8 };
    for ([_]Written{
        // Bottom row first. Two alike in a row's middle are cheaper stored.
        .{ .format = .gray8, .width = 4, .pixels = &gray, .rle = false, .file = "\x00\x00\x03" ++ nine_zeros ++ "\x04\x00\x02\x00\x08\x00" ++ "\x07\x07\x07\x07\x01\x01\x02\x03" ++ footer },
        .{ .format = .gray8, .width = 4, .pixels = &gray, .rle = true, .file = "\x00\x00\x0b" ++ nine_zeros ++ "\x04\x00\x02\x00\x08\x00" ++ "\x83\x07" ++ "\x03\x01\x01\x02\x03" ++ footer },
        .{ .format = .rgb8, .width = 1, .pixels = &.{ 1, 2, 3, 4, 5, 6 }, .rle = true, .file = "\x00\x00\x0a" ++ nine_zeros ++ "\x01\x00\x02\x00\x18\x00" ++ "\x00\x06\x05\x04" ++ "\x00\x03\x02\x01" ++ footer },
        .{ .format = .graya8, .width = 1, .pixels = &.{ 1, 2, 3, 4 }, .rle = false, .file = "\x00\x00\x02" ++ nine_zeros ++ "\x01\x00\x02\x00\x20\x08" ++ "\x03\x03\x03\x04" ++ "\x01\x01\x01\x02" ++ footer },
        // The map's third colour is one no entry gives.
        .{ .format = .indexed8, .width = 1, .pixels = &.{ 0, 2 }, .rle = false, .file = "\x00\x01\x01\x00\x00\x03\x00\x18" ++ four_zeros ++ "\x01\x00\x02\x00\x08\x00" ++ "\x03\x02\x01\x06\x05\x04\x00\x00\x00" ++ "\x02\x00" ++ footer },
    }) |case| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const stride = case.format.rowBytes(case.width);
        try tga.encode(&out.writer, .{ .width = try .init(case.width), .height = .literal(2), .format = case.format, .stride = stride, .pixels = case.pixels, .palette = &palette }, .{ .rle = case.rle });
        try testing.expectEqualSlices(u8, case.file, out.written());
        try testing.expect(tga.signed(out.written()));
        try testing.expect(!tga.signed(out.written()[0 .. out.written().len - 1]) and !tga.signed(footer));
    }
}

test "a side past 65535 is TooLarge before a byte is written" {
    const row: [65536]u8 = @splat(0);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(error.TooLarge, tga.encode(&out.writer, .{ .width = .literal(65536), .height = .literal(1), .format = .gray8, .stride = .fromRaw(65536), .pixels = &row }, .{}));
    try testing.expectError(error.TooLarge, tga.encode(&out.writer, .{ .width = .literal(1), .height = .literal(65536), .format = .gray8, .stride = .fromRaw(1), .pixels = &row }, .{}));
    try testing.expectEqual(@as(usize, 0), out.written().len);
}
