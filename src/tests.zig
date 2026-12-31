//! Every test, from one root.

test {
    _ = @import("aperture.zig");
    _ = @import("testing/png_test.zig");
    _ = @import("testing/pngsuite_test.zig");
    _ = @import("testing/apng_test.zig");
    _ = @import("testing/gif_test.zig");
    _ = @import("testing/gif_encode_test.zig");
    _ = @import("testing/jpeg_test.zig");
    _ = @import("testing/jpeg_encode_test.zig");
    _ = @import("testing/jpeg_transform_test.zig");
    _ = @import("testing/webp_test.zig");
    _ = @import("testing/webp_encode_test.zig");
    _ = @import("testing/webp_lossy_test.zig");
    _ = @import("testing/png_animation_test.zig");
    _ = @import("testing/webp_animation_test.zig");
    _ = @import("testing/metadata_test.zig");
    _ = @import("testing/plain_test.zig");
    _ = @import("testing/qoi_test.zig");
    _ = @import("testing/pnm_test.zig");
    _ = @import("testing/tga_test.zig");
    _ = @import("testing/bmp_test.zig");
    _ = @import("testing/ico_test.zig");
    _ = @import("testing/hdr_test.zig");
    _ = @import("testing/exr_test.zig");
    _ = @import("testing/tiff_test.zig");
    _ = @import("testing/light_encode_test.zig");
    _ = @import("testing/properties_test.zig");
    _ = @import("testing/cancel_test.zig");
    _ = @import("testing/limits_test.zig");
    _ = @import("testing/info_test.zig");
}
