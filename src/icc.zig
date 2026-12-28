//! What aperture reads of an ICC profile before writing one beside pixels:
//! enough of its header (ICC.1:2022, 7.2) to say whether it is theirs.

const std = @import("std");
const PixelFormat = @import("pixel.zig").PixelFormat;

/// A profile's header, whose first field is the whole profile's length.
const header_len = 128;

/// Whether `profile` is a whole ICC profile for pixels in `f`: its length is
/// the one its header gives, its signature is there, and its data colour
/// space is RGB for a format of colour (`indexed8` too) or gray for a gray
/// one. A reader that applied any other would show other colours.
pub fn suits(profile: []const u8, f: PixelFormat) bool {
    if (profile.len < header_len) return false;
    if (std.mem.readInt(u32, profile[0..4], .big) != profile.len) return false;
    if (!std.mem.eql(u8, profile[36..40], "acsp")) return false;
    return std.mem.eql(u8, profile[16..20], if (f.hasColour()) "RGB " else "GRAY");
}

test "a profile suits pixels of its own colour space" {
    const testing = std.testing;
    var p: [132]u8 = @splat(0);
    p[3] = 132;
    p[16..20].* = "RGB ".*;
    p[36..40].* = "acsp".*;
    try testing.expect(suits(&p, .rgb8) and suits(&p, .bgra8_premultiplied) and suits(&p, .indexed8));
    try testing.expect(!suits(&p, .gray8) and !suits(&p, .graya16));
    p[16..20].* = "GRAY".*;
    try testing.expect(suits(&p, .graya8) and !suits(&p, .rgb16));
    p[16..20].* = "CMYK".*;
    try testing.expect(!suits(&p, .gray8) and !suits(&p, .rgb8));
    p[16..20].* = "RGB ".*;
    // Cut short, of another length than it says, and no profile at all.
    try testing.expect(!suits(p[0..127], .rgb8) and !suits(p[0..131], .rgb8) and !suits("", .rgb8));
    p[36] = 'A';
    try testing.expect(!suits(&p, .rgb8));
}
