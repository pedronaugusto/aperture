//! aperture's usage: write an image as a PNG and read it back.

const std = @import("std");
const aperture = @import("aperture");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    // --- README:encode ---
    // A 4x2 RGBA image, each pixel its own colour.
    var pixels: [4 * 2 * 4]u8 = undefined;
    for (&pixels, 0..) |*b, i| b.* = @truncate(i * 9);
    const view: aperture.View = .{
        .width = .literal(4),
        .height = .literal(2),
        .format = .rgba8,
        .stride = .fromRaw(4 * 4),
        .pixels = &pixels,
    };
    var file: std.Io.Writer.Allocating = .init(gpa);
    defer file.deinit();
    try aperture.png.encode(gpa, &file.writer, view, .{});
    // --- README:encode ---

    // --- README:decode ---
    var reader: std.Io.Reader = .fixed(file.written());
    var image = try aperture.decode(gpa, io, &reader, .rgba8, .{});
    defer image.deinit();
    if (!std.mem.eql(u8, image.pixels, &pixels)) return error.RoundTrip;
    // --- README:decode ---

    // What the file says of itself, before any pixel.
    // --- README:header ---
    var header: std.Io.Reader = .fixed(file.written());
    var decoder: aperture.png.Decoder = try .init(gpa, &header, .{});
    defer decoder.deinit();
    const info = decoder.info();
    const printed = if (info.density) |density| density.in(.inch) else null;
    // --- README:header ---
    if (printed != null or info.orientation != .normal) return error.RoundTrip;

    // Written again as a JPEG, with its own profile and density.
    // --- README:profile ---
    try aperture.jpeg.encode(gpa, &file.writer, image.view(), .{ .icc = info.icc, .density = info.density, .exif = info.exif });
    // --- README:profile ---

    // Two pictures as an animation, a tenth of a second each, for ever.
    var animation: std.Io.Writer.Allocating = .init(gpa);
    defer animation.deinit();
    @memset(&pixels, 255);
    // --- README:animation ---
    var gif: aperture.gif.Encoder = try .init(gpa, &animation.writer, .{ .width = view.width, .height = view.height }, .{});
    defer gif.deinit();
    for ([_]aperture.View{ image.view(), view }) |picture| try gif.addFrame(picture, .{ .num = 1, .den = 10 });
    try gif.finish();
    // --- README:animation ---

    // One pixel of light, of 3, 1 and a half, as a Radiance HDR has it.
    reader = .fixed("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 1\n\xc0\x40\x20\x82");
    // --- README:light ---
    var light = try aperture.decodeFloat(gpa, io, &reader, .rgba16f, .{});
    defer light.deinit();
    // One stop darker, half the light, into bytes of the caller's.
    const width = light.width.raw();
    const shown = try gpa.alloc(u8, width * light.height.raw() * 4);
    defer gpa.free(shown);
    try aperture.render(.{ .width = light.width, .height = light.height, .format = .rgba8, .stride = .fromRaw(width * 4), .pixels = shown }, light.view(), .{ .exposure = -1 });
    // --- README:light ---
    if (!std.mem.eql(u8, shown, &.{ 255, 188, 137, 255 })) return error.RoundTrip;

    // What the PNG written first says of itself.
    reader = .fixed(file.written());
    // --- README:header ---
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const about = try aperture.info(arena.allocator(), &reader, .{});
    if (about.width.raw() > 4096 or about.frames != null) return error.NotWanted;
    // --- README:header ---

    // In a plain format, straight to the writer.
    // --- README:plain ---
    try aperture.qoi.encode(&file.writer, image.view(), .{});
    // --- README:plain ---

    // A TGA is read by name.
    var textures: std.Io.Writer.Allocating = .init(gpa);
    defer textures.deinit();
    try aperture.tga.encode(&textures.writer, image.view(), .{});
    reader = .fixed(textures.written());
    // --- README:named ---
    var texture = try aperture.decode(gpa, io, &reader, .bgra8, .{ .format = .tga });
    defer texture.deinit();
    // --- README:named ---

    // A part of the image, written alone.
    // --- README:part ---
    const part = try image.view().crop(.{ .x = 1, .y = 0, .width = 2, .height = 2 });
    try aperture.png.encode(gpa, &file.writer, part, .{});
    // --- README:part ---

    // A JPEG turned without loss.
    var photo: std.Io.Writer.Allocating = .init(gpa);
    defer photo.deinit();
    try aperture.jpeg.encode(gpa, &photo.writer, .{ .width = .literal(16), .height = .literal(16), .format = .gray8, .stride = .fromRaw(16), .pixels = &@as([256]u8, @splat(90)) }, .{});
    // --- README:turned ---
    var turned: std.Io.Writer.Allocating = .init(gpa);
    defer turned.deinit();
    reader = .fixed(photo.written());
    _ = try aperture.jpeg.transform(gpa, io, &reader, &turned.writer, .{ .turn = .rotate_90 });
    // --- README:turned ---

    // Both as the pages of one file.
    // --- README:pages ---
    var scans: std.Io.Writer.Allocating = .init(gpa);
    defer scans.deinit();
    var writer: aperture.tiff.Encoder = .init(gpa, &scans.writer);
    defer writer.deinit();
    for ([_]aperture.View{ view, part }) |page| try writer.addPage(page, .{ .compression = .lzw });
    try writer.finish();
    reader = .fixed(scans.written());
    var document: aperture.tiff.Decoder = try .init(gpa, &reader, .{});
    defer document.deinit();
    for (0..document.pages) |i| {
        var page = try document.decodePage(io, i, .rgba8);
        defer page.deinit();
    }
    // --- README:pages ---

    // Both as an icon, and the small one of it.
    // --- README:icon ---
    var icons: std.Io.Writer.Allocating = .init(gpa);
    defer icons.deinit();
    try aperture.ico.encode(gpa, &icons.writer, &.{ view, part });
    reader = .fixed(icons.written());
    var icon: aperture.ico.Decoder = try .init(gpa, &reader, .{});
    defer icon.deinit();
    for (icon.pictures, 0..) |picture, i| {
        if (!picture.width.eql(.literal(2))) continue;
        var small = try icon.decodePicture(io, i, .bgra8_premultiplied);
        defer small.deinit();
    }
    // --- README:icon ---
}
