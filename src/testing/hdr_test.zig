//! Radiance HDR read, held to files worked out by hand from the format and to
//! what OpenCV and ffmpeg write.

const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const aperture = @import("../aperture.zig");

fn light(gpa: std.mem.Allocator, file: []const u8, options: aperture.DecodeOptions) !aperture.FloatImage {
    var r: std.Io.Reader = .fixed(file);
    return aperture.decodeFloat(gpa, testing.io, &r, .rgba32f, options);
}

/// `file`'s pixels, row after row.
fn expectLight(file: []const u8, want: []const [4]f32) !void {
    var got = try light(testing.allocator, file, .{});
    defer got.deinit();
    const pixels: []const [4]f32 = @ptrCast(got.pixels);
    try testing.expectEqualSlices([4]f32, want, pixels);
}

fn expectRefused(err: anyerror, reason: aperture.Diagnostic.Reason, at: u64, file: []const u8) !void {
    var why: aperture.Diagnostic = .{};
    try testing.expectError(err, light(testing.allocator, file, .{ .diagnostic = &why }));
    try testing.expectEqual(reason, why.reason);
    try testing.expectEqual(at, why.offset.raw());
}

const head = "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n";

test "pixels are their mantissas by the exponent they share, whole or in runs of the one before" {
    const a: [4]f32 = .{ 1, 0.5, 0.25, 1 };
    const b: [4]f32 = .{ 255 * 0x1p119, 0, 1 * 0x1p119, 1 };
    const least: [4]f32 = .{ 1 * 0x1p-135, 2 * 0x1p-135, 0, 1 };
    const black: [4]f32 = .{ 0, 0, 0, 1 };
    // A mantissa of 128 at 129 is 1. The exponent 0 is black, whatever the
    // mantissas.
    try expectLight(head ++ "-Y 2 +X 3\n" ++ "\x80\x40\x20\x81" ++ "\xff\x00\x01\xff" ++ "\x01\x02\x00\x01" ++ "\x09\x09\x09\x00" ++ "\x01\x01\x01\x02", &.{ a, b, least, black, black, black });
    // Two runs, the second counting by 256: 1 + 3 + 256.
    var row: [260][4]f32 = undefined;
    @memset(&row, a);
    try expectLight(head ++ "-Y 1 +X 260\n" ++ "\x80\x40\x20\x81\x01\x01\x01\x03\x01\x01\x01\x01", &row);
}

test "a row by components is runs and bytes of each in turn" {
    var row: [8][4]f32 = undefined;
    for (&row, 0..) |*p, x| p.* = .{ 1, @as(f32, @floatFromInt(x)) / 128, if (x < 3) 0 else 1, 1 };
    try expectLight(head ++ "-Y 1 +X 8\n" ++ "\x02\x02\x00\x08" ++ "\x88\x80" ++ "\x08\x00\x01\x02\x03\x04\x05\x06\x07" ++ "\x83\x00\x01\x80\x84\x80" ++ "\x88\x81", &row);
}

test "the header's lines: exposure, primaries and the way the rows run" {
    const Case = struct { []const u8, aperture.Orientation };
    for ([_]Case{
        .{ "-Y 1 +X 2", .normal },
        .{ "-Y 1 -X 2", .mirror_horizontal },
        .{ "+Y 1 -X 2", .rotate_180 },
        .{ "+Y 1 +X 2", .mirror_vertical },
        .{ "+X 1 -Y 2", .transpose },
        .{ "-X 1 -Y 2", .rotate_90 },
        .{ "-X 1 +Y 2", .transverse },
        .{ "+X 1 +Y 2", .rotate_270 },
    }) |case| {
        const file = try std.mem.concat(testing.allocator, u8, &.{ "#?RGBE\nmade by hand\nEXPOSURE= 2\nEXPOSURE=0.25\nEXPOSURE=none\nPRIMARIES=0.7 0.3 0.2 0.7 0.1 0.05 0.3127 0.329\n\n", case[0], "\n\x80\x40\x20\x81\x01\x01\x01\x01" });
        defer testing.allocator.free(file);
        var r: std.Io.Reader = .fixed(file);
        var d: aperture.hdr.Decoder = try .init(testing.allocator, &r, .{});
        defer d.deinit();
        const info = d.info();
        try testing.expectEqual(aperture.Format.hdr, info.format);
        try testing.expectEqual(case[1], info.orientation);
        try testing.expectEqual([2]u32{ 2, 1 }, [2]u32{ info.width.raw(), info.height.raw() });
        try testing.expectEqual(@as(f32, 0.5), d.exposure);
        const own: aperture.Info.Colour.Primaries = .{ .red = .{ 70000, 30000 }, .green = .{ 20000, 70000 }, .blue = .{ 10000, 5000 }, .white = .{ 31270, 32900 } };
        try testing.expectEqualDeep(@as(?aperture.Info.Float, .{ .format = .rgba32f, .primaries = own }), info.float);
        // What `decode` gives is encoded, in the file's own primaries.
        try testing.expectEqualDeep(aperture.Info.Colour{ .srgb_curve = true, .primaries = own }, info.colour);
        var image = try d.decode(testing.io, .rgb8);
        defer image.deinit();
        try testing.expectEqualSlices(u8, &.{ 255, 188, 137, 255, 188, 137 }, image.pixels);
        try testing.expectError(error.Truncated, d.decode(testing.io, .rgb8));
        try testing.expectError(error.Truncated, d.decodeFloat(testing.io, .rgba16f));
    }
}

test "a header or a row that is not as Radiance has it is refused where it is" {
    const h = head.len;
    try expectRefused(error.Invalid, .hdr_format, 11, "#?RADIANCE\nFORMAT=rgb\n\n-Y 1 +X 1\n\x00\x00\x00\x00");
    try expectRefused(error.Unsupported, .hdr_format, 11, "#?RADIANCE\nFORMAT=32-bit_rle_xyze\n\n-Y 1 +X 1\n\x00\x00\x00\x00");
    for ([_][]const u8{ "", "-Y 1", "-Y 1 +X", "-Y 1 +Y 1", "-Y -1 +X 1", "-Y 1 +X 1 1", "Y 1 X 1", "-Y 9999999999 +X 1" }) |size| {
        const file = try std.mem.concat(testing.allocator, u8, &.{ head, size, "\n\x00\x00\x00\x00" });
        defer testing.allocator.free(file);
        try expectRefused(error.Invalid, .hdr_header, h, file);
    }
    try expectRefused(error.Invalid, .dimensions, h, head ++ "-Y 0 +X 1\n");
    try expectRefused(error.TooLarge, .limit, h, head ++ "-Y 16777216 +X 16777216\n");
    // A run of none, before any pixel, past the row.
    try expectRefused(error.Invalid, .hdr_row, h + 14, head ++ "-Y 1 +X 2\n\x05\x05\x05\x80\x01\x01\x01\x00");
    try expectRefused(error.Invalid, .hdr_row, h + 10, head ++ "-Y 1 +X 2\n\x01\x01\x01\x01");
    try expectRefused(error.Invalid, .hdr_row, h + 14, head ++ "-Y 1 +X 2\n\x05\x05\x05\x80\x01\x01\x01\x02");
    // By components: another width, a count of none, a run past the row.
    try expectRefused(error.Invalid, .hdr_row, h + 10, head ++ "-Y 1 +X 8\n\x02\x02\x00\x09");
    try expectRefused(error.Invalid, .hdr_row, h + 14, head ++ "-Y 1 +X 8\n\x02\x02\x00\x08\x00");
    try expectRefused(error.Invalid, .hdr_row, h + 14, head ++ "-Y 1 +X 8\n\x02\x02\x00\x08\x89\x00");
    // The header longer than the metadata limit, without an end.
    var why: aperture.Diagnostic = .{};
    const long = "#?RGBE\n" ++ @as([500]u8, @splat('x'));
    try testing.expectError(error.TooLarge, light(testing.allocator, long, .{ .diagnostic = &why, .limits = .{ .metadata = .fromRaw(300) } }));
    try testing.expectEqual(aperture.Diagnostic.Reason.limit, why.reason);
    try expectRefused(error.Truncated, .truncated, long.len, long);
}

const whole = head ++ "-Y 2 +X 9\n" ++ "\x02\x02\x00\x09" ++ "\x89\x80\x89\x40\x05\x01\x02\x03\x04\x05\x84\x00\x89\x81" ++ "\x80\x40\x20\x81\x01\x01\x01\x08";

test "every cut of a file is refused, and every allocation of a decode gives back what it had" {
    for (0..whole.len) |n| {
        var why: aperture.Diagnostic = .{};
        if (n < 11) {
            try testing.expectError(error.Invalid, light(testing.allocator, whole[0..n], .{ .diagnostic = &why }));
        } else try testing.expectError(error.Truncated, light(testing.allocator, whole[0..n], .{ .diagnostic = &why }));
    }
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var got = try light(gpa, whole, .{});
            got.deinit();
        }
    }.run, .{});
}

test "any other image is light by sRGB's curve, and held to the memory limit" {
    const gpa = testing.allocator;
    var file: std.Io.Writer.Allocating = .init(gpa);
    defer file.deinit();
    try aperture.png.encode(gpa, &file.writer, .{ .width = .literal(2), .height = .literal(1), .format = .rgba8, .stride = .fromRaw(8), .pixels = &.{ 255, 0, 188, 255, 255, 255, 255, 51 } }, .{});
    var got = try light(gpa, file.written(), .{});
    defer got.deinit();
    const p = got.view().get(0, 0);
    try testing.expectEqual([2]f32{ 1, 0 }, p[0..2].*);
    try testing.expectApproxEqAbs(@as(f32, 0.5), p[2], 0.004);
    for (got.view().get(1, 0)) |c| try testing.expectApproxEqAbs(@as(f32, 0.2), c, 1e-6);
    try testing.expectError(error.TooLarge, light(gpa, file.written(), .{ .limits = .{ .memory = .fromRaw(31) } }));
}

/// Any bytes after a good header, or a good file changed: light or a refusal,
/// within the memory limit.
fn anyBytes(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const gen = shakedown.gen;
    var file: std.ArrayList(u8) = .empty;
    if (gen.boolean(s)) {
        try file.appendSlice(case.gpa, head);
        try file.print(case.gpa, "-Y {d} +X {d}\n", .{ gen.intRange(s, u32, 1, 5), gen.intRange(s, u32, 1, 40) });
        if (gen.boolean(s)) try file.appendSlice(case.gpa, "\x02\x02\x00");
        try file.appendSlice(case.gpa, try gen.string(s, case.gpa, .{ .kind = .bytes, .max_len = 300, .average = 120 }));
    } else {
        try file.appendSlice(case.gpa, whole);
        for (0..gen.intRange(s, usize, 1, 4)) |_| file.items[gen.intRange(s, usize, 11, file.items.len - 1)] ^= gen.int(s, u8);
    }
    const options: aperture.DecodeOptions = .{ .limits = .{ .memory = .literal("8MiB") } };
    if (light(testing.allocator, file.items, options)) |got| {
        var image = got;
        image.deinit();
    } else |err| switch (err) {
        error.Invalid, error.Truncated, error.TooLarge, error.Unsupported => {},
        else => return err,
    }
}

test "fuzz: any bytes and damaged HDRs are light or refused by name, within the memory limit" {
    try shakedown.check(testing.allocator, {}, anyBytes, .{ .cases = 3000, .seed = 0x4d6 });
}
