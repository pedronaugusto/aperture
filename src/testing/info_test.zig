//! `info`: what each format's own decoder says, for every file of the corpora and
//! copies of them damaged, and for one of each format through a reader that counts
//! what it is asked for: its pixels are not.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const aperture = @import("../aperture.zig");

/// A file's reader: it steps over what is discarded, and counts what is read.
const Watched = struct {
    file: []const u8,
    at: usize = 0,
    read: usize = 0,
    interface: Io.Reader,

    fn init(file: []const u8, buffer: []u8) Watched {
        return .{ .file = file, .interface = .{ .vtable = &.{ .stream = stream, .discard = discard }, .buffer = buffer, .seek = 0, .end = 0 } };
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *Watched = @alignCast(@fieldParentPtr("interface", r));
        if (self.at == self.file.len) return error.EndOfStream;
        const n = try w.write(limit.sliceConst(self.file[self.at..]));
        self.at += n;
        self.read += n;
        return n;
    }

    fn discard(r: *Io.Reader, limit: Io.Limit) Io.Reader.Error!usize {
        const self: *Watched = @alignCast(@fieldParentPtr("interface", r));
        if (self.at == self.file.len) return error.EndOfStream;
        const n = limit.minInt(self.file.len - self.at);
        self.at += n;
        return n;
    }
};

/// Holds `info` of `file` to what its format's decoder says, where that takes it;
/// whether it does.
fn expectSame(file: []const u8, format: aperture.Format) !bool {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var r: Io.Reader = .fixed(file);
    switch (format) {
        inline else => |f| {
            var d = @field(aperture, @tagName(f)).Decoder.init(testing.allocator, &r, .{}) catch return false;
            defer d.deinit();
            var buffer: [16]u8 = undefined;
            var watched: Watched = .init(file, &buffer);
            try testing.expectEqualDeep(d.info(), try aperture.info(arena.allocator(), &watched.interface, .{ .format = format }));
            return true;
        },
    }
}

const side = 128;

/// Pixels that no format makes small.
fn noise(gpa: std.mem.Allocator, len: usize) ![]u8 {
    const bytes = try gpa.alloc(u8, len);
    var prng: std.Random.DefaultPrng = .init(5);
    prng.random().bytes(bytes);
    return bytes;
}

fn picture(gpa: std.mem.Allocator, format: aperture.PixelFormat, comptime size: u24) !aperture.View {
    const palette: [256][4]u8 = comptime blk: {
        @setEvalBranchQuota(2000);
        var p: [256][4]u8 = undefined;
        for (&p, 0..) |*entry, i| entry.* = .{ i, 255 - i, i / 2, 255 };
        break :blk p;
    };
    const stride = format.rowBytes(size);
    return .{ .width = .literal(size), .height = .literal(size), .format = format, .stride = stride, .pixels = try noise(gpa, (try stride.mul(size)).raw()), .palette = if (format == .indexed8) &palette else null };
}

/// An sRGB profile as far as its header goes.
const profile: [200]u8 = blk: {
    var p: [200]u8 = @splat(7);
    p[0..4].* = .{ 0, 0, 0, 200 };
    p[16..20].* = "RGB ".*;
    p[36..40].* = "acsp".*;
    break :blk p;
};
/// An EXIF block whose orientation is 6.
const block = "II\x2a\x00\x08\x00\x00\x00\x01\x00\x12\x01\x03\x00\x01\x00\x00\x00\x06\x00\x00\x00\x00\x00\x00\x00";
const packet = "<x:xmpmeta xmlns:x='adobe:ns:meta/'/>";

/// A TIFF as readers of streams have it: the directory first, then a profile, then
/// the pixels.
fn directoryFirst(gpa: std.mem.Allocator) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    const w = &out.writer;
    const fields = [_][3]u32{
        .{ 256, 1, side },  .{ 257, 1, side }, .{ 258, 1, 8 },
        .{ 259, 1, 1 },     .{ 262, 1, 1 },    .{ 273, 1, 0 },
        .{ 277, 1, 1 },     .{ 278, 1, side }, .{ 279, 1, side * side },
        .{ 34675, 200, 0 },
    };
    try w.writeAll("II\x2a\x00\x08\x00\x00\x00");
    try w.writeInt(u16, fields.len, .little);
    const after = 8 + 2 + fields.len * 12 + 4;
    for (fields) |f| {
        try w.writeInt(u16, @intCast(f[0]), .little);
        // A long, or bytes of no kind.
        try w.writeInt(u16, if (f[1] == 1) 4 else 7, .little);
        try w.writeInt(u32, f[1], .little);
        try w.writeInt(u32, switch (f[0]) {
            273 => after + 200,
            34675 => after,
            else => f[2],
        }, .little);
    }
    try w.writeInt(u32, 0, .little);
    try w.writeAll(&profile);
    try w.writeAll(try noise(gpa, side * side));
    return out.written();
}

fn write(gpa: std.mem.Allocator, w: *Io.Writer, format: aperture.Format) !void {
    const rgb = try picture(gpa, .rgb8, side);
    const light: aperture.FloatImage.View = blk: {
        var image: aperture.FloatImage = try .alloc(gpa, .rgba32f, rgb.width, rgb.height);
        var prng: std.Random.DefaultPrng = .init(9);
        for (std.mem.bytesAsSlice(f32, image.pixels)) |*sample| sample.* = prng.random().float(f32);
        break :blk image.view();
    };
    switch (format) {
        .png => try aperture.png.encode(gpa, w, rgb, .{ .icc = &profile, .exif = block, .xmp = packet, .text = &.{.{ .keyword = "Title", .text = "noise" }} }),
        .jpeg => try aperture.jpeg.encode(gpa, w, rgb, .{ .quality = 95, .icc = &profile, .exif = block, .xmp = packet }),
        .gif => try aperture.gif.encode(gpa, w, try picture(gpa, .indexed8, side), .{}),
        .webp => try aperture.webp.encode(gpa, w, rgb, .{ .icc = &profile, .exif = block, .xmp = packet }),
        .qoi => try aperture.qoi.encode(w, rgb, .{}),
        .pnm => try aperture.pnm.encode(w, rgb),
        .tga => try aperture.tga.encode(w, rgb, .{}),
        .bmp => try aperture.bmp.encode(w, rgb, .{}),
        // The largest second.
        .ico => try aperture.ico.encode(gpa, w, &.{ try picture(gpa, .rgba8, 64), try picture(gpa, .rgba8, side), try picture(gpa, .rgba8, 32) }),
        .hdr => try aperture.hdr.encode(gpa, w, light, .{}),
        .exr => try aperture.exr.encode(gpa, w, light, .{}),
        .tiff => try w.writeAll(try directoryFirst(gpa)),
    }
}

test "every format says what its decoder does, and its pixels are not read" {
    for (std.enums.values(aperture.Format)) |format| {
        errdefer std.debug.print("{t}\n", .{format});
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var file: Io.Writer.Allocating = .init(arena.allocator());
        try write(arena.allocator(), &file.writer, format);
        try testing.expect(file.written().len > side * side);
        try testing.expect(try expectSame(file.written(), format));
        var buffer: [16]u8 = undefined;
        var watched: Watched = .init(file.written(), &buffer);
        const about = try aperture.info(arena.allocator(), &watched.interface, .{ .format = if (format == .tga) .tga else null });
        try testing.expectEqual(format, about.format);
        try testing.expectEqual(side, about.width.raw());
        // Its tables, its metadata and the reader's buffer, and of a TIFF what it
        // reads at once.
        const most: usize = if (format == .tiff) 5000 else 1500;
        try testing.expect(watched.read < most);
        switch (format) {
            .png, .jpeg, .webp => {
                try testing.expectEqualStrings(&profile, about.icc.?);
                try testing.expectEqualStrings(block, about.exif.?);
                try testing.expectEqualStrings(packet, about.xmp.?);
                try testing.expectEqual(aperture.Orientation.rotate_90, about.orientation);
            },
            .tiff => try testing.expectEqualStrings(&profile, about.icc.?),
            else => {},
        }
        // Damaged in its headers, it is what its decoder makes of it still.
        var prng: std.Random.DefaultPrng = .init(3);
        for (0..60) |_| {
            const byte = &file.written()[prng.random().uintLessThan(usize, 400)];
            const was = byte.*;
            defer byte.* = was;
            byte.* = prng.random().int(u8);
            _ = try expectSame(file.written(), format);
        }
    }
}

test "an animation's frames are counted with none of them read, and what stands after them is" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var file: Io.Writer.Allocating = .init(gpa);
    var e: aperture.webp.Encoder = try .init(gpa, &file.writer, .{ .width = .literal(side), .height = .literal(side) }, .{ .exif = block, .xmp = packet });
    defer e.deinit();
    const first = try picture(gpa, .rgb8, side);
    var second = first;
    const turned = try gpa.dupe(u8, first.pixels);
    for (turned) |*b| b.* = ~b.*;
    second.pixels = turned;
    for ([_]aperture.View{ first, second, first }) |frame| try e.addFrame(frame, .{ .num = 40, .den = 1000 });
    try e.finish();
    try testing.expect(try expectSame(file.written(), .webp));
    var buffer: [16]u8 = undefined;
    var watched: Watched = .init(file.written(), &buffer);
    const about = try aperture.info(gpa, &watched.interface, .{});
    try testing.expectEqual(@as(?u32, 3), about.frames);
    try testing.expectEqualStrings(packet, about.xmp.?);
    try testing.expect(watched.read < 500 and file.written().len > side * side);
    // They are held to the limit the decoder holds them to.
    var r: Io.Reader = .fixed(file.written());
    try testing.expectError(error.TooLarge, aperture.info(gpa, &r, .{ .limits = .{ .frames = .fromRaw(2) } }));
}

test "every file of the corpora, and copies of them damaged, is described as its decoder does" {
    var prng: std.Random.DefaultPrng = .init(27);
    const random = prng.random();
    var taken: usize = 0;
    inline for (.{ "pngsuite", "gif", "jpeg", "webp", "light", "tiff" }) |name| {
        const corpus = @embedFile(name ++ ".corpus");
        var body: []const u8 = corpus[std.mem.find(u8, corpus, "\n\n").? + 2 ..];
        while (body.len > 0) {
            var fields: [3][]const u8 = undefined;
            for (&fields) |*f| {
                const n = std.mem.readInt(u32, body[0..4], .little);
                f.* = body[4..][0..n];
                body = body[4 + n ..];
            }
            errdefer std.debug.print("{s}\n", .{fields[0]});
            const format = aperture.detect(fields[1]) orelse continue;
            taken += @intFromBool(try expectSame(fields[1], format));
            const copy = try testing.allocator.dupe(u8, fields[1]);
            defer testing.allocator.free(copy);
            for (0..12) |i| {
                // Its headers most of all, which stand at either end.
                const near = @min(copy.len, 160);
                const at = switch (i % 3) {
                    0 => random.uintLessThan(usize, near),
                    1 => copy.len - 1 - random.uintLessThan(usize, near),
                    else => random.uintLessThan(usize, copy.len),
                };
                const was = copy[at];
                defer copy[at] = was;
                copy[at] = random.int(u8);
                _ = try expectSame(if (i % 4 == 3) copy[0..random.uintLessThan(usize, copy.len)] else copy, format);
            }
        }
    }
    try testing.expect(taken > 500);
}

test "a length or a place the file does not have takes no memory" {
    var small: [16 << 10]u8 = undefined;
    for ([_][]const u8{
        // An EXIF chunk of 512 MiB before the image; a directory two GiB on.
        "RIFF\x00\x00\x00\x30WEBPVP8X\x0a\x00\x00\x00\x08\x00\x00\x00\x00\x00\x00\x00\x00\x00EXIF\x00\x00\x00\x20II",
        "II\x2a\x00\x00\x00\x00\x20" ++ "no directory",
    }) |file| {
        var fixed: std.heap.FixedBufferAllocator = .init(&small);
        var diagnostic: aperture.Diagnostic = .{};
        var r: Io.Reader = .fixed(file);
        try testing.expectError(error.Truncated, aperture.info(fixed.allocator(), &r, .{ .diagnostic = &diagnostic }));
    }
}

test "what is held is held to the limit, and every allocation may be refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]aperture.Format{ .png, .jpeg, .webp, .ico, .tiff }) |format| {
        errdefer std.debug.print("{t}\n", .{format});
        var file: Io.Writer.Allocating = .init(arena.allocator());
        try write(arena.allocator(), &file.writer, format);
        var r: Io.Reader = .fixed(file.written());
        try testing.expectError(error.TooLarge, aperture.info(arena.allocator(), &r, .{ .limits = .{ .memory = .fromRaw(40) } }));
        try testing.checkAllAllocationFailures(testing.allocator, struct {
            fn run(gpa: std.mem.Allocator, bytes: []const u8) !void {
                var own: std.heap.ArenaAllocator = .init(gpa);
                defer own.deinit();
                var from: Io.Reader = .fixed(bytes);
                _ = try aperture.info(own.allocator(), &from, .{});
            }
        }.run, .{file.written()});
    }
}
