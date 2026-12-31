//! OpenEXR written: one part of scan lines, half or 32-bit floats, as they are
//! or by ZIP. The table of where each block lies stands before the blocks, so
//! what is packed is held in memory until the last one is.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const warp = @import("warp");
const FloatImage = @import("../FloatImage.zig");
const Info = @import("../Info.zig");
const header = @import("header.zig");
const blocks = @import("blocks.zig");

/// The floats a file's samples are.
pub const Sample = enum { half, float };

pub const Compression = enum {
    none,
    /// Sixteen lines at a time, without loss.
    zip,
};

pub const Options = struct {
    /// Null, those of the picture's format.
    sample: ?Sample = null,
    compression: Compression = .zip,
    /// Of the light: null, none in the file, which says Rec. 709's.
    primaries: ?Info.Colour.Primaries = null,
    /// Of the picture as printed or shown: `Info.density` gives one.
    density: ?Info.Density = null,
};

pub const Error = error{
    WriteFailed,
    OutOfMemory,
    /// `density` comes to no pixel to the inch, or to more than a count holds.
    UnsupportedDensity,
};

/// A block's first line and its length, before its bytes.
const block_head = 8;

/// Writes `view` as an OpenEXR: its alpha where a pixel is not opaque, the
/// colours multiplied by it as they are.
pub fn encode(gpa: Allocator, writer: *Io.Writer, view: FloatImage.View, options: Options) Error!void {
    const width = view.width.widen(u32);
    const height = view.height.widen(u32);
    const sample: header.Sample = switch (options.sample orelse switch (view.format) {
        .rgba16f => Sample.half,
        .rgba32f => .float,
    }) {
        .half => .half,
        .float => .float,
    };
    // The channels in the order of their names, by their place in a pixel.
    const alpha = hasAlpha(view);
    const names: []const u8 = if (alpha) "ABGR" else "BGR";
    const places: []const u2 = if (alpha) &.{ 3, 2, 1, 0 } else &.{ 2, 1, 0 };

    var head_buf: [1024]u8 = undefined;
    var head: Io.Writer = .fixed(&head_buf);
    writeHeader(&head, .{ width, height }, names, sample, options) catch |err| switch (err) {
        error.WriteFailed => aegis.assert.never("a header without names of the caller's fits 1024 bytes"),
        error.UnsupportedDensity => return error.UnsupportedDensity,
    };

    const lines: u32 = switch (options.compression) {
        .none => 1,
        .zip => 16,
    };
    const row_bytes = @as(u64, width) * places.len * sample.bytes();
    const longest = std.math.cast(usize, row_bytes * @min(lines, height)) orelse return error.OutOfMemory;
    const raw = try gpa.alloc(u8, longest);
    defer gpa.free(raw);
    const row: usize = @intCast(row_bytes);
    const count = header.across(height, lines);
    var at = head.buffered().len + 8 * count;

    if (options.compression == .none) {
        try writer.writeAll(head.buffered());
        for (0..height) |_| {
            try writer.writeInt(u64, at, .little);
            at += block_head + row;
        }
        for (0..height) |y| {
            fill(raw, view, y, places, sample);
            try writer.writeInt(u32, @intCast(y), .little);
            try writer.writeInt(u32, std.math.cast(u32, row) orelse aegis.assert.never("2^24 pixels of 16 bytes are 2^28"), .little);
            try writer.writeAll(raw);
        }
        return;
    }

    const filtered = try gpa.alloc(u8, longest);
    defer gpa.free(filtered);
    const stream = try gpa.alloc(u8, warp.Compressor.bound(longest, .{}));
    defer gpa.free(stream);
    var z = try warp.Compressor.init(gpa, .{ .level = 6, .max_input = .fromRaw(longest) });
    defer z.deinit();
    var kept: Io.Writer.Allocating = .init(gpa);
    defer kept.deinit();
    const table = try gpa.alloc(u64, std.math.cast(usize, count) orelse return error.OutOfMemory);
    defer gpa.free(table);
    for (table, 0..) |*entry, i| {
        const top = i * lines;
        const n = row * @min(lines, height - top);
        for (0..@divExact(n, row)) |y| fill(raw[y * row ..][0..row], view, top + y, places, sample);
        blocks.filtered(raw[0..n], filtered[0..n]);
        const packed_len = z.compress(filtered[0..n], stream, .{}) catch aegis.assert.never("a stream fits its bound");
        // What does not get shorter is stored as it is.
        const bytes = if (packed_len < n) stream[0..packed_len] else raw[0..n];
        entry.* = at;
        at += block_head + bytes.len;
        const out = &kept.writer;
        out.writeInt(u32, @intCast(top), .little) catch return error.OutOfMemory;
        out.writeInt(u32, std.math.cast(u32, bytes.len) orelse return error.OutOfMemory, .little) catch return error.OutOfMemory;
        out.writeAll(bytes) catch return error.OutOfMemory;
    }
    try writer.writeAll(head.buffered());
    for (table) |entry| try writer.writeInt(u64, entry, .little);
    try writer.writeAll(kept.written());
}

fn hasAlpha(view: FloatImage.View) bool {
    for (0..view.height.raw()) |y| for (0..view.width.raw()) |x| {
        if (view.get(x, y)[3] != 1) return true;
    };
    return false;
}

fn writeHeader(out: *Io.Writer, size: [2]u32, names: []const u8, sample: header.Sample, options: Options) error{ WriteFailed, UnsupportedDensity }!void {
    var aspect: f32 = 1;
    var across: ?f32 = null;
    if (options.density) |d| {
        aspect = @floatCast(@as(f64, @floatFromInt(d.y.raw())) / @as(f64, @floatFromInt(d.x.raw())));
        if (d.unit != .aspect) across = @floatFromInt((d.in(.inch) orelse return error.UnsupportedDensity).x.raw());
    }
    try out.writeAll(header.magic);
    try out.writeInt(u32, 2, .little);
    try attribute(out, "channels", "chlist", names.len * 18 + 1);
    for (names) |name| {
        try out.writeAll(&.{ name, 0 });
        for ([_]u32{ @backingInt(sample), 0, 1, 1 }) |v| try out.writeInt(u32, v, .little);
    }
    try out.writeByte(0);
    if (options.primaries) |p| {
        try attribute(out, "chromaticities", "chromaticities", 32);
        for ([_][2]u32{ p.red, p.green, p.blue, p.white }) |point| for (point) |c| try float(out, @floatCast(@as(f64, @floatFromInt(c)) / 100_000));
    }
    try attribute(out, "compression", "compression", 1);
    try out.writeByte(@backingInt(@as(header.Compression, switch (options.compression) {
        .none => .none,
        .zip => .zip,
    })));
    for ([_][]const u8{ "dataWindow", "displayWindow" }) |name| {
        try attribute(out, name, "box2i", 16);
        for ([_]u32{ 0, 0, size[0] - 1, size[1] - 1 }) |v| try out.writeInt(u32, v, .little);
    }
    // From the top down.
    try attribute(out, "lineOrder", "lineOrder", 1);
    try out.writeByte(0);
    try attribute(out, "pixelAspectRatio", "float", 4);
    try float(out, aspect);
    try attribute(out, "screenWindowCenter", "v2f", 8);
    for (0..2) |_| try float(out, 0);
    try attribute(out, "screenWindowWidth", "float", 4);
    try float(out, 1);
    if (across) |v| {
        try attribute(out, "xDensity", "float", 4);
        try float(out, v);
    }
    try out.writeByte(0);
}

fn attribute(out: *Io.Writer, name: []const u8, kind: []const u8, len: usize) Io.Writer.Error!void {
    for ([_][]const u8{ name, kind }) |s| {
        try out.writeAll(s);
        try out.writeByte(0);
    }
    try out.writeInt(u32, @intCast(len), .little);
}

fn float(out: *Io.Writer, v: f32) Io.Writer.Error!void {
    try out.writeInt(u32, @bitCast(v), .little);
}

/// Row `y` as a block has it: each channel's samples side by side.
fn fill(to: []u8, view: FloatImage.View, y: usize, places: []const u2, sample: header.Sample) void {
    const width = view.width.widen(usize);
    const each = width * sample.bytes();
    const row = view.row(y);
    for (places, 0..) |place, c| {
        const samples = to[c * each ..][0..each];
        for (0..width) |x| {
            const v = FloatImage.load(view.format, row, x)[place];
            switch (sample) {
                .half => std.mem.writeInt(u16, samples[2 * x ..][0..2], @bitCast(@as(f16, @floatCast(v))), .little),
                .float => std.mem.writeInt(u32, samples[4 * x ..][0..4], @bitCast(v), .little),
                .uint => aegis.assert.never("only floats are written"),
            }
        }
    }
}
