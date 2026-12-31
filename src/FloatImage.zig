//! A picture of light: linear samples with no greatest value, as Radiance HDR
//! holds them. A type apart from `Image`, whose formats all end at white, so
//! that no call takes one and clips it unsaid; `render` makes an `Image` of it.
//!
//! Four native floats a pixel: red, green, blue, multiplied by the fourth,
//! alpha, which is 1 where the file has none.

const FloatImage = @This();

const std = @import("std");
const aegis = @import("aegis");
const Image = @import("Image.zig");

/// The floats of a pixel, 16 bits each or 32.
pub const Format = enum {
    rgba16f,
    rgba32f,

    /// Bytes a pixel.
    pub fn bytes(f: Format) usize {
        return switch (f) {
            .rgba16f => 8,
            .rgba32f => 16,
        };
    }

    /// Bytes `width` pixels take.
    pub fn rowBytes(f: Format, width: u32) aegis.units.Bytes(usize) {
        return aegis.units.Bytes(usize).fromRaw(f.bytes()).mul(width) catch aegis.assert.never("2^24 pixels of 16 bytes fit a usize");
    }
};

/// What a decoded picture's pixels are aligned to, enough for either format's
/// floats.
pub const alignment = 8;

gpa: std.mem.Allocator,
width: Image.Dimension,
height: Image.Dimension,
format: Format,
/// Bytes from one row's start to the next's.
stride: aegis.units.Bytes(usize),
pixels: []align(alignment) u8,

/// A borrowed picture: its rows `stride` apart in `pixels`.
pub const View = struct {
    width: Image.Dimension,
    height: Image.Dimension,
    format: Format,
    stride: aegis.units.Bytes(usize),
    pixels: []const u8,

    /// Row `y`'s pixels.
    pub fn row(v: View, y: usize) []const u8 {
        return rowOf(v, y);
    }

    /// The pixel at `x` and `y`.
    pub fn get(v: View, x: usize, y: usize) [4]f32 {
        return load(v.format, v.row(y), x);
    }

    /// The part of the picture in `rect`, borrowed from the same pixels.
    pub fn crop(v: View, rect: Image.Rect) Image.CropError!View {
        return part(v, rect);
    }
};

/// A borrowed picture to write into.
pub const Mutable = struct {
    width: Image.Dimension,
    height: Image.Dimension,
    format: Format,
    stride: aegis.units.Bytes(usize),
    pixels: []u8,

    pub fn row(m: Mutable, y: usize) []u8 {
        return rowOf(m, y);
    }

    pub fn view(m: Mutable) View {
        return .{ .width = m.width, .height = m.height, .format = m.format, .stride = m.stride, .pixels = m.pixels };
    }

    /// The part of the picture in `rect`, to write into.
    pub fn crop(m: Mutable, rect: Image.Rect) Image.CropError!Mutable {
        return part(m, rect);
    }
};

/// Private: a picture of `format`, its rows without a gap, its pixels not yet
/// written; null where it passes a `usize`.
pub fn sizeOf(format: Format, width: Image.Dimension, height: Image.Dimension) ?usize {
    return (format.rowBytes(width.raw()).mul(height.raw()) catch return null).raw();
}

/// Private: a picture whose pixels are not yet written.
pub fn alloc(gpa: std.mem.Allocator, format: Format, width: Image.Dimension, height: Image.Dimension) std.mem.Allocator.Error!FloatImage {
    const size = sizeOf(format, width, height) orelse return error.OutOfMemory;
    return .{ .gpa = gpa, .width = width, .height = height, .format = format, .stride = format.rowBytes(width.raw()), .pixels = try gpa.alignedAlloc(u8, .fromByteUnits(alignment), size) };
}

pub fn view(image: *const FloatImage) View {
    return .{ .width = image.width, .height = image.height, .format = image.format, .stride = image.stride, .pixels = image.pixels };
}

pub fn mutable(image: *FloatImage) Mutable {
    return .{ .width = image.width, .height = image.height, .format = image.format, .stride = image.stride, .pixels = image.pixels };
}

pub fn deinit(image: *FloatImage) void {
    image.gpa.free(image.pixels);
    image.* = undefined;
}

fn rowOf(v: anytype, y: usize) @TypeOf(v.pixels) {
    const start = v.stride.mul(y) catch aegis.assert.never("a row of the image starts within its pixels");
    return v.pixels[start.raw()..][0..v.format.rowBytes(v.width.raw()).raw()];
}

fn part(whole: anytype, rect: Image.Rect) Image.CropError!@TypeOf(whole) {
    const width = whole.width.widen(u32);
    const height = whole.height.widen(u32);
    if (rect.width == 0 or rect.height == 0 or rect.width > width or rect.height > height) return error.OutOfBounds;
    if (rect.x > width - rect.width or rect.y > height - rect.height) return error.OutOfBounds;
    var out = whole;
    out.width = Image.Dimension.init(rect.width) catch aegis.assert.never("a side within the image's is one");
    out.height = Image.Dimension.init(rect.height) catch aegis.assert.never("a side within the image's is one");
    const above = whole.stride.mul(rect.y) catch aegis.assert.never("a row of the image starts within its pixels");
    const start = above.add(whole.format.rowBytes(rect.x)) catch aegis.assert.never("a pixel of the image lies within its pixels");
    const last = whole.stride.mul(rect.height - 1) catch aegis.assert.never("a row of the image starts within its pixels");
    const size = last.add(whole.format.rowBytes(rect.width)) catch aegis.assert.never("a part of the image lies within its pixels");
    out.pixels = whole.pixels[start.raw()..][0..size.raw()];
    return out;
}

/// Private: pixel `x` of `row`.
pub fn load(format: Format, row: []const u8, x: usize) [4]f32 {
    switch (format) {
        .rgba16f => {
            const halves: [4]f16 = @bitCast(row[8 * x ..][0..8].*);
            var out: [4]f32 = undefined;
            for (&out, halves) |*o, h| o.* = h;
            return out;
        },
        .rgba32f => return @bitCast(row[16 * x ..][0..16].*),
    }
}

/// Private: `pixels` into `row` from its pixel `x` on: rounded to the nearest
/// 16-bit float, and past the largest to infinity, as IEEE 754 has it.
pub fn store(format: Format, row: []u8, x: usize, pixels: []const [4]f32) void {
    switch (format) {
        .rgba16f => for (pixels, x..) |p, at| {
            const v: @Vector(4, f32) = p;
            const halves: [4]f16 = @as(@Vector(4, f16), @floatCast(v));
            row[8 * at ..][0..8].* = @bitCast(halves);
        },
        .rgba32f => @memcpy(row[16 * x ..][0 .. 16 * pixels.len], std.mem.sliceAsBytes(pixels)),
    }
}

test "a pixel comes back as it was stored, and a crop reads and writes in place" {
    const testing = std.testing;
    for (std.enums.values(Format)) |format| {
        var image: FloatImage = try .alloc(testing.allocator, format, .literal(3), .literal(4));
        defer image.deinit();
        const inf = std.math.inf(f32);
        for (0..4) |y| for (0..3) |x| {
            store(format, image.mutable().row(y), x, &.{.{ @floatFromInt(x), @floatFromInt(y), -0.5, inf }});
        };
        try testing.expectEqual([4]f32{ 2, 3, -0.5, inf }, image.view().get(2, 3));
        const some = try image.mutable().crop(.{ .x = 1, .y = 1, .width = 1, .height = 3 });
        try testing.expectEqual([4]f32{ 1, 3, -0.5, inf }, some.view().get(0, 2));
        store(format, some.row(0), 0, &.{.{ 9, 9, 9, 9 }});
        try testing.expectEqual([4]f32{ 9, 9, 9, 9 }, image.view().get(1, 1));
        try testing.expectEqual([4]f32{ 2, 1, -0.5, inf }, image.view().get(2, 1));
        const most = std.math.maxInt(u32);
        for ([_]Image.Rect{
            .{ .x = 0, .y = 0, .width = 0, .height = 1 },
            .{ .x = 3, .y = 0, .width = 1, .height = 1 },
            .{ .x = 0, .y = 2, .width = 1, .height = 3 },
            .{ .x = most, .y = 0, .width = 1, .height = 1 },
            .{ .x = 1, .y = 0, .width = most, .height = 1 },
        }) |rect| try testing.expectError(error.OutOfBounds, image.view().crop(rect));
    }
}

test "a 32-bit sample is rounded to the nearest 16-bit one, even where it ties" {
    const testing = std.testing;
    var row: [8]u8 = undefined;
    // 1 + 2^-11 lies between 1 and the next half: to even. 65520 is the first
    // past the largest half.
    store(.rgba16f, &row, 0, &.{.{ 1 + 0x1p-11, 1 + 0x3p-11, 65519, 65520 }});
    try testing.expectEqual([4]f32{ 1, 1 + 0x2p-10, 65504, std.math.inf(f32) }, load(.rgba16f, &row, 0));
}
