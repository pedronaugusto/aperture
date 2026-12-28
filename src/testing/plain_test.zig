//! What the plain formats promise alike, each through its own encoder and
//! decoder: every pixel comes back, whatever the image was in; any part of a
//! file is `Truncated`; a refusal, a cancel or memory running out leaves
//! nothing allocated, and a second decode has its answer.

const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const aperture = @import("../aperture.zig");
const PixelFormat = aperture.PixelFormat;

/// The namespaces under test.
const formats = [_]type{ aperture.qoi, aperture.pnm, aperture.tga, aperture.bmp };

/// What a file holds after its pixels, which a decoder does not read.
fn after(comptime format: type) usize {
    return if (format == aperture.tga) 26 else 0;
}

/// `image` as a file in `format`, by its defaults.
fn written(comptime format: type, image: aperture.View) ![]u8 {
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer file.deinit();
    if (@hasDecl(format, "EncodeOptions")) try format.encode(&file.writer, image, .{}) else try format.encode(&file.writer, image);
    return file.toOwnedSlice();
}

fn decoded(comptime format: type, gpa: std.mem.Allocator, file: []const u8, want: PixelFormat) !aperture.Image {
    var r: std.Io.Reader = .fixed(file);
    var d: format.Decoder = try .init(gpa, &r, .{});
    defer d.deinit();
    return d.decode(testing.io, want);
}

/// An image of up to 40 by 12 pixels in any format, near colours beside far
/// ones and runs of both, so that every way a format packs them is met.
fn anyImage(case: *shakedown.Case, palette: *[256][4]u8) !aperture.Image {
    const s = case.source;
    const gen = shakedown.gen;
    const format = gen.enumValue(s, PixelFormat);
    const width = gen.intRange(s, u32, 1, 40);
    const height = gen.intRange(s, u32, 1, 12);
    const stride = format.rowBytes(width);
    const pixels = try case.gpa.alloc(u8, (try stride.mul(height)).raw());
    const n = format.bytes();
    var at: usize = 0;
    while (at < pixels.len) : (at += n) {
        const p = pixels[at..][0..n];
        switch (gen.intRange(s, u8, 0, 4)) {
            0, 1 => if (at > 0) @memcpy(p, pixels[at - n ..][0..n]) else @memset(p, 0),
            2 => for (p, 0..) |*b, i| {
                b.* = if (at > 0) pixels[at - n + i] +% gen.intRange(s, u8, 0, 20) -% 10 else 0;
            },
            else => for (p) |*b| {
                b.* = gen.int(s, u8);
            },
        }
        // A colour multiplied by its alpha is no more than it.
        switch (format) {
            .rgba8_premultiplied, .bgra8_premultiplied => for (p[0..3]) |*c| {
                c.* = @min(c.*, p[3]);
            },
            else => {},
        }
    }
    const opaque_only = gen.boolean(s);
    for (palette) |*entry| {
        for (entry) |*c| c.* = gen.int(s, u8);
        if (opaque_only) entry[3] = 255;
    }
    return .{
        .gpa = case.gpa,
        .width = try .init(width),
        .height = try .init(height),
        .format = format,
        .stride = stride,
        .pixels = pixels,
        .palette = if (format == .indexed8) palette else null,
    };
}

/// Every pixel of `image`, in 8-bit RGBA.
fn asRgba(gpa: std.mem.Allocator, image: aperture.View) ![]u8 {
    const stride = PixelFormat.rowBytes(.rgba8, image.width.raw());
    const pixels = try gpa.alloc(u8, (try stride.mul(image.height.raw())).raw());
    try aperture.convert(.{ .width = image.width, .height = image.height, .format = .rgba8, .stride = stride, .pixels = pixels }, image, .{});
    return pixels;
}

/// What `format` gives back of `want`, in 8-bit RGBA: a BMP takes alpha that is
/// zero everywhere for none.
fn expected(comptime format: type, gpa: std.mem.Allocator, want: []const u8) ![]const u8 {
    if (format != aperture.bmp) return want;
    var alpha: usize = 3;
    while (alpha < want.len) : (alpha += 4) if (want[alpha] != 0) return want;
    const all = try gpa.dupe(u8, want);
    alpha = 3;
    while (alpha < all.len) : (alpha += 4) all[alpha] = 255;
    return all;
}

fn comesBack(_: void, case: *shakedown.Case) !void {
    var palette: [256][4]u8 = undefined;
    const image = try anyImage(case, &palette);
    const given = try asRgba(case.gpa, image.view());
    inline for (formats) |format| {
        const want = try expected(format, case.gpa, given);
        const file = try written(format, image.view());
        defer testing.allocator.free(file);
        var back = try decoded(format, testing.allocator, file, .rgba8);
        defer back.deinit();
        try testing.expectEqualSlices(u8, want, back.pixels);
        // As the format holds it, and by its first bytes.
        var r: std.Io.Reader = .fixed(file);
        var d: format.Decoder = try .init(testing.allocator, &r, .{});
        defer d.deinit();
        var own = try d.decode(testing.io, d.info().native);
        defer own.deinit();
        const again = try asRgba(case.gpa, own.view());
        try testing.expectEqualSlices(u8, want, again);
        if (format != aperture.tga) try testing.expectEqual(@as(?aperture.Format, d.info().format), aperture.detect(file));
        try testing.expectEqual(after(format), r.bufferedLen());
    }
}

test "every format gives back the pixels it was given" {
    try shakedown.check(testing.allocator, {}, comesBack, .{ .cases = 300, .seed = 0x91a1 });
}

/// Any bytes after a file's own first ones, and a file with some of its bytes
/// changed: an image or a named error, within the memory allowed.
fn anyBytes(_: void, case: *shakedown.Case) !void {
    var palette: [256][4]u8 = undefined;
    const image = try anyImage(case, &palette);
    inline for (formats) |format| try changed(format, case, image.view());
}

fn changed(comptime format: type, case: *shakedown.Case, image: aperture.View) !void {
    const gen = shakedown.gen;
    const file = try written(format, image);
    defer testing.allocator.free(file);
    for (0..gen.intRange(case.source, usize, 1, 6)) |_| {
        // Mostly the header, where most of the rules are.
        const within = if (gen.boolean(case.source)) @min(file.len, 60) else file.len;
        file[gen.intRange(case.source, usize, 0, within - 1)] = gen.int(case.source, u8);
    }
    const cut = gen.intRange(case.source, usize, 0, file.len);
    const input = if (gen.boolean(case.source)) file else file[0..cut];
    var r: std.Io.Reader = .fixed(input);
    var diagnostic: aperture.Diagnostic = .{};
    const limits: aperture.Limits = .{ .memory = .literal("4MiB") };
    var d = format.Decoder.init(testing.allocator, &r, .{ .limits = limits, .diagnostic = &diagnostic }) catch return;
    defer d.deinit();
    for ([_]PixelFormat{ .rgba8, d.info().native }) |want| {
        var back = d.decode(testing.io, want) catch continue;
        back.deinit();
    }
}

test "a file changed or cut gives an image or a named error" {
    try shakedown.check(testing.allocator, {}, anyBytes, .{ .cases = 500, .seed = 0x91a2 });
}

/// Six by five pixels of colours near and far, a run among them.
const sample = blk: {
    var pixels: [6 * 5 * 3]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @truncate(if (i < 24) 7 else i * i);
    break :blk pixels;
};
const sample_view: aperture.View = .{ .width = .literal(6), .height = .literal(5), .format = .rgb8, .stride = .fromRaw(18), .pixels = &sample };

test "a part of a file is Truncated, and leaves nothing allocated" {
    inline for (formats) |format| {
        const file = try written(format, sample_view);
        defer testing.allocator.free(file);
        for (0..file.len - after(format)) |n| {
            var back = decoded(format, testing.allocator, file[0..n], .rgb8) catch |err| {
                try testing.expectEqual(error.Truncated, err);
                continue;
            };
            back.deinit();
            return error.TestUnexpectedResult;
        }
    }
}

test "memory running out in any allocation is OutOfMemory, and a limit passed is TooLarge before one" {
    inline for (formats) |format| {
        const file = try written(format, sample_view);
        defer testing.allocator.free(file);
        const once = struct {
            fn once(gpa: std.mem.Allocator, bytes: []const u8) !void {
                var image = try decoded(format, gpa, bytes, .rgba16);
                image.deinit();
            }
        }.once;
        try testing.checkAllAllocationFailures(testing.allocator, once, .{file});

        var none: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
        var diagnostic: aperture.Diagnostic = .{};
        var r: std.Io.Reader = .fixed(file);
        try testing.expectError(error.TooLarge, format.Decoder.init(none.allocator(), &r, .{ .limits = .{ .pixels = .fromRaw(29) }, .diagnostic = &diagnostic }));
        try testing.expectEqual(aperture.Diagnostic.Reason.limit, diagnostic.reason);
        r = .fixed(file);
        var d: format.Decoder = try .init(none.allocator(), &r, .{ .limits = .{ .memory = .fromRaw(6 * 5 * 3 - 1) }, .diagnostic = &diagnostic });
        defer d.deinit();
        try testing.expectError(error.TooLarge, d.decode(testing.io, .rgb8));
    }
}

test "a decode refused before it read goes on; one that read gives its answer again" {
    inline for (formats) |format| {
        const file = try written(format, sample_view);
        defer testing.allocator.free(file);
        var r: std.Io.Reader = .fixed(file);
        var d: format.Decoder = try .init(testing.allocator, &r, .{});
        defer d.deinit();
        try testing.expectError(error.Unsupported, d.decode(testing.io, .indexed8));
        var image = try d.decode(testing.io, .rgb8);
        defer image.deinit();
        try testing.expectEqualSlices(u8, &sample, image.pixels);
        try testing.expectError(error.Truncated, d.decode(testing.io, .rgb8));

        r = .fixed(file[0 .. file.len / 2]);
        var short: format.Decoder = try .init(testing.allocator, &r, .{});
        defer short.deinit();
        for (0..2) |_| try testing.expectError(error.Truncated, short.decode(testing.io, .rgb8));
    }
}
