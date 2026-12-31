//! Radiance HDR and OpenEXR written: read back by aperture's own decoders, which
//! hdr_test.zig and exr_test.zig hold to other programs' readings.

const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const gen = shakedown.gen;
const aperture = @import("../aperture.zig");
const FloatImage = aperture.FloatImage;

const colour: aperture.Info.Colour.Primaries = .{ .white = .{ 31270, 32900 }, .red = .{ 64000, 33000 }, .green = .{ 30000, 60000 }, .blue = .{ 15000, 6000 } };

/// A view of `pixels`, `width` to a row.
fn viewOf(pixels: []const [4]f32, width: u32) !FloatImage.View {
    return .{
        .width = try .init(width),
        .height = try .init(@intCast(pixels.len / width)),
        .format = .rgba32f,
        .stride = FloatImage.Format.rgba32f.rowBytes(width),
        .pixels = std.mem.sliceAsBytes(pixels),
    };
}

fn decoded(file: []const u8) !FloatImage {
    var r: std.Io.Reader = .fixed(file);
    return aperture.decodeFloat(testing.allocator, testing.io, &r, .rgba32f, .{});
}

test "an HDR's pixels are the nearest mantissas, and what the format has not is its nearest" {
    const inf = std.math.inf(f32);
    // Below eight pixels a row is stored as it is.
    const pixels = [_][4]f32{
        .{ 1, 0.5, 0.25, 0.3 },
        // The largest rounds up to the next exponent.
        .{ 0.999, 0.002, 0, 1 },
        .{ -1, std.math.nan(f32), 2, 1 },
        .{ inf, 0x1p126, 0, 1 },
        // The least exponent's least largest, and what is less than it.
        .{ 0x1p-128, 0x1p-135, 0, 1 },
        .{ 0x1p-129, 0, 0, 1 },
        .{ 0, -0.0, -inf, 1 },
    };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try aperture.hdr.encode(testing.allocator, &out.writer, try viewOf(&pixels, 7), .{});
    try testing.expectEqualStrings("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 7\n" ++
        "\x80\x40\x20\x81" ++ "\x80\x00\x00\x81" ++ "\x00\x00\x80\x82" ++ "\xff\x80\x00\xff" ++ "\x80\x01\x00\x01" ++ "\x00\x00\x00\x00" ++ "\x00\x00\x00\x00", out.written());
}

test "an HDR's rows are runs of four or more, at most 127, and what lies between, at most 128" {
    var pixels: [300][4]f32 = undefined;
    // Red: 130 alike, 140 that differ, 3 alike and then others.
    for (&pixels, 0..) |*p, x| {
        const red: u8 = if (x < 130) 7 else if (x >= 270 and x < 273) 9 else @intCast(x % 100 + 20);
        p.* = .{ @as(f32, @floatFromInt(red)) / 256, 0.5, 0, 1 };
    }
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try aperture.hdr.encode(testing.allocator, &out.writer, try viewOf(&pixels, 300), .{});
    const row = out.written()[std.mem.find(u8, out.written(), "+X 300\n").? + 7 ..];
    // The three left of the 130, 140, 3 and 27 that follow are no run: 173.
    const at = 4 + 2 + 1 + 128 + 1 + 45;
    try testing.expectEqualSlices(u8, "\x02\x02\x01\x2c\xff\x07\x80\x07\x07\x07", row[0..10]);
    try testing.expectEqual(@as(u8, 45), row[4 + 2 + 1 + 128]);
    try testing.expectEqualSlices(u8, "\xff\x80\xff\x80\xae\x80" ++ "\xff\x00\xff\x00\xae\x00" ++ "\xff\x80\xff\x80\xae\x80", row[at..]);
    var back = try decoded(out.written());
    defer back.deinit();
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&pixels), back.pixels);
}

test "what is said of the light is in the file: exposure, primaries, density" {
    const gpa = testing.allocator;
    const pixels = [_][4]f32{.{ 1, 1, 1, 1 }};
    const view = try viewOf(&pixels, 1);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try aperture.hdr.encode(gpa, &out.writer, view, .{ .exposure = 0.125, .primaries = colour });
    var r: std.Io.Reader = .fixed(out.written());
    var hdr: aperture.hdr.Decoder = try .init(gpa, &r, .{});
    defer hdr.deinit();
    try testing.expectEqual(@as(f32, 0.125), hdr.exposure);
    try testing.expectEqualDeep(@as(?aperture.Info.Colour.Primaries, colour), hdr.info().float.?.primaries);

    const Case = struct { aperture.Density, ?aperture.Density };
    for ([_]Case{
        .{ .{ .x = .literal(300), .y = .literal(150), .unit = .inch }, .{ .x = .literal(300), .y = .literal(150), .unit = .inch } },
        .{ .{ .x = .literal(100), .y = .literal(100), .unit = .centimetre }, .{ .x = .literal(254), .y = .literal(254), .unit = .inch } },
        .{ .{ .x = .literal(1), .y = .literal(2), .unit = .aspect }, .{ .x = .literal(10_000), .y = .literal(20_000), .unit = .aspect } },
        .{ .{ .x = .literal(3), .y = .literal(3), .unit = .aspect }, null },
    }) |case| {
        out.clearRetainingCapacity();
        try aperture.exr.encode(gpa, &out.writer, view, .{ .density = case[0], .primaries = colour });
        r = .fixed(out.written());
        var exr: aperture.exr.Decoder = try .init(gpa, &r, .{});
        defer exr.deinit();
        try testing.expectEqualDeep(case[1], exr.info().density);
        try testing.expectEqualDeep(@as(?aperture.Info.Colour.Primaries, colour), exr.info().float.?.primaries);
    }
    const little: aperture.Density = .{ .x = .literal(1), .y = .literal(1), .unit = .metre };
    try testing.expectError(error.UnsupportedDensity, aperture.exr.encode(gpa, &out.writer, view, .{ .density = little }));
}

/// A picture made up, whole or a part of one, written each way and read back.
fn written(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const width = gen.intRange(s, u32, 1, 70);
    const height = gen.intRange(s, u32, 1, 40);
    const format: FloatImage.Format = if (gen.boolean(s)) .rgba16f else .rgba32f;
    const bytes = try case.gpa.alloc(u8, format.bytes() * width * height);
    // Any bits, smooth, or one value, and opaque in half of them.
    const kind = gen.intRange(s, u8, 0, 2);
    const is_opaque = gen.boolean(s);
    var image: FloatImage.Mutable = .{ .width = try .init(width), .height = try .init(height), .format = format, .stride = format.rowBytes(width), .pixels = bytes };
    for (0..height) |y| {
        const row = image.row(y);
        for (0..width) |x| for (0..4) |c| {
            const smooth: f32 = @floatFromInt(x * (c + 1) + y);
            const alpha = c == 3 and is_opaque;
            switch (format) {
                .rgba16f => {
                    const half: u16 = if (alpha) 0x3c00 else switch (kind) {
                        0 => gen.int(s, u16),
                        1 => @bitCast(@as(f16, @floatCast(smooth / 16))),
                        else => 0x3800,
                    };
                    row[8 * x + 2 * c ..][0..2].* = @bitCast(half);
                },
                .rgba32f => {
                    const single: u32 = if (alpha) 0x3f800000 else switch (kind) {
                        0 => gen.int(s, u32),
                        1 => @bitCast(smooth / 16),
                        else => 0x3f000000,
                    };
                    row[16 * x + 4 * c ..][0..4].* = @bitCast(single);
                },
            }
        };
    }
    var view = image.view();
    if (gen.boolean(s)) {
        const left = gen.intRange(s, u32, 0, width - 1);
        const top = gen.intRange(s, u32, 0, height - 1);
        view = try view.crop(.{ .x = left, .y = top, .width = gen.intRange(s, u32, 1, width - left), .height = gen.intRange(s, u32, 1, height - top) });
    }

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const sample = gen.oneOf(s, ?aperture.exr.Sample, &.{ null, .half, .float });
    try aperture.exr.encode(testing.allocator, &out.writer, view, .{ .sample = sample, .compression = if (gen.boolean(s)) .none else .zip });
    {
        var back = try decoded(out.written());
        defer back.deinit();
        const halves = (sample orelse if (format == .rgba16f) aperture.exr.Sample.half else .float) == .half;
        try testing.expectEqual(view.width, back.width);
        try testing.expectEqual(view.height, back.height);
        for (0..view.height.raw()) |y| for (0..view.width.raw()) |x| for (view.get(x, y), back.view().get(x, y)) |v, got| {
            const want = if (halves) @as(f32, @as(f16, @floatCast(v))) else v;
            if (std.math.isNan(want)) try testing.expect(std.math.isNan(got)) else try testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(got)));
        };
    }
    out.clearRetainingCapacity();
    try aperture.hdr.encode(testing.allocator, &out.writer, view, .{});
    var back = try decoded(out.written());
    defer back.deinit();
    const greatest = 255 * 0x1p119;
    for (0..view.height.raw()) |y| for (0..view.width.raw()) |x| {
        const from = view.get(x, y);
        const got = back.view().get(x, y);
        var want: [3]f32 = undefined;
        for (&want, from[0..3]) |*w, v| w.* = if (v > 0) @min(v, greatest) else 0;
        const most = @max(want[0], want[1], want[2]);
        // Half a mantissa. The largest is 128 or more of them, or, where it is
        // rounded up to 128 of the next exponent, 127.75.
        for (want, got[0..3]) |w, g| try testing.expect(@abs(w - g) <= @max(most / 255.5, 0x1p-128));
        try testing.expectEqual(@as(f32, 1), got[3]);
    };
    // A picture that was an HDR is the same file again.
    var again: std.Io.Writer.Allocating = .init(testing.allocator);
    defer again.deinit();
    try aperture.hdr.encode(testing.allocator, &again.writer, back.view(), .{});
    try testing.expectEqualSlices(u8, out.written(), again.written());
}

test "any picture written as OpenEXR is its floats again, and as an HDR the nearest it has" {
    try shakedown.check(testing.allocator, {}, written, .{ .cases = 600, .seed = 0x11687 });
}

test "every allocation refused gives back what it had, and a writer that fails says so" {
    var pixels: [40][4]f32 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @splat(@floatFromInt(i / 7));
    const view = try viewOf(&pixels, 2);
    const each = struct {
        fn run(gpa: std.mem.Allocator, light: FloatImage.View) !void {
            var room: [4096]u8 = undefined;
            var w: std.Io.Writer = .fixed(&room);
            try aperture.exr.encode(gpa, &w, light, .{});
            w = .fixed(&room);
            try aperture.exr.encode(gpa, &w, light, .{ .compression = .none });
            w = .fixed(&room);
            try aperture.hdr.encode(gpa, &w, light, .{});
        }
    }.run;
    try testing.checkAllAllocationFailures(testing.allocator, each, .{view});
    // Room for a part of the file, up to all but its last byte.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for (0..3) |how| {
        out.clearRetainingCapacity();
        try writeOne(how, &out.writer, view);
        const room = try testing.allocator.alloc(u8, out.written().len);
        defer testing.allocator.free(room);
        for (0..room.len) |n| {
            var w: std.Io.Writer = .fixed(room[0..n]);
            try testing.expectError(error.WriteFailed, writeOne(how, &w, view));
        }
    }
}

fn writeOne(how: usize, w: *std.Io.Writer, view: FloatImage.View) !void {
    switch (how) {
        0 => try aperture.exr.encode(testing.allocator, w, view, .{}),
        1 => try aperture.exr.encode(testing.allocator, w, view, .{ .compression = .none }),
        else => try aperture.hdr.encode(testing.allocator, w, view, .{}),
    }
}
