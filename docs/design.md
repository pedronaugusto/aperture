# Design

aperture is image codecs for Zig: PNG, APNG, JPEG, GIF, WebP, BMP, TGA, QOI, PNM, ICO, TIFF, Radiance HDR and OpenEXR both ways,
pixel conversion, scaling and palette quantization. This describes the
implementation in this repository; change it with the code.

## Scope

In:

- **PNG** both ways: every colour type and bit depth, Adam7, palette and `tRNS`, 16-bit samples, every
  filter, APNG frames read and written, the ICC profile handed on. Writing chooses filters per row, or
  takes the one asked for, at any of warp's levels, and the smallest lossless colour type the pixels allow.
- **JPEG** decoding: baseline, extended and progressive; gray, YCbCr, RGB, CMYK and YCCK; every
  subsampling; restart intervals; the whole or a half, a quarter or an eighth of it. Encoding: gray, 4:4:4, 4:2:2, 4:4:0, 4:2:0 and 4:1:1 at any
  quality, with the standard Huffman tables, optimized ones or progressive scans, and restart markers.
  Turning, mirroring and cutting one without loss.
- **GIF** both ways: every frame composited with its disposal and transparency, delays, the loop count; a still
  image or an animation written.
- **WebP** decoding: lossy (VP8) with its alpha (`ALPH`), lossless (VP8L), animations composited. Encoding: a still
  image or an animation, lossless or lossy, the alpha of either exact.
- **BMP, TGA, QOI, PNM and ICO** both ways: what each holds is under "The plain formats".
- **TIFF** both ways, every page: under "TIFF".
- **Radiance HDR and OpenEXR** both ways, read to light in floats or as a screen shows it: under "Float pictures".
- **What a file says beside its pixels:** its ICC profile, its colour space, its density, its EXIF block, its XMP
  packet and a PNG's texts, handed on; the profile, EXIF and XMP written into a PNG, a JPEG or a WebP, the density
  into the first two and a BMP, texts into a PNG; profile, XMP and density into a TIFF.
- **Pixels:** a view of a rectangle of an image, conversion between pixel formats (BGRA, premultiplied alpha,
  sRGB and linear transfer, 16 and 8 bits, compositing over a background), EXIF orientation applied on request,
  separable resampling (nearest, box, triangle, Catmull-Rom, Mitchell, Lanczos-3, optionally in linear light),
  and palette quantization to at most 256 colours with optional Floyd-Steinberg dithering.

Out, by decision:

- Colour management (applying ICC profiles, `gAMA`, `cHRM`, `cICP`): a colour engine's job. aperture
  hands on what the file says and assumes sRGB.
- What EXIF's other tags and an XMP packet mean: of an EXIF block aperture reads what changes how its pixels are
  shown, the orientation and the density, sets the first (`setOrientation`), and hands on the bytes.
- Drawing and GPU paths: the caller's.

- An OpenEXR's deep data, many samples to a pixel, which are no picture until they are composited; Radiance's XYZE, a
  colour space that only its own tools write.
- Tone curves, which are a look and so the renderer's, and scaling a float picture, which a GPU that takes one does.

- Of TIFF: raw samples of YCbCr or CIELab, signed whole numbers, inks other than CMYK's four, JPEG as version 6 of the
  format had it, ZSTD and WebP inside one. Each is refused by name.

Not there yet: AVIF, HEIC and JPEG XL.

## Architecture

**Header first, then pixels.** Every decoder is fed by a `*std.Io.Reader` and reads the header (`info`)
before any pixel, then gives an image, or rows (PNG) or frames into the caller's memory, so the memory
its pixels take is known from the header before one is read. A WebP's file is read whole first, as
libwebp reads a bitstream on past its chunk, and held to the same limit. A JPEG keeps its components'
samples, a plane each at the component's own size, and an interlaced PNG read by rows its image, in the
native format; a JPEG whose components come in several scans, as a progressive one's do, keeps their
coefficients too, until the last scan is read. All of it is charged to the budget before it is allocated.

**Whole or by rows.** The one-shot decode knows the whole image's size from the header, so PNG's
inflate writes straight into a buffer of exactly the filtered rows' bytes, the buffer its own
history (warp's `Inflate.Contiguous`, no window), a MiB at a time with a cancel point between, at
every size. Output past the buffer is refused: a stream that would expand past it is `Invalid`, never
memory. The rows are then unfiltered in place and converted. `readRows` is the low-memory path: warp's
streaming inflate across the chunks, one row and the previous one in memory.

**One frame model.** A still image is one frame; GIF, APNG and animated WebP give frames already
composited onto the canvas, plus each frame's rectangle and delay for a caller that composites itself.
The compositor (`Frames.zig`) is shared.

**A rectangle is a view.** `View.crop` and `Mutable.crop` move the start of the pixels and keep the stride, so a
crop copies nothing, and everything that takes a view (an encoder, `resize`, `convert`) takes a part of one. The
rectangle is refused where it is empty or reaches past the image, as it often comes from outside.

**Vectors.** PNG unfiltering, resampling, a row's change of 8-bit format, and JPEG's inverse transform, upsampling
and colour use `@Vector`, which the compiler lowers to the target's SIMD or to scalar code; every target computes
the same bytes. JPEG's transform runs in 32-bit lanes where a block's values are known to fit them, and in libjpeg's
64-bit arithmetic where they may not, so a damaged or made-up block has libjpeg's samples too.

| Layer | Files |
|---|---|
| vocabulary | `pixel.zig`, `Info.zig`, `Limits.zig`, `Image.zig`, `FloatImage.zig`, `Diagnostic.zig`, `extent.zig` |
| metadata | `exif.zig`, `icc.zig` |
| pixels | `convert.zig`, `resize.zig`, `quantize.zig`, `orient.zig`, `render.zig` |
| frames | `Frames.zig` |
| plain | `Source.zig`, `plain.zig`: the reader and the decoder the plain formats share |
| codecs | `png/`, `jpeg/`, `gif/`, `webp/`, `bmp/`, `tga.zig`, `qoi.zig`, `pnm.zig`, `hdr.zig`, `exr/`, `tiff/`, one namespace per format |
| pictures | `ico.zig`, over PNG and BMP |
| root | `aperture.zig`: `detect`, `info`, the one-shot `decode`, public names |

Each codec imports only what stands above it in the table; no codec imports another but ICO, whose pictures are
PNGs and BMPs, and a format a program does not name is dropped by lazy analysis.

## What a file says

`Info` holds it, read before any pixel and applied to none:

- `icc`, the profile, and `exif`, the block from its byte order on, whichever way the format wraps it. Both are
  borrowed from the decoder and held to `Limits.metadata`. Where a file has several EXIF blocks, the first is
  read.
- `colour`: that the samples are sRGB's, a gamma, the primaries, or H.273's code points. A PNG says them in its
  chunks, a QOI in a byte, a BMP in its header. Where a file says several, PNG ranks them: cICP, then the
  profile, then sRGB, then gAMA with cHRM. aperture hands on all of them, so the ranking stays the colour
  engine's.
- `density`: the pixels to an inch, a centimetre or a metre, in the unit the file stores, not converted, so
  nothing is rounded that the caller did not ask for (`Density.in`); or the shape of a pixel alone. EXIF's
  stands in where the format's own field names no length, as in most cameras' JPEGs. A file that says only that
  its pixels are square, as an encoder told nothing writes, says nothing.

What is not as its format has it says nothing and refuses nothing: no pixel depends on it. A PNG's profile alone
is refused where it is damaged, as it was before.

An encoder takes the same names, `icc` and `density`, so a picture written again keeps its own by naming them. A
profile is held to the pixels it goes with, by the colour space its header names: one for CMYK, or a gray one
beside colour, is `UnsupportedProfile`, since a viewer that applied it would show other colours. So is one
longer than the format holds. A PNG written with an RGB profile keeps a colour type of colour where every pixel
is gray, as PNG has it. A density that rounds to none in the format's unit, or passes its field, is
`UnsupportedDensity`.

**XMP and texts.** `xmp` is the packet of a JPEG, a PNG or a WebP as the file has it; of a JPEG's that goes on in
extended segments, the first. `text` is a PNG's texts (tEXt, zTXt, iTXt), every one in UTF-8. Both are bounded, and
where a text is damaged or passes a limit it is left out and `text_dropped` says so: a picture is not refused over its
caption. What is inflated for one left out counts too, so a file cannot make many small chunks cost much. Some writers
put texts, or EXIF, after a PNG's pixels, where `info` cannot have them yet: `png.Decoder.readRest` reads on to the
file's end, whether the pixels were read or not.

**Without a decoder** `info` gives the same of a file of any format, for a program that lists pictures or lays them out
before it shows them. Nine formats have all of it before their pixels, and their decoder's `init` reads that and no
more. The decoders of the other three read the file whole, so each has an `info` of its own that does not: a WebP's
goes from chunk to chunk, its images discarded (EXIF, XMP and an animation's later frames stand after them); an ICO's
goes past the pictures before the best; a TIFF's holds what it reads, up to its directory and what that names, since a
directory may name what stands before it and a stream does not go back. A discard is a seek where the reader is a
file's. What is not read is not judged: `info` takes some damaged files that `init` refuses, and says of one that `init`
takes what `init` does. What `Info` borrows comes from the arena it is given, as there is no decoder to keep it.

**EXIF written** is the caller's block, which holds for the pixels beside it. A block copied beside pixels that `orient`
turned would have a viewer turn them twice; `setOrientation` sets the tag to `.normal`, in place. Nothing does so
unasked, since an encoder cannot tell whether its pixels were turned.

## JPEG turned without loss

`jpeg.transform` moves a file's blocks of coefficients and turns each, as libjpeg-turbo's jpegtran does, and codes them
anew: no sample is made, so none is rounded. What follows from blocks being whole:

- A side to be mirrored that does not end where an MCU does is refused, or its last part left out where the caller says
  so. jpegtran's default, to leave that part where it stood, gives a picture that is not the one turned, so it is not
  offered; nor is a side shorter than an MCU written as it was.
- A cut starts where an MCU does, at or before the place asked for. The part that was written is returned.

The orientation in the EXIF block is applied first and then says `.normal`, since a picture turned with the tag left on
it would be turned twice; `upright` says otherwise. The other segments are kept as they stand, or the profile alone, or
none; Adobe's, which says how the samples are colour, always. A file whose components have too many blocks for one MCU,
which jpegtran refuses, is written a scan to each. A coefficient past the ten bits that baseline codes is refused.

## GIF written

The encoder is given whole pictures and works out what changed. A frame is the rectangle around the changes, and the
pixels in it that did not change are clear, so what is under them shows: runs of one index are what LZW packs best. A
drawn pixel is cleared only by the disposal of the frame that drew it, which stands before that frame's pixels, so a
frame is held until the next one is known. A frame has the first one's palette where that holds its colours, else its
own; one of more than 256 colours is quantized. A frame ends at the hundredth of a second nearest its time, so sixty a
second keep their length. Colours are kept exactly wherever a frame has no more than its palette holds.

## APNG written

`png.AnimationEncoder` takes whole pictures of one format, which is the file's colour type, and holds the frames
compressed until `finish`: their number stands before the first. A frame is the rectangle that changed, put in place
of what it covers. Where every pixel that changed is opaque it is also tried drawn over, the others clear, which
compresses better where little of the rectangle changed, and the smaller is kept; the fast mode does not try. A delay
is kept as it is given where both of its numbers fit 16 bits.

## WebP written

From 8-bit pixels, without loss unless a quality is asked for. The image is in memory whole, as is its file, whose size
stands before it. Every estimate below is in whole numbers, so a file has the same bytes from every target.

**Without loss**, the colour of clear pixels is kept. The transforms are chosen by estimate: a palette for
256 colours or fewer, two to eight pixels to one where they are few; else green taken from red and blue, a predictor
for each tile and cross-colour. Matches come from hash chains, and are parsed by what each symbol costs. Tiles share
prefix codes where theirs are alike enough. `.fast` leaves out what takes longest; `.small` writes each choice whole and
keeps the smallest, the default's among them.

**With loss**, a picture is a VP8 key frame and, where a pixel is not opaque, an `ALPH` chunk that has the alpha without
loss. The quality is `cwebp`'s number: the quantizer it gives. Each macroblock is predicted in every way, the
coefficients quantized and turned back as the decoder will have them, and the way is taken whose squares lost and bits
spent come to least; the bits are counted by what the rows before have shown, and written by the probabilities of the
whole frame. Macroblocks fall into four segments by how busy they are, the even ones with finer steps. `.fast` picks the
prediction before any coefficient; `.small` chooses twice, the second time by the whole frame's counts, and weighs every
level of a block against the cost of the next. Clear pixels take the colour near them. A picture's modes must fit the
19 bits of their length: one of so many macroblocks that they do not is chosen again with fewer kinds of them.

**An animation** is given whole pictures. A frame is the rectangle that changed, put in place of what was there, so
no frame needs a disposal; without loss, it is drawn over instead, its unchanged pixels clear, where that is smaller. With
loss a pixel that does not change keeps what an earlier frame left. A frame ends at the thousandth of a second nearest its
time.

## Float pictures

A Radiance HDR or an OpenEXR holds light, not colour as a screen shows it: samples are linear, have no greatest value,
and may be below zero. Such a picture is a type of its own, `FloatImage`, not formats more in `PixelFormat`. All that
takes a `View` promises an answer for every format, by one pixel model of four 16-bit integers; a float format would
make each clip in silence or refuse, and a caller would find out when running.

- Four channels always, native floats of 16 or 32 bits, as a GPU's texture takes them. A file without alpha is opaque,
  one of gray alone has it in all three. `pixels` is aligned to 8 by its type, and so is every row and every `crop`.
- Alpha as the format has it: an OpenEXR's colours are multiplied by it, and stay so.
- What the file says, unclamped: infinities, NaNs and negative samples. `rgba16f` from 32-bit samples rounds to nearest,
  and past 65504 is infinity.

`decode` gives such a file as `render` does at exposure 0, so a program that opens what it is given shows it: light
times 2 to the exposure, clipped to 0 to 1, a NaN 0, encoded as sRGB. `decodeFloat` gives the light, and any other
file's pixels as light too, through sRGB's curve, alpha multiplied in. `Info.colour` says what the pixels `decode` gives
are, for these files as for others: sRGB's curve in the file's own primaries (`colour.srgb`, or `colour.srgb_curve` with
`colour.primaries`). The light's own primaries are in `Info.float`, whose format is the one that holds the file whole.

- **Radiance HDR**: any of the eight orders of rows, which is `Info.orientation`, and all three codings of a row. A sample
  is its mantissa times its exponent's power, without the half Radiance's own tools add, as most readers have it. The
  product of the `EXPOSURE` lines is `Decoder.exposure`, not divided out.
- **OpenEXR**: one part or several, scan lines or the full level of tiles, half, float and 32-bit integer channels. A
  picture is the channels R, G, B and A, or Y, or Y with RY and BY, or a channel that is alone; the first with colours
  is the one read, any other by its part's name or its layer's (`DecodeOptions.layer`). RY and BY are stored for one
  pixel in four: between those the colour is what lies between the four samples around it, where OpenEXR's own library
  weighs fourteen across and down, so such a picture is close to that library's and not the same. The picture is the
  display window: what lies outside the data window is clear, what the data window has outside it is dropped.
  `.window = .data` gives the data window. Blocks are taken as they come, each saying where it belongs, so a table of
  offsets that was never written costs nothing; a block given twice is `Invalid`, one that is missing `Truncated`.

DWAA and DWAB keep cosines, which OpenEXR's own library transforms by other instructions on each kind of processor, so
that its last bit differs from one to another. aperture transforms by the same operations everywhere: its samples are one
answer on every target, and all but some in a thousand are that library's; the rest are one step of the coding away.

**Written.** An HDR's pixel is the nearest three mantissas of 8 bits to one exponent, so a picture read from an HDR is the
same file again; its alpha is left out, as the format has none, and what is below zero or no number is 0. Rows of 8 to
32767 pixels are in runs, others as they are, which is how every reader tells them. An OpenEXR is one part of scan lines
from the top down, its samples half or 32-bit floats as the picture's are or as asked, uncompressed or by ZIP, alpha
where a pixel is not opaque. The table of where its blocks lie stands before them, so what ZIP packs is held in memory
until the last is packed. The codings that lose are not written, nor are tiles: those are for programs that read a part
of a picture too large to hold.

`Limits.pixels` holds the window asked for and the data window each, and `Limits.work` every channel's samples, four to
a pixel, as a picture may bring hundreds of channels that nobody asked for. The channels of all the parts together are
4096 at the most. A block's unpacked size is known from the header, and packed bytes that are more than it, or come to
other than it, are `Invalid`.

## TIFF

A TIFF is a chain of directories, each a page, that lie anywhere in the file, most after the pixels. So the file is
read whole, held to `Limits.memory`, and each directory found at `init`: `Decoder.pages` counts them, `pageInfo` and
`decodePage` give any, any number of times. `Limits.frames` bounds them, and together they are no longer than the file,
which ends a chain that comes back to itself. A directory past the first that is not there ends the file.

- A page is strips or tiles, its samples side by side or each kind apart, in either byte order, with offsets of 32 bits or
  64 (BigTIFF). Every offset and count is held to the file before it is used. A block of no bytes is black, as libtiff
  has it; one that decodes to too little is `Invalid`.
- Samples: gray, RGB, a palette or CMYK (shown as RGB, as a JPEG's are) of 1 to 16 bits, and gray or RGB in floats of 16,
  32 or 64, which are light: `decodeFloat` gives them, `decode` shows them. Alpha is straight, or multiplied in: of
  8-bit RGB it stays so, `rgba8_premultiplied`; of any other it is divided out. Samples past colour and alpha are skipped.
- Compression: none, PackBits, LZW, Deflate by both its numbers, JPEG, and the facsimile codings of one bit, by rows,
  group 3 and group 4; bytes that start at their lowest bit; both predictors.
- A block that is a JPEG goes through aperture's own decoder, the page's tables put before it and its colour space the
  page's, whatever the JPEG says of its own.

**Written.** Little-endian, offsets of 32 bits, so a file past 4 GiB is `TooLarge`. Strips hold about 64 KiB, and a page's
directory stands before them. It says where the next page is, so a page is held, packed, until there is one or
`finish`. Whole numbers of 8 or 16 bits and floats of 16 or 32, by PackBits, LZW or Deflate, the last two with a predictor;
none of them loses anything. A picture whose every pixel is opaque has no alpha in the file.

## The plain formats

BMP, TGA, QOI and PNM are one thing four times: a header, then rows, each decoded from the bytes after the last.
So `plain.zig` has the decoder, and a format gives it a codec: its header, and a row in the native format. What
is promised (the limits, the cancel points, the error given again, one stored row in memory and no more) is
promised once. Rows stored bottom up are placed as they come. Their encoders write row by row and allocate
nothing.

- **BMP** reads headers of 12 bytes (OS/2) to 124 (V5), 1 to 32 bits a pixel, any bit masks, and both run-length
  codings, a pixel they skip taking index 0 and a run's pixels past its row dropped. A last row that is full
  ends the image, with or without the mark of its end. Samples a mask gives more than 8 bits are 16-bit ones.
  The fourth byte of a 32-bit pixel is alpha only where a mask says so, and alpha that is zero in every pixel is
  none, the image opaque: rows are given as opaque until one has alpha, which makes those before it clear, so
  nothing is held twice. JPEG and PNG inside a BMP, which only printers take, are `Unsupported`. A V5 profile is
  neither read nor written: it lies after the pixels, which `info` comes before. Written: 24 bits for colour, 32
  with masks for alpha, 8 with a palette for gray and `indexed8`.
- **TGA** reads colour-mapped, true-colour and gray pixels of 8 to 32 bits, run-length coded or not, from any
  corner. The fourth byte of a 32-bit colour is its alpha even where the descriptor counts no such bits, as
  other decoders take it: files that have alpha and do not count it are common. A caller who knows the byte
  means nothing decodes to a format without alpha. The top bit of a 16-bit colour is alpha only where it is
  counted. That bit, and a fourth byte that is not counted, are no alpha where they are zero throughout, as in
  BMP; a fourth byte that is counted is as the file has it.
- **QOI** both ways, its end marker required.
- **PNM** is P1 to P6 and PAM (P7) for gray and RGB with and without alpha, samples scaled from the file's
  maximum to all of 8 bits, or of 16 where it passes 255. A header past 1 MiB is refused, as nothing else would
  end one that a stream never ends. Several images one after another are read one decoder at a time.
- **ICO** is a directory of pictures, each a PNG or a BMP without its file header, colours above a one-bit mask.
  The file is read whole, as its pictures may lie in any order. `pictures` lists the directory; `info` and
  `decode` are the largest picture's, the deepest of those, and `decodePicture` gives any. A file whose best
  picture's header is damaged is refused, as `info` would have nothing to say. A PNG is read by aperture's own
  decoder under the same limits, with the memory that remains. A mask makes a pixel clear, but where a 32-bit
  picture has any alpha of its own, that is used, as Windows does. Written: every picture as a 32-bit PNG, which
  every reader of ICO since Windows Vista takes. Cursors are not read.

**Which format a file is.** `detect` reads the first 12 bytes and names a format only where they are its
signature: a BMP's "BM" with its four reserved bytes zero, a PNM's letter and digit with white space and then a
number or a comment, an ICO's type with a picture in it. TGA has no signature at its start: its first bytes are
lengths and small numbers, and any test of them claims other files, zeros and text among them, which a program
that opens what it is given would then draw as noise. So `detect` never names TGA. A caller who knows says so
(`DecodeOptions.format`, from a file's name), or calls `tga`. A TGA of version 2 does end in a signature, which
a stream shows too late; `tga.signed` looks for it in a whole file.

## Limits

`Limits` holds every budget, each charged before what it pays for is spent:

- `pixels` (2^28 per frame) and `memory` (1 GiB, every allocation, through an aegis budget): a header
  that asks for more is `TooLarge` before its pixels are allocated. What an animation's frame is decoded
  through is given back once it is composited, and an image `decode` gives once it is the caller's.
- `work` (2^32 output pixels across every frame): a GIF or APNG of thousands of frames, each composited
  onto a full canvas, is charged frame by frame as each frame's header is read. A GIF frame larger than its
  canvas is charged its own pixels, which are all decoded. WebP's `decode`, which starts again, starts
  with the whole of it.
- `frames` (2^16; the pictures of an ICO too), and `scans` (64 JPEG scans, sequential or progressive, charged
  as each `SOS` is read, since a scan of a few bytes can touch every coefficient).
- `metadata` (16 MiB): the ICC profile, EXIF, XMP and texts read, which the decoder keeps for `info`. A PNG's profile is
  held to it as it inflates, so a small file cannot inflate a large one, and each eXIf chunk by its length; its
  texts and XMP all together, inflated; a JPEG's APP1 and APP2 segments all together. A WebP's are borrowed from the file, which `memory` holds.

## Io and cancellation

Decoders allocate from `gpa` under `Limits.memory` and nothing per row, and read through the caller's reader,
whose buffer holds at least a byte, or for the one-shot `decode` the 12 that tell the format. A decoder does no
work between calls. The calls that decode pixels take the call's `Io` (`decode`, `readRows`, `nextFrame`, JPEG's
`samples`, and the one-shot `decode`), and so does `Frames.draw`, which composites them; `init` reads only the
header and takes none. Each checks the `Io` for a cancel once per band of rows (PNG's rows and each MiB it
inflates, JPEG's MCU and block rows, a plain format's rows, GIF's decoded MiB, WebP's macroblock rows and
lossless pixels, and the rows each format composites) and returns `error.Canceled` there, everything it
allocated freed. A decoder that stopped inside pixel data gives the same error on every later call, never the
rows or frames after it; `readRows` canceled between rows gives the rows it has first and goes on after, and
WebP's `decode`, its file in memory, starts again. The `Io` is the call's: WebP's internal bitstream decoders
hold it for the one decode they make, no longer. Nothing in aperture runs concurrently or starts a thread.

## Safety

Every byte stream is untrusted: each parser bounds every number it reads (dimensions as aegis ranged
integers, chunk and segment lengths against what remains, Huffman tables checked before use, LZW
codes against the table, VP8 partition sizes against the frame) and refuses with a named error, the
offset and reason on the `Diagnostic`. No call's depth is the file's to choose: the one that calls itself,
VP8L's coded image, does so once, for the image that picks its codes.

## Proof

PngSuite decodes to Wuffs's pixels bit for bit, or is refused where its name says it should be. Wuffs's test
GIFs composite frame for frame as Wuffs composites them. JPEG decodes to libjpeg-turbo's samples bit for bit, at every scale,
encodes to libjpeg-turbo's files byte for byte, and is turned to jpegtran's. WebP lossless and lossy decode to libwebp's pixels bit for
bit, and its animations frame for frame as WebPAnimDecoder composites them. What the GIF encoder and the lossless WebP one write is
read back by those decoders to the pixels given: any picture and animation the tests make up, and the corpora written
again. A WebP with loss is held to its size, its exact alpha, and a greatest distance from the pixels given. Radiance HDR decodes to the floats OpenCV reads, and OpenEXR to those of its own library, bit for bit but for DWAA and
DWAB: of files that library and ffmpeg wrote, by lines and tiles, in every compression, half and float. Windows, several
parts, levels and colour at fewer pixels are held to files made up in the tests. What is written is read back by those
decoders to the same floats, or for an HDR the nearest it has. TIFF reads files libtiff wrote in every
coding and layout to the samples they were made of, and what aperture writes is read back to the pixels given. The plain
formats are held to files
worked out by hand from their specifications, and to round trips. The decoders' properties run under Zig's
fuzzer nightly.

## Dependencies

warp (zlib both ways, CRC-32, Adler-32, LZW) and aegis. A consumer fetches aperture, warp and aegis:
aperture has no optional module.
