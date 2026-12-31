//! OpenEXR's DWAA and DWAB: the channels an eye judges as cosines of eight by
//! eight pixels, red, green and blue as one luma and two colour differences;
//! alpha in runs of bytes; any other channel by zlib. A block says itself which
//! of its channels are which, by their names.

const std = @import("std");
const Allocator = std.mem.Allocator;
const header = @import("header.zig");
const blocks = @import("blocks.zig");
const piz = @import("piz.zig");

/// A value for each of eight pixels.
const Row = @Vector(8, f32);
const Bits = @Vector(8, u16);

/// Eleven numbers of 64 bits stand before a block's data.
const Sizes = extern struct {
    version: u64,
    other_unpacked: u64,
    other_packed: u64,
    ac_packed: u64,
    dc_packed: u64,
    runs_packed: u64,
    /// Bytes of runs, and the bytes those come to.
    runs_unpacked: u64,
    runs_raw: u64,
    ac_count: u64,
    dc_count: u64,
    /// 0 for Huffman codes, as PIZ has them, 1 for zlib.
    ac_coding: u64,
};

const Scheme = enum(u2) { other = 0, cosines = 1, runs = 2 };

/// Which channels are coded how, by the last part of their names.
const Rule = struct {
    name: []const u8,
    scheme: Scheme,
    sample: header.Sample,
    /// 0 to 2 for a red, a green and a blue that may go together.
    colour: ?u2,
    any_case: bool,

    fn matches(r: Rule, name: []const u8, sample: header.Sample) bool {
        if (r.sample != sample) return false;
        return if (r.any_case) std.ascii.eqlIgnoreCase(r.name, name) else std.mem.eql(u8, r.name, name);
    }
};

/// The rules of blocks that do not bring their own.
const old_rules = rules: {
    const cosines = [_]struct { []const u8, ?u2 }{ .{ "r", 0 }, .{ "red", 0 }, .{ "g", 1 }, .{ "grn", 1 }, .{ "green", 1 }, .{ "b", 2 }, .{ "blu", 2 }, .{ "blue", 2 }, .{ "y", null }, .{ "by", null }, .{ "ry", null } };
    var all: []const Rule = &.{};
    for (cosines) |c| for ([_]header.Sample{ .half, .float }) |s| {
        all = all ++ [1]Rule{.{ .name = c[0], .scheme = .cosines, .sample = s, .colour = c[1], .any_case = true }};
    };
    for ([_]header.Sample{ .uint, .half, .float }) |s| all = all ++ [1]Rule{.{ .name = "a", .scheme = .runs, .sample = s, .colour = null, .any_case = true }};
    break :rules all;
};

/// More rules than any writer has: 15 are what OpenEXR's own knows.
const max_rules = 1024;

const none: u32 = std.math.maxInt(u32);

/// What blocks are unpacked through, made once for a picture.
pub const Working = struct {
    /// A half as it is coded to the light it stands for.
    light: [1 << 16]u16,
    codes: piz.Codes,
    rules: [max_rules]Rule,
    /// Of each channel, the number of its layer; and of each layer its red,
    /// green and blue, for the block at hand.
    layer: []u32,
    colours: [][3]u32,
    /// Of each channel, how it is coded in the block at hand, and where its
    /// samples begin among the planes.
    scheme: []Scheme,
    done: []bool,
    start: []usize,
    /// The cosines but the first of each eight by eight; the first ones, and
    /// those on their way.
    ac: []u16,
    dc: []u16,
    dc_mixed: []u8,
    /// Runs, and the bytes of the channels that are not cosines.
    runs: []u8,
    loose: []u8,

    /// The bytes one takes for blocks of `longest` bytes and `eights` squares of
    /// eight by eight.
    pub fn cost(part: *const header.Part, longest: usize, eights: u64) u64 {
        return @sizeOf(Working) + part.channels.len * (@sizeOf(u32) + @sizeOf([3]u32) + @sizeOf(Scheme) + @sizeOf(bool) + @sizeOf(usize)) + eights * (63 + 1 + 1) * 2 + @as(u64, longest) * 3;
    }

    /// The squares of eight by eight a block of the part's channels has at the
    /// most.
    pub fn eightsOf(part: *const header.Part, block: [2]u32) u64 {
        var n: u64 = 0;
        for (part.channels) |c| {
            if (c.sample == .uint) continue;
            n += header.across(@intCast(header.samplesIn(part.data.left, block[0], c.across)), 8) * header.across(@intCast(header.samplesIn(part.data.top, block[1], c.down)), 8);
        }
        return n;
    }

    pub fn create(gpa: Allocator, part: *const header.Part, longest: usize, eights: usize) Allocator.Error!*Working {
        const channels = part.channels;
        const w = try gpa.create(Working);
        errdefer gpa.destroy(w);
        w.layer = try gpa.alloc(u32, channels.len);
        errdefer gpa.free(w.layer);
        w.colours = try gpa.alloc([3]u32, channels.len);
        errdefer gpa.free(w.colours);
        w.scheme = try gpa.alloc(Scheme, channels.len);
        errdefer gpa.free(w.scheme);
        w.done = try gpa.alloc(bool, channels.len);
        errdefer gpa.free(w.done);
        w.start = try gpa.alloc(usize, channels.len);
        errdefer gpa.free(w.start);
        w.ac = try gpa.alloc(u16, eights * 63);
        errdefer gpa.free(w.ac);
        w.dc = try gpa.alloc(u16, eights);
        errdefer gpa.free(w.dc);
        w.dc_mixed = try gpa.alloc(u8, eights * 2);
        errdefer gpa.free(w.dc_mixed);
        w.runs = try gpa.alloc(u8, longest * 2);
        errdefer gpa.free(w.runs);
        w.loose = try gpa.alloc(u8, longest);
        for (&w.light, 0..) |*l, i| l.* = lightOf(@intCast(i));
        // Layers are numbered by the first of their channels.
        for (channels, w.layer, 0..) |c, *layer, i| {
            layer.* = for (channels[0..i], 0..) |before, j| {
                if (std.mem.eql(u8, split(before.name)[0], split(c.name)[0])) break @intCast(j);
            } else @intCast(i);
        }
        return w;
    }

    pub fn destroy(w: *Working, gpa: Allocator) void {
        gpa.free(w.layer);
        gpa.free(w.colours);
        gpa.free(w.scheme);
        gpa.free(w.done);
        gpa.free(w.start);
        gpa.free(w.ac);
        gpa.free(w.dc);
        gpa.free(w.dc_mixed);
        gpa.free(w.runs);
        gpa.free(w.loose);
        gpa.destroy(w);
    }
};

/// A channel's layer with the point after it, and its own name.
fn split(name: []const u8) struct { []const u8, []const u8 } {
    const at = if (std.mem.findScalarLast(u8, name, '.')) |i| i + 1 else 0;
    return .{ name[0..at], name[at..] };
}

/// Up to 1 a power of 2.2, past it an exponential, so that a step is as wide to
/// the eye everywhere; what is no number is 0.
fn lightOf(bits: u16) u16 {
    const h: f16 = @bitCast(bits);
    if (!std.math.isFinite(h)) return 0;
    const v: f64 = @abs(h);
    const l: f32 = @floatCast(if (v <= 1) std.math.pow(f64, v, 2.2) else std.math.pow(f64, 9.02501329156, v - 1));
    return @bitCast(std.math.copysign(@as(f16, @floatCast(l)), h));
}

/// Unpacks `in` into `out`, by way of `scratch`, both the size of the block.
pub fn unpack(w: *Working, in: []const u8, scratch: []u8, out: []u8, block: *const blocks.Block) blocks.Error!void {
    if (in.len < @sizeOf(Sizes)) return error.Invalid;
    var sizes: Sizes = undefined;
    inline for (@typeInfo(Sizes).@"struct".field_names, 0..) |name, i| @field(sizes, name) = std.mem.readInt(u64, in[8 * i ..][0..8], .little);
    var rest = in[@sizeOf(Sizes)..];
    const rules: []const Rule = switch (sizes.version) {
        0, 1 => old_rules,
        2 => try readRules(&rest, &w.rules),
        else => return error.Invalid,
    };
    const other = try cut(&rest, sizes.other_packed);
    const ac_packed = try cut(&rest, sizes.ac_packed);
    const dc_packed = try cut(&rest, sizes.dc_packed);
    const runs_packed = try cut(&rest, sizes.runs_packed);

    const totals = try classify(w, rules, block);
    if (sizes.other_unpacked != totals.other or sizes.runs_raw != totals.runs) return error.Invalid;
    if (sizes.ac_count > totals.eights * 63 or sizes.dc_count != totals.eights) return error.Invalid;
    const loose = w.loose[0..@intCast(totals.other)];
    if (loose.len > 0) try blocks.inflated(other, loose);
    const planes = w.loose[loose.len..][0..@intCast(totals.runs)];
    if (planes.len > 0) {
        if (sizes.runs_unpacked > planes.len * 2) return error.Invalid;
        const runs = w.runs[0..@intCast(sizes.runs_unpacked)];
        try blocks.inflated(runs_packed, runs);
        try blocks.unrun(runs, planes);
    }
    const ac = w.ac[0..@intCast(sizes.ac_count)];
    if (ac.len > 0) switch (sizes.ac_coding) {
        0 => try w.codes.unpack(ac_packed, ac),
        1 => {
            try blocks.inflated(ac_packed, std.mem.sliceAsBytes(ac));
            for (ac) |*v| v.* = std.mem.littleToNative(u16, v.*);
        },
        else => return error.Invalid,
    };
    const dc = w.dc[0..@intCast(totals.eights)];
    const dc_bytes = std.mem.sliceAsBytes(dc);
    if (dc_bytes.len > 0) try blocks.zip(dc_packed, w.dc_mixed[0..dc_bytes.len], dc_bytes);

    // The colours that go together first, then each channel by itself.
    var cosines: Cosines = .{ .ac = ac, .dc = dc };
    const channels = block.part.channels;
    for (w.colours[0..channels.len]) |set| {
        if (!together(channels, set)) continue;
        for (set) |c| if (w.scheme[c] != .cosines) return error.Invalid;
        var three: [3]Plane = undefined;
        for (&three, set) |*p, c| {
            p.* = planeOf(w, block, c, scratch, true);
            w.done[c] = true;
        }
        try cosines.read(3, three);
    }
    var other_at: usize = 0;
    var runs_at: usize = 0;
    for (channels, 0..) |c, i| {
        const plane = planeOf(w, block, i, scratch, !c.linear);
        const n = plane.bytes.len;
        switch (w.scheme[i]) {
            .cosines => if (!w.done[i]) try cosines.read(1, .{plane}),
            .other => {
                @memcpy(plane.bytes, loose[other_at..][0..n]);
                other_at += n;
            },
            // The lowest byte of each sample, then the next of each.
            .runs => {
                const each = c.sample.bytes();
                const samples = n / each;
                for (0..each) |b| for (planes[runs_at + b * samples ..][0..samples], 0..) |v, s| {
                    plane.bytes[s * each + b] = v;
                };
                runs_at += n;
            },
        }
    }
    blocks.byRows(scratch, out, block);
}

/// The next `len` bytes.
fn cut(rest: *[]const u8, len: u64) blocks.Error![]const u8 {
    if (len > rest.len) return error.Invalid;
    defer rest.* = rest.*[@intCast(len)..];
    return rest.*[0..@intCast(len)];
}

fn readRules(rest: *[]const u8, into: *[max_rules]Rule) blocks.Error![]const Rule {
    if (rest.len < 2) return error.Invalid;
    const size = std.mem.readInt(u16, rest.*[0..2], .little);
    if (size < 2) return error.Invalid;
    var bytes = (try cut(rest, size))[2..];
    var n: usize = 0;
    while (bytes.len > 0) : (n += 1) {
        const len = std.mem.findScalar(u8, bytes, 0) orelse return error.Invalid;
        if (len > 128 or bytes.len < len + 3 or n == max_rules) return error.Invalid;
        const how = bytes[len + 1];
        const colour = how >> 4;
        if (colour > 3) return error.Invalid;
        into[n] = .{
            .name = bytes[0..len],
            .scheme = std.enums.fromInt(Scheme, @as(u2, @truncate(how >> 2))) orelse return error.Invalid,
            .sample = std.enums.fromInt(header.Sample, bytes[len + 2]) orelse return error.Invalid,
            .colour = if (colour == 0) null else @intCast(colour - 1),
            .any_case = how & 1 != 0,
        };
        bytes = bytes[len + 3 ..];
    }
    return into[0..n];
}

/// Says of each channel how it is coded, and of each layer which are its
/// colours; the bytes, and squares of cosines, that comes to.
fn classify(w: *Working, rules: []const Rule, block: *const blocks.Block) blocks.Error!struct { other: u64, runs: u64, eights: u64 } {
    const channels = block.part.channels;
    @memset(w.colours, @splat(none));
    @memset(w.done, false);
    var other: u64 = 0;
    var runs: u64 = 0;
    var eights: u64 = 0;
    var at: usize = 0;
    for (channels, 0..) |c, i| {
        w.scheme[i] = .other;
        for (rules) |r| {
            if (!r.matches(split(c.name)[1], c.sample)) continue;
            w.scheme[i] = r.scheme;
            if (r.colour) |which| w.colours[w.layer[i]][which] = @intCast(i);
        }
        const across, const down = block.sidesOf(c);
        const bytes = across * down * c.sample.bytes();
        w.start[i] = at;
        at += bytes;
        switch (w.scheme[i]) {
            .other => other += bytes,
            .runs => runs += bytes,
            .cosines => {
                if (c.sample == .uint) return error.Invalid;
                eights += eightsIn(across) * eightsIn(down);
            },
        }
    }
    return .{ .other = other, .runs = runs, .eights = eights };
}

fn eightsIn(n: usize) usize {
    return (n + 7) / 8;
}

/// A layer has all three colours, sampled alike.
fn together(channels: []const header.Channel, set: [3]u32) bool {
    for (set) |c| {
        if (c == none) return false;
        if (channels[c].across != channels[set[0]].across or channels[c].down != channels[set[0]].down) return false;
    }
    return true;
}

/// A channel's samples of a block, row after row.
const Plane = struct {
    bytes: []u8,
    sample: header.Sample,
    across: usize,
    down: usize,
    /// What a coded half stands for; null, itself.
    light: ?*const [1 << 16]u16,
};

fn planeOf(w: *const Working, block: *const blocks.Block, channel: usize, scratch: []u8, coded: bool) Plane {
    const c = block.part.channels[channel];
    const across, const down = block.sidesOf(c);
    return .{ .bytes = scratch[w.start[channel]..][0 .. across * down * c.sample.bytes()], .sample = c.sample, .across = across, .down = down, .light = if (coded) &w.light else null };
}

/// The cosines not yet read.
const Cosines = struct {
    ac: []const u16,
    dc: []const u16,

    /// One channel, or three as luma and its differences to blue and to red.
    fn read(cos: *Cosines, comptime n: usize, planes: [n]Plane) blocks.Error!void {
        const across = eightsIn(planes[0].across);
        const count = across * eightsIn(planes[0].down);
        if (cos.dc.len < n * count) return error.Invalid;
        const dc = cos.dc[0 .. n * count];
        cos.dc = cos.dc[dc.len..];
        for (0..count) |i| {
            var squares: [n][8]Row = undefined;
            for (&squares, 0..) |*s, p| try cos.square(s, std.mem.littleToNative(u16, dc[p * count + i]));
            if (n == 3) for (&squares[0], &squares[1], &squares[2]) |*a, *b, *c| {
                const luma, const blue, const red = .{ a.*, b.*, c.* };
                a.* = luma + splat(1.5747) * red;
                b.* = luma - splat(0.1873) * blue - splat(0.4682) * red;
                c.* = luma + splat(1.8556) * blue;
            };
            for (&squares, planes) |*s, p| place(s, p, i % across, i / across);
        }
    }

    /// The values of one square of eight by eight from its cosines.
    fn square(cos: *Cosines, out: *[8]Row, first: u16) blocks.Error!void {
        var coded: [64]f32 = @splat(0);
        coded[0] = half(first);
        var last: usize = 0;
        var at: usize = 1;
        var read_: usize = 0;
        while (at < 64) : (read_ += 1) {
            if (read_ == cos.ac.len) return error.Invalid;
            const v = cos.ac[read_];
            // What would be no number is so many zeros, or all that are left.
            if (v >= 0xff00) {
                at += if (v == 0xff00) 64 else v & 0xff;
                continue;
            }
            coded[zigzag[at]] = half(v);
            last = at;
            at += 1;
        }
        cos.ac = cos.ac[read_..];
        if (last == 0) {
            out.* = @splat(splat(coded[0] * 3.535536e-01 * 3.535536e-01));
            return;
        }
        for (out, 0..) |*r, y| r.* = coded[8 * y ..][0..8].*;
        transpose(out);
        inverse(out);
        transpose(out);
        inverse(out);
    }
};

fn half(bits: u16) f32 {
    return @as(f16, @bitCast(bits));
}

fn splat(v: f32) Row {
    return @splat(v);
}

/// A square's values into its place in `p`, as far as it reaches.
fn place(square: *const [8]Row, p: Plane, x8: usize, y8: usize) void {
    const wide = @min(8, p.across - 8 * x8);
    const high = @min(8, p.down - 8 * y8);
    const each = p.sample.bytes();
    for (square[0..high], 0..) |r, y| {
        const halves: @Vector(8, f16) = @floatCast(r);
        const bits: [8]u16 = @as(Bits, @bitCast(halves));
        const to = p.bytes[((8 * y8 + y) * p.across + 8 * x8) * each ..][0 .. wide * each];
        for (bits[0..wide], 0..) |b, x| {
            const v = if (p.light) |light| light[b] else b;
            if (each == 2) std.mem.writeInt(u16, to[2 * x ..][0..2], v, .little) else std.mem.writeInt(u32, to[4 * x ..][0..4], @bitCast(half(v)), .little);
        }
    }
}

fn transpose(m: *[8]Row) void {
    // The halves of the pairs of rows, three times.
    for (0..3) |_| {
        const v = m.*;
        for (0..4) |i| {
            m[2 * i] = @shuffle(f32, v[i], v[i + 4], [8]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1), 2, ~@as(i32, 2), 3, ~@as(i32, 3) });
            m[2 * i + 1] = @shuffle(f32, v[i], v[i + 4], [8]i32{ 4, ~@as(i32, 4), 5, ~@as(i32, 5), 6, ~@as(i32, 6), 7, ~@as(i32, 7) });
        }
    }
}

/// The cosine transform undone down every column.
fn inverse(m: *[8]Row) void {
    // Half the cosines of the sixteenths of a half turn: 4, 1, 2, 3, 5, 6, 7.
    const a = splat(3.535536e-01);
    const b = splat(4.903927e-01);
    const c = splat(4.619398e-01);
    const d = splat(4.157349e-01);
    const e = splat(2.777855e-01);
    const f = splat(1.913422e-01);
    const g = splat(9.754573e-02);
    const odd = [4]Row{
        b * m[1] + d * m[3] + e * m[5] + g * m[7],
        d * m[1] - g * m[3] - b * m[5] - e * m[7],
        e * m[1] - b * m[3] + g * m[5] + d * m[7],
        g * m[1] - e * m[3] + d * m[5] - b * m[7],
    };
    const sum = a * (m[0] + m[4]);
    const difference = a * (m[0] - m[4]);
    const outer = c * m[2] + f * m[6];
    const inner = f * m[2] - c * m[6];
    const even = [4]Row{ sum + outer, difference + inner, difference - inner, sum - outer };
    for (even, odd, 0..) |x, y, i| {
        m[i] = x + y;
        m[7 - i] = x - y;
    }
}

/// Where each cosine lies, in the order they are written.
const zigzag = order: {
    var at: [64]u8 = undefined;
    var x: usize = 0;
    var y: usize = 0;
    for (&at) |*p| {
        p.* = 8 * y + x;
        if ((x + y) % 2 == 0) {
            if (x == 7) y += 1 else {
                x += 1;
                if (y > 0) y -= 1;
            }
        } else if (y == 7) x += 1 else {
            y += 1;
            if (x > 0) x -= 1;
        }
    }
    break :order at;
};

test "the order of the cosines is a square's, from corner to corner" {
    const testing = std.testing;
    try testing.expectEqualSlices(u8, &.{ 0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25 }, zigzag[0..12]);
    try testing.expectEqualSlices(u8, &.{ 53, 60, 61, 54, 47, 55, 62, 63 }, zigzag[56..]);
    var seen: [64]bool = @splat(false);
    for (zigzag) |z| seen[z] = true;
    try testing.expectEqual(@as([64]bool, @splat(true)), seen);
}

test "a square's rows become its columns" {
    var m: [8]Row = undefined;
    const across: Row = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
    for (&m, 0..) |*r, y| r.* = across + splat(@floatFromInt(10 * y));
    transpose(&m);
    for (m, 0..) |r, y| try std.testing.expectEqual(across * splat(10) + splat(@floatFromInt(y)), r);
}

test "the coded halves are light: 1 is 1, the parts meet there, and no number is 0" {
    const testing = std.testing;
    try testing.expectEqual(@as(u16, 0x3c00), lightOf(0x3c00));
    try testing.expectEqual(@as(u16, 0xbc00), lightOf(0xbc00));
    // A half's 2.2nd power, and 2 for one more: e to the 2.2.
    try testing.expectApproxEqAbs(0.21763764, half(lightOf(0x3800)), 1e-4);
    try testing.expectApproxEqAbs(9.025, half(lightOf(0x4000)), 4e-3);
    for ([_]u16{ 0, 0x7c00, 0xfc00, 0x7e00 }) |none_| try testing.expectEqual(@as(u16, 0), lightOf(none_));
}
