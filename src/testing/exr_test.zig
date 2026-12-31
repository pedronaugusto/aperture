//! OpenEXR read: the light of files that OpenEXR's own library (OpenCV's, and
//! 3.5.5) and ffmpeg wrote, bit for bit but for DWAA and DWAB, whose cosines
//! round otherwise from one processor to another in that library too; and files
//! made here for what those never write.

const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const aperture = @import("../aperture.zig");
const exr = aperture.exr;

const Entry = struct { name: []const u8, file: []const u8, verdict: []const u8 };

const Corpus = struct {
    body: []const u8,

    fn open() Corpus {
        const all = @embedFile("light.corpus");
        return .{ .body = all[std.mem.find(u8, all, "\n\n").? + 2 ..] };
    }

    fn next(c: *Corpus) ?Entry {
        if (c.body.len == 0) return null;
        var fields: [3][]const u8 = undefined;
        for (&fields) |*f| {
            const n = std.mem.readInt(u32, c.body[0..4], .little);
            f.* = c.body[4..][0..n];
            c.body = c.body[4 + n ..];
        }
        return .{ .name = fields[0], .file = fields[1], .verdict = fields[2] };
    }
};

test "files OpenEXR and ffmpeg wrote are the light OpenEXR's library reads, bit for bit" {
    var corpus: Corpus = .open();
    var files: usize = 0;
    while (corpus.next()) |entry| {
        errdefer std.debug.print("{s}\n", .{entry.name});
        var r: std.Io.Reader = .fixed(entry.file);
        var got = try aperture.decodeFloat(testing.allocator, testing.io, &r, .rgba32f, .{});
        defer got.deinit();
        files += 1;
        if (std.mem.startsWith(u8, entry.name, "near ")) {
            try expectNear(entry.verdict, &got);
            continue;
        }
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(got.pixels, &digest, .{});
        var buf: [100]u8 = undefined;
        try testing.expectEqualStrings(entry.verdict, try std.mem.print(&buf, "{d} {d} {x}", .{ got.width.raw(), got.height.raw(), &digest }));
    }
    try testing.expectEqual(@as(usize, 33), files);
}

/// The sides and the halves of a verdict are the picture's, but for a sample in
/// a hundred that is a step of its coding away.
fn expectNear(verdict: []const u8, got: *const aperture.FloatImage) !void {
    try testing.expectEqual(std.mem.readInt(u32, verdict[0..4], .little), got.width.raw());
    try testing.expectEqual(std.mem.readInt(u32, verdict[4..8], .little), got.height.raw());
    const samples: []const f32 = @ptrCast(got.pixels);
    var apart: usize = 0;
    for (samples, 0..) |v, i| {
        const want: f32 = @as(f16, @bitCast(std.mem.readInt(u16, verdict[8 + 2 * i ..][0..2], .little)));
        if (v == want) continue;
        apart += 1;
        // No sample here is coded past 4, where a step is 1/512: e to 2.2 / 512.
        try testing.expectApproxEqAbs(want, v, @max(@abs(want) * 0.006, 1e-6));
    }
    try testing.expect(apart * 100 <= samples.len);
}

/// An OpenEXR put together a field at a time.
const File = struct {
    bytes: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,

    const Channel = struct { name: []const u8, sample: u32 = 2, every: [2]u32 = .{ 1, 1 } };
    const Header = struct {
        channels: []const Channel,
        data: [4]i32,
        display: ?[4]i32 = null,
        compression: u8 = 0,
        tiles: ?[9]u8 = null,
        kind: ?[]const u8 = null,
        name: ?[]const u8 = null,
        /// The entries of its table, whose values nothing reads.
        chunks: usize,
    };

    fn init(gpa: std.mem.Allocator, flags: u32) !File {
        var f: File = .{ .gpa = gpa };
        try f.bytes.appendSlice(gpa, "\x76\x2f\x31\x01");
        try f.int(u32, 2 | flags);
        return f;
    }

    fn deinit(f: *File) void {
        f.bytes.deinit(f.gpa);
    }

    fn int(f: *File, comptime T: type, v: T) !void {
        var b: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .little);
        try f.bytes.appendSlice(f.gpa, &b);
    }

    fn string(f: *File, s: []const u8) !void {
        try f.bytes.appendSlice(f.gpa, s);
        try f.bytes.append(f.gpa, 0);
    }

    fn attribute(f: *File, name: []const u8, kind: []const u8, value: []const u8) !void {
        try f.string(name);
        try f.string(kind);
        try f.int(u32, @intCast(value.len));
        try f.bytes.appendSlice(f.gpa, value);
    }

    fn box(f: *File, name: []const u8, v: [4]i32) !void {
        try f.attribute(name, "box2i", std.mem.asBytes(&[4]i32{ std.mem.nativeToLittle(i32, v[0]), std.mem.nativeToLittle(i32, v[1]), std.mem.nativeToLittle(i32, v[2]), std.mem.nativeToLittle(i32, v[3]) }));
    }

    fn header(f: *File, h: Header) !void {
        try f.attribute("comments", "string", "nothing reads this");
        var list: File = .{ .gpa = f.gpa };
        defer list.deinit();
        for (h.channels) |c| {
            try list.string(c.name);
            for ([_]u32{ c.sample, 0, c.every[0], c.every[1] }) |v| try list.int(u32, v);
        }
        try list.bytes.append(f.gpa, 0);
        try f.attribute("channels", "chlist", list.bytes.items);
        try f.attribute("compression", "compression", &.{h.compression});
        try f.box("dataWindow", h.data);
        try f.box("displayWindow", h.display orelse h.data);
        if (h.tiles) |t| try f.attribute("tiles", "tiledesc", &t);
        if (h.kind) |k| try f.attribute("type", "string", k);
        if (h.name) |n| try f.attribute("name", "string", n);
        try f.bytes.append(f.gpa, 0);
    }

    fn table(f: *File, chunks: usize) !void {
        for (0..chunks) |_| try f.int(u64, 0);
    }

    /// A block of 32-bit floats at `place`: a row, or a tile and its level.
    fn block(f: *File, place: []const i32, samples: []const f32) !void {
        for (place) |n| try f.int(i32, n);
        try f.int(u32, @intCast(samples.len * 4));
        for (samples) |s| try f.int(u32, @bitCast(s));
    }

    fn decode(f: *const File, options: exr.DecodeOptions) !aperture.FloatImage {
        var r: std.Io.Reader = .fixed(f.bytes.items);
        var d: exr.Decoder = try .init(testing.allocator, &r, options);
        defer d.deinit();
        return d.decodeFloat(testing.io, .rgba32f);
    }

    fn expect(f: *const File, options: exr.DecodeOptions, width: u32, want: []const [4]f32) !void {
        var got = try f.decode(options);
        defer got.deinit();
        try testing.expectEqual(width, got.width.raw());
        const pixels: []const [4]f32 = @ptrCast(got.pixels);
        try testing.expectEqualSlices([4]f32, want, pixels);
    }

    fn expectRefused(f: *const File, err: anyerror, reason: aperture.Diagnostic.Reason) !void {
        var why: aperture.Diagnostic = .{};
        try testing.expectError(err, f.decode(.{ .diagnostic = &why }));
        try testing.expectEqual(reason, why.reason);
    }
};

const rgb = [_]File.Channel{ .{ .name = "B" }, .{ .name = "G" }, .{ .name = "R" } };
const clear: [4]f32 = @splat(0);

/// Rows of 2 pixels at x -1 and 0, y -1 to 1, last first, each sample its row
/// and channel.
fn windowed(gpa: std.mem.Allocator, display: [4]i32) !File {
    var f: File = try .init(gpa, 0);
    errdefer f.deinit();
    try f.header(.{ .channels = &rgb, .data = .{ -1, -1, 0, 1 }, .display = display, .chunks = 3 });
    try f.table(3);
    for ([_]i32{ 1, -1, 0 }) |y| {
        const v: f32 = @floatFromInt(y);
        try f.block(&.{y}, &.{ v, v + 10, v + 20, v + 30, v + 40, v + 50 });
    }
    return f;
}

test "the picture is the display window, clear where there is no data, or the data window" {
    var f = try windowed(testing.allocator, .{ 0, 0, 1, 2 });
    defer f.deinit();
    // Pixel 0 of rows 0 and 1; the rest has no data.
    try f.expect(.{}, 2, &.{ .{ 50, 30, 10, 1 }, clear, .{ 51, 31, 11, 1 }, clear, clear, clear });
    try f.expect(.{ .window = .data }, 2, &.{ .{ 39, 19, -1, 1 }, .{ 49, 29, 9, 1 }, .{ 40, 20, 0, 1 }, .{ 50, 30, 10, 1 }, .{ 41, 21, 1, 1 }, .{ 51, 31, 11, 1 } });
    var apart = try windowed(testing.allocator, .{ 100, 100, 100, 101 });
    defer apart.deinit();
    try apart.expect(.{}, 1, &.{ clear, clear });
}

test "tiles of the first level are the picture, in any order, those of the others passed over" {
    var f: File = try .init(testing.allocator, 0x200);
    defer f.deinit();
    // 3 by 2 in tiles of 2, mipmaps rounded down: 2 tiles, then 1.
    const tiles = "\x02\x00\x00\x00\x02\x00\x00\x00\x01".*;
    try f.header(.{ .channels = &.{.{ .name = "Y" }}, .data = .{ 5, 5, 7, 6 }, .tiles = tiles, .chunks = 3 });
    const table_at = f.bytes.items.len;
    try f.table(3);
    try f.block(&.{ 1, 0, 0, 0 }, &.{ 3, 6 });
    try f.block(&.{ 0, 0, 1, 1 }, &.{9});
    const last = f.bytes.items.len;
    try f.block(&.{ 0, 0, 0, 0 }, &.{ 1, 2, 4, 5 });
    const want = [_]f32{ 1, 2, 3, 4, 5, 6 };
    var pixels: [6][4]f32 = undefined;
    for (&pixels, want) |*p, v| p.* = .{ v, v, v, 1 };
    try f.expect(.{}, 3, &pixels);

    // The same tile again, one outside, and one longer than it can be.
    std.mem.writeInt(i32, f.bytes.items[last..][0..4], 1, .little);
    try f.expectRefused(error.Invalid, .exr_block);
    std.mem.writeInt(i32, f.bytes.items[last..][0..4], 2, .little);
    try f.expectRefused(error.Invalid, .exr_block);
    std.mem.writeInt(i32, f.bytes.items[last..][0..4], 0, .little);
    std.mem.writeInt(u32, f.bytes.items[last + 16 ..][0..4], 17, .little);
    try f.expectRefused(error.Invalid, .exr_block);
    // Shorter, and nothing packed it.
    std.mem.writeInt(u32, f.bytes.items[last + 16 ..][0..4], 15, .little);
    try f.expectRefused(error.Invalid, .pixel_data);
    f.bytes.items.len = table_at + 20;
    try f.expectRefused(error.Truncated, .truncated);
}

test "a part of several, or a layer of channels, is asked for by its name" {
    var f: File = try .init(testing.allocator, 0x1000);
    defer f.deinit();
    const one: [4]i32 = .{ 0, 0, 0, 0 };
    try f.header(.{ .channels = &.{.{ .name = "Z" }}, .data = one, .kind = "deepscanline", .name = "deep", .chunks = 1 });
    try f.header(.{ .channels = &.{.{ .name = "Z" }}, .data = one, .kind = "scanlineimage", .name = "depth", .chunks = 1 });
    try f.header(.{ .channels = &.{ .{ .name = "A" }, .{ .name = "B" }, .{ .name = "G" }, .{ .name = "R" }, .{ .name = "glow.lamp.B" }, .{ .name = "glow.lamp.R" }, .{ .name = "id.x" }, .{ .name = "id.y" } }, .data = one, .kind = "scanlineimage", .name = "beauty", .chunks = 1 });
    try f.bytes.append(testing.allocator, 0);
    try f.table(3);
    try f.block(&.{ 2, 0 }, &.{ 0.5, 1, 2, 3, 4, 5, 6, 7 });
    // Deep: its part, row, three sizes, and the bytes of the first two.
    for ([_]i32{ 0, 0 }) |n| try f.int(i32, n);
    for ([_]u64{ 3, 2, 99 }) |n| try f.int(u64, n);
    try f.bytes.appendSlice(testing.allocator, "abcde");
    try f.block(&.{ 1, 0 }, &.{8});

    var r: std.Io.Reader = .fixed(f.bytes.items);
    var d: exr.Decoder = try .init(testing.allocator, &r, .{});
    defer d.deinit();
    try testing.expectEqual(@as(usize, 3), d.layers.len);
    for ([_][]const u8{ "depth", "beauty", "glow.lamp" }, d.layers) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expectEqual(aperture.Info.Float{ .format = .rgba32f }, d.info().float.?);

    // The first with colours, then each by name; a missing green is none.
    try f.expect(.{}, 1, &.{.{ 3, 2, 1, 0.5 }});
    try f.expect(.{ .layer = "beauty" }, 1, &.{.{ 3, 2, 1, 0.5 }});
    try f.expect(.{ .layer = "glow.lamp" }, 1, &.{.{ 5, 0, 4, 1 }});
    try f.expect(.{ .layer = "depth" }, 1, &.{.{ 8, 8, 8, 1 }});
    // Without a name, the first part's own channels.
    try f.expect(.{ .layer = "" }, 1, &.{.{ 8, 8, 8, 1 }});
    for ([_][]const u8{ "deep", "id", "glow", "lamp" }) |none| {
        var why: aperture.Diagnostic = .{};
        try testing.expectError(error.Unsupported, f.decode(.{ .layer = none, .diagnostic = &why }));
        try testing.expectEqual(aperture.Diagnostic.Reason.exr_channels, why.reason);
    }
}

test "luminance with its colour at every other pixel, and samples of 32-bit whole numbers" {
    var f: File = try .init(testing.allocator, 0);
    defer f.deinit();
    try f.header(.{ .channels = &.{ .{ .name = "BY", .every = .{ 2, 2 } }, .{ .name = "RY", .every = .{ 2, 2 } }, .{ .name = "Y" } }, .data = .{ 2, 0, 5, 1 }, .chunks = 2 });
    try f.table(2);
    // The second row first, which has no colour of its own.
    try f.block(&.{1}, &.{ 1, 1, 2, 0 });
    try f.block(&.{0}, &.{ 0, 0, 0, 1, 1, 1, 1, 1 });
    var got = try f.decode(.{});
    defer got.deinit();
    // No difference is gray; red's of 1 is twice as much red as light, half of
    // it between the two samples.
    try testing.expectEqual([4]f32{ 1, 1, 1, 1 }, got.view().get(0, 0));
    for ([_]struct { usize, usize, f32, f32 }{ .{ 1, 0, 1, 1.5 }, .{ 2, 0, 1, 2 }, .{ 3, 0, 1, 2 }, .{ 0, 1, 1, 1 }, .{ 2, 1, 2, 4 } }) |c| {
        const p = got.view().get(c[0], c[1]);
        try testing.expectEqual(c[3], p[0]);
        try testing.expectApproxEqAbs(c[2], p[0] * 0.2126 + p[1] * 0.7152 + p[2] * 0.0722, 1e-6);
    }
    try testing.expectEqual([4]f32{ 0, 0, 0, 1 }, got.view().get(3, 1));

    var whole: File = try .init(testing.allocator, 0);
    defer whole.deinit();
    try whole.header(.{ .channels = &.{.{ .name = "id", .sample = 0 }}, .data = .{ 0, 0, 1, 0 }, .chunks = 1 });
    try whole.table(1);
    try whole.block(&.{0}, &.{ @bitCast(@as(u32, 7)), @bitCast(@as(u32, 1 << 31)) });
    try whole.expect(.{}, 2, &.{ .{ 7, 7, 7, 1 }, .{ 0x1p31, 0x1p31, 0x1p31, 1 } });
}

test "a header that is not OpenEXR's, or asks for what is not read, is refused by name" {
    const gpa = testing.allocator;
    const Case = struct { anyerror, aperture.Diagnostic.Reason, u32, File.Header };
    const one: [4]i32 = .{ 0, 0, 0, 0 };
    const tiles = "\x01\x00\x00\x00\x01\x00\x00\x00\x00".*;
    for ([_]Case{
        .{ error.Unsupported, .exr_header, 1, .{ .channels = &rgb, .data = one, .chunks = 1 } },
        .{ error.Unsupported, .exr_header, 0x2000, .{ .channels = &rgb, .data = one, .chunks = 1 } },
        .{ error.Unsupported, .exr_kind, 0x800, .{ .channels = &rgb, .data = one, .kind = "deepscanline", .chunks = 1 } },
        .{ error.Unsupported, .exr_kind, 0, .{ .channels = &rgb, .data = one, .kind = "hologram", .chunks = 1 } },
        .{ error.Unsupported, .exr_compression, 0, .{ .channels = &rgb, .data = one, .compression = 10, .chunks = 1 } },
        .{ error.Unsupported, .exr_channels, 0, .{ .channels = &.{ .{ .name = "u" }, .{ .name = "v" } }, .data = one, .chunks = 1 } },
        .{ error.Invalid, .exr_channels, 0, .{ .channels = &.{}, .data = one, .chunks = 1 } },
        .{ error.Invalid, .exr_channels, 0, .{ .channels = &.{ .{ .name = "R" }, .{ .name = "G" } }, .data = one, .chunks = 1 } },
        .{ error.Invalid, .exr_channels, 0, .{ .channels = &.{ .{ .name = "R" }, .{ .name = "R" } }, .data = one, .chunks = 1 } },
        .{ error.Invalid, .exr_channels, 0, .{ .channels = &.{.{ .name = "R", .sample = 3 }}, .data = one, .chunks = 1 } },
        .{ error.Invalid, .exr_channels, 0, .{ .channels = &.{.{ .name = "R", .every = .{ 0, 1 } }}, .data = one, .chunks = 1 } },
        .{ error.Invalid, .exr_channels, 0, .{ .channels = &.{.{ .name = "R", .every = .{ 2, 1 } }}, .data = one, .chunks = 1 } },
        .{ error.Invalid, .exr_channels, 0x200, .{ .channels = &.{.{ .name = "R", .every = .{ 2, 2 } }}, .data = .{ 0, 0, 1, 1 }, .tiles = tiles, .chunks = 1 } },
        .{ error.Invalid, .exr_header, 0x200, .{ .channels = &rgb, .data = one, .chunks = 1 } },
        .{ error.Invalid, .exr_header, 0x200, .{ .channels = &rgb, .data = one, .tiles = "\x00\x00\x00\x00\x01\x00\x00\x00\x00".*, .chunks = 1 } },
        .{ error.Invalid, .exr_header, 0x200, .{ .channels = &rgb, .data = one, .tiles = "\x01\x00\x00\x00\x01\x00\x00\x00\x03".*, .chunks = 1 } },
        .{ error.Invalid, .exr_header, 0x1000, .{ .channels = &rgb, .data = one, .chunks = 1 } },
        .{ error.Invalid, .dimensions, 0, .{ .channels = &rgb, .data = .{ 0, 0, -1, 0 }, .display = one, .chunks = 1 } },
        .{ error.Invalid, .dimensions, 0, .{ .channels = &rgb, .data = one, .display = .{ std.math.minInt(i32), 0, std.math.maxInt(i32), 0 }, .chunks = 1 } },
        .{ error.TooLarge, .limit, 0, .{ .channels = &rgb, .data = .{ 0, 0, 1 << 20, 1 << 20 }, .display = one, .chunks = 1 } },
        .{ error.TooLarge, .limit, 0, .{ .channels = &rgb, .data = one, .display = .{ 0, 0, 1 << 20, 1 << 20 }, .chunks = 1 } },
    }) |case| {
        var f: File = try .init(gpa, case[2] & ~@as(u32, 1));
        defer f.deinit();
        if (case[2] & 1 != 0) f.bytes.items[4] = 3;
        try f.header(case[3]);
        try f.table(case[3].chunks);
        try f.block(&.{0}, &.{ 0, 0, 0 });
        errdefer std.debug.print("{t} {t}\n", .{ case[1], case[0] });
        try f.expectRefused(case[0], case[1]);
    }
    // Each attribute that every file has, under another name.
    for ([_][]const u8{ "channels", "compression", "dataWindow", "displayWindow" }) |name| {
        var f = try windowed(gpa, .{ 0, 0, 0, 0 });
        defer f.deinit();
        const at = std.mem.find(u8, f.bytes.items, name).?;
        f.bytes.items[at] ^= 0x20;
        try f.expectRefused(error.Invalid, .exr_header);
    }
}

test "channels past what a file may have, and more samples than the work allowed, are too large" {
    const gpa = testing.allocator;
    const many = try gpa.alloc(File.Channel, 4097);
    defer gpa.free(many);
    var names: [4097][5]u8 = undefined;
    for (many, &names, 0..) |*c, *name, i| {
        _ = try std.mem.print(name, "R{d:0>4}", .{i});
        c.* = .{ .name = name };
    }
    for ([_]usize{ 4096, 4097 }) |n| {
        var f: File = try .init(gpa, 0);
        defer f.deinit();
        try f.header(.{ .channels = many[0..n], .data = .{ 0, 0, 0, 0 }, .chunks = 1 });
        // No picture in them, or not so far.
        try if (n == 4096) f.expectRefused(error.Unsupported, .exr_channels) else f.expectRefused(error.TooLarge, .limit);
    }
    var f = try windowed(gpa, .{ 0, 0, 0, 0 });
    defer f.deinit();
    // Six pixels of three channels are four pixels' and a half.
    var got = try f.decode(.{ .limits = .{ .work = .fromRaw(4) } });
    got.deinit();
    try testing.expectError(error.TooLarge, f.decode(.{ .limits = .{ .work = .fromRaw(3) } }));
}

test "every cut of a file is refused, and every allocation of a decode gives back what it had" {
    var f = try windowed(testing.allocator, .{ 0, 0, 1, 2 });
    defer f.deinit();
    const whole = f.bytes.items;
    for (0..whole.len) |n| {
        f.bytes.items = whole[0..n];
        try f.expectRefused(error.Truncated, .truncated);
    }
    f.bytes.items = whole;
    var corpus: Corpus = .open();
    while (corpus.next()) |entry| {
        if (std.mem.find(u8, entry.name, "float") == null and std.mem.find(u8, entry.name, "dwa") == null) continue;
        try testing.checkAllAllocationFailures(testing.allocator, struct {
            fn run(gpa: std.mem.Allocator, file: []const u8) !void {
                var r: std.Io.Reader = .fixed(file);
                var got = try aperture.decodeFloat(gpa, testing.io, &r, .rgba16f, .{});
                got.deinit();
            }
        }.run, .{entry.file});
    }
}

/// A file of the corpus, or one made here, with bytes changed: light, or a
/// refusal by name, within the memory limit.
fn damaged(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const gen = shakedown.gen;
    var corpus: Corpus = .open();
    for (0..gen.intRange(s, usize, 0, 32)) |_| _ = corpus.next();
    var made = try windowed(testing.allocator, .{ 0, 0, 1, 2 });
    defer made.deinit();
    const file = try case.gpa.dupe(u8, if (gen.boolean(s)) corpus.next().?.file else made.bytes.items);
    // The header is where the numbers are.
    const early = gen.boolean(s);
    for (0..gen.intRange(s, usize, 1, 6)) |_| {
        const at = gen.intRange(s, usize, 4, if (early) @min(file.len - 1, 400) else file.len - 1);
        file[at] = if (gen.boolean(s)) gen.int(s, u8) else file[at] ^ (@as(u8, 1) << gen.int(s, u3));
    }
    var r: std.Io.Reader = .fixed(file);
    if (aperture.decodeFloat(testing.allocator, testing.io, &r, .rgba16f, .{ .limits = .{ .memory = .literal("16MiB") } })) |got| {
        var image = got;
        image.deinit();
    } else |err| switch (err) {
        error.Invalid, error.Truncated, error.TooLarge, error.Unsupported => {},
        else => return err,
    }
}

test "fuzz: damaged OpenEXRs are light or refused by name, within the memory limit" {
    try shakedown.check(testing.allocator, {}, damaged, .{ .cases = 4000, .seed = 0xe88 });
}
