//! A picture as the chunks of a WebP that hold it: `VP8L`, or, with loss,
//! `VP8 ` and before it `ALPH`, the alpha, where a pixel is not opaque.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const pixel = @import("../pixel.zig");
const Image = @import("../Image.zig");
const vp8_encode = @import("vp8/encode.zig");
const vp8l_encode = @import("vp8l/encode.zig");

pub const Mode = vp8l_encode.Mode;

/// How near a picture written with loss is to the one given: 0 the smallest
/// file, 100 the nearest.
pub const Quality = aegis.int.Ranged(u8, 0, 100);

/// The most pixels along a side: without loss, and with.
pub const max_side = 16384;
pub const max_side_lossy = vp8_encode.max_side;

pub const Pixels = vp8l_encode.Pixels;

/// The pixels of an image as WebP orders them; the caller's to free.
pub fn gather(gpa: Allocator, image: Image.View) Allocator.Error![]u32 {
    const width = image.width.widen(usize);
    const argb = try gpa.alloc(u32, std.math.mul(usize, width, image.height.widen(usize)) catch return error.OutOfMemory);
    for (0..image.height.raw()) |y| {
        const row = image.row(y);
        for (argb[y * width ..][0..width], 0..) |*p, x| {
            const c = pixel.narrowed(pixel.get(image.format, row, x, image.palette));
            p.* = (@as(u32, c[3]) << 24) | (@as(u32, c[0]) << 16) | (@as(u32, c[1]) << 8) | c[2];
        }
    }
    return argb;
}

/// Whether a pixel is not opaque.
pub fn transparent(argb: []const u32) bool {
    return for (argb) |p| {
        if (p >> 24 != 0xff) break true;
    } else false;
}

pub const Chunks = struct {
    gpa: Allocator,
    /// The `ALPH` chunk's payload.
    alpha: ?[]u8 = null,
    tag: *const [4]u8,
    image: []u8,

    /// `quality` null is without loss.
    pub fn of(gpa: Allocator, image: Pixels, quality: ?Quality, mode: Mode) Allocator.Error!Chunks {
        const q = quality orelse return .{ .gpa = gpa, .tag = "VP8L", .image = try vp8l_encode.encode(gpa, image, mode) };
        const alpha = if (transparent(image.argb)) try alphaOf(gpa, image, mode) else null;
        errdefer if (alpha) |a| gpa.free(a);
        const bytes, const planes = try planesOf(gpa, image);
        defer gpa.free(bytes);
        return .{ .gpa = gpa, .alpha = alpha, .tag = "VP8 ", .image = try vp8_encode.encode(gpa, planes, .{ .quality = q.widen(u8), .mode = mode }) };
    }

    pub fn deinit(c: *Chunks) void {
        if (c.alpha) |a| c.gpa.free(a);
        c.gpa.free(c.image);
        c.* = undefined;
    }

    /// The bytes `write` writes.
    pub fn size(c: *const Chunks) u64 {
        return chunkSize(c.image) + if (c.alpha) |a| chunkSize(a) else 0;
    }

    pub fn write(c: *const Chunks, writer: *Io.Writer) Io.Writer.Error!void {
        if (c.alpha) |a| try writeChunk(writer, "ALPH", a);
        try writeChunk(writer, c.tag, c.image);
    }
};

/// A chunk's bytes in the file: its header, `payload`, and a byte where that
/// is odd.
pub fn chunkSize(payload: []const u8) u64 {
    return 8 + @as(u64, payload.len) + (payload.len & 1);
}

/// `payload` within what a chunk holds.
pub fn writeChunk(writer: *Io.Writer, tag: *const [4]u8, payload: []const u8) Io.Writer.Error!void {
    try writer.writeAll(tag);
    try writer.writeInt(u32, @intCast(payload.len), .little);
    try writer.writeAll(payload);
    if (payload.len & 1 != 0) try writer.writeByte(0);
}

/// The alpha without loss: the green of a VP8L image, or as it is where that
/// is no longer.
fn alphaOf(gpa: Allocator, image: Pixels, mode: Mode) Allocator.Error![]u8 {
    const green = try gpa.alloc(u32, image.argb.len);
    defer gpa.free(green);
    for (green, image.argb) |*g, p| g.* = 0xff000000 | ((p >> 24) << 8);
    const coded = try vp8l_encode.encodeAlpha(gpa, .{ .argb = green, .width = image.width, .height = image.height }, mode);
    defer gpa.free(coded);
    const out = try gpa.alloc(u8, 1 + @min(coded.len, green.len));
    // The header: how the plane is coded, no filter before that.
    out[0] = @intFromBool(coded.len < green.len);
    if (coded.len < green.len) {
        @memcpy(out[1..], coded);
    } else for (out[1..], green) |*o, g| {
        o.* = @truncate(g >> 8);
    }
    return out;
}

/// The planes of the picture, after the allocation they lie in: BT.601 of the
/// studio's range, as WebP has it, a chroma the mean of its four pixels. A
/// clear pixel has the colour of what is near it, for the fewest bits.
fn planesOf(gpa: Allocator, image: Pixels) Allocator.Error!struct { []u8, vp8_encode.Planes } {
    const width: usize = image.width;
    const height: usize = image.height;
    const half = (width + 1) / 2;
    const chroma = half * ((height + 1) / 2);
    const bytes = try gpa.alloc(u8, width * height + 2 * chroma);
    const luma = bytes[0 .. width * height];
    const u = bytes[luma.len..][0..chroma];
    const v = bytes[luma.len + chroma ..];
    var near: [3]u32 = @splat(0);
    var y: usize = 0;
    while (y < height) : (y += 8) {
        var x: usize = 0;
        while (x < width) : (x += 8) {
            var square: Square = .{};
            square.load(image, x, y, &near);
            const wide = @min(8, width - x);
            const high = @min(8, height - y);
            for (0..high) |j| for (luma[(y + j) * width + x ..][0..wide], 0..) |*o, i| {
                o.* = lumaOf(square.rgb[j][i]);
            };
            for (0..(high + 1) / 2) |j| for (0..(wide + 1) / 2) |i| {
                var sum: [3]u32 = @splat(0);
                // Past an edge, the last pixel over again.
                for ([2]usize{ 2 * j, @min(2 * j + 1, high - 1) }) |b| for ([2]usize{ 2 * i, @min(2 * i + 1, wide - 1) }) |a| {
                    for (&sum, square.rgb[b][a]) |*s, c| s.* += c;
                };
                const at = (y / 2 + j) * half + x / 2 + i;
                u[at] = chromaOf(sum, .{ -9719, -19081, 28800 });
                v[at] = chromaOf(sum, .{ 28800, -24116, -4684 });
            };
        }
    }
    return .{ bytes, .{ .width = image.width, .height = image.height, .y = luma, .u = u, .v = v } };
}

/// Eight by eight pixels, fewer at the picture's right and bottom.
const Square = struct {
    rgb: [8][8][3]u8 = @splat(@splat(@splat(0))),

    /// The pixels from (`x`, `y`) on, the clear ones made the mean of the
    /// others, or `near`, the last such mean, where all are clear.
    fn load(s: *Square, image: Pixels, x: usize, y: usize, near: *[3]u32) void {
        const wide = @min(8, image.width - x);
        const high = @min(8, image.height - y);
        var sum: [3]u32 = @splat(0);
        var n: u32 = 0;
        var clear: u64 = 0;
        for (0..high) |j| for (image.argb[(y + j) * image.width + x ..][0..wide], 0..) |p, i| {
            const c: [3]u8 = .{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p) };
            s.rgb[j][i] = c;
            if (p >> 24 == 0) {
                clear |= @as(u64, 1) << @intCast(8 * j + i);
                continue;
            }
            for (&sum, c) |*to, v| to.* += v;
            n += 1;
        };
        if (clear == 0) return;
        if (n > 0) for (near, sum) |*to, v| {
            to.* = (v + n / 2) / n;
        };
        const mean: [3]u8 = .{ @intCast(near[0]), @intCast(near[1]), @intCast(near[2]) };
        for (0..high) |j| for (0..wide) |i| {
            if ((clear >> @intCast(8 * j + i)) & 1 != 0) s.rgb[j][i] = mean;
        };
    }
};

fn lumaOf(c: [3]u8) u8 {
    return @intCast((16839 * @as(u32, c[0]) + 33059 * @as(u32, c[1]) + 6420 * @as(u32, c[2]) + (16 << 16) + (1 << 15)) >> 16);
}

/// Of the sums of four pixels.
fn chromaOf(sum: [3]u32, weights: [3]i32) u8 {
    var total: i32 = (128 << 18) + (1 << 17);
    for (sum, weights) |c, w| total += @as(i32, @intCast(c)) * w;
    return @intCast(std.math.clamp(total >> 18, 0, 255));
}

test "white, black and the primaries in the studio's range" {
    const testing = std.testing;
    for ([_]struct { u32, [3]u8 }{
        .{ 0xffffffff, .{ 235, 128, 128 } },
        .{ 0xff000000, .{ 16, 128, 128 } },
        .{ 0xffff0000, .{ 82, 90, 240 } },
        .{ 0xff00ff00, .{ 145, 54, 34 } },
        .{ 0xff0000ff, .{ 41, 240, 110 } },
    }) |c| {
        const bytes, const planes = try planesOf(testing.allocator, .{ .argb = &@as([3]u32, @splat(c[0])), .width = 3, .height = 1 });
        defer testing.allocator.free(bytes);
        try testing.expectEqualSlices(u8, &@as([3]u8, @splat(c[1][0])), planes.y);
        try testing.expectEqualSlices(u8, &@as([2]u8, @splat(c[1][1])), planes.u);
        try testing.expectEqualSlices(u8, &@as([2]u8, @splat(c[1][2])), planes.v);
    }
}

test "clear pixels take the colour near them, and leave the others theirs" {
    const testing = std.testing;
    var argb: [24]u32 = @splat(0x00ff00ff);
    for (argb[0..4]) |*p| p.* = 0xff808080;
    const bytes, const planes = try planesOf(testing.allocator, .{ .argb = &argb, .width = 24, .height = 1 });
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, &@as([24]u8, @splat(126)), planes.y);
    try testing.expectEqualSlices(u8, &@as([12]u8, @splat(128)), planes.u);
}
