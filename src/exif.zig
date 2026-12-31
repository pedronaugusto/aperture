//! What aperture reads of an EXIF block, which is TIFF's structure (PNG's
//! eXIf, JPEG's APP1 after its "Exif\0\0", a WebP's EXIF chunk): the header's
//! byte order, the first directory, and of its entries the orientation (tag
//! 0x0112) and the resolution (0x011A, 0x011B and its unit, 0x0128). Every
//! offset is checked against the block; a block that does not hold a tag as
//! EXIF 3.0's section 4.6.5 has it says nothing of it.

const std = @import("std");
const Info = @import("Info.zig");

/// What JPEG, and many a WebP, put before the block.
pub const prefix = "Exif\x00\x00";

/// TIFF's field types that are read: 16 bits, and two 32-bit numbers, one over
/// the other, elsewhere in the block.
const Type = enum(u16) { short = 3, rational = 5 };

/// A block's first directory.
const Directory = struct {
    block: []const u8,
    endian: std.lang.Endian,
    /// Its entries, 12 bytes each: a tag, a type, a count and a value, or
    /// the offset of one longer than 4 bytes.
    entries: []const u8,

    fn of(block: []const u8) ?Directory {
        if (block.len < 8) return null;
        const endian: std.lang.Endian = if (std.mem.eql(u8, block[0..2], "II")) .little else if (std.mem.eql(u8, block[0..2], "MM")) .big else return null;
        if (std.mem.readInt(u16, block[2..4], endian) != 42) return null;
        const at: usize = std.mem.readInt(u32, block[4..8], endian);
        if (at > block.len - 2) return null;
        const count: usize = std.mem.readInt(u16, block[at..][0..2], endian);
        if (count > (block.len - at - 2) / 12) return null;
        return .{ .block = block, .endian = endian, .entries = block[at + 2 ..][0 .. count * 12] };
    }

    /// The value field of `tag`'s entry; null without one, or where the
    /// first is not one value of `kind`.
    fn value(d: Directory, tag: u16, kind: Type) ?*const [4]u8 {
        var rest = d.entries;
        while (rest.len > 0) : (rest = rest[12..]) {
            if (std.mem.readInt(u16, rest[0..2], d.endian) != tag) continue;
            if (std.mem.readInt(u16, rest[2..4], d.endian) != @backingInt(kind) or std.mem.readInt(u32, rest[4..8], d.endian) != 1) return null;
            return rest[8..12];
        }
        return null;
    }

    fn short(d: Directory, tag: u16) ?u16 {
        const v = d.value(tag, .short) orelse return null;
        return std.mem.readInt(u16, v[0..2], d.endian);
    }

    /// A rational to the nearest whole number.
    fn ratio(d: Directory, tag: u16) ?u32 {
        const v = d.value(tag, .rational) orelse return null;
        const at: usize = std.mem.readInt(u32, v, d.endian);
        if (at > d.block.len - 8) return null;
        const above: u64 = std.mem.readInt(u32, d.block[at..][0..4], d.endian);
        const below: u64 = std.mem.readInt(u32, d.block[at + 4 ..][0..4], d.endian);
        if (below == 0) return null;
        return std.math.cast(u32, (above + below / 2) / below);
    }
};

/// The orientation the block names, or null where it names none or none
/// EXIF defines.
pub fn orientation(block: []const u8) ?Info.Orientation {
    const d = Directory.of(block) orelse return null;
    const v = d.short(0x0112) orelse return null;
    if (v < 1 or v > 8) return null;
    return @fromBackingInt(@intCast(v - 1));
}

/// Sets the orientation `block` names to `to`, in place: `.normal` for pixels
/// that were turned as it said (`orient`), before both are written. False where
/// it names none, which every reader takes as `.normal`.
pub fn setOrientation(block: []u8, to: Info.Orientation) bool {
    const d = Directory.of(block) orelse return false;
    const v = d.value(0x0112, .short) orelse return false;
    const at = @intFromPtr(v) - @intFromPtr(block.ptr);
    std.mem.writeInt(u16, block[at..][0..2], @as(u16, @backingInt(to)) + 1, d.endian);
    return true;
}

/// Whether `block` starts as an EXIF block does: TIFF's header, with a first
/// directory in it.
pub fn suits(block: []const u8) bool {
    return Directory.of(block) != null;
}

/// The density the block names, its counts to the nearest whole one. Without
/// a unit it is to the inch, as EXIF has it.
fn density(block: []const u8) ?Info.Density {
    const d = Directory.of(block) orelse return null;
    const unit: Info.Density.Unit = switch (d.short(0x0128) orelse 2) {
        1 => .aspect,
        2 => .inch,
        3 => .centimetre,
        else => return null,
    };
    return Info.Density.stored(d.ratio(0x011A) orelse return null, d.ratio(0x011B) orelse return null, unit);
}

/// A file's density: its format's `own` field where that names a length, else
/// its EXIF block's, else what its own says of a pixel's shape.
pub fn densityBeside(own: ?Info.Density, block: ?[]const u8) ?Info.Density {
    if (own) |o| if (o.unit != .aspect) return o;
    return density(block orelse return own) orelse own;
}

/// `payload` from its block's byte order on, the prefix some writers put
/// before it left out.
pub fn unwrapped(payload: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, payload, prefix)) payload[prefix.len..] else payload;
}

test "orientation from either byte order; malformed blocks say nothing" {
    const testing = std.testing;
    const le = [_]u8{ 'I', 'I', 42, 0, 8, 0, 0, 0, 1, 0, 0x12, 0x01, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0 };
    try testing.expectEqual(@as(?Info.Orientation, .rotate_90), orientation(&le));
    const be = [_]u8{ 'M', 'M', 0, 42, 0, 0, 0, 8, 0, 1, 0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 3, 0, 0 };
    try testing.expectEqual(@as(?Info.Orientation, .rotate_180), orientation(&be));
    try testing.expectEqual(@as(?Info.Orientation, null), orientation(le[0..12]));
    var bad = le;
    bad[18] = 9;
    try testing.expectEqual(@as(?Info.Orientation, null), orientation(&bad));
    var far = le;
    far[4] = 200;
    try testing.expectEqual(@as(?Info.Orientation, null), orientation(&far));
}

test "an orientation is set in place, where there is one" {
    const testing = std.testing;
    for ([_][22]u8{
        .{ 'I', 'I', 42, 0, 8, 0, 0, 0, 1, 0, 0x12, 0x01, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0 },
        .{ 'M', 'M', 0, 42, 0, 0, 0, 8, 0, 1, 0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0 },
    }) |given| {
        var block = given;
        try testing.expect(suits(&block));
        for (std.enums.values(Info.Orientation)) |to| {
            try testing.expect(setOrientation(&block, to));
            try testing.expectEqual(@as(?Info.Orientation, to), orientation(&block));
        }
        // The value's two bytes alone changed.
        try testing.expectEqualSlices(u8, given[0..18], block[0..18]);
        try testing.expectEqualSlices(u8, given[20..], block[20..]);
        block[if (block[0] == 'I') 10 else 11] = 0x13;
        try testing.expect(!setOrientation(&block, .normal));
        try testing.expect(!setOrientation(block[0..12], .normal) and !suits(block[0..12]));
    }
}

test "a density is a rational to each side, and gives way to a format's own length" {
    const testing = std.testing;
    // Two directory entries of a rational, one of the unit; then 721/10 and
    // 300/1.
    const block = "II\x2a\x00\x08\x00\x00\x00\x03\x00" ++
        "\x1a\x01\x05\x00\x01\x00\x00\x00\x2e\x00\x00\x00" ++
        "\x1b\x01\x05\x00\x01\x00\x00\x00\x36\x00\x00\x00" ++
        "\x28\x01\x03\x00\x01\x00\x00\x00\x03\x00\x00\x00" ++
        "\xd1\x02\x00\x00\x0a\x00\x00\x00" ++ "\x2c\x01\x00\x00\x01\x00\x00\x00";
    const want: Info.Density = .{ .x = .literal(72), .y = .literal(300), .unit = .centimetre };
    try testing.expectEqual(@as(?Info.Density, want), density(block));
    // Without its unit's tag, to the inch.
    var no_unit = block.*;
    no_unit[34] = 0x29;
    try testing.expectEqual(Info.Density.Unit.inch, density(&no_unit).?.unit);
    // A unit EXIF does not define, a value past the block, one over none.
    for ([_][2]usize{ .{ 42, 4 }, .{ 30, 0x37 }, .{ 50, 0 } }) |change| {
        var bad = block.*;
        bad[change[0]] = @intCast(change[1]);
        // The last changes 10 to 0.
        try testing.expectEqual(@as(?Info.Density, null), density(&bad));
    }

    const own: Info.Density = .{ .x = .literal(5), .y = .literal(6), .unit = .metre };
    const shape: Info.Density = .{ .x = .literal(1), .y = .literal(2), .unit = .aspect };
    try testing.expectEqual(@as(?Info.Density, own), densityBeside(own, block));
    try testing.expectEqual(@as(?Info.Density, want), densityBeside(shape, block));
    try testing.expectEqual(@as(?Info.Density, want), densityBeside(null, block));
    try testing.expectEqual(@as(?Info.Density, shape), densityBeside(shape, "II"));
    try testing.expectEqual(@as(?Info.Density, shape), densityBeside(shape, null));
}
