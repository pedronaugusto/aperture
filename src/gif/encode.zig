//! GIF encoding, GIF89a, a still image or an animation given a whole picture
//! at a time. A frame is written as what changed since the one before it: the
//! rectangle around the changes, the pixels in it that did not change left
//! clear, so that what is under them shows. A pixel of a GIF is clear or
//! opaque, and a frame has at most 256 colours, the clear one among them: a
//! picture of more is quantized.
//!
//! Drawing cannot make a drawn pixel clear again, only the disposal of the
//! frame that drew it, which is written before that frame's pixels. So the
//! encoder holds each frame until it has seen the next.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const warp = @import("warp");
const pixel = @import("../pixel.zig");
const quantize = @import("../quantize.zig");
const Image = @import("../Image.zig");
const Frames = @import("../Frames.zig");

pub const Options = struct {
    /// Times an animation plays, 0 for ever, as `Info.loops` gives them.
    loops: Loops = .literal(0),
    /// The most colours of a frame, its clear one included.
    colours: aegis.int.Ranged(u16, 2, 256) = .literal(256),
    /// Floyd-Steinberg error diffusion, for a frame of more colours than
    /// `colours`.
    dither: bool = false,
};

/// Times an animation plays: 0 for ever, else at most the 65535 repeats a GIF
/// counts and the first time.
pub const Loops = aegis.int.Ranged(u32, 0, 1 << 16);

/// What writing a frame's bytes can fail with.
pub const WriteError = error{ OutOfMemory, WriteFailed };

pub const Error = WriteError || error{
    /// A side past the 65535 pixels a GIF's fields hold.
    TooLarge,
};

pub const FrameError = WriteError || error{
    /// A delay past the 65535 hundredths of a second a GIF's field holds.
    UnsupportedDelay,
};

pub const FinishError = WriteError || error{
    /// `finish` before any frame.
    NoFrames,
};

/// The size of an animation, its frames' too.
pub const Size = struct { width: Image.Dimension, height: Image.Dimension };

/// Write `image` as a GIF of one frame.
pub fn encode(gpa: Allocator, writer: *Io.Writer, image: Image.View, options: Options) Error!void {
    var e: Encoder = try .init(gpa, writer, .{ .width = image.width, .height = image.height }, options);
    defer e.deinit();
    e.addFrame(image, .{ .num = 0, .den = 100 }) catch |err| return switch (err) {
        error.UnsupportedDelay => aegis.assert.never("no delay fits a GIF's field"),
        error.OutOfMemory, error.WriteFailed => |failed| failed,
    };
    e.finish() catch |err| return switch (err) {
        error.NoFrames => aegis.assert.never("a frame was added"),
        error.OutOfMemory, error.WriteFailed => |failed| failed,
    };
}

/// An animation, one whole picture after another. A call that fails leaves a
/// part of a file: end the encoder there.
pub const Encoder = struct {
    gpa: Allocator,
    writer: *Io.Writer,
    size: Size,
    options: Options,
    /// Private: three pictures in 8-bit RGBA, each pixel opaque or all zero:
    /// what the canvas shows before the frame held, that frame, and the one
    /// that comes in.
    canvas: []u8,
    shown: []u8,
    held: []u8,
    next: []u8,
    /// Private: the held frame's delay, in hundredths of a second; null before
    /// the first.
    delay: ?u16 = null,
    /// Private: the time from the start to the end of the last frame added,
    /// in hundredths of a second with 32 bits of fraction, and the whole
    /// hundredths given to the frames so far.
    time: u128 = 0,
    told: u128 = 0,
    /// Private: frames written.
    written: u32 = 0,
    /// Private: the global palette, which is the first frame's.
    global: [256][4]u8 = undefined,
    global_len: usize = 0,
    /// Private: an image's pixels on their way into blocks.
    lzw: *warp.lzw.Compress,

    pub fn init(gpa: Allocator, writer: *Io.Writer, size: Size, options: Options) Error!Encoder {
        if (size.width.widen(u32) > std.math.maxInt(u16) or size.height.widen(u32) > std.math.maxInt(u16)) return error.TooLarge;
        const one = pixel.PixelFormat.rgba8.rowBytes(size.width.raw()).mul(size.height.raw()) catch return error.OutOfMemory;
        const all = one.mul(3) catch return error.OutOfMemory;
        const canvas = try gpa.alloc(u8, all.raw());
        errdefer gpa.free(canvas);
        @memset(canvas, 0);
        const n = one.raw();
        return .{
            .gpa = gpa,
            .writer = writer,
            .size = size,
            .options = options,
            .canvas = canvas,
            .shown = canvas[0..n],
            .held = canvas[n..][0..n],
            .next = canvas[n..][n..],
            .lzw = try gpa.create(warp.lzw.Compress),
        };
    }

    /// The next frame: the whole picture, the animation's size, in any
    /// format, and how long it shows. A pixel of less than half of alpha is
    /// clear, any other opaque. A GIF counts hundredths of a second: a frame
    /// ends at the hundredth nearest its time, so an animation of many short
    /// frames keeps its length. Most viewers show a frame of less than two
    /// hundredths for ten.
    pub fn addFrame(e: *Encoder, image: Image.View, delay: Frames.Delay) FrameError!void {
        aegis.assert.invariant(image.width.eql(e.size.width) and image.height.eql(e.size.height), "a frame is a picture of the animation's size");
        aegis.assert.invariant(delay.den != 0, "a delay is a fraction of a second");
        const length = ((@as(u128, delay.num) * 100) << 32) / delay.den;
        const time = e.time + length;
        const ends = (time + (1 << 31)) >> 32;
        const hundredths = std.math.cast(u16, ends - e.told) orelse return error.UnsupportedDelay;

        const into = e.picture(e.next);
        for (0..image.height.raw()) |y| {
            const row = image.row(y);
            const kept = into.row(y);
            for (0..image.width.raw()) |x| kept[x * 4 ..][0..4].* = quantize.Alpha.of(.opaque_or_clear, pixel.narrowed(pixel.get(image.format, row, x, image.palette)));
        }
        if (e.delay) |held| try e.writeHeld(held, e.picture(e.next).view());
        std.mem.swap([]u8, &e.held, &e.next);
        e.delay = hundredths;
        e.time = time;
        e.told = ends;
    }

    /// Write the last frame and the end of the file.
    pub fn finish(e: *Encoder) FinishError!void {
        try e.writeHeld(e.delay orelse return error.NoFrames, null);
        e.delay = null;
        try e.out(&.{0x3B});
    }

    pub fn deinit(e: *Encoder) void {
        e.gpa.free(e.canvas);
        e.gpa.destroy(e.lzw);
        e.* = undefined;
    }

    fn picture(e: *const Encoder, pixels: []u8) Image.Mutable {
        return .{ .width = e.size.width, .height = e.size.height, .format = .rgba8, .stride = pixel.PixelFormat.rgba8.rowBytes(e.size.width.raw()), .pixels = pixels };
    }

    /// Write the held frame, which `next` follows, and leave `shown` as the
    /// canvas is after it.
    fn writeHeld(e: *Encoder, delay: u16, next: ?Image.View) WriteError!void {
        const shown = e.picture(e.shown);
        const held = e.picture(e.held);
        // What the next frame wants clear goes with this one's disposal.
        const vanishing: ?Image.Rect = if (next) |n| bounds(held.view(), n, vanishes) else null;
        const rect = place: {
            // Whole, the first frame, whose size some viewers take the
            // animation's to be.
            if (e.written == 0) break :place Image.Rect{ .x = 0, .y = 0, .width = e.size.width.raw(), .height = e.size.height.raw() };
            const drawn = bounds(shown.view(), held.view(), differs);
            // A frame that changes nothing still takes its time.
            break :place around(drawn, vanishing) orelse Image.Rect{ .x = 0, .y = 0, .width = 1, .height = 1 };
        };
        var indexed = try e.indices(part(shown, rect).view(), part(held, rect).view());
        defer indexed.deinit();
        if (e.written == 0) try e.header(indexed.palette.?);
        try e.writeImage(&indexed, rect, delay, vanishing != null);
        e.written +|= 1;

        std.mem.swap([]u8, &e.shown, &e.held);
        if (vanishing != null) {
            const cleared = part(e.picture(e.shown), rect);
            for (0..rect.height) |y| @memset(cleared.row(y), 0);
        }
    }

    /// The pixels to draw over `shown` for `held`, as a palette's indices:
    /// those that differ and the others clear, or every one, where that keeps
    /// colours the clear entry would take the place of.
    fn indices(e: *Encoder, shown: Image.View, held: Image.View) WriteError!Image {
        const stride = pixel.PixelFormat.rgba8.rowBytes(held.width.raw());
        const size = stride.mul(held.height.raw()) catch aegis.assert.never("a part of a picture that fits a usize does");
        const pixels = try e.gpa.alloc(u8, size.raw());
        defer e.gpa.free(pixels);
        const changed: Image.Mutable = .{ .width = held.width, .height = held.height, .format = .rgba8, .stride = stride, .pixels = pixels };
        for (0..held.height.raw()) |y| {
            const under = shown.row(y);
            const over = held.row(y);
            const row = changed.row(y);
            for (0..held.width.raw()) |x| {
                const c = over[x * 4 ..][0..4].*;
                row[x * 4 ..][0..4].* = if (std.mem.eql(u8, &c, under[x * 4 ..][0..4])) @splat(0) else c;
            }
        }
        const most = e.options.colours.raw();
        const whole = !try quantize.holds(e.gpa, changed.view(), .opaque_or_clear, most) and
            try quantize.holds(e.gpa, held, .opaque_or_clear, most) and !anyClear(held);
        return quantize.quantize(e.gpa, if (whole) held else changed.view(), .{ .colours = e.options.colours, .dither = e.options.dither, .alpha = .opaque_or_clear });
    }

    /// The header, the screen, the first frame's palette as the global one,
    /// and how often the animation plays.
    fn header(e: *Encoder, palette: []const [4]u8) WriteError!void {
        @memcpy(e.global[0..palette.len], palette);
        e.global_len = palette.len;
        var screen: [13]u8 = "GIF89a".* ++ @as([7]u8, @splat(0));
        std.mem.writeInt(u16, screen[6..8], @intCast(e.size.width.raw()), .little);
        std.mem.writeInt(u16, screen[8..10], @intCast(e.size.height.raw()), .little);
        // A global table, its colours of 8 bits.
        screen[10] = 0x80 | 0x70 | @as(u8, tableBits(palette.len) - 1);
        try e.out(&screen);
        try e.table(palette);
        const plays = e.options.loops.widen(u32);
        if (plays == 1) return;
        const repeats: u16 = if (plays == 0) 0 else @intCast(plays - 1);
        var loop = "\x21\xFF\x0BNETSCAPE2.0\x03\x01\x00\x00\x00".*;
        std.mem.writeInt(u16, loop[16..18], repeats, .little);
        try e.out(&loop);
    }

    /// A colour table, black past the palette's end.
    fn table(e: *Encoder, palette: []const [4]u8) WriteError!void {
        var rgb: [3 * 256]u8 = @splat(0);
        for (palette, 0..) |c, i| rgb[3 * i ..][0..3].* = c[0..3].*;
        try e.out(rgb[0 .. @as(usize, 3) << tableBits(palette.len)]);
    }

    fn writeImage(e: *Encoder, image: *Image, rect: Image.Rect, delay: u16, clears: bool) WriteError!void {
        const palette = image.palette.?;
        const clear = clearOf(palette);
        const entries: Entries = e.fromGlobal(image) orelse .{ .bits = tableBits(palette.len), .clear = clear, .local = true };
        // Its transparent index, or none; what becomes of it: 1 to stay, 2 to
        // be cleared.
        const disposal: u8 = if (clears) 2 else 1;
        try e.out(&.{ 0x21, 0xF9, 4, (disposal << 2) | @intFromBool(entries.clear != null), @truncate(delay), @truncate(delay >> 8), entries.clear orelse 0, 0 });
        var descriptor: [10]u8 = undefined;
        descriptor[0] = 0x2C;
        for ([_]u32{ rect.x, rect.y, rect.width, rect.height }, 0..) |v, i| std.mem.writeInt(u16, descriptor[1 + 2 * i ..][0..2], @intCast(v), .little);
        descriptor[9] = if (entries.local) 0x80 | @as(u8, entries.bits - 1) else 0;
        try e.out(&descriptor);
        if (entries.local) try e.table(palette);
        try e.data(image.view(), entries.bits);
    }

    /// The table an image's indices are into, the bits of one, and which is
    /// clear.
    const Entries = struct { bits: u4, clear: ?u8, local: bool };

    /// `image`'s indices made the global palette's, where that has every
    /// colour of it and an index left over for the clear pixels; else null,
    /// and nothing is changed.
    fn fromGlobal(e: *const Encoder, image: *Image) ?Entries {
        const palette = image.palette.?;
        const global = e.global[0..e.global_len];
        const bits = tableBits(global.len);
        var to: [256]u8 = undefined;
        var used: std.bit_set.Static(256) = .empty;
        const clear = clearOf(palette);
        for (palette, 0..) |c, i| {
            if (clear) |c_at| if (c_at == i) continue;
            to[i] = for (global, 0..) |g, j| {
                if (std.mem.eql(u8, &g, &c)) break @intCast(j);
            } else return null;
            used.set(to[i]);
        }
        var clear_to: ?u8 = null;
        if (clear) |i| {
            clear_to = for (0..@as(usize, 1) << bits) |j| {
                if (!used.isSet(j)) break @intCast(j);
            } else return null;
            to[i] = clear_to.?;
        }
        for (image.pixels) |*p| p.* = to[p.*];
        return .{ .bits = bits, .clear = clear_to, .local = false };
    }

    /// The pixels through LZW, in blocks of at most 255 bytes.
    fn data(e: *Encoder, image: Image.View, bits: u4) WriteError!void {
        // GIF has no literals of one bit.
        const literal = @max(bits, 2);
        try e.out(&.{literal});
        e.lzw.* = warp.lzw.Compress.init(.{ .literal_width = literal }) catch aegis.assert.never("2 to 8 bits are a literal's");
        var block: Block = .{ .writer = e.writer };
        for (0..image.height.raw()) |y| {
            var row = image.row(y);
            while (row.len > 0) {
                const step = e.lzw.write(row, block.room()) catch aegis.assert.never("an index is within its table, and the stream open");
                row = row[step.in_len..];
                try block.took(step.out_len);
            }
        }
        while (true) {
            const drain = e.lzw.finish(block.room()) catch aegis.assert.never("the stream took every pixel");
            try block.took(drain.out_len);
            if (drain.done) break;
        }
        try block.end();
    }

    fn out(e: *Encoder, bytes: []const u8) WriteError!void {
        e.writer.writeAll(bytes) catch return error.WriteFailed;
    }
};

/// A data block being filled.
const Block = struct {
    writer: *Io.Writer,
    bytes: [255]u8 = undefined,
    len: u8 = 0,

    fn room(b: *Block) []u8 {
        return b.bytes[b.len..];
    }

    /// `n` bytes were put in `room`; a block that is full is written.
    fn took(b: *Block, n: usize) error{WriteFailed}!void {
        b.len += @intCast(n);
        if (b.len == b.bytes.len) try b.write();
    }

    fn write(b: *Block) error{WriteFailed}!void {
        b.writer.writeByte(b.len) catch return error.WriteFailed;
        b.writer.writeAll(b.bytes[0..b.len]) catch return error.WriteFailed;
        b.len = 0;
    }

    /// What is left, and the empty block that ends an image.
    fn end(b: *Block) error{WriteFailed}!void {
        if (b.len > 0) try b.write();
        try b.write();
    }
};

/// The bits that index a table of at least `n` entries: a GIF's tables have 2
/// to 256.
fn tableBits(n: usize) u4 {
    return @intCast(@max(1, std.math.log2_int_ceil(usize, n)));
}

/// The clear entry of a palette, the last where there is one.
fn clearOf(palette: []const [4]u8) ?u8 {
    return if (palette[palette.len - 1][3] == 0) @intCast(palette.len - 1) else null;
}

fn anyClear(image: Image.View) bool {
    for (0..image.height.raw()) |y| {
        const row = image.row(y);
        for (0..image.width.raw()) |x| if (row[x * 4 + 3] == 0) return true;
    }
    return false;
}

fn part(image: Image.Mutable, rect: Image.Rect) Image.Mutable {
    return image.crop(rect) catch aegis.assert.never("a frame's rectangle lies within its picture");
}

fn differs(a: [4]u8, b: [4]u8) bool {
    return !std.mem.eql(u8, &a, &b);
}

/// Whether a pixel drawn is to be clear.
fn vanishes(a: [4]u8, b: [4]u8) bool {
    return a[3] != 0 and b[3] == 0;
}

/// The least rectangle around the pixels of two pictures that `found` holds
/// of; null where it holds of none.
fn bounds(a: Image.View, b: Image.View, comptime found: fn ([4]u8, [4]u8) bool) ?Image.Rect {
    var rect: ?Image.Rect = null;
    for (0..a.height.raw()) |y| {
        const ra = a.row(y);
        const rb = b.row(y);
        const w = a.width.widen(usize);
        const first = for (0..w) |x| {
            if (found(ra[x * 4 ..][0..4].*, rb[x * 4 ..][0..4].*)) break x;
        } else continue;
        var last = w - 1;
        while (!found(ra[last * 4 ..][0..4].*, rb[last * 4 ..][0..4].*)) last -= 1;
        rect = around(rect, .{ .x = @intCast(first), .y = @intCast(y), .width = @intCast(last - first + 1), .height = 1 });
    }
    return rect;
}

/// The least rectangle around both.
fn around(a: ?Image.Rect, b: ?Image.Rect) ?Image.Rect {
    const p = a orelse return b;
    const q = b orelse return a;
    const x = @min(p.x, q.x);
    const y = @min(p.y, q.y);
    return .{ .x = x, .y = y, .width = @max(p.x + p.width, q.x + q.width) - x, .height = @max(p.y + p.height, q.y + q.height) - y };
}

test "tables of 2 to 256 entries, and the rectangle around two" {
    const testing = std.testing;
    for ([_]struct { usize, u4 }{ .{ 1, 1 }, .{ 2, 1 }, .{ 3, 2 }, .{ 4, 2 }, .{ 5, 3 }, .{ 128, 7 }, .{ 129, 8 }, .{ 256, 8 } }) |c| try testing.expectEqual(c[1], tableBits(c[0]));
    const a: Image.Rect = .{ .x = 2, .y = 5, .width = 3, .height = 1 };
    try testing.expectEqual(a, around(a, null).?);
    try testing.expectEqual(a, around(null, a).?);
    try testing.expectEqual(Image.Rect{ .x = 1, .y = 5, .width = 4, .height = 4 }, around(a, .{ .x = 1, .y = 8, .width = 1, .height = 1 }).?);
}
