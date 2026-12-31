//! Radiance HDR (RGBE), both ways: Radiance's own picture format, read in all
//! three codings of its rows and written in the last. A header of text lines, a line with the size, then rows
//! of pixels of 4 bytes: three mantissas and the exponent they share.
//!
//! A sample is its mantissa times 2 to the exponent less 136, as stb_image and
//! OpenCV have it, not half a step more, as Radiance's own tools do.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const pixel = @import("pixel.zig");
const Image = @import("Image.zig");
const FloatImage = @import("FloatImage.zig");
const Info = @import("Info.zig");
const Source = @import("Source.zig");
const plain = @import("plain.zig");
const render = @import("render.zig");

pub const DecodeOptions = plain.Options;
pub const InitError = plain.InitError;
pub const ReadError = plain.ReadError;

/// What a header's first line may be.
const signatures = [_][]const u8{ "#?RADIANCE", "#?RGBE" };

/// A line's bytes that are looked at: no line that is read is longer.
const line_len = 256;

/// The exponent an 8-bit mantissa is over: 128, and 8 for the mantissa.
const exponent_bias = 136;

/// 2 to each exponent less its bias, and nothing for the exponent 0, which is
/// black's. The least is a subnormal, which holds every mantissa times it.
const scales: [256]f32 = scales: {
    @setEvalBranchQuota(10_000);
    var all: [256]f32 = undefined;
    all[0] = 0;
    for (all[1..], 1..) |*s, e| s.* = std.math.ldexp(@as(f32, 1), @as(i32, e) - exponent_bias);
    break :scales all;
};

/// Widths the coding by components is defined for; another's rows are not in it.
const min_new_width = 8;
const max_new_width = 0x7fff;

/// How often a decode checks its `io` for a cancel.
const band_rows = 64;

/// Reads a Radiance HDR: its header at `init`, then its pixels, once.
pub const Decoder = struct {
    gpa: Allocator,
    options: DecodeOptions,
    /// Private: the input, and what of it the header has said.
    src: Source,
    /// The length of a row stored, and how many there are.
    width: Image.Dimension,
    height: Image.Dimension,
    orientation: Info.Orientation,
    primaries: ?Info.Colour.Primaries,
    /// What the header's `EXPOSURE` lines come to: the light of the scene is a
    /// sample over it. The samples are given as they are stored.
    exposure: f32,
    /// Private: what a later call gives, the pixels read or lost.
    stopped: ?ReadError = null,
    budget: aegis.bounded.Budget(usize),

    pub fn init(gpa: Allocator, reader: *Io.Reader, options: DecodeOptions) InitError!Decoder {
        var src: Source = .{ .in = reader, .diagnostic = options.diagnostic };
        var header: Header = .{};
        try header.read(&src, options.limits.metadata.convert(u64).raw());
        const at = src.offset;
        var buf: [line_len]u8 = undefined;
        const size = Size.parse(try line(&src, &buf, line_len) orelse return src.fail(error.Truncated, .truncated, src.offset)) orelse return src.fail(error.Invalid, .hdr_header, at);
        const d: Decoder = .{
            .gpa = gpa,
            .options = options,
            .src = src,
            .width = try plain.side(&src, size.across, at),
            .height = try plain.side(&src, size.rows, at),
            .orientation = size.orientation,
            .primaries = header.primaries,
            .exposure = header.exposure,
            .budget = .init(options.limits.memory.raw()),
        };
        try plain.admit(&src, .{ .width = d.width, .height = d.height, .native = .rgb16, .at = at }, options.limits);
        return d;
    }

    pub fn info(d: *const Decoder) Info {
        return .{
            .format = .hdr,
            .width = d.width,
            .height = d.height,
            .native = .rgb16,
            .orientation = d.orientation,
            .colour = .rendered(d.primaries),
            .float = .{ .format = .rgba32f, .primaries = d.primaries },
        };
    }

    /// The picture's light, allocated from the decoder's allocator; `io` is
    /// checked for a cancel once per band of rows. The pixels are read from the
    /// input once: after an error in them (a cancel too), a later call gives
    /// that error, and after they were given, `Truncated`. The picture is held
    /// to `Limits.memory` while it is made, and is the caller's after.
    pub fn decodeFloat(d: *Decoder, io: Io, want: FloatImage.Format) ReadError!FloatImage {
        if (d.stopped) |err| return err;
        const size = FloatImage.sizeOf(want, d.width, d.height) orelse return d.src.fail(error.TooLarge, .limit, 0);
        var held = d.budget.reserve(size) catch return d.src.fail(error.TooLarge, .limit, 0);
        defer held.release();
        var image: FloatImage = try .alloc(d.gpa, want, d.width, d.height);
        errdefer image.deinit();
        try d.rows(io, .{ .light = image.mutable() });
        return image;
    }

    /// The picture as `render` shows it at its own exposure, in `want` (not
    /// `indexed8`); as `decodeFloat` else.
    pub fn decode(d: *Decoder, io: Io, want: pixel.PixelFormat) ReadError!Image {
        if (d.stopped) |err| return err;
        if (want == .indexed8) return error.Unsupported;
        const stride = want.rowBytes(d.width.raw());
        const size = stride.mul(d.height.raw()) catch return d.src.fail(error.TooLarge, .limit, 0);
        var held = d.budget.reserve(size.raw()) catch return d.src.fail(error.TooLarge, .limit, 0);
        defer held.release();
        const pixels = try d.gpa.alloc(u8, size.raw());
        var image: Image = .{ .gpa = d.gpa, .width = d.width, .height = d.height, .format = want, .stride = stride, .pixels = pixels };
        errdefer image.deinit();
        try d.rows(io, .{ .pixels = image.mutable() });
        return image;
    }

    /// Every row into `sink`. Nothing is read before the memory is there.
    fn rows(d: *Decoder, io: Io, sink: render.Sink) ReadError!void {
        const width = d.width.widen(usize);
        // A row as it is stored, its components apart or its pixels whole, and
        // as light.
        const size = width * (4 + @sizeOf([4]f32));
        var held = d.budget.reserve(size) catch return d.src.fail(error.TooLarge, .limit, 0);
        defer held.release();
        const stored = try d.gpa.alloc(u8, width * 4);
        defer d.gpa.free(stored);
        const light = try d.gpa.alloc([4]f32, width);
        defer d.gpa.free(light);
        const from = d.src.offset;
        for (0..d.height.raw()) |y| {
            if (y % band_rows == 0) io.checkCancel() catch |err| {
                // Before a byte was read, nothing is lost.
                if (d.src.offset != from) d.stopped = err;
                return err;
            };
            d.row(stored, light) catch |err| {
                d.stopped = err;
                return err;
            };
            sink.put(0, y, light);
        }
        d.stopped = error.Truncated;
    }

    /// The next row, in the coding its first pixel says.
    fn row(d: *Decoder, stored: []u8, light: [][4]f32) plain.RowError!void {
        const src = &d.src;
        const at = src.offset;
        const width = light.len;
        var first: [4]u8 = undefined;
        try src.take(&first);
        if (width >= min_new_width and width <= max_new_width and first[0] == 2 and first[1] == 2 and first[2] < 0x80) {
            if (std.mem.readInt(u16, first[2..4], .big) != width) return src.fail(error.Invalid, .hdr_row, at);
            for (0..4) |i| try component(src, stored[i * width ..][0..width]);
            for (light, 0..) |*p, x| p.* = lightOf(.{ stored[x], stored[width + x], stored[2 * width + x], stored[3 * width + x] });
            return;
        }
        // Pixels whole, and between them runs of the one before: 1, 1, 1 and
        // how many, a second run in a row counting 256 times that, and so on.
        var x: usize = 0;
        var shift: u5 = 0;
        var next = first;
        while (true) {
            if (next[0] == 1 and next[1] == 1 and next[2] == 1) {
                const n = @as(usize, next[3]) << shift;
                if (n == 0 or x == 0 or n > width - x or shift > 16) return src.fail(error.Invalid, .hdr_row, src.offset - 4);
                @memset(light[x..][0..n], light[x - 1]);
                x += n;
                shift += 8;
            } else {
                light[x] = lightOf(next);
                x += 1;
                shift = 0;
            }
            if (x == width) return;
            try src.take(&next);
        }
    }

    pub fn deinit(d: *Decoder) void {
        d.* = undefined;
    }
};

/// One component of a row: a byte past 128 and the byte that so many less 128
/// have, or the bytes themselves after how many they are.
fn component(src: *Source, out: []u8) plain.RowError!void {
    var x: usize = 0;
    while (x < out.len) {
        const at = src.offset;
        const code = try src.byte();
        const n: usize = if (code > 128) code - 128 else code;
        if (n == 0 or n > out.len - x) return src.fail(error.Invalid, .hdr_row, at);
        if (code > 128) @memset(out[x..][0..n], try src.byte()) else try src.take(out[x..][0..n]);
        x += n;
    }
}

fn lightOf(rgbe: [4]u8) [4]f32 {
    const scale = scales[rgbe[3]];
    return .{ @as(f32, @floatFromInt(rgbe[0])) * scale, @as(f32, @floatFromInt(rgbe[1])) * scale, @as(f32, @floatFromInt(rgbe[2])) * scale, 1 };
}

/// What the lines before the size say.
const Header = struct {
    exposure: f32 = 1,
    primaries: ?Info.Colour.Primaries = null,

    /// Reads the lines up to the empty one, `most` bytes of them.
    fn read(h: *Header, src: *Source, most: u64) InitError!void {
        var buf: [line_len]u8 = undefined;
        const start = src.offset;
        const first = try line(src, &buf, line_len) orelse return src.fail(error.Truncated, .truncated, src.offset);
        for (signatures) |s| {
            if (std.mem.eql(u8, first, s)) break;
        } else return src.fail(error.Invalid, .signature, start);
        while (true) {
            const at = src.offset;
            const l = try line(src, &buf, most -| at) orelse return if (src.offset >= most) src.fail(error.TooLarge, .limit, at) else src.fail(error.Truncated, .truncated, src.offset);
            if (l.len == 0) return;
            if (after(l, "FORMAT=")) |name| {
                if (std.mem.eql(u8, name, "32-bit_rle_xyze")) return src.fail(error.Unsupported, .hdr_format, at);
                if (!std.mem.eql(u8, name, "32-bit_rle_rgbe")) return src.fail(error.Invalid, .hdr_format, at);
            } else if (after(l, "EXPOSURE=")) |value| {
                // One after another, each on the light the last left.
                const product = h.exposure * (std.fmt.parseFloat(f32, value) catch 1);
                if (std.math.isNormal(product) and product > 0) h.exposure = product;
            } else if (after(l, "PRIMARIES=")) |values| h.primaries = primariesOf(values);
        }
    }

    /// `l` past `name`, without the spaces around it.
    fn after(l: []const u8, name: []const u8) ?[]const u8 {
        return if (std.mem.startsWith(u8, l, name)) std.mem.trim(u8, l[name.len..], " \t") else null;
    }

    /// Eight numbers: x and y of red, green, blue and white.
    fn primariesOf(values: []const u8) ?Info.Colour.Primaries {
        var v: [4][2]u32 = undefined;
        var it = std.mem.tokenizeAny(u8, values, " \t");
        for (&v) |*point| for (point) |*c| {
            const n = std.fmt.parseFloat(f64, it.next() orelse return null) catch return null;
            if (!(n >= 0 and n <= 10)) return null;
            c.* = @intFromFloat(@round(n * 100_000));
        };
        return .{ .red = v[0], .green = v[1], .blue = v[2], .white = v[3] };
    }
};

/// The next line without its end, as far as `buf` holds it; null at the
/// input's end, or where it passes `most` bytes.
fn line(src: *Source, buf: *[line_len]u8, most: u64) error{ReadFailed}!?[]const u8 {
    var n: usize = 0;
    var read: u64 = 0;
    while (read < most) : (read += 1) {
        const b = try src.next() orelse return null;
        if (b == '\n') return buf[0..n];
        if (n == buf.len) continue;
        buf[n] = b;
        n += 1;
    }
    return null;
}

/// The size's line: two axes with their lengths, each with the way it runs. The
/// first is the rows' order, the second the way along one; Y runs up.
const Size = struct {
    rows: u64,
    across: u64,
    orientation: Info.Orientation,

    fn parse(l: []const u8) ?Size {
        var it = std.mem.tokenizeScalar(u8, l, ' ');
        const first = it.next() orelse return null;
        const rows = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
        const second = it.next() orelse return null;
        const across = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
        if (it.next() != null) return null;
        const Way = struct { []const u8, []const u8, Info.Orientation };
        for ([_]Way{
            .{ "-Y", "+X", .normal },
            .{ "-Y", "-X", .mirror_horizontal },
            .{ "+Y", "-X", .rotate_180 },
            .{ "+Y", "+X", .mirror_vertical },
            .{ "+X", "-Y", .transpose },
            .{ "-X", "-Y", .rotate_90 },
            .{ "-X", "+Y", .transverse },
            .{ "+X", "+Y", .rotate_270 },
        }) |way| {
            if (std.mem.eql(u8, first, way[0]) and std.mem.eql(u8, second, way[1])) return .{ .rows = rows, .across = across, .orientation = way[2] };
        }
        return null;
    }
};

pub const EncodeOptions = struct {
    /// As `Decoder.exposure`: what the light of the scene was multiplied by to
    /// be the samples. 1 is not written.
    exposure: f32 = 1,
    /// Of the light: null, none in the file, which says Radiance's own.
    primaries: ?Info.Colour.Primaries = null,
};

pub const EncodeError = error{ WriteFailed, OutOfMemory };

/// Writes `view` as a Radiance HDR: each pixel to the nearest three mantissas
/// of 8 bits with one exponent, its alpha left out, as the format has none.
/// What is below zero or no number is 0, what is past the format its greatest.
pub fn encode(gpa: Allocator, writer: *Io.Writer, view: FloatImage.View, options: EncodeOptions) EncodeError!void {
    const width = view.width.widen(u32);
    try writer.writeAll("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n");
    if (options.exposure != 1) try writer.print("EXPOSURE={d}\n", .{options.exposure});
    if (options.primaries) |p| {
        try writer.writeAll("PRIMARIES=");
        for ([_][2]u32{ p.red, p.green, p.blue, p.white }, 0..) |point, i| for (point, 0..) |c, j| {
            if (i + j > 0) try writer.writeByte(' ');
            try writer.print("{d}.{d:0>5}", .{ c / 100_000, c % 100_000 });
        };
        try writer.writeByte('\n');
    }
    try writer.print("\n-Y {d} +X {d}\n", .{ view.height.raw(), width });

    // A row's pixels, then its reds, greens, blues and exponents.
    const coded = try gpa.alloc(u8, @as(usize, width) * 8);
    defer gpa.free(coded);
    const pixels, const parts = .{ coded[0 .. width * 4], coded[width * 4 ..] };
    for (0..view.height.raw()) |y| {
        const row = view.row(y);
        for (0..width) |x| {
            const p = shared(FloatImage.load(view.format, row, x));
            pixels[4 * x ..][0..4].* = p;
            for (p, 0..) |b, c| parts[c * width + x] = b;
        }
        if (width < min_new_width or width > max_new_width) {
            try writer.writeAll(pixels);
            continue;
        }
        try writer.writeAll(&.{ 2, 2, @intCast(width >> 8), @intCast(width & 0xff) });
        for (0..4) |c| try writeRuns(writer, parts[c * width ..][0..width]);
    }
}

/// A pixel's mantissas and the exponent they share.
fn shared(p: [4]f32) [4]u8 {
    const greatest = 255 * scales[255];
    var c: [3]f32 = undefined;
    // A comparison no number passes leaves 0.
    for (&c, p[0..3]) |*to, v| to.* = if (v > 0) @min(v, greatest) else 0;
    const most = @max(c[0], c[1], c[2]);
    var exponent = std.math.frexp(most).exponent;
    // Where the largest rounds up past 8 bits, the next exponent has it.
    if (@round(std.math.ldexp(most, 8 - exponent)) > 255) exponent += 1;
    // Too little for the least exponent is black, as 0 is.
    if (most == 0 or exponent < -127) return @splat(0);
    var out: [4]u8 = undefined;
    for (out[0..3], c) |*b, v| b.* = @intFromFloat(@round(std.math.ldexp(v, 8 - exponent)));
    out[3] = @intCast(exponent + 128);
    return out;
}

/// Runs of four bytes or more as 128 more than their length and the byte, what
/// lies between them as its length and itself.
fn writeRuns(writer: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    const least = 4;
    var at: usize = 0;
    while (at < bytes.len) {
        var next = at;
        var run: usize = 0;
        while (next < bytes.len) : (next += run) {
            run = std.mem.findNone(u8, bytes[next..@min(next + 127, bytes.len)], bytes[next .. next + 1]) orelse @min(127, bytes.len - next);
            if (run >= least) break;
        } else run = 0;
        while (at < next) {
            const n = @min(next - at, 128);
            try writer.writeByte(@intCast(n));
            try writer.writeAll(bytes[at..][0..n]);
            at += n;
        }
        if (run == 0) continue;
        try writer.writeAll(&.{ @intCast(128 + run), bytes[at] });
        at += run;
    }
}
