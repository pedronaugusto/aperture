//! OpenEXR read: the header of each part at `init`, then the blocks of the
//! picture asked for, in whatever order the file has them.
//!
//! The picture is the display window: what the data window has outside it is
//! dropped, and what lies outside the data window is clear.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const pixel = @import("../pixel.zig");
const Image = @import("../Image.zig");
const FloatImage = @import("../FloatImage.zig");
const Info = @import("../Info.zig");
const Limits = @import("../Limits.zig");
const Source = @import("../Source.zig");
const Diagnostic = @import("../Diagnostic.zig");
const plain = @import("../plain.zig");
const render = @import("../render.zig");
const header = @import("header.zig");
const blocks = @import("blocks.zig");
const piz = @import("piz.zig");
const dwa = @import("dwa.zig");

pub const Window = enum {
    /// The picture as it is to be shown.
    display,
    /// Every pixel the file has, and no other.
    data,
};

pub const Options = struct {
    limits: Limits = .{},
    diagnostic: ?*Diagnostic = null,
    window: Window = .display,
    /// Of a file of several pictures, the name of one: a part's, or what
    /// stands before the last point of its channels' names, as
    /// `Decoder.layers` gives them; empty, the first of channels without such a
    /// name. Null, the first that has colours.
    layer: ?[]const u8 = null,
};

pub const InitError = plain.InitError || error{OutOfMemory};
pub const ReadError = plain.ReadError;

/// Private: the channels a picture is made of, by their places in the part:
/// null for one the file does not have.
pub const Picture = struct {
    part: usize,
    kind: Kind,
    /// Red, green and blue; or one that is all three; or luminance, and red's
    /// and blue's difference from it over it.
    channels: [3]?usize,
    alpha: ?usize,

    const Kind = enum { rgb, gray, luminance };

    /// Of the channels of `part` whose names are `layer` and a point before one
    /// of these; null where there is no picture in them.
    fn find(parts: []const header.Part, part: usize, layer: []const u8) ?Picture {
        const p = &parts[part];
        if (p.deep) return null;
        var by: [7]?usize = @splat(null);
        const names = [_][]const u8{ "R", "G", "B", "A", "Y", "RY", "BY" };
        var only: ?usize = null;
        var others: usize = 0;
        for (p.channels, 0..) |c, i| {
            const own, const last = split(c.name);
            if (!std.mem.eql(u8, own, layer)) continue;
            for (names, &by) |name, *at| {
                if (std.mem.eql(u8, last, name)) at.* = i;
            }
            if (std.mem.eql(u8, last, "A")) continue;
            only = i;
            others += 1;
        }
        if (by[0] != null or by[1] != null or by[2] != null) return .{ .part = part, .kind = .rgb, .channels = by[0..3].*, .alpha = by[3] };
        if (by[4] != null and by[5] != null and by[6] != null) return .{ .part = part, .kind = .luminance, .channels = by[4..7].*, .alpha = by[3] };
        const one = by[4] orelse if (others == 1) only else null;
        return .{ .part = part, .kind = .gray, .channels = .{ one orelse return null, null, null }, .alpha = by[3] };
    }

    fn hasColour(p: Picture) bool {
        return p.kind != .gray;
    }

    /// Its channels, with alpha.
    fn all(p: Picture) [4]?usize {
        return p.channels ++ [1]?usize{p.alpha};
    }
};

/// A channel's layer, and its own name in it.
fn split(name: []const u8) struct { []const u8, []const u8 } {
    const at = std.mem.findScalarLast(u8, name, '.') orelse return .{ "", name };
    return .{ name[0..at], name[at + 1 ..] };
}

pub const Decoder = struct {
    gpa: Allocator,
    options: Options,
    /// Private: the input, and what of it the headers have said.
    src: Source,
    parts: []header.Part,
    picture: Picture,
    /// Private: the window's first pixel, and its sides.
    origin: [2]i32,
    width: Image.Dimension,
    height: Image.Dimension,
    /// The names `Options.layer` takes, borrowed from the decoder: of each part
    /// with a picture, and of each group of channels that is one. A file of one
    /// picture without a name has none.
    layers: [][]const u8,
    /// Private: what a later call gives, the pixels read or lost.
    stopped: ?ReadError = null,
    budget: aegis.bounded.Budget(usize),

    pub fn init(gpa: Allocator, reader: *Io.Reader, options: Options) InitError!Decoder {
        var src: Source = .{ .in = reader, .diagnostic = options.diagnostic };
        var budget: aegis.bounded.Budget(usize) = .init(options.limits.memory.raw());
        const parts = try header.read(gpa, &src, .{ .memory = &budget, .bytes = options.limits.metadata.convert(u64).raw(), .parts = options.limits.frames.raw() });
        errdefer free(gpa, parts);
        const layers = try layersOf(gpa, parts, &budget, &src);
        errdefer gpa.free(layers);
        const picture = choose(parts, layers, options.layer) orelse {
            for (parts) |p| {
                if (!p.deep) break;
            } else return src.fail(error.Unsupported, .exr_kind, 8);
            return src.fail(error.Unsupported, .exr_channels, 8);
        };
        const part = &parts[picture.part];
        const window = if (options.window == .data) part.data else part.display;
        const size = window.size() orelse aegis.assert.never("a part's windows have sides (header.read)");
        const data = part.data.size() orelse aegis.assert.never("a part's windows have sides (header.read)");
        // The data window too: its blocks are unpacked whatever is shown.
        for ([_][2]u32{ size, data }) |s| {
            if (aegis.units.Count(Limits.Pixel, u64).fromRaw(@as(u64, s[0]) * s[1]).compare(options.limits.pixels) == .gt) return src.fail(error.TooLarge, .limit, 8);
        }
        return .{
            .gpa = gpa,
            .options = options,
            .src = src,
            .parts = parts,
            .picture = picture,
            .origin = .{ window.left, window.top },
            .width = try plain.side(&src, size[0], 8),
            .height = try plain.side(&src, size[1], 8),
            .layers = layers,
            .budget = budget,
        };
    }

    /// The picture `layer` names, or the first that has colours, else the first
    /// there is.
    fn choose(parts: []const header.Part, layers: []const []const u8, layer: ?[]const u8) ?Picture {
        if (layer) |name| {
            for (parts, 0..) |p, i| {
                if (p.name.len > 0 and std.mem.eql(u8, p.name, name)) if (Picture.find(parts, i, "")) |found| return found;
            }
            for (parts, 0..) |_, i| if (Picture.find(parts, i, name)) |found| return found;
            return null;
        }
        var first: ?Picture = null;
        for (parts, 0..) |_, i| {
            const plainest = Picture.find(parts, i, "");
            for (0..layers.len + 1) |l| {
                const found = (if (l == 0) plainest else Picture.find(parts, i, layers[l - 1])) orelse continue;
                if (found.hasColour()) return found;
                if (first == null) first = found;
            }
        }
        return first;
    }

    fn layersOf(gpa: Allocator, parts: []const header.Part, budget: *aegis.bounded.Budget(usize), src: *const Source) InitError![][]const u8 {
        var most: usize = parts.len;
        for (parts) |p| most += p.channels.len;
        budget.consume(most * @sizeOf([]const u8)) catch return src.fail(error.TooLarge, .limit, 8);
        var list: std.ArrayList([]const u8) = try .initCapacity(gpa, most);
        errdefer list.deinit(gpa);
        for (parts, 0..) |p, i| {
            if (p.name.len > 0 and Picture.find(parts, i, "") != null) list.appendAssumeCapacity(p.name);
            var last: []const u8 = "";
            for (p.channels) |c| {
                const own, _ = split(c.name);
                // The channels are in order, so a layer's stand together but
                // for those of a layer within it.
                if (own.len == 0 or std.mem.eql(u8, own, last)) continue;
                last = own;
                if (named(list.items, own) or Picture.find(parts, i, own) == null) continue;
                list.appendAssumeCapacity(own);
            }
        }
        return list.toOwnedSlice(gpa);
    }

    fn named(list: []const []const u8, name: []const u8) bool {
        for (list) |l| if (std.mem.eql(u8, l, name)) return true;
        return false;
    }

    fn free(gpa: Allocator, parts: []header.Part) void {
        for (parts) |*p| p.deinit(gpa);
        gpa.free(parts);
    }

    pub fn deinit(d: *Decoder) void {
        free(d.gpa, d.parts);
        d.gpa.free(d.layers);
        d.* = undefined;
    }

    pub fn info(d: *const Decoder) Info {
        const part = &d.parts[d.picture.part];
        var halves = true;
        for (d.picture.all()) |c| {
            if (c) |i| halves = halves and part.channels[i].sample == .half;
        }
        return .{
            .format = .exr,
            .width = d.width,
            .height = d.height,
            .native = if (d.picture.hasColour()) .rgba16 else .graya16,
            .colour = .rendered(part.primaries),
            .density = densityOf(part),
            .float = .{ .format = if (halves) .rgba16f else .rgba32f, .primaries = part.primaries },
        };
    }

    /// The pixels to an inch across, and down by a pixel's shape; or the shape
    /// alone, a pixel being `y` wide where it is `x` high.
    fn densityOf(part: *const header.Part) ?Info.Density {
        const aspect: f64 = part.aspect;
        if (!(aspect > 0.001 and aspect < 1000)) return null;
        if (part.density) |across| if (across >= 1 and across < 1e6) {
            return Info.Density.stored(@intFromFloat(@round(across)), @intFromFloat(@round(@as(f64, across) * aspect)), .inch);
        };
        return Info.Density.stored(10_000, @intFromFloat(@round(10_000 * aspect)), .aspect);
    }

    /// The picture's light, allocated from the decoder's allocator; `io` is
    /// checked for a cancel once per block. The pixels are read from the input
    /// once: after an error in them (a cancel too), a later call gives that
    /// error, and after they were given, `Truncated`. The picture is held to
    /// `Limits.memory` while it is made, and is the caller's after.
    pub fn decodeFloat(d: *Decoder, io: Io, want: FloatImage.Format) ReadError!FloatImage {
        if (d.stopped) |err| return err;
        const size = FloatImage.sizeOf(want, d.width, d.height) orelse return d.src.fail(error.TooLarge, .limit, 8);
        var held = d.budget.reserve(size) catch return d.src.fail(error.TooLarge, .limit, 8);
        defer held.release();
        var image: FloatImage = try .alloc(d.gpa, want, d.width, d.height);
        errdefer image.deinit();
        try d.into(io, .{ .light = image.mutable() });
        return image;
    }

    /// The picture as `render` shows it at its own exposure, in `want` (not
    /// `indexed8`); as `decodeFloat` else.
    pub fn decode(d: *Decoder, io: Io, want: pixel.PixelFormat) ReadError!Image {
        if (d.stopped) |err| return err;
        if (want == .indexed8) return error.Unsupported;
        const stride = want.rowBytes(d.width.raw());
        const size = stride.mul(d.height.raw()) catch return d.src.fail(error.TooLarge, .limit, 8);
        var held = d.budget.reserve(size.raw()) catch return d.src.fail(error.TooLarge, .limit, 8);
        defer held.release();
        const pixels = try d.gpa.alloc(u8, size.raw());
        var image: Image = .{ .gpa = d.gpa, .width = d.width, .height = d.height, .format = want, .stride = stride, .pixels = pixels };
        errdefer image.deinit();
        try d.into(io, .{ .pixels = image.mutable() });
        return image;
    }

    fn into(d: *Decoder, io: Io, sink: render.Sink) ReadError!void {
        const held = d.budget;
        defer d.budget = held;
        var work: Work = try .init(d, sink);
        defer work.deinit(d.gpa);
        const from = d.src.offset;
        work.all(io) catch |err| {
            // Before a byte was read, nothing is lost.
            if (d.src.offset != from) d.stopped = err;
            return err;
        };
        d.stopped = error.Truncated;
    }
};

/// One picture's blocks on their way into a sink.
const Work = struct {
    d: *Decoder,
    part: *const header.Part,
    sink: render.Sink,
    /// The data window's sides, and a block's at the most.
    size: [2]u32,
    each: [2]u32,
    /// A block packed, on its way, and unpacked, each as long as the longest.
    stored: []u8,
    scratch: []u16,
    unpacked: []u8,
    /// A row of a block as light.
    row: [][4]f32,
    /// A number for each channel, and what the compression needs beside.
    next_: []usize,
    working: Working,
    /// The blocks read, by their place from left to right, then down.
    seen: std.bit_set.Dynamic,
    /// A sample for each pixel that has one, of a picture whose channels are not
    /// all whole: they are put together at the end.
    planes: ?[4][]f32 = null,

    const Working = union(enum) {
        none,
        piz: *piz.Working,
        dwa: *dwa.Working,

        fn deinit(w: Working, gpa: Allocator) void {
            switch (w) {
                .none => {},
                .piz => |p| gpa.destroy(p),
                .dwa => |p| p.destroy(gpa),
            }
        }
    };

    fn init(d: *Decoder, sink: render.Sink) ReadError!Work {
        const part = &d.parts[d.picture.part];
        const size = part.data.size() orelse aegis.assert.never("a part's windows have sides (header.read)");
        const each: [2]u32 = if (part.tiles) |t| .{ @min(t.width, size[0]), @min(t.height, size[1]) } else .{ size[0], @min(part.compression.lines(), size[1]) };
        const count = header.across(size[0], each[0]) * header.across(size[1], each[1]);
        // The channels sampled in part begin with the window's first row, where
        // a block has most of them.
        const longest = std.math.cast(usize, part.unpacked(part.data.left, part.data.top, each)) orelse return d.src.fail(error.TooLarge, .limit, 8);
        // A picture's pixels are few to the work of one with many channels.
        const samples = @as(u64, size[0]) * size[1] * part.channels.len;
        if (aegis.units.Count(Limits.Pixel, u64).fromRaw(samples / 4).compare(d.options.limits.work) == .gt) return d.src.fail(error.TooLarge, .limit, 8);
        const eights = if (part.compression == .dwaa or part.compression == .dwab) dwa.Working.eightsOf(part, each) else 0;
        const more: u64 = switch (part.compression) {
            .piz => @sizeOf(piz.Working),
            .dwaa, .dwab => dwa.Working.cost(part, longest, eights),
            else => 0,
        };
        var cost: u64 = @as(u64, longest) * 3 + @as(u64, each[0]) * @sizeOf([4]f32) + part.channels.len * @sizeOf(usize) + count / 8 + 8 + more;
        const whole = d.picture.kind != .luminance and for (d.picture.all()) |c| {
            if (c) |i| if (part.channels[i].across != 1 or part.channels[i].down != 1) break false;
        } else true;
        if (!whole) for (d.picture.all()) |c| {
            if (c) |i| cost += planeLen(part, i, size) * @sizeOf(f32);
        };
        d.budget.consume(std.math.cast(usize, cost) orelse return d.src.fail(error.TooLarge, .limit, 8)) catch return d.src.fail(error.TooLarge, .limit, 8);

        const gpa = d.gpa;
        const stored = try gpa.alloc(u8, longest);
        errdefer gpa.free(stored);
        const scratch = try gpa.alloc(u16, longest / 2 + longest % 2);
        errdefer gpa.free(scratch);
        const unpacked = try gpa.alloc(u8, longest);
        errdefer gpa.free(unpacked);
        const row = try gpa.alloc([4]f32, each[0]);
        errdefer gpa.free(row);
        const next_ = try gpa.alloc(usize, part.channels.len);
        errdefer gpa.free(next_);
        const working: Working = switch (part.compression) {
            .piz => .{ .piz = try gpa.create(piz.Working) },
            .dwaa, .dwab => .{ .dwa = try .create(gpa, part, longest, @intCast(eights)) },
            else => .none,
        };
        errdefer working.deinit(gpa);
        var w: Work = .{
            .d = d,
            .part = part,
            .sink = sink,
            .size = size,
            .each = each,
            .stored = stored,
            .scratch = scratch,
            .unpacked = unpacked,
            .row = row,
            .next_ = next_,
            .working = working,
            .seen = try .initEmpty(gpa, @intCast(count)),
        };
        errdefer w.seen.deinit(gpa);
        if (!whole) {
            var planes: [4][]f32 = @splat(&.{});
            errdefer for (planes) |p| gpa.free(p);
            for (d.picture.all(), &planes) |c, *p| {
                if (c) |i| p.* = try gpa.alloc(f32, @intCast(planeLen(part, i, size)));
            }
            w.planes = planes;
        }
        return w;
    }

    fn deinit(w: *Work, gpa: Allocator) void {
        gpa.free(w.stored);
        gpa.free(w.scratch);
        gpa.free(w.unpacked);
        gpa.free(w.row);
        gpa.free(w.next_);
        w.working.deinit(gpa);
        w.seen.deinit(gpa);
        if (w.planes) |planes| for (planes) |p| gpa.free(p);
        w.* = undefined;
    }

    fn planeLen(part: *const header.Part, channel: usize, size: [2]u32) u64 {
        const c = part.channels[channel];
        return header.samplesIn(part.data.left, size[0], c.across) * header.samplesIn(part.data.top, size[1], c.down);
    }

    fn all(w: *Work, io: Io) ReadError!void {
        const src = &w.d.src;
        try io.checkCancel();
        // Each block says where it belongs, so the tables of where each lies,
        // which a file cut short never got, are passed over.
        for (w.d.parts) |p| {
            const table = std.math.mul(u64, p.chunks, 8) catch return src.fail(error.Truncated, .truncated, src.offset);
            try src.skip(table);
        }
        // What no block covers.
        w.sink.clear();
        var left = w.seen.capacity();
        while (left > 0) {
            try io.checkCancel();
            const block = try w.next() orelse continue;
            left -= 1;
            try w.show(&block);
        }
        if (w.planes != null) try w.together(io);
    }

    /// The next block of the picture, unpacked; null after one of another part
    /// or level, passed over.
    fn next(w: *Work) ReadError!?blocks.Block {
        const src = &w.d.src;
        const at = src.offset;
        const parts = w.d.parts;
        const from: usize = if (parts.len == 1) 0 else try src.int(u32, .little);
        if (from >= parts.len) return src.fail(error.Invalid, .exr_block, at);
        const p = &parts[from];
        // Where: the tile and its level, or the first row.
        var place: [4]i32 = @splat(0);
        for (place[0..@as(usize, if (p.tiles != null) 4 else 1)]) |*n| n.* = try src.int(i32, .little);
        if (p.deep) {
            // The counts' size and the samples', packed, and unpacked.
            var sizes: [3]u64 = undefined;
            for (&sizes) |*s| s.* = try src.int(u64, .little);
            try src.skip(std.math.add(u64, sizes[0], sizes[1]) catch return src.fail(error.Invalid, .exr_block, at));
            return null;
        }
        const len = try src.int(u32, .little);
        if (p != w.part or (p.tiles != null and (place[2] != 0 or place[3] != 0))) {
            try src.skip(len);
            return null;
        }
        const block = w.blockAt(place) orelse return src.fail(error.Invalid, .exr_block, at);
        const size: usize = @intCast(p.unpacked(block.x, block.y, block.size));
        if (len > size) return src.fail(error.Invalid, .exr_block, at);
        const stored = w.stored[0..len];
        try src.take(stored);
        const scratch = std.mem.sliceAsBytes(w.scratch)[0..size];
        const out = w.unpacked[0..size];
        // One that packing would make no shorter is stored as it is.
        if (len == size) {
            @memcpy(out, stored);
            return block;
        }
        (switch (p.compression) {
            .none => error.Invalid,
            .rle => blocks.rle(stored, scratch, out),
            .zips, .zip => blocks.zip(stored, scratch, out),
            .piz => piz.unpack(w.working.piz, stored, w.scratch[0 .. size / 2], out, &block),
            .pxr24 => blocks.pxr24(stored, scratch, out, &block),
            .b44, .b44a => blocks.b44(stored, scratch, out, &block),
            .dwaa, .dwab => dwa.unpack(w.working.dwa, stored, scratch, out, &block),
        }) catch return src.fail(error.Invalid, .pixel_data, at);
        return block;
    }

    /// The block a chunk says it is, marked as read; null where there is none
    /// such, or it was read before.
    fn blockAt(w: *Work, place: [4]i32) ?blocks.Block {
        const columns = header.across(w.size[0], w.each[0]);
        const down = header.across(w.size[1], w.each[1]);
        const x: i64, const y: i64 = at: {
            if (w.part.tiles != null) break :at .{ place[0], place[1] };
            const rows = @as(i64, place[0]) - w.part.data.top;
            if (@mod(rows, w.each[1]) != 0) return null;
            break :at .{ 0, @divExact(rows, w.each[1]) };
        };
        if (x < 0 or y < 0 or x >= columns or y >= down) return null;
        const i: usize = @intCast(@as(u64, @intCast(y)) * columns + @as(u64, @intCast(x)));
        if (w.seen.isSet(i)) return null;
        w.seen.set(i);
        const left: u32 = @intCast(x * w.each[0]);
        const top: u32 = @intCast(y * w.each[1]);
        return .{
            .part = w.part,
            .x = @as(i64, w.part.data.left) + left,
            .y = @as(i64, w.part.data.top) + top,
            .size = .{ @min(w.each[0], w.size[0] - left), @min(w.each[1], w.size[1] - top) },
            .next = w.next_,
        };
    }

    /// A block's channels of the picture into the sink, or into their planes.
    fn show(w: *Work, block: *const blocks.Block) ReadError!void {
        const picture = w.d.picture;
        var runs = block.runs();
        const row = w.row[0..block.size[0]];
        var in_row: ?u32 = null;
        while (runs.next()) |run| {
            const c = w.part.channels[run.channel];
            const bytes = w.unpacked[run.at..][0 .. run.samples * c.sample.bytes()];
            for (picture.all(), 0..) |maybe, i| {
                if (maybe == null or maybe.? != run.channel) continue;
                if (w.planes) |planes| {
                    // The window begins with a sample both ways.
                    const across = header.samplesIn(w.part.data.left, w.size[0], c.across);
                    const y: u64 = @intCast(@divExact(block.y + run.row - w.part.data.top, c.down));
                    const out = planes[i][@intCast(y * across)..][0..run.samples];
                    for (out, 0..) |*v, x| v.* = sampleAt(c.sample, bytes, x);
                    continue;
                }
                if (in_row != run.row) {
                    if (in_row) |y| w.put(block, y, row);
                    in_row = run.row;
                    @memset(row, .{ 0, 0, 0, 1 });
                }
                channelInto(row, i, c.sample, bytes);
                if (picture.kind == .gray and i == 0) for (row) |*p| {
                    p[1] = p[0];
                    p[2] = p[0];
                };
            }
        }
        if (in_row) |y| w.put(block, y, row);
    }

    /// Row `y` of `block` into the sink, as far as the window shows it.
    fn put(w: *const Work, block: *const blocks.Block, y: u32, row: []const [4]f32) void {
        const down = block.y + y - w.d.origin[1];
        if (down < 0 or down >= w.d.height.widen(i64)) return;
        const from = block.x - w.d.origin[0];
        const skipped: usize = @intCast(@max(0, -from));
        const end = @min(from + @as(i64, @intCast(row.len)), w.d.width.raw());
        if (end <= @max(0, from)) return;
        const len: usize = @intCast(end - @max(0, from));
        w.sink.put(@intCast(@max(0, from)), @intCast(down), row[skipped..][0..len]);
    }

    /// The planes put together: a pixel without a sample of its own has the
    /// nearest of those left of it and above, or for the colour of a luminance
    /// picture what lies between the four around it.
    fn together(w: *Work, io: Io) ReadError!void {
        const planes = w.planes.?;
        const picture = w.d.picture;
        const weights = luminance(w.part.primaries);
        const whole: blocks.Block = .{ .part = w.part, .x = w.part.data.left, .y = w.part.data.top, .size = w.size, .next = w.next_ };
        var x0: u32 = 0;
        for (0..w.size[1]) |y| {
            if (y % 64 == 0) try io.checkCancel();
            x0 = 0;
            while (x0 < w.size[0]) : (x0 += w.each[0]) {
                const row = w.row[0..@min(w.each[0], w.size[0] - x0)];
                for (row, x0..) |*p, x| {
                    p.* = .{ 0, 0, 0, 1 };
                    for (picture.all(), 0..) |maybe, i| {
                        const c = w.part.channels[maybe orelse continue];
                        const plane: Plane = .{ .samples = planes[i], .across = @intCast(header.samplesIn(w.part.data.left, w.size[0], c.across)), .every = .{ c.across, c.down } };
                        p[i] = if (picture.kind == .luminance and i > 0 and i < 3) plane.between(x, y) else plane.nearest(x, y);
                    }
                    switch (picture.kind) {
                        .rgb => {},
                        .gray => p[0..3].* = @splat(p[0]),
                        .luminance => {
                            const l = p[0];
                            const red = (p[1] + 1) * l;
                            const blue = (p[2] + 1) * l;
                            p[0..3].* = .{ red, (l - red * weights[0] - blue * weights[2]) / weights[1], blue };
                        },
                    }
                }
                var shifted = whole;
                shifted.x += x0;
                w.put(&shifted, @intCast(y), row);
            }
        }
    }
};

/// A channel's samples, `across` in a row, each for so many pixels both ways.
const Plane = struct {
    samples: []const f32,
    across: usize,
    every: [2]u31,

    fn nearest(p: Plane, x: usize, y: usize) f32 {
        return p.samples[y / p.every[1] * p.across + x / p.every[0]];
    }

    fn between(p: Plane, x: usize, y: usize) f32 {
        const down = p.samples.len / p.across;
        const left = x / p.every[0];
        const top = y / p.every[1];
        const right = @min(left + 1, p.across - 1);
        const below = @min(top + 1, down - 1);
        const fx = @as(f32, @floatFromInt(x % p.every[0])) / @as(f32, @floatFromInt(p.every[0]));
        const fy = @as(f32, @floatFromInt(y % p.every[1])) / @as(f32, @floatFromInt(p.every[1]));
        const upper = p.samples[top * p.across + left] * (1 - fx) + p.samples[top * p.across + right] * fx;
        const lower = p.samples[below * p.across + left] * (1 - fx) + p.samples[below * p.across + right] * fx;
        return upper * (1 - fy) + lower * fy;
    }
};

/// What of a colour's luminance each of red, green and blue is: Rec. 709's, or
/// those of the file's own primaries.
fn luminance(own: ?Info.Colour.Primaries) [3]f32 {
    const p = own orelse return .{ 0.2126, 0.7152, 0.0722 };
    // Each primary's Y where the three of them together are white, whose Y is
    // 1: Cramer's rule on their x, y and z over y.
    var m: [3][3]f64 = undefined;
    for ([_][2]u32{ p.red, p.green, p.blue }, 0..) |c, i| {
        const x, const y = .{ @as(f64, @floatFromInt(c[0])) / 100_000, @as(f64, @floatFromInt(c[1])) / 100_000 };
        m[i] = .{ x, y, 1 - x - y };
    }
    const wx, const wy = .{ @as(f64, @floatFromInt(p.white[0])) / 100_000, @as(f64, @floatFromInt(p.white[1])) / 100_000 };
    const white: [3]f64 = .{ wx / wy, 1, (1 - wx - wy) / wy };
    const whole = determinant(m);
    var out: [3]f32 = undefined;
    for (&out, 0..) |*o, i| {
        var with = m;
        with[i] = white;
        o.* = @floatCast(determinant(with) / whole * m[i][1]);
    }
    for (out) |o| if (!std.math.isFinite(o)) return luminance(null);
    return if (out[1] == 0) luminance(null) else out;
}

fn determinant(m: [3][3]f64) f64 {
    return m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]) - m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0]) + m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0]);
}

fn sampleAt(kind: header.Sample, bytes: []const u8, i: usize) f32 {
    return switch (kind) {
        .half => @as(f16, @bitCast(std.mem.readInt(u16, bytes[2 * i ..][0..2], .little))),
        .float => @bitCast(std.mem.readInt(u32, bytes[4 * i ..][0..4], .little)),
        .uint => @floatFromInt(std.mem.readInt(u32, bytes[4 * i ..][0..4], .little)),
    };
}

/// `bytes`, a sample for each pixel of `row`, as its channel `to`.
fn channelInto(row: [][4]f32, to: usize, kind: header.Sample, bytes: []const u8) void {
    switch (kind) {
        inline else => |k| for (row, 0..) |*p, x| {
            p[to] = sampleAt(k, bytes, x);
        },
    }
}

test "luminance is Rec. 709's, and a file's own primaries say the same of the same" {
    const testing = std.testing;
    const own = luminance(.{ .white = .{ 31270, 32900 }, .red = .{ 64000, 33000 }, .green = .{ 30000, 60000 }, .blue = .{ 15000, 6000 } });
    for (own, luminance(null)) |a, b| try testing.expectApproxEqAbs(b, a, 1e-4);
    // Three primaries on one line are none.
    try testing.expectEqual(luminance(null), luminance(.{ .white = .{ 31270, 32900 }, .red = .{ 10000, 10000 }, .green = .{ 20000, 20000 }, .blue = .{ 30000, 30000 } }));
}
