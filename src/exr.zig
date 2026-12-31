//! OpenEXR, both ways. Read: a picture of light, by scan lines or tiles, of one part or
//! one of several, in every compression; which of its layers is asked for by name. Of deep data nothing is read. Written: one part of scan lines,
//! half or 32-bit floats, uncompressed or by ZIP.

const decode_ = @import("exr/decode.zig");
const encode_ = @import("exr/encode.zig");

/// Reads an OpenEXR: its header at `init`, then a picture's pixels, once.
pub const Decoder = decode_.Decoder;
pub const DecodeOptions = decode_.Options;
/// Which of a file's two windows is the picture.
pub const Window = decode_.Window;
pub const InitError = decode_.InitError;
pub const ReadError = decode_.ReadError;

pub const encode = encode_.encode;
pub const EncodeOptions = encode_.Options;
pub const EncodeError = encode_.Error;
/// The floats a written file's samples are.
pub const Sample = encode_.Sample;
/// How a written file's samples are packed.
pub const Compression = encode_.Compression;

test {
    _ = @import("exr/header.zig");
    _ = @import("exr/blocks.zig");
    _ = @import("exr/piz.zig");
    _ = @import("exr/dwa.zig");
    _ = decode_;
    _ = encode_;
}
