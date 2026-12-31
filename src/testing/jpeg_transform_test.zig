//! JPEG turned, mirrored and cut without loss, against jpegtran of
//! libjpeg-turbo 3.2.1 (testdata/jpeg-turned.txt): from the quantization tables
//! on, the files are its byte for byte. What stands before those is the file's
//! own, kept as `jpeg.TransformMetadata` says.

const std = @import("std");
const testing = std.testing;
const aperture = @import("../aperture.zig");
const shakedown = @import("shakedown");
const gen = shakedown.gen;
const jpeg = aperture.jpeg;
const Rect = aperture.Rect;

/// The clean files of the corpus that jpeg_test.zig decodes.
const corpus = @embedFile("jpeg.corpus");

/// The corpus's file `name`.
fn find(name: []const u8) ![]const u8 {
    var body = corpus[std.mem.find(u8, corpus, "\n\n").? + 2 ..];
    while (body.len > 0) {
        var fields: [3][]const u8 = undefined;
        for (&fields) |*field| {
            const n = std.mem.readInt(u32, body[0..4], .little);
            field.* = body[4..][0..n];
            body = body[4 + n ..];
        }
        if (std.mem.eql(u8, fields[0], name)) return fields[1];
    }
    return error.TestUnexpectedResult;
}

const Turned = struct { file: []u8, part: Rect };

fn turned(gpa: std.mem.Allocator, file: []const u8, options: jpeg.TransformOptions) !Turned {
    var r: std.Io.Reader = .fixed(file);
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const part = try jpeg.transform(gpa, testing.io, &r, &out.writer, options);
    return .{ .file = try out.toOwnedSlice(), .part = part };
}

/// `file` from its quantization tables on: what stands before them left out.
fn frameOf(file: []const u8) []const u8 {
    var rest = file[2..];
    while (rest[1] & 0xF0 == 0xE0 or rest[1] == 0xFE) rest = rest[2 + @as(usize, std.mem.readInt(u16, rest[2..4], .big)) ..];
    return rest;
}

test "every turn, whole and cut, is jpegtran's byte for byte" {
    const gpa = testing.allocator;
    var differs: usize = 0;
    var n: usize = 0;
    // A file, its turn, its tables and rows of restart, jpegtran's -crop, and the
    // size and the start of the SHA-256 of what it wrote.
    var lines = std.mem.tokenizeScalar(u8, @embedFile("jpeg-turned.txt"), '\n');
    while (lines.next()) |line| : (n += 1) {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const file = try find(it.next().?);
        const turn = std.meta.stringToEnum(aperture.Orientation, it.next().?).?;
        const mode = it.next().?;
        const cut = it.next().?;
        var crop: ?Rect = null;
        if (cut[0] != '-') {
            var sides = std.mem.tokenizeAny(u8, cut, "x+");
            var v: [4]u32 = undefined;
            for (&v) |*o| o.* = try std.fmt.parseInt(u32, sides.next().?, 10);
            crop = .{ .x = v[2], .y = v[3], .width = v[0], .height = v[1] };
        }
        const got = try turned(gpa, file, .{
            .turn = turn,
            .crop = crop,
            .edge = .trim,
            .upright = false,
            .optimize = std.mem.startsWith(u8, mode, "optimized"),
            .progressive = std.mem.startsWith(u8, mode, "progressive"),
            .restart = if (std.mem.endsWith(u8, mode, "rows")) .{ .rows = 1 } else .none,
        });
        defer gpa.free(got.file);
        const frame = frameOf(got.file);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(frame, &digest, .{});
        var buf: [40]u8 = undefined;
        if (std.mem.eql(u8, try std.mem.print(&buf, "{d} {x}", .{ frame.len, digest[0..8] }), it.rest())) continue;
        std.debug.print("{s}: aperture's is {s}\n", .{ line, buf[0..24] });
        differs += 1;
    }
    try testing.expectEqual(@as(usize, 0), differs);
    try testing.expectEqual(@as(usize, 768), n);
}

/// A picture of `width` by `height`, no two parts of it alike, at 4:2:0.
fn sample(gpa: std.mem.Allocator, width: u32, height: u32, options: jpeg.EncodeOptions) ![]u8 {
    const px = try gpa.alloc(u8, @as(usize, width) * height * 3);
    defer gpa.free(px);
    for (px, 0..) |*b, i| b.* = @truncate((((i / 3) % width) * 5) ^ (((i / 3 / width) * 3) + ((i % 3) * 40)));
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try jpeg.encode(gpa, &out.writer, .{ .width = try .init(width), .height = try .init(height), .format = .rgb8, .stride = .fromRaw(@as(usize, width) * 3), .pixels = px }, options);
    return out.toOwnedSlice();
}

fn segment(comptime m: u8, comptime data: []const u8) []const u8 {
    return "\xFF" ++ [1]u8{m} ++ [2]u8{ 0, @intCast(2 + data.len) } ++ data;
}

/// An EXIF block of an orientation: 6, a quarter turn right, and 1, none.
const quarter = "II\x2a\x00\x08\x00\x00\x00\x01\x00\x12\x01\x03\x00\x01\x00\x00\x00\x06\x00\x00\x00\x00\x00\x00\x00";
const none = "II\x2a\x00\x08\x00\x00\x00\x01\x00\x12\x01\x03\x00\x01\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00";

/// `file` with `head` after its SOI, and its own segments before the tables but
/// for the first, which is JFIF's.
fn withHead(gpa: std.mem.Allocator, file: []const u8, head: []const u8) ![]u8 {
    return std.mem.concat(gpa, u8, &.{ file[0..20], head, frameOf(file) });
}

test "a picture is turned the way its EXIF block says, and then as asked, and the block says it stands" {
    const gpa = testing.allocator;
    const plain = try sample(gpa, 48, 32, .{});
    defer gpa.free(plain);
    const file = try withHead(gpa, plain, comptime segment(0xE1, "Exif\x00\x00" ++ quarter));
    defer gpa.free(file);
    for ([_]struct { jpeg.TransformOptions, aperture.Orientation, []const u8 }{
        .{ .{}, .rotate_90, none },
        .{ .{ .turn = .rotate_90 }, .rotate_180, none },
        .{ .{ .turn = .rotate_270 }, .normal, none },
        .{ .{ .turn = .mirror_vertical }, .transverse, none },
        .{ .{ .upright = false }, .normal, quarter },
        .{ .{ .upright = false, .turn = .rotate_180 }, .rotate_180, quarter },
    }) |c| {
        const options, const comes_to, const block = c;
        const got = try turned(gpa, file, options);
        defer gpa.free(got.file);
        const want = try turned(gpa, plain, .{ .turn = comes_to });
        defer gpa.free(want.file);
        try testing.expectEqualSlices(u8, frameOf(want.file), frameOf(got.file));
        var r: std.Io.Reader = .fixed(got.file);
        var d: jpeg.Decoder = try .init(gpa, &r, .{});
        defer d.deinit();
        try testing.expectEqualSlices(u8, block, d.info().exif.?);
    }
}

test "what a file says beside its pixels is kept as asked, its colour always" {
    const gpa = testing.allocator;
    const plain = try sample(gpa, 32, 32, .{ .density = .{ .x = .literal(72), .y = .literal(96), .unit = .inch } });
    defer gpa.free(plain);
    const profile = comptime segment(0xE2, "ICC_PROFILE\x00\x01\x01a profile");
    const adobe = comptime segment(0xEE, "Adobe\x00\x64\x00\x00\x00\x00\x01");
    const others = comptime segment(0xE1, "http://ns.adobe.com/xap/1.0/\x00<x/>") ++ segment(0xED, "Photoshop 3.0\x00") ++ segment(0xFE, "a comment");
    // JFIF's thumbnail, and the list of the pictures after this one.
    const dropped = comptime segment(0xE0, "JFXX\x00\x10") ++ segment(0xE2, "MPF\x00II");
    const file = try withHead(gpa, plain, profile ++ dropped ++ adobe ++ others);
    defer gpa.free(file);
    for ([_]struct { jpeg.TransformMetadata, []const u8 }{
        .{ .all, profile ++ adobe ++ others },
        .{ .profile, profile ++ adobe },
        .{ .none, adobe },
    }) |c| {
        const got = try turned(gpa, file, .{ .turn = .rotate_90, .metadata = c[0] });
        defer gpa.free(got.file);
        // JFIF's own first, its density turned with the picture.
        try testing.expectEqualSlices(u8, "\xFF\xD8" ++ comptime segment(0xE0, "JFIF\x00\x01\x01\x01\x00\x60\x00\x48\x00\x00"), got.file[0..20]);
        try testing.expectEqualSlices(u8, c[1], got.file[20 .. got.file.len - frameOf(got.file).len]);
    }
}

test "a side to be mirrored ends where an MCU does, or is refused or trimmed; a cut starts where one does" {
    const gpa = testing.allocator;
    // MCUs of 16 by 16.
    const file = try sample(gpa, 40, 32, .{});
    defer gpa.free(file);
    const Case = struct { options: jpeg.TransformOptions, part: anyerror!Rect };
    for ([_]Case{
        .{ .options = .{}, .part = .{ .x = 0, .y = 0, .width = 40, .height = 32 } },
        .{ .options = .{ .turn = .mirror_vertical }, .part = .{ .x = 0, .y = 0, .width = 40, .height = 32 } },
        .{ .options = .{ .turn = .rotate_90 }, .part = .{ .x = 0, .y = 0, .width = 32, .height = 40 } },
        .{ .options = .{ .turn = .mirror_horizontal }, .part = error.NotWhole },
        .{ .options = .{ .turn = .rotate_270 }, .part = error.NotWhole },
        .{ .options = .{ .turn = .mirror_horizontal, .edge = .trim }, .part = .{ .x = 0, .y = 0, .width = 32, .height = 32 } },
        .{ .options = .{ .turn = .rotate_270, .edge = .trim }, .part = .{ .x = 0, .y = 0, .width = 32, .height = 32 } },
        .{ .options = .{ .crop = .{ .x = 17, .y = 15, .width = 23, .height = 1 } }, .part = .{ .x = 16, .y = 0, .width = 24, .height = 16 } },
        .{ .options = .{ .crop = .{ .x = 39, .y = 31, .width = 1, .height = 1 } }, .part = .{ .x = 32, .y = 16, .width = 8, .height = 16 } },
        .{ .options = .{ .crop = .{ .x = 0, .y = 0, .width = 41, .height = 1 } }, .part = error.OutOfBounds },
        .{ .options = .{ .crop = .{ .x = 40, .y = 0, .width = 1, .height = 1 } }, .part = error.OutOfBounds },
        .{ .options = .{ .crop = .{ .x = 1, .y = 1, .width = 0, .height = 1 } }, .part = error.OutOfBounds },
        .{ .options = .{ .crop = .{ .x = 1, .y = 1, .width = 1, .height = std.math.maxInt(u32) } }, .part = error.OutOfBounds },
        // Of the picture as it is trimmed.
        .{ .options = .{ .turn = .mirror_horizontal, .edge = .trim, .crop = .{ .x = 30, .y = 0, .width = 3, .height = 1 } }, .part = error.OutOfBounds },
    }) |c| {
        const want = c.part catch |err| {
            try testing.expectError(err, turned(gpa, file, c.options));
            continue;
        };
        const got = try turned(gpa, file, c.options);
        defer gpa.free(got.file);
        try testing.expectEqual(want, got.part);
        var r: std.Io.Reader = .fixed(got.file);
        var d: jpeg.Decoder = try .init(gpa, &r, .{});
        defer d.deinit();
        try testing.expectEqual(want.width, d.info().width.raw());
        try testing.expectEqual(want.height, d.info().height.raw());
    }
    // One narrower than an MCU has nothing left to mirror.
    const narrow = try sample(gpa, 15, 16, .{});
    defer gpa.free(narrow);
    try testing.expectError(error.NotWhole, turned(gpa, narrow, .{ .turn = .mirror_horizontal, .edge = .trim }));
}

fn turnOnce(gpa: std.mem.Allocator, file: []const u8) !void {
    // Room for the file itself, which would fail as a write.
    var buf: [8192]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var r: std.Io.Reader = .fixed(file);
    _ = try jpeg.transform(gpa, testing.io, &r, &out, .{ .turn = .rotate_90 });
}

test "a turn gives its memory back when that runs out, and takes no more than its limit" {
    const gpa = testing.allocator;
    const plain = try sample(gpa, 32, 16, .{ .quality = 40 });
    defer gpa.free(plain);
    const file = try withHead(gpa, plain, comptime segment(0xE1, "Exif\x00\x00" ++ quarter) ++ segment(0xFE, "a comment") ++ segment(0xE2, "ICC_PROFILE\x00\x01\x01a profile"));
    defer gpa.free(file);
    try testing.checkAllAllocationFailures(gpa, turnOnce, .{file});
    var diagnostic: aperture.Diagnostic = .{};
    try testing.expectError(error.TooLarge, turned(gpa, file, .{ .limits = .{ .memory = .literal("2KiB") }, .diagnostic = &diagnostic }));
    try testing.expectEqual(aperture.Diagnostic.Reason.limit, diagnostic.reason);
    try testing.expectError(error.TooLarge, turned(gpa, file, .{ .limits = .{ .metadata = .literal("40B") } }));
}

/// Files of the corpus cut and flipped: what is written of them decodes, to the
/// size said, and turned back is the same file as one turned by nothing.
fn damaged(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const names = [_][]const u8{ "testorig-420-baseline-q75", "testorig-411-progressive-q75", "testorig-cmyk-baseline-q85", "testorig-gray-baseline-q75", "33x65-blocks-422-progressive" };
    const file = try case.gpa.dupe(u8, try find(gen.oneOf(s, []const u8, &names)));
    for (0..gen.intRange(s, usize, 0, 3)) |_| file[gen.intRange(s, usize, 0, file.len - 1)] ^= @as(u8, 1) << gen.int(s, u3);
    const input = if (gen.weighted(s, &.{ 4, 1 }) == 1) file[0..gen.intRange(s, usize, 0, file.len)] else file;
    const turn = gen.oneOf(s, aperture.Orientation, std.enums.values(aperture.Orientation));
    const back: aperture.Orientation = switch (turn) {
        .rotate_90 => .rotate_270,
        .rotate_270 => .rotate_90,
        else => turn,
    };
    const limits: aperture.Limits = .{ .memory = .literal("16MiB") };
    const there = turned(case.gpa, input, .{ .turn = turn, .edge = .trim, .upright = false, .limits = limits, .progressive = gen.boolean(s) }) catch |err| switch (err) {
        error.Invalid, error.Unsupported, error.Truncated, error.TooLarge, error.NotWhole => return,
        else => return err,
    };
    var r: std.Io.Reader = .fixed(there.file);
    var d: jpeg.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    try testing.expectEqual(there.part.width, d.info().width.raw());
    try testing.expectEqual(there.part.height, d.info().height.raw());
    _ = try d.samples(testing.io);
    // Only a side that both trim may be shorter than the file's.
    const again = turned(case.gpa, there.file, .{ .turn = back, .edge = .trim, .upright = false, .progressive = false }) catch |err| switch (err) {
        error.NotWhole => return,
        else => return err,
    };
    const straight = try turned(case.gpa, input, .{ .upright = false, .progressive = false, .crop = .{ .x = 0, .y = 0, .width = again.part.width, .height = again.part.height } });
    try testing.expectEqualSlices(u8, frameOf(straight.file), frameOf(again.file));
}

test "fuzz: a damaged JPEG is turned, there and back, or refused by name" {
    try shakedown.check(testing.allocator, {}, damaged, .{ .cases = 600, .seed = 0x7a4 });
}
