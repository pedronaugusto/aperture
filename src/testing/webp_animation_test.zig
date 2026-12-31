//! Animated WebPs written, read back by the decoder, which is held to libwebp
//! (`webp_test.zig`): every frame's canvas, delay and the loop count.

const std = @import("std");
const testing = std.testing;
const aperture = @import("../aperture.zig");
const shakedown = @import("shakedown");

const Dimension = aperture.Dimension;
const Options = aperture.webp.EncodeOptions;

const modes = std.enums.values(aperture.webp.EncodeMode);

fn viewOf(width: Dimension, height: Dimension, pixels: []const u8) aperture.View {
    return .{ .width = width, .height = height, .format = .rgba8, .stride = aperture.PixelFormat.rgba8.rowBytes(width.raw()), .pixels = pixels };
}

/// The frames of `file`, held to `canvases`, 8-bit RGBA one after another, each
/// sample within `off` but the alpha the same, to `delays` in thousandths and to
/// `loops`. Of clear pixels the colour is the canvas's.
fn expectFrames(file: []const u8, canvases: []const u8, delays: []const u32, loops: u32, off: u8) !void {
    const gpa = testing.allocator;
    var r: std.Io.Reader = .fixed(file);
    var d: aperture.webp.Decoder = try .init(gpa, &r, .{});
    defer d.deinit();
    const info = d.info();
    const size = canvases.len / delays.len;
    const px = try gpa.alloc(u8, size);
    defer gpa.free(px);
    const out: aperture.Mutable = .{ .width = info.width, .height = info.height, .format = .rgba8, .stride = aperture.PixelFormat.rgba8.rowBytes(info.width.raw()), .pixels = px };
    for (delays, 0..) |delay, i| {
        errdefer std.debug.print("frame {d}\n", .{i});
        const frame = (try d.nextFrame(testing.io, out)) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(u64, delay) * frame.delay.den, @as(u64, frame.delay.num) * 1000);
        for (0..size / 4) |p| {
            const want = canvases[i * size + 4 * p ..][0..4];
            const got = px[4 * p ..][0..4];
            try testing.expectEqual(want[3], got[3]);
            if (want[3] == 0) continue;
            for (want[0..3], got[0..3]) |a, b| try testing.expect(@abs(@as(i32, a) - b) <= off);
        }
    }
    try testing.expectEqual(@as(?aperture.Frames.Frame, null), try d.nextFrame(testing.io, out));
    try testing.expectEqual(loops, d.info().loops);
}

/// Any animation, its pixels clear, half clear or opaque, comes back as it was
/// given without loss: its frames differ from each other in a few pixels, in
/// many, or in none.
fn anyFrames(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const gen = shakedown.gen;
    const width = gen.intRange(s, u32, 1, 9);
    const height = gen.intRange(s, u32, 1, 9);
    const size = width * height * 4;
    const count = gen.intRange(s, usize, 1, 6);
    const canvases = try case.gpa.alloc(u8, size * count);
    const delays = try case.gpa.alloc(u32, count);
    const plays = gen.intRange(s, u32, 0, 3);
    const alphas = gen.intRange(s, u8, 0, 2);
    const lossy = gen.intRange(s, u8, 0, 3) == 0;

    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    const options: Options = .{ .loops = try .init(plays), .mode = modes[gen.intRange(s, usize, 0, modes.len - 1)], .quality = if (lossy) .literal(100) else null };
    var e: aperture.webp.Encoder = try .init(testing.allocator, &file.writer, .{ .width = try .init(width), .height = try .init(height) }, options);
    defer e.deinit();
    for (0..count) |i| {
        const canvas = canvases[i * size ..][0..size];
        if (i == 0) @memset(canvas, 0) else @memcpy(canvas, canvases[(i - 1) * size ..][0..size]);
        const changes = if (gen.boolean(s)) width * height else gen.intRange(s, u32, 0, 3);
        for (0..changes) |_| {
            const at = gen.intRange(s, usize, 0, width * height - 1);
            const c = gen.int(s, u8);
            canvas[at * 4 ..][0..4].* = .{ c, 255 - c, c / 2, switch (alphas) {
                0 => 255,
                1 => if (c < 60) 0 else 255,
                else => c,
            } };
        }
        delays[i] = gen.intRange(s, u32, 0, 300);
        try e.addFrame(viewOf(try .init(width), try .init(height), canvas), .{ .num = delays[i], .den = 1000 });
    }
    try e.finish();
    try expectFrames(file.written(), canvases, delays, plays, if (lossy) 255 else 0);
}

test "any animation comes back frame for frame" {
    try shakedown.check(testing.allocator, {}, anyFrames, .{ .cases = 400, .seed = 0x9e1 });
}

test "with loss, what does not change is not written again" {
    const width: Dimension = .literal(96);
    const height: Dimension = .literal(64);
    const size = 96 * 64 * 4;
    var canvases: [4 * size]u8 = undefined;
    for (0..4) |i| for (0..64) |y| for (0..96) |x| {
        const moved = x >= 10 + 8 * i and x < 26 + 8 * i and y >= 20 and y < 36;
        canvases[i * size + (y * 96 + x) * 4 ..][0..4].* = if (moved) .{ 230, 230, 60, 255 } else .{ @intCast(60 + x), @intCast(80 + y), 120, 255 };
    };
    const delays: [4]u32 = .{ 40, 40, 40, 40 };
    for (modes) |mode| {
        var file: std.Io.Writer.Allocating = .init(testing.allocator);
        defer file.deinit();
        var e: aperture.webp.Encoder = try .init(testing.allocator, &file.writer, .{ .width = width, .height = height }, .{ .quality = .literal(90), .mode = mode });
        defer e.deinit();
        var still: usize = 0;
        for (delays, 0..) |delay, i| {
            const image = viewOf(width, height, canvases[i * size ..][0..size]);
            try e.addFrame(image, .{ .num = delay, .den = 1000 });
            var alone: std.Io.Writer.Allocating = .init(testing.allocator);
            defer alone.deinit();
            try aperture.webp.encode(testing.allocator, &alone.writer, image, .{ .quality = .literal(90), .mode = mode });
            still += alone.written().len;
        }
        try e.finish();
        try expectFrames(file.written(), &canvases, &delays, 0, 90);
        try testing.expect(file.written().len * 3 < still * 2);
    }
}

test "sixty frames a second keep their length, and a delay too long is refused" {
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    const one: Dimension = .literal(1);
    var e: aperture.webp.Encoder = try .init(testing.allocator, &file.writer, .{ .width = one, .height = one }, .{ .loops = .literal(65535) });
    defer e.deinit();
    var canvases: [60 * 4]u8 = undefined;
    var delays: [60]u32 = undefined;
    var total: u32 = 0;
    for (&delays, 0..) |*delay, i| {
        canvases[4 * i ..][0..4].* = .{ @intCast(i), 0, 0, 255 };
        try testing.expectError(error.UnsupportedDelay, e.addFrame(viewOf(one, one, canvases[4 * i ..][0..4]), .{ .num = 16778, .den = 1 }));
        try e.addFrame(viewOf(one, one, canvases[4 * i ..][0..4]), .{ .num = 1, .den = 60 });
        delay.* = if (i % 3 == 1) 16 else 17;
        total += delay.*;
    }
    try testing.expectEqual(@as(u32, 1000), total);
    try e.finish();
    try expectFrames(file.written(), &canvases, &delays, 65535, 0);
}

test "an animation of no frames is refused, and what goes beside one is kept" {
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    const size: aperture.webp.Size = .{ .width = .literal(2), .height = .literal(1) };
    var e: aperture.webp.Encoder = try .init(testing.allocator, &file.writer, size, .{ .xmp = "<x/>" });
    defer e.deinit();
    try testing.expectError(error.NoFrames, e.finish());
    try testing.expectEqual(@as(usize, 0), file.written().len);
    try e.addFrame(viewOf(size.width, size.height, &.{ 1, 2, 3, 255, 4, 5, 6, 0 }), .{ .num = 1, .den = 10 });
    try e.finish();
    try testing.expectEqual(file.written().len - 8, std.mem.readInt(u32, file.written()[4..8], .little));
    var r: std.Io.Reader = .fixed(file.written());
    var d: aperture.webp.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    try testing.expectEqualStrings("<x/>", d.info().xmp.?);
    try testing.expectEqual(@as(?u32, 1), d.info().frames);
    try testing.expectError(error.TooLarge, aperture.webp.Encoder.init(testing.allocator, &file.writer, .{ .width = .literal(16385), .height = .literal(1) }, .{}));
    try testing.expectError(error.UnsupportedExif, aperture.webp.Encoder.init(testing.allocator, &file.writer, size, .{ .exif = "no" }));
}

fn written(gpa: std.mem.Allocator, quality: ?aperture.webp.Quality) !void {
    var room: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&room);
    const side: Dimension = .literal(12);
    var e: aperture.webp.Encoder = try .init(gpa, &w, .{ .width = side, .height = side }, .{ .quality = quality });
    defer e.deinit();
    var px: [12 * 12 * 4]u8 = @splat(255);
    for (0..3) |i| {
        px[4 * (13 * i + 5) ..][0..4].* = .{ 1, 2, 3, 255 };
        try e.addFrame(viewOf(side, side, &px), .{ .num = 1, .den = 10 });
    }
    try e.finish();
}

test "every allocation of an animation refused in turn, nothing is kept" {
    try testing.checkAllAllocationFailures(testing.allocator, written, .{@as(?aperture.webp.Quality, null)});
    try testing.checkAllAllocationFailures(testing.allocator, written, .{@as(?aperture.webp.Quality, .literal(50))});
}
