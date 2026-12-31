//! WebP writing, an image or an animation, without loss or with: the pictures'
//! chunks (picture.zig) in their RIFF container, the extended one (VP8X) where
//! anything goes beside an image. An animation is given a whole picture at a
//! time, and a frame of it holds the rectangle that changed.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const Image = @import("../Image.zig");
const Frames = @import("../Frames.zig");
const exif = @import("../exif.zig");
const icc = @import("../icc.zig");
const container = @import("container.zig");
const picture = @import("picture.zig");

pub const Mode = picture.Mode;
pub const Quality = picture.Quality;

pub const Options = struct {
    /// Null writes every pixel as it is. A quality writes less, with loss:
    /// 75 is what most programs take. The alpha has no loss, the colour of
    /// clear pixels is not kept.
    quality: ?Quality = null,
    mode: Mode = .default,
    /// The ICC profile of the pixels, as `Info.icc` gives a file's (ICCP): one
    /// of RGB, which a WebP's pixels are, gray or not.
    icc: ?[]const u8 = null,
    /// The EXIF block, as `Info.exif` gives a file's. What it says of the
    /// orientation holds for the pixels written: where they were turned,
    /// `aperture.setOrientation` makes it `.normal`.
    exif: ?[]const u8 = null,
    /// The XMP packet, as `Info.xmp` gives a file's.
    xmp: ?[]const u8 = null,
    /// Times an `Encoder`'s animation plays, 0 for ever, as `Info.loops` gives
    /// them.
    loops: Loops = .literal(0),
};

pub const Error = error{
    OutOfMemory,
    WriteFailed,
    /// Wider or taller than 16384 pixels, with loss 16383, the most a WebP
    /// holds, or with what goes beside them more than its 4 GiB.
    TooLarge,
    /// `icc` is no whole ICC profile, or not one of RGB.
    UnsupportedProfile,
    /// `exif` does not start as an EXIF block does.
    UnsupportedExif,
};

/// Writes `image` as a WebP, which holds 8 bits a sample. Without loss any
/// 8-bit image comes back as it is, the colour of its clear pixels too, and one
/// of 16 bits narrowed to the nearest. The pixels are gathered in memory, and
/// the file, whose size goes before it, is written at the end.
pub fn encode(gpa: Allocator, writer: *Io.Writer, image: Image.View, options: Options) Error!void {
    const size: Size = .{ .width = image.width, .height = image.height };
    try check(size, options);
    const argb = try picture.gather(gpa, image);
    defer gpa.free(argb);
    var chunks: picture.Chunks = try .of(gpa, .{ .argb = argb, .width = image.width.raw(), .height = image.height.raw() }, options.quality, options.mode);
    defer chunks.deinit();
    const beside = options.icc != null or options.exif != null or options.xmp != null or chunks.alpha != null;
    const flags: u8 = if (picture.transparent(argb)) container.flag_alpha else 0;
    try head(writer, size, options, chunks.size(), if (beside) flags else null);
    try chunks.write(writer);
    try tail(writer, options);
}

/// The size of an animation, its frames' too.
pub const Size = struct { width: Image.Dimension, height: Image.Dimension };

/// Times an animation plays, 0 for ever, at most what a WebP counts.
pub const Loops = aegis.int.Ranged(u32, 0, std.math.maxInt(u16));

/// What `options` or a size can be refused for.
pub const InitError = error{
    /// Wider or taller than 16384 pixels, with loss 16383.
    TooLarge,
    /// `icc` is no whole ICC profile, or not one of RGB.
    UnsupportedProfile,
    /// `exif` does not start as an EXIF block does.
    UnsupportedExif,
};

pub const FrameError = error{
    OutOfMemory,
    /// The frames are more than a WebP's 4 GiB.
    TooLarge,
    /// A delay past the 16777215 thousandths of a second a WebP's field holds.
    UnsupportedDelay,
};

pub const FinishError = error{
    WriteFailed,
    /// The file is more than a WebP's 4 GiB.
    TooLarge,
    /// `finish` before any frame.
    NoFrames,
};

/// An animation, one whole picture after another. Its frames are held in
/// memory, as they will be in the file, until `finish` writes it.
pub const Encoder = struct {
    gpa: Allocator,
    writer: *Io.Writer,
    size: Size,
    options: Options,
    /// Private: the last picture, as it was given.
    shown: ?[]u32 = null,
    /// Private: every frame's chunk.
    frames: Io.Writer.Allocating,
    /// Private: a pixel of a frame is not opaque.
    alpha: bool = false,
    /// Private: the time from the start to the end of the last frame, in
    /// thousandths of a second with 32 bits of fraction, and the whole
    /// thousandths given to the frames so far.
    time: u128 = 0,
    told: u128 = 0,

    /// `options`' profile and blocks must outlive the encoder.
    pub fn init(gpa: Allocator, writer: *Io.Writer, size: Size, options: Options) InitError!Encoder {
        try check(size, options);
        return .{ .gpa = gpa, .writer = writer, .size = size, .options = options, .frames = .init(gpa) };
    }

    pub fn deinit(e: *Encoder) void {
        if (e.shown) |s| e.gpa.free(s);
        e.frames.deinit();
        e.* = undefined;
    }

    /// The next frame: the whole picture, the animation's size, in any format,
    /// and how long it shows. A WebP counts thousandths of a second: a frame
    /// ends at the one nearest its time, so an animation of many short frames
    /// keeps its length. A call that fails adds nothing.
    pub fn addFrame(e: *Encoder, image: Image.View, delay: Frames.Delay) FrameError!void {
        aegis.assert.invariant(image.width.eql(e.size.width) and image.height.eql(e.size.height), "a frame is a picture of the animation's size");
        aegis.assert.invariant(delay.den != 0, "a delay is a fraction of a second");
        const time = e.time + ((@as(u128, delay.num) * 1000) << 32) / delay.den;
        const ends = (time + (1 << 31)) >> 32;
        const duration = std.math.cast(u24, ends - e.told) orelse return error.UnsupportedDelay;

        const next = try picture.gather(e.gpa, image);
        errdefer e.gpa.free(next);
        const width = image.width.widen(u32);
        const rect = if (e.shown) |shown| changed(shown, next, width) else Image.Rect{ .x = 0, .y = 0, .width = width, .height = image.height.raw() };
        var frame = try e.chunksOf(next, rect);
        defer frame.chunks.deinit();
        const payload = 16 + frame.chunks.size();
        if (e.frames.written().len + 8 + payload > container.max_payload) return error.TooLarge;
        const before = e.frames.written().len;
        errdefer e.frames.shrinkRetainingCapacity(before);
        e.writeFrame(&frame, rect, duration, @intCast(payload)) catch return error.OutOfMemory;

        if (e.shown) |s| e.gpa.free(s);
        e.shown = next;
        e.alpha = e.alpha or frame.alpha;
        e.time = time;
        e.told = ends;
    }

    /// Write the file.
    pub fn finish(e: *Encoder) FinishError!void {
        const writer = e.writer;
        if (e.shown == null) return error.NoFrames;
        var anim: [6]u8 = @splat(0);
        std.mem.writeInt(u16, anim[4..6], @intCast(e.options.loops.raw()), .little);
        const flags = container.flag_animation | if (e.alpha) @as(u8, container.flag_alpha) else 0;
        try head(writer, e.size, e.options, picture.chunkSize(&anim) + e.frames.written().len, flags);
        try picture.writeChunk(writer, "ANIM", &anim);
        try writer.writeAll(e.frames.written());
        try tail(writer, e.options);
    }

    const Frame = struct {
        chunks: picture.Chunks,
        /// Drawn over what is shown, its clear pixels left as they were; else in
        /// its place.
        over: bool = false,
        alpha: bool,
    };

    /// `rect` of `next`: as it is, or, without loss, only what changed of it,
    /// if that is smaller.
    fn chunksOf(e: *Encoder, next: []const u32, rect: Image.Rect) Allocator.Error!Frame {
        const width = e.size.width.widen(usize);
        const part = try e.gpa.alloc(u32, @as(usize, rect.width) * rect.height);
        defer e.gpa.free(part);
        for (0..rect.height) |y| @memcpy(part[y * rect.width ..][0..rect.width], next[(rect.y + y) * width + rect.x ..][0..rect.width]);
        const pixels: picture.Pixels = .{ .argb = part, .width = rect.width, .height = rect.height };
        var whole: picture.Chunks = try .of(e.gpa, pixels, e.options.quality, e.options.mode);
        const alpha = picture.transparent(part);
        const shown = e.shown orelse return .{ .chunks = whole, .alpha = alpha };
        if (e.options.quality != null or e.options.mode == .fast) return .{ .chunks = whole, .alpha = alpha };

        errdefer whole.deinit();
        var kept = false;
        for (0..rect.height) |y| for (part[y * rect.width ..][0..rect.width], shown[(rect.y + y) * width + rect.x ..][0..rect.width]) |*p, s| {
            if (p.* == s) {
                p.* = 0;
                kept = true;
            } else if (p.* >> 24 != 0xff) return .{ .chunks = whole, .alpha = alpha };
        };
        if (!kept) return .{ .chunks = whole, .alpha = alpha };
        var changes: picture.Chunks = try .of(e.gpa, pixels, null, e.options.mode);
        if (changes.size() >= whole.size()) {
            changes.deinit();
            return .{ .chunks = whole, .alpha = alpha };
        }
        whole.deinit();
        return .{ .chunks = changes, .over = true, .alpha = true };
    }

    fn writeFrame(e: *Encoder, frame: *const Frame, rect: Image.Rect, duration: u24, payload: u32) Io.Writer.Error!void {
        const w = &e.frames.writer;
        try w.writeAll("ANMF");
        try w.writeInt(u32, payload, .little);
        for ([_]u32{ rect.x / 2, rect.y / 2, rect.width - 1, rect.height - 1, duration }) |v| try w.writeInt(u24, @intCast(v), .little);
        // Bit 1, not to be blended; bit 0, to be cleared after, never.
        try w.writeByte(if (frame.over) 0 else 2);
        try frame.chunks.write(w);
    }
};

/// The least rectangle around the pixels that differ, its corner at even
/// places, as a WebP's are; one pixel where none does.
fn changed(a: []const u32, b: []const u32, width: usize) Image.Rect {
    var left = width;
    var right: usize = 0;
    var top: ?usize = null;
    var bottom: usize = 0;
    var y: usize = 0;
    while (y * width < a.len) : (y += 1) {
        const ra = a[y * width ..][0..width];
        const rb = b[y * width ..][0..width];
        const first = std.mem.findDiff(u32, ra, rb) orelse continue;
        var last = width - 1;
        while (ra[last] == rb[last]) last -= 1;
        left = @min(left, first);
        right = @max(right, last + 1);
        top = top orelse y;
        bottom = y + 1;
    }
    const x = left & ~@as(usize, 1);
    const from = (top orelse return .{ .x = 0, .y = 0, .width = 1, .height = 1 }) & ~@as(usize, 1);
    return .{ .x = @intCast(x), .y = @intCast(from), .width = @intCast(right - x), .height = @intCast(bottom - from) };
}

fn check(size: Size, options: Options) InitError!void {
    const max: u32 = if (options.quality == null) picture.max_side else picture.max_side_lossy;
    if (size.width.widen(u32) > max or size.height.widen(u32) > max) return error.TooLarge;
    if (options.icc) |profile| if (!icc.suits(profile, .rgb8)) return error.UnsupportedProfile;
    if (options.exif) |block| if (!exif.suits(block)) return error.UnsupportedExif;
}

/// What goes before the pictures' chunks, which take `held` bytes. `flags` are
/// those of the extended container beside what `options` brings; null where
/// there is none.
fn head(writer: *Io.Writer, size: Size, options: Options, held: u64, flags: ?u8) error{ TooLarge, WriteFailed }!void {
    // "WEBP", then each chunk.
    var total: u64 = 4 + held;
    if (flags != null) total += 8 + 10;
    for ([_]?[]const u8{ options.icc, options.exif, options.xmp }) |beside| if (beside) |payload| {
        total += picture.chunkSize(payload);
    };
    if (total > container.max_payload) return error.TooLarge;
    try writer.writeAll("RIFF");
    try writer.writeInt(u32, @intCast(total), .little);
    try writer.writeAll("WEBP");
    if (flags) |own| {
        try writer.writeAll("VP8X");
        try writer.writeInt(u32, 10, .little);
        var all: u32 = own;
        if (options.icc != null) all |= container.flag_icc;
        if (options.exif != null) all |= container.flag_exif;
        if (options.xmp != null) all |= container.flag_xmp;
        try writer.writeInt(u32, all, .little);
        try writer.writeInt(u24, @intCast(size.width.widen(u32) - 1), .little);
        try writer.writeInt(u24, @intCast(size.height.widen(u32) - 1), .little);
    }
    if (options.icc) |profile| try picture.writeChunk(writer, "ICCP", profile);
}

fn tail(writer: *Io.Writer, options: Options) Io.Writer.Error!void {
    if (options.exif) |block| try picture.writeChunk(writer, "EXIF", block);
    if (options.xmp) |packet| try picture.writeChunk(writer, "XMP ", packet);
}

test "the rectangle that changed starts at even places" {
    const testing = std.testing;
    const a: [40]u32 = @splat(7);
    var b = a;
    try testing.expectEqual(Image.Rect{ .x = 0, .y = 0, .width = 1, .height = 1 }, changed(&a, &b, 8));
    b[3 * 8 + 5] = 0;
    try testing.expectEqual(Image.Rect{ .x = 4, .y = 2, .width = 2, .height = 2 }, changed(&a, &b, 8));
    b[1 * 8 + 7] = 0;
    try testing.expectEqual(Image.Rect{ .x = 4, .y = 0, .width = 4, .height = 4 }, changed(&a, &b, 8));
}
