//! WebPs written with loss, read back by the decoder, which is held to libwebp
//! (`webp_test.zig`): how near they come, and what may not change at all.

const std = @import("std");
const testing = std.testing;
const aperture = @import("../aperture.zig");
const shakedown = @import("shakedown");

const modes = std.enums.values(aperture.webp.EncodeMode);

fn viewOf(width: u32, height: u32, pixels: []const u8) !aperture.View {
    return .{ .width = try .init(width), .height = try .init(height), .format = .rgba8, .stride = aperture.PixelFormat.rgba8.rowBytes(width), .pixels = pixels };
}

const Result = struct { bytes: usize, mean_square: f64 };

/// `image`, of 8-bit RGBA, written with loss and read again: the same size and
/// alpha, and how far off its colours are where they show.
fn weigh(image: aperture.View, quality: u8, mode: aperture.webp.EncodeMode) !Result {
    const gpa = testing.allocator;
    var file: std.Io.Writer.Allocating = .init(gpa);
    defer file.deinit();
    try aperture.webp.encode(gpa, &file.writer, image, .{ .quality = try .init(quality), .mode = mode });
    var r: std.Io.Reader = .fixed(file.written());
    var got = try aperture.decode(gpa, testing.io, &r, .rgba8, .{});
    defer got.deinit();
    try testing.expectEqual(image.width, got.width);
    try testing.expectEqual(image.height, got.height);
    var sum: u64 = 0;
    var n: u64 = 0;
    for (0..image.pixels.len / 4) |i| {
        const a = image.pixels[4 * i ..][0..4];
        const b = got.pixels[4 * i ..][0..4];
        try testing.expectEqual(a[3], b[3]);
        if (a[3] == 0) continue;
        for (a[0..3], b[0..3]) |x, y| {
            const off = @as(i64, x) - y;
            sum += @intCast(off * off);
        }
        n += 3;
    }
    return .{ .bytes = file.written().len, .mean_square = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(@max(n, 1))) };
}

/// Slopes, an edge and a little grain: what a photograph has.
fn scene(px: []u8, width: usize) void {
    var random: std.Random.DefaultPrng = .init(5);
    const r = random.random();
    for (0..px.len / 4) |i| {
        const x = i % width;
        const y = i / width;
        const grain = r.uintLessThan(u8, 6);
        const inside = (x -% 40) *% (x -% 40) +% (y -% 30) *% (y -% 30) < 500;
        px[4 * i ..][0..4].* = if (inside)
            .{ 230 + grain, 220 + grain, 200 + grain, 255 }
        else
            .{ @intCast(50 + x + grain), @intCast(50 + x + grain), @intCast(40 + x + y / 2 + grain), 255 };
    }
}

test "a quality buys nearness with bytes, in every mode" {
    var px: [110 * 85 * 4]u8 = undefined;
    scene(&px, 110);
    const image = try viewOf(110, 85, &px);
    for (modes) |mode| {
        var last = try weigh(image, 0, mode);
        for ([_]u8{ 25, 50, 75, 90, 100 }) |quality| {
            const now = try weigh(image, quality, mode);
            try testing.expect(now.bytes > last.bytes);
            try testing.expect(now.mean_square < last.mean_square);
            last = now;
        }
        try testing.expect(last.mean_square < 4);
        const usual = try weigh(image, 75, mode);
        try testing.expect(usual.mean_square < 16);
        try testing.expect(usual.bytes * 50 < px.len);
    }
    // The same quality costs less the longer it is looked for.
    const fast = try weigh(image, 75, .fast);
    const small = try weigh(image, 75, .small);
    try testing.expect(small.bytes < fast.bytes);
}

/// Any size, quality and mode, any pixels: it is written, and read again with
/// its alpha.
fn anyImage(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const gen = shakedown.gen;
    const width = gen.intRange(s, u32, 1, 60);
    const height = gen.intRange(s, u32, 1, 60);
    const px = try case.gpa.alloc(u8, width * height * 4);
    var prng: std.Random.DefaultPrng = .init(gen.int(s, u64));
    const r = prng.random();
    const kind = gen.intRange(s, u8, 0, 4);
    const clear = gen.intRange(s, u8, 0, 3);
    for (0..height) |y| for (0..width) |x| {
        const p = px[(y * width + x) * 4 ..][0..4];
        switch (kind) {
            0 => r.bytes(p),
            1 => p.* = @splat(if ((x / 3 + y / 5) % 2 == 0) 255 else 0),
            2 => p.* = .{ @truncate(x * 4), @truncate(y * 4), @truncate(x * y), 255 },
            3 => p.* = .{ 255, 0, 255, 255 },
            else => p.* = @splat(if (r.uintLessThan(u8, 9) == 0) r.int(u8) else 128),
        }
        p[3] = switch (clear) {
            0 => 255,
            1 => if (x > y) 0 else 255,
            2 => @truncate(x * 9),
            else => p[3],
        };
    };
    _ = try weigh(try viewOf(width, height, px), gen.intRange(s, u8, 0, 100), modes[gen.intRange(s, usize, 0, modes.len - 1)]);
}

test "any image is written with loss, its alpha without" {
    try shakedown.check(testing.allocator, {}, anyImage, .{ .cases = 600, .seed = 0x7c2 });
}

test "one colour comes back within what the studio's range tells apart" {
    for ([_][3]u8{ .{ 0, 0, 0 }, .{ 255, 255, 255 }, .{ 255, 0, 0 }, .{ 0, 255, 0 }, .{ 0, 0, 255 }, .{ 12, 200, 77 } }) |c| {
        var px: [33 * 33 * 4]u8 = undefined;
        for (0..33 * 33) |i| px[4 * i ..][0..4].* = .{ c[0], c[1], c[2], 255 };
        for (modes) |mode| {
            const got = try weigh(try viewOf(33, 33, &px), 90, mode);
            try testing.expect(got.mean_square <= 6);
            try testing.expect(got.bytes < 120);
        }
    }
}

test "what a clear pixel would show costs nothing" {
    var px: [64 * 64 * 4]u8 = undefined;
    var random: std.Random.DefaultPrng = .init(3);
    random.random().bytes(&px);
    for (0..64 * 64) |i| px[4 * i + 3] = 0;
    try testing.expect((try weigh(try viewOf(64, 64, &px), 80, .default)).bytes < 200);
}

test "the longest side with loss, and one more" {
    const long = try testing.allocator.alloc(u8, 16384 * 4);
    defer testing.allocator.free(long);
    for (long, 0..) |*b, i| b.* = if (i % 4 == 3) 255 else @truncate(i >> 6);
    const got = try weigh(try viewOf(16383, 1, long[0 .. 16383 * 4]), 80, .fast);
    try testing.expect(got.mean_square < 60);
    var none: [0]u8 = .{};
    var w: std.Io.Writer = .fixed(&none);
    try testing.expectError(error.TooLarge, aperture.webp.encode(testing.allocator, &w, try viewOf(16384, 1, long), .{ .quality = .literal(80) }));
}

test "beside a lossy image go its alpha, profile, EXIF and XMP, in their order" {
    var profile: [132]u8 = @splat(0);
    profile[3] = 132;
    profile[16..20].* = "RGB ".*;
    profile[36..40].* = "acsp".*;
    const block = "II\x2a\x00\x08\x00\x00\x00\x00\x00\x00\x00\x00\x00";
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    const px = [_]u8{ 1, 2, 3, 77, 9, 9, 9, 255 };
    try aperture.webp.encode(testing.allocator, &file.writer, try viewOf(2, 1, &px), .{ .quality = .literal(75), .icc = &profile, .exif = block, .xmp = "<x/>" });
    const bytes = file.written();
    try testing.expectEqual(bytes.len - 8, std.mem.readInt(u32, bytes[4..8], .little));
    try testing.expectEqual(@as(u8, 0x20 | 0x10 | 0x08 | 0x04), bytes[20]);
    var at: usize = 12;
    for ([_][]const u8{ "VP8X", "ICCP", "ALPH", "VP8 ", "EXIF", "XMP " }) |tag| {
        try testing.expectEqualStrings(tag, bytes[at..][0..4]);
        const size = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
        at += 8 + size + (size & 1);
    }
    try testing.expectEqual(bytes.len, at);
    var r: std.Io.Reader = .fixed(bytes);
    var d: aperture.webp.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    try testing.expectEqualSlices(u8, &profile, d.info().icc.?);
    try testing.expectEqualStrings(block, d.info().exif.?);
    try testing.expectEqualStrings("<x/>", d.info().xmp.?);
}

fn written(gpa: std.mem.Allocator, mode: aperture.webp.EncodeMode) !void {
    var px: [40 * 40 * 4]u8 = undefined;
    for (&px, 0..) |*b, i| b.* = @truncate((i * i) >> 3);
    var room: [16384]u8 = undefined;
    var w: std.Io.Writer = .fixed(&room);
    try aperture.webp.encode(gpa, &w, try viewOf(40, 40, &px), .{ .mode = mode, .quality = .literal(90) });
}

test "every allocation of a lossy encode refused in turn, nothing is kept" {
    for (modes) |mode| try testing.checkAllAllocationFailures(testing.allocator, written, .{mode});
}
