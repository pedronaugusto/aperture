//! An image aperture owns: its pixels (and palette) allocated from the
//! allocator it holds, released by `deinit`.

const Image = @This();

const std = @import("std");
const aegis = @import("aegis");
const pixel = @import("pixel.zig");

pub const PixelFormat = pixel.PixelFormat;
/// A width or height: 1 to 2^24 pixels.
pub const Dimension = aegis.int.Ranged(u32, 1, 1 << 24);

gpa: std.mem.Allocator,
width: Dimension,
height: Dimension,
format: PixelFormat,
/// Bytes from one row's start to the next's.
stride: aegis.units.Bytes(usize),
pixels: []u8,
/// The palette of an `indexed8` image, alpha straight.
palette: ?[]const [4]u8 = null,

/// A rectangle of an image's pixels, `x` and `y` its top left one.
pub const Rect = struct { x: u32, y: u32, width: u32, height: u32 };

/// What `View.crop` and `Mutable.crop` can fail with.
pub const CropError = error{
    /// The rectangle is empty or reaches past the image.
    OutOfBounds,
};

/// A borrowed image: its rows `stride` apart in `pixels`.
pub const View = struct {
    width: Dimension,
    height: Dimension,
    format: PixelFormat,
    stride: aegis.units.Bytes(usize),
    pixels: []const u8,
    palette: ?[]const [4]u8 = null,

    /// Row `y`'s pixels.
    pub fn row(v: View, y: usize) []const u8 {
        const start = v.stride.mul(y) catch aegis.assert.never("a row of the image starts within its pixels");
        return v.pixels[start.raw()..][0..v.format.rowBytes(v.width.raw()).raw()];
    }

    /// Whether a pixel may be other than opaque: the format has alpha, or an
    /// entry of the palette does.
    pub fn hasAlpha(v: View) bool {
        if (v.format != .indexed8) return v.format.hasAlpha();
        const palette = v.palette orelse aegis.assert.never("an indexed view carries its palette");
        for (palette) |entry| if (entry[3] != 255) return true;
        return false;
    }

    /// The part of the image in `rect`, borrowed from the same pixels:
    /// nothing is copied.
    pub fn crop(v: View, rect: Rect) CropError!View {
        return part(v, rect);
    }
};

/// A borrowed image to write into.
pub const Mutable = struct {
    width: Dimension,
    height: Dimension,
    format: PixelFormat,
    stride: aegis.units.Bytes(usize),
    pixels: []u8,

    pub fn row(m: Mutable, y: usize) []u8 {
        const start = m.stride.mul(y) catch aegis.assert.never("a row of the image starts within its pixels");
        return m.pixels[start.raw()..][0..m.format.rowBytes(m.width.raw()).raw()];
    }

    pub fn view(m: Mutable) View {
        return .{ .width = m.width, .height = m.height, .format = m.format, .stride = m.stride, .pixels = m.pixels };
    }

    /// The part of the image in `rect`, to write into: the pixels around it
    /// are not touched.
    pub fn crop(m: Mutable, rect: Rect) CropError!Mutable {
        return part(m, rect);
    }
};

/// `rect` of `whole`, a `View` or a `Mutable`: its first pixel's place, the
/// same stride, and no pixels past its last row.
fn part(whole: anytype, rect: Rect) CropError!@TypeOf(whole) {
    var out = whole;
    out.width = try side(rect.x, rect.width, whole.width);
    out.height = try side(rect.y, rect.height, whole.height);
    const above = whole.stride.mul(rect.y) catch aegis.assert.never("a row of the image starts within its pixels");
    const start = above.add(whole.format.rowBytes(rect.x)) catch aegis.assert.never("a pixel of the image lies within its pixels");
    const last = whole.stride.mul(rect.height - 1) catch aegis.assert.never("a row of the image starts within its pixels");
    const len = last.add(whole.format.rowBytes(rect.width)) catch aegis.assert.never("a row of the image ends within its pixels");
    out.pixels = whole.pixels[start.raw()..][0..len.raw()];
    return out;
}

/// The `n` pixels from `at` on along a side of `whole` pixels, as a side.
fn side(at: u32, n: u32, whole: Dimension) CropError!Dimension {
    const length = Dimension.init(n) catch return error.OutOfBounds;
    const end = Dimension.init(std.math.add(u32, at, n) catch return error.OutOfBounds) catch return error.OutOfBounds;
    return if (end.compare(whole) == .gt) error.OutOfBounds else length;
}

pub fn view(image: *const Image) View {
    return .{ .width = image.width, .height = image.height, .format = image.format, .stride = image.stride, .pixels = image.pixels, .palette = image.palette };
}

pub fn mutable(image: *Image) Mutable {
    return .{ .width = image.width, .height = image.height, .format = image.format, .stride = image.stride, .pixels = image.pixels };
}

pub fn deinit(image: *Image) void {
    image.gpa.free(image.pixels);
    if (image.palette) |p| image.gpa.free(p);
    image.* = undefined;
}

test "a crop is the rectangle's pixels, read and written in place" {
    const testing = std.testing;
    // 4 by 3 pixels of 2 bytes, a byte of padding after each row.
    var px: [27]u8 = undefined;
    for (&px, 0..) |*p, i| p.* = @intCast(i);
    const whole: Mutable = .{ .width = .literal(4), .height = .literal(3), .format = .graya8, .stride = .fromRaw(9), .pixels = &px };
    const some = try whole.view().crop(.{ .x = 1, .y = 1, .width = 2, .height = 2 });
    try testing.expectEqualSlices(u8, &.{ 11, 12, 13, 14 }, some.row(0));
    try testing.expectEqualSlices(u8, &.{ 20, 21, 22, 23 }, some.row(1));
    // The whole image is a rectangle of itself; so is its last pixel, whose
    // row's padding a caller may leave out.
    const all = try whole.view().crop(.{ .x = 0, .y = 0, .width = 4, .height = 3 });
    try testing.expectEqualSlices(u8, whole.view().row(2), all.row(2));
    const tight: View = .{ .width = .literal(4), .height = .literal(3), .format = .graya8, .stride = .fromRaw(9), .pixels = px[0..26] };
    const corner = try tight.crop(.{ .x = 3, .y = 2, .width = 1, .height = 1 });
    try testing.expectEqualSlices(u8, &.{ 24, 25 }, corner.row(0));
    // A crop of a crop counts from the first.
    const inner = try some.crop(.{ .x = 1, .y = 1, .width = 1, .height = 1 });
    try testing.expectEqualSlices(u8, &.{ 22, 23 }, inner.row(0));

    const into = try whole.crop(.{ .x = 2, .y = 0, .width = 1, .height = 2 });
    for (0..2) |y| @memset(into.row(y), 0xff);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 0xff, 0xff, 6, 7, 8, 9, 10, 11, 12, 0xff, 0xff, 15, 16, 17 }, px[0..18]);
}

test "a crop that is empty or reaches past the image is refused" {
    const px: [12]u8 = @splat(0);
    const palette = [_][4]u8{.{ 1, 2, 3, 4 }};
    const whole: View = .{ .width = .literal(4), .height = .literal(3), .format = .indexed8, .stride = .fromRaw(4), .pixels = &px, .palette = &palette };
    const most = std.math.maxInt(u32);
    for ([_]Rect{
        .{ .x = 0, .y = 0, .width = 0, .height = 1 },
        .{ .x = 0, .y = 0, .width = 1, .height = 0 },
        .{ .x = 0, .y = 0, .width = 5, .height = 1 },
        .{ .x = 1, .y = 0, .width = 4, .height = 1 },
        .{ .x = 0, .y = 3, .width = 1, .height = 1 },
        .{ .x = 0, .y = 1, .width = 1, .height = 3 },
        .{ .x = most, .y = 0, .width = 1, .height = 1 },
        .{ .x = 1, .y = 0, .width = most, .height = 1 },
        .{ .x = 0, .y = most, .width = 1, .height = most },
    }) |rect| try std.testing.expectError(error.OutOfBounds, whole.crop(rect));
    // Its palette goes with it.
    const some = try whole.crop(.{ .x = 3, .y = 2, .width = 1, .height = 1 });
    try std.testing.expectEqual(palette[0..].ptr, some.palette.?.ptr);
}
