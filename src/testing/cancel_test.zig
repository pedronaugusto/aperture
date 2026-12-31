//! A decode stops at a cancel: every cancel point a format's decode meets,
//! canceled in turn, returns `error.Canceled` with everything it allocated
//! freed (the testing allocator checks), and the decode with no cancel ends.

const std = @import("std");
const testing = std.testing;
const aperture = @import("../aperture.zig");
const shakedown = @import("shakedown");
const warp = @import("warp");

/// An `Io` whose `after`th cancel check, and every one after, is a cancel.
const Cancel = struct {
    calls: usize = 0,
    after: usize,
    recanceled: usize = 0,

    fn checkCancel(ctx: ?*anyopaque) std.Io.Cancelable!void {
        const self: *Cancel = @ptrCast(@alignCast(ctx.?)); // safe: Layer pairs this callback with Cancel state
        self.calls += 1;
        if (self.calls >= self.after) return error.Canceled;
    }

    fn recancel(ctx: ?*anyopaque) void {
        const self: *Cancel = @ptrCast(@alignCast(ctx.?)); // safe: Layer pairs this callback with Cancel state
        self.recanceled += 1;
    }
};
const Layer = shakedown.Layer(Cancel, .{ .checkCancel = Cancel.checkCancel, .recancel = Cancel.recancel });

/// The file a corpus (name, file, verdict records after its header) holds under `name`.
fn record(corpus: []const u8, name: []const u8) []const u8 {
    var body = corpus[std.mem.find(u8, corpus, "\n\n").? + 2 ..];
    while (body.len > 0) {
        var fields: [3][]const u8 = undefined;
        for (&fields) |*f| {
            const n = std.mem.readInt(u32, body[0..4], .little);
            f.* = body[4..][0..n];
            body = body[4 + n ..];
        }
        if (std.mem.eql(u8, fields[0], name)) return fields[1];
    }
    std.debug.panic("no record {s} in the corpus", .{name});
}

/// Cancels `file`'s decode at its first cancel point, then its second, and on
/// until a decode ends; the cancel points it met.
fn everyCancel(file: []const u8) !usize {
    var layer: Layer = .init(testing.io, .{ .after = 1 });
    var after: usize = 1;
    while (after < 100_000) : (after += 1) {
        layer.state = .{ .after = after };
        var r: std.Io.Reader = .fixed(file);
        if (aperture.decode(testing.allocator, layer.io(), &r, .rgba8, .{})) |image| {
            var done = image;
            done.deinit();
            return after - 1;
        } else |err| try testing.expectEqual(error.Canceled, err);
    }
    return error.TestUnexpectedResult;
}

test "a plain format's decode is cancelable midway, once per 64 rows" {
    // 130 rows: before the first, the 65th and the 129th.
    const rows: [130 * 3]u8 = @splat(5);
    const image: aperture.View = .{ .width = .literal(1), .height = .literal(130), .format = .rgb8, .stride = .fromRaw(3), .pixels = &rows };
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    try aperture.qoi.encode(&file.writer, image, .{});
    try testing.expectEqual(@as(usize, 3), try everyCancel(file.written()));
}

test "an icon's bitmap is cancelable midway: as it is read, looked through for alpha, and masked" {
    // One by 130 in 32 bits, all zero, and its mask: 40 bytes and 260 rows of
    // four are 0x438. Its header's height is both's, 0x104.
    const file = "\x00\x00\x01\x00\x01\x00" ++ "\x01\x82\x00\x00\x01\x00\x20\x00\x38\x04\x00\x00\x16\x00\x00\x00" ++
        "\x28\x00\x00\x00\x01\x00\x00\x00\x04\x01\x00\x00\x01\x00\x20\x00" ++ @as([24 + 260 * 4]u8, @splat(0));
    try testing.expectEqual(@as(usize, 9), try everyCancel(file));
}

test "every cancel point of each format's decode returns Canceled, with nothing it allocated kept" {
    const cases = [_]struct { corpus: []const u8, name: []const u8 }{
        // Adam7: the whole image inflated a band at a time, then its passes' rows.
        .{ .corpus = @embedFile("pngsuite.corpus"), .name = "basi6a16" },
        .{ .corpus = @embedFile("jpeg.corpus"), .name = "testorig-422-baseline-q100" },
        .{ .corpus = @embedFile("gif.corpus"), .name = "hat" },
        // Lossless (VP8L's pixels) and lossy (VP8's macroblock rows).
        .{ .corpus = @embedFile("webp.corpus"), .name = "lossless_color_transform" },
        .{ .corpus = @embedFile("webp.corpus"), .name = "vp80-00-comprehensive-008" },
        // A tile at a time.
        .{ .corpus = @embedFile("tiff.corpus"), .name = "rgb 8 -c zip:2 -t -w 16 -l 16" },
    };
    for (cases) |case| {
        const points = try everyCancel(record(case.corpus, case.name));
        // More than the one before any pixel: the decode is cancelable midway.
        if (points < 2) {
            std.debug.print("{s}: {d} cancel points\n", .{ case.name, points });
            return error.TestUnexpectedResult;
        }
    }
}

test "webp: decode canceled part way gives the image when called again" {
    for ([_][]const u8{ "lossless_color_transform", "vp80-00-comprehensive-008", "anim-mux-0-27x27-6" }) |name| {
        const file = record(@embedFile("webp.corpus"), name);
        var whole_reader: std.Io.Reader = .fixed(file);
        var whole = try aperture.decode(testing.allocator, testing.io, &whole_reader, .rgba8, .{});
        defer whole.deinit();
        var r: std.Io.Reader = .fixed(file);
        var d = try aperture.webp.Decoder.init(testing.allocator, &r, .{});
        defer d.deinit();
        // One decoder through the first few cancel points: none leaves a mark on the next call.
        var layer: Layer = .init(testing.io, .{ .after = 1 });
        for (1..5) |after| {
            layer.state = .{ .after = after };
            if (d.decode(layer.io(), .rgba8)) |uncanceled| {
                var done = uncanceled;
                done.deinit();
                try testing.expect(after > 1);
            } else |err| try testing.expectEqual(error.Canceled, err);
            var image = try d.decode(testing.io, .rgba8);
            defer image.deinit();
            try testing.expectEqualSlices(u8, whole.pixels, image.pixels);
        }
    }
}

/// An image's canvas for `nextFrame`, RGBA8, allocated.
fn canvasOf(info: aperture.Info) !aperture.Image {
    const stride = aperture.PixelFormat.rgba8.rowBytes(info.width.raw());
    return .{ .gpa = testing.allocator, .width = info.width, .height = info.height, .format = .rgba8, .stride = stride, .pixels = try testing.allocator.alloc(u8, (try stride.mul(info.height.raw())).raw()) };
}

/// Cancels the animation's second frame at each of its cancel points: the
/// call is `error.Canceled`, and so is every one after it, so no frame is
/// passed over and none drawn over one half drawn.
fn everyFrameCancel(comptime Decoder: type, file: []const u8) !void {
    var layer: Layer = .init(testing.io, .{ .after = 1 });
    var after: usize = 1;
    while (after < 100_000) : (after += 1) {
        var r: std.Io.Reader = .fixed(file);
        var d = try Decoder.init(testing.allocator, &r, .{});
        defer d.deinit();
        var canvas = try canvasOf(d.info());
        defer canvas.deinit();
        _ = (try d.nextFrame(testing.io, canvas.mutable())).?;
        layer.state = .{ .after = after };
        if (d.nextFrame(layer.io(), canvas.mutable())) |second| {
            try testing.expect(second != null);
            break;
        } else |err| try testing.expectEqual(error.Canceled, err);
        try testing.expectError(error.Canceled, d.nextFrame(testing.io, canvas.mutable()));
    } else return error.TestUnexpectedResult;
    try testing.expect(after > 2);
}

test "webp: a frame canceled at any point is canceled for good" {
    try everyFrameCancel(aperture.webp.Decoder, record(@embedFile("webp.corpus"), "anim-mux-0-27x27-6"));
}

test "gif: a frame canceled at any point is canceled for good" {
    try everyFrameCancel(aperture.gif.Decoder, record(@embedFile("gif.corpus"), "animated-red-blue"));
}

test "jpeg: samples canceled at any point gives the same error when called again" {
    const file = record(@embedFile("jpeg.corpus"), "testorig-422-baseline-q100");
    var layer: Layer = .init(testing.io, .{ .after = 1 });
    var after: usize = 1;
    while (after < 100_000) : (after += 1) {
        layer.state = .{ .after = after };
        var r: std.Io.Reader = .fixed(file);
        var d = try aperture.jpeg.Decoder.init(testing.allocator, &r, .{});
        defer d.deinit();
        if (d.samples(layer.io())) |first| {
            // Read whole: the same samples again.
            const again = try d.samples(testing.io);
            try testing.expectEqual(first.data.ptr, again.data.ptr);
            break;
        } else |err| try testing.expectEqual(error.Canceled, err);
        try testing.expectError(error.Canceled, d.samples(testing.io));
        try testing.expectError(error.Canceled, d.decode(testing.io, .rgb8));
    } else return error.TestUnexpectedResult;
    try testing.expect(after > 2);
}

test "jpeg: a turn canceled at any point writes nothing" {
    const file = record(@embedFile("jpeg.corpus"), "testorig-422-baseline-q100");
    var layer: Layer = .init(testing.io, .{ .after = 1 });
    var after: usize = 1;
    while (after < 100_000) : (after += 1) {
        layer.state = .{ .after = after };
        var r: std.Io.Reader = .fixed(file);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        if (aperture.jpeg.transform(testing.allocator, layer.io(), &r, &out.writer, .{})) |_| break else |err| try testing.expectEqual(error.Canceled, err);
        try testing.expectEqual(@as(usize, 0), out.written().len);
    } else return error.TestUnexpectedResult;
    // As the scan is read, and as the blocks are moved.
    try testing.expect(after > 4);
}

test "readRows stops at a cancel between bands of rows, and goes on after one" {
    const file = record(@embedFile("pngsuite.corpus"), "basn6a16");
    var r: std.Io.Reader = .fixed(file);
    var d = try aperture.png.Decoder.init(testing.allocator, &r, .{});
    defer d.deinit();
    const width = d.info().width.raw();
    const stride = aperture.PixelFormat.rgba8.rowBytes(width);
    var buf: [32 * 4 * 32]u8 = undefined;
    var layer: Layer = .init(testing.io, .{ .after = 1 });
    try testing.expectError(error.Canceled, d.readRows(layer.io(), &buf, stride, .rgba8));
    // The cancel took no row: the next call reads them all.
    try testing.expectEqual(d.info().height.raw(), try d.readRows(testing.io, &buf, stride, .rgba8));
}

test "readRows canceled between bands gives the rows before it, then Canceled, then the rest" {
    const width = 3;
    const height = 200;
    const pixels = try testing.allocator.alloc(u8, width * height);
    defer testing.allocator.free(pixels);
    for (pixels, 0..) |*p, i| p.* = @truncate((i *% 2654435761) >> 7);
    const view: aperture.View = .{ .width = .literal(width), .height = .literal(height), .format = .gray8, .stride = .fromRaw(width), .pixels = pixels };
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    try aperture.png.encode(testing.allocator, &file.writer, view, .{});
    var r: std.Io.Reader = .fixed(file.written());
    var d = try aperture.png.Decoder.init(testing.allocator, &r, .{});
    defer d.deinit();
    const out = try testing.allocator.alloc(u8, pixels.len);
    defer testing.allocator.free(out);
    // Canceled at the check before row 64, and re-armed for the next call.
    var layer: Layer = .init(testing.io, .{ .after = 2 });
    try testing.expectEqual(@as(u32, 64), try d.readRows(layer.io(), out, .fromRaw(width), .gray8));
    try testing.expectEqual(@as(usize, 1), layer.state.recanceled);
    try testing.expectError(error.Canceled, d.readRows(layer.io(), out[64 * width ..], .fromRaw(width), .gray8));
    try testing.expectEqual(@as(usize, 1), layer.state.recanceled);
    try testing.expectEqual(@as(u32, height - 64), try d.readRows(testing.io, out[64 * width ..], .fromRaw(width), .gray8));
    try testing.expectEqualSlices(u8, pixels, out);
    try testing.expectEqual(@as(u32, 0), try d.readRows(testing.io, out, .fromRaw(width), .gray8));
}

test "readRows of an interlaced image canceled at any point gives Canceled again, or every row" {
    const file = record(@embedFile("pngsuite.corpus"), "basi6a16");
    var whole_reader: std.Io.Reader = .fixed(file);
    var whole = try aperture.decode(testing.allocator, testing.io, &whole_reader, .rgba8, .{});
    defer whole.deinit();
    const out = try testing.allocator.alloc(u8, whole.pixels.len);
    defer testing.allocator.free(out);
    var layer: Layer = .init(testing.io, .{ .after = 1 });
    var after: usize = 1;
    while (after < 100_000) : (after += 1) {
        layer.state = .{ .after = after };
        var r: std.Io.Reader = .fixed(file);
        var d = try aperture.png.Decoder.init(testing.allocator, &r, .{});
        defer d.deinit();
        if (d.readRows(layer.io(), out, whole.stride, .rgba8)) |n| {
            try testing.expectEqual(whole.height.raw(), n);
            break;
        } else |err| try testing.expectEqual(error.Canceled, err);
        if (d.readRows(testing.io, out, whole.stride, .rgba8)) |n| {
            // Canceled after the decode, before the first row.
            try testing.expectEqual(whole.height.raw(), n);
            try testing.expectEqualSlices(u8, whole.pixels, out);
        } else |err| try testing.expectEqual(error.Canceled, err);
    } else return error.TestUnexpectedResult;
    try testing.expect(after > 2);
}

test "png: decode canceled at any point is Canceled again" {
    const file = record(@embedFile("pngsuite.corpus"), "basn6a16");
    const points = try everyCancel(file);
    for (1..points + 1) |after| {
        var layer: Layer = .init(testing.io, .{ .after = after });
        var r: std.Io.Reader = .fixed(file);
        var d = try aperture.png.Decoder.init(testing.allocator, &r, .{});
        defer d.deinit();
        try testing.expectError(error.Canceled, d.decode(layer.io(), .rgba8));
        try testing.expectError(error.Canceled, d.decode(testing.io, .rgba8));
    }
}

test "png: a frame canceled at any point is canceled for good" {
    try everyFrameCancel(aperture.png.Decoder, @embedFile("muybridge.apng"));
}

/// A chunk of `kind` holding `data`, its CRC after it.
fn pngChunk(out: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    var word: [4]u8 = undefined;
    std.mem.writeInt(u32, &word, @intCast(data.len), .big);
    try out.writeAll(&word);
    try out.writeAll(kind);
    try out.writeAll(data);
    std.mem.writeInt(u32, &word, warp.crc32(warp.crc32(0, kind), data), .big);
    try out.writeAll(&word);
}

/// The IHDR and first IDAT chunks' data of a clear RGBA8 image, `out`
/// holding its file.
fn clearImage(out: *std.Io.Writer.Allocating, height: u32) ![2][]const u8 {
    const pixels = try testing.allocator.alloc(u8, 4 * height);
    defer testing.allocator.free(pixels);
    @memset(pixels, 0);
    const view: aperture.View = .{ .width = .literal(1), .height = try .init(height), .format = .rgba8, .stride = .fromRaw(4), .pixels = pixels };
    try aperture.png.encode(testing.allocator, &out.writer, view, .{ .reduce = false });
    const file = out.written();
    const idat = std.mem.find(u8, file, "IDAT").?;
    return .{ file[16..29], file[idat + 4 ..][0..std.mem.readInt(u32, file[idat - 4 ..][0..4], .big)] };
}

/// The cancel points of the one frame, `frame_height` tall, of an APNG
/// `height` tall whose default image is no frame, both 1 pixel wide.
fn framePoints(height: u32, frame_height: u32) !usize {
    var tall: std.Io.Writer.Allocating = .init(testing.allocator);
    defer tall.deinit();
    const canvas_parts = try clearImage(&tall, height);
    var drawn: std.Io.Writer.Allocating = .init(testing.allocator);
    defer drawn.deinit();
    const frame_parts = try clearImage(&drawn, frame_height);

    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    const w = &file.writer;
    try w.writeAll("\x89PNG\r\n\x1a\n");
    try pngChunk(w, "IHDR", canvas_parts[0]);
    try pngChunk(w, "acTL", "\x00\x00\x00\x01\x00\x00\x00\x00");
    try pngChunk(w, "IDAT", canvas_parts[1]);
    // Sequence 0, its size at 0, 0, a delay of 1/1, no disposal, no blending.
    var control = "\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x01\x00\x00".*;
    std.mem.writeInt(u32, control[8..12], frame_height, .big);
    try pngChunk(w, "fcTL", &control);
    const data = try std.mem.concat(testing.allocator, u8, &.{ "\x00\x00\x00\x01", frame_parts[1] });
    defer testing.allocator.free(data);
    try pngChunk(w, "fdAT", data);
    try pngChunk(w, "IEND", "");

    var r: std.Io.Reader = .fixed(file.written());
    var d = try aperture.png.Decoder.init(testing.allocator, &r, .{});
    defer d.deinit();
    var canvas = try canvasOf(d.info());
    defer canvas.deinit();
    var layer: Layer = .init(testing.io, .{ .after = std.math.maxInt(usize) });
    _ = (try d.nextFrame(layer.io(), canvas.mutable())).?;
    return layer.state.calls;
}

test "an APNG's canvas is written out a band of rows at a time, a cancel point before each" {
    // Nine bands of 64 rows more, the same frame drawn.
    try testing.expectEqual(try framePoints(64, 1) + 9, try framePoints(640, 1));
}

test "an APNG's frame is converted, then drawn, a band of rows at a time, a cancel point before each" {
    // Nine bands of 64 rows more, each met twice, on the same canvas.
    try testing.expectEqual(try framePoints(640, 64) + 2 * 9, try framePoints(640, 640));
}

test "Frames.draw canceled between bands of a frame's rows leaves those before it drawn, and none after" {
    const height = 200;
    var frames: aperture.Frames = try .init(testing.allocator, .literal(1), .literal(height));
    defer frames.deinit();
    const pixels: [8 * height]u8 = @splat(0xff);
    const frame: aperture.View = .{ .width = .literal(1), .height = .literal(height), .format = .rgba16, .stride = .fromRaw(8), .pixels = &pixels };
    const rect: aperture.Frames.Rect = .{ .x = 0, .y = 0, .width = 1, .height = height };
    // Canceled at the check before row 64.
    var layer: Layer = .init(testing.io, .{ .after = 2 });
    try testing.expectError(error.Canceled, frames.draw(layer.io(), rect, .none, .source, frame, true));
    try testing.expectEqualSlices(u8, pixels[0 .. 8 * 64], frames.canvas[0 .. 8 * 64]);
    try testing.expect(std.mem.allEqual(u8, frames.canvas[8 * 64 ..], 0));
}

test "pixel data past one band is inflated a band at a time, a cancel point between, and decodes whole" {
    // 640 by 640 RGBA8: about 1.6 MB of filtered rows, two bands and more.
    const side = 640;
    const pixels = try testing.allocator.alloc(u8, side * side * 4);
    defer testing.allocator.free(pixels);
    for (pixels, 0..) |*p, i| p.* = @truncate((i *% 2654435761) >> 7);
    const view: aperture.View = .{ .width = .literal(side), .height = .literal(side), .format = .rgba8, .stride = .fromRaw(side * 4), .pixels = pixels };
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    try aperture.png.encode(testing.allocator, &file.writer, view, .{});
    // One check before the inflate, one before each band, then the rows'.
    const points = try everyCancel(file.written());
    try testing.expect(points > 3);
    var r: std.Io.Reader = .fixed(file.written());
    var image = try aperture.decode(testing.allocator, testing.io, &r, .rgba8, .{});
    defer image.deinit();
    try testing.expectEqualSlices(u8, pixels, image.pixels);
}
