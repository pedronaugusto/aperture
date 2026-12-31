//! What one decode may spend, each charged before it is spent: a header
//! that asks for more is `TooLarge` before its pixels are allocated, and a
//! frame, scan or metadata block past them is `TooLarge` when it is read.

const aegis = @import("aegis");

/// The unit pixel limits count.
pub const Pixel = struct {};
/// The unit frame limits count.
pub const Frame = struct {};
/// The unit scan limits count.
pub const Scan = struct {};

/// Pixels in one frame (width times height).
pixels: aegis.units.Count(Pixel, u64) = .fromRaw(1 << 28),
/// Output pixels across every frame, composited canvases included; of an OpenEXR
/// the samples of all its channels, four to a pixel.
work: aegis.units.Count(Pixel, u64) = .fromRaw(1 << 32),
/// Every allocation together. What an animation's frame is decoded through
/// is given back once it is composited, and an image `decode` gives once it
/// is the caller's.
memory: aegis.units.Bytes(usize) = .literal("1GiB"),
/// An animation's frames, or an ICO's pictures.
frames: aegis.units.Count(Frame, u32) = .fromRaw(1 << 16),
/// JPEG scans; encoders write about ten for a progressive file, at most one
/// a component for a sequential one.
scans: aegis.units.Count(Scan, u16) = .fromRaw(64),
/// The ICC profile and EXIF read, which the decoder keeps for `info`: a
/// PNG's profile inflated, and each of its eXIf chunks; a JPEG's APP1 and
/// APP2 segments, all together. A PNG's texts and XMP, inflated, are held to it
/// all together too, and what does not fit is left out. A WebP's are its file's, held to `memory`.
metadata: aegis.units.Bytes(u32) = .literal("16MiB"),
