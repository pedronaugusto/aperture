//! GIFs written, read back by the decoder, which is held to Wuffs
//! (`gif_test.zig`): every frame's canvas, delay and the loop count.

const std = @import("std");
const testing = std.testing;
const aperture = @import("../aperture.zig");
const shakedown = @import("shakedown");

const Dimension = aperture.Dimension;

fn viewOf(width: Dimension, height: Dimension, pixels: []const u8) aperture.View {
    return .{ .width = width, .height = height, .format = .rgba8, .stride = aperture.PixelFormat.rgba8.rowBytes(width.raw()), .pixels = pixels };
}

/// The frames of `file`, each canvas in 8-bit RGBA one after another in
/// `canvases`, held to `delays` in hundredths and `loops`.
fn expectFrames(gpa: std.mem.Allocator, file: []const u8, canvases: []const u8, delays: []const u32, loops: u32) !void {
    var r: std.Io.Reader = .fixed(file);
    var d: aperture.gif.Decoder = try .init(gpa, &r, .{});
    defer d.deinit();
    const info = d.info();
    const size = canvases.len / delays.len;
    const px = try gpa.alloc(u8, size);
    defer gpa.free(px);
    const out: aperture.Mutable = .{ .width = info.width, .height = info.height, .format = .rgba8, .stride = aperture.PixelFormat.rgba8.rowBytes(info.width.raw()), .pixels = px };
    for (delays, 0..) |delay, i| {
        const frame = (try d.nextFrame(testing.io, out)) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(delay, frame.delay.num);
        try testing.expectEqualSlices(u8, canvases[i * size ..][0..size], px);
    }
    try testing.expectEqual(@as(?aperture.Frames.Frame, null), try d.nextFrame(testing.io, out));
    try testing.expectEqual(loops, d.loops());
}

/// Any animation of few colours, clear pixels among them, comes back as it
/// was given: its frames differ from each other in a few pixels, in many, or
/// in none.
fn anyFrames(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const gen = shakedown.gen;
    const width = gen.intRange(s, u32, 1, 9);
    const height = gen.intRange(s, u32, 1, 9);
    const size = width * height * 4;
    const count = gen.intRange(s, usize, 1, 6);
    // More colours than a table's half make tables of every size.
    const colours = gen.intRange(s, u8, 1, 40);
    const canvases = try case.gpa.alloc(u8, size * count);
    const delays = try case.gpa.alloc(u32, count);
    const plays = gen.intRange(s, u32, 0, 3);

    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    var e: aperture.gif.Encoder = try .init(testing.allocator, &file.writer, .{ .width = try .init(width), .height = try .init(height) }, .{ .loops = try .init(plays) });
    defer e.deinit();
    for (0..count) |i| {
        const canvas = canvases[i * size ..][0..size];
        if (i == 0) @memset(canvas, 0) else @memcpy(canvas, canvases[(i - 1) * size ..][0..size]);
        const changes = if (gen.boolean(s)) width * height else gen.intRange(s, u32, 0, 3);
        for (0..changes) |_| {
            const at = gen.intRange(s, usize, 0, width * height - 1);
            const c = gen.intRange(s, u8, 0, colours);
            canvas[at * 4 ..][0..4].* = if (c == 0) @splat(0) else .{ c * 6, c, 255 - c, 255 };
        }
        delays[i] = gen.intRange(s, u32, 0, 300);
        try e.addFrame(viewOf(try .init(width), try .init(height), canvas), .{ .num = delays[i], .den = 100 });
    }
    try e.finish();
    // A file that says nothing plays an animation once, and a still image has
    // nothing to play.
    try expectFrames(testing.allocator, file.written(), canvases, delays, if (plays == 1 and count == 1) 0 else plays);
}

test "any animation of few colours comes back frame for frame" {
    try shakedown.check(testing.allocator, {}, anyFrames, .{ .cases = 2000, .seed = 0x61f });
}

test "Wuffs's test GIFs written again composite as they did" {
    const corpus = @embedFile("gif.corpus");
    var body = corpus[std.mem.find(u8, corpus, "\n\n").? + 2 ..];
    var files: usize = 0;
    while (body.len > 0) {
        var fields: [3][]const u8 = undefined;
        for (&fields) |*f| {
            const n = std.mem.readInt(u32, body[0..4], .little);
            f.* = body[4..][0..n];
            body = body[4 + n ..];
        }
        if (std.mem.findScalar(u8, fields[0], '~') != null or std.mem.find(u8, fields[2], "refused") != null) continue;
        errdefer std.debug.print("{s}\n", .{fields[0]});
        try writtenAgain(testing.allocator, fields[1]);
        files += 1;
    }
    try testing.expect(files > 20);
}

fn writtenAgain(gpa: std.mem.Allocator, given: []const u8) !void {
    var r: std.Io.Reader = .fixed(given);
    var d: aperture.gif.Decoder = try .init(gpa, &r, .{});
    defer d.deinit();
    const info = d.info();
    const stride = aperture.PixelFormat.rgba8.rowBytes(info.width.raw());
    const size = (try stride.mul(info.height.raw())).raw();
    var canvases: std.ArrayList(u8) = .empty;
    defer canvases.deinit(gpa);
    var delays: std.ArrayList(u32) = .empty;
    defer delays.deinit(gpa);
    var file: std.Io.Writer.Allocating = .init(gpa);
    defer file.deinit();
    var e: aperture.gif.Encoder = try .init(gpa, &file.writer, .{ .width = info.width, .height = info.height }, .{ .loops = try .init(info.loops orelse 1) });
    defer e.deinit();
    while (delays.items.len < 40) {
        const px = try canvases.addManyAsSlice(gpa, size);
        const out: aperture.Mutable = .{ .width = info.width, .height = info.height, .format = .rgba8, .stride = stride, .pixels = px };
        const frame = (try d.nextFrame(testing.io, out)) orelse {
            canvases.shrinkRetainingCapacity(canvases.items.len - size);
            break;
        };
        try delays.append(gpa, frame.delay.num);
        try e.addFrame(out.view(), frame.delay);
    }
    if (delays.items.len == 0) return;
    try e.finish();
    try expectFrames(gpa, file.written(), canvases.items, delays.items, if (info.loops) |n| n else if (delays.items.len > 1) 1 else 0);
}

test "256 opaque colours are kept beside pixels that do not change" {
    // The second frame has 256 colours of its own and one pixel of the first's
    // that stays, whose colour is among them: no index is left for a clear one.
    var px: [2 * 257 * 4]u8 = undefined;
    const first = px[0 .. 257 * 4];
    const second = px[257 * 4 ..];
    for (0..257) |i| {
        first[i * 4 ..][0..4].* = .{ 0, 0, 7, 255 };
        second[i * 4 ..][0..4].* = .{ @truncate(i), 0, 7, 255 };
    }
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    var e: aperture.gif.Encoder = try .init(testing.allocator, &file.writer, .{ .width = .literal(257), .height = .literal(1) }, .{});
    defer e.deinit();
    for ([_][]const u8{ first, second }) |canvas| try e.addFrame(viewOf(.literal(257), .literal(1), canvas), .{ .num = 1, .den = 1 });
    try e.finish();
    try expectFrames(testing.allocator, file.written(), &px, &.{ 100, 100 }, 0);
}

test "a frame's delay ends at the hundredth nearest its time, so sixty to the second take one" {
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    const one = viewOf(.literal(1), .literal(1), &.{ 1, 2, 3, 255 });
    var e: aperture.gif.Encoder = try .init(testing.allocator, &file.writer, .{ .width = .literal(1), .height = .literal(1) }, .{});
    defer e.deinit();
    for (0..60) |_| try e.addFrame(one, .{ .num = 1, .den = 60 });
    // Past the field, a frame is refused and the others stand.
    try testing.expectError(error.UnsupportedDelay, e.addFrame(one, .{ .num = 65_536, .den = 100 }));
    try e.finish();
    var r: std.Io.Reader = .fixed(file.written());
    var d: aperture.gif.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    var px: [4]u8 = undefined;
    const out: aperture.Mutable = .{ .width = .literal(1), .height = .literal(1), .format = .rgba8, .stride = .fromRaw(4), .pixels = &px };
    var total: u32 = 0;
    var frames: u32 = 0;
    while (try d.nextFrame(testing.io, out)) |frame| : (frames += 1) {
        try testing.expect(frame.delay.num == 1 or frame.delay.num == 2);
        total += frame.delay.num;
    }
    try testing.expectEqual(@as(u32, 60), frames);
    try testing.expectEqual(@as(u32, 100), total);
}

test "a still image of many colours is quantized, and half of alpha is opaque" {
    const w = 64;
    var px: [w * w * 4]u8 = undefined;
    for (0..w * w) |i| px[i * 4 ..][0..4].* = .{ @truncate((i % w) * 4), @truncate((i / w) * 4), 100, if (i % w < 8) 127 else 128 };
    for ([_]bool{ false, true }) |dither| {
        var file: std.Io.Writer.Allocating = .init(testing.allocator);
        defer file.deinit();
        try aperture.gif.encode(testing.allocator, &file.writer, viewOf(.literal(w), .literal(w), &px), .{ .dither = dither });
        var r: std.Io.Reader = .fixed(file.written());
        var image = try aperture.decode(testing.allocator, testing.io, &r, .rgba8, .{});
        defer image.deinit();
        var off: u64 = 0;
        for (0..w * w) |i| {
            const got = image.pixels[i * 4 ..][0..4];
            if (i % w < 8) {
                try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, got);
                continue;
            }
            try testing.expectEqual(@as(u8, 255), got[3]);
            for (got[0..3], px[i * 4 ..][0..3]) |a, b| off += @abs(@as(i16, a) - b);
        }
        // 3584 colours over a plane of 224 by 252, a square of 15 for each of
        // 255: 4 a sample on two of the three.
        try testing.expect(off < w * w * 3 * 5);
    }
}

test "a side past a GIF's fields and an animation without a frame are refused" {
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    try testing.expectError(error.TooLarge, aperture.gif.Encoder.init(testing.allocator, &file.writer, .{ .width = .literal(65536), .height = .literal(1) }, .{}));
    var e: aperture.gif.Encoder = try .init(testing.allocator, &file.writer, .{ .width = .literal(1), .height = .literal(1) }, .{});
    defer e.deinit();
    try testing.expectError(error.NoFrames, e.finish());
    try testing.expectEqual(@as(usize, 0), file.written().len);
}

fn written(gpa: std.mem.Allocator) !void {
    const px = [_]u8{ 1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9, 255, 0, 0, 0, 0 };
    var room: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&room);
    var e: aperture.gif.Encoder = try .init(gpa, &w, .{ .width = .literal(2), .height = .literal(1) }, .{});
    defer e.deinit();
    for ([_][]const u8{ px[0..8], px[8..] }) |canvas| try e.addFrame(viewOf(.literal(2), .literal(1), canvas), .{ .num = 1, .den = 10 });
    try e.finish();
}

test "every allocation of an encode refused in turn, nothing is kept" {
    try testing.checkAllAllocationFailures(testing.allocator, written, .{});
}
