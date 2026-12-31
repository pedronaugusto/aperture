//! Why an image was refused, and where.

const aegis = @import("aegis");

/// The byte of the input at which the refused structure starts: a chunk, a
/// marker, a frame's header, a field.
offset: aegis.units.Bytes(u64) = .fromRaw(0),
reason: Reason = .truncated,

pub const Reason = enum {
    // Any format.
    /// The input ended inside a structure the image needs.
    truncated,
    /// Not the format's signature.
    signature,
    /// The image's dimensions are zero or past 2^24, or a JPEG's past 65500.
    dimensions,
    /// The pixels, memory or work the image needs pass `Limits`.
    limit,
    /// The compressed pixel data does not decode, or decodes to more or
    /// fewer bytes (or pixels) than the image's rows.
    pixel_data,

    // PNG.
    /// The first chunk is not IHDR, or IHDR is not 13 bytes.
    png_header,
    /// A colour type PNG does not define, or a bit depth it does not give
    /// that colour type.
    png_colour,
    /// A compression, filter or interlace method PNG does not define.
    png_method,
    /// A chunk's CRC is not its type's and data's.
    png_crc,
    /// A chunk longer than 2^31 - 1 bytes, or one whose length its type
    /// does not allow (PLTE not a multiple of 3, tRNS longer than its
    /// palette, ...).
    png_chunk_length,
    /// A critical chunk (first letter upper case) PNG 1.2 and APNG do not
    /// define.
    png_unknown_critical,
    /// A palette image without PLTE, PLTE after IDAT or twice, IDAT not
    /// consecutive, no IDAT, or a chunk after IEND's place.
    png_chunk_order,
    /// A row's filter type past 4.
    png_filter,
    /// An APNG frame past the canvas or empty, a disposal or blend APNG
    /// does not define, a first frame that is the default image but does
    /// not cover it, or more frames than acTL declares.
    png_frame,

    // GIF.
    /// A graphic control extension not 4 bytes long, or not ended by an
    /// empty block.
    gif_graphic_control,
    /// An image's LZW minimum code size past 8.
    gif_literal_width,

    // JPEG.
    /// A marker where JPEG allows none (SOS before SOF, a second SOF or
    /// SOI, EOI before any scan, one JPEG reserves), a segment whose length
    /// is not its contents', or bytes between segments that are no marker.
    jpeg_marker,
    /// A Huffman or quantization table that breaks its rules, or one a
    /// frame or scan names that is not defined.
    jpeg_table,
    /// A frame component's sampling factors outside 1 to 4.
    jpeg_frame,
    /// A scan's components, spectral selection or successive approximation
    /// that JPEG or the progression so far does not allow.
    jpeg_scan,
    /// Unsupported: arithmetic coding.
    jpeg_arithmetic,
    /// Unsupported: samples of other than 8 bits.
    jpeg_precision,
    /// Unsupported: lossless or hierarchical coding.
    jpeg_process,
    /// Unsupported: a component count other than 1, 3 or 4, or a sampling
    /// ratio that is not a whole number.
    jpeg_components,

    // WebP.
    /// A RIFF or chunk header that breaks the container's rules: the wrong
    /// form type, a size past the RIFF's or the file's, a VP8X of the wrong
    /// size or an image of 2^32 pixels or more, a VP8X without RIFF, or a
    /// canvas that is not the image's size.
    webp_chunk,
    /// A VP8L bitstream libwebp refuses: the wrong signature or version, a
    /// transform twice, a prefix code over-full or incomplete, a copy from
    /// before the image or past its end, or data read past its end.
    webp_lossless,
    /// A VP8 bitstream libwebp refuses: not a key frame, a profile past 3, a
    /// frame not shown, the first partition as long as its chunk or longer,
    /// no width or height, or a partition read past its end.
    webp_lossy,
    /// An ALPH chunk libwebp refuses: a compression method past 1, levels
    /// pre-processing past 1, reserved bits set, raw alpha shorter than the
    /// image, or VP8L-coded alpha refused as `webp_lossless` would be.
    webp_alpha,
    /// An animation's chunks libwebp's demuxer refuses: an image outside an
    /// ANMF chunk, an ANMF before ANIM or shorter than its header, a frame
    /// without an image, with its ALPH chunk after it or before VP8L, or
    /// whose chunks run past its ANMF chunk; a frame past the canvas, a
    /// chunk past the RIFF chunk, VP8X flags libwebp does not define, or
    /// no frame.
    webp_animation,

    // QOI.
    /// Channels other than 3 or 4, or a colour space past 1.
    qoi_header,

    // PNM.
    /// A width, a height or a maximum that is no number, a maximum of none or
    /// past 65535, a PAM's line that names no field, one named before, or is
    /// longer than any needs, or a header past 1 MiB.
    pnm_header,
    /// A PAM's tuple type aperture does not know (Unsupported), or one whose
    /// samples are not as many as its depth (Invalid).
    pnm_tuple,

    // Radiance HDR.
    /// A size that is not two axes, X and Y, each with its way and its length.
    hdr_header,
    /// A pixel format Radiance does not define (Invalid), or XYZE
    /// (Unsupported).
    hdr_format,
    /// A row whose runs do not fill it, or that begins with one of no pixel.
    hdr_row,

    // OpenEXR.
    /// A version or a flag aperture does not know (Unsupported), an attribute
    /// that is not of its type or its length, one missing that every file has,
    /// or a name past 255 bytes.
    exr_header,
    /// Channels that are none, out of the order of their names, of a type
    /// OpenEXR does not define, or sampled so that they do not fit the window;
    /// Unsupported, no picture in them, or not the layer asked for.
    exr_channels,
    /// Unsupported: deep data alone, or a kind of part aperture does not know.
    exr_kind,
    /// Unsupported: a compression aperture does not read.
    exr_compression,
    /// A block outside the picture, one given twice, or one longer than it
    /// would be uncompressed.
    exr_block,

    // TIFF.
    /// A page's directory that passes the file, that has no field, or that leads
    /// back to one before it.
    tiff_directory,
    /// A field that a page has to have and does not, or one of values that it
    /// cannot have.
    tiff_field,
    /// Unsupported: a compression aperture does not read.
    tiff_compression,
    /// Unsupported: a colour space, or a set of inks, aperture does not read.
    tiff_colour,
    /// Unsupported: samples of a kind, a depth or a number aperture does not
    /// read; Invalid, fewer than the colour space has.
    tiff_samples,
    /// A strip or a tile that passes the file, or that is listed nowhere.
    tiff_block,

    // TGA.
    /// A colour map type past 1 (Invalid), or rows stored interleaved
    /// (Unsupported).
    tga_header,
    /// An image type TGA does not define (Invalid), or one of no image or of a
    /// coding only version 1 named (Unsupported).
    tga_type,
    /// Unsupported: bits a pixel other than 8 for a mapped image; 15, 16, 24 or
    /// 32 for a true-colour one; 8, or 16 with alpha, for a gray one.
    tga_depth,
    /// A mapped image without a colour map, or a map whose entries are not of
    /// 15, 16, 24 or 32 bits.
    tga_map,

    // BMP.
    /// Unsupported: a header of a length that is none of Windows's or OS/2's.
    bmp_header,
    /// Bits a pixel other than 1, 2, 4, 8, 16, 24 or 32; Unsupported where
    /// they are 64, or none.
    bmp_depth,
    /// A compression Windows does not define, or one that is not for the depth,
    /// or run lengths in a bitmap stored from the top (Invalid); JPEG, PNG,
    /// CMYK, or OS/2's own two (Unsupported).
    bmp_compression,
    /// Bit masks that overlap, pass the pixel's bits, are not of bits side by
    /// side, or are of no colour.
    bmp_masks,
    /// An indexed bitmap that lists no colour.
    bmp_palette,
    /// The pixels said to start before the headers end.
    bmp_offset,

    // ICO.
    /// A directory of no picture, or an entry of no bytes or of bytes that
    /// start inside the directory.
    ico_directory,
};
