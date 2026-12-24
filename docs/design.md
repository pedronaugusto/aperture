# Design

aperture is image codecs for Zig: PNG (with APNG), JPEG, GIF and WebP decoding, PNG and JPEG encoding,
pixel conversion, scaling and palette quantization. This describes the implementation in this
repository; change it with the code.

## Scope

In:

- **PNG** both ways: every colour type and bit depth, Adam7, palette and `tRNS`, 16-bit samples, every
  filter, APNG frames read, the ICC profile handed on. Writing chooses filters per row and the smallest
  lossless colour type the pixels allow.
- **JPEG** decoding: baseline, extended and progressive; gray, YCbCr, RGB, CMYK and YCCK; every
  subsampling; restart intervals. Encoding: gray, 4:4:4 and 4:2:0 at any quality, with the standard
  Huffman tables, optimized ones or progressive scans.
- **GIF** decoding: every frame composited with its disposal and transparency, delays, the loop count.
- **WebP** decoding: lossy (VP8) with its alpha (`ALPH`), lossless (VP8L), animations composited.
- **Pixels:** conversion between pixel formats (premultiplied alpha, sRGB and linear transfer, 16 and
  8 bits, compositing over a background), EXIF orientation applied on request, separable resampling
  (nearest, box, triangle, Catmull-Rom, Mitchell, Lanczos-3, optionally in linear light), and palette
  quantization to at most 256 colours with optional Floyd-Steinberg dithering.

Out, by decision:

- AVIF, HEIC, JPEG XL, TIFF, BMP, ICO, and GIF and WebP encoders: until a consumer needs them.
- Colour management (applying ICC profiles, `gAMA`, `cHRM`, `cICP`): a colour engine's job. aperture
  hands the profile bytes to the caller and assumes sRGB.
- Metadata: of EXIF the orientation alone is read; XMP and text chunks are skipped, and nothing is
  written but the pixels.
- Drawing and GPU paths: the caller's.

## Architecture

**Header first, then pixels.** Every decoder is fed by a `*std.Io.Reader` and reads the header (`info`)
before any pixel, then gives an image, or rows (PNG) or frames into the caller's memory, so the memory
its pixels take is known from the header before one is read. A WebP's file is read whole first, as
libwebp reads a bitstream on past its chunk, and held to the same limit. A JPEG keeps its coefficients,
which a progressive one refines scan by scan, and an interlaced PNG read by rows its image, in the
native format; both are charged to the budget before they are allocated.

**Whole or by rows.** The one-shot decode knows the whole image's size from the header, so PNG's
inflate writes straight into a buffer of exactly the filtered rows' bytes, the buffer its own
history (warp's `Inflate.Contiguous`, no window), a MiB at a time with a cancel point between, at
every size. Output past the buffer is refused: a stream that would expand past it is `Invalid`, never
memory. The rows are then unfiltered in place and converted. `readRows` is the low-memory path: warp's
streaming inflate across the chunks, one row and the previous one in memory.

**One frame model.** A still image is one frame; GIF, APNG and animated WebP give frames already
composited onto the canvas, plus each frame's rectangle and delay for a caller that composites itself.
The compositor (`Frames.zig`) is shared.

**Vectors.** PNG unfiltering and resampling use `@Vector`, which the compiler lowers to the target's
SIMD or to scalar code; every target computes the same bytes.

| Layer | Files |
|---|---|
| vocabulary | `pixel.zig`, `Info.zig`, `Limits.zig`, `Image.zig`, `Diagnostic.zig`, `extent.zig` |
| pixels | `convert.zig`, `resize.zig`, `quantize.zig`, `orient.zig`, `exif.zig` |
| codecs | `png/`, `jpeg/`, `gif/`, `webp/`, one namespace per format |
| frames | `Frames.zig` |
| root | `aperture.zig`: `detect`, the one-shot `decode`, public names |

Each codec imports only the vocabulary, `exif.zig` and `Frames.zig`; no codec imports another, and a format a
program does not name is dropped by lazy analysis.

## Limits

`Limits` holds every budget, each charged before what it pays for is spent:

- `pixels` (2^28 per frame) and `memory` (1 GiB, every allocation, through an aegis budget): a header
  that asks for more is `TooLarge` before its pixels are allocated. What an animation's frame is decoded
  through is given back once it is composited, and an image `decode` gives once it is the caller's.
- `work` (2^32 output pixels across every frame): a GIF or APNG of thousands of frames, each composited
  onto a full canvas, is charged frame by frame as each frame's header is read. A GIF frame larger than its
  canvas is charged its own pixels, which are all decoded. WebP's `decode`, which starts again, starts
  with the whole of it.
- `frames` (2^16), and `scans` (64 JPEG scans, sequential or progressive, charged as each `SOS` is read, since a scan of
  a few bytes can touch every coefficient).
- `metadata` (16 MiB): the ICC profile and EXIF read. A PNG's profile is held to it as it inflates, so a
  small file cannot inflate a large one, and each eXIf chunk by its length; a JPEG's APP1 and APP2 segments
  all together. A WebP's are borrowed from the file, which `memory` holds.

## Io and cancellation

Decoders allocate from `gpa` under `Limits.memory` and nothing per row, and read through the caller's
reader, whose buffer holds at least a byte, or for the one-shot `decode` the 12 that tell the format. A
decoder does no work between calls. The calls that decode pixels take the call's `Io` (`decode`,
`readRows`, `nextFrame`, JPEG's `samples`, and the one-shot `decode`), and so does `Frames.draw`, which
composites them; `init` reads only the header and takes none. Each checks the `Io` for a cancel once per
band of rows (PNG's rows and each MiB it
inflates, JPEG's MCU and block rows, GIF's decoded MiB, WebP's macroblock rows and lossless pixels, and
the rows each format composites) and returns `error.Canceled` there, everything it allocated freed. A
decoder that stopped inside pixel data gives the same error on every later call, never the rows or frames
after it; `readRows` canceled between rows gives the rows it has first and goes on after, and WebP's
`decode`, its file in memory, starts again. The
`Io` is the call's: WebP's internal bitstream decoders hold it for the one decode they make, no longer.
Nothing in aperture runs concurrently or starts a thread.

## Safety

Every byte stream is untrusted: each parser bounds every number it reads (dimensions as aegis ranged
integers, chunk and segment lengths against what remains, Huffman tables checked before use, LZW
codes against the table, VP8 partition sizes against the frame) and refuses with a named error, the
offset and reason on the `Diagnostic`. No call's depth is the file's to choose: the one that calls itself,
VP8L's coded image, does so once, for the image that picks its codes.

## Proof

PngSuite decodes to Wuffs's pixels bit for bit, or is refused where its name says it should be. Wuffs's
test GIFs composite frame for frame as Wuffs composites them. JPEG decodes to libjpeg-turbo's samples bit
for bit, and encodes to libjpeg-turbo's files byte for byte. WebP lossless and lossy decode to libwebp's
pixels bit for bit, and its animations frame for frame as WebPAnimDecoder composites them. The
decoders' properties run under Zig's fuzzer nightly.

## Dependencies

warp (zlib both ways, CRC-32, Adler-32, LZW) and aegis. A consumer fetches aperture, warp and aegis:
aperture has no optional module.
