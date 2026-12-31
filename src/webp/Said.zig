//! What a WebP's chunks say of it, and those chunks read with its pixels
//! stepped over: EXIF and XMP stand after the images, and an animation's frames
//! are counted by their chunks. The container's rules are held as
//! `container.zig` and `demux.zig` hold them, but for what only an image's own
//! bytes tell, and a frame's place: neither is looked at.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const Diagnostic = @import("../Diagnostic.zig");
const Image = @import("../Image.zig");
const Info = @import("../Info.zig");
const Limits = @import("../Limits.zig");
const Source = @import("../Source.zig");
const exif_ = @import("../exif.zig");
const container = @import("container.zig");
const demux = @import("demux.zig");
const vp8 = @import("vp8.zig");
const vp8l = @import("vp8l.zig");

const Said = @This();

width: Image.Dimension,
height: Image.Dimension,
/// Of an animation alone, as `loops` is.
frames: ?u32 = null,
loops: ?u32 = null,
icc: ?[]const u8 = null,
exif: ?[]const u8 = null,
xmp: ?[]const u8 = null,

pub const Error = error{ Invalid, Truncated, TooLarge, OutOfMemory, ReadFailed };

pub fn info(s: *const Said) Info {
    return .{
        .format = .webp,
        .width = s.width,
        .height = s.height,
        .native = .rgba8,
        .frames = s.frames,
        .loops = s.loops,
        .orientation = if (s.exif) |b| exif_.orientation(b) orelse .normal else .normal,
        .icc = s.icc,
        .density = exif_.densityBeside(null, s.exif),
        .exif = s.exif,
        .xmp = s.xmp,
    };
}

/// A canvas of `size`, refused past `limits`.
pub fn admit(size: [2]u32, limits: Limits, diagnostic: ?*Diagnostic) error{ Invalid, TooLarge }![2]Image.Dimension {
    var sides: [2]Image.Dimension = undefined;
    for (&sides, size) |*side, n| side.* = Image.Dimension.init(n) catch return refuse(diagnostic, error.Invalid, .dimensions);
    const pixels = aegis.units.Count(Limits.Pixel, u64).fromRaw(size[0]).mul(size[1]) catch aegis.assert.never("2^24 by 2^24 pixels fit a u64");
    if (pixels.compare(limits.pixels) == .gt) return refuse(diagnostic, error.TooLarge, .limit);
    return sides;
}

fn refuse(diagnostic: ?*Diagnostic, err: anytype, reason: Diagnostic.Reason) @TypeOf(err) {
    if (diagnostic) |p| p.* = .{ .offset = .fromRaw(0), .reason = reason };
    return err;
}

/// The next WebP of `reader`, what it borrows allocated from `arena`.
pub fn read(arena: Allocator, reader: *Io.Reader, limits: Limits, diagnostic: ?*Diagnostic) Error!Said {
    var c: Chunks = .{ .arena = arena, .src = .{ .in = reader, .diagnostic = diagnostic }, .left = limits.memory.raw(), .end = 0 };
    var head: [12]u8 = undefined;
    try c.src.take(&head);
    if (!std.mem.eql(u8, head[0..4], "RIFF")) return bare(arena, &head, reader, limits, diagnostic);
    if (!std.mem.eql(u8, head[8..12], "WEBP")) return c.src.fail(error.Invalid, .signature, 8);
    const size = std.mem.readInt(u32, head[4..8], .little);
    if (size < 12 or size > container.max_payload) return c.src.fail(error.Invalid, .webp_chunk, 4);
    c.end = @as(u64, size) + 8;
    const first = try c.next();
    if (!first.is("VP8X")) {
        const sides = try admit(try c.bitstream(first), limits, diagnostic);
        return .{ .width = sides[0], .height = sides[1] };
    }
    if (first.size != 10) return c.src.fail(error.Invalid, .webp_chunk, first.at);
    var canvas: [10]u8 = undefined;
    try c.src.take(&canvas);
    const sides = try admit(.{ 1 + container.le24(canvas[4..]), 1 + container.le24(canvas[7..]) }, limits, diagnostic);
    var said: Said = .{ .width = sides[0], .height = sides[1] };
    if (canvas[0] & container.flag_animation != 0) try c.animation(&said, canvas[0], limits) else try c.still(&said, canvas[0]);
    return said;
}

/// A bitstream without the container, whose first bytes are `head`. It has no
/// length of its own, so it is read whole.
fn bare(arena: Allocator, head: *const [12]u8, reader: *Io.Reader, limits: Limits, diagnostic: ?*Diagnostic) Error!Said {
    var file: std.ArrayList(u8) = .empty;
    try file.appendSlice(arena, head);
    reader.appendRemaining(arena, &file, .limited(limits.memory.raw() -| head.len)) catch |err| return switch (err) {
        error.StreamTooLong => refuse(diagnostic, error.TooLarge, .limit),
        else => |e| e,
    };
    const c = switch (try container.parse(file.items, 0, diagnostic)) {
        .still => |c| c,
        .animation => aegis.assert.never("an animation has the container (container.parse)"),
    };
    const sides = try admit(.{ c.width, c.height }, limits, diagnostic);
    return .{ .width = sides[0], .height = sides[1], .icc = c.icc, .exif = c.exif, .xmp = c.xmp };
}

const Chunk = struct {
    at: u64,
    tag: [4]u8,
    size: u32,

    fn is(c: *const Chunk, tag: *const [4]u8) bool {
        return std.mem.eql(u8, &c.tag, tag);
    }

    fn isImage(c: *const Chunk) bool {
        return c.is("VP8 ") or c.is("VP8L");
    }

    fn padded(c: *const Chunk) u64 {
        return @as(u64, c.size) + (c.size & 1);
    }
};

/// The chunks of a RIFF chunk, one after another.
const Chunks = struct {
    arena: Allocator,
    src: Source,
    /// The memory there is for payloads.
    left: usize,
    /// Where the RIFF chunk ends.
    end: u64,

    fn next(c: *Chunks) Error!Chunk {
        const at = c.src.offset;
        var head: [8]u8 = undefined;
        try c.src.take(&head);
        return .{ .at = at, .tag = head[0..4].*, .size = std.mem.readInt(u32, head[4..8], .little) };
    }

    /// Whether the RIFF chunk has room for one more.
    fn hasNext(c: *const Chunks) bool {
        return c.end >= c.src.offset + 8;
    }

    /// The payload of `chunk`, padding read past. It grows as it is read, so a
    /// size the file does not have takes no memory.
    fn payload(c: *Chunks, chunk: Chunk) Error![]const u8 {
        if (chunk.size > c.left) return c.src.fail(error.TooLarge, .limit, chunk.at);
        var own = c.src.in.limited(.limited(chunk.size), &.{});
        const bytes = own.interface.allocRemaining(c.arena, .limited(chunk.size)) catch |err| return switch (err) {
            error.StreamTooLong => aegis.assert.never("no more is read than it is limited to"),
            else => |e| e,
        };
        c.src.offset += bytes.len;
        if (bytes.len < chunk.size) return c.src.fail(error.Truncated, .truncated, c.src.offset);
        c.left -= bytes.len;
        try c.src.skip(chunk.size & 1);
        return bytes;
    }

    /// The size of the one image, its chunk begun; what is no chunk of a kind known
    /// is a bitstream itself.
    fn bitstream(c: *Chunks, chunk: Chunk) Error![2]u32 {
        var bytes: [vp8.frame_header_size]u8 = @splat(0);
        var have: usize = 0;
        var at = c.src.offset;
        var size: u64 = chunk.size;
        if (!chunk.isImage()) {
            bytes[0..4].* = chunk.tag;
            std.mem.writeInt(u32, bytes[4..8], chunk.size, .little);
            have = 8;
            at = chunk.at;
            size = c.end - chunk.at;
        } else if (size > c.end - 20) return c.src.fail(error.Invalid, .webp_chunk, chunk.at);
        if (if (chunk.isImage()) chunk.is("VP8L") else vp8l.header(&bytes) != null) {
            if (have == 0) try c.src.take(bytes[0..5]);
            const h = vp8l.header(&bytes) orelse return c.src.fail(error.Invalid, .webp_lossless, at);
            return .{ h.width, h.height };
        }
        try c.src.take(bytes[have..]);
        const h = vp8.header(&bytes, size) orelse return c.src.fail(error.Invalid, .webp_lossy, at);
        return .{ h.width, h.height };
    }

    /// The chunks around a still image's: a profile before it, EXIF and XMP on
    /// either side.
    fn still(c: *Chunks, said: *Said, flags: u8) Error!void {
        while (true) {
            const chunk = try c.next();
            if (chunk.size > container.max_payload or c.src.offset + chunk.padded() > c.end) return c.src.fail(error.Invalid, .webp_chunk, chunk.at);
            if (chunk.isImage()) {
                try c.src.skip(chunk.padded());
                break;
            }
            if (chunk.is("ICCP") and flags & container.flag_icc != 0) {
                // The last one, as `container.parse` has it.
                said.icc = try c.payload(chunk);
            } else if (!try c.described(said, chunk)) try c.src.skip(chunk.padded());
        }
        // libwebp reads none of what follows, so nothing in it is refused.
        while ((said.exif == null or said.xmp == null) and c.hasNext()) {
            const chunk = try c.next();
            if (chunk.size > c.end - c.src.offset) return;
            if (!try c.described(said, chunk)) try c.src.skip(@min(chunk.padded(), c.end - c.src.offset));
        }
    }

    /// Whether `chunk` is the first of its file's EXIF or XMP, which `said` then
    /// has.
    fn described(c: *Chunks, said: *Said, chunk: Chunk) Error!bool {
        if (chunk.is("EXIF") and said.exif == null) {
            said.exif = exif_.unwrapped(try c.payload(chunk));
        } else if (chunk.is("XMP ") and said.xmp == null) {
            said.xmp = try c.payload(chunk);
        } else return false;
        return true;
    }

    fn fail(c: *const Chunks, at: u64) error{Invalid} {
        return c.src.fail(error.Invalid, .webp_animation, at);
    }

    /// An animation's chunk, within the RIFF chunk.
    fn inside(c: *Chunks) Error!Chunk {
        if (!c.hasNext()) return c.fail(c.src.offset);
        const chunk = try c.next();
        if (chunk.size > container.max_payload or c.src.offset + chunk.padded() > c.end) return c.fail(chunk.at);
        return chunk;
    }

    fn animation(c: *Chunks, said: *Said, flags: u8, limits: Limits) Error!void {
        var frames: u32 = 0;
        var from: ?Chunk = null;
        while (from != null or c.src.offset != c.end) {
            const chunk = from orelse try c.inside();
            from = null;
            if (chunk.is("VP8X") or chunk.is("ALPH") or chunk.isImage()) return c.fail(chunk.at);
            if (chunk.is("ANMF")) {
                if (said.loops == null) return c.fail(chunk.at);
                const has_image = try c.frame(chunk, &from);
                if (!has_image) continue;
                if (limits.frames.compare(.fromRaw(frames)) != .gt) return c.src.fail(error.TooLarge, .limit, chunk.at);
                frames += 1;
            } else if (chunk.is("ANIM") and said.loops == null) {
                if (chunk.padded() < 6) return c.fail(chunk.at);
                // The background's colour first.
                try c.src.skip(4);
                said.loops = try c.src.int(u16, .little);
                try c.src.skip(chunk.padded() - 6);
            } else if (chunk.is("ICCP") and flags & container.flag_icc != 0 and said.icc == null) {
                said.icc = try c.payload(chunk);
            } else {
                // Without VP8X's word that it is there, it is not read.
                const flag: u8 = if (chunk.is("EXIF")) container.flag_exif else container.flag_xmp;
                if (flags & flag == 0 or !try c.described(said, chunk)) try c.src.skip(chunk.padded());
            }
        }
        if (frames == 0 or flags & ~demux.valid_flags != 0) return c.fail(12);
        said.frames = frames;
    }

    /// Whether the ANMF chunk begun has an image. The first chunk that is not the
    /// frame's is `after` it.
    fn frame(c: *Chunks, anmf: Chunk, after: *?Chunk) Error!bool {
        if (anmf.padded() < 16) return c.fail(anmf.at);
        try c.src.skip(16);
        var has_alpha = false;
        var has_image = false;
        while (c.src.offset != c.end or !(has_alpha or has_image)) {
            const chunk = try c.inside();
            if (chunk.is("ALPH") and !has_alpha) {
                has_alpha = true;
            } else if (chunk.isImage() and !has_image) {
                has_image = true;
            } else {
                after.* = chunk;
                break;
            }
            try c.src.skip(chunk.padded());
        }
        if (has_alpha and !has_image) return c.fail(anmf.at);
        return has_image;
    }
};
