//! An OpenEXR file's header, or a header for each of its parts: attributes, of
//! which those that say how the pixels lie are read and the others passed over.
//! What it all comes to is held to numbers a block can be reckoned from.

const std = @import("std");
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const Source = @import("../Source.zig");
const Info = @import("../Info.zig");

pub const Error = error{ Invalid, Unsupported, TooLarge, Truncated, ReadFailed, OutOfMemory };

pub const magic = "\x76\x2f\x31\x01";

/// The version's flags.
const flag_tiled = 0x200;
const flag_long_names = 0x400;
const flag_deep = 0x800;
const flag_parts = 0x1000;

/// The longest name, with the flag for long ones.
const max_name = 255;

/// The channels of all the parts together at the most: the layers are found by
/// comparing each name with the others'. Compositing programs stop at 1023.
const max_channels = 4096;

pub const Sample = enum(u8) {
    uint = 0,
    half = 1,
    float = 2,

    /// Bytes a sample.
    pub fn bytes(s: Sample) usize {
        return if (s == .half) 2 else 4;
    }
};

pub const Channel = struct {
    /// Borrowed from the part.
    name: []const u8,
    /// Where its own name begins in it, after the last point: found once, as the
    /// channels are compared with one another by their layers.
    own_at: u8,
    sample: Sample,
    /// Its values are to be compressed as they are, being logarithms or close
    /// to what an eye sees (B44 alone asks).
    linear: bool,
    /// Every which pixel across and down has a sample.
    across: u31,
    down: u31,

    /// Its name within its layer.
    pub fn own(c: Channel) []const u8 {
        return c.name[c.own_at..];
    }

    /// Its layer's name, without the point after it; empty for a channel without
    /// one.
    pub fn layer(c: Channel) []const u8 {
        return c.name[0..c.own_at -| 1];
    }
};

pub const Compression = enum(u8) {
    none = 0,
    rle = 1,
    zips = 2,
    zip = 3,
    piz = 4,
    pxr24 = 5,
    b44 = 6,
    b44a = 7,
    dwaa = 8,
    dwab = 9,

    /// The lines of a block, but for tiles.
    pub fn lines(c: Compression) u32 {
        return switch (c) {
            .none, .rle, .zips => 1,
            .zip, .pxr24 => 16,
            .piz, .b44, .b44a, .dwaa => 32,
            .dwab => 256,
        };
    }
};

/// A rectangle of pixels, its last ones in it.
pub const Box = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,

    /// Its sides; null where it is empty or longer than a picture may be.
    pub fn size(b: Box) ?[2]u32 {
        const w = @as(i64, b.right) - b.left + 1;
        const h = @as(i64, b.bottom) - b.top + 1;
        if (w < 1 or h < 1 or w > 1 << 24 or h > 1 << 24) return null;
        return .{ @intCast(w), @intCast(h) };
    }
};

pub const Tiles = struct {
    width: u32,
    height: u32,
    levels: Levels,
    round_up: bool,

    pub const Levels = enum(u4) { one = 0, mipmap = 1, ripmap = 2 };

    /// The side of a level, from the side of the first.
    fn sideAt(t: Tiles, side: u32, level: u5) u32 {
        const rounding = if (t.round_up) (@as(u32, 1) << level) - 1 else 0;
        return @max(1, (side + rounding) >> level);
    }

    /// The levels a side of `side` pixels comes to.
    fn count(t: Tiles, side: u32) u6 {
        const floor = std.math.log2_int(u32, side);
        return @as(u6, floor) + 1 + @intFromBool(t.round_up and !std.math.isPowerOfTwo(side));
    }

    /// The tiles of every level together.
    fn all(t: Tiles, size: [2]u32) u64 {
        var n: u64 = 0;
        switch (t.levels) {
            .one => n = across(size[0], t.width) * across(size[1], t.height),
            .mipmap => for (0..t.count(@max(size[0], size[1]))) |l| {
                n += across(t.sideAt(size[0], @intCast(l)), t.width) * across(t.sideAt(size[1], @intCast(l)), t.height);
            },
            .ripmap => for (0..t.count(size[1])) |ly| for (0..t.count(size[0])) |lx| {
                n += across(t.sideAt(size[0], @intCast(lx)), t.width) * across(t.sideAt(size[1], @intCast(ly)), t.height);
            },
        }
        return n;
    }
};

/// The pieces of `each` that cover `side`.
pub fn across(side: u32, each: u32) u64 {
    return (@as(u64, side) + each - 1) / each;
}

pub const Part = struct {
    /// The channels' names, and the part's own, in one piece.
    names: []u8 = &.{},
    name: []const u8 = "",
    channels: []Channel = &.{},
    compression: Compression = .none,
    data: Box = .{ .left = 0, .top = 0, .right = -1, .bottom = -1 },
    display: Box = .{ .left = 0, .top = 0, .right = -1, .bottom = -1 },
    tiles: ?Tiles = null,
    deep: bool = false,
    chunks: u64 = 0,
    primaries: ?Info.Colour.Primaries = null,
    /// A pixel's width over its height, and the pixels to an inch.
    aspect: f32 = 1,
    density: ?f32 = null,

    pub fn deinit(p: *Part, gpa: Allocator) void {
        gpa.free(p.names);
        gpa.free(p.channels);
        p.* = undefined;
    }

    /// The bytes of `lines` rows from `y` on, `width` pixels from the column
    /// `x` on, as they lie unpacked: row after row, in each its channels.
    pub fn unpacked(p: *const Part, x: i64, y: i64, size: [2]u32) u64 {
        var n: u64 = 0;
        for (p.channels) |c| n += samplesIn(x, size[0], c.across) * samplesIn(y, size[1], c.down) * c.sample.bytes();
        return n;
    }
};

/// The samples a channel has of the `n` pixels from `at` on, one at each whole
/// multiple of `every`.
pub fn samplesIn(at: i64, n: u32, every: u31) u64 {
    return @intCast(@divFloor(at + n - 1, every) - @divFloor(at - 1, every));
}

/// The budget the header's memory is charged to, and what a header may be at the
/// most.
pub const Limits = struct {
    memory: *aegis.bounded.Budget(usize),
    /// Bytes of all the headers together, and parts.
    bytes: u64,
    parts: u32,
};

/// Every part's header, read up to the table of offsets. The caller's.
pub fn read(gpa: Allocator, src: *Source, limits: Limits) Error![]Part {
    var start: [8]u8 = undefined;
    try src.take(&start);
    if (!std.mem.eql(u8, start[0..4], magic)) return src.fail(error.Invalid, .signature, 0);
    const version = std.mem.readInt(u32, start[4..8], .little);
    if (version & 0xff != 2 or version & ~@as(u32, 0xff | flag_tiled | flag_long_names | flag_deep | flag_parts) != 0) return src.fail(error.Unsupported, .exr_header, 4);
    const many = version & flag_parts != 0;
    var parts: std.ArrayList(Part) = .empty;
    var channels: usize = 0;
    errdefer {
        for (parts.items) |*p| p.deinit(gpa);
        parts.deinit(gpa);
    }
    while (true) {
        const at = src.offset;
        if (parts.items.len == limits.parts) return src.fail(error.TooLarge, .limit, at);
        limits.memory.consume(2 * @sizeOf(Part)) catch return src.fail(error.TooLarge, .limit, at);
        var reading: Reading = .{ .gpa = gpa, .src = src, .limits = limits, .at = at };
        errdefer reading.part.deinit(gpa);
        const any = try reading.attributes();
        if (!any and many and parts.items.len > 0) break;
        try reading.settle(many, version);
        channels += reading.part.channels.len;
        if (channels > max_channels) return src.fail(error.TooLarge, .limit, at);
        try parts.append(gpa, reading.part);
        if (!many) break;
    }
    return parts.toOwnedSlice(gpa);
}

/// One header on its way in.
const Reading = struct {
    gpa: Allocator,
    src: *Source,
    limits: Limits,
    at: u64,
    part: Part = .{},
    /// The part's name before the channels' are known, which lie before it.
    name: [max_name]u8 = undefined,
    name_len: usize = 0,
    kind: ?Kind = null,
    has: struct { channels: bool = false, compression: bool = false, data: bool = false, display: bool = false } = .{},

    const Kind = enum { scanlineimage, tiledimage, deepscanline, deeptile };
    const Known = enum { channels, compression, dataWindow, displayWindow, tiles, type, name, chromaticities, pixelAspectRatio, xDensity };

    fn fail(r: *const Reading, at: u64) error{Invalid} {
        return r.src.fail(error.Invalid, .exr_header, at);
    }

    /// Reads attributes up to the empty name that ends them; whether there was
    /// one.
    fn attributes(r: *Reading) Error!bool {
        var any = false;
        while (true) {
            const at = r.src.offset;
            var name_buf: [max_name]u8 = undefined;
            const name = try r.string(&name_buf);
            if (name.len == 0) return any;
            any = true;
            var type_buf: [max_name]u8 = undefined;
            const kind = try r.string(&type_buf);
            const size = try r.src.int(u32, .little);
            if (size > std.math.maxInt(i32)) return r.fail(at);
            if (r.src.offset + size > r.limits.bytes) return r.src.fail(error.TooLarge, .limit, at);
            const known = std.meta.stringToEnum(Known, name) orelse {
                try r.src.skip(size);
                continue;
            };
            try r.attribute(known, .{ .kind = kind, .size = size, .at = at });
        }
    }

    const Attribute = struct { kind: []const u8, size: u32, at: u64 };

    fn attribute(r: *Reading, known: Known, a: Attribute) Error!void {
        const p = &r.part;
        const wanted: struct { []const u8, ?u32 } = switch (known) {
            .channels => .{ "chlist", null },
            .compression => .{ "compression", 1 },
            .dataWindow, .displayWindow => .{ "box2i", 16 },
            .tiles => .{ "tiledesc", 9 },
            .type, .name => .{ "string", null },
            .chromaticities => .{ "chromaticities", 32 },
            .pixelAspectRatio, .xDensity => .{ "float", 4 },
        };
        if (!std.mem.eql(u8, a.kind, wanted[0]) or (wanted[1] != null and wanted[1].? != a.size)) return r.fail(a.at);
        switch (known) {
            .channels => {
                if (r.has.channels) return r.fail(a.at);
                r.has.channels = true;
                try r.channels(a);
            },
            .compression => {
                p.compression = std.enums.fromInt(Compression, try r.src.byte()) orelse return r.src.fail(error.Unsupported, .exr_compression, a.at);
                r.has.compression = true;
            },
            .dataWindow, .displayWindow => {
                var v: [4]i32 = undefined;
                for (&v) |*n| n.* = try r.src.int(i32, .little);
                const box: Box = .{ .left = v[0], .top = v[1], .right = v[2], .bottom = v[3] };
                if (known == .dataWindow) p.data = box else p.display = box;
                if (known == .dataWindow) r.has.data = true else r.has.display = true;
            },
            .tiles => {
                const width = try r.src.int(u32, .little);
                const height = try r.src.int(u32, .little);
                const mode = try r.src.byte();
                const levels = std.enums.fromInt(Tiles.Levels, @as(u4, @truncate(mode))) orelse return r.fail(a.at);
                if (width == 0 or height == 0 or width > 1 << 24 or height > 1 << 24 or mode >> 4 > 1) return r.fail(a.at);
                p.tiles = .{ .width = width, .height = height, .levels = levels, .round_up = mode >> 4 == 1 };
            },
            .type => {
                var buf: [max_name]u8 = undefined;
                const s = try r.value(&buf, a);
                r.kind = std.meta.stringToEnum(Kind, s) orelse return r.src.fail(error.Unsupported, .exr_kind, a.at);
            },
            .name => r.name_len = (try r.value(&r.name, a)).len,
            .chromaticities => {
                var v: [4][2]u32 = undefined;
                var sound = true;
                for (&v) |*point| for (point) |*c| {
                    const n: f32 = @bitCast(try r.src.int(u32, .little));
                    sound = sound and n >= 0 and n <= 10;
                    c.* = if (sound) @intFromFloat(@round(@as(f64, n) * 100_000)) else 0;
                };
                if (sound) p.primaries = .{ .red = v[0], .green = v[1], .blue = v[2], .white = v[3] };
            },
            .pixelAspectRatio => p.aspect = @bitCast(try r.src.int(u32, .little)),
            .xDensity => p.density = @bitCast(try r.src.int(u32, .little)),
        }
    }

    /// A string attribute's value, as long as the attribute.
    fn value(r: *Reading, buf: *[max_name]u8, a: Attribute) Error![]const u8 {
        if (a.size > buf.len) return r.fail(a.at);
        try r.src.take(buf[0..a.size]);
        return buf[0..a.size];
    }

    /// A string up to its zero byte.
    fn string(r: *Reading, buf: *[max_name]u8) Error![]const u8 {
        const at = r.src.offset;
        for (0..max_name + 1) |n| {
            const b = try r.src.byte();
            if (b == 0) return buf[0..n];
            if (n == max_name) break;
            buf[n] = b;
        }
        return r.fail(at);
    }

    fn channels(r: *Reading, a: Attribute) Error!void {
        const gpa = r.gpa;
        // Its names, and how many there can be: 18 bytes are the least of one.
        const most = a.size / 18 + 1;
        const cost = @as(u64, a.size) + max_name + @as(u64, most) * @sizeOf(Channel);
        const memory = r.limits.memory;
        memory.consume(std.math.cast(usize, cost) orelse return r.src.fail(error.TooLarge, .limit, a.at)) catch return r.src.fail(error.TooLarge, .limit, a.at);
        const names = try gpa.alloc(u8, @as(usize, a.size) + max_name);
        r.part.names = names;
        var list: std.ArrayList(Channel) = try .initCapacity(gpa, most);
        errdefer list.deinit(gpa);
        const end = r.src.offset + a.size;
        var used: usize = 0;
        while (true) {
            var buf: [max_name]u8 = undefined;
            const at = r.src.offset;
            const name = try r.string(&buf);
            if (r.src.offset > end) return r.fail(at);
            if (name.len == 0) break;
            var raw: [16]u8 = undefined;
            if (r.src.offset + raw.len > end) return r.fail(at);
            try r.src.take(&raw);
            const sample = std.math.cast(u8, std.mem.readInt(u32, raw[0..4], .little)) orelse return r.src.fail(error.Invalid, .exr_channels, at);
            const every = [2]u32{ std.mem.readInt(u32, raw[8..12], .little), std.mem.readInt(u32, raw[12..16], .little) };
            for (every) |n| if (n == 0 or n > 1 << 24) return r.src.fail(error.Invalid, .exr_channels, at);
            const kept = names[used..][0..name.len];
            @memcpy(kept, name);
            used += name.len;
            // A block's rows are laid out in the order of the names.
            if (list.items.len > 0 and std.mem.order(u8, list.items[list.items.len - 1].name, kept) != .lt) return r.src.fail(error.Invalid, .exr_channels, at);
            list.appendAssumeCapacity(.{
                .name = kept,
                .own_at = if (std.mem.findScalarLast(u8, kept, '.')) |point| @intCast(point + 1) else 0,
                .sample = std.enums.fromInt(Sample, sample) orelse return r.src.fail(error.Invalid, .exr_channels, at),
                .linear = raw[4] != 0,
                .across = @intCast(every[0]),
                .down = @intCast(every[1]),
            });
        }
        if (r.src.offset != end) return r.fail(a.at);
        if (list.items.len == 0) return r.src.fail(error.Invalid, .exr_channels, a.at);
        r.part.channels = try list.toOwnedSlice(gpa);
    }

    /// Checks the attributes against one another.
    fn settle(r: *Reading, many: bool, version: u32) Error!void {
        const p = &r.part;
        if (!r.has.channels or !r.has.compression or !r.has.data or !r.has.display) return r.fail(r.at);
        if (many and r.kind == null) return r.fail(r.at);
        // A file of one part may leave its kind out, and its flags count.
        const deep = if (many) r.kind.? == .deepscanline or r.kind.? == .deeptile else version & flag_deep != 0;
        const tiled = if (many) r.kind.? == .tiledimage or r.kind.? == .deeptile else if (deep) r.kind == .deeptile else version & flag_tiled != 0;
        p.deep = deep;
        if (tiled and p.tiles == null) return r.fail(r.at);
        if (!tiled) p.tiles = null;
        const size = p.data.size() orelse return r.src.fail(error.Invalid, .dimensions, r.at);
        if (p.display.size() == null) return r.src.fail(error.Invalid, .dimensions, r.at);
        for (p.channels) |c| {
            if (c.across == 1 and c.down == 1) continue;
            // The samples there are begin and end with the window's.
            if (tiled or deep or @mod(p.data.left, c.across) != 0 or @mod(p.data.top, c.down) != 0 or size[0] % c.across != 0 or size[1] % c.down != 0) return r.src.fail(error.Invalid, .exr_channels, r.at);
        }
        p.chunks = if (p.tiles) |t| t.all(size) else across(size[1], p.compression.lines());
        // The part's name after the channels', in the room left for it.
        const name = p.names[p.names.len - max_name ..][0..r.name_len];
        @memcpy(name, r.name[0..r.name_len]);
        p.name = name;
    }
};

test "a channel's layer is what stands before the last point of its name" {
    const testing = std.testing;
    for ([_]struct { []const u8, u8, []const u8, []const u8 }{ .{ "R", 0, "", "R" }, .{ "light.left.R", 11, "light.left", "R" }, .{ ".R", 1, "", "R" }, .{ "light.", 6, "light", "" } }) |case| {
        const c: Channel = .{ .name = case[0], .own_at = case[1], .sample = .half, .linear = false, .across = 1, .down = 1 };
        try testing.expectEqualStrings(case[2], c.layer());
        try testing.expectEqualStrings(case[3], c.own());
    }
}

test "a box's sides, none for one that is empty or too long" {
    const testing = std.testing;
    try testing.expectEqual(@as(?[2]u32, .{ 1, 3 }), (Box{ .left = -5, .top = -1, .right = -5, .bottom = 1 }).size());
    try testing.expectEqual(@as(?[2]u32, null), (Box{ .left = 0, .top = 0, .right = -1, .bottom = 0 }).size());
    try testing.expectEqual(@as(?[2]u32, null), (Box{ .left = std.math.minInt(i32), .top = 0, .right = std.math.maxInt(i32), .bottom = 0 }).size());
}

test "samples at every so many pixels are counted from pixel 0, left of it too" {
    const testing = std.testing;
    try testing.expectEqual(@as(u64, 4), samplesIn(0, 8, 2));
    try testing.expectEqual(@as(u64, 1), samplesIn(1, 2, 2));
    try testing.expectEqual(@as(u64, 0), samplesIn(1, 1, 2));
    try testing.expectEqual(@as(u64, 2), samplesIn(-4, 4, 2));
    try testing.expectEqual(@as(u64, 5), samplesIn(-2, 5, 1));
}

test "every level's tiles are counted, a level's side rounded as the file says" {
    const testing = std.testing;
    // 5 by 3 in tiles of 2: 3 by 2, then 2 by 1 is 1, then 1.
    const down: Tiles = .{ .width = 2, .height = 2, .levels = .mipmap, .round_up = false };
    try testing.expectEqual(@as(u64, 6 + 1 + 1), down.all(.{ 5, 3 }));
    // Up: 3 by 2 is 2, 2 by 1 is 1, 1 by 1.
    const up: Tiles = .{ .width = 2, .height = 2, .levels = .mipmap, .round_up = true };
    try testing.expectEqual(@as(u64, 6 + 2 + 1 + 1), up.all(.{ 5, 3 }));
    // Every width by every height: (3 + 1 + 1) by (2 + 1).
    const rip: Tiles = .{ .width = 2, .height = 2, .levels = .ripmap, .round_up = false };
    try testing.expectEqual(@as(u64, 15), rip.all(.{ 5, 3 }));
}
