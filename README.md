# aperture

aperture: image codecs for Zig: PNG, APNG, JPEG, GIF, WebP, BMP, ICO, TGA, QOI, PNM, TIFF, Radiance HDR
and OpenEXR both ways, pixel conversion, scaling and palette quantization.
Every decoder reads from a std.Io.Reader, the header before any pixel, and holds every allocation
and every unit of work to limits charged before they are spent, so an untrusted image can't buy unbounded
memory or time. Built on warp (zlib and LZW) and aegis.

PNG goes both ways (every colour type and bit depth, Adam7 read, palette and tRNS, 16-bit samples,
the ICC profile, EXIF, XMP and texts handed on), whole or row by row, an animation frame by frame, and
PngSuite decodes to Wuffs's pixels bit for bit. GIF decodes every frame composited, with its disposal,
transparency, delay and loop count, frame for frame as Wuffs composites Wuffs's test GIFs, and is
written as a still image or an animation, each frame only what changed.
JPEG decodes baseline, extended and progressive files (gray, YCbCr, RGB, CMYK, YCCK, restart
intervals) to libjpeg-turbo's samples bit for bit, whole or at a half, a quarter or an eighth,
and is turned, mirrored and cut without loss as jpegtran does it. WebP decodes lossless and lossy images (with
their alpha) to libwebp's pixels bit for bit, and its animations frame for frame as
WebPAnimDecoder composites them, and is written as an image or an animation, without loss or at a
quality. JPEG encodes gray, or colour at 4:4:4, 4:2:2, 4:4:0, 4:2:0 or 4:1:1, at any quality, with the
standard Huffman tables, optimized ones or progressive scans, and restart markers where asked, to
libjpeg-turbo's files byte for byte.

The plain formats go both ways, their encoders allocating nothing: QOI, chunk for chunk as its
specification's own encoder writes it; Netpbm's PBM, PGM, PPM and PAM, with samples of any
maximum read; TGA, colour-mapped, true-colour or gray, run-length coded or not; and BMP, of any
of its headers and depths, with bit masks and run-length coding read. ICO lists its pictures and
decodes any of them, PNG or bitmap with its mask, and is written of as many as are given.

TIFF gives any of its pages to the pixels libtiff reads: strips or tiles, in either byte order, past
4 GiB too, gray, RGB, palettes and CMYK of 1 to 16 bits, floats of 16 to 64, with alpha, stored or by
PackBits, LZW, Deflate, JPEG or the facsimile codings. It is written of as many pages as are given,
stored or by the first three.

Radiance HDR and OpenEXR are read as what they hold, light in 16 or 32-bit floats, or as a screen shows
it: OpenEXR by scan lines or tiles, in every one of its compressions, any of its parts and layers, to
the bits OpenEXR's own library gives, but for the rounding of DWAA's and DWAB's cosines. Both are
written too, OpenEXR as scan lines of 16 or 32-bit floats, uncompressed or by ZIP.

## Install

Requires Zig 0.17.1. Fetch with
`zig fetch --save "git+https://github.com/pedronaugusto/aperture#v0.4.0"`, then obtain the
`aperture` module through `b.dependency` and add it to your executable's imports. It depends on
[aegis](https://github.com/pedronaugusto/aegis) and [warp](https://github.com/pedronaugusto/warp),
which the fetch brings with it.

## Stability

aperture is 0.x and tracks Zig 0.17.x; 0.1.0 is its first release. A breaking change comes
only in a minor release (0.1 to 0.2), with a CHANGELOG entry saying what changed and what to
write instead; a patch release never breaks.

## Usage

Write an image as a PNG:

<!-- BEGIN GENERATED zig build docs -- encode -->
```zig
const aperture = @import("aperture");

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
```
<!-- END GENERATED -->

Read it back, converted to the pixel format asked for:

<!-- BEGIN GENERATED zig build docs -- decode -->
```zig
const aperture = @import("aperture");

var reader: std.Io.Reader = .fixed(file.written());
var image = try aperture.decode(gpa, io, &reader, .rgba8, .{});
defer image.deinit();
if (!std.mem.eql(u8, image.pixels, &pixels)) return error.RoundTrip;
```
<!-- END GENERATED -->

Ask what it is first, of any format: its size, how it is to be turned, its frames, its profile. No pixel is read,
and a file's reader seeks past those that stand before what is asked for:

<!-- BEGIN GENERATED zig build docs -- info -->
```zig
var arena: std.heap.ArenaAllocator = .init(gpa);
defer arena.deinit();
const about = try aperture.info(arena.allocator(), &reader, .{});
if (about.width.raw() > 4096 or about.frames != null) return error.NotWanted;
```
<!-- END GENERATED -->

Take a part of it, a view of the same pixels that every call here takes as it takes a whole image:

<!-- BEGIN GENERATED zig build docs -- part -->
```zig
const part = try image.view().crop(.{ .x = 1, .y = 0, .width = 2, .height = 2 });
try aperture.png.encode(gpa, &file.writer, part, .{});
```
<!-- END GENERATED -->

A JPEG is turned, mirrored or cut without decoding its pixels, so nothing of it is lost: the way its EXIF
block says it is seen, then as asked.

<!-- BEGIN GENERATED zig build docs -- turned -->
```zig
var turned: std.Io.Writer.Allocating = .init(gpa);
defer turned.deinit();
reader = .fixed(photo.written());
_ = try aperture.jpeg.transform(gpa, io, &reader, &turned.writer, .{ .turn = .rotate_90 });
```
<!-- END GENERATED -->

Write one in a plain format, straight to the writer:

<!-- BEGIN GENERATED zig build docs -- plain -->
```zig
try aperture.qoi.encode(&file.writer, image.view(), .{});
```
<!-- END GENERATED -->

`decode` tells a format by a file's first bytes, which say nothing of a TGA. Name it, where the
file's own name does:

<!-- BEGIN GENERATED zig build docs -- named -->
```zig
var texture = try aperture.decode(gpa, io, &reader, .bgra8, .{ .format = .tga });
defer texture.deinit();
```
<!-- END GENERATED -->

An icon holds several pictures. `decode` gives the largest, and its own decoder any:

<!-- BEGIN GENERATED zig build docs -- icon -->
```zig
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
```
<!-- END GENERATED -->

Pages of a TIFF, written and read:

<!-- BEGIN GENERATED zig build docs -- pages -->
```zig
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
```
<!-- END GENERATED -->

A Radiance HDR, an OpenEXR or a TIFF of floats holds light, with no greatest value. `decode` shows it as a screen
would; `decodeFloat` gives the light itself, four floats a pixel as a GPU's texture takes them, and
`render` shows it at any exposure:

<!-- BEGIN GENERATED zig build docs -- light -->
```zig
var light = try aperture.decodeFloat(gpa, io, &reader, .rgba16f, .{});
defer light.deinit();
// One stop darker, half the light, into bytes of the caller's.
const width = light.width.raw();
const shown = try gpa.alloc(u8, width * light.height.raw() * 4);
defer gpa.free(shown);
try aperture.render(.{ .width = light.width, .height = light.height, .format = .rgba8, .stride = .fromRaw(width * 4), .pixels = shown }, light.view(), .{ .exposure = -1 });
```
<!-- END GENERATED -->

Write an animation, a whole picture for each frame:

<!-- BEGIN GENERATED zig build docs -- animation -->
```zig
var gif: aperture.gif.Encoder = try .init(gpa, &animation.writer, .{ .width = view.width, .height = view.height }, .{});
defer gif.deinit();
for ([_]aperture.View{ image.view(), view }) |picture| try gif.addFrame(picture, .{ .num = 1, .den = 10 });
try gif.finish();
```
<!-- END GENERATED -->

Read what a file says of itself without decoding a pixel: its size, how it is to be turned, its
density, its colour, its EXIF block, its XMP packet and a PNG's texts.

<!-- BEGIN GENERATED zig build docs -- header -->
```zig
var header: std.Io.Reader = .fixed(file.written());
var decoder: aperture.png.Decoder = try .init(gpa, &header, .{});
defer decoder.deinit();
const info = decoder.info();
const printed = if (info.density) |density| density.in(.inch) else null;
```
<!-- END GENERATED -->

Write a picture again with its own profile, density and EXIF block. A profile is for the pixels it came
with: one for another colour space than theirs is `UnsupportedProfile`. Where `orient` turned the pixels,
`setOrientation` on the block first keeps a viewer from turning them again.

<!-- BEGIN GENERATED zig build docs -- profile -->
```zig
try aperture.jpeg.encode(gpa, &file.writer, image.view(), .{ .icc = info.icc, .density = info.density, .exif = info.exif });
```
<!-- END GENERATED -->

## Design

A decoder reads the header first (`Decoder.init`, then `info`): the dimensions, the native
pixel format (the one that holds every sample without loss, but for a CMYK JPEG's, read as RGB)
and the ICC profile, before any pixel. PNG also gives its rows as they are asked for, holding a
window and a few rows; a WebP's file is read whole first. `Limits` bounds the pixels of a frame,
the work across frames, the frames, a JPEG's scans, every allocation together, and the metadata
read; each is charged before it is spent, so an image that asks for more is `TooLarge` before its
pixels are allocated. A file refused has its reason and offset in `Diagnostic`.

Pixel formats lay channels out in the order named, 8-bit samples a byte each and 16-bit
samples little-endian; `bgra8` and `bgra8_premultiplied` are what most windows' surfaces take.
Conversion widens 8-bit samples exactly (×257), narrows 16-bit ones to nearest, turns colour to
gray by BT.601 luma, and premultiplies alpha both ways with rounding. aperture assumes sRGB, and
hands the ICC profile and what else a file says of its colours to the caller.

## Scope

- It opens no file: a decoder reads from a `std.Io.Reader`, an encoder writes to a `std.Io.Writer`.
- It transforms no colours by a profile: samples are taken as sRGB, and the ICC profile and what else a file
  says of its colours are handed to the caller.
- It writes no APNG, and an animation as GIF or WebP.
- It reads no JPEG of 12 bits a sample, without loss or by arithmetic codes.
- Of OpenEXR it reads the first level of a tiled picture, and no deep samples.
- It has no TIFF, AVIF, HEIF or JPEG XL, and draws no vector format.

## Built with

- [Zig](https://ziglang.org) 0.17.1 and its standard library.
- [warp](https://github.com/pedronaugusto/warp): zlib both ways, CRC-32, and GIF's and TIFF's LZW.
- [aegis](https://github.com/pedronaugusto/aegis): ranged dimensions, units, budgets and
  contracts.
- [bay](https://github.com/pedronaugusto/bay) runs aperture's development;
  [preflight](https://github.com/pedronaugusto/preflight) and
  [shakedown](https://github.com/pedronaugusto/shakedown) are dev dependencies a project that
  depends on aperture never sees.

## Testing

Development runs through bay. `bay test` runs the suite and the README's examples: every decoder against
pictures and reference pixels in [testdata/](testdata/), every encoder by what the decoders read back, files cut
short and damaged, limits, and allocations and reads that fail. Properties are shakedown `check` runs of seeded
cases; `SHAKEDOWN_CASES` and `SHAKEDOWN_SEED` select a larger or a repeated run.

[CI](.github/workflows/ci.yml) has three tiers. The ci tier, on every landing, runs the source checks, the
documented snippets and the Debug suite on Linux, macOS and Windows. The release tier, which a tag requires,
adds the optimised suites, the suite under a checking allocator, the cross compiles and the Windows and macOS links.
The nightly tier adds arm64 Linux and Windows, musl, riscv64 Linux under QEMU and FreeBSD under KVM, the suite
under ThreadSanitizer, the properties under Zig's fuzzer, and coverage.

## Credits

This software is based in part on the work of the Independent JPEG Group. aperture's JPEG
decoder and encoder follow the arithmetic of the IJG's libjpeg, as libjpeg-turbo carries it, so
that their samples and files are libjpeg-turbo's; [LICENSES/IJG.md](LICENSES/IJG.md) names what follows it and holds
the IJG's terms.

OpenEXR's PIZ, B44, DWAA and DWAB are described only in the source of
[OpenEXR](https://openexr.com), which aperture's code for them follows;
[LICENSES/OpenEXR.md](LICENSES/OpenEXR.md) names it and holds OpenEXR's terms.

## Licence

MIT, the IJG's terms for what [LICENSES/IJG.md](LICENSES/IJG.md) names, and the 3-clause BSD licence for
what [LICENSES/OpenEXR.md](LICENSES/OpenEXR.md) names (MIT AND IJG AND BSD-3-Clause).
