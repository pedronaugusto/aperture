//! JPEG encoding, byte for byte as libjpeg-turbo 3.2.1 compresses an image
//! with jpeg_set_defaults, jpeg_set_quality(quality, TRUE) and, for
//! colour, any of the usual samplings: its JFIF header, quantization tables,
//! baseline frame, Huffman tables (the standard ones, or optimized for the
//! image as its optimize_coding makes them) and one sequential scan, or
//! jpeg_simple_progression's scans coded as jcphuff.c codes them (its
//! runs of empty bands, its correction bits held until the run that
//! carries them; each scan's tables optimized), with its restart markers. The
//! samples as it makes them: RGB to YCbCr in 16-bit fixed point
//! (jccolor.c), the edges extended by repeating the last column and row,
//! chroma averaged over the pixels a sample stands for (jcsample.c), with a
//! bias of 1 and 2 in turn for a 2x2 square and of 0 and 1 for two side by
//! side, then its islow DCT and quantization; the
//! blocks an MCU holds past the image zero but for the DC of the block
//! before them (jccoefct.c).
//!
//! Gray formats are written as one component; the rest as YCbCr from their
//! colour, alpha dropped; 16-bit samples narrowed to 8.

const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pixel = @import("../pixel.zig");
const Image = @import("../Image.zig");
const Info = @import("../Info.zig");
const exif = @import("../exif.zig");
const icc = @import("../icc.zig");
const markers = @import("markers.zig");
const fdct = @import("fdct.zig");
const entropy = @import("entropy.zig");
const huffman = @import("huffman.zig");

/// How many pixels a sample of colour's chroma stands for.
pub const Subsampling = enum {
    /// One.
    @"4:4:4",
    /// Two side by side.
    @"4:2:2",
    /// Two, one over the other.
    @"4:4:0",
    /// Four in a square.
    @"4:2:0",
    /// Four side by side.
    @"4:1:1",

    /// The pixels across and down.
    fn pixels(s: Subsampling) [2]u8 {
        return switch (s) {
            .@"4:4:4" => .{ 1, 1 },
            .@"4:2:2" => .{ 2, 1 },
            .@"4:4:0" => .{ 1, 2 },
            .@"4:2:0" => .{ 2, 2 },
            .@"4:1:1" => .{ 4, 1 },
        };
    }
};

/// Where restart markers stand: after each a decoder starts anew, so that one
/// which reads on past damage finds its way again. Without any the file is the
/// smallest.
pub const Restart = union(enum) {
    none,
    /// After every so many MCUs, the least a scan is coded in: 8 by 8 pixels, or
    /// with chroma of less resolution as many more as one of its samples
    /// stands for. None for 0.
    mcus: u16,
    /// After every so many rows of a scan's MCUs, or after 65535 MCUs where
    /// that is less, the most the format counts. None for 0.
    rows: u16,

    /// The MCUs between two markers in a scan of `across` a row; 0 for none.
    fn interval(r: Restart, across: u32) u16 {
        return switch (r) {
            .none => 0,
            .mcus => |n| n,
            .rows => |n| @intCast(@min(@as(u64, n) * across, std.math.maxInt(u16))),
        };
    }
};

pub const Options = struct {
    /// libjpeg's quality, 1 to 100 (0 taken as 1, past 100 as 100).
    quality: u8 = 85,
    /// The resolution of colour's chroma: full, or less one way or both.
    subsampling: Subsampling = .@"4:2:0",
    /// Huffman tables made for the image (libjpeg's optimize_coding), or
    /// the standard ones.
    optimize: bool = true,
    /// Progressive scans (libjpeg's jpeg_simple_progression), each with
    /// its own optimized tables.
    progressive: bool = false,
    /// Restart markers, as libjpeg's restart_interval and restart_in_rows give
    /// them.
    restart: Restart = .none,
    /// The ICC profile of the pixels, as `Info.icc` gives a file's, written as
    /// libjpeg's jpeg_write_icc_profile writes it.
    icc: ?[]const u8 = null,
    /// The pixels to a length, or the shape of one, in JFIF's header: to the
    /// inch or the centimetre as given, and one to the metre to whichever of
    /// the two holds it whole, else to the nearest whole one to the inch.
    density: ?Info.Density = null,
    /// The EXIF block, as `Info.exif` gives a file's (APP1), at most 65527
    /// bytes. What it says of the orientation holds for the pixels written:
    /// where they were turned, `aperture.setOrientation` makes it `.normal`.
    exif: ?[]const u8 = null,
    /// The XMP packet, as `Info.xmp` gives a file's (APP1), at most 65504
    /// bytes.
    xmp: ?[]const u8 = null,
};

pub const Error = error{
    OutOfMemory,
    WriteFailed,
    /// Wider or taller than 65500 pixels, the most libjpeg writes or reads
    /// (and aperture's decoder); or so large that its symbols' counts pass
    /// what libjpeg's optimal tables take.
    TooLarge,
    /// `icc` is no whole ICC profile, not one of the pixels' colour space (RGB,
    /// or gray for a gray format), or longer than the 255 segments JPEG gives
    /// it.
    UnsupportedProfile,
    /// `density` comes to no pixel to the unit, or to more than the 65535
    /// JFIF's field holds.
    UnsupportedDensity,
    /// `exif` does not start as an EXIF block does, or is longer than a
    /// segment holds.
    UnsupportedExif,
    /// `xmp` is longer than a segment holds.
    UnsupportedXmp,
};

/// Private: JFIF's three fields of density.
pub const Density = struct {
    unit: u8,
    x: u16,
    y: u16,

    pub fn of(given: ?Info.Density) error{UnsupportedDensity}!Density {
        // Square pixels and no length, as libjpeg writes it.
        const d = given orelse return .{ .unit = 0, .x = 1, .y = 1 };
        const across = d.x.widen(u32);
        const down = d.y.widen(u32);
        const units: []const Info.Density.Unit = switch (d.unit) {
            .aspect => &.{.aspect},
            // A centimetre has fewer pixels than an inch, so may hold what
            // an inch does not; never the other way round.
            .inch => &.{ .inch, .centimetre },
            .centimetre => &.{.centimetre},
            .metre => if (across % 100 == 0 and down % 100 == 0) &.{.centimetre} else &.{ .inch, .centimetre },
        };
        for (units) |unit| {
            const in = d.in(unit) orelse continue;
            return .{
                .unit = switch (unit) {
                    .aspect => 0,
                    .inch => 1,
                    .centimetre => 2,
                    .metre => aegis.assert.never("JFIF has no metre"),
                },
                .x = std.math.cast(u16, in.x.raw()) orelse continue,
                .y = std.math.cast(u16, in.y.raw()) orelse continue,
            };
        }
        return error.UnsupportedDensity;
    }

    /// JFIF 1.01's segment with it and no thumbnail.
    pub fn write(d: Density, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.writeAll(&.{ 0xff, 0xe0, 0, 16, 'J', 'F', 'I', 'F', 0, 1, 1, d.unit });
        try writer.writeInt(u16, d.x, .big);
        try writer.writeInt(u16, d.y, .big);
        try writer.writeAll(&.{ 0, 0 });
    }
};

/// What an APP2 segment holds before its part of the profile: this, the
/// part's number from 1, and how many there are (ICC.1:2022, B.4).
const icc_tag = "ICC_PROFILE\x00";
/// The most of a profile a segment holds: 65535 bytes, less its length, the
/// tag and the two numbers.
const icc_part = max_segment - icc_tag.len - 2;

/// The most a segment holds: 65535 bytes, less its length.
const max_segment = 65535 - 2;

/// An APP1 segment of `data`, no longer than one holds, after its `tag`.
fn writeApp1(writer: *Io.Writer, tag: []const u8, data: []const u8) error{WriteFailed}!void {
    try writer.writeAll(&.{ 0xff, 0xe1 });
    try writer.writeInt(u16, @intCast(2 + tag.len + data.len), .big);
    try writer.writeAll(tag);
    try writer.writeAll(data);
}

/// The profile in as many APP2 segments as it takes.
fn writeProfile(writer: *Io.Writer, profile: []const u8) error{WriteFailed}!void {
    const parts: u8 = @intCast((profile.len + icc_part - 1) / icc_part);
    for (0..parts) |i| {
        const part = profile[i * icc_part ..][0..@min(icc_part, profile.len - i * icc_part)];
        try writer.writeAll(&.{ 0xff, 0xe2 });
        try writer.writeInt(u16, @intCast(2 + icc_tag.len + 2 + part.len), .big);
        try writer.writeAll(icc_tag);
        try writer.writeAll(&.{ @as(u8, @intCast(i + 1)), parts });
        try writer.writeAll(part);
    }
}

/// A side of a JPEG in pixels, within which no count of its blocks or samples here passes a u32.
const Side = aegis.int.Ranged(u32, 1, markers.max_side);

/// Private: a component of the frame.
pub const Component = struct {
    id: u8,
    h: u8,
    v: u8,
    /// Its Huffman tables: 0 luminance, 1 chrominance.
    table: u1,
    /// Its quantization table's place among the frame's.
    quant: u2 = 0,
    /// The blocks the image covers, and with an MCU's past it.
    blocks_w: u32 = 0,
    blocks_h: u32 = 0,
    padded_w: u32 = 0,
    padded_h: u32 = 0,
    coefs: [][64]i16 = &.{},
};

/// Write `image` as a JPEG.
pub fn encode(gpa: Allocator, writer: *Io.Writer, image: Image.View, options: Options) Error!void {
    const w = (Side.init(image.width.raw()) catch return error.TooLarge).widen(u32);
    const h = (Side.init(image.height.raw()) catch return error.TooLarge).widen(u32);
    const density: Density = try .of(options.density);
    if (options.icc) |profile| {
        if (!icc.suits(profile, image.format) or profile.len > 255 * icc_part) return error.UnsupportedProfile;
    }
    if (options.exif) |tiff| {
        if (!exif.suits(tiff) or tiff.len > max_segment - exif.prefix.len) return error.UnsupportedExif;
    }
    if (options.xmp) |packet| if (packet.len > max_segment - markers.xmp_tag.len) return error.UnsupportedXmp;
    const gray = !image.format.hasColour();
    const across, const down = if (gray) .{ 1, 1 } else options.subsampling.pixels();
    var all = [3]Component{
        .{ .id = 1, .h = across, .v = down, .table = 0 },
        .{ .id = 2, .h = 1, .v = 1, .table = 1, .quant = 1 },
        .{ .id = 3, .h = 1, .v = 1, .table = 1, .quant = 1 },
    };
    const comps = all[0..if (gray) 1 else 3];
    const max_h: u32 = comps[0].h;
    const max_v: u32 = comps[0].v;
    const mcus = layOut(comps, .{ w, h });
    defer for (comps) |c| gpa.free(c.coefs);

    const quant = fdct.tables(options.quality);
    {
        const full = try colour(gpa, image, comps.len);
        defer gpa.free(full);
        for (comps, 0..) |*c, ci| {
            const plane = full[ci * @as(usize, w) * h ..][0 .. @as(usize, w) * h];
            const samples = try sampled(gpa, plane, .{ w, h }, c, .{ max_h / c.h, max_v / c.v });
            defer gpa.free(samples);
            c.coefs = try gpa.alloc([64]i16, @as(usize, c.padded_w) * c.padded_h);
            const div: fdct.Divisors = .init(&quant[c.table]);
            blocks(c, samples, &div);
            pad(c);
        }
    }

    try writer.writeAll(&.{ 0xff, markers.soi });
    try density.write(writer);
    if (options.exif) |tiff| try writeApp1(writer, exif.prefix, tiff);
    if (options.xmp) |packet| try writeApp1(writer, markers.xmp_tag, packet);
    if (options.icc) |profile| try writeProfile(writer, profile);
    try writeFrame(writer, comps, .{
        .size = .{ w, h },
        .mcus = mcus,
        .quant = &quant,
        .optimize = options.optimize,
        .progressive = options.progressive,
        .restart = options.restart,
    });
}

/// Private: the blocks of each of `comps` in an image of `size` pixels, and the
/// MCUs across and down.
pub fn layOut(comps: []Component, size: [2]u32) [2]u32 {
    const w, const h = size;
    var max_h: u32 = 1;
    var max_v: u32 = 1;
    for (comps) |c| {
        max_h = @max(max_h, c.h);
        max_v = @max(max_v, c.v);
    }
    const mcus = [2]u32{ (w + 8 * max_h - 1) / (8 * max_h), (h + 8 * max_v - 1) / (8 * max_v) };
    for (comps) |*c| {
        c.blocks_w = (w * c.h + 8 * max_h - 1) / (8 * max_h);
        c.blocks_h = (h * c.v + 8 * max_v - 1) / (8 * max_v);
        c.padded_w = if (comps.len > 1) mcus[0] * c.h else c.blocks_w;
        c.padded_h = if (comps.len > 1) mcus[1] * c.v else c.blocks_h;
    }
    return mcus;
}

/// Private: what a frame is written with beside its components.
pub const Frame = struct {
    /// Pixels, and MCUs, across and down.
    size: [2]u32,
    mcus: [2]u32,
    /// The tables that the components name, natural order.
    quant: []const [64]u16,
    optimize: bool,
    progressive: bool,
    restart: Restart,
};

/// The most blocks an MCU has (T.81, B.2.3).
const max_blocks = 10;

/// The components of a scan of them all: that one, or, where an MCU of it would
/// have too many blocks, one each.
fn grouped(comps: []const Component) usize {
    var n: usize = 0;
    for (comps) |c| n += @as(usize, c.h) * c.v;
    return if (n > max_blocks) 1 else comps.len;
}

/// Private: whether every coefficient of `comps` has a code: ten bits of an
/// AC one and eleven of a DC one's difference from the last, the most that those
/// of 8-bit samples take.
pub fn codable(comps: []const Component, f: Frame) bool {
    for (comps) |c| for (c.coefs) |*b| for (b[1..]) |v| {
        if (@abs(v) > 1023) return false;
    };
    const together = grouped(comps);
    var from: usize = 0;
    while (from < comps.len) : (from += together) {
        const scan = comps[from..][0..together];
        var last: [4]i32 = @splat(0);
        var order: Order = .init(scan, f.mcus, f.restart.interval(Order.init(scan, f.mcus, 0).mcus_w));
        while (order.next()) |b| {
            if (b.restart != null) last = @splat(0);
            const dc = scan[b.ci].coefs[b.at][0];
            if (@abs(dc - last[b.ci]) > 2047) return false;
            last[b.ci] = dc;
        }
    }
    return true;
}

/// What writing a frame can fail with: `Error`'s two.
const FrameError = error{ WriteFailed, TooLarge };

/// Private: the frame from its quantization tables to EOI.
pub fn writeFrame(writer: *Io.Writer, comps: []const Component, f: Frame) FrameError!void {
    // DQT, each table once, in zigzag order, of 16 bits where it needs them.
    var told: [4]bool = @splat(false);
    var any_wide = false;
    for (comps) |c| {
        if (told[c.quant]) continue;
        told[c.quant] = true;
        const steps = &f.quant[c.quant];
        const wide = std.mem.max(u16, steps) > 255;
        any_wide = any_wide or wide;
        try writer.writeAll(&.{ 0xff, markers.dqt, 0, if (wide) 131 else 67, (@as(u8, @intFromBool(wide)) << 4) | c.quant });
        for (huffman.natural[0..64]) |k| if (wide) try writer.writeInt(u16, steps[k], .big) else try writer.writeByte(@intCast(steps[k]));
    }
    // SOF0, baseline, SOF1, extended, or SOF2, progressive; 8 bits.
    try writer.writeAll(&.{ 0xff, if (f.progressive) 0xc2 else if (any_wide) 0xc1 else 0xc0 });
    try writer.writeInt(u16, @intCast(8 + 3 * comps.len), .big);
    try writer.writeByte(8);
    try writer.writeInt(u16, @intCast(f.size[1]), .big);
    try writer.writeInt(u16, @intCast(f.size[0]), .big);
    try writer.writeByte(@intCast(comps.len));
    for (comps) |c| try writer.writeAll(&.{ c.id, (c.h << 4) | c.v, c.quant });
    const together = grouped(comps);
    if (f.progressive) {
        var interval: u16 = 0;
        for (scansOf(comps)) |scan| {
            const step = @min(scan.comps.len, together);
            var from: usize = 0;
            while (from < scan.comps.len) : (from += step) {
                var part = scan;
                part.comps = scan.comps[from..][0..step];
                try progressiveScan(writer, comps, part, f.mcus, f.restart, &interval);
            }
        }
    } else {
        var from: usize = 0;
        while (from < comps.len) : (from += together) try sequential(writer, comps[from..][0..together], f.optimize, f.mcus, f.restart);
    }
    try writer.writeAll(&.{ 0xff, markers.eoi });
}

/// A scan of a sequential JPEG: its tables (standard, or optimized
/// from its symbols), its components interleaved.
fn sequential(writer: *Io.Writer, comps: []const Component, optimize: bool, mcus: [2]u32, restart: Restart) FrameError!void {
    var used: [2]bool = @splat(false);
    for (comps) |c| used[c.table] = true;
    var dc: [2]entropy.Spec = .{ entropy.dc_luminance, entropy.dc_chrominance };
    var ac: [2]entropy.Spec = .{ entropy.ac_luminance, entropy.ac_chrominance };
    const every = restart.interval(Order.init(comps, mcus, 0).mcus_w);
    if (optimize) {
        var dc_freq: [2][257]i64 = @splat(@splat(0));
        var ac_freq: [2][257]i64 = @splat(@splat(0));
        var last: [4]i32 = @splat(0);
        var order: Order = .init(comps, mcus, every);
        while (order.next()) |b| {
            if (b.restart != null) last = @splat(0);
            count(&order.comps[b.ci].coefs[b.at], last[b.ci], &dc_freq[order.comps[b.ci].table], &ac_freq[order.comps[b.ci].table]);
            last[b.ci] = order.comps[b.ci].coefs[b.at][0];
        }
        for (0..2) |t| {
            if (!used[t]) continue;
            dc[t] = entropy.optimal(&dc_freq[t]) orelse return error.TooLarge;
            ac[t] = entropy.optimal(&ac_freq[t]) orelse return error.TooLarge;
        }
    }

    // DHT, each table once, DC then AC.
    for (0..2) |i| {
        // The first component's before the other.
        const t = comps[0].table ^ @as(u1, @intCast(i));
        if (!used[t]) continue;
        try table(writer, 0x00 | @as(u8, t), &dc[t]);
        try table(writer, 0x10 | @as(u8, t), &ac[t]);
    }
    if (every > 0) try writeInterval(writer, every);
    // SOS: every component, coefficients 0 to 63, no approximation.
    try writer.writeAll(&.{ 0xff, 0xda });
    try writer.writeInt(u16, @intCast(6 + 2 * comps.len), .big);
    try writer.writeByte(@intCast(comps.len));
    for (comps) |c| try writer.writeAll(&.{ c.id, (@as(u8, c.table) << 4) | c.table });
    try writer.writeAll(&.{ 0, 63, 0 });

    const codes_dc = [2]entropy.Codes{ .init(&dc[0]), .init(&dc[1]) };
    const codes_ac = [2]entropy.Codes{ .init(&ac[0]), .init(&ac[1]) };
    var bits: entropy.Bits = .{ .out = writer };
    var last: [4]i32 = @splat(0);
    var order: Order = .init(comps, mcus, every);
    while (order.next()) |b| {
        const c = order.comps[b.ci];
        if (b.restart) |n| {
            try mark(&bits, n);
            last = @splat(0);
        }
        try block(&bits, &c.coefs[b.at], last[b.ci], &codes_dc[c.table], &codes_ac[c.table]);
        last[b.ci] = c.coefs[b.at][0];
    }
    try bits.flush();
}

/// DRI: the MCUs between two restart markers in the scans that follow.
fn writeInterval(writer: *Io.Writer, every: u16) Io.Writer.Error!void {
    try writer.writeAll(&.{ 0xff, 0xdd, 0, 4 });
    try writer.writeInt(u16, every, .big);
}

/// RSTn, after the byte at hand.
fn mark(bits: *entropy.Bits, n: u3) Io.Writer.Error!void {
    try bits.flush();
    try bits.out.writeAll(&.{ 0xff, 0xd0 | @as(u8, n) });
}

/// A scan of a progressive JPEG: its components (indices), its band of
/// coefficients (zigzag `ss` to `se`), and its successive approximation:
/// the bit `ah` it refines (0 for a first pass) and the bit `al` it
/// codes down to.
const Scan = struct { comps: []const u8, ss: u8, se: u8, ah: u4, al: u4 };

/// jpeg_simple_progression's scans for YCbCr: the DC of all three, Y's
/// first five AC, Cr's and Cb's AC, the rest of Y's, Y's next bit; then
/// each one's last bit.
const colour_scans = [_]Scan{
    .{ .comps = &.{ 0, 1, 2 }, .ss = 0, .se = 0, .ah = 0, .al = 1 },
    .{ .comps = &.{0}, .ss = 1, .se = 5, .ah = 0, .al = 2 },
    .{ .comps = &.{2}, .ss = 1, .se = 63, .ah = 0, .al = 1 },
    .{ .comps = &.{1}, .ss = 1, .se = 63, .ah = 0, .al = 1 },
    .{ .comps = &.{0}, .ss = 6, .se = 63, .ah = 0, .al = 2 },
    .{ .comps = &.{0}, .ss = 1, .se = 63, .ah = 2, .al = 1 },
    .{ .comps = &.{ 0, 1, 2 }, .ss = 0, .se = 0, .ah = 1, .al = 0 },
    .{ .comps = &.{2}, .ss = 1, .se = 63, .ah = 1, .al = 0 },
    .{ .comps = &.{1}, .ss = 1, .se = 63, .ah = 1, .al = 0 },
    .{ .comps = &.{0}, .ss = 1, .se = 63, .ah = 1, .al = 0 },
};

/// Its scans for `n` components of any other kind: the DC of all, each one's
/// first five AC, each one's rest, then the bits left, one at a time.
fn plainScans(comptime n: comptime_int) [2 + 4 * n]Scan {
    const every = [4]u8{ 0, 1, 2, 3 };
    var out: [2 + 4 * n]Scan = undefined;
    out[0] = .{ .comps = every[0..n], .ss = 0, .se = 0, .ah = 0, .al = 1 };
    out[1 + 3 * n] = .{ .comps = every[0..n], .ss = 0, .se = 0, .ah = 1, .al = 0 };
    for (0..n) |i| {
        const one = every[i..][0..1];
        out[1 + i] = .{ .comps = one, .ss = 1, .se = 5, .ah = 0, .al = 2 };
        out[1 + n + i] = .{ .comps = one, .ss = 6, .se = 63, .ah = 0, .al = 2 };
        out[1 + 2 * n + i] = .{ .comps = one, .ss = 1, .se = 63, .ah = 2, .al = 1 };
        out[2 + 3 * n + i] = .{ .comps = one, .ss = 1, .se = 63, .ah = 1, .al = 0 };
    }
    return out;
}

const one_scans = plainScans(1);
const three_scans = plainScans(3);
const four_scans = plainScans(4);

fn scansOf(comps: []const Component) []const Scan {
    return switch (comps.len) {
        1 => &one_scans,
        3 => if (comps[1].table == 1) &colour_scans else &three_scans,
        4 => &four_scans,
        else => aegis.assert.never("a frame of one, three or four components"),
    };
}

/// A progressive scan: its symbols counted for its tables (but a DC
/// refinement's, which has none), its DHT, DRI where the interval is another
/// than the one `told` last, and SOS, then its data.
fn progressiveScan(writer: *Io.Writer, all: []const Component, scan: Scan, mcus: [2]u32, restart: Restart, told: *u16) FrameError!void {
    var comps: [4]Component = undefined;
    for (scan.comps, 0..) |c, i| comps[i] = all[c];
    const in_scan = comps[0..scan.comps.len];
    const dc_band = scan.ss == 0;
    const every = restart.interval(Order.init(in_scan, mcus, 0).mcus_w);
    var coder: Coder = .{ .scan = scan };
    if (!(dc_band and scan.ah != 0)) {
        var freq: [2][257]i64 = @splat(@splat(0));
        coder.freq = &freq;
        try coder.run(in_scan, mcus, every);
        var did: [2]bool = .{ false, false };
        var specs: [2]entropy.Spec = undefined;
        for (in_scan) |c| {
            if (did[c.table]) continue;
            did[c.table] = true;
            specs[c.table] = entropy.optimal(&freq[c.table]) orelse return error.TooLarge;
            try table(writer, (if (dc_band) @as(u8, 0x00) else 0x10) | c.table, &specs[c.table]);
            coder.codes[c.table] = .init(&specs[c.table]);
        }
        coder.freq = null;
    }
    if (every != told.*) try writeInterval(writer, every);
    told.* = every;
    try writer.writeAll(&.{ 0xff, 0xda });
    try writer.writeInt(u16, @intCast(6 + 2 * in_scan.len), .big);
    try writer.writeByte(@intCast(in_scan.len));
    for (in_scan) |c| {
        const td: u8 = if (dc_band and scan.ah == 0) c.table else 0;
        const ta: u8 = if (scan.se != 0) c.table else 0;
        try writer.writeAll(&.{ c.id, (td << 4) | ta });
    }
    try writer.writeAll(&.{ scan.ss, scan.se, (@as(u8, scan.ah) << 4) | scan.al });
    var bits: entropy.Bits = .{ .out = writer };
    coder.bits = &bits;
    try coder.run(in_scan, mcus, every);
    try bits.flush();
}

/// jcphuff.c's coding of one scan, counting its symbols (`freq`) or
/// writing them (`bits`, `codes`).
const Coder = struct {
    scan: Scan,
    freq: ?*[2][257]i64 = null,
    bits: ?*entropy.Bits = null,
    codes: [2]entropy.Codes = undefined,
    /// The AC table of the scan's component.
    table: u1 = 0,
    last: [4]i32 = @splat(0),
    /// Blocks whose band ended in zeros, not yet coded.
    eobrun: u32 = 0,
    /// Correction bits held for the run: `be` of them.
    held: [max_correction_bits]u1 = undefined,
    be: usize = 0,

    const max_correction_bits = 1000;

    fn run(k: *Coder, comps: []const Component, mcus: [2]u32, every: u16) Io.Writer.Error!void {
        k.last = @splat(0);
        k.eobrun = 0;
        k.be = 0;
        k.table = comps[0].table;
        var order: Order = .init(comps, mcus, every);
        while (order.next()) |b| {
            if (b.restart) |n| {
                try k.endRun();
                k.last = @splat(0);
                if (k.freq == null) try mark(k.bits.?, n);
            }
            const coefs = &comps[b.ci].coefs[b.at];
            if (k.scan.ss == 0) {
                if (k.scan.ah == 0) try k.dcFirst(coefs, b.ci, comps[b.ci].table) else try k.put(@intCast((coefs[0] >> k.scan.al) & 1), 1);
            } else if (k.scan.ah == 0) try k.acFirst(coefs) else try k.acRefine(coefs);
        }
        try k.endRun();
    }

    fn symbol(k: *Coder, t: u1, sym: u32) Io.Writer.Error!void {
        if (k.freq) |f| {
            f[t][sym] += 1;
            return;
        }
        try k.bits.?.put(k.codes[t].code[sym], @intCast(k.codes[t].size[sym]));
    }

    fn put(k: *Coder, v: u32, n: u5) Io.Writer.Error!void {
        if (k.freq == null) try k.bits.?.put(v, n);
    }

    fn dcFirst(k: *Coder, coefs: *const [64]i16, ci: usize, t: u1) Io.Writer.Error!void {
        const v = @as(i32, coefs[0]) >> k.scan.al;
        const diff = v - k.last[ci];
        k.last[ci] = v;
        const n = entropy.magnitude(diff);
        try k.symbol(t, n);
        try k.put(@bitCast(if (diff < 0) diff - 1 else diff), n);
    }

    /// The run of blocks ending in zeros coded (EOBn with its bits), then
    /// the correction bits held for it.
    fn endRun(k: *Coder) Io.Writer.Error!void {
        if (k.eobrun == 0) return;
        const n: u5 = @intCast(31 - @clz(k.eobrun));
        try k.symbol(k.table, @as(u32, n) << 4);
        try k.put(k.eobrun, n);
        k.eobrun = 0;
        for (k.held[0..k.be]) |b| try k.put(b, 1);
        k.be = 0;
    }

    fn acFirst(k: *Coder, coefs: *const [64]i16) Io.Writer.Error!void {
        const band = huffman.natural[k.scan.ss .. @as(usize, k.scan.se) + 1];
        var any = false;
        for (band) |z| any = any or (@abs(coefs[z]) >> k.scan.al) != 0;
        if (any) try k.endRun();
        var r: u32 = 0;
        for (band) |z| {
            const a: u32 = @abs(coefs[z]) >> k.scan.al;
            if (a == 0) {
                r += 1;
                continue;
            }
            while (r > 15) : (r -= 16) try k.symbol(k.table, 0xf0);
            const n = entropy.magnitude(@intCast(a));
            try k.symbol(k.table, (r << 4) + n);
            try k.put(if (coefs[z] < 0) ~a else a, n);
            r = 0;
        }
        if (r > 0) {
            k.eobrun += 1;
            if (k.eobrun == 0x7fff) try k.endRun();
        }
    }

    fn acRefine(k: *Coder, coefs: *const [64]i16) Io.Writer.Error!void {
        const band = huffman.natural[k.scan.ss .. @as(usize, k.scan.se) + 1];
        // The last coefficient this bit makes nonzero.
        var eob: usize = 0;
        for (band, 0..) |z, i| {
            if (@abs(coefs[z]) >> k.scan.al == 1) eob = i;
        }
        var r: u32 = 0;
        // This block's correction bits, after those held.
        var from = k.be;
        var br: usize = 0;
        for (band, 0..) |z, i| {
            const a: u32 = @abs(coefs[z]) >> k.scan.al;
            if (a == 0) {
                r += 1;
                continue;
            }
            while (r > 15 and i <= eob) : (r -= 16) {
                try k.endRun();
                try k.symbol(k.table, 0xf0);
                for (k.held[from..][0..br]) |b| try k.put(b, 1);
                from = 0;
                br = 0;
            }
            if (a > 1) {
                k.held[from + br] = @intCast(a & 1);
                br += 1;
                continue;
            }
            try k.endRun();
            try k.symbol(k.table, (r << 4) + 1);
            try k.put(@intFromBool(coefs[z] > 0), 1);
            for (k.held[from..][0..br]) |b| try k.put(b, 1);
            from = 0;
            br = 0;
            r = 0;
        }
        if (r > 0 or br > 0) {
            k.eobrun += 1;
            k.be += br;
            if (k.eobrun == 0x7fff or k.be > max_correction_bits - 64 + 1) try k.endRun();
        }
    }
};

/// The image's samples as full-resolution planes, one after another: gray,
/// or Y, Cb and Cr as jccolor.c's tables make them.
fn colour(gpa: Allocator, image: Image.View, n: usize) Error![]u8 {
    // A plane's row: a byte a pixel.
    const line = pixel.PixelFormat.gray8.rowBytes(image.width.raw());
    const size = line.mul(image.height.raw()) catch return error.TooLarge;
    const out = try gpa.alloc(u8, (size.mul(n) catch return error.TooLarge).raw());
    var planes: [3][]u8 = undefined;
    for (planes[0..n], 0..) |*plane, k| plane.* = out[(size.mul(k) catch aegis.assert.never("a plane starts within the planes")).raw()..][0..size.raw()];
    for (0..image.height.raw()) |y| {
        const row = image.row(y);
        const from = line.mul(y) catch aegis.assert.never("a row starts within its plane");
        var rows: [3][]u8 = undefined;
        for (planes[0..n], rows[0..n]) |plane, *r| r.* = plane[from.raw()..][0..line.raw()];
        for (0..image.width.raw()) |x| {
            const p = pixel.get(image.format, row, x, image.palette);
            if (n == 1) {
                rows[0][x] = pixel.narrow(p[0]);
                continue;
            }
            const r: i64 = pixel.narrow(p[0]);
            const g: i64 = pixel.narrow(p[1]);
            const b: i64 = pixel.narrow(p[2]);
            const half = 1 << 15;
            const offset = (128 << 16) + half - 1;
            rows[0][x] = @intCast((19595 * r + 38470 * g + 7471 * b + half) >> 16);
            rows[1][x] = @intCast((-11059 * r - 21709 * g + 32768 * b + offset) >> 16);
            rows[2][x] = @intCast((32768 * r - 27439 * g - 5329 * b + offset) >> 16);
        }
    }
    return out;
}

/// A component's samples over its blocks (`blocks_w` by `blocks_h`, eight
/// samples each way), each the mean of `by` pixels across and down of `plane`,
/// which is `size`. Past the image its last column is repeated, and its last row
/// as far as a sample stands on both; the rows of samples past those repeat the
/// last of them.
fn sampled(gpa: Allocator, plane: []const u8, size: [2]u32, c: *const Component, by: [2]u32) Allocator.Error![]u8 {
    const cols = @as(usize, c.blocks_w) * 8;
    const out = try gpa.alloc(u8, cols * c.blocks_h * 8);
    switch (by[0]) {
        inline 1, 2, 4 => |across| switch (by[1]) {
            inline 1, 2 => |down| mean(across, down, plane, size, out, cols),
            else => aegis.assert.never("a sample stands for one pixel or two down"),
        },
        else => aegis.assert.never("a sample stands for one pixel, two or four across"),
    }
    return out;
}

fn mean(comptime across: usize, comptime down: usize, plane: []const u8, size: [2]u32, out: []u8, cols: usize) void {
    const w: usize = size[0];
    const h: usize = size[1];
    // The bias of a sample at an even place, and at an odd one.
    const bias: [2]u32 = if (across == 2) (if (down == 2) .{ 1, 2 } else .{ 0, 1 }) else @splat(across * down / 2);
    const real = (h + down - 1) / down;
    for (0..out.len / cols) |y| {
        const to = out[y * cols ..][0..cols];
        if (y >= real) {
            @memcpy(to, out[(real - 1) * cols ..][0..cols]);
            continue;
        }
        var rows: [down][]const u8 = undefined;
        for (&rows, 0..) |*r, i| r.* = plane[@min(down * y + i, h - 1) * w ..][0..w];
        for (to, 0..) |*o, x| {
            var sum: u32 = bias[x % 2];
            for (rows) |r| for (0..across) |i| {
                sum += r[@min(across * x + i, w - 1)];
            };
            o.* = @intCast(sum / (across * down));
        }
    }
}

/// Every block of `c` the image covers transformed and quantized.
fn blocks(c: *Component, samples: []const u8, div: *const fdct.Divisors) void {
    const cols = @as(usize, c.blocks_w) * 8;
    for (0..c.blocks_h) |by| for (0..c.blocks_w) |bx| {
        var ws: [64]i32 = undefined;
        for (0..8) |r| for (0..8) |k| {
            ws[r * 8 + k] = @as(i32, samples[(by * 8 + r) * cols + bx * 8 + k]) - 128;
        };
        fdct.forward(&ws);
        div.quantize(&ws, &c.coefs[by * c.padded_w + bx]);
    };
}

/// Private: the blocks past the image that complete an MCU zero, but for a DC: a
/// block right of the image takes the one left of it, a row below the image
/// takes, in each MCU, the last block of the row above.
pub fn pad(c: *Component) void {
    const pw = c.padded_w;
    for (0..c.blocks_h) |by| {
        for (c.blocks_w..pw) |bx| {
            c.coefs[by * pw + bx] = @splat(0);
            c.coefs[by * pw + bx][0] = c.coefs[by * pw + bx - 1][0];
        }
    }
    for (c.blocks_h..c.padded_h) |by| {
        for (0..pw / c.h) |m| {
            const dc = c.coefs[(by - 1) * pw + m * c.h + c.h - 1][0];
            for (0..c.h) |k| {
                c.coefs[by * pw + m * c.h + k] = @splat(0);
                c.coefs[by * pw + m * c.h + k][0] = dc;
            }
        }
    }
}

/// The blocks in scan order: one component's left to right, top to bottom;
/// several components' interleaved, MCU by MCU, each component's blocks in
/// the MCU in turn.
const Order = struct {
    comps: []const Component,
    mcus_w: u32,
    mcus_h: u32,
    /// The MCUs from one restart to the next; 0 for none.
    every: u16,
    /// The MCU, the component and the block within it.
    mcu: u64 = 0,
    ci: usize = 0,
    k: u32 = 0,

    /// `mcus` are the image's, across and down.
    fn init(comps: []const Component, mcus: [2]u32, every: u16) Order {
        const across, const down = if (comps.len == 1) .{ comps[0].blocks_w, comps[0].blocks_h } else mcus;
        return .{ .comps = comps, .mcus_w = across, .mcus_h = down, .every = every };
    }

    fn next(o: *Order) ?Block {
        if (o.mcu == @as(u64, o.mcus_w) * o.mcus_h) return null;
        const c = o.comps[o.ci];
        const n: u32 = if (o.comps.len == 1) 1 else @as(u32, c.h) * c.v;
        const mx = o.mcu % o.mcus_w;
        const my = o.mcu / o.mcus_w;
        const hh: u32 = if (o.comps.len == 1) 1 else c.h;
        const vv: u32 = if (o.comps.len == 1) 1 else c.v;
        const at = (my * vv + o.k / hh) * c.padded_w + mx * hh + o.k % hh;
        const restarts = o.every > 0 and o.k == 0 and o.ci == 0 and o.mcu > 0 and o.mcu % o.every == 0;
        const out: Block = .{ .ci = o.ci, .at = @intCast(at), .restart = if (restarts) @truncate(o.mcu / o.every - 1) else null };
        o.k += 1;
        if (o.k == n) {
            o.k = 0;
            o.ci += 1;
            if (o.ci == o.comps.len) {
                o.ci = 0;
                o.mcu += 1;
            }
        }
        return out;
    }
};

/// A block of a component, at its index in the component's blocks, and the number
/// of the restart marker before it, if there is one.
const Block = struct { ci: usize, at: usize, restart: ?u3 };

/// A block's symbols counted, as htest_one_block counts them.
fn count(coefs: *const [64]i16, last_dc: i32, dc: *[257]i64, ac: *[257]i64) void {
    dc[entropy.magnitude(coefs[0] - last_dc)] += 1;
    var run: u32 = 0;
    for (huffman.natural[1..64]) |k| {
        const v = coefs[k];
        if (v == 0) {
            run += 1;
            continue;
        }
        while (run > 15) : (run -= 16) ac[0xf0] += 1;
        ac[(run << 4) + entropy.magnitude(v)] += 1;
        run = 0;
    }
    if (run > 0) ac[0] += 1;
}

/// A block coded: its DC as the difference from the last, then each run
/// of zeros and the coefficient after it (sixteen zeros at a time past
/// fifteen), then end of block if zeros end it.
fn block(bits: *entropy.Bits, coefs: *const [64]i16, last_dc: i32, dc: *const entropy.Codes, ac: *const entropy.Codes) Io.Writer.Error!void {
    try value(bits, coefs[0] - last_dc, 0, dc);
    var run: u32 = 0;
    for (huffman.natural[1..64]) |k| {
        const v = coefs[k];
        if (v == 0) {
            run += 1;
            continue;
        }
        while (run > 15) : (run -= 16) try bits.put(ac.code[0xf0], @intCast(ac.size[0xf0]));
        try value(bits, v, run, ac);
        run = 0;
    }
    if (run > 0) try bits.put(ac.code[0], @intCast(ac.size[0]));
}

/// `v`'s symbol (`run` in its high four bits, its magnitude's bits in the
/// low) and its bits: a negative one less one, in as many bits.
fn value(bits: *entropy.Bits, v: i32, run: u32, codes: *const entropy.Codes) Io.Writer.Error!void {
    const size = entropy.magnitude(v);
    const symbol = (run << 4) + size;
    try bits.put(codes.code[symbol], @intCast(codes.size[symbol]));
    const raw: u32 = @bitCast(if (v < 0) v - 1 else v);
    try bits.put(raw, size);
}

/// A DHT segment of one table.
fn table(writer: *Io.Writer, class_index: u8, spec: *const entropy.Spec) Io.Writer.Error!void {
    const n = spec.count();
    try writer.writeAll(&.{ 0xff, 0xc4 });
    try writer.writeInt(u16, @intCast(2 + 1 + 16 + n), .big);
    try writer.writeByte(class_index);
    try writer.writeAll(&spec.bits);
    try writer.writeAll(spec.values[0..n]);
}
