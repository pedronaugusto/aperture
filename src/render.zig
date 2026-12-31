//! Between light and what a screen is given: a float picture's pixels as an
//! image's, clipped at white and encoded with sRGB's curve, and an image's as
//! light. No tone curve: that is a look, and the renderer's.

const std = @import("std");
const pixel = @import("pixel.zig");
const Image = @import("Image.zig");
const FloatImage = @import("FloatImage.zig");
const resize = @import("resize.zig");

pub const Options = struct {
    /// Stops: every sample is times 2 to this before it is clipped.
    exposure: f32 = 0,
};

pub const Error = error{
    /// The pictures' dimensions differ.
    SizeMismatch,
    /// `indexed8` is written by quantizing.
    Unsupported,
};

/// Every pixel of `src` into `dst`: clipped to 0 to 1, what is no number to 0,
/// and encoded with sRGB's curve, in the primaries `src` has. A format with
/// alpha has it as it takes it, straight or multiplied in; one without shows
/// the picture over black.
pub fn render(dst: Image.Mutable, src: FloatImage.View, options: Options) Error!void {
    if (!dst.width.eql(src.width) or !dst.height.eql(src.height)) return error.SizeMismatch;
    if (dst.format == .indexed8) return error.Unsupported;
    const scale = std.math.exp2(options.exposure);
    for (0..src.height.raw()) |y| {
        const from = src.row(y);
        const row = dst.row(y);
        for (0..src.width.raw()) |x| pixel.put(dst.format, row, x, shown(FloatImage.load(src.format, from, x), scale, dst.format.hasAlpha()));
    }
}

/// `src`'s pixels as light: sRGB's curve taken off, and multiplied by alpha.
/// Of the same size.
pub fn toLight(dst: FloatImage.Mutable, src: Image.View) error{SizeMismatch}!void {
    if (!dst.width.eql(src.width) or !dst.height.eql(src.height)) return error.SizeMismatch;
    for (0..src.height.raw()) |y| {
        const from = src.row(y);
        const row = dst.row(y);
        for (0..src.width.raw()) |x| {
            const v = pixel.get(src.format, from, x, src.palette);
            const a = @as(f32, @floatFromInt(v[3])) / 65535;
            var p: [4]f32 = .{ 0, 0, 0, a };
            for (p[0..3], v[0..3]) |*c, s| c.* = resize.toLinear(@as(f32, @floatFromInt(s)) / 65535) * a;
            FloatImage.store(dst.format, row, x, &.{p});
        }
    }
}

/// Private: where a decoder of float pictures puts its pixels, as they come.
pub const Sink = union(enum) {
    light: FloatImage.Mutable,
    pixels: Image.Mutable,

    /// Makes the whole picture clear, and black.
    pub fn clear(s: Sink) void {
        switch (s) {
            inline else => |m| for (0..m.height.raw()) |y| @memset(m.row(y), 0),
        }
    }

    /// `run` from `x` on in row `y`.
    pub fn put(s: Sink, x: usize, y: usize, run: []const [4]f32) void {
        switch (s) {
            .light => |m| FloatImage.store(m.format, m.row(y), x, run),
            .pixels => |m| {
                const row = m.row(y);
                const alpha = m.format.hasAlpha();
                for (run, x..) |p, i| pixel.put(m.format, row, i, shown(p, 1, alpha));
            },
        }
    }
};

/// A pixel of light as an image holds it, its colour straight.
fn shown(p: [4]f32, scale: f32, keep_alpha: bool) pixel.Rgba16 {
    const alpha = clipped(p[3]);
    // Straight colour is the light over its alpha; a clear pixel has none.
    const over = if (!keep_alpha) scale else if (alpha == 0) 0 else scale / alpha;
    var out: pixel.Rgba16 = undefined;
    for (out[0..3], p[0..3]) |*o, c| o.* = @intFromFloat(@round(resize.toSrgb(clipped(c * over)) * 65535));
    out[3] = if (keep_alpha) @intFromFloat(@round(alpha * 65535)) else 65535;
    return out;
}

/// `c` from 0 to 1, and 0 where it is no number.
fn clipped(c: f32) f32 {
    // A comparison with a NaN is false.
    return if (c >= 1) 1 else if (c > 0) c else 0;
}

test "light is clipped at white, encoded, and its alpha as the format takes it" {
    const testing = std.testing;
    const inf = std.math.inf(f32);
    const nan = std.math.nan(f32);
    var light: FloatImage = try .alloc(testing.allocator, .rgba32f, .literal(5), .literal(1));
    defer light.deinit();
    FloatImage.store(.rgba32f, light.mutable().row(0), 0, &.{ .{ 0, 0.5, 1, 1 }, .{ -1, 7, inf, 1 }, .{ nan, -inf, 0.0031308, nan }, .{ 0.25, 0.5, 0, 0.5 }, .{ 3, 3, 3, 0 } });
    var px: [5 * 4]u8 = undefined;
    const out: Image.Mutable = .{ .width = .literal(5), .height = .literal(1), .format = .rgba8, .stride = .fromRaw(20), .pixels = &px };
    try render(out, light.view(), .{});
    // sRGB's 0.5 is 188; of a half clear pixel, 0.25 is a half of its light.
    try testing.expectEqualSlices(u8, &.{ 0, 188, 255, 255, 0, 255, 255, 255, 0, 0, 0, 0, 188, 255, 0, 128, 0, 0, 0, 0 }, &px);
    // One stop down.
    try render(out, light.view(), .{ .exposure = -1 });
    try testing.expectEqualSlices(u8, &.{ 0, 137, 188, 255 }, px[0..4]);
    // Without alpha, over black: a quarter is 137.
    const opaque_out: Image.Mutable = .{ .width = .literal(5), .height = .literal(1), .format = .rgb8, .stride = .fromRaw(15), .pixels = px[0..15] };
    try render(opaque_out, light.view(), .{});
    try testing.expectEqualSlices(u8, &.{ 137, 188, 0, 255, 255, 255 }, px[9..15]);

    const small: Image.Mutable = .{ .width = .literal(4), .height = .literal(1), .format = .rgb8, .stride = .fromRaw(12), .pixels = px[0..12] };
    try testing.expectError(error.SizeMismatch, render(small, light.view(), .{}));
    const indexed: Image.Mutable = .{ .width = .literal(5), .height = .literal(1), .format = .indexed8, .stride = .fromRaw(5), .pixels = px[0..5] };
    try testing.expectError(error.Unsupported, render(indexed, light.view(), .{}));
}

test "every 8-bit sample is light and back, in either float" {
    const testing = std.testing;
    var px: [256 * 4]u8 = undefined;
    for (0..256) |i| px[i * 4 ..][0..4].* = .{ @intCast(i), @intCast(255 - i), 7, 255 };
    const src: Image.View = .{ .width = .literal(256), .height = .literal(1), .format = .rgba8, .stride = .fromRaw(1024), .pixels = &px };
    for (std.enums.values(FloatImage.Format)) |format| {
        var light: FloatImage = try .alloc(testing.allocator, format, src.width, src.height);
        defer light.deinit();
        try toLight(light.mutable(), src);
        var back: [256 * 4]u8 = undefined;
        try render(.{ .width = src.width, .height = src.height, .format = .rgba8, .stride = src.stride, .pixels = &back }, light.view(), .{});
        try testing.expectEqualSlices(u8, &px, &back);
    }
}
