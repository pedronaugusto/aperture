//! GIF, both ways. Decoding, GIF87a and GIF89a: every frame composited onto the
//! canvas with its disposal and transparency, its delay, and the loop count;
//! as Wuffs decodes and composites them. Encoding, GIF89a: a still image, or
//! an animation given a whole picture at a time.

const decode_ = @import("gif/decode.zig");
const encode_ = @import("gif/encode.zig");

/// Reads a GIF: the logical screen and the blocks before the first image at
/// `init`, then each frame.
pub const Decoder = decode_.Decoder;
pub const DecodeOptions = decode_.Options;
pub const InitError = decode_.InitError;
pub const ReadError = decode_.ReadError;

/// How often an animation plays, and how a picture of many colours is brought
/// to a palette.
pub const EncodeOptions = encode_.Options;
/// Times an animation plays: 0 for ever, else 1 to 65536.
pub const Loops = encode_.Loops;
/// The size of an animation, its frames' too.
pub const Size = encode_.Size;
pub const EncodeError = encode_.Error;
pub const EncodeFrameError = encode_.FrameError;
/// Write an image as a GIF of one frame.
pub const encode = encode_.encode;
/// Writes an animation, a whole picture for each frame.
pub const Encoder = encode_.Encoder;
