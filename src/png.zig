//! PNG both ways: every colour type and bit depth, Adam7 read, palette and
//! transparency (tRNS), 16-bit samples, every filter; the ICC profile, EXIF, XMP
//! and texts handed on. Writing picks each row's filter and, by default, the smallest
//! lossless colour type, with whichever of those are given and a density.

const decode_ = @import("png/decode.zig");
const encode_ = @import("png/encode.zig");
const animate_ = @import("png/animate.zig");

/// Reads a PNG: its header and the chunks before the pixels at `init`,
/// then the pixels.
pub const Decoder = decode_.Decoder;
pub const DecodeOptions = decode_.Options;
pub const InitError = decode_.InitError;
pub const ReadError = decode_.ReadError;
/// IHDR's numbers.
pub const Header = decode_.Header;
pub const Colour = decode_.Colour;
/// An animation frame's rectangle, delay, disposal and blending.
pub const FrameInfo = decode_.FrameInfo;
pub const Delay = decode_.Delay;
pub const Animation = decode_.Animation;

pub const EncodeOptions = encode_.Options;
pub const EncodeMode = encode_.Mode;
pub const Level = encode_.Level;
pub const Filter = encode_.Filter;
pub const EncodeError = encode_.Error;
/// What an `Encoder` can fail with once it is made.
pub const EncodeRowsError = encode_.RowsError;
/// Write a whole image as a PNG.
pub const encode = encode_.encode;
/// Write a PNG row by row.
pub const Encoder = encode_.Encoder;
/// The image an `Encoder` writes.
pub const Shape = encode_.Shape;

/// Write an animation, a whole picture for each frame.
pub const AnimationEncoder = animate_.Encoder;
pub const EncodeInitError = encode_.DescribeError;
pub const EncodeFrameError = animate_.FrameError;
pub const EncodeFinishError = animate_.FinishError;
/// Times an animation plays, 0 for ever.
pub const Loops = encode_.Loops;

test {
    _ = @import("png/filter.zig");
    _ = @import("png/chunks.zig");
    _ = @import("png/text.zig");
    _ = decode_;
    _ = encode_;
    _ = animate_;
}
