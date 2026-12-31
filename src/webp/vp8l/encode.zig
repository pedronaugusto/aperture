//! VP8L, WebP's lossless format (RFC 9649), written. The transforms are
//! chosen from the pixels: colour indexing where there are at most 256
//! colours, else subtract-green, a predictor for each tile and cross-colour,
//! each where it is estimated to help. Then LZ77 over hash chains, parsed by
//! what each symbol costs, the colour cache of the size that costs least, and
//! prefix codes shared by the tiles alike enough.
//!
//! Every estimate is in whole numbers, so that the bytes are the same on
//! every target.

const std = @import("std");
const Allocator = std.mem.Allocator;
const vp8l = @import("../vp8l.zig");

/// How much is tried for a smaller file.
pub const Mode = enum {
    /// Four predictors, short chains, one set of prefix codes.
    fast,
    /// Every predictor, cross-colour, a parse by cost, a set of prefix codes
    /// for each kind of tile.
    default,
    /// Longer chains, the parse repeated, and each choice of transforms
    /// written whole for the smallest.
    small,

    /// The candidates of a hash chain looked at.
    fn tries(m: Mode) u32 {
        return switch (m) {
            .fast => 8,
            .default => 32,
            .small => 128,
        };
    }

    /// Parses by cost.
    fn parses(m: Mode) u32 {
        return switch (m) {
            .fast => 0,
            .default => 1,
            .small => 3,
        };
    }

    /// The most tiles that may have prefix codes of their own.
    fn tiles(m: Mode) u32 {
        return switch (m) {
            .fast => 1,
            .default => 1024,
            .small => 2600,
        };
    }
};

/// Pixels, alpha in the high byte, then red, green and blue; `height` rows of
/// `width`, 1 to 16384 each.
pub const Pixels = struct { argb: []const u32, width: u32, height: u32 };

/// `image` as a VP8L bitstream, its header first; the caller's to free.
pub fn encode(gpa: Allocator, image: Pixels, mode: Mode) Allocator.Error![]u8 {
    var o: Output = .{ .gpa = gpa };
    errdefer o.bytes.deinit(gpa);
    const alpha = for (image.argb) |p| {
        if (p >> 24 != 0xff) break true;
    } else false;
    try o.put(vp8l.signature, 8);
    try o.put(image.width - 1, 14);
    try o.put(image.height - 1, 14);
    try o.put(@intFromBool(alpha), 1);
    try o.put(0, 3);
    try stream(&o, image, mode);
    return o.finish();
}

/// `image` as an `ALPH` chunk holds it, without the header; the caller's to
/// free.
pub fn encodeAlpha(gpa: Allocator, image: Pixels, mode: Mode) Allocator.Error![]u8 {
    var o: Output = .{ .gpa = gpa };
    errdefer o.bytes.deinit(gpa);
    try stream(&o, image, mode);
    return o.finish();
}

/// Bits, least significant first.
const Output = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    held: u64 = 0,
    /// Bits held: less than 32 between calls.
    count: u6 = 0,

    fn put(o: *Output, v: u32, n: u5) Allocator.Error!void {
        o.held |= @as(u64, v) << o.count;
        o.count += n;
        if (o.count < 32) return;
        try o.bytes.appendSlice(o.gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, @truncate(o.held))));
        o.held >>= 32;
        o.count -= 32;
    }

    fn finish(o: *Output) Allocator.Error![]u8 {
        while (o.count > 0) {
            try o.bytes.append(o.gpa, @truncate(o.held));
            o.held >>= 8;
            o.count -|= 8;
        }
        return o.bytes.toOwnedSlice(o.gpa);
    }
};

/// The bits after the point in an estimate.
const frac = 12;

/// log2 of 1 to 2, by its ten bits after the point.
const logs = logs: {
    @setEvalBranchQuota(40_000);
    var table: [1024]u16 = undefined;
    for (&table, 0..) |*t, m| {
        var x: u64 = (1024 + m) << 20;
        t.* = 0;
        for (0..frac) |_| {
            x = (x * x) >> 30;
            t.* <<= 1;
            if (x >= 2 << 30) {
                x >>= 1;
                t.* |= 1;
            }
        }
    }
    break :logs table;
};

fn log2(v: u32) u32 {
    const e: u5 = std.math.log2_int(u32, v);
    const m = if (e <= 10) v << (10 - e) else v >> (e - 10);
    return (@as(u32, e) << frac) | logs[m & 1023];
}

/// The bits a code made for `counts` takes to write what they count.
fn entropy(counts: []const u32) u64 {
    var total: u32 = 0;
    var own: u64 = 0;
    for (counts) |c| if (c != 0) {
        total += c;
        own += @as(u64, c) * log2(c);
    };
    if (total == 0) return 0;
    return @as(u64, total) * log2(total) -| own;
}

/// What a symbol counted `count` times of `total` costs; one never counted,
/// as if half a time.
fn cost(count: u32, total: u32) u32 {
    if (count == 0) return log2(@max(total, 1)) + (1 << frac);
    return log2(total) -| log2(count);
}

fn costs(counts: []const u32, out: []u32) void {
    var total: u32 = 0;
    for (counts) |c| total += c;
    for (counts, out) |c, *o| o.* = cost(c, total);
}

/// What the pixels are made before they are coded.
const Plan = union(enum) {
    /// Indices into a palette, its colours sorted.
    palette: []const u32,
    /// The pixels, green taken from red and blue where that is set.
    direct: bool,
    /// What a predictor for each tile leaves of them.
    spatial: bool,
};

/// The transforms, then the pixels.
fn stream(o: *Output, image: Pixels, mode: Mode) Allocator.Error!void {
    var room: [256]u32 = undefined;
    const found = try palette(o.gpa, image, &room);
    const guess = estimate(image);
    const by_palette: ?Plan = if (found) |p| .{ .palette = p } else null;
    if (mode != .small) return planned(o, image, by_palette orelse guess.best(), mode);
    // Each choice written whole, the smallest kept; the first is what `default`
    // writes, so that `small` is never larger.
    const tries = [_]struct { ?Plan, Mode }{
        .{ by_palette orelse guess.best(), .default },
        .{ by_palette, .small },
        .{ .{ .direct = guess.direct_green }, .small },
        .{ .{ .spatial = guess.spatial_green }, .small },
    };
    const start = .{ o.bytes.items.len, o.held, o.count };
    var least: ?Output = null;
    errdefer if (least) |*l| l.bytes.deinit(o.gpa);
    for (tries) |t| {
        const plan = t[0] orelse continue;
        var one: Output = .{ .gpa = o.gpa, .held = start[1], .count = start[2] };
        errdefer one.bytes.deinit(o.gpa);
        try planned(&one, image, plan, t[1]);
        if (least) |*l| {
            if (one.bytes.items.len >= l.bytes.items.len) {
                one.bytes.deinit(o.gpa);
                continue;
            }
            l.bytes.deinit(o.gpa);
        }
        least = one;
    }
    try o.bytes.appendSlice(o.gpa, least.?.bytes.items);
    o.held = least.?.held;
    o.count = least.?.count;
    least.?.bytes.deinit(o.gpa);
    least = null;
}

/// The image's colours, sorted, in `room`; null where there are more.
fn palette(gpa: Allocator, image: Pixels, room: *[256]u32) Allocator.Error!?[]const u32 {
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(gpa);
    var last = ~image.argb[0];
    for (image.argb) |p| {
        if (p == last) continue;
        last = p;
        const g = try seen.getOrPut(gpa, p);
        if (g.found_existing) continue;
        if (seen.count() > room.len) return null;
        room[seen.count() - 1] = p;
    }
    const colours = room[0..seen.count()];
    std.mem.sortUnstable(u32, colours, {}, std.sort.asc(u32));
    return colours;
}

/// What the entropy of the pixels, and of their differences from the left,
/// says of each plan without a palette.
const Estimate = struct {
    direct: u64,
    direct_green: bool,
    spatial: u64,
    spatial_green: bool,

    fn best(e: Estimate) Plan {
        return if (e.direct <= e.spatial) .{ .direct = e.direct_green } else .{ .spatial = e.spatial_green };
    }
};

fn estimate(image: Pixels) Estimate {
    // Direct, direct less green, differences, differences less green.
    var counts: [4][4][256]u32 = @splat(@splat(@splat(0)));
    var left: u32 = 0xff000000;
    for (image.argb, 0..) |p, i| {
        // What LZ77 would copy says nothing of the codes.
        const above = if (i >= image.width) image.argb[i - image.width] else left;
        if (p != left and p != above) {
            const d = less(p, left);
            for ([_]u32{ p, lessGreen(p), d, lessGreen(d) }, &counts) |v, *c| tally(c, v);
        }
        left = p;
    }
    var totals: [4]u64 = @splat(0);
    for (&counts, &totals) |*c, *t| for (c) |*one| {
        t.* += entropy(one);
    };
    return .{
        .direct = @min(totals[0], totals[1]),
        .direct_green = totals[1] < totals[0],
        // The predictors' own image: some bits a tile.
        .spatial = @min(totals[2], totals[3]) + ((@as(u64, image.argb.len >> (2 * tile_bits)) * 4) << frac),
        .spatial_green = totals[3] < totals[2],
    };
}

/// Count a pixel's four channels: blue, green, red, alpha.
fn tally(counts: *[4][256]u32, p: u32) void {
    inline for (0..4) |c| counts[c][@as(u8, @truncate(p >> (8 * c)))] += 1;
}

/// Each channel of `a` less that of `b`.
fn less(a: u32, b: u32) u32 {
    const ag = (a | 0x00ff00ff) -% (b & 0xff00ff00);
    const rb = (a | 0xff00ff00) -% (b & 0x00ff00ff);
    return (ag & 0xff00ff00) | (rb & 0x00ff00ff);
}

fn lessGreen(p: u32) u32 {
    const g = (p >> 8) & 0xff;
    return less(p, (g << 16) | g);
}

/// The side of a predictor's tile, and of cross-colour's, in bits.
const tile_bits = 4;

fn planned(o: *Output, image: Pixels, plan: Plan, mode: Mode) Allocator.Error!void {
    const gpa = o.gpa;
    switch (plan) {
        .palette => |colours| {
            try transform(o, .colour_indexing);
            try o.put(@intCast(colours.len - 1), 8);
            var deltas: [256]u32 = undefined;
            for (colours, 0..) |c, i| deltas[i] = if (i == 0) c else less(c, colours[i - 1]);
            try coded(o, .{ .argb = deltas[0..colours.len], .width = @intCast(colours.len), .height = 1 }, null);
            const bits: u5 = if (colours.len > 16) 0 else if (colours.len > 4) 1 else if (colours.len > 2) 2 else 3;
            const width = vp8l.subsample(image.width, bits);
            const indices = try gpa.alloc(u32, @as(usize, width) * image.height);
            defer gpa.free(indices);
            @memset(indices, 0xff000000);
            const per = @as(u5, 8) >> @intCast(bits);
            for (0..image.height) |y| for (image.argb[y * image.width ..][0..image.width], 0..) |p, x| {
                const index: u32 = @intCast(std.sort.binarySearch(u32, colours, p, order).?);
                indices[y * width + (x >> bits)] |= index << @intCast(8 + (x & ((@as(usize, 1) << bits) - 1)) * per);
            };
            try o.put(0, 1);
            try coded(o, .{ .argb = indices, .width = width, .height = image.height }, mode);
        },
        .direct => |green| {
            if (!green) {
                try o.put(0, 1);
                return coded(o, image, mode);
            }
            const pixels = try withoutGreen(o, image);
            defer gpa.free(pixels);
            try o.put(0, 1);
            try coded(o, .{ .argb = pixels, .width = image.width, .height = image.height }, mode);
        },
        .spatial => |green| {
            const made: ?[]u32 = if (green) try withoutGreen(o, image) else null;
            defer if (made) |m| gpa.free(m);
            const left = try gpa.alloc(u32, image.argb.len);
            defer gpa.free(left);
            try predict(o, .{ .argb = made orelse image.argb, .width = image.width, .height = image.height }, left, mode);
            if (mode != .fast) try crossColour(o, .{ .argb = left, .width = image.width, .height = image.height }, left);
            try o.put(0, 1);
            try coded(o, .{ .argb = left, .width = image.width, .height = image.height }, mode);
        },
    }
}

fn order(a: u32, b: u32) std.math.Order {
    return std.math.order(a, b);
}

fn transform(o: *Output, kind: vp8l.Kind) Allocator.Error!void {
    try o.put(1, 1);
    try o.put(@backingInt(kind), 2);
}

/// Subtract-green, written, and the pixels it leaves.
fn withoutGreen(o: *Output, image: Pixels) Allocator.Error![]u32 {
    try transform(o, .subtract_green);
    const pixels = try o.gpa.alloc(u32, image.argb.len);
    for (image.argb, pixels) |p, *q| q.* = lessGreen(p);
    return pixels;
}

/// What a tile's residuals cost in one channel: in a code of their own, and
/// in one for the tiles so far.
const Channel = struct {
    counts: [256]u32 = @splat(0),
    costs: [256]u32,

    /// Until a row of tiles is counted: small residuals cost less.
    fn init() Channel {
        var c: Channel = .{ .costs = undefined };
        for (&c.costs, 0..) |*o, i| o.* = (1 << frac) + 2 * log2(1 + @as(u32, @abs(@as(i8, @bitCast(@as(u8, @intCast(i)))))));
        return c;
    }

    fn of(c: *const Channel, counts: *const [256]u32) u64 {
        var total: u64 = entropy(counts);
        for (counts, &c.costs) |n, each| total += @as(u64, n) * each;
        return total;
    }

    fn add(c: *Channel, counts: *const [256]u32) void {
        for (&c.counts, counts) |*a, b| a.* += b;
    }

    fn learn(c: *Channel) void {
        costs(&c.counts, &c.costs);
    }
};

/// A tile's part of an image.
const Tile = struct {
    x: u32,
    y: u32,
    right: u32,
    bottom: u32,

    fn at(image: Pixels, tx: usize, ty: usize) Tile {
        const x: u32 = @intCast(tx << tile_bits);
        const y: u32 = @intCast(ty << tile_bits);
        return .{ .x = x, .y = y, .right = @min(x + (1 << tile_bits), image.width), .bottom = @min(y + (1 << tile_bits), image.height) };
    }
};

/// The predictor transform: each tile's mode, the one of least cost, written,
/// and what it leaves of `image` in `left`.
fn predict(o: *Output, image: Pixels, left: []u32, mode: Mode) Allocator.Error!void {
    const across = vp8l.subsample(image.width, tile_bits);
    const down = vp8l.subsample(image.height, tile_bits);
    const modes = try o.gpa.alloc(u32, @as(usize, across) * down);
    defer o.gpa.free(modes);
    var channels: [4]Channel = @splat(.init());
    for (0..down) |ty| {
        for (0..across) |tx| {
            const tile: Tile = .at(image, tx, ty);
            var least: u64 = std.math.maxInt(u64);
            var best: u4 = 0;
            var best_counts: [4][256]u32 = undefined;
            const candidates: []const u4 = if (mode == .fast) &.{ 1, 2, 11, 12 } else &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13 };
            for (candidates) |candidate| {
                var counts: [4][256]u32 = @splat(@splat(0));
                residuals(image, tile, candidate, &counts);
                var total: u64 = 0;
                for (&channels, &counts) |*c, *n| total += c.of(n);
                // A mode that goes on from the tile before costs less to say.
                if (tx > 0 and (modes[ty * across + tx - 1] >> 8) & 0xf != candidate) total += 3 << frac;
                if (total < least) {
                    least = total;
                    best = candidate;
                    best_counts = counts;
                }
            }
            for (&channels, &best_counts) |*c, *n| c.add(n);
            modes[ty * across + tx] = 0xff000000 | (@as(u32, best) << 8);
            write(image, tile, best, left);
        }
        for (&channels) |*c| c.learn();
    }
    try transform(o, .predictor);
    try o.put(tile_bits - 2, 3);
    try coded(o, .{ .argb = modes, .width = across, .height = down }, null);
}

/// What pixel `i`, at `x`, is predicted to be, as the decoder does: off the
/// first row and column, by `mode`.
inline fn predicted(image: Pixels, i: usize, x: usize, mode: u4) u32 {
    const w = image.width;
    const p = image.argb;
    if (i < w) return if (i == 0) 0xff000000 else p[i - 1];
    if (x == 0) return p[i - w];
    return vp8l.predicted(mode, .{ .l = p[i - 1], .t = p[i - w], .tl = p[i - w - 1], .tr = p[i - w + 1] });
}

fn residuals(image: Pixels, tile: Tile, mode: u4, counts: *[4][256]u32) void {
    switch (mode) {
        inline else => |m| for (tile.y..tile.bottom) |y| for (tile.x..tile.right) |x| {
            const i = y * image.width + x;
            tally(counts, less(image.argb[i], predicted(image, i, x, m)));
        },
    }
}

fn write(image: Pixels, tile: Tile, mode: u4, left: []u32) void {
    for (tile.y..tile.bottom) |y| for (tile.x..tile.right) |x| {
        const i = y * image.width + x;
        left[i] = less(image.argb[i], predicted(image, i, x, mode));
    };
}

/// Cross-colour's three factors: of green in red, of green in blue and of red
/// in blue.
const Factors = struct {
    green_red: i8 = 0,
    green_blue: i8 = 0,
    red_blue: i8 = 0,

    fn red(f: Factors, p: u32) u8 {
        return @truncate((p >> 16) -% @as(u32, @bitCast(vp8l.delta(f.green_red, @bitCast(@as(u8, @truncate(p >> 8)))))));
    }

    fn blue(f: Factors, p: u32) u8 {
        const green = vp8l.delta(f.green_blue, @bitCast(@as(u8, @truncate(p >> 8))));
        return @truncate(p -% @as(u32, @bitCast(green + vp8l.delta(f.red_blue, @bitCast(@as(u8, @truncate(p >> 16)))))));
    }
};

/// The factors of one channel looked for in a tile.
const Search = struct {
    image: Pixels,
    tile: Tile,
    channel: *const Channel,
    of_blue: bool = false,
    best: Factors = .{},
    least: u64 = 0,

    fn cost(s: *const Search, f: Factors) u64 {
        var counts: [256]u32 = @splat(0);
        for (s.tile.y..s.tile.bottom) |y| for (s.image.argb[y * s.image.width ..][s.tile.x..s.tile.right]) |p| {
            counts[if (s.of_blue) f.blue(p) else f.red(p)] += 1;
        };
        return s.channel.of(&counts);
    }

    fn turn(s: *Search, f: Factors) void {
        // Factors other than none have to pay for themselves.
        const total = s.cost(f) + (6 << frac);
        if (total >= s.least) return;
        s.least = total;
        s.best = f;
    }
};

/// The cross-colour transform: each tile's factors, searched for from none,
/// written, and what they leave of `image` in `left`, which may be its own
/// pixels.
fn crossColour(o: *Output, image: Pixels, left: []u32) Allocator.Error!void {
    const across = vp8l.subsample(image.width, tile_bits);
    const down = vp8l.subsample(image.height, tile_bits);
    const factors = try o.gpa.alloc(u32, @as(usize, across) * down);
    defer o.gpa.free(factors);
    var red: Channel = .init();
    var blue: Channel = .init();
    for (0..down) |ty| {
        for (0..across) |tx| {
            const tile: Tile = .at(image, tx, ty);
            var search: Search = .{ .image = image, .tile = tile, .channel = &red };
            search.least = search.cost(.{});
            for ([_]i8{ 32, 16, 8, 4 }) |step| for ([_]i8{ -step, step }) |by| {
                search.turn(.{ .green_red = search.best.green_red +| by });
            };
            const green_red = search.best.green_red;
            search = .{ .image = image, .tile = tile, .channel = &blue, .of_blue = true };
            search.least = search.cost(.{});
            for ([_]i8{ 32, 16, 8, 4 }) |step| for ([_][2]i8{ .{ -step, 0 }, .{ step, 0 }, .{ 0, -step }, .{ 0, step } }) |by| {
                search.turn(.{ .green_blue = search.best.green_blue +| by[0], .red_blue = search.best.red_blue +| by[1] });
            };
            const f: Factors = .{ .green_red = green_red, .green_blue = search.best.green_blue, .red_blue = search.best.red_blue };
            var counts: [2][256]u32 = @splat(@splat(0));
            for (tile.y..tile.bottom) |y| for (left[y * image.width ..][tile.x..tile.right], image.argb[y * image.width ..][tile.x..tile.right]) |*q, p| {
                const r = f.red(p);
                const b = f.blue(p);
                counts[0][r] += 1;
                counts[1][b] += 1;
                q.* = (p & 0xff00ff00) | (@as(u32, r) << 16) | b;
            };
            red.add(&counts[0]);
            blue.add(&counts[1]);
            factors[ty * across + tx] = 0xff000000 | (@as(u32, @as(u8, @bitCast(f.red_blue))) << 16) | (@as(u32, @as(u8, @bitCast(f.green_blue))) << 8) | @as(u8, @bitCast(f.green_red));
        }
        red.learn();
        blue.learn();
    }
    try transform(o, .cross_colour);
    try o.put(tile_bits - 2, 3);
    try coded(o, .{ .argb = factors, .width = across, .height = down }, null);
}

/// The longest copy, and how far back one may reach.
const max_length = 4096;
const max_distance = (1 << 20) - 120;
/// A match this long is taken without looking for a longer one.
const good_length = 128;

/// The longest match found at each pixel, of which any shorter part is one
/// too; none has a length of 0.
const Matches = struct {
    lengths: []u16,
    distances: []u32,

    fn find(gpa: Allocator, image: Pixels, tries: u32) Allocator.Error!Matches {
        const p = image.argb;
        const m: Matches = lists: {
            const lengths = try gpa.alloc(u16, p.len);
            errdefer gpa.free(lengths);
            break :lists .{ .lengths = lengths, .distances = try gpa.alloc(u32, p.len) };
        };
        errdefer m.deinit(gpa);
        const none = std.math.maxInt(u32);
        const table_bits = 16;
        const heads = try gpa.alloc(u32, 1 << table_bits);
        defer gpa.free(heads);
        @memset(heads, none);
        const before = try gpa.alloc(u32, p.len);
        defer gpa.free(before);
        for (0..p.len) |i| {
            var length: usize = 0;
            var distance: u32 = 0;
            // What is left of the match at the pixel before.
            if (i > 0 and m.lengths[i - 1] > 1) {
                distance = m.distances[i - 1];
                length = common(p, i, distance, m.lengths[i - 1] - 1);
            }
            for ([_]u32{ 1, image.width, image.width + 1, image.width -| 1 }) |near| {
                if (near == 0 or near > i or length >= good_length) continue;
                const l = common(p, i, near, 0);
                // Nearer is cheaper to say.
                if (l > length or (l == length and near < distance)) {
                    length = l;
                    distance = near;
                }
            }
            if (i + 1 < p.len) {
                const h: usize = (((p[i] *% 0x9e3779b1) ^ (p[i + 1] *% 0x85ebca6b)) *% 0xc2b2ae35) >> (32 - table_bits);
                var at = heads[h];
                var left = tries;
                while (at != none and i - at <= max_distance and left > 0 and length < good_length) : (left -= 1) {
                    if (i + length < p.len and p[at + length] == p[i + length]) {
                        const l = common(p, i, @intCast(i - at), 0);
                        if (l > length) {
                            length = l;
                            distance = @intCast(i - at);
                        }
                    }
                    at = before[at];
                }
                before[i] = heads[h];
                heads[h] = @intCast(i);
            }
            m.lengths[i] = if (length < 2) 0 else @intCast(length);
            m.distances[i] = distance;
        }
        return m;
    }

    fn deinit(m: Matches, gpa: Allocator) void {
        gpa.free(m.lengths);
        gpa.free(m.distances);
    }
};

/// How many pixels from `i` are those `distance` before, `known` of them
/// known to be.
fn common(p: []const u32, i: usize, distance: u32, known: usize) usize {
    const most = @min(max_length, p.len - i);
    var n = known;
    while (n < most and p[i + n] == p[i + n - distance]) n += 1;
    return n;
}

/// A length or a distance as its symbol and the bits after it.
const Prefix = struct {
    symbol: u8,
    count: u5,
    bits: u32,

    fn of(value: u32) Prefix {
        const v = value - 1;
        if (v < 4) return .{ .symbol = @intCast(v), .count = 0, .bits = 0 };
        const high: u5 = std.math.log2_int(u32, v);
        const count = high - 1;
        return .{ .symbol = @intCast(2 * @as(u32, high) + ((v >> count) & 1)), .count = count, .bits = v & ((@as(u32, 1) << count) - 1) };
    }

    /// The code of a distance: one of the pixels near in the two dimensions,
    /// or how far.
    fn ofDistance(width: u32, distance: u32) Prefix {
        const y = distance / width;
        const x = distance % width;
        if (x <= 8 and y < 8) return .of(near_codes[(y << 4) | (8 - x)]);
        if (width - x < 8 and y < 7) return .of(near_codes[((y + 1) << 4) | (8 + width - x)]);
        return .of(distance + @as(u32, vp8l.code_to_plane.len));
    }

    /// The first value past those of a length's symbol.
    fn past(symbol: u8) u32 {
        if (symbol < 4) return @as(u32, symbol) + 2;
        const count: u5 = @intCast((symbol - 2) >> 1);
        return ((@as(u32, 2) + (symbol & 1) + 1) << count) + 1;
    }
};

/// The codes of the distances near, by row and column as `code_to_plane`
/// packs them.
const near_codes = near: {
    var codes: [128]u32 = @splat(0);
    for (vp8l.code_to_plane, 1..) |at, code| codes[at] = code;
    break :near codes;
};

/// The counts, costs, lengths or codes of a group's five codes lie one after
/// another: green with the lengths and the cache's keys, red, blue, alpha,
/// distance.
const Layout = struct {
    /// The colour cache's size in bits, 0 for none.
    cache_bits: u5,

    fn starts(l: Layout) [6]usize {
        const cache: usize = if (l.cache_bits == 0) 0 else @as(usize, 1) << l.cache_bits;
        const green = vp8l.literal_codes + vp8l.length_codes + cache;
        return .{ 0, green, green + 256, green + 512, green + 768, green + 768 + vp8l.distance_codes };
    }

    fn len(l: Layout) usize {
        return l.starts()[5];
    }
};

/// The most a `Layout` is long.
const max_layout = (Layout{ .cache_bits = vp8l.max_cache_bits }).len();

/// What a pixel, or a run of them, is coded as: up to four symbols, by their
/// place in a `Layout`, and the bits after the first and second.
const Token = struct {
    symbols: [4]u16,
    count: u3,
    length: Prefix = .{ .symbol = 0, .count = 0, .bits = 0 },
    distance: Prefix = .{ .symbol = 0, .count = 0, .bits = 0 },

    fn literal(p: u32, starts: [6]usize) Token {
        return .{ .count = 4, .symbols = .{
            @intCast((p >> 8) & 0xff),
            @intCast(starts[1] + ((p >> 16) & 0xff)),
            @intCast(starts[2] + (p & 0xff)),
            @intCast(starts[3] + (p >> 24)),
        } };
    }

    fn cached(key: usize) Token {
        return .{ .count = 1, .symbols = .{ @intCast(vp8l.literal_codes + vp8l.length_codes + key), 0, 0, 0 } };
    }

    fn copy(length: u32, distance: Prefix, starts: [6]usize) Token {
        const l: Prefix = .of(length);
        return .{ .count = 2, .symbols = .{ vp8l.literal_codes + @as(u16, l.symbol), @intCast(starts[4] + distance.symbol), 0, 0 }, .length = l, .distance = distance };
    }

    fn costOf(t: Token, each: []const u32) u64 {
        var total: u64 = @as(u64, @as(u32, t.length.count) + t.distance.count) << frac;
        for (t.symbols[0..t.count]) |s| total += each[s];
        return total;
    }

    fn tallyIn(t: Token, counts: []u32) void {
        for (t.symbols[0..t.count]) |s| counts[s] += 1;
    }
};

/// An image parsed: at the first pixel of each token, how many it stands for;
/// more than one is a copy, from the distance of the match there.
const Parsed = struct {
    image: Pixels,
    matches: Matches,
    lengths: []u16,
    layout: Layout = .{ .cache_bits = 0 },

    /// The tokens in order, the colour cache as the decoder has it at each.
    const Walk = struct {
        of: *const Parsed,
        starts: [6]usize,
        at: usize = 0,
        cache: [1 << vp8l.max_cache_bits]u32 = @splat(0),

        /// The next token and its first pixel.
        fn next(w: *Walk) ?struct { usize, Token } {
            const p = w.of.image.argb;
            const i = w.at;
            if (i == p.len) return null;
            const n = w.of.lengths[i];
            const bits = w.of.layout.cache_bits;
            const token: Token = token: {
                if (n > 1) break :token .copy(n, .ofDistance(w.of.image.width, w.of.matches.distances[i]), w.starts);
                if (bits != 0) {
                    const key = vp8l.hash(p[i], bits);
                    if (w.cache[key] == p[i]) break :token .cached(key);
                }
                break :token .literal(p[i], w.starts);
            };
            if (bits != 0) for (p[i..][0..n]) |c| {
                w.cache[vp8l.hash(c, bits)] = c;
            };
            w.at += n;
            return .{ i, token };
        }
    };

    fn walk(p: *const Parsed) Walk {
        return .{ .of = p, .starts = p.layout.starts() };
    }

    /// The first parse: each match that is long enough for its distance, unless
    /// the next pixel has a longer one.
    fn greedy(p: *const Parsed) void {
        const m = p.matches;
        var i: usize = 0;
        while (i < p.lengths.len) {
            const worth = m.lengths[i] >= 4 or (m.lengths[i] >= 2 and Prefix.ofDistance(p.image.width, m.distances[i]).count < 6);
            const n = if (!worth or (i + 1 < p.lengths.len and m.lengths[i + 1] > m.lengths[i])) 1 else m.lengths[i];
            p.lengths[i] = n;
            i += n;
        }
    }

    fn count(p: *const Parsed, counts: []u32) void {
        @memset(counts, 0);
        var w = p.walk();
        while (w.next()) |t| t[1].tallyIn(counts);
    }

    /// The colour cache for which the tokens cost least.
    fn chooseCache(p: *Parsed) void {
        var counts: [max_layout]u32 = undefined;
        var least: u64 = std.math.maxInt(u64);
        var best: u5 = 0;
        for (0..vp8l.max_cache_bits + 1) |bits| {
            p.layout = .{ .cache_bits = @intCast(bits) };
            const c = counts[0..p.layout.len()];
            p.count(c);
            const total = groupCost(c, p.layout);
            if (total >= least) continue;
            least = total;
            best = @intCast(bits);
        }
        p.layout = .{ .cache_bits = best };
    }

    /// The parse that costs least where a symbol costs what `each` says.
    fn cheapest(p: *const Parsed, gpa: Allocator, each: []const u32) Allocator.Error!void {
        const argb = p.image.argb;
        const starts = p.layout.starts();
        const total = try gpa.alloc(u64, argb.len + 1);
        defer gpa.free(total);
        // The length of the token that ends before a pixel.
        const from = try gpa.alloc(u16, argb.len + 1);
        defer gpa.free(from);
        @memset(total, std.math.maxInt(u64));
        total[0] = 0;
        var cache: [1 << vp8l.max_cache_bits]u32 = @splat(0);
        var length_costs: [vp8l.length_codes]u32 = undefined;
        for (&length_costs, 0..) |*c, s| c.* = each[vp8l.literal_codes + s] + (if (s < 4) 0 else @as(u32, @intCast((s - 2) >> 1)) << frac);
        for (argb, 0..) |c, i| {
            const token: Token = if (p.layout.cache_bits != 0) token: {
                // What the cache holds does not depend on the parse.
                const key = vp8l.hash(c, p.layout.cache_bits);
                defer cache[key] = c;
                break :token if (cache[key] == c) .cached(key) else .literal(c, starts);
            } else .literal(c, starts);
            relax(total, from, i, .{ 1, token.costOf(each) });
            const longest: u32 = p.matches.lengths[i];
            if (longest < 2) continue;
            const d: Prefix = .ofDistance(p.image.width, p.matches.distances[i]);
            const distance = each[starts[4] + d.symbol] + (@as(u32, d.count) << frac);
            // Lengths of one symbol cost the same: the longest of each will do.
            var symbol: u8 = 1;
            while (true) : (symbol += 1) {
                const n = @min(longest, Prefix.past(symbol) - 1);
                relax(total, from, i, .{ @intCast(n), @as(u64, distance) + length_costs[symbol] });
                if (n == longest) break;
            }
        }
        var end = argb.len;
        while (end > 0) {
            const n = from[end];
            end -= n;
            p.lengths[end] = n;
        }
    }

    fn relax(total: []u64, from: []u16, i: usize, token: struct { u16, u64 }) void {
        const to = i + token[0];
        const sum = total[i] + token[1];
        if (sum >= total[to]) return;
        total[to] = sum;
        from[to] = token[0];
    }
};

/// What a group of codes takes: its symbols by their codes, and about what the
/// codes themselves are.
fn groupCost(counts: []const u32, layout: Layout) u64 {
    const starts = layout.starts();
    var total: u64 = 0;
    for (starts[0..5], starts[1..]) |from, to| {
        total += entropy(counts[from..to]);
        var used: u64 = 0;
        for (counts[from..to]) |c| used += @intFromBool(c != 0);
        total += if (used <= 2) 12 << frac else (40 + 4 * used) << frac;
    }
    return total;
}

/// The pixels of `image` as its colour cache, its codes and its tokens;
/// `mode` null for a transform's own image, or the one that picks the codes,
/// which have neither a cache nor codes for their parts.
fn coded(o: *Output, image: Pixels, mode: ?Mode) Allocator.Error!void {
    const gpa = o.gpa;
    var parsed: Parsed = parsed: {
        const matches: Matches = try .find(gpa, image, (mode orelse Mode.default).tries());
        errdefer matches.deinit(gpa);
        break :parsed .{ .image = image, .matches = matches, .lengths = try gpa.alloc(u16, image.argb.len) };
    };
    defer {
        parsed.matches.deinit(gpa);
        gpa.free(parsed.lengths);
    }
    parsed.greedy();
    if (mode != null) parsed.chooseCache();
    for (0..(mode orelse Mode.default).parses()) |_| {
        var counts: [max_layout]u32 = undefined;
        var each: [max_layout]u32 = undefined;
        parsed.count(counts[0..parsed.layout.len()]);
        const starts = parsed.layout.starts();
        for (starts[0..5], starts[1..]) |from, to| costs(counts[from..to], each[from..to]);
        try parsed.cheapest(gpa, &each);
        if (mode != null) parsed.chooseCache();
    }
    const cache_bits = parsed.layout.cache_bits;
    try o.put(@intFromBool(cache_bits != 0), 1);
    if (cache_bits != 0) try o.put(cache_bits, 4);

    var groups: Groups = try .make(gpa, &parsed, if (mode) |m| m.tiles() else 1);
    defer groups.deinit(gpa);
    if (mode != null) {
        try o.put(@intFromBool(groups.count > 1), 1);
        if (groups.count > 1) {
            try o.put(groups.bits - 2, 3);
            for (groups.of) |*g| g.* = 0xff000000 | (g.* << 8);
            try coded(o, .{ .argb = groups.of, .width = groups.across, .height = @intCast(groups.of.len / groups.across) }, null);
            for (groups.of) |*g| g.* = (g.* >> 8) & 0xffff;
        }
    }
    try writePixels(o, &parsed, &groups);
}

/// The codes of each group, then every token by its tile's.
fn writePixels(o: *Output, parsed: *const Parsed, groups: *const Groups) Allocator.Error!void {
    const per = parsed.layout.len();
    const starts = parsed.layout.starts();
    const codes = try o.gpa.alloc(Code, per * groups.count);
    defer o.gpa.free(codes);
    for (0..groups.count) |g| for (starts[0..5], starts[1..]) |from, to| {
        try writeCode(o, groups.counts[g * per ..][from..to], codes[g * per ..][from..to]);
    };
    var w = parsed.walk();
    while (w.next()) |next| {
        const i, const token = next;
        const own = codes[groups.at(i, parsed.image.width) * per ..][0..per];
        for (token.symbols[0..token.count], 0..) |s, k| {
            try o.put(own[s].bits, own[s].len);
            const extra = if (k == 0) token.length else token.distance;
            if (k < 2) try o.put(extra.bits, extra.count);
        }
    }
}

/// The tiles, and the counts of the tokens of those that share their codes.
const Groups = struct {
    /// A tile's side, in bits, and the tiles in a row.
    bits: u5,
    across: u32,
    /// Each tile's group.
    of: []u32,
    count: usize,
    counts: []u32,

    /// The most groups begun with: four kinds each of green, red and blue.
    const most = 64;

    fn make(gpa: Allocator, parsed: *const Parsed, tiles: u32) Allocator.Error!Groups {
        const image = parsed.image;
        const per = parsed.layout.len();
        var g: Groups = .{ .bits = 4, .across = 1, .of = &.{}, .count = 1, .counts = &.{} };
        errdefer g.deinit(gpa);
        while (g.bits < 9 and @as(u64, vp8l.subsample(image.width, g.bits)) * vp8l.subsample(image.height, g.bits) > tiles) g.bits += 1;
        g.across = vp8l.subsample(image.width, g.bits);
        const n = @as(usize, g.across) * vp8l.subsample(image.height, g.bits);
        if (tiles == 1 or n == 1 or n > tiles) {
            g.across = 1;
            g.counts = try gpa.alloc(u32, per);
            parsed.count(g.counts);
            return g;
        }
        g.of = try gpa.alloc(u32, n);
        const each = try gpa.alloc(u32, n * per);
        defer gpa.free(each);
        @memset(each, 0);
        var w = parsed.walk();
        while (w.next()) |next| {
            const i, const token = next;
            const tile = ((i / image.width) >> g.bits) * g.across + ((i % image.width) >> g.bits);
            token.tallyIn(each[tile * per ..][0..per]);
        }
        g.counts = try gpa.alloc(u32, most * per);
        g.sort(each, parsed.layout);
        g.merge(parsed.layout);
        for (0..2) |_| g.settle(each, parsed.layout);

        // Codes of their own have to pay for the image that picks them.
        const whole = try gpa.alloc(u32, per);
        defer gpa.free(whole);
        @memset(whole, 0);
        var used: [most]u32 = @splat(0);
        for (g.of) |k| used[k] += 1;
        var apart = entropy(&used);
        for (0..g.count) |k| {
            const own = g.counts[k * per ..][0..per];
            apart += groupCost(own, parsed.layout);
            for (whole, own) |*a, b| a.* += b;
        }
        if (groupCost(whole, parsed.layout) <= apart) {
            g.count = 1;
            @memcpy(g.counts[0..per], whole);
            @memset(g.of, 0);
        }
        return g;
    }

    fn deinit(g: *Groups, gpa: Allocator) void {
        gpa.free(g.of);
        gpa.free(g.counts);
    }

    /// The group of the tile pixel `i` is in.
    fn at(g: *const Groups, i: usize, width: u32) usize {
        if (g.count == 1) return 0;
        return g.of[((i / width) >> g.bits) * g.across + ((i % width) >> g.bits)];
    }

    /// The tiles put together by what their green, red and blue cost, each a
    /// quarter of the range.
    fn sort(g: *Groups, each: []const u32, layout: Layout) void {
        const per = layout.len();
        const starts = layout.starts();
        var low: [3]u64 = @splat(std.math.maxInt(u64));
        var high: [3]u64 = @splat(0);
        for (0..g.of.len) |t| for (0..3) |c| {
            const e = entropy(each[t * per ..][starts[c]..starts[c + 1]]);
            low[c] = @min(low[c], e);
            high[c] = @max(high[c], e);
        };
        var place: [most]?u32 = @splat(null);
        g.count = 0;
        for (g.of, 0..) |*of, t| {
            var kind: usize = 0;
            for (0..3) |c| {
                const e = entropy(each[t * per ..][starts[c]..starts[c + 1]]);
                kind = kind * 4 + @as(usize, @intCast((e - low[c]) * 4 / (high[c] - low[c] + 1)));
            }
            const own = place[kind] orelse new: {
                place[kind] = @intCast(g.count);
                @memset(g.counts[g.count * per ..][0..per], 0);
                g.count += 1;
                break :new place[kind].?;
            };
            of.* = own;
            for (g.counts[own * per ..][0..per], each[t * per ..][0..per]) |*a, b| a.* += b;
        }
    }

    /// Two groups made one, while that saves anything, the two that save most
    /// first.
    fn merge(g: *Groups, layout: Layout) void {
        const per = layout.len();
        var own: [most]u64 = undefined;
        for (own[0..g.count], 0..) |*c, k| c.* = groupCost(g.counts[k * per ..][0..per], layout);
        var to: [most]u32 = undefined;
        for (&to, 0..) |*t, k| t.* = @intCast(k);
        var both: [most][most]u64 = undefined;
        for (0..g.count) |a| for (0..a) |b| {
            both[a][b] = g.together(a, b, layout);
        };
        while (true) {
            var saved: u64 = 0;
            var pair: [2]usize = undefined;
            for (0..g.count) |a| for (0..a) |b| {
                if (to[a] != a or to[b] != b) continue;
                const s = own[a] + own[b] -| both[a][b];
                if (s <= saved) continue;
                saved = s;
                pair = .{ a, b };
            };
            if (saved == 0) break;
            const a, const b = pair;
            for (g.counts[b * per ..][0..per], g.counts[a * per ..][0..per]) |*x, y| x.* += y;
            own[b] = both[a][b];
            for (&to) |*t| if (t.* == a) {
                t.* = @intCast(b);
            };
            for (0..g.count) |k| if (to[k] == k and k != b) {
                both[@max(k, b)][@min(k, b)] = g.together(@max(k, b), @min(k, b), layout);
            };
        }
        for (g.of) |*of| of.* = to[of.*];
        var kept: u32 = 0;
        for (0..g.count) |k| if (to[k] == k) {
            if (kept != k) @memcpy(g.counts[kept * per ..][0..per], g.counts[k * per ..][0..per]);
            for (g.of) |*of| if (of.* == k) {
                of.* = kept;
            };
            kept += 1;
        };
        g.count = kept;
    }

    fn together(g: *const Groups, a: usize, b: usize, layout: Layout) u64 {
        const per = layout.len();
        var sum: [max_layout]u32 = undefined;
        for (sum[0..per], g.counts[a * per ..][0..per], g.counts[b * per ..][0..per]) |*s, x, y| s.* = x + y;
        return groupCost(sum[0..per], layout);
    }

    /// Each tile given the group whose codes write it shortest, and the groups
    /// counted again, those left without a tile gone.
    fn settle(g: *Groups, each: []const u32, layout: Layout) void {
        const per = layout.len();
        const starts = layout.starts();
        var least: [16]u64 = undefined;
        // Tiles a few at a time, so that a group's costs are made seldom.
        var from: usize = 0;
        while (from < g.of.len) : (from += least.len) {
            const some = g.of[from..@min(g.of.len, from + least.len)];
            @memset(&least, std.math.maxInt(u64));
            for (0..g.count) |k| {
                var own: [max_layout]u32 = undefined;
                for (starts[0..5], starts[1..]) |a, b| costs(g.counts[k * per ..][a..b], own[a..b]);
                for (some, least[0..some.len], from..) |*of, *l, t| {
                    var total: u64 = 0;
                    for (own[0..per], each[t * per ..][0..per]) |c, n| total += @as(u64, c) * n;
                    if (total >= l.*) continue;
                    l.* = total;
                    of.* = @intCast(k);
                }
            }
        }
        var place: [most]?u32 = @splat(null);
        g.count = 0;
        for (g.of) |*of| {
            if (place[of.*] == null) {
                place[of.*] = @intCast(g.count);
                g.count += 1;
            }
            of.* = place[of.*].?;
        }
        @memset(g.counts[0 .. g.count * per], 0);
        for (g.of, 0..) |of, t| for (g.counts[of * per ..][0..per], each[t * per ..][0..per]) |*a, b| {
            a.* += b;
        };
    }
};

/// A symbol's code, its first bit lowest.
const Code = struct { bits: u16 = 0, len: u5 = 0 };

/// The order the lengths of a code of lengths are written in, and the most
/// symbols a code has.
const max_symbols = vp8l.literal_codes + vp8l.length_codes + (1 << vp8l.max_cache_bits);

/// A code made for `counts`, written, its codes in `codes`.
fn writeCode(o: *Output, counts: []const u32, codes: []Code) Allocator.Error!void {
    var used: [2]u32 = @splat(0);
    var n: usize = 0;
    for (counts, 0..) |c, s| if (c != 0) {
        if (n < 2) used[n] = @intCast(s);
        n += 1;
    };
    @memset(codes, .{});
    if (n <= 2 and used[0] < 256 and used[1] < 256) {
        // One or two symbols, said outright; none is said as the first.
        const two = n == 2;
        try o.put(1, 1);
        try o.put(@intFromBool(two), 1);
        const short = used[0] <= 1;
        try o.put(@intFromBool(!short), 1);
        try o.put(used[0], if (short) 1 else 8);
        if (!two) return;
        try o.put(used[1], 8);
        codes[used[0]] = .{ .bits = 0, .len = 1 };
        codes[used[1]] = .{ .bits = 1, .len = 1 };
        return;
    }
    var lengths_room: [max_symbols]u4 = undefined;
    const lengths = lengths_room[0..counts.len];
    codeLengths(counts, 15, lengths);
    try writeLengths(o, lengths);
    assign(lengths, codes);
}

/// The canonical code of `lengths`; one symbol alone takes no bits.
fn assign(lengths: []const u4, codes: []Code) void {
    var of_length: [16]u16 = @splat(0);
    var used: usize = 0;
    for (lengths) |l| if (l != 0) {
        of_length[l] += 1;
        used += 1;
    };
    @memset(codes, .{});
    if (used <= 1) return;
    var next: [16]u16 = @splat(0);
    for (1..16) |l| next[l] = if (l == 1) 0 else (next[l - 1] + of_length[l - 1]) << 1;
    for (lengths, codes) |l, *c| if (l != 0) {
        c.* = .{ .bits = @bitReverse(next[l]) >> @intCast(@as(u5, 16) - l), .len = l };
        next[l] += 1;
    };
}

/// Code lengths, as runs, by a code of their own.
fn writeLengths(o: *Output, lengths: []const u4) Allocator.Error!void {
    const Run = struct { symbol: u8, extra: u8 = 0 };
    const extra_bits = [3]u5{ 2, 3, 7 };
    var runs: [max_symbols]Run = undefined;
    var n: usize = 0;
    var last: u4 = 8;
    var i: usize = 0;
    while (i < lengths.len) {
        const l = lengths[i];
        var same: usize = 1;
        while (i + same < lengths.len and lengths[i + same] == l) same += 1;
        i += same;
        if (l != 0 and l != last) {
            runs[n] = .{ .symbol = l };
            n += 1;
            same -= 1;
            last = l;
        }
        while (same > 0) {
            const take: usize = @min(same, if (l == 0) @as(usize, 138) else 6);
            if (take < 3) {
                for (runs[n..][0..take]) |*r| r.* = .{ .symbol = l };
                n += take;
            } else {
                runs[n] = if (l != 0) .{ .symbol = 16, .extra = @intCast(take - 3) } else if (take <= 10) .{ .symbol = 17, .extra = @intCast(take - 3) } else .{ .symbol = 18, .extra = @intCast(take - 11) };
                n += 1;
            }
            same -= take;
        }
    }
    // The zeros at the end are said by a count of the runs before them, where
    // they are worth more than the count.
    var trimmed = n;
    while (trimmed > 2 and (runs[trimmed - 1].symbol == 0 or runs[trimmed - 1].symbol > 16)) trimmed -= 1;
    if (n - trimmed < 2) trimmed = n;

    var counts: [19]u32 = @splat(0);
    for (runs[0..trimmed]) |r| counts[r.symbol] += 1;
    var of_lengths: [19]u4 = undefined;
    codeLengths(&counts, 7, &of_lengths);
    var given: usize = vp8l.code_length_order.len;
    while (given > 4 and of_lengths[vp8l.code_length_order[given - 1]] == 0) given -= 1;
    try o.put(0, 1);
    try o.put(@intCast(given - 4), 4);
    for (vp8l.code_length_order[0..given]) |s| try o.put(of_lengths[s], 3);
    var codes: [19]Code = undefined;
    assign(&of_lengths, &codes);

    try o.put(@intFromBool(trimmed != n), 1);
    if (trimmed != n) {
        const v: u32 = @intCast(trimmed - 2);
        const pairs = if (v == 0) 1 else std.math.log2_int(u32, v) / 2 + 1;
        try o.put(pairs - 1, 3);
        try o.put(v, pairs * 2);
    }
    for (runs[0..trimmed]) |r| {
        try o.put(codes[r.symbol].bits, codes[r.symbol].len);
        if (r.symbol >= 16) try o.put(r.extra, extra_bits[r.symbol - 16]);
    }
}

/// The lengths, at most `limit`, of an optimal prefix code for `counts`; where
/// it would be longer, of one for counts evened out until it is not. One
/// symbol alone has a length of 1.
fn codeLengths(counts: []const u32, limit: u4, lengths: []u4) void {
    const Leaf = struct {
        count: u32,
        symbol: u16,

        fn rarer(_: void, a: @This(), b: @This()) bool {
            return if (a.count != b.count) a.count < b.count else a.symbol < b.symbol;
        }
    };
    var leaves_room: [max_symbols]Leaf = undefined;
    var n: usize = 0;
    @memset(lengths, 0);
    for (counts, 0..) |c, s| if (c != 0) {
        leaves_room[n] = .{ .count = c, .symbol = @intCast(s) };
        n += 1;
    };
    const leaves = leaves_room[0..n];
    if (n == 0) return;
    if (n == 1) {
        lengths[leaves[0].symbol] = 1;
        return;
    }
    std.mem.sortUnstable(Leaf, leaves, {}, Leaf.rarer);
    var least: u32 = 1;
    while (true) : (least *= 2) {
        // The leaves, then the nodes as they are made, both rising in weight.
        var weights: [2 * max_symbols]u64 = undefined;
        var parents: [2 * max_symbols]u16 = undefined;
        for (leaves, 0..) |l, i| weights[i] = @max(l.count, least);
        var leaf: usize = 0;
        var node = n;
        for (n..2 * n - 1) |made| {
            weights[made] = 0;
            for (0..2) |_| {
                const from_leaf = leaf < n and (node == made or weights[leaf] <= weights[node]);
                const one = if (from_leaf) leaf else node;
                if (from_leaf) leaf += 1 else node += 1;
                weights[made] += weights[one];
                parents[one] = @intCast(made);
            }
        }
        var depths: [2 * max_symbols]u16 = undefined;
        depths[2 * n - 2] = 0;
        var i = 2 * n - 2;
        while (i > 0) {
            i -= 1;
            depths[i] = depths[parents[i]] + 1;
        }
        // The rarest is the deepest.
        if (depths[0] > limit) continue;
        for (leaves, depths[0..n]) |l, d| lengths[l.symbol] = @intCast(d);
        return;
    }
}

test "log2 in whole numbers" {
    try std.testing.expectEqual(@as(u32, 0), log2(1));
    try std.testing.expectEqual(@as(u32, 31 << frac), log2(1 << 31));
    // log2(3) is 1.58496.
    try std.testing.expectEqual(@as(u32, 6492), log2(3));
}

test "every length and distance is read back from its symbol and bits" {
    for (1..5000) |v| {
        const p: Prefix = .of(@intCast(v));
        const back = if (p.symbol < 4) @as(u32, p.symbol) + 1 else ((@as(u32, 2) + (p.symbol & 1)) << p.count) + p.bits + 1;
        try std.testing.expectEqual(v, back);
        try std.testing.expect(v < Prefix.past(p.symbol));
        if (p.symbol > 0) try std.testing.expect(v >= Prefix.past(p.symbol - 1));
    }
}

test "a code is held to its longest length, and is whole" {
    // Counts that double have a code as long as they are many.
    var counts: [28]u32 = undefined;
    for (&counts, 0..) |*c, i| c.* = @as(u32, 1) << @intCast(i);
    for ([_]u4{ 7, 15 }) |limit| {
        var lengths: [28]u4 = undefined;
        codeLengths(&counts, limit, &lengths);
        var sum: u32 = 0;
        for (lengths) |l| {
            try std.testing.expect(l > 0 and l <= limit);
            sum += @as(u32, 1) << (limit - l);
        }
        try std.testing.expectEqual(@as(u32, 1) << limit, sum);
    }
}
