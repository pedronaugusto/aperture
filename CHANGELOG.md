# Changelog

All notable changes to aperture are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [0.5.0] - 2026-12-31

### Breaking

- `aperture.Format`, which is `Info.Format`, has the member `tiff`, and `Diagnostic.Reason` six for it, from
  `tiff_directory` to `tiff_block`: a `switch` over either that names every member names these too.
- `jpeg.Subsampling` has three members more: a `switch` over it that names every member names these too.
- `png.Encoder.mode` is gone: a `png.Encoder` keeps the `filter` its options come to.

### Added

- `tiff`: TIFF read, any page, in strips or tiles, of 1 to 16 bits or floats, by PackBits, LZW, Deflate, JPEG or the
  facsimile codings, BigTIFF too; and written, of any number of pages, whole numbers or floats. `detect` and `decode`
  know it.
- `info`: what the header of a file of any format says, with no pixel read; `webp.info`, `ico.info` and `tiff.info` are
  the same of one format.
- `jpeg.transform`: a JPEG turned, mirrored or cut without loss, upright by its EXIF block, its metadata kept.
- `jpeg.DecodeOptions.scale`: a JPEG decoded at a half, a quarter or an eighth of its size, in less memory and time.
- JPEG written at 4:2:2, 4:4:0 and 4:1:1 too (`jpeg.Subsampling`), and with restart markers (`restart`).
- `png.AnimationEncoder`: APNG written, a whole picture at a time, each frame only what changed.
- `png.EncodeOptions` takes a `level`, 0 to 12, and a `filter`, one for every row or the least of each.

### Changed

- A PNG of indices, or of gray in fewer than 8 bits, is written without filters, which makes it smaller.
- Developed on preflight 0.28.0.

## [0.4.0] - 2026-12-31

### Breaking

- `aperture.Format`, which is `Info.Format`, has two members more, `hdr` and `exr`, and `Diagnostic.Reason` those of
  the two formats: a `switch` over either that names every member names these too.
- `png.encode` and `png.Encoder.init` can fail with three errors more (`png.EncodeError`), `UnsupportedExif`,
  `UnsupportedXmp` and `UnsupportedText`, and `jpeg.encode` with the first two (`jpeg.EncodeError`): a `switch` over
  either that names every member names these too.

### Added

- `hdr`: Radiance HDR read, all three codings of its rows, and written. `detect` and `decode` know it.
- `exr`: OpenEXR read, by scan lines or tiles, in every compression, any of its parts and layers, and
  written, as scan lines of 16 or 32-bit floats, uncompressed or by ZIP. `detect` and `decode` know it.
- `LICENSES/OpenEXR.md`: what of OpenEXR's decoding follows OpenEXR's own source is under its terms, so the package's
  licence is MIT AND IJG AND BSD-3-Clause.
- `FloatImage`, a picture of light in 16 or 32-bit floats, `decodeFloat`, which gives any file as one, and `render`, which
  shows one on a screen at the exposure asked for. `Info.float` says that a file is one.
- `gif.encode` and `gif.Encoder`: GIF written, a still image or an animation given a whole picture at a time, each frame
  only what changed.
- `webp.encode` and `webp.Encoder`: WebP written, a still image or an animation given a whole picture at a time,
  without loss or at a `quality`, in three modes from fast to small.
- EXIF and XMP written into a PNG, a JPEG or a WebP (`exif` and `xmp` of their encode options), and texts into a PNG
  (`text`). `setOrientation` sets an EXIF block's orientation.
- `Info.xmp`, a JPEG's, a PNG's or a WebP's XMP packet, and `Info.text`, a PNG's texts in UTF-8. `png.Decoder.readRest`
  reads those stored after the pixels.
- `QuantizeOptions.alpha`: `.opaque_or_clear` for a palette whose entries are each opaque or clear.

### Changed

- JPEG decoding transforms, upsamples and converts by vectors, to the same samples, and takes less memory: a file of one
  scan keeps no coefficients, and `decode` makes no second copy of the image.
- `convert` and every decoder turn a row from one 8-bit format to another by vectors where no sample is computed, as
  RGB to RGBA is. Between RGBA and BGRA, both premultiplied, a colour past its alpha is kept.
- Developed on preflight 0.27.3.

## [0.3.0] - 2026-12-29

### Breaking

- `aperture.Format`, which is `Info.Format`, and `Diagnostic.Reason` have members more, for the formats added: a `switch`
  over either that names every member names these too.
- `aperture.PixelFormat`, which is `Image.PixelFormat`, has two members more, `bgra8` and `bgra8_premultiplied`: a `switch`
  over it that names every member names these too.
- `png.EncodeError` and `jpeg.EncodeError` have two members more, `UnsupportedProfile` and `UnsupportedDensity`, which
  `png.encode`, `png.Encoder.init` and `jpeg.encode` give: a `switch` over either that names every member names these
  too. `png.Encoder.writeRows` and `png.Encoder.finish` cannot fail with them: the first returns `png.EncodeRowsError`,
  the second `png.Encoder.FinishError`.
- `png.Decoder.orientation` and `jpeg.Decoder.orientation` are gone: read `png.Decoder.info().orientation` and
  `jpeg.Decoder.info().orientation`, which give the same.

### Added

- `ico`: ICO read, its pictures listed and any of them decoded, PNG or bitmap with a mask, and written, each picture a
  PNG. `detect` knows it, and `decode` gives its largest picture. `Limits.frames` holds how many a file may have.
- `bmp`: BMP read, of every header from OS/2's to V5's, 1 to 32 bits a pixel, any bit masks and both run-length codings,
  and written, with alpha where the image has it. `detect` and `decode` know it.
- `tga`: TGA read, colour-mapped, true-colour and gray, run-length coded or not and from any corner, and written.
  `tga.signed` tells a whole file of version 2 by its end. `DecodeOptions.format` names a file's format to `decode`, the
  one way it reads a TGA: `detect` never claims one, as nothing at its start tells it.
- `pnm`: PBM, PGM, PPM and PAM (P1 to P7) read, and written as the plainest that holds the image, 16-bit samples whole.
  `detect` and `decode` know them.
- `qoi`: QOI read and written, allocating nothing but the image. `detect` and `decode` know it.
- `View.hasAlpha`: whether a pixel may be other than opaque, by the format or by the palette.
- `png.EncodeOptions` and `jpeg.EncodeOptions` take `icc` and `density`, as `Info` gives them: an ICC profile and the
  pixels to a length, written into the file. A profile that is not whole, or not for the pixels' colour space, is
  refused, as is a density the format has no field for.
- `Info.density`, `Info.exif` and `Info.colour`: a PNG's, a JPEG's or a WebP's pixels to an inch, a centimetre or a metre
  (`Density`), its EXIF block, and what a PNG's chunks say of its samples (cICP, sRGB, gAMA and cHRM), handed on and
  applied to nothing. `Density.in` gives a density in another unit.
- `PixelFormat.bgra8` and `bgra8_premultiplied`, blue first, as most windows' surfaces take their pixels: decoded to,
  converted, scaled and encoded from as any other. `PixelFormat.hasColour` tells colour from gray.
- `View.crop` and `Mutable.crop`: the part of an image in a rectangle (`Rect`), borrowed from the same pixels. A rectangle
  that is empty or reaches past the image is `OutOfBounds`.

### Changed

- PNG and JPEG: where a file has several EXIF blocks, `Info.orientation` is the first's, as a WebP's is; it was the last's.
- Pins aegis 0.7.0 and warp 0.8.0.

## [0.2.2] - 2026-12-27

### Changed

- Every name a module exports has a doc comment.
- Pins warp 0.7.0.

## [0.2.1] - 2026-12-26

### Fixed

- aperture compiles for 32-bit targets, where the GIF decoder stopped at a type error.
- On a 32-bit target, an animation's canvas, a PNG's rows or a JPEG's coefficients that take more bytes than a `usize`
  holds are refused with `TooLarge`, as any image past `Limits.memory` is.

## [0.2.0] - 2026-12-25

### Breaking

- `png.Encoder.finish` returns the PNG's length as `aegis.units.Bytes(u64)`, where it returned an `aegis.own.MustUse` of
  it: write `const length = try encoder.finish();` for the `take`, and `_ = try encoder.finish();` for the `acknowledge`.
- `Frames.draw` takes an `Io` before the frame's rectangle, checks it for a cancel once per band of the frame's rows, and
  returns `Io.Cancelable!void`: write `try frames.draw(io, rect, ...)` for `frames.draw(rect, ...)`.
- `jpeg.Decoder.icc` is `?[]const u8`, where it was `?[]u8`: the profile is the decoder's, read through it or
  `info().icc` until `deinit`. Copy it (`gpa.dupe(u8, icc)`) to change it.

### Changed

- Pins aegis 0.6.0 and warp 0.6.0.
- PNG: an ICC profile is inflated once, whatever it inflates to, where one past four times its compressed size was
  inflated again into each larger buffer.

### Fixed

- JPEG: what `jpeg.Decoder.info` gives (the ICC profile, orientation, colour model) is settled by the segments before the
  first scan, as libjpeg settles it. Application segments after a scan are skipped, so the profile slice holds until `deinit`.
- JPEG: an ICC profile is given only when its chunks come each once, in order, all naming the same count, as its format
  has them; any other is dropped. Joining them takes time and memory in proportion to the profile, charged to
  `Limits.memory`.
- JPEG: `Limits.scans` holds sequential files as it holds progressive ones: a file of more scans is `TooLarge` before the
  first scan past it is read.
- JPEG: `jpeg.Decoder.samples` and `decode` called again after an error, a cancel included, give that error again.
- JPEG: `jpeg.encode` refuses a side past 65500 pixels as `TooLarge`, as libjpeg does: a side it writes is one
  `jpeg.Decoder` reads.
- JPEG: `jpeg.optimalTable` gives null, and `jpeg.encode` `TooLarge`, for every image of so many symbols that libjpeg's
  merging stops short of one table; some were given a table no decoder takes.
- WebP: an animation whose RIFF chunk ends inside its VP8X chunk is refused as `Invalid`.
- WebP: `Info.orientation` of a still image is read from the file's first EXIF chunk wherever it stands, after the image
  too, where the container's order puts it.
- WebP: `webp.Decoder.decode` gives the image (an animation's first frame) on every call, after `nextFrame` has read the
  last frame and after an error too, an animation's with the whole of `Limits.work`. `nextFrame` after an error, a cancel
  included, gives that error again. What a still image is decoded through is given back to `Limits.memory`.
- The image `decode` gives (of every format's `Decoder`) is held to `Limits.memory` while it is made and
  given back once it is the caller's, so a decoder's later calls have the memory its first had. Each was
  charged for the decoder's life, and enough calls ended in `TooLarge`.
- GIF: a frame larger than the canvas is held to `Limits.pixels` and charged to `Limits.work` by its own pixels, all of
  which are decoded, before any of them is read.
- GIF: `gif.Decoder.nextFrame` after an error, a cancel included, gives that error again.
  `gif.Decoder.decode` after the last frame gives the canvas as that frame left it.
- PNG: what an APNG frame is decoded through is given back to `Limits.memory` once the frame is composited, so an
  animation of any length decodes within the memory its canvas and one frame need.
- PNG: `png.Decoder.readRows` canceled between bands of rows returns the rows before the cancel, re-armed for the next
  call, and the call after goes on from there. After an error in the pixel data, a cancel in it included, `decode`,
  `readRows` and `nextFrame` give that error again. Pixels are read once: `decode` after them is `Truncated`.
- PNG: `png.Decoder.readRows` gives each call's rows in the format that call names, of an interlaced image too, whose rows
  were copied in the first call's format whatever a later one named.
- PNG: an APNG whose input ends between chunks before the frames acTL declares, without IEND, is `Truncated`.
- PNG: a frame's delay (`Frames.Delay`) never has a denominator of 0: an APNG's of 0 is given as the 100 it stands for,
  and a still image's as 0/100.
- PNG: a tRNS colour key is read by its samples' low bits, as many as the image's bit depth, as PNG has it: a key with
  higher bits set makes its colour transparent.
- PNG: `png.encode` with `reduce` writes an `indexed8` image at a bit depth that holds every index its pixels have, those
  past its palette too, so each comes back as it was.
- PNG: `nextFrame` checks for a cancel once per band of an APNG frame's rows as it draws them, and of the
  canvas's rows as it writes them out, as GIF's and WebP's do.

## [0.1.2] - 2026-12-20

### Changed

- Pins warp 0.5.2 and aegis 0.5.1.
- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- Development on preflight 0.21.1, the workflow generated for it. ci/workflow.json gives the Linux release legs' measured seconds (`legs_seconds`, from the latest nightly) in place of `release_legs`, which preflight 0.21 refuses; each tier folds the legs into the fewest jobs they fit.

## [0.1.1] - 2026-12-18

### Changed

- Pins warp 0.5.1, on aegis 0.5.0 with its lzma window's fix, so a program on aperture and its dependents links one warp.
- Development on preflight 26bfa62 and shakedown 0.8.0: `ci/workflow.json` drops `cross_jobs`, as the release tier deals its cross checks itself, and the consumer check takes its packages from the manifest.
- Requires Zig 0.17.1 (`minimum_zig_version`), the family's Zig.

## [0.1.0] - 2026-11-27

### Added

- PNG decoding (`png.Decoder`, `decode`): every colour type and bit depth, Adam7, palette and
  tRNS, 16-bit samples, the ICC profile inflated within `Limits.metadata`; each chunk's CRC and
  the pixel data's Adler-32 checked; every refusal named in `Diagnostic`.
- Row-by-row PNG decoding (`png.Decoder.readRows`): an image without interlacing is inflated
  as its rows are asked for, the decoder holding its 32 KiB window, a row and the row before
  it; an interlaced one is decoded whole first, as Adam7 needs.
- APNG frames (`png.Decoder.nextFrame`): each frame composited onto the canvas (`Frames`:
  disposal none, background or previous; blending source or over), with its rectangle and
  delay; acTL's frame count bounded by `Limits.frames`, each frame's pixels charged to
  `Limits.work` before it is decoded, sequence numbers checked. A still PNG is one frame.
- GIF decoding (`gif.Decoder`, `decode`): GIF87a and GIF89a, every frame composited onto the
  canvas (`Frames`) through warp's LZW, with its rectangle, delay and disposal (none,
  background, previous); the transparent index drawn over the canvas, local and global
  palettes, interlacing, the loop count (`Decoder.loops`); the canvas grown to hold the first
  frame and later frames clipped to it; pixel data short of a frame, past it, or holding a bad
  code refused, as Wuffs refuses them; each frame charged to `Limits.work` and
  `Limits.frames`.
- JPEG decoding (`jpeg.Decoder`, `decode`): baseline, extended and progressive Huffman-coded
  8-bit JPEG; gray, YCbCr, RGB, CMYK and YCCK (CMYK and YCCK converted to RGB by `decode`, the
  component samples as libjpeg-turbo gives them from `Decoder.samples`); every sampling of
  whole ratios, restart intervals; the islow IDCT, block smoothing (a progressive file whose
  later scans are missing has its coefficients not yet sent estimated from neighbouring DC
  values), fancy upsampling and colour conversion of libjpeg-turbo, bit for bit; `Info.colour_model` names the stored colour model before any
  pixel. Arithmetic coding, 12-bit samples and lossless or hierarchical coding are refused as
  `Unsupported` by name; where libjpeg-turbo recovers from corrupt data with a warning,
  aperture refuses. Coefficients charged to `Limits.memory`, progressive scans to
  `Limits.scans`.
- WebP decoding (`webp.Decoder`, `decode`): the RIFF container as libwebp
  reads it (VP8X and the chunks before the image, a bare VP8 or VP8L bitstream, the ICC
  profile and EXIF orientation in `Info`), to libwebp 1.6.0's pixels bit for bit as dwebp
  gives them, and its refusals. Lossless (VP8L): the predictor, cross-colour,
  subtract-green and colour-indexing transforms, the colour cache, meta prefix codes and
  LZ77 copies; refused: a transform twice, a prefix code over-full or incomplete, a copy
  outside the image, data read past its end. Lossy (VP8): a key frame's segments,
  quantizers and coefficient tokens in up to eight partitions, the 16x16, 4x4 and chroma
  predictions, the inverse transforms, the simple and normal loop filters, then fancy
  upsampling to RGB; refused where libwebp's partition readers run out, as libwebp reads on
  a 64-bit machine. Its ALPH chunk's alpha: raw or VP8L-coded (a stream libwebp decodes a byte
  a pixel may end in its last pixel, read as libwebp reads past its data), unfiltered
  horizontally, vertically or by gradient. Animations (`webp.Decoder.nextFrame`, the loop
  count and frame count in `Info`, ANIM's colour from `background`): the chunks as libwebp's
  demuxer reads them (ANMF frames, each with its ALPH and image chunks, its size its
  bitstream's; refused: an image outside ANMF, ANMF before ANIM, a frame without its image,
  with ALPH after it or before VP8L, running past its ANMF or past the canvas, bytes left in
  the RIFF chunk, VP8X flags libwebp does not define, no frame), each frame composited onto
  the canvas (`Frames`) as WebPAnimDecoder composites it: its key frames from a clear canvas,
  its blending in 8 bits with its arithmetic where the last frame's disposal did not clear
  the canvas; a frame whose data libwebp refuses refused at that frame. The frame count is
  bounded by `Limits.frames`, each frame charged to `Limits.work`, and each frame decoded
  within what remains of `Limits.memory`. The file is read whole, charged to `Limits.memory`.
- JPEG encoding (`jpeg.encode`, `jpeg.EncodeOptions`): gray, or YCbCr at 4:4:4 or 4:2:0
  (`jpeg.Subsampling`), at quality 1 to 100 with the standard tables scaled as
  jpeg_set_quality scales them; the standard Huffman tables, optimized ones
  (`EncodeOptions.optimize`, the default) or progressive scans as jpeg_simple_progression
  orders them (`EncodeOptions.progressive`), to libjpeg-turbo 3.2.1's files byte for byte:
  its JFIF header, islow forward DCT, quantization by reciprocals, colour conversion,
  downsampling and padding blocks. Any pixel format is encoded from its 8-bit colour.
  `jpeg.optimalTable` is jpeg_gen_optimal_table's table of symbol counts (codes past 16 bits
  cut as it cuts them); counts past what it can merge refused as `TooLarge`.
- `Frames.Delay`'s numerator is 32 bits (a WebP frame's delay is up to 2^24 - 1
  milliseconds); `Frames.clear` clears the whole canvas.
- PNG encoding (`png.encode`): each row's filter chosen by the least sum of absolute
  differences, the smallest lossless colour type by default (no alpha, gray at 1 to 16 bits,
  a palette for at most 256 colours, 8 bits for widened 16-bit samples), warp's zlib in three
  modes.
- Row-by-row PNG encoding (`png.Encoder`: `init`, `writeRows`, `finish`), for an image that
  never exists whole: the format's own colour type, warp's streaming deflate, IDAT chunks of
  at most 64 KiB; `finish` refuses missing rows and returns the PNG's length as
  `aegis.own.MustUse`.
- Scaling (`resize`): separable resampling with nearest, box, triangle, Catmull-Rom, Mitchell
  and Lanczos-3 filters, in premultiplied alpha, in linear light on request, edges clamped.
- Palette quantization (`quantize`): at most 2 to 256 colours, cut from the histogram by
  median cut and refined by k-means, distances taken premultiplied; Floyd-Steinberg
  dithering on request. An image of no more colours than asked for keeps each exactly, every
  pixel its own colour's entry (clear colours that differ only in what they hide included).
- Conversion options (`convert`): sRGB decoded to linear light or encoded from it, and
  compositing onto an opaque background; `orient` applies an EXIF orientation, which PNG's
  eXIf chunk gives `Info.orientation`.
- Pixel formats (`PixelFormat`), images owned and borrowed (`Image`, `View`, `Mutable`),
  `Limits`, `Info` and `detect`.

### Changed

- Decoding is cancelable: the calls that decode pixels take the call's `Io` and check it once
  per band of rows, returning `error.Canceled` with what they allocated freed. `png`, `gif`,
  `jpeg` and `webp` `Decoder.decode(io, want)`, `nextFrame(io, out)`, `png.Decoder.readRows(io,
  out, stride, want)` and `jpeg.Decoder.samples(io)` take it where they took none, and each
  `ReadError` (so `DecodeError`) gains `Canceled`. `Decoder.init` reads only the header and
  takes no `Io` (it took one it did not use). The one-shot `decode` uses the `Io` it took.
- PNG's pixel data inflates through one path at every size: warp's `Inflate.Contiguous` writes into the buffer of the filtered rows, which is the stream's own history, a MiB at a time with a cancel checked before each, where pixel data of a MiB or less went through warp's whole-buffer decompressor with no cancel point inside it and more through the windowed streaming inflate, its 32 KiB window allocated and charged to the memory limit. No window is allocated or charged now.
- Pins warp 2c40175, where it pinned 46a58d2: warp main, with `Inflate.Contiguous`.
- Pins warp 46a58d2, where it pinned 0dcd202: warp main, the one warp a program on aperture
  and visor links (aegis f52eabe for both). Nothing aperture calls changed.
- aperture's own development holds it to the family's policy: `"policy": "family"` in
  ci/preflight.json, beside the hardened profile ci/workflow.json already declares; the hardened
  and hardened-tsan legs pass. `zig build check-consumer` runs among the gate's extra checks.
  .gitattributes keeps every text file LF on every platform and the test images binary.
- Pins aegis 0.5.0.
