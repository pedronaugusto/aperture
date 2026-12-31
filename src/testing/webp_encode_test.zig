//! Lossless WebPs written, read back by the decoder, which is held to libwebp
//! (`webp_test.zig`).

const std = @import("std");
const testing = std.testing;
const aperture = @import("../aperture.zig");
const shakedown = @import("shakedown");

const modes = std.enums.values(aperture.webp.EncodeMode);

fn viewOf(width: u32, height: u32, pixels: []const u8) !aperture.View {
    return .{ .width = try .init(width), .height = try .init(height), .format = .rgba8, .stride = aperture.PixelFormat.rgba8.rowBytes(width), .pixels = pixels };
}

/// `image`, of 8-bit RGBA, written in `mode` and read again: the same bytes.
/// The file's size, for a test to weigh.
fn expectSame(gpa: std.mem.Allocator, image: aperture.View, mode: aperture.webp.EncodeMode) !usize {
    var file: std.Io.Writer.Allocating = .init(gpa);
    defer file.deinit();
    try aperture.webp.encode(gpa, &file.writer, image, .{ .mode = mode });
    var r: std.Io.Reader = .fixed(file.written());
    var d: aperture.webp.Decoder = try .init(gpa, &r, .{});
    defer d.deinit();
    try testing.expectEqual(image.width, d.info().width);
    try testing.expectEqual(image.height, d.info().height);
    var got = try d.decode(testing.io, .rgba8);
    defer got.deinit();
    try testing.expectEqualSlices(u8, image.pixels, got.pixels);
    return file.written().len;
}

/// Any image, in any mode: colours few and many, noise, slopes and repeats,
/// each kind in a part of its own, so that one image meets several of the
/// encoder's ways.
fn anyImage(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const gen = shakedown.gen;
    const width = gen.intRange(s, u32, 1, 70);
    const height = gen.intRange(s, u32, 1, 70);
    const px = try case.gpa.alloc(u8, width * height * 4);
    var prng: std.Random.DefaultPrng = .init(gen.int(s, u64));
    const r = prng.random();
    var few: [16][4]u8 = undefined;
    r.bytes(@ptrCast(&few));
    const colours = gen.intRange(s, usize, 1, few.len);
    const solid = gen.boolean(s);
    const parts = gen.intRange(s, u32, 1, 4);
    var kinds: [4]u8 = undefined;
    for (&kinds) |*k| k.* = gen.intRange(s, u8, 0, 4);
    for (0..height) |y| for (0..width) |x| {
        const p = px[(y * width + x) * 4 ..][0..4];
        switch (kinds[y * parts / height]) {
            0 => p.* = few[r.uintLessThan(usize, colours)],
            1 => r.bytes(p),
            2 => p.* = .{ @truncate(x * 3), @truncate(y * 5), @truncate(x + y), @truncate(x * y) },
            3 => p.* = few[(x / 3 + y / 5) % colours],
            else => p.* = .{ @truncate(x * 2 + r.uintLessThan(u8, 3)), @truncate(x * 2 + y), @truncate(x * 2 + 40), 255 },
        }
        if (solid) p[3] = 255;
    };
    _ = try expectSame(testing.allocator, try viewOf(width, height, px), modes[gen.intRange(s, usize, 0, modes.len - 1)]);
}

test "any image comes back pixel for pixel, whatever the mode" {
    try shakedown.check(testing.allocator, {}, anyImage, .{ .cases = 600, .seed = 0x3b1 });
}

test "libwebp's test images written again decode to the same pixels" {
    const corpus = @embedFile("webp.corpus");
    var body = corpus[std.mem.find(u8, corpus, "\n\n").? + 2 ..];
    var seen: usize = 0;
    var files: usize = 0;
    var again: usize = 0;
    var given: usize = 0;
    while (body.len > 0) {
        var fields: [3][]const u8 = undefined;
        for (&fields) |*f| {
            const n = std.mem.readInt(u32, body[0..4], .little);
            f.* = body[4..][0..n];
            body = body[4 + n ..];
        }
        if (std.mem.startsWith(u8, fields[2], "refused")) continue;
        errdefer std.debug.print("{s}\n", .{fields[0]});
        var r: std.Io.Reader = .fixed(fields[1]);
        var d: aperture.webp.Decoder = try .init(testing.allocator, &r, .{});
        defer d.deinit();
        const info = d.info();
        if (info.frames != null or @as(u64, info.width.raw()) * info.height.raw() > 70_000) continue;
        // Its lossless files, and of the many lossy ones a part, for their
        // pixels.
        const lossless = std.mem.find(u8, fields[1][0..@min(fields[1].len, 64)], "VP8L") != null;
        seen += 1;
        if (!lossless and seen % 16 != 0) continue;
        var image = d.decode(testing.io, .rgba8) catch continue;
        defer image.deinit();
        const size = try expectSame(testing.allocator, image.view(), .default);
        files += 1;
        if (!lossless) continue;
        again += size;
        given += fields[1].len;
    }
    try testing.expect(files > 250);
    // libwebp's own lossless files, beside aperture's of the same pixels.
    try testing.expect(again < given * 5 / 4);
}

test "the smallest mode writes no more than the default one" {
    var px: [64 * 48 * 4]u8 = undefined;
    for (0..4) |kind| {
        var prng: std.Random.DefaultPrng = .init(kind);
        for (0..48) |y| for (0..64) |x| {
            const inside = (x -% 30) *% (x -% 30) +% (y -% 20) *% (y -% 20) < 300;
            px[(y * 64 + x) * 4 ..][0..4].* = switch (kind) {
                0 => if (inside) .{ 200, 30, 40, 255 } else .{ 0, 0, 0, 0 },
                1 => .{ @truncate(x * 4), @truncate(y * 4), @truncate(x + y), 255 },
                2 => .{ prng.random().int(u8), @truncate(x), 0, 255 },
                else => @splat(prng.random().uintLessThan(u8, 5) * 50),
            };
        };
        const image = try viewOf(64, 48, &px);
        try testing.expect(try expectSame(testing.allocator, image, .small) <= try expectSame(testing.allocator, image, .default));
    }
}

test "one pixel, one row and one column of the longest side" {
    const long = try testing.allocator.alloc(u8, 16384 * 4);
    defer testing.allocator.free(long);
    for (long, 0..) |*b, i| b.* = @truncate((i * i) >> 7);
    for (modes) |mode| {
        _ = try expectSame(testing.allocator, try viewOf(1, 1, &.{ 9, 8, 7, 0 }), mode);
        _ = try expectSame(testing.allocator, try viewOf(16384, 1, long), mode);
        _ = try expectSame(testing.allocator, try viewOf(1, 16384, long), mode);
    }
    var none: [0]u8 = .{};
    var w: std.Io.Writer = .fixed(&none);
    const wide: aperture.View = .{ .width = .literal(16385), .height = .literal(1), .format = .gray8, .stride = .fromRaw(16385), .pixels = long[0..16385] };
    try testing.expectError(error.TooLarge, aperture.webp.encode(testing.allocator, &w, wide, .{}));
}

test "a palette of every size is packed, and its image small" {
    for ([_]u32{ 1, 2, 3, 4, 5, 16, 17, 255, 256, 257 }) |colours| {
        var px: [64 * 64 * 4]u8 = undefined;
        for (0..64 * 64) |i| {
            const c = (@as(u32, @intCast(i)) *% 2654435761) >> 16;
            px[i * 4 ..][0..4].* = .{ @truncate(c % colours), @truncate((c % colours) >> 8), 77, 255 };
        }
        for (modes) |mode| {
            const size = try expectSame(testing.allocator, try viewOf(64, 64, &px), mode);
            const bits: usize = std.math.log2_int_ceil(u32, colours);
            // The indices' bits, and a colour table with its codes.
            try testing.expect(size < 64 * 64 * (bits + 1) / 8 + 1500);
        }
    }
}

test "a profile goes beside the image, and only one of RGB" {
    var profile: [133]u8 = @splat(0);
    profile[3] = 133;
    profile[16..20].* = "RGB ".*;
    profile[36..40].* = "acsp".*;
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    for ([_]u8{ 255, 3 }) |alpha| {
        file.clearRetainingCapacity();
        const px = [_]u8{ 1, 2, 3, alpha };
        try aperture.webp.encode(testing.allocator, &file.writer, try viewOf(1, 1, &px), .{ .icc = &profile });
        // The header says what the pixels have of alpha.
        try testing.expectEqual(@as(u8, if (alpha == 255) 0x20 else 0x30), file.written()[20]);
        try testing.expectEqual(file.written().len - 8, std.mem.readInt(u32, file.written()[4..8], .little));
        var r: std.Io.Reader = .fixed(file.written());
        var d: aperture.webp.Decoder = try .init(testing.allocator, &r, .{});
        defer d.deinit();
        try testing.expectEqualSlices(u8, &profile, d.info().icc.?);
        var image = try d.decode(testing.io, .rgba8);
        defer image.deinit();
        try testing.expectEqualSlices(u8, &px, image.pixels);
    }
    profile[16..20].* = "GRAY".*;
    try testing.expectError(error.UnsupportedProfile, aperture.webp.encode(testing.allocator, &file.writer, try viewOf(1, 1, &.{ 1, 1, 1, 255 }), .{ .icc = &profile }));
}

fn written(gpa: std.mem.Allocator, mode: aperture.webp.EncodeMode) !void {
    var px: [20 * 20 * 4]u8 = undefined;
    for (&px, 0..) |*b, i| b.* = @truncate((i * i) >> 3);
    var room: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&room);
    try aperture.webp.encode(gpa, &w, try viewOf(20, 20, &px), .{ .mode = mode });
}

test "every allocation of an encode refused in turn, nothing is kept" {
    for (modes) |mode| try testing.checkAllAllocationFailures(testing.allocator, written, .{mode});
}
