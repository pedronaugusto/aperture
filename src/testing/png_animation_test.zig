//! Animated PNGs written, read back by the decoder, which is held to other
//! programs' files (`apng_test.zig`): every frame's canvas, its delay and the
//! loop count.

const std = @import("std");
const testing = std.testing;
const aperture = @import("../aperture.zig");
const shakedown = @import("shakedown");
const gen = shakedown.gen;

const Shape = aperture.png.Shape;
const Options = aperture.png.EncodeOptions;

fn viewOf(shape: Shape, pixels: []const u8) aperture.View {
    return .{ .width = shape.width, .height = shape.height, .format = shape.format, .stride = shape.format.rowBytes(shape.width.raw()), .pixels = pixels, .palette = shape.palette };
}

/// `canvases`, pictures of `shape` one after another, as an animation.
fn written(gpa: std.mem.Allocator, shape: Shape, canvases: []const u8, delays: []const aperture.Frames.Delay, options: Options) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var e: aperture.png.AnimationEncoder = try .init(gpa, &out.writer, shape, options);
    defer e.deinit();
    const size = canvases.len / delays.len;
    for (delays, 0..) |delay, i| try e.addFrame(viewOf(shape, canvases[i * size ..][0..size]), delay);
    try e.finish();
    return out.toOwnedSlice();
}

/// `file`'s frames are the canvases, sample for sample, but the colour of clear
/// pixels, which is the canvas's.
fn expectFrames(gpa: std.mem.Allocator, file: []const u8, shape: Shape, canvases: []const u8, delays: []const aperture.Frames.Delay) !void {
    var r: std.Io.Reader = .fixed(file);
    var d: aperture.png.Decoder = try .init(gpa, &r, .{});
    defer d.deinit();
    const size = canvases.len / delays.len;
    const stride = aperture.PixelFormat.rgba16.rowBytes(shape.width.raw());
    const all = try stride.mul(shape.height.raw());
    const px = try gpa.alloc(u8, 2 * all.raw());
    defer gpa.free(px);
    const got: aperture.Mutable = .{ .width = shape.width, .height = shape.height, .format = .rgba16, .stride = stride, .pixels = px[0..all.raw()] };
    const want: aperture.Mutable = .{ .width = shape.width, .height = shape.height, .format = .rgba16, .stride = stride, .pixels = px[all.raw()..] };
    for (delays, 0..) |delay, i| {
        errdefer std.debug.print("frame {d}\n", .{i});
        const frame = (try d.nextFrame(testing.io, got)) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(u64, delay.num) * frame.delay.den, @as(u64, frame.delay.num) * delay.den);
        try aperture.convert(want, viewOf(shape, canvases[i * size ..][0..size]), .{});
        for (0..want.pixels.len / 8) |p| {
            const a = want.pixels[8 * p ..][0..8];
            const b = got.pixels[8 * p ..][0..8];
            if (std.mem.allEqual(u8, a[6..8], 0) and std.mem.allEqual(u8, b[6..8], 0)) continue;
            try testing.expectEqualSlices(u8, a, b);
        }
    }
    try testing.expectEqual(null, try d.nextFrame(testing.io, got));
}

/// The rectangle, delay and blending each fcTL of `file` gives.
fn controls(gpa: std.mem.Allocator, file: []const u8) ![]const [26]u8 {
    var out: std.ArrayList([26]u8) = .empty;
    var at: usize = 8;
    while (at < file.len) {
        const len = std.mem.readInt(u32, file[at..][0..4], .big);
        if (std.mem.eql(u8, file[at + 4 ..][0..4], "fcTL")) try out.append(gpa, file[at + 8 ..][0..26].*);
        at += 12 + len;
    }
    return out.toOwnedSlice(gpa);
}

test "a frame is what changed, over the last where that is smaller, in its place where a pixel fades" {
    const gpa = testing.allocator;
    const shape: Shape = .{ .width = .literal(40), .height = .literal(30), .format = .rgba8 };
    var px: [4][30][40][4]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(4);
    for (&px[0]) |*row| for (row) |*p| {
        p.* = .{ prng.random().int(u8), prng.random().int(u8), 9, 255 };
    };
    // Two pixels at the ends of a rectangle; then one of them half clear; then
    // nothing.
    px[1] = px[0];
    px[1][5][7] = .{ 1, 2, 3, 255 };
    px[1][24][31] = .{ 3, 2, 1, 255 };
    px[2] = px[1];
    px[2][5][7][3] = 100;
    px[3] = px[2];
    const canvases = std.mem.sliceAsBytes(&px);
    const delays: [4]aperture.Frames.Delay = @splat(.{ .num = 1, .den = 60 });
    const file = try written(gpa, shape, canvases, &delays, .{ .loops = .literal(3) });
    defer gpa.free(file);
    try expectFrames(gpa, file, shape, canvases, &delays);
    const frames = try controls(gpa, file);
    defer gpa.free(frames);
    const at = [4][5]u32{ .{ 40, 30, 0, 0, 0 }, .{ 25, 20, 7, 5, 1 }, .{ 1, 1, 7, 5, 0 }, .{ 1, 1, 0, 0, 0 } };
    for (at, frames) |want, f| {
        for (want[0..4], 0..) |v, i| try testing.expectEqual(v, std.mem.readInt(u32, f[4 + 4 * i ..][0..4], .big));
        try testing.expectEqual(want[4], f[25]);
    }
    var r: std.Io.Reader = .fixed(file);
    var d: aperture.png.Decoder = try .init(gpa, &r, .{});
    defer d.deinit();
    try testing.expectEqual(@as(u32, 4), d.info().frames);
    try testing.expectEqual(@as(u32, 3), d.info().loops);
    // A program that knows no animation shows the first.
    r = .fixed(file);
    var still = try aperture.decode(gpa, testing.io, &r, .rgba8, .{});
    defer still.deinit();
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&px[0]), still.pixels);
}

/// Any pictures, each the last with some pixels changed, in any format.
fn animation(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const gpa = case.gpa;
    const format = gen.enumValue(s, aperture.PixelFormat);
    // Straight in the file, a premultiplied colour comes back within rounding:
    // held to that by the still encoder's test.
    if (format == .rgba8_premultiplied or format == .bgra8_premultiplied) return;
    const palette = try gpa.alloc([4]u8, 256);
    for (palette) |*e| e.* = .{ gen.int(s, u8), gen.int(s, u8), gen.int(s, u8), if (gen.boolean(s)) 255 else gen.int(s, u8) };
    const shape: Shape = .{
        .width = try .init(gen.intRange(s, u32, 1, 24)),
        .height = try .init(gen.intRange(s, u32, 1, 24)),
        .format = format,
        .palette = if (format == .indexed8) palette else null,
    };
    const each = format.bytes();
    const size = each * shape.width.raw() * shape.height.raw();
    const delays = try gpa.alloc(aperture.Frames.Delay, gen.intRange(s, usize, 1, 6));
    const canvases = try gpa.alloc(u8, size * delays.len);
    for (canvases[0..size]) |*b| b.* = gen.int(s, u8);
    for (delays, 0..) |*delay, i| {
        delay.* = .{ .num = gen.intRange(s, u32, 0, 65535), .den = gen.intRange(s, u16, 1, 65535) };
        if (i == 0) continue;
        const now = canvases[i * size ..][0..size];
        @memcpy(now, canvases[(i - 1) * size ..][0..size]);
        const fades = gen.boolean(s);
        for (0..gen.intRange(s, usize, 0, 12)) |_| {
            const p = now[each * gen.intRange(s, usize, 0, size / each - 1) ..][0..each];
            for (p) |*b| b.* = gen.int(s, u8);
            if (!fades and format.hasAlpha()) @memset(p[each - each / (if (format == .graya8 or format == .graya16) @as(usize, 2) else 4) ..], 255);
        }
    }
    const options: Options = .{ .mode = gen.enumValue(s, aperture.png.EncodeMode), .filter = if (gen.boolean(s)) gen.enumValue(s, aperture.png.Filter) else null };
    try expectFrames(gpa, try written(gpa, shape, canvases, delays, options), shape, canvases, delays);
}

test "any pictures written as an animated PNG are its frames again" {
    try shakedown.check(testing.allocator, {}, animation, .{ .cases = 400, .seed = 0xac71 });
}

test "a frame refused adds nothing, and an animation without one is no file" {
    const gpa = testing.allocator;
    const shape: Shape = .{ .width = .literal(2), .height = .literal(1), .format = .rgb8 };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var e: aperture.png.AnimationEncoder = try .init(gpa, &out.writer, shape, .{});
    defer e.deinit();
    try testing.expectError(error.NoFrames, e.finish());
    try e.addFrame(viewOf(shape, &.{ 1, 2, 3, 4, 5, 6 }), .{ .num = 1, .den = 10 });
    try testing.expectError(error.UnsupportedDelay, e.addFrame(viewOf(shape, &.{ 9, 9, 9, 9, 9, 9 }), .{ .num = 65536, .den = 1 }));
    try e.addFrame(viewOf(shape, &.{ 1, 2, 3, 6, 5, 4 }), .{ .num = 1, .den = 5 });
    try testing.expectEqual(@as(usize, 0), out.written().len);
    try e.finish();
    try expectFrames(gpa, out.written(), shape, &.{ 1, 2, 3, 4, 5, 6, 1, 2, 3, 6, 5, 4 }, &.{ .{ .num = 1, .den = 10 }, .{ .num = 1, .den = 5 } });
    try testing.expectError(error.UnsupportedProfile, aperture.png.AnimationEncoder.init(gpa, &out.writer, shape, .{ .icc = "no profile" }));
}

test "an animated PNG's profile, density and texts are written, and every allocation refused gives back what it had" {
    const shape: Shape = .{ .width = .literal(5), .height = .literal(2), .format = .graya8 };
    var px: [3 * 20]u8 = undefined;
    for (&px, 0..) |*b, i| b.* = if (i % 2 == 1) 255 else @intCast(i / 7);
    const delays: [3]aperture.Frames.Delay = @splat(.{ .num = 1, .den = 25 });
    const options: Options = .{ .density = .{ .x = .literal(300), .y = .literal(300), .unit = .inch }, .text = &.{.{ .keyword = "Title", .language = "", .translated = "", .text = "Moving" }} };
    const each = struct {
        fn run(gpa: std.mem.Allocator, given: Shape, canvases: []const u8, times: []const aperture.Frames.Delay, how: Options) !void {
            // The file's own memory runs out in its writer.
            gpa.free(written(gpa, given, canvases, times, how) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, each.run, .{ shape, @as([]const u8, &px), @as([]const aperture.Frames.Delay, &delays), options });
    const file = try written(testing.allocator, shape, &px, &delays, options);
    defer testing.allocator.free(file);
    try expectFrames(testing.allocator, file, shape, &px, &delays);
    var r: std.Io.Reader = .fixed(file);
    var d: aperture.png.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    try testing.expectEqualStrings("Moving", d.info().text[0].text);
    try testing.expectEqual(@as(u32, 300), d.info().density.?.in(.inch).?.x.raw());
}
