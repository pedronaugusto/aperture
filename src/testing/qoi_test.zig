//! QOI's chunks, one of each worked out from its specification.

const std = @import("std");
const testing = std.testing;
const aperture = @import("../aperture.zig");
const qoi = aperture.qoi;

const end = "\x00\x00\x00\x00\x00\x00\x00\x01";

/// Eight pixels, each with the chunk that holds it.
const pixels = [8][4]u8{
    // The pixel before the first is opaque black: a run of two, 11 000001.
    .{ 0, 0, 0, 255 },
    .{ 0, 0, 0, 255 },
    // One more red, one less green, the same blue: 01 11 01 10.
    .{ 1, 255, 0, 255 },
    // Green 10 more, red 12, blue 9: 10 101010, then 2 + 8 and 8 - 1.
    .{ 13, 9, 9, 255 },
    // The third again, kept at (1*3 + 255*5 + 0*7 + 255*11) % 64 = 51.
    .{ 1, 255, 0, 255 },
    // Too far for a difference: its three bytes.
    .{ 200, 100, 50, 255 },
    // Another alpha: its four. Then once more.
    .{ 200, 100, 50, 128 },
    .{ 200, 100, 50, 128 },
};
const file = "qoif" ++ "\x00\x00\x00\x04" ++ "\x00\x00\x00\x02" ++ "\x04\x00" ++
    "\xc1" ++ "\x76" ++ "\xaa\xa7" ++ "\x33" ++ "\xfe\xc8\x64\x32" ++ "\xff\xc8\x64\x32\x80" ++ "\xc0" ++ end;

fn decoded(bytes: []const u8, want: aperture.PixelFormat, diagnostic: ?*aperture.Diagnostic) !aperture.Image {
    var r: std.Io.Reader = .fixed(bytes);
    return aperture.decode(testing.allocator, testing.io, &r, want, .{ .diagnostic = diagnostic });
}

test "every chunk reads as the specification has it, and is written for the same pixels" {
    var image = try decoded(file, .rgba8, null);
    defer image.deinit();
    try testing.expectEqualSlices(u8, std.mem.asBytes(&pixels), image.pixels);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try qoi.encode(&out.writer, image.view(), .{});
    try testing.expectEqualSlices(u8, file, out.written());
}

test "a run is of at most 62, and passes from row to row" {
    // 9 by 7, all opaque black: 62 (0xfd) and 1 (0xc0).
    const black: [63]u8 = @splat(0);
    const image: aperture.View = .{ .width = .literal(9), .height = .literal(7), .format = .gray8, .stride = .fromRaw(9), .pixels = &black };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try qoi.encode(&out.writer, image, .{ .linear = true });
    try testing.expectEqualSlices(u8, "qoif\x00\x00\x00\x09\x00\x00\x00\x07\x03\x01" ++ "\xfd\xc0" ++ end, out.written());
    var back = try decoded(out.written(), .gray8, null);
    defer back.deinit();
    try testing.expectEqualSlices(u8, &black, back.pixels);
}

test "the colour space is handed on: sRGB, or linear as a gamma of 1" {
    var linear = file.*;
    linear[13] = 1;
    for ([_][]const u8{ file, &linear }, [_]aperture.Info.Colour{ .{ .srgb = true }, .{ .gamma = 100_000 } }) |bytes, want| {
        var r: std.Io.Reader = .fixed(bytes);
        var d: qoi.Decoder = try .init(testing.allocator, &r, .{});
        defer d.deinit();
        try testing.expectEqual(want, d.info().colour);
        try testing.expectEqual(aperture.PixelFormat.rgba8, d.info().native);
    }
}

test "what breaks the format's rules is refused, with the reason and the place" {
    const Case = struct { at: usize, byte: u8, reason: aperture.Diagnostic.Reason, offset: u64 };
    for ([_]Case{
        .{ .at = 12, .byte = 2, .reason = .qoi_header, .offset = 12 },
        .{ .at = 13, .byte = 2, .reason = .qoi_header, .offset = 12 },
        // No width, and a height past 2^24.
        .{ .at = 7, .byte = 0, .reason = .dimensions, .offset = 4 },
        .{ .at = 8, .byte = 2, .reason = .dimensions, .offset = 4 },
        // A run past the image: of 2, where 1 was left.
        .{ .at = 28, .byte = 0xc1, .reason = .pixel_data, .offset = 29 },
        // Not the end marker.
        .{ .at = 36, .byte = 0, .reason = .pixel_data, .offset = 29 },
    }) |case| {
        var bad = file.*;
        bad[case.at] = case.byte;
        var diagnostic: aperture.Diagnostic = .{};
        try testing.expectError(error.Invalid, decoded(&bad, .rgba8, &diagnostic));
        try testing.expectEqual(case.reason, diagnostic.reason);
        try testing.expectEqual(case.offset, diagnostic.offset.raw());
    }
    var r: std.Io.Reader = .fixed("qoi " ++ file[4..]);
    var diagnostic: aperture.Diagnostic = .{};
    try testing.expectError(error.Invalid, qoi.Decoder.init(testing.allocator, &r, .{ .diagnostic = &diagnostic }));
    try testing.expectEqual(aperture.Diagnostic.Reason.signature, diagnostic.reason);
}
