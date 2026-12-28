//! BMP both ways: every header from OS/2's of 12 bytes to V5's of 124, 1 to 32
//! bits a pixel, any bit masks, and both run-length codings read; colours
//! listed, 24 bits, or 32 with alpha written.
//!
//! The fourth byte of a pixel of 32 bits is its alpha where a mask says so, and
//! nothing without one. Where it is zero in every pixel of an image it is taken
//! for none, and the image is opaque: writers name the mask and leave the byte
//! at zero, and other decoders show their files. A V5 header's colour profile is not read: it lies after
//! the pixels, which `info` comes before.

const plain = @import("plain.zig");
const encode_ = @import("bmp/encode.zig");
const Dib = @import("bmp/Dib.zig");

/// Reads a BMP: its headers and its colours at `init`, then the pixels.
pub const Decoder = plain.Decoder(Dib);
pub const DecodeOptions = plain.Options;
pub const InitError = plain.InitError;
pub const ReadError = plain.ReadError;

/// Write an image as a BMP.
pub const encode = encode_.encode;
pub const EncodeOptions = encode_.Options;
pub const EncodeError = encode_.Error;

test {
    _ = Dib;
    _ = encode_;
}
