//! JPEG decoding: baseline, extended and progressive Huffman-coded 8-bit
//! JPEG, gray, YCbCr, RGB, CMYK and YCCK, with restart intervals, decoded
//! to libjpeg-turbo's samples bit for bit (its islow IDCT, block smoothing
//! of progressive files whose later scans are missing, fancy upsampling
//! and colour conversion), whole or at a half, a quarter or an eighth of the
//! size. JPEG encoding: gray, 4:4:4, 4:2:2, 4:4:0, 4:2:0 and 4:1:1, baseline
//! or progressive, to libjpeg-turbo's files byte for byte.

const decode_ = @import("jpeg/decode.zig");

/// Reads a JPEG: every segment up to the first scan's header at `init`,
/// then the scans.
pub const Decoder = decode_.Decoder;
pub const DecodeOptions = decode_.Options;
pub const Scale = decode_.Scale;
pub const InitError = decode_.InitError;
pub const ReadError = decode_.ReadError;
/// The component samples libjpeg-turbo gives (`Decoder.samples`).
pub const Samples = decode_.Samples;

const encode_ = @import("jpeg/encode.zig");

/// Write an image as a JPEG, baseline or progressive, byte for byte as
/// libjpeg-turbo compresses it.
pub const encode = encode_.encode;
pub const EncodeOptions = encode_.Options;
pub const EncodeError = encode_.Error;
pub const Subsampling = encode_.Subsampling;
pub const Restart = encode_.Restart;

const transform_ = @import("jpeg/transform.zig");

/// Turn, mirror or cut a JPEG without loss, from a reader to a writer.
pub const transform = transform_.transform;
pub const TransformOptions = transform_.Options;
pub const TransformError = transform_.Error;
pub const TransformEdge = transform_.Edge;
pub const TransformMetadata = transform_.Metadata;

/// The optimal Huffman table of symbol counts, as libjpeg-turbo's
/// jpeg_gen_optimal_table makes it (for testing against it).
pub const optimalTable = @import("jpeg/entropy.zig").optimal;

test {
    _ = @import("jpeg/markers.zig");
    _ = @import("jpeg/huffman.zig");
    _ = @import("jpeg/idct.zig");
    _ = @import("jpeg/colour.zig");
    _ = @import("jpeg/smooth.zig");
    _ = @import("jpeg/fdct.zig");
    _ = @import("jpeg/entropy.zig");
    _ = encode_;
    _ = transform_;
    _ = decode_;
}
