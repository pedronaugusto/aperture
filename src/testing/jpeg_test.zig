//! JPEG against libjpeg-turbo 3.2.1 (testdata/jpeg.corpus, captured in
//! trials aperture/jpeg): every file libjpeg-turbo decodes without a
//! warning, aperture decodes to the same samples bit for bit (gray, RGB, or
//! CMYK as libjpeg gives it), except arithmetic-coded files, which aperture
//! refuses as Unsupported by name; every file libjpeg-turbo refuses,
//! aperture refuses; a file libjpeg-turbo decodes only by recovering from
//! corrupt data (its warnings), aperture may refuse.

const std = @import("std");
const testing = std.testing;
const aperture = @import("../aperture.zig");
const shakedown = @import("shakedown");

const corpus = @embedFile("jpeg.corpus");

const Outcome = enum { matched, refused_as_libjpeg, refused_where_libjpeg_recovered, decoded_where_libjpeg_recovered, unsupported_by_name, differs };

fn check(name: []const u8, file: []const u8, verdict: []const u8) !Outcome {
    var diagnostic: aperture.Diagnostic = .{};
    var r: std.Io.Reader = .fixed(file);
    var d_or = aperture.jpeg.Decoder.init(testing.allocator, &r, .{ .diagnostic = &diagnostic });
    var got: ?aperture.jpeg.Samples = null;
    var refusal: ?anyerror = null;
    if (d_or) |*d| {
        if (d.samples(testing.io)) |s| got = s else |err| refusal = err;
    } else |err| refusal = err;
    defer if (d_or) |*d| d.deinit() else |_| {};

    if (std.mem.startsWith(u8, verdict, "refused ")) {
        if (refusal != null) return .refused_as_libjpeg;
        std.debug.print("{s}: decoded, libjpeg refused it ({s})\n", .{ name, verdict });
        return .differs;
    }
    var f = std.mem.tokenizeScalar(u8, verdict, ' ');
    _ = f.next();
    const w = try std.fmt.parseInt(u32, f.next().?, 10);
    const h = try std.fmt.parseInt(u32, f.next().?, 10);
    const c = try std.fmt.parseInt(u32, f.next().?, 10);
    const warnings = try std.fmt.parseInt(u32, f.next().?, 10);
    const hash = f.next().?;
    if (refusal) |err| {
        if (warnings > 0) return .refused_where_libjpeg_recovered;
        if (err == error.Unsupported and diagnostic.reason == .jpeg_arithmetic and (std.mem.find(u8, name, "arithmetic") != null or std.mem.eql(u8, name, "testimgari"))) return .unsupported_by_name;
        std.debug.print("{s}: refused with {t} ({t} at {d}), libjpeg decoded it\n", .{ name, err, diagnostic.reason, diagnostic.offset.raw() });
        return .differs;
    }
    if (warnings > 0) return .decoded_where_libjpeg_recovered;
    const s = got.?;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(s.data, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (s.components != c or s.data.len != @as(usize, w) * h * c or !std.mem.eql(u8, &hex, hash)) {
        std.debug.print("{s}: samples differ from libjpeg's ({d} components, {d} bytes)\n", .{ name, s.components, s.data.len });
        return .differs;
    }
    return .matched;
}

test "libjpeg-turbo's corpus: every clean decode bit for bit, every refusal refused" {
    const header_end = std.mem.find(u8, corpus, "\n\n").?;
    var body = corpus[header_end + 2 ..];
    var counts: std.EnumArray(Outcome, usize) = .initFill(0);
    while (body.len > 0) {
        var fields: [3][]const u8 = undefined;
        for (&fields) |*field| {
            const n = std.mem.readInt(u32, body[0..4], .little);
            field.* = body[4..][0..n];
            body = body[4 + n ..];
        }
        counts.getPtr(try check(fields[0], fields[1], fields[2])).* += 1;
    }
    try testing.expectEqual(@as(usize, 0), counts.get(.differs));
    try testing.expect(counts.get(.matched) >= 300);
}

/// The corpus's records as name and file.
fn records(gpa: std.mem.Allocator) ![]const [2][]const u8 {
    var out: std.ArrayList([2][]const u8) = .empty;
    const header_end = std.mem.find(u8, corpus, "\n\n").?;
    var body = corpus[header_end + 2 ..];
    while (body.len > 0) {
        var fields: [3][]const u8 = undefined;
        for (&fields) |*field| {
            const n = std.mem.readInt(u32, body[0..4], .little);
            field.* = body[4..][0..n];
            body = body[4 + n ..];
        }
        try out.append(gpa, .{ fields[0], fields[1] });
    }
    return out.toOwnedSlice(gpa);
}

fn find(all: []const [2][]const u8, name: []const u8) ![]const u8 {
    for (all) |r| if (std.mem.eql(u8, r[0], name)) return r[1];
    return error.TestUnexpectedResult;
}

test "half, a quarter and an eighth of every clean file are the samples libjpeg-turbo gives of it" {
    const all = try records(testing.allocator);
    defer testing.allocator.free(all);
    var n: usize = 0;
    // A file's name, and the start of the SHA-256 of its samples at each scale,
    // as libjpeg-turbo's plain C makes them: its vector code differs from that in
    // two of the damaged files.
    var lines = std.mem.tokenizeScalar(u8, @embedFile("jpeg-scaled.txt"), '\n');
    while (lines.next()) |line| : (n += 1) {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const name = it.next().?;
        const file = try find(all, name);
        var whole: std.Io.Reader = .fixed(file);
        var of = try aperture.jpeg.Decoder.init(testing.allocator, &whole, .{});
        defer of.deinit();
        for ([_]aperture.jpeg.Scale{ .half, .quarter, .eighth }, [_]u32{ 2, 4, 8 }) |scale, part| {
            var r: std.Io.Reader = .fixed(file);
            var d = try aperture.jpeg.Decoder.init(testing.allocator, &r, .{ .scale = scale });
            defer d.deinit();
            try testing.expectEqual(try std.math.divCeil(u32, of.info().width.raw(), part), d.info().width.raw());
            try testing.expectEqual(try std.math.divCeil(u32, of.info().height.raw(), part), d.info().height.raw());
            const s = try d.samples(testing.io);
            try testing.expectEqual(d.info().width.widen(usize) * d.info().height.raw() * s.components, s.data.len);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(s.data, &digest, .{});
            errdefer std.debug.print("{s} at {t}\n", .{ name, scale });
            try testing.expectEqualStrings(it.next().?, &std.fmt.bytesToHex(digest[0..8].*, .lower));
        }
    }
    try testing.expectEqual(@as(usize, 802), n);
}

test "a smaller image takes less memory than the whole" {
    const all = try records(testing.allocator);
    defer testing.allocator.free(all);
    var before: usize = std.math.maxInt(usize);
    for (std.enums.values(aperture.jpeg.Scale)) |scale| {
        var counted: testing.FailingAllocator = .init(testing.allocator, .{});
        var r: std.Io.Reader = .fixed(try find(all, "testorig-420-baseline-q75"));
        var d = try aperture.jpeg.Decoder.init(counted.allocator(), &r, .{ .scale = scale });
        defer d.deinit();
        var image = try d.decode(testing.io, .rgb8);
        defer image.deinit();
        try testing.expect(counted.allocated_bytes < before / 2);
        before = counted.allocated_bytes;
    }
}

test "Info names the stored colour model, and decode gives RGB from any of them" {
    const all = try records(testing.allocator);
    defer testing.allocator.free(all);
    const Case = struct { name: []const u8, kind: aperture.Info.ColourModel.Kind, inverted: bool, native: aperture.PixelFormat };
    for ([_]Case{
        .{ .name = "testorig-gray-baseline-q75", .kind = .gray, .inverted = false, .native = .gray8 },
        .{ .name = "testorig-420-progressive-q75", .kind = .ycbcr, .inverted = false, .native = .rgb8 },
        .{ .name = "testorig-cmyk-baseline-q85", .kind = .cmyk, .inverted = true, .native = .rgb8 },
        .{ .name = "testorig-ycck-progressive-q85", .kind = .ycck, .inverted = true, .native = .rgb8 },
    }) |c| {
        var r: std.Io.Reader = .fixed(try find(all, c.name));
        var d = try aperture.jpeg.Decoder.init(testing.allocator, &r, .{});
        defer d.deinit();
        const info = d.info();
        try testing.expectEqual(c.kind, info.colour_model.?.kind);
        try testing.expectEqual(c.inverted, info.colour_model.?.inverted);
        try testing.expectEqual(c.native, info.native);
        var image = try d.decode(testing.io, .rgba8);
        defer image.deinit();
        try testing.expectEqual(@as(u32, 227), image.width.raw());
        // Inverted (Adobe's) CMYK to RGB, as the decoder documents it: each
        // channel its sample times black's, over 255, rounded.
        if (c.kind == .cmyk or c.kind == .ycck) {
            const samples = try d.samples(testing.io);
            for (0..image.pixels.len / 4) |p| {
                const k: u32 = samples.data[p * 4 + 3];
                for (0..3) |i| {
                    const want: u32 = (@as(u32, samples.data[p * 4 + i]) * k + 127) / 255;
                    try testing.expectEqual(want, image.pixels[p * 4 + i]);
                }
            }
        }
    }
}

/// An 8 by 8 JPEG of three components, one table for all: `head` after
/// SOI, a sequential frame, `scans` scans of the first component's one
/// block, then `tail` before EOI.
fn tiny(gpa: std.mem.Allocator, head: []const u8, scans: usize, tail: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\xFF\xD8");
    try out.appendSlice(gpa, head);
    try out.appendSlice(gpa, "\xFF\xDB\x00\x43\x00");
    try out.appendNTimes(gpa, 1, 64);
    try out.appendSlice(gpa, "\xFF\xC0\x00\x11\x08\x00\x08\x00\x08\x03\x01\x11\x00\x02\x11\x00\x03\x11\x00");
    // A DC difference of 0 (00) and the end of the block (1010) in K.3's
    // tables, padded with ones.
    for (0..scans) |_| try out.appendSlice(gpa, "\xFF\xDA\x00\x08\x01\x01\x00\x00\x3F\x00\x2B");
    try out.appendSlice(gpa, tail);
    try out.appendSlice(gpa, "\xFF\xD9");
    return out.toOwnedSlice(gpa);
}

/// An APP2 segment holding chunk `seq` of `total` of an ICC profile.
fn iccSegment(comptime seq: u8, comptime total: u8, comptime data: []const u8) []const u8 {
    const len = [2]u8{ 0, @intCast(16 + data.len) };
    return "\xFF\xE2" ++ len ++ "ICC_PROFILE\x00" ++ [2]u8{ seq, total } ++ data;
}

test "what info gives is the header's: application segments after a scan change none of it" {
    const adobe_rgb = "\xFF\xEE\x00\x0EAdobe\x00\x64\x00\x00\x00\x00\x00";
    const file = try tiny(testing.allocator, comptime iccSegment(1, 1, "the header's profile"), 1, comptime iccSegment(1, 1, "one after the scan") ++ adobe_rgb);
    defer testing.allocator.free(file);
    var r: std.Io.Reader = .fixed(file);
    var d = try aperture.jpeg.Decoder.init(testing.allocator, &r, .{});
    defer d.deinit();
    const before = d.info();
    _ = try d.samples(testing.io);
    // The slice handed out before the scan is still the profile's.
    try testing.expectEqualStrings("the header's profile", before.icc.?);
    const after = d.info();
    try testing.expectEqualStrings("the header's profile", after.icc.?);
    try testing.expectEqual(aperture.Info.ColourModel.Kind.ycbcr, after.colour_model.?.kind);
}

/// A segment of marker `m` holding `data`.
fn segment(comptime m: u8, comptime data: []const u8) []const u8 {
    return "\xFF" ++ [1]u8{m} ++ [2]u8{ 0, @intCast(2 + data.len) } ++ data;
}

/// An EXIF block of 300 pixels to the inch, and an orientation of 3 (a half
/// turn).
const photographed = "II\x2a\x00\x08\x00\x00\x00\x03\x00" ++
    "\x12\x01\x03\x00\x01\x00\x00\x00\x03\x00\x00\x00" ++
    "\x1a\x01\x05\x00\x01\x00\x00\x00\x2e\x00\x00\x00" ++
    "\x1b\x01\x05\x00\x01\x00\x00\x00\x2e\x00\x00\x00" ++
    "\x2c\x01\x00\x00\x01\x00\x00\x00";

test "a JPEG's density is JFIF's, or EXIF's where JFIF names no length, and its EXIF block is handed on" {
    const exif = comptime segment(0xE1, "Exif\x00\x00" ++ photographed);
    // JFIF 1.1, its unit and counts, no thumbnail.
    const jfif = struct {
        fn of(comptime density: *const [5]u8) []const u8 {
            return segment(0xE0, "JFIF\x00\x01\x01" ++ density ++ "\x00\x00");
        }
    }.of;
    const inch: aperture.Density = .{ .x = .literal(72), .y = .literal(96), .unit = .inch };
    const print: aperture.Density = .{ .x = .literal(300), .y = .literal(300), .unit = .inch };
    const Case = struct { head: []const u8, density: ?aperture.Density, exif: ?[]const u8 };
    for ([_]Case{
        .{ .head = comptime jfif("\x01\x00\x48\x00\x60"), .density = inch, .exif = null },
        .{ .head = comptime jfif("\x02\x00\x48\x00\x60"), .density = .{ .x = inch.x, .y = inch.y, .unit = .centimetre }, .exif = null },
        .{ .head = comptime jfif("\x00\x00\x02\x00\x01"), .density = .{ .x = .literal(2), .y = .literal(1), .unit = .aspect }, .exif = null },
        // Square pixels, a count of none, and a unit JFIF does not define.
        .{ .head = comptime jfif("\x00\x00\x01\x00\x01"), .density = null, .exif = null },
        .{ .head = comptime jfif("\x01\x00\x00\x00\x60"), .density = null, .exif = null },
        .{ .head = comptime jfif("\x03\x00\x48\x00\x60"), .density = null, .exif = null },
        .{ .head = comptime jfif("\x00\x00\x01\x00\x01") ++ exif, .density = print, .exif = photographed },
        .{ .head = comptime jfif("\x01\x00\x48\x00\x60") ++ exif, .density = inch, .exif = photographed },
        // The first of two is the file's; an APP1 of another kind is none.
        .{ .head = comptime segment(0xE1, "http://ns.adobe.com/xap/1.0/\x00<x/>") ++ exif ++ segment(0xE1, "Exif\x00\x00II"), .density = print, .exif = photographed },
    }) |c| {
        const file = try tiny(testing.allocator, c.head, 1, "");
        defer testing.allocator.free(file);
        var r: std.Io.Reader = .fixed(file);
        var d = try aperture.jpeg.Decoder.init(testing.allocator, &r, .{});
        defer d.deinit();
        const info = d.info();
        try testing.expectEqual(c.density, info.density);
        if (c.exif) |want| try testing.expectEqualSlices(u8, want, info.exif.?) else try testing.expectEqual(@as(?[]const u8, null), info.exif);
        try testing.expectEqual(if (c.exif == null) aperture.Orientation.normal else .rotate_180, info.orientation);
        try testing.checkAllAllocationFailures(testing.allocator, decodeOnce, .{file});
    }
}

/// One decode of `file`, for an allocator that fails.
fn decodeOnce(gpa: std.mem.Allocator, file: []const u8) !void {
    var r: std.Io.Reader = .fixed(file);
    var image = try aperture.decode(gpa, testing.io, &r, .rgb8, .{});
    image.deinit();
}

test "an ICC profile is its chunks joined, each once and in order; any other is dropped" {
    const Profile = struct { head: []const u8, icc: ?[]const u8 };
    for ([_]Profile{
        .{ .head = comptime iccSegment(1, 1, "whole"), .icc = "whole" },
        .{ .head = comptime iccSegment(1, 3, "one,") ++ iccSegment(2, 3, "two,") ++ iccSegment(3, 3, "three"), .icc = "one,two,three" },
        // One missing: between, at the end, at the start.
        .{ .head = comptime iccSegment(1, 3, "one,") ++ iccSegment(3, 3, "three"), .icc = null },
        .{ .head = comptime iccSegment(1, 2, "one,"), .icc = null },
        .{ .head = comptime iccSegment(2, 2, "two"), .icc = null },
        // Out of order, repeated, of another count, past the count.
        .{ .head = comptime iccSegment(1, 3, "one,") ++ iccSegment(3, 3, "three") ++ iccSegment(2, 3, "two,"), .icc = null },
        .{ .head = comptime iccSegment(1, 1, "whole") ++ iccSegment(1, 1, "again"), .icc = null },
        .{ .head = comptime iccSegment(1, 2, "one,") ++ iccSegment(2, 3, "two"), .icc = null },
        .{ .head = comptime iccSegment(1, 1, "whole") ++ iccSegment(2, 1, "more"), .icc = null },
        .{ .head = comptime iccSegment(0, 0, "none"), .icc = null },
    }) |c| {
        const file = try tiny(testing.allocator, c.head, 1, "");
        defer testing.allocator.free(file);
        var r: std.Io.Reader = .fixed(file);
        var d = try aperture.jpeg.Decoder.init(testing.allocator, &r, .{});
        defer d.deinit();
        const got = d.info().icc;
        if (c.icc) |want| try testing.expectEqualStrings(want, got.?) else try testing.expectEqual(@as(?[]const u8, null), got);
        _ = try d.samples(testing.io);
    }
}

test "joining an ICC profile's chunks allocates in proportion to them, and stops past 255" {
    // Chunks of 14 bytes, the first `count` a profile of 255 has or more.
    for ([_]usize{ 255, 1000 }) |count| {
        var head: std.ArrayList(u8) = .empty;
        defer head.deinit(testing.allocator);
        for (0..count) |i| {
            try head.appendSlice(testing.allocator, "\xFF\xE2\x00\x1EICC_PROFILE\x00");
            try head.appendSlice(testing.allocator, &.{ @intCast(@min(i + 1, 255)), 255 });
            try head.appendSlice(testing.allocator, &@as([14]u8, @splat(@truncate(i))));
        }
        const file = try tiny(testing.allocator, head.items, 1, "");
        defer testing.allocator.free(file);
        var counted: testing.FailingAllocator = .init(testing.allocator, .{});
        var r: std.Io.Reader = .fixed(file);
        var d = try aperture.jpeg.Decoder.init(counted.allocator(), &r, .{});
        defer d.deinit();
        if (count == 255) try testing.expectEqual(@as(usize, 255 * 14), d.info().icc.?.len) else try testing.expectEqual(@as(?[]const u8, null), d.info().icc);
        try testing.expect(counted.allocated_bytes < 4 * file.len);
    }
}

test "a sequential JPEG's scans are held to the scan limit, as a progressive one's are" {
    const limits: aperture.Limits = .{};
    for ([_]usize{ 1, 3, limits.scans.raw(), @as(usize, limits.scans.raw()) + 1 }) |scans| {
        const file = try tiny(testing.allocator, "", scans, "");
        defer testing.allocator.free(file);
        var diagnostic: aperture.Diagnostic = .{};
        var r: std.Io.Reader = .fixed(file);
        var d = try aperture.jpeg.Decoder.init(testing.allocator, &r, .{ .limits = limits, .diagnostic = &diagnostic });
        defer d.deinit();
        if (scans <= limits.scans.raw()) {
            const got = try d.samples(testing.io);
            try testing.expectEqual(@as(usize, 8 * 8 * 3), got.data.len);
        } else {
            try testing.expectError(error.TooLarge, d.samples(testing.io));
            try testing.expectEqual(aperture.Diagnostic.Reason.limit, diagnostic.reason);
        }
    }
}

/// Any bytes after SOI, and the corpus's files cut and flipped: decoded or
/// refused with a named error, never a crash, never past the memory limit.
fn anyBytes(all: []const [2][]const u8, case: *shakedown.Case) !void {
    const s = case.source;
    var input: []u8 = undefined;
    if (shakedown.gen.boolean(s)) {
        input = try shakedown.gen.string(s, case.gpa, .{ .kind = .bytes, .max_len = 400, .average = 80 });
        if (input.len >= 2 and shakedown.gen.boolean(s)) input[0..2].* = .{ 0xFF, 0xD8 };
    } else {
        input = try case.gpa.dupe(u8, all[shakedown.gen.intRange(s, usize, 0, all.len - 1)][1]);
        if (input.len > 0) for (0..shakedown.gen.intRange(s, usize, 0, 4)) |_| {
            input[shakedown.gen.intRange(s, usize, 0, input.len - 1)] ^= @as(u8, 1) << shakedown.gen.int(s, u3);
        };
        if (shakedown.gen.boolean(s)) input = input[0..shakedown.gen.intRange(s, usize, 0, input.len)];
    }
    var r: std.Io.Reader = .fixed(input);
    const limits: aperture.Limits = .{ .memory = .literal("16MiB") };
    const scale = shakedown.gen.oneOf(s, aperture.jpeg.Scale, std.enums.values(aperture.jpeg.Scale));
    var d = aperture.jpeg.Decoder.init(testing.allocator, &r, .{ .limits = limits, .scale = scale }) catch |err| switch (err) {
        error.Invalid, error.Unsupported, error.Truncated, error.TooLarge => return,
        else => return err,
    };
    defer d.deinit();
    var image = d.decode(testing.io, .rgb8) catch |err| switch (err) {
        error.Invalid, error.Unsupported, error.Truncated, error.TooLarge => return,
        else => return err,
    };
    image.deinit();
}

test "fuzz: any bytes and damaged JPEGs decode or are refused by name, within the memory limit" {
    const all = try records(testing.allocator);
    defer testing.allocator.free(all);
    try shakedown.check(testing.allocator, all, anyBytes, .{ .cases = 1500, .seed = 0x9a2 });
}
