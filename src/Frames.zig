//! The canvas an animation's frames are composited onto (APNG, GIF and
//! WebP): 16-bit RGBA, alpha straight, transparent black at the
//! start. Each frame names the rectangle it covers, how it is blended there
//! (replacing the canvas, or over it), and how its rectangle is disposed of
//! before the next frame (left, cleared, or restored to what it was before
//! the frame).

const Frames = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const pixel = @import("pixel.zig");
const Image = @import("Image.zig");
const extent = @import("extent.zig");

/// How often `draw` checks its `io` for a cancel: once per this many rows.
const band_rows = 64;

pub const Dispose = enum(u8) {
    /// The canvas is left as the frame drew it.
    none,
    /// The frame's rectangle is cleared to transparent black.
    background,
    /// The frame's rectangle is restored to what it was before the frame.
    previous,
};

pub const Blend = enum(u8) {
    /// The frame's pixels replace the canvas's, alpha included.
    source,
    /// The frame's pixels are composited over the canvas's.
    over,
};

/// A frame's place on the canvas, within it. APNG's are never empty; a
/// GIF's may be, where its frame lies past the canvas or has no pixels.
pub const Rect = struct { x: u32, y: u32, width: u32, height: u32 };

/// A frame's delay: `num / den` seconds, `den` never 0 (an APNG's of 0 is
/// given as the 100 it stands for; a GIF's is in hundredths; a WebP's in
/// thousandths, up to 2^24 - 1 of them). A still image's is 0.
pub const Delay = struct { num: u32, den: u16 };

/// An animation frame: where it lies on the canvas, how long it shows, how
/// it is blended and disposed of.
pub const Frame = struct {
    rect: Rect,
    delay: Delay,
    dispose: Dispose,
    blend: Blend,
};

gpa: Allocator,
width: Image.Dimension,
height: Image.Dimension,
/// The canvas, as `rgba16` rows.
canvas: []u8,
/// Private: the last frame's rectangle and disposal, applied before the
/// next frame; and, for `previous`, what its rectangle held before it.
last: ?struct { rect: Rect, dispose: Dispose } = null,
saved: []u8,

/// A canvas of `width` by `height`, transparent black, with room to save a
/// frame's rectangle: twice the canvas's bytes, which the caller charges
/// before (`memory`).
pub fn init(gpa: Allocator, width: Image.Dimension, height: Image.Dimension) Allocator.Error!Frames {
    const size = pixel.PixelFormat.rgba16.rowBytes(width.raw()).mul(height.raw()) catch return error.OutOfMemory;
    const canvas = try gpa.alloc(u8, size.raw());
    errdefer gpa.free(canvas);
    @memset(canvas, 0);
    const saved = try gpa.alloc(u8, size.raw());
    return .{ .gpa = gpa, .width = width, .height = height, .canvas = canvas, .saved = saved };
}

/// The bytes `init` allocates; the most a `usize` holds where they are more.
pub fn memory(width: Image.Dimension, height: Image.Dimension) aegis.units.Bytes(usize) {
    return memoryIn(usize, width, height) catch .fromRaw(std.math.maxInt(usize));
}

/// Private: `memory` as a `Size`, refused where it is more than a `Size`
/// holds: a decoder's canvas past the address space is `TooLarge`.
pub fn memoryIn(comptime Size: type, width: Image.Dimension, height: Image.Dimension) error{Overflow}!aegis.units.Bytes(Size) {
    const line = pixel.PixelFormat.rgba16.rowBytes(width.raw()).convert(u64);
    const canvas = line.mul(height.raw()) catch aegis.assert.never("2^24 by 2^24 pixels of 8 bytes fit a u64");
    const both = canvas.mul(2) catch aegis.assert.never("twice 2^51 bytes fit a u64");
    return both.convert(Size);
}

pub fn deinit(f: *Frames) void {
    f.gpa.free(f.canvas);
    f.gpa.free(f.saved);
    f.* = undefined;
}

/// The canvas as an image.
pub fn view(f: *const Frames) Image.View {
    return .{ .width = f.width, .height = f.height, .format = .rgba16, .stride = pixel.PixelFormat.rgba16.rowBytes(f.width.raw()), .pixels = f.canvas };
}

/// Row `y` of the canvas, `rgba16`, for a decoder that draws its frame
/// onto it directly (after `begin`).
pub fn row(f: *Frames, y: usize) []u8 {
    const m: Image.Mutable = .{ .width = f.width, .height = f.height, .format = .rgba16, .stride = pixel.PixelFormat.rgba16.rowBytes(f.width.raw()), .pixels = f.canvas };
    return m.row(y);
}

/// Whether `rect` lies within the canvas and is not empty.
pub fn holds(f: *const Frames, rect: Rect) bool {
    return rect.width > 0 and rect.height > 0 and f.within(rect);
}

/// Whether `rect` lies within the canvas, empty or not.
pub fn within(f: *const Frames, rect: Rect) bool {
    return extent.within(@as(u64, rect.x) + rect.width, f.width) and extent.within(@as(u64, rect.y) + rect.height, f.height);
}

/// Start a frame: the last frame's disposal applied, and `rect` (within
/// the canvas, perhaps empty) saved if this frame's disposal restores it.
/// `first` treats a `previous` disposal as `background`, as APNG says of
/// the first frame (and as GIF's comes to, the canvas starting clear).
pub fn begin(f: *Frames, rect: Rect, dispose: Dispose, first: bool) void {
    aegis.assert.invariant(f.within(rect), "a frame lies within the canvas (its decoder clips or checks it)");
    if (f.last) |last| switch (last.dispose) {
        .none => {},
        .background => for (last.rect.y..last.rect.y + last.rect.height) |y| {
            @memset(f.row(y)[last.rect.x * 8 ..][0 .. last.rect.width * 8], 0);
        },
        .previous => for (0..last.rect.height) |i| {
            const n = last.rect.width * 8;
            @memcpy(f.row(last.rect.y + i)[last.rect.x * 8 ..][0..n], f.saved[i * n ..][0..n]);
        },
    };
    const d: Dispose = if (first and dispose == .previous) .background else dispose;
    if (d == .previous) for (0..rect.height) |i| {
        const n = rect.width * 8;
        @memcpy(f.saved[i * n ..][0..n], f.row(rect.y + i)[rect.x * 8 ..][0..n]);
    };
    f.last = .{ .rect = rect, .dispose = d };
}

/// The whole canvas cleared to transparent black, after `begin`: a WebP
/// key frame's start.
pub fn clear(f: *Frames) void {
    @memset(f.canvas, 0);
}

/// Composite a frame: `begin`, then `frame` (an `rgba16` image of `rect`'s
/// size, `rect` not empty) blended into `rect`. `io` is checked for a cancel
/// before each band of its rows; a cancel leaves the rows before it drawn.
pub fn draw(f: *Frames, io: Io, rect: Rect, dispose: Dispose, blend: Blend, frame: Image.View, first: bool) Io.Cancelable!void {
    aegis.assert.invariant(f.holds(rect), "a frame lies within the canvas (its decoder checks it)");
    f.begin(rect, dispose, first);
    for (0..rect.height) |i| {
        if (i % band_rows == 0) try io.checkCancel();
        f.drawRow(rect, i, blend, frame.row(i));
    }
}

/// Row `i` of the frame at `rect`, its `rgba16` pixels `src`, blended into
/// the canvas.
fn drawRow(f: *Frames, rect: Rect, i: usize, blend: Blend, src: []const u8) void {
    const dst = f.row(rect.y + i)[rect.x * 8 ..][0 .. rect.width * 8];
    switch (blend) {
        .source => @memcpy(dst, src[0 .. rect.width * 8]),
        .over => for (0..rect.width) |x| {
            const s = pixel.get(.rgba16, src, x, null);
            if (s[3] == 0) continue;
            if (s[3] == 65535) {
                pixel.put(.rgba16, dst, x, s);
                continue;
            }
            pixel.put(.rgba16, dst, x, over(s, pixel.get(.rgba16, dst, x, null)));
        },
    }
}

/// Straight-alpha "over": each colour weighted by its alpha, the result's
/// alpha the source's plus what of the destination's shows through.
fn over(s: pixel.Rgba16, d: pixel.Rgba16) pixel.Rgba16 {
    const sa: u64 = s[3];
    const da: u64 = d[3];
    const a = sa * 65535 + da * (65535 - sa);
    if (a == 0) return .{ 0, 0, 0, 0 };
    var out: pixel.Rgba16 = undefined;
    for (0..3) |i| out[i] = @intCast((@as(u64, s[i]) * sa * 65535 + @as(u64, d[i]) * da * (65535 - sa) + a / 2) / a);
    out[3] = @intCast((a + 32767) / 65535);
    return out;
}

test "memory: twice the canvas, refused where a 32-bit size cannot hold it" {
    // 2^14 by 2^14 pixels, twice over at 8 bytes each: 2^32 bytes.
    try std.testing.expectError(error.Overflow, memoryIn(u32, .literal(1 << 14), .literal(1 << 14)));
    try std.testing.expectError(error.Overflow, memoryIn(u32, .literal(1 << 24), .literal(1 << 24)));
    // A row fewer fits.
    try std.testing.expectEqual(@as(u32, 0xfffc0000), (try memoryIn(u32, .literal(1 << 14), .literal((1 << 14) - 1))).raw());
    try std.testing.expectEqual(@as(u64, 1 << 52), (try memoryIn(u64, .literal(1 << 24), .literal(1 << 24))).raw());
}

test "over: an opaque source replaces, a clear one leaves, half over clear keeps its colour" {
    const testing = std.testing;
    try testing.expectEqual(pixel.Rgba16{ 1, 2, 3, 65535 }, over(.{ 1, 2, 3, 65535 }, .{ 9, 9, 9, 65535 }));
    try testing.expectEqual(pixel.Rgba16{ 500, 600, 700, 32768 }, over(.{ 500, 600, 700, 32768 }, .{ 0, 0, 0, 0 }));
}

test "draw: a frame's rows land in its rectangle, replacing the canvas or over it" {
    const testing = std.testing;
    var f: Frames = try .init(testing.allocator, .literal(2), .literal(3));
    defer f.deinit();
    const red: pixel.Rgba16 = .{ 65535, 0, 0, 65535 };
    const clear_: pixel.Rgba16 = .{ 0, 0, 0, 0 };
    var px: [16]u8 = undefined;
    pixel.put(.rgba16, px[0..8], 0, red);
    pixel.put(.rgba16, px[8..16], 0, clear_);
    const frame: Image.View = .{ .width = .literal(1), .height = .literal(2), .format = .rgba16, .stride = .fromRaw(8), .pixels = &px };
    const rect: Rect = .{ .x = 1, .y = 1, .width = 1, .height = 2 };
    try f.draw(testing.io, rect, .none, .source, frame, true);
    try testing.expectEqual(clear_, pixel.get(.rgba16, f.row(0), 1, null));
    try testing.expectEqual(clear_, pixel.get(.rgba16, f.row(1), 0, null));
    try testing.expectEqual(red, pixel.get(.rgba16, f.row(1), 1, null));
    try testing.expectEqual(clear_, pixel.get(.rgba16, f.row(2), 1, null));
    // Its clear second row, a row higher and over the red one, leaves it.
    try f.draw(testing.io, .{ .x = 1, .y = 0, .width = 1, .height = 2 }, .none, .over, frame, false);
    try testing.expectEqual(red, pixel.get(.rgba16, f.row(0), 1, null));
    try testing.expectEqual(red, pixel.get(.rgba16, f.row(1), 1, null));
}
