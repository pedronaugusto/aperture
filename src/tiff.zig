//! TIFF: of every page strips or tiles, in either byte order and with offsets of
//! 32 or 64 bits; gray, RGB, palettes and CMYK of 1 to 16 bits a sample, floats of
//! 16, 32 or 64, with alpha; stored, or by PackBits, LZW, Deflate, JPEG or CCITT's
//! facsimile codings. Written in strips, of 8 bits, 16 or floats, by any of the
//! four that lose nothing of them.

const decode_ = @import("tiff/decode.zig");
const encode_ = @import("tiff/encode.zig");
const plain = @import("plain.zig");

pub const Decoder = decode_.Decoder;
pub const info = decode_.info;
pub const DecodeOptions = plain.Options;
pub const InitError = decode_.InitError;
pub const ReadError = decode_.ReadError;

pub const encode = encode_.encode;
pub const encodeFloat = encode_.encodeFloat;
pub const Encoder = encode_.Encoder;
pub const EncodeOptions = encode_.Options;
pub const EncodeError = encode_.EncodeError;
pub const FinishError = encode_.FinishError;
pub const Compression = encode_.Compression;

test {
    _ = @import("tiff/directory.zig");
    _ = @import("tiff/fax.zig");
    _ = @import("tiff/blocks.zig");
    _ = decode_;
    _ = encode_;
}
