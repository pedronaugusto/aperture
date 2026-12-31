//! aperture's own rows, measured through shakedown on generated images:
//! `png/decode/<kind>` (one-shot, to RGBA8), `png/rows/<kind>` (row by row),
//! `png/encode/<mode>/<kind>`, `jpeg/decode/<scans>/<sampling>/<kind>` (to
//! RGBA8), `convert/<from>/<kind>` (to RGBA8), `resize/<filter>/<kind>` (1920x1080 to
//! 960x540) and `quantize/256/<kind>`, each in images per second. Wuffs,
//! libspng, zune-png, stb_image_resize2 and libimagequant are timed on the
//! same images in trials (aperture/), never here.
//!
//!   bench [--smoke] [--row <prefix>]
const std = @import("std");
const Io = std.Io;
const aperture = @import("aperture");
const shakedown = @import("shakedown");
const provenance = @import("preflight_bench_options");

const Error = std.mem.Allocator.Error || aperture.DecodeError || aperture.png.EncodeError || aperture.ResizeError || aperture.QuantizeError || error{WrongOutput};
const Row = shakedown.bench.Row;

const Kind = enum { photo, screenshot, alpha };

/// A `w` by `h` RGBA8 image of `kind`: smooth gradients with noise (a
/// photograph's statistics), flat rectangles of few colours with sharp
/// edges (a screenshot's), or a gradient with varying alpha.
fn generate(gpa: std.mem.Allocator, kind: Kind, w: u32, h: u32) !aperture.Image {
    const stride = aperture.PixelFormat.rgba8.rowBytes(w);
    const px = try gpa.alloc(u8, @as(usize, w) * h * 4);
    var prng: std.Random.DefaultPrng = .init(@backingInt(kind) + 1);
    const r = prng.random();
    for (0..h) |y| for (0..w) |x| {
        const p = px[(y * w + x) * 4 ..][0..4];
        switch (kind) {
            .photo => {
                const fx: f32 = @floatFromInt(x);
                const fy: f32 = @floatFromInt(y);
                for (0..3) |c| {
                    const v = 128 + 60 * @sin(fx / (37 + @as(f32, @floatFromInt(c)) * 11)) + 50 * @cos(fy / 53) + @as(f32, @floatFromInt(r.uintLessThan(u8, 24)));
                    p[c] = @intFromFloat(std.math.clamp(v, 0, 255));
                }
                p[3] = 255;
            },
            .screenshot => {
                const block = (x / 97) * 7 + (y / 61) * 3;
                const text = (x % 9 < 2 and y % 13 < 9 and (x / 9 + y / 13) % 5 == 0);
                const v: u8 = if (text) 20 else @truncate(block * 37);
                p.* = .{ v, v +% 40, v +% 80, 255 };
            },
            .alpha => p.* = .{ @truncate(x), @truncate(y), @truncate(x + y), @truncate((x * y) >> 4) },
        }
    };
    return .{ .gpa = gpa, .width = try .init(w), .height = try .init(h), .format = .rgba8, .stride = stride, .pixels = px };
}

const Decode = struct {
    gpa: std.mem.Allocator,
    io: Io,
    file: []const u8,
    rows: bool,
    buf: []u8 = &.{},

    fn setup(c: *Decode) Error!void {
        if (c.rows) c.buf = try c.gpa.alloc(u8, 1 << 20);
    }
    fn teardown(c: *Decode) Error!void {
        c.gpa.free(c.buf);
    }
    fn run(c: *Decode, units: u64) Error!void {
        var left = units;
        while (left > 0) : (left -= 1) {
            var r: Io.Reader = .fixed(c.file);
            if (!c.rows) {
                var image = try aperture.decode(c.gpa, c.io, &r, .rgba8, .{});
                image.deinit();
                continue;
            }
            var d = try aperture.png.Decoder.init(c.gpa, &r, .{});
            defer d.deinit();
            const stride = aperture.PixelFormat.rgba8.rowBytes(d.info().width.raw());
            while (try d.readRows(c.io, c.buf, stride, .rgba8) > 0) {}
        }
    }
};

const Encode = struct {
    gpa: std.mem.Allocator,
    image: aperture.View,
    mode: aperture.png.EncodeMode,
    out: Io.Writer.Allocating = undefined,

    fn setup(c: *Encode) Error!void {
        c.out = .init(c.gpa);
    }
    fn teardown(c: *Encode) Error!void {
        c.out.deinit();
    }
    fn run(c: *Encode, units: u64) Error!void {
        var left = units;
        while (left > 0) : (left -= 1) {
            c.out.clearRetainingCapacity();
            try aperture.png.encode(c.gpa, &c.out.writer, c.image, .{ .mode = c.mode });
        }
    }
};

const Resize = struct {
    gpa: std.mem.Allocator,
    image: aperture.View,
    filter: aperture.ResizeFilter,
    dst: []u8 = &.{},

    /// The image halved each way, the size the resize writes.
    fn half(c: *const Resize) Error!struct { aperture.Dimension, aperture.Dimension } {
        const w = c.image.width.div(2) catch return error.WrongOutput;
        const h = c.image.height.div(2) catch return error.WrongOutput;
        return .{ w, h };
    }
    fn setup(c: *Resize) Error!void {
        const w, const h = try c.half();
        const size = aperture.PixelFormat.rgba8.rowBytes(w.raw()).mul(h.raw()) catch return error.WrongOutput;
        c.dst = try c.gpa.alloc(u8, size.raw());
    }
    fn teardown(c: *Resize) Error!void {
        c.gpa.free(c.dst);
    }
    fn run(c: *Resize, units: u64) Error!void {
        const w, const h = try c.half();
        const out: aperture.Mutable = .{ .width = w, .height = h, .format = .rgba8, .stride = aperture.PixelFormat.rgba8.rowBytes(w.raw()), .pixels = c.dst };
        var left = units;
        while (left > 0) : (left -= 1) try aperture.resize(c.gpa, out, c.image, .{ .filter = c.filter });
    }
};

const Convert = struct {
    gpa: std.mem.Allocator,
    image: aperture.View,
    dst: []u8 = &.{},

    fn setup(c: *Convert) Error!void {
        const size = aperture.PixelFormat.rgba8.rowBytes(c.image.width.raw()).mul(c.image.height.raw()) catch return error.WrongOutput;
        c.dst = try c.gpa.alloc(u8, size.raw());
    }
    fn teardown(c: *Convert) Error!void {
        c.gpa.free(c.dst);
    }
    fn run(c: *Convert, units: u64) Error!void {
        const out: aperture.Mutable = .{ .width = c.image.width, .height = c.image.height, .format = .rgba8, .stride = aperture.PixelFormat.rgba8.rowBytes(c.image.width.raw()), .pixels = c.dst };
        var left = units;
        while (left > 0) : (left -= 1) aperture.convert(out, c.image, .{}) catch return error.WrongOutput;
    }
};

/// `image` in `format`, from the bench's arena.
fn inFormat(arena: std.mem.Allocator, image: aperture.View, format: aperture.PixelFormat) !aperture.Image {
    const stride = format.rowBytes(image.width.raw());
    const px = try arena.alloc(u8, (try stride.mul(image.height.raw())).raw());
    var out: aperture.Image = .{ .gpa = arena, .width = image.width, .height = image.height, .format = format, .stride = stride, .pixels = px };
    try aperture.convert(out.mutable(), image, .{});
    return out;
}

const Quantize = struct {
    gpa: std.mem.Allocator,
    image: aperture.View,

    fn run(c: *Quantize, units: u64) Error!void {
        var left = units;
        while (left > 0) : (left -= 1) {
            var q = try aperture.quantize(c.gpa, c.image, .{});
            q.deinit();
        }
    }
};

fn measure(gpa: std.mem.Allocator, io: Io, out: *Io.Writer, options: shakedown.bench.Options, comptime C: type, c: *C, name: []const u8) !void {
    const rows = [_]Row(C, Error){.{
        .name = name,
        .unit = "image",
        .run = C.run,
        .fixture = if (C == Quantize) null else .{ .lifetime = .row, .setup = C.setup, .teardown = C.teardown },
    }};
    try shakedown.bench.run(Error, gpa, io, out, c, &rows, .{ .commit = provenance.commit, .cpu = provenance.cpu, .os = provenance.os }, options);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var options = try shakedown.bench.Options.fromArguments(args[1..]);
    options.samples = 7;
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    const out = &stdout.interface;

    const w: u32 = if (options.smoke) 64 else 1920;
    const h: u32 = if (options.smoke) 36 else 1080;
    for (std.enums.values(Kind)) |kind| {
        var image = try generate(arena, kind, w, h);
        var file: Io.Writer.Allocating = .init(arena);
        try aperture.png.encode(arena, &file.writer, image.view(), .{});
        var dec: Decode = .{ .gpa = gpa, .io = io, .file = file.written(), .rows = false };
        try measure(gpa, io, out, options, Decode, &dec, try arena.print("png/decode/{t}", .{kind}));
        var rows: Decode = .{ .gpa = gpa, .io = io, .file = file.written(), .rows = true };
        try measure(gpa, io, out, options, Decode, &rows, try arena.print("png/rows/{t}", .{kind}));
        for (std.enums.values(aperture.png.EncodeMode)) |mode| {
            var enc: Encode = .{ .gpa = gpa, .image = image.view(), .mode = mode };
            try measure(gpa, io, out, options, Encode, &enc, try arena.print("png/encode/{t}/{t}", .{ mode, kind }));
        }
        for ([_]bool{ false, true }) |progressive| for (std.enums.values(aperture.jpeg.Subsampling)) |sampling| {
            var jpeg: Io.Writer.Allocating = .init(arena);
            try aperture.jpeg.encode(arena, &jpeg.writer, image.view(), .{ .subsampling = sampling, .progressive = progressive });
            var jd: Decode = .{ .gpa = gpa, .io = io, .file = jpeg.written(), .rows = false };
            try measure(gpa, io, out, options, Decode, &jd, try arena.print("jpeg/decode/{s}/{t}/{t}", .{ if (progressive) "progressive" else "baseline", sampling, kind }));
        };
        for ([_]aperture.PixelFormat{ .rgb8, .gray8, .bgra8 }) |from| {
            var stored = try inFormat(arena, image.view(), from);
            var cv: Convert = .{ .gpa = gpa, .image = stored.view() };
            try measure(gpa, io, out, options, Convert, &cv, try arena.print("convert/{t}/{t}", .{ from, kind }));
        }
        for ([_]aperture.ResizeFilter{ .triangle, .catmull_rom, .lanczos3 }) |f| {
            var rs: Resize = .{ .gpa = gpa, .image = image.view(), .filter = f };
            try measure(gpa, io, out, options, Resize, &rs, try arena.print("resize/{t}/{t}", .{ f, kind }));
        }
        var q: Quantize = .{ .gpa = gpa, .image = image.view() };
        try measure(gpa, io, out, options, Quantize, &q, try arena.print("quantize/256/{t}", .{kind}));
    }
    try out.flush();
}
