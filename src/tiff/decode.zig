//! TIFF read: the file and where its pages lie at `init`, then any page, a strip
//! or a tile at a time.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const warp = @import("warp");
const pixel = @import("../pixel.zig");
const Image = @import("../Image.zig");
const FloatImage = @import("../FloatImage.zig");
const Info = @import("../Info.zig");
const Limits = @import("../Limits.zig");
const plain = @import("../plain.zig");
const render = @import("../render.zig");
const jpeg = @import("../jpeg.zig");
const directory = @import("directory.zig");
const blocks = @import("blocks.zig");

const Page = directory.Page;

pub const InitError = plain.InitError || error{OutOfMemory};
pub const ReadError = plain.ReadError;

/// How often a block's rows check their `io` for a cancel.
const band_rows = 64;

/// What `Decoder.info` gives, `reader` read no further than the first page's
/// directory and its fields' values lie: past the pixels where they stand before
/// it, as most writers put them, and what is read is held until then. What it
/// borrows is allocated from `arena`, and freed with it.
pub fn info(arena: Allocator, reader: *Io.Reader, options: plain.Options) InitError!Info {
    var budget: aegis.bounded.Budget(usize) = .init(options.limits.memory.raw());
    var held: std.ArrayList(u8) = .empty;
    // The first bytes of either kind of file.
    var wanted: u64 = 16;
    var ended = false;
    while (true) {
        while (!ended and held.items.len < wanted) {
            // Never more at once than there is already: a place the file does not have
            // takes no memory.
            const step: usize = @intCast(@min(wanted - held.items.len, @max(held.items.len, 4096), budget.remaining()));
            if (step == 0) {
                if (options.diagnostic) |p| p.* = .{ .offset = .fromRaw(0), .reason = .limit };
                return error.TooLarge;
            }
            budget.consume(step) catch aegis.assert.never("no more is read than remains");
            const n = try reader.readSliceShort(try held.addManyAsSlice(arena, step));
            held.items.len -= step - n;
            ended = n < step;
        }
        wanted = 0;
        const said = firstInfo(held.items, &wanted, options);
        if (ended or wanted == 0) return said;
    }
}

/// `info` of a file whose first bytes are `bytes`, and by `wanted` how many it
/// takes to say.
fn firstInfo(bytes: []const u8, wanted: *u64, options: plain.Options) InitError!Info {
    var file: directory.File = try .open(bytes, options.diagnostic);
    file.wanted = wanted;
    const page: Page = try .read(try file.directory(file.first));
    try admit(&file, &page, options.limits);
    return page.info();
}

/// Refuses a page of more pixels than `limits` allows, its blocks' counted as
/// they are, not only what of them the page shows.
fn admit(file: *const directory.File, page: *const Page, limits: Limits) error{TooLarge}!void {
    const grid: Grid = .of(page);
    const Pixels = aegis.units.Count(Limits.Pixel, u64);
    const own: Pixels = .fromRaw(page.width.widen(u64) * page.height.widen(u64));
    const one = @as(u64, page.block[0]) * page.block[1];
    const every = std.math.mul(u64, one, @as(u64, grid.across) * grid.down) catch std.math.maxInt(u64);
    const work = std.math.mul(u64, every, if (page.separate) page.samples else 1) catch std.math.maxInt(u64);
    const refused = own.compare(limits.pixels) == .gt or Pixels.fromRaw(one).compare(limits.pixels) == .gt or Pixels.fromRaw(work).compare(limits.work) == .gt;
    if (refused) return file.fail(error.TooLarge, .limit, page.at);
}

/// Reads a TIFF: the whole file and the first page's directory at `init`, then
/// any of its pages, any number of times.
pub const Decoder = struct {
    gpa: Allocator,
    options: plain.Options,
    /// The pages the file has, the first of them the one `info` and `decode` are
    /// of. Some are a page before them again, smaller, or its mask.
    pages: usize,
    /// Private: the file, where each page's directory lies, and the first page.
    bytes: []u8,
    file: directory.File,
    places: []u64,
    first: Page,
    budget: aegis.bounded.Budget(usize),

    pub fn init(gpa: Allocator, reader: *Io.Reader, options: plain.Options) InitError!Decoder {
        var budget: aegis.bounded.Budget(usize) = .init(options.limits.memory.raw());
        const bytes = reader.allocRemaining(gpa, .limited(options.limits.memory.raw())) catch |err| return switch (err) {
            error.StreamTooLong => {
                if (options.diagnostic) |p| p.* = .{ .offset = .fromRaw(0), .reason = .limit };
                return error.TooLarge;
            },
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed => error.ReadFailed,
        };
        errdefer gpa.free(bytes);
        const file: directory.File = try .open(bytes, options.diagnostic);
        budget.consume(bytes.len) catch return file.fail(error.TooLarge, .limit, 0);
        const places = try placesOf(gpa, &file, &budget, options.limits);
        errdefer gpa.free(places);
        const first: Page = try .read(try file.directory(places[0]));
        try admit(&file, &first, options.limits);
        return .{ .gpa = gpa, .options = options, .pages = places.len, .bytes = bytes, .file = file, .places = places, .first = first, .budget = budget };
    }

    /// Where each directory lies: from the first, each says the next.
    fn placesOf(gpa: Allocator, file: *const directory.File, budget: *aegis.bounded.Budget(usize), limits: Limits) InitError![]u64 {
        var list: std.ArrayList(u64) = .empty;
        errdefer list.deinit(gpa);
        // Directories that lie apart are no longer together than the file: a chain
        // that is longer comes back to one before.
        var left = file.bytes.len;
        var at = file.first;
        while (at != 0 or list.items.len == 0) {
            const d = file.directory(at) catch |err| {
                // A page past the first that is not there ends the file.
                if (list.items.len > 0) break;
                return err;
            };
            if (d.entries.len > left) return file.fail(error.Invalid, .tiff_directory, at);
            left -= d.entries.len;
            if (aegis.units.Count(Limits.Frame, u64).fromRaw(list.items.len).compare(limits.frames.convert(u64)) != .lt) return file.fail(error.TooLarge, .limit, at);
            if (list.items.len == list.capacity) {
                const room = @max(4, 2 * list.capacity);
                budget.consume(room * @sizeOf(u64)) catch return file.fail(error.TooLarge, .limit, at);
                try list.ensureTotalCapacityPrecise(gpa, room);
            }
            list.appendAssumeCapacity(at);
            at = d.next;
        }
        return list.toOwnedSlice(gpa);
    }

    /// The first page's, by its directory.
    pub fn info(d: *const Decoder) Info {
        return d.first.info();
    }

    /// Page `index` of `pages`: its own.
    pub fn pageInfo(d: *const Decoder, index: usize) InitError!Info {
        const page = try d.read(index);
        return page.info();
    }

    fn read(d: *const Decoder, index: usize) InitError!Page {
        aegis.assert.invariant(index < d.pages, "a page is one of those the file has");
        const page: Page = try .read(try d.file.directory(d.places[index]));
        try admit(&d.file, &page, d.options.limits);
        return page;
    }

    /// The first page in `want`, as `decodePage` gives it.
    pub fn decode(d: *Decoder, io: Io, want: pixel.PixelFormat) ReadError!Image {
        return d.decodePage(io, 0, want);
    }

    /// Page `index` of `pages` in `want`, allocated from the decoder's allocator;
    /// `io` is checked for a cancel once per block and per band of its rows. One of
    /// floats is as `render` shows it at its own exposure. It is held to `Limits`
    /// while it is made, the file counted, and is the caller's after. `indexed8` is
    /// given of a page that has a palette alone.
    pub fn decodePage(d: *Decoder, io: Io, index: usize, want: pixel.PixelFormat) ReadError!Image {
        const page = try d.read(index);
        const native = page.native();
        if (want == .indexed8 and native != .indexed8) return error.Unsupported;
        const held = d.budget;
        defer d.budget = held;
        const stride = want.rowBytes(page.width.raw());
        const size = stride.mul(page.height.raw()) catch return d.file.fail(error.TooLarge, .limit, page.at);
        try d.charge(&page, size.raw());
        const pixels = try d.gpa.alloc(u8, size.raw());
        errdefer d.gpa.free(pixels);
        var colours: [256][4]u8 = undefined;
        const palette: ?[]const [4]u8 = if (page.map) |map| colours[0..paletteOf(map, &colours)] else null;
        const own: ?[]const [4]u8 = if (want == .indexed8) try d.gpa.dupe([4]u8, palette.?) else null;
        errdefer if (own) |p| d.gpa.free(p);
        var image: Image = .{ .gpa = d.gpa, .width = page.width, .height = page.height, .format = want, .stride = stride, .pixels = pixels, .palette = own };
        try d.into(io, &page, if (page.float) .{ .light = .{ .pixels = image.mutable() } } else .{ .image = .{ .to = image.mutable(), .palette = palette } });
        return image;
    }

    /// The first page's light, where it is one of floats, as `decodeFloatPage`.
    pub fn decodeFloat(d: *Decoder, io: Io, want: FloatImage.Format) ReadError!FloatImage {
        return d.decodeFloatPage(io, 0, want);
    }

    /// Page `index` of `pages` as light: `Unsupported` where its samples are no
    /// floats. As `decodePage` else.
    pub fn decodeFloatPage(d: *Decoder, io: Io, index: usize, want: FloatImage.Format) ReadError!FloatImage {
        const page = try d.read(index);
        if (!page.float) return d.file.fail(error.Unsupported, .tiff_samples, page.at);
        const held = d.budget;
        defer d.budget = held;
        try d.charge(&page, FloatImage.sizeOf(want, page.width, page.height) orelse return d.file.fail(error.TooLarge, .limit, page.at));
        var image: FloatImage = try .alloc(d.gpa, want, page.width, page.height);
        errdefer image.deinit();
        try d.into(io, &page, .{ .light = .{ .light = image.mutable() } });
        return image;
    }

    fn charge(d: *Decoder, page: *const Page, n: usize) error{TooLarge}!void {
        d.budget.consume(n) catch return d.file.fail(error.TooLarge, .limit, page.at);
    }

    /// Every block of `page` into `sink`.
    fn into(d: *Decoder, io: Io, page: *const Page, sink: Sink) ReadError!void {
        var work: Work = try .init(d, page, sink);
        defer work.deinit(d.gpa);
        const grid: Grid = .of(page);
        for (0..grid.down) |down| for (0..grid.across) |across| {
            try io.checkCancel();
            try work.block(io, .{ @intCast(across), @intCast(down) });
        };
    }

    pub fn deinit(d: *Decoder) void {
        d.gpa.free(d.places);
        d.gpa.free(d.bytes);
        d.* = undefined;
    }
};

/// The blocks of a page, across and down.
const Grid = struct {
    across: u32,
    down: u32,

    fn of(page: *const Page) Grid {
        return .{ .across = std.math.divCeil(u32, page.width.raw(), page.block[0]) catch aegis.assert.never("a block has sides (Page.read)"), .down = std.math.divCeil(u32, page.height.raw(), page.block[1]) catch aegis.assert.never("a block has sides (Page.read)") };
    }
};

/// A palette's colours in 8 bits; how many. Some writers' are of 8 bits already.
fn paletteOf(map: directory.Field, out: *[256][4]u8) usize {
    const n = map.count() / 3;
    var narrow = true;
    for (0..map.count()) |i| narrow = narrow and (map.get(i) orelse 0) < 256;
    for (out[0..n], 0..) |*c, i| {
        for (c[0..3], 0..) |*v, k| {
            const wide: u16 = @intCast(map.get((k * n) + i) orelse 0);
            v.* = @truncate(if (narrow) wide else wide >> 8);
        }
        c[3] = 255;
    }
    return n;
}

const Sink = union(enum) {
    image: struct { to: Image.Mutable, palette: ?[]const [4]u8 },
    light: render.Sink,
};

/// A page's blocks on their way into a sink.
const Work = struct {
    d: *Decoder,
    page: *const Page,
    sink: Sink,
    native: pixel.PixelFormat,
    /// A block unpacked, one kind of sample after another where they stand apart.
    unpacked: []u8,
    /// A row of one as it is stored, and in the native format.
    held: []u8,
    row: []u8,
    /// Its compressed bytes turned round, or JPEG's tables and a block of them.
    turned: []u8,
    lzw: ?*warp.lzw.Decompress,

    fn init(d: *Decoder, page: *const Page, sink: Sink) ReadError!Work {
        const shape = shapeOf(page, page.block[1]);
        const parts: u64 = if (page.separate) used(page) else 1;
        const bytes = std.math.mul(u64, @as(u64, shape.rowBytes(page.bits)) * shape.rows, parts) catch return d.file.fail(error.TooLarge, .limit, page.at);
        const size = std.math.cast(usize, bytes) orelse return d.file.fail(error.TooLarge, .limit, page.at);
        const native = page.native();
        var longest: u64 = 0;
        if (page.reversed or page.compression == .jpeg) {
            const counts = page.counts orelse return d.file.fail(error.Invalid, .tiff_field, page.at);
            for (0..counts.count()) |i| longest = @max(longest, counts.get(i) orelse 0);
            longest = @min(longest, d.bytes.len) + if (page.tables) |t| t.len else 0;
        }
        const row_len = native.rowBytes(@min(page.block[0], page.width.raw())).raw();
        const lzw_len: usize = if (page.compression == .lzw) @sizeOf(warp.lzw.Decompress) else 0;
        for ([_]usize{ size, shape.rowBytes(page.bits), row_len, @intCast(longest), lzw_len }) |n| try d.charge(page, n);
        const gpa = d.gpa;
        const unpacked = try gpa.alloc(u8, size);
        errdefer gpa.free(unpacked);
        const held = try gpa.alloc(u8, shape.rowBytes(page.bits));
        errdefer gpa.free(held);
        const row = try gpa.alloc(u8, row_len);
        errdefer gpa.free(row);
        const turned = try gpa.alloc(u8, @intCast(longest));
        errdefer gpa.free(turned);
        const lzw: ?*warp.lzw.Decompress = if (page.compression == .lzw) try gpa.create(warp.lzw.Decompress) else null;
        if (lzw) |l| l.* = warp.lzw.Decompress.init(.tiff) catch aegis.assert.never("TIFF's own options are valid");
        return .{ .d = d, .page = page, .sink = sink, .native = native, .unpacked = unpacked, .held = held, .row = row, .turned = turned, .lzw = lzw };
    }

    fn deinit(w: *Work, gpa: Allocator) void {
        gpa.free(w.unpacked);
        gpa.free(w.held);
        gpa.free(w.row);
        gpa.free(w.turned);
        if (w.lzw) |l| gpa.destroy(l);
        w.* = undefined;
    }

    /// The kinds of sample that are read: those past colour and alpha are not.
    fn used(page: *const Page) usize {
        return @as(usize, page.model.colours()) + @intFromBool(page.alpha != .none);
    }

    fn shapeOf(page: *const Page, rows: u32) blocks.Shape {
        return .{ .across = page.block[0], .rows = rows, .step = if (page.separate) 1 else page.samples };
    }

    /// The block at `at`, across and down.
    fn block(w: *Work, io: Io, at: [2]u32) ReadError!void {
        const page = w.page;
        const grid: Grid = .of(page);
        const left = at[0] * page.block[0];
        const top = at[1] * page.block[1];
        const cols = @min(page.block[0], page.width.widen(u32) - left);
        const rows = @min(page.block[1], page.height.widen(u32) - top);
        const shape = shapeOf(page, if (page.tiled) page.block[1] else rows);
        const part = shape.rowBytes(page.bits) * shape.rows;
        const place = (@as(usize, at[1]) * grid.across) + at[0];
        for (0..if (page.separate) used(page) else 1) |k| {
            try w.load(io, place + (k * @as(usize, grid.across) * grid.down), w.unpacked[k * part ..][0..part], shape);
        }
        const samples: Samples = .{ .page = page, .bytes = w.unpacked, .row_bytes = shape.rowBytes(page.bits), .part = part, .step = shape.step };
        for (0..rows) |y| {
            if (y % band_rows == 0) try io.checkCancel();
            switch (w.sink) {
                .image => |s| {
                    const n = s.to.format.bytes();
                    const native = w.row[0..w.native.rowBytes(cols).raw()];
                    samples.convert(w.native, native, y, cols);
                    pixel.convertRow(s.to.format, s.to.row(top + y)[@as(usize, left) * n ..][0 .. @as(usize, cols) * n], w.native, native, cols, s.palette);
                },
                .light => |s| for (0..cols) |x| s.put(left + x, top + y, &.{samples.light(x, y)}),
            }
        }
    }

    /// Block `index` of those the file lists, unpacked into `out`.
    fn load(w: *Work, io: Io, index: usize, out: []u8, shape: blocks.Shape) ReadError!void {
        const page = w.page;
        const file = &w.d.file;
        const at = page.offsets.get(index) orelse return file.fail(error.Invalid, .tiff_block, page.at);
        // Without a count, as the oldest writers left it, it goes on to the file's
        // end, or as far as it needs.
        const n = if (page.counts) |c| c.get(index) orelse return file.fail(error.Invalid, .tiff_block, page.at) else file.bytes.len -| at;
        if (n == 0) {
            // One that was never written has nothing in it.
            @memset(out, 0);
            return;
        }
        const in = file.slice(at, n) orelse return file.fail(error.Truncated, .tiff_block, at);
        if (page.compression == .jpeg) return w.picture(io, at, in, out, shape);
        const straight = if (page.reversed) blk: {
            const turned = w.turned[0..in.len];
            for (turned, in) |*t, b| t.* = @bitReverse(b);
            break :blk turned;
        } else in;
        blocks.unpack(page, straight, out, shape, w.lzw) catch |err| return switch (err) {
            error.Truncated => file.fail(error.Truncated, .tiff_block, at),
            error.Unsupported => file.fail(error.Unsupported, .tiff_compression, at),
            error.Invalid => file.fail(error.Invalid, .pixel_data, at),
        };
        blocks.restore(page, file.endian, out, shape, w.held);
    }

    /// A block that is a JPEG, its tables those of the page where it has none.
    fn picture(w: *Work, io: Io, at: u64, in: []const u8, out: []u8, shape: blocks.Shape) ReadError!void {
        const page = w.page;
        const file = &w.d.file;
        var all = in;
        if (page.tables) |tables| if (tables.len > 4 and in.len > 2) {
            // The tables but for their EOI, and the block but for its SOI.
            const head = tables[0 .. tables.len - 2];
            const joined = w.turned[0 .. head.len + in.len - 2];
            @memcpy(joined[0..head.len], head);
            @memcpy(joined[head.len..], in[2..]);
            all = joined;
        };
        var limits = w.d.options.limits;
        limits.memory = .fromRaw(w.d.budget.remaining());
        var reader: Io.Reader = .fixed(all);
        var one = jpeg.Decoder.init(w.d.gpa, &reader, .{ .limits = limits }) catch |err| return w.refused(err, at);
        defer one.deinit();
        const kinds: usize = one.count;
        if (kinds != shape.step or one.width.widen(u32) < shape.across or one.height.widen(u32) < shape.rows) return file.fail(error.Invalid, .tiff_block, at);
        one.said = switch (kinds) {
            1 => .{ .kind = .gray },
            3 => .{ .kind = if (page.model == .ycbcr) .ycbcr else .rgb },
            4 => .{ .kind = .cmyk },
            else => return file.fail(error.Unsupported, .tiff_samples, at),
        };
        const got = one.samples(io) catch |err| return w.refused(err, at);
        const stride = one.width.widen(usize) * kinds;
        const row_bytes = shape.rowBytes(page.bits);
        for (0..shape.rows) |y| @memcpy(out[y * row_bytes ..][0..row_bytes], got.data[y * stride ..][0..row_bytes]);
    }

    /// A JPEG's refusal, said of the block it is.
    fn refused(w: *const Work, err: jpeg.ReadError, at: u64) ReadError {
        const file = &w.d.file;
        return switch (err) {
            error.Invalid, error.Truncated => file.fail(error.Invalid, .pixel_data, at),
            error.Unsupported => file.fail(error.Unsupported, .tiff_compression, at),
            error.TooLarge => file.fail(error.TooLarge, .limit, at),
            error.OutOfMemory, error.Canceled, error.ReadFailed => |e| e,
        };
    }
};

/// The samples of a block, little-endian where they are whole bytes, else each
/// after the last from a byte's highest bit.
const Samples = struct {
    page: *const Page,
    bytes: []const u8,
    row_bytes: usize,
    /// The bytes of a kind of sample that stands apart.
    part: usize,
    /// From a pixel's sample to the next one's.
    step: usize,

    /// Row `y`'s bytes with sample `k` in them, and where a pixel's is.
    fn row(s: Samples, k: usize, y: usize) struct { []const u8, usize } {
        const apart = s.page.separate;
        return .{ s.bytes[((if (apart) k else 0) * s.part) + (y * s.row_bytes) ..][0..s.row_bytes], if (apart) 0 else k };
    }

    fn whole(s: Samples, k: usize, x: usize, y: usize) u16 {
        const bytes, const first = s.row(k, y);
        const i = (x * s.step) + first;
        const bits: u5 = @intCast(s.page.bits);
        if (bits == 8) return bytes[i];
        if (bits == 16) return pixel.le(bytes[i * 2 ..][0..2]);
        // At most 15 bits, so within three bytes.
        const at = i * bits;
        var v: u24 = 0;
        for (0..3) |b| v = (v << 8) | if ((at / 8) + b < bytes.len) @as(u24, bytes[(at / 8) + b]) else 0;
        return @intCast((v >> @intCast(24 - (at % 8) - bits)) & ((@as(u24, 1) << bits) - 1));
    }

    /// Sample `k` from 0 to 65535.
    fn wide(s: Samples, k: usize, x: usize, y: usize) u16 {
        const v = s.whole(k, x, y);
        const bits: u5 = @intCast(s.page.bits);
        if (bits == 16) return v;
        const most = (@as(u32, 1) << bits) - 1;
        return @intCast(((v * @as(u32, 65535)) + (most / 2)) / most);
    }

    /// The first `cols` pixels of row `y` in `native`, the page's own format.
    fn convert(s: Samples, native: pixel.PixelFormat, out: []u8, y: usize, cols: u32) void {
        const page = s.page;
        const bytes = page.bits / 8;
        // Its samples are the format's own.
        const alike = page.bits % 8 == 0 and !page.separate and @as(usize, page.samples) * bytes == native.bytes();
        const divided = page.alpha == .premultiplied and native != .rgba8_premultiplied;
        if (alike and !divided and page.model != .inverted and page.model != .cmyk) {
            @memcpy(out, s.row(0, y)[0][0..out.len]);
            return;
        }
        const alpha: usize = page.model.colours();
        for (0..cols) |x| {
            if (page.model == .palette) {
                out[x] = @intCast(s.whole(0, x, y));
                continue;
            }
            var v: pixel.Rgba16 = @splat(65535);
            switch (page.model) {
                .gray, .inverted => {
                    const g = s.wide(0, x, y);
                    v[0..3].* = @splat(if (page.model == .inverted) 65535 - g else g);
                },
                .rgb, .ycbcr => for (v[0..3], 0..) |*c, k| {
                    c.* = s.wide(k, x, y);
                },
                .cmyk => {
                    const white: u64 = 65535 - @as(u32, s.wide(3, x, y));
                    for (v[0..3], 0..) |*c, k| c.* = @intCast((((65535 - @as(u64, s.wide(k, x, y))) * white) + 32767) / 65535);
                },
                .palette => aegis.assert.never("a palette's indices are taken as they are"),
            }
            if (page.alpha != .none) v[3] = s.wide(alpha, x, y);
            if (native == .rgba8_premultiplied) {
                out[x * 4 ..][0..4].* = pixel.narrowed(v);
                continue;
            }
            if (page.alpha == .premultiplied) for (v[0..3]) |*c| {
                const a: u64 = v[3];
                const lit: u64 = @min(c.*, a);
                c.* = if (a == 0) 0 else @intCast(((lit * 65535) + (a / 2)) / a);
            };
            pixel.put(native, out, x, v);
        }
    }

    /// Pixel `x`, `y` as light, multiplied by its alpha.
    fn light(s: Samples, x: usize, y: usize) [4]f32 {
        const page = s.page;
        var out: [4]f32 = @splat(1);
        const n = page.model.colours();
        for (out[0..3], 0..) |*c, k| c.* = s.float(if (n == 1) 0 else k, x, y);
        if (page.alpha != .none) out[3] = s.float(n, x, y);
        if (page.alpha == .straight) for (out[0..3]) |*c| {
            c.* *= out[3];
        };
        return out;
    }

    fn float(s: Samples, k: usize, x: usize, y: usize) f32 {
        const bytes, const first = s.row(k, y);
        const i = (x * s.step) + first;
        return switch (s.page.bits) {
            16 => @as(f16, @bitCast(std.mem.readInt(u16, bytes[i * 2 ..][0..2], .little))),
            32 => @bitCast(std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little)),
            64 => @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, bytes[i * 8 ..][0..8], .little)))),
            else => aegis.assert.never("floats are of 16, 32 or 64 bits (Page.read)"),
        };
    }
};
