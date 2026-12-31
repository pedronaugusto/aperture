//! APNG writing: a whole picture at a time, the first the image a program that
//! knows no animation shows, each after it the rectangle that changed. A frame
//! replaces what it covers, or, where every pixel that changed is opaque and it
//! is smaller so, is drawn over it with the others clear.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const pixel = @import("../pixel.zig");
const Image = @import("../Image.zig");
const Frames = @import("../Frames.zig");
const chunks = @import("chunks.zig");
const encode = @import("encode.zig");

pub const FrameError = error{
    OutOfMemory,
    /// A delay past the 65535 seconds a PNG's field holds.
    UnsupportedDelay,
};

pub const FinishError = error{
    WriteFailed,
    /// `finish` before any frame.
    NoFrames,
};

/// An animation, one whole picture after another. Its frames are held in
/// memory, as they will be in the file, until `finish` writes it: how many there
/// are goes before them. The colour type is the format's own.
pub const Encoder = struct {
    gpa: Allocator,
    writer: *Io.Writer,
    shape: encode.Shape,
    loops: encode.Loops,
    /// Private: how each frame is written, and whether both of its forms are
    /// tried.
    target: encode.Target,
    plan: encode.Plan,
    both: bool,
    /// Private: the last picture's rows, one after another.
    shown: []u8,
    /// Private: the chunks beside the pixels, and every frame's.
    described: encode.Described,
    held: Io.Writer.Allocating,
    count: u32 = 0,
    /// Private: the number of the next fcTL or fdAT.
    sequence: u32 = 0,

    /// Nothing is written before `finish`. A palette must outlive the encoder;
    /// `options`' profile, blocks and texts need not. Its `reduce` is of a still
    /// image.
    pub fn init(gpa: Allocator, writer: *Io.Writer, shape: encode.Shape, options: encode.Options) encode.DescribeError!Encoder {
        const size = shape.format.rowBytes(shape.width.raw()).mul(shape.height.raw()) catch return error.OutOfMemory;
        var described: encode.Described = try .init(gpa, shape.format, options);
        errdefer described.deinit();
        const target: encode.Target = .of(shape);
        return .{
            .gpa = gpa,
            .writer = writer,
            .shape = shape,
            .loops = options.loops,
            .target = target,
            .plan = .of(options, target.colour, target.depth),
            .both = shape.format.hasAlpha() and options.mode != .fast,
            .shown = try gpa.alloc(u8, size.raw()),
            .described = described,
            .held = .init(gpa),
        };
    }

    pub fn deinit(e: *Encoder) void {
        e.gpa.free(e.shown);
        e.described.deinit();
        e.held.deinit();
        e.* = undefined;
    }

    /// The next frame: the whole picture, of the shape's size and format, an
    /// indexed one's pixels into the shape's palette, and how long it shows. A
    /// PNG counts in any fraction of a second whose two numbers are at most
    /// 65535; another delay becomes the nearest of those. A call that fails adds
    /// nothing.
    pub fn addFrame(e: *Encoder, image: Image.View, delay: Frames.Delay) FrameError!void {
        aegis.assert.invariant(image.width.eql(e.shape.width) and image.height.eql(e.shape.height) and image.format == e.shape.format, "a frame is a picture of the animation's shape");
        const time = try fraction(delay);
        const rect: Image.Rect = if (e.count > 0) e.changed(image) else .{ .x = 0, .y = 0, .width = image.width.raw(), .height = image.height.raw() };
        const part = image.crop(rect) catch aegis.assert.never("what changed lies within the picture");
        var over = false;
        var stream = try encode.deflatedRows(e.gpa, part, &e.target, e.plan);
        defer e.gpa.free(stream);
        if (e.count > 0 and e.both) if (try e.drawnOver(part, rect)) |other| {
            over = other.len < stream.len;
            e.gpa.free(if (over) stream else other);
            if (over) stream = other;
        };

        const before = e.held.written().len;
        const sequence = e.sequence;
        errdefer {
            e.held.shrinkRetainingCapacity(before);
            e.sequence = sequence;
        }
        e.writeFrame(stream, rect, time, over) catch return error.OutOfMemory;
        for (0..image.height.raw()) |y| @memcpy(e.kept(y), image.row(y));
        e.count += 1;
    }

    /// Write the file.
    pub fn finish(e: *Encoder) FinishError!void {
        if (e.count == 0) return error.NoFrames;
        const writer = e.writer;
        try writer.writeAll(chunks.signature);
        try encode.writeChunk(writer, "IHDR", &encode.headerOf(e.shape.width, e.shape.height, &e.target));
        _ = try e.described.write(writer);
        var control: [8]u8 = undefined;
        std.mem.writeInt(u32, control[0..4], e.count, .big);
        std.mem.writeInt(u32, control[4..8], e.loops.raw(), .big);
        try encode.writeChunk(writer, "acTL", &control);
        if (e.target.colour == .palette) _ = try encode.writePalette(writer, e.target.palette);
        try writer.writeAll(e.held.written());
        try encode.writeChunk(writer, "IEND", "");
    }

    /// Row `y` of the last picture.
    fn kept(e: *const Encoder, y: usize) []u8 {
        const row = e.shape.format.rowBytes(e.shape.width.raw());
        const at = row.mul(y) catch aegis.assert.never("a row starts within the picture");
        return e.shown[at.raw()..][0..row.raw()];
    }

    /// The least rectangle around the pixels that are not the last picture's;
    /// one pixel where all are, as a frame has at least that.
    fn changed(e: *const Encoder, image: Image.View) Image.Rect {
        const each = e.shape.format.bytes();
        var left: usize = std.math.maxInt(usize);
        var right: usize = 0;
        var top: ?usize = null;
        var bottom: usize = 0;
        for (0..image.height.raw()) |y| {
            const old = e.kept(y);
            const new = image.row(y);
            const first = std.mem.findDiff(u8, old, new) orelse continue;
            var last = new.len - 1;
            while (old[last] == new[last]) last -= 1;
            left = @min(left, first / each);
            right = @max(right, last / each + 1);
            top = top orelse y;
            bottom = y + 1;
        }
        const from = top orelse return .{ .x = 0, .y = 0, .width = 1, .height = 1 };
        return .{ .x = @intCast(left), .y = @intCast(from), .width = @intCast(right - left), .height = @intCast(bottom - from) };
    }

    /// `part` with the pixels that are the last picture's clear, compressed, the
    /// caller's to free; null where drawing it would not give `part`, as a pixel
    /// that changed is not opaque, or where every pixel did change.
    fn drawnOver(e: *const Encoder, part: Image.View, rect: Image.Rect) Allocator.Error!?[]u8 {
        const each = part.format.bytes();
        const row_bytes = part.format.rowBytes(part.width.raw());
        const size = row_bytes.mul(part.height.raw()) catch aegis.assert.never("a part of a picture that fits a usize does");
        const pixels = try e.gpa.alloc(u8, size.raw());
        defer e.gpa.free(pixels);
        const drawn: Image.Mutable = .{ .width = part.width, .height = part.height, .format = part.format, .stride = row_bytes, .pixels = pixels };
        var same = false;
        for (0..part.height.raw()) |y| {
            const old = e.kept(rect.y + y)[each * rect.x ..][0..row_bytes.raw()];
            const new = part.row(y);
            const to = drawn.row(y);
            for (0..part.width.raw()) |x| {
                const p = new[each * x ..][0..each];
                if (std.mem.eql(u8, p, old[each * x ..][0..each])) {
                    @memset(to[each * x ..][0..each], 0);
                    same = true;
                } else if (pixel.get(part.format, new, x, null)[3] == 65535) {
                    @memcpy(to[each * x ..][0..each], p);
                } else return null;
            }
        }
        if (!same) return null;
        return try encode.deflatedRows(e.gpa, drawn.view(), &e.target, e.plan);
    }

    fn writeFrame(e: *Encoder, stream: []const u8, rect: Image.Rect, time: [2]u16, over: bool) Io.Writer.Error!void {
        const w = &e.held.writer;
        var control: [26]u8 = undefined;
        std.mem.writeInt(u32, control[0..4], e.next(), .big);
        for ([_]u32{ rect.width, rect.height, rect.x, rect.y }, 0..) |v, i| std.mem.writeInt(u32, control[4 + 4 * i ..][0..4], v, .big);
        for (time, 0..) |v, i| std.mem.writeInt(u16, control[20 + 2 * i ..][0..2], v, .big);
        // Left as it is drawn; in place of what it covers, or over it.
        control[24] = 0;
        control[25] = @intFromBool(over);
        try encode.writeChunk(w, "fcTL", &control);
        var left = stream;
        while (left.len > 0) {
            const data = left[0..@min(left.len, encode.most_idat)];
            left = left[data.len..];
            if (e.count == 0) {
                try encode.writeChunk(w, "IDAT", data);
                continue;
            }
            var number: [4]u8 = undefined;
            std.mem.writeInt(u32, &number, e.next(), .big);
            try encode.writeChunkOf(w, "fdAT", &.{ &number, data });
        }
    }

    fn next(e: *Encoder) u32 {
        defer e.sequence += 1;
        return e.sequence;
    }
};

/// `delay` as two numbers of 16 bits: as it is where it fits so, else the
/// nearest with the most parts to a second.
fn fraction(delay: Frames.Delay) error{UnsupportedDelay}![2]u16 {
    aegis.assert.invariant(delay.den != 0, "a delay is a fraction of a second");
    const shared = std.math.gcd(delay.num, delay.den);
    const num: u64 = delay.num / shared;
    const den: u64 = delay.den / shared;
    const most = std.math.maxInt(u16);
    if (num <= most) return .{ @intCast(num), @intCast(den) };
    if (num > most * den) return error.UnsupportedDelay;
    const parts = most * den / num;
    return .{ @intCast((num * parts + den / 2) / den), @intCast(parts) };
}

test "a delay is kept where it fits, else the nearest that does" {
    const testing = std.testing;
    for ([_]struct { Frames.Delay, [2]u16 }{
        .{ .{ .num = 0, .den = 100 }, .{ 0, 1 } },
        .{ .{ .num = 1, .den = 60 }, .{ 1, 60 } },
        .{ .{ .num = 1, .den = 65535 }, .{ 1, 65535 } },
        .{ .{ .num = 200_000, .den = 1000 }, .{ 200, 1 } },
        .{ .{ .num = 65535, .den = 1 }, .{ 65535, 1 } },
        // 100.001 seconds: 655 parts to one.
        .{ .{ .num = 100_001, .den = 1000 }, .{ 65501, 655 } },
        .{ .{ .num = 65536, .den = 65535 }, .{ 65535, 65534 } },
    }) |c| try testing.expectEqual(c[1], try fraction(c[0]));
    try testing.expectError(error.UnsupportedDelay, fraction(.{ .num = 65536, .den = 1 }));
    try testing.expectError(error.UnsupportedDelay, fraction(.{ .num = std.math.maxInt(u32), .den = 65535 }));
}
