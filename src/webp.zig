//! WebP decoding, as libwebp decodes it: lossless (VP8L) and lossy (VP8,
//! with its ALPH alpha) images, and animations as WebPAnimDecoder
//! composites them, bit for bit. WebP encoding, images and
//! animations, lossless and lossy.

const decode_ = @import("webp/decode.zig");

/// Reads a WebP: the whole file and its container (an animation's chunks)
/// at `init`, then the image or its frames.
pub const Decoder = decode_.Decoder;
/// What a WebP's chunks say, its images read past.
pub const info = decode_.info;
pub const DecodeOptions = decode_.Options;
pub const InitError = decode_.InitError;
pub const ReadError = decode_.ReadError;

const encode_ = @import("webp/encode.zig");

/// Write an image as a WebP, lossless or lossy.
pub const encode = encode_.encode;
pub const EncodeOptions = encode_.Options;
pub const EncodeError = encode_.Error;
pub const EncodeMode = encode_.Mode;
pub const Quality = encode_.Quality;

/// Write an animation, a whole picture at a time.
pub const Encoder = encode_.Encoder;
pub const Size = encode_.Size;
pub const Loops = encode_.Loops;
pub const EncodeInitError = encode_.InitError;
pub const EncodeFrameError = encode_.FrameError;
pub const EncodeFinishError = encode_.FinishError;

test {
    _ = @import("webp/vp8l.zig");
    _ = @import("webp/vp8l/encode.zig");
    _ = @import("webp/vp8.zig");
    _ = @import("webp/vp8/encode.zig");
    _ = @import("webp/picture.zig");
    _ = @import("webp/alpha.zig");
    _ = @import("webp/container.zig");
    _ = @import("webp/demux.zig");
    _ = @import("webp/Said.zig");
    _ = decode_;
    _ = encode_;
}
