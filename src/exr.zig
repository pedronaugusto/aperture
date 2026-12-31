//! OpenEXR, read: a picture of light, by scan lines or tiles, of one part or
//! one of several, in every compression; which of its layers is asked for by name. Of deep data nothing is read.

const decode_ = @import("exr/decode.zig");

/// Reads an OpenEXR: its header at `init`, then a picture's pixels, once.
pub const Decoder = decode_.Decoder;
pub const DecodeOptions = decode_.Options;
/// Which of a file's two windows is the picture.
pub const Window = decode_.Window;
pub const InitError = decode_.InitError;
pub const ReadError = decode_.ReadError;

test {
    _ = @import("exr/header.zig");
    _ = @import("exr/blocks.zig");
    _ = @import("exr/piz.zig");
    _ = @import("exr/dwa.zig");
    _ = decode_;
}
