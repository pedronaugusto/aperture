//! A JPEG turned, mirrored or cut without loss, as libjpeg-turbo's transupp.c
//! does it: its coefficients read, their blocks moved, each one's rows and
//! columns swapped and the odd ones negated as its samples are turned, and the
//! same coefficients written anew. No sample is made, so none is rounded.
//!
//! A block can be moved but not split. So a side to be mirrored has to end where
//! an MCU does, or its last part is left out; and a cut starts where an MCU does.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const Image = @import("../Image.zig");
const Info = @import("../Info.zig");
const Limits = @import("../Limits.zig");
const Diagnostic = @import("../Diagnostic.zig");
const exif = @import("../exif.zig");
const markers = @import("markers.zig");
const decode = @import("decode.zig");
const encode = @import("encode.zig");

/// What becomes of the last part of a side that is to be mirrored and does not
/// end where an MCU does: up to 7 pixels, or up to 31 where chroma has less
/// resolution.
pub const Edge = enum {
    /// Nothing is written: `error.NotWhole`.
    refuse,
    /// It is left out.
    trim,
};

/// What is kept of what a file says beside its pixels. How its samples are to be
/// read as colour is kept always.
pub const Metadata = enum {
    /// Every application segment and comment before the pixels, as it stands. Not
    /// JFIF's own thumbnail, nor a list of the pictures after this one, which
    /// are not written.
    all,
    /// The ICC profile.
    profile,
    none,
};

pub const Options = struct {
    limits: Limits = .{},
    /// Where the input was refused and why.
    diagnostic: ?*Diagnostic = null,
    /// How the picture is turned, as `aperture.orient` turns pixels.
    turn: Info.Orientation = .normal,
    /// The picture is first turned the way its EXIF block says it is seen, and the
    /// block then says `.normal`. False, `turn` is of the pixels as stored, and
    /// the block is left as it is.
    upright: bool = true,
    /// The part of the turned picture that is written, null for all of it. Its left
    /// and top are moved out to where an MCU starts.
    crop: ?Image.Rect = null,
    edge: Edge = .refuse,
    metadata: Metadata = .all,
    /// Huffman tables made for the picture, or the standard ones; progressive
    /// scans have their own always.
    optimize: bool = true,
    /// Progressive scans or one; null for what the file has.
    progressive: ?bool = null,
    restart: encode.Restart = .none,
};

pub const Error = decode.InitError || decode.ReadError || error{
    WriteFailed,
    /// A side to be mirrored does not end where an MCU does, and `edge` is
    /// `.refuse`; or it is shorter than one.
    NotWhole,
    /// `crop` is empty, or reaches past the turned picture.
    OutOfBounds,
};

/// Rows and columns swapped, then the columns mirrored, and the rows.
const Turn = struct {
    swap: bool = false,
    across: bool = false,
    down: bool = false,

    fn of(o: Info.Orientation) Turn {
        return switch (o) {
            .normal => .{},
            .mirror_horizontal => .{ .across = true },
            .rotate_180 => .{ .across = true, .down = true },
            .mirror_vertical => .{ .down = true },
            .transpose => .{ .swap = true },
            .rotate_90 => .{ .swap = true, .across = true },
            .transverse => .{ .swap = true, .across = true, .down = true },
            .rotate_270 => .{ .swap = true, .down = true },
        };
    }

    /// `t`, and `next` of what it gives.
    fn then(t: Turn, next: Turn) Turn {
        const across, const down = if (next.swap) .{ t.down, t.across } else .{ t.across, t.down };
        return .{ .swap = t.swap != next.swap, .across = across != next.across, .down = down != next.down };
    }

    /// The coefficients of the block that `b`'s samples make, turned.
    fn block(t: Turn, b: *const [64]i16, out: *[64]i16) void {
        for (0..8) |row| for (0..8) |col| {
            const v = if (t.swap) b[(col * 8) + row] else b[(row * 8) + col];
            // An odd one is of a wave that is its own negative, mirrored.
            const negated = (t.across and col % 2 == 1) != (t.down and row % 2 == 1);
            out[(row * 8) + col] = if (negated) -%v else v;
        };
    }
};

/// Read a JPEG from `reader` and write it to `writer` turned and cut, without loss:
/// the part of the turned picture that was written is returned. A file is held
/// whole in coefficients, two bytes a sample, and its largest component twice.
/// `io` is checked for a cancel as a decode checks it.
pub fn transform(gpa: Allocator, io: Io, reader: *Io.Reader, writer: *Io.Writer, options: Options) Error!Image.Rect {
    var d: decode.Decoder = try .open(gpa, reader, .{ .limits = options.limits, .diagnostic = options.diagnostic }, true);
    defer d.deinit();
    const info = d.info();
    const turn: Turn = if (options.upright) Turn.of(info.orientation).then(.of(options.turn)) else .of(options.turn);

    // The components as they are written, and the pixels of an MCU of them.
    var all: [4]encode.Component = undefined;
    const comps = all[0..d.count];
    var tables: [4][64]u16 = undefined;
    var mcu: [2]u32 = .{ 8, 8 };
    for (d.components[0..d.count], comps, 0..) |c, *o, i| {
        const h: u8, const v: u8 = if (comps.len == 1) .{ 1, 1 } else if (turn.swap) .{ c.v, c.h } else .{ c.h, c.v };
        o.* = .{ .id = c.id, .h = h, .v = v, .table = switch (info.colour_model.?.kind) {
            .ycbcr => @intFromBool(i > 0),
            .ycck => @intFromBool(i == 1 or i == 2),
            .gray, .rgb, .cmyk => 0,
        } };
        mcu = .{ @max(mcu[0], 8 * @as(u32, h)), @max(mcu[1], 8 * @as(u32, v)) };
    }

    const stored = [2]u32{ d.width.raw(), d.height.raw() };
    var size: [2]u32 = if (turn.swap) .{ stored[1], stored[0] } else stored;
    for (&size, mcu, [2]bool{ turn.across, turn.down }) |*side, step, mirrored| {
        if (!mirrored or side.* % step == 0) continue;
        if (options.edge == .refuse or side.* < step) return error.NotWhole;
        side.* -= side.* % step;
    }
    const asked: Image.Rect = options.crop orelse .{ .x = 0, .y = 0, .width = size[0], .height = size[1] };
    if (asked.width == 0 or asked.height == 0 or asked.x >= size[0] or asked.y >= size[1]) return error.OutOfBounds;
    if (asked.width > size[0] - asked.x or asked.height > size[1] - asked.y) return error.OutOfBounds;
    const left = asked.x % mcu[0];
    const top = asked.y % mcu[1];
    const part: Image.Rect = .{ .x = asked.x - left, .y = asked.y - top, .width = asked.width + left, .height = asked.height + top };

    try d.coefficients(io);
    const mcus = encode.layOut(comps, .{ part.width, part.height });
    defer for (comps) |c| gpa.free(c.coefs);
    for (d.components[0..d.count], comps) |*from, *to| {
        const n = @as(usize, to.padded_w) * to.padded_h;
        d.budget.consume(n * @sizeOf([64]i16)) catch return d.src.fail(error.TooLarge, .limit, d.src.offset);
        to.coefs = try gpa.alloc([64]i16, n);
        // The first block of the part, and the last of a side that is mirrored.
        const first = [2]u32{ part.x / mcu[0] * to.h, part.y / mcu[1] * to.v };
        const last = [2]u32{ (size[0] / mcu[0] * to.h) -| 1, (size[1] / mcu[1] * to.v) -| 1 };
        for (0..to.blocks_h) |y| {
            if (y % 16 == 0) try io.checkCancel();
            for (0..to.blocks_w) |x| {
                const at = [2]usize{
                    if (turn.across) last[0] - first[0] - x else first[0] + x,
                    if (turn.down) last[1] - first[1] - y else first[1] + y,
                };
                const col, const row = if (turn.swap) .{ at[1], at[0] } else at;
                turn.block(from.coefs[((row * from.blocks_w) + col) * 64 ..][0..64], &to.coefs[(y * to.padded_w) + x]);
            }
        }
        encode.pad(to);
        gpa.free(from.coefs);
        from.coefs = &.{};
    }

    // Each component's steps under the number the file has them by, unless those
    // of another, defined anew since, are.
    var taken: [4]bool = @splat(false);
    for (d.components[0..d.count], comps) |c, *o| {
        var steps: [64]u16 = undefined;
        const given = c.quant orelse @as([64]u16, @splat(1));
        for (0..8) |row| for (0..8) |col| {
            steps[(row * 8) + col] = if (turn.swap) given[(col * 8) + row] else given[(row * 8) + col];
        };
        var place: u2 = @truncate(c.tq);
        while (taken[place] and !std.mem.eql(u16, &tables[place], &steps)) place +%= 1;
        taken[place] = true;
        tables[place] = steps;
        o.quant = place;
    }
    const frame: encode.Frame = .{
        .size = .{ part.width, part.height },
        .mcus = mcus,
        .quant = &tables,
        .optimize = options.optimize,
        .progressive = options.progressive orelse d.progressive,
        .restart = options.restart,
    };
    // A file may hold what no samples of 8 bits come to, and no code is for.
    if (!encode.codable(comps, frame)) return d.src.fail(error.Invalid, .pixel_data, d.src.offset);

    try writer.writeAll(&.{ 0xff, markers.soi });
    if (d.jfif) {
        var density = d.density;
        if (density) |*held| if (turn.swap) std.mem.swap(@TypeOf(held.x), &held.x, &held.y);
        const field = encode.Density.of(density) catch aegis.assert.never("a density read from JFIF's fields fits them");
        try field.write(writer);
    }
    try writeSegments(&d, writer, options);
    try encode.writeFrame(writer, comps, frame);
    return part;
}

/// The file's own segments that `options.metadata` keeps.
fn writeSegments(d: *decode.Decoder, writer: *Io.Writer, options: Options) Io.Writer.Error!void {
    var rest: []u8 = d.segments.?.items;
    while (rest.len > 0) {
        const segment = rest[0 .. 1 + @as(usize, std.mem.readInt(u16, rest[1..3], .big))];
        rest = rest[segment.len..];
        const data = segment[3..];
        const kept = switch (segment[0]) {
            0xE0 => false,
            // Adobe's says how the samples are colour.
            0xEE => options.metadata == .all or std.mem.startsWith(u8, data, "Adobe"),
            0xE2 => if (std.mem.startsWith(u8, data, "ICC_PROFILE\x00")) options.metadata != .none else options.metadata == .all and !std.mem.startsWith(u8, data, "MPF\x00"),
            else => options.metadata == .all,
        };
        if (!kept) continue;
        if (options.upright and segment[0] == 0xE1 and std.mem.startsWith(u8, data, exif.prefix)) _ = exif.setOrientation(data[exif.prefix.len..], .normal);
        try writer.writeByte(0xff);
        try writer.writeAll(segment);
    }
}

test "a turn and another after it are the one turn that the two come to" {
    const orient = @import("../orient.zig");
    const testing = std.testing;
    for (std.enums.values(Info.Orientation)) |first| for (std.enums.values(Info.Orientation)) |second| {
        // A square of pixels that all differ, turned twice.
        var px = [3][9]u8{ .{ 0, 1, 2, 3, 4, 5, 6, 7, 8 }, undefined, undefined };
        for ([_]Info.Orientation{ first, second }, 0..) |o, i| {
            const src: Image.View = .{ .width = .literal(3), .height = .literal(3), .format = .gray8, .stride = .fromRaw(3), .pixels = &px[i] };
            try orient.orient(.{ .width = .literal(3), .height = .literal(3), .format = .gray8, .stride = .fromRaw(3), .pixels = &px[i + 1] }, src, o);
        }
        const both = Turn.of(first).then(.of(second));
        for (0..3) |y| for (0..3) |x| {
            const col, const row = .{ if (both.across) 2 - x else x, if (both.down) 2 - y else y };
            try testing.expectEqual(px[2][(y * 3) + x], px[0][if (both.swap) (col * 3) + row else (row * 3) + col]);
        };
    };
}

test "components of too many blocks for one MCU are written a scan each, and any coefficient that no code is for is refused" {
    const testing = std.testing;
    const gpa = testing.allocator;
    // MCUs of 16, 4 and 1 blocks.
    var comps = [3]encode.Component{
        .{ .id = 1, .h = 4, .v = 4, .table = 0 },
        .{ .id = 2, .h = 2, .v = 2, .table = 1, .quant = 1 },
        .{ .id = 3, .h = 1, .v = 1, .table = 1, .quant = 1 },
    };
    var prng: std.Random.DefaultPrng = .init(0x3a1);
    const size = [2]u32{ 70, 41 };
    const mcus = encode.layOut(&comps, size);
    defer for (&comps) |*c| gpa.free(c.coefs);
    for (&comps) |*c| {
        c.coefs = &.{};
        c.coefs = try gpa.alloc([64]i16, @as(usize, c.padded_w) * c.padded_h);
        for (c.coefs) |*b| for (b) |*v| {
            v.* = if (prng.random().uintLessThan(u8, 8) == 0) prng.random().intRangeAtMost(i16, -1023, 1023) else 0;
        };
    }
    const steps = [2][64]u16{ @splat(3), @splat(300) };
    for ([_]bool{ false, true }) |progressive| for ([_]encode.Restart{ .none, .{ .rows = 1 }, .{ .mcus = 3 } }) |restart| {
        const frame: encode.Frame = .{ .size = size, .mcus = mcus, .quant = &steps, .optimize = false, .progressive = progressive, .restart = restart };
        try testing.expect(encode.codable(&comps, frame));
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try out.writer.writeAll(&.{ 0xff, markers.soi });
        try encode.writeFrame(&out.writer, &comps, frame);
        var r: Io.Reader = .fixed(out.written());
        var d: decode.Decoder = try .init(gpa, &r, .{});
        defer d.deinit();
        try d.coefficients(testing.io);
        for (d.components[0..3], &comps) |got, want| {
            try testing.expectEqualSlices(u16, &steps[want.quant], &got.quant.?);
            for (0..want.blocks_h) |y| for (0..want.blocks_w) |x| {
                try testing.expectEqualSlices(i16, &want.coefs[(y * want.padded_w) + x], got.coefs[((y * got.blocks_w) + x) * 64 ..][0..64]);
            };
        }
    };
    const frame: encode.Frame = .{ .size = size, .mcus = mcus, .quant = &steps, .optimize = true, .progressive = false, .restart = .none };
    const block = &comps[2].coefs[0];
    const held = block.*;
    for ([_]struct { usize, i16, bool }{ .{ 5, 1023, true }, .{ 5, -1024, false }, .{ 63, std.math.minInt(i16), false }, .{ 0, 2047, true }, .{ 0, -2048, false } }) |c| {
        block.* = held;
        block[c[0]] = c[1];
        // The next one's difference from it is in reach.
        if (c[2] and c[0] == 0) comps[2].coefs[1][0] = c[1];
        if (c[2] and c[0] == 0) comps[2].coefs[2][0] = 0;
        try testing.expectEqual(c[2], encode.codable(&comps, frame));
    }
}
