//! A strip or a tile of a TIFF unpacked: its compression undone, its samples put
//! in little-endian order, and what a predictor took from them added.

const std = @import("std");
const aegis = @import("aegis");
const warp = @import("warp");
const directory = @import("directory.zig");
const fax = @import("fax.zig");

pub const Error = error{
    /// The compressed bytes break their coding's rules, or decode to less than the
    /// block.
    Invalid,
    /// LZW as versions of TIFF before 5 had it, its codes from the lowest bit.
    Unsupported,
    /// Stored as they are, there are fewer than the block has.
    Truncated,
};

/// What a block comes to: `rows` rows, each of `across` pixels of `step` samples.
pub const Shape = struct {
    across: u32,
    rows: u32,
    step: usize,

    /// A row's bytes: whole ones.
    pub fn rowBytes(s: Shape, bits: u8) usize {
        return @intCast((@as(u64, s.across) * s.step * bits + 7) / 8);
    }
};

/// `in` into the whole of `out`, for every compression but JPEG's. `lzw` is
/// room for one that is LZW.
pub fn unpack(page: *const directory.Page, in: []const u8, out: []u8, shape: Shape, lzw: ?*warp.lzw.Decompress) Error!void {
    switch (page.compression) {
        .none => {
            if (in.len < out.len) return error.Truncated;
            @memcpy(out, in[0..out.len]);
        },
        .packbits => try packbits(in, out),
        .deflate, .deflate_old => try inflated(in, out),
        .lzw => try decompressed(in, out, lzw orelse aegis.assert.never("a page of LZW is read with room for it")),
        .ccitt_rows => try fax.decode(in, out, shape.across, shape.rows, .rows),
        .ccitt_group3 => try fax.decode(in, out, shape.across, shape.rows, .{ .group3 = .{ .mixed = page.mixed } }),
        .ccitt_group4 => try fax.decode(in, out, shape.across, shape.rows, .group4),
        .jpeg => aegis.assert.never("a JPEG's blocks are read by its decoder"),
        _ => aegis.assert.never("a page of no compression known is refused (Page.read)"),
    }
}

/// Runs of a byte, and bytes as they are, each after how many.
fn packbits(in: []const u8, out: []u8) Error!void {
    var from: usize = 0;
    var at: usize = 0;
    while (at < out.len) {
        if (from >= in.len) return error.Invalid;
        const head: usize = in[from];
        from += 1;
        if (head == 128) continue;
        const run = head > 128;
        // A run may go on past the block, as some writers' do.
        const n = @min(if (run) 257 - head else head + 1, out.len - at);
        if (run) {
            if (from >= in.len) return error.Invalid;
            @memset(out[at..][0..n], in[from]);
            from += 1;
        } else {
            if (n > in.len - from) return error.Invalid;
            @memcpy(out[at..][0..n], in[from..][0..n]);
            from += n;
        }
        at += n;
    }
}

/// One zlib stream, as far as `out` goes.
fn inflated(in: []const u8, out: []u8) Error!void {
    var stream = warp.Inflate.Contiguous.init(out, .{ .accept = .zlib }) catch aegis.assert.never("zlib with the default window, valid options");
    var at: usize = 0;
    while (true) {
        const step = stream.decode(in[at..], out.len +| 1) catch return error.Invalid;
        at += step.in_len;
        if (stream.written().len == out.len) return;
        switch (step.status) {
            .done, .need_input => return error.Invalid,
            .output_full, .block_end, .member_end => {},
        }
    }
}

/// LZW, as far as `out` goes: some writers leave out the end's code.
fn decompressed(in: []const u8, out: []u8, lzw: *warp.lzw.Decompress) Error!void {
    if (in.len >= 2 and in[0] == 0 and in[1] & 1 != 0) return error.Unsupported;
    lzw.reset();
    const step = lzw.decode(in, out) catch return error.Invalid;
    if (step.out_len < out.len) return error.Invalid;
}

/// The samples of a block of integers, or of floats, made little-endian and
/// whole. `held` is room for a row.
pub fn restore(page: *const directory.Page, endian: std.lang.Endian, out: []u8, shape: Shape, held: []u8) void {
    const row_bytes = shape.rowBytes(page.bits);
    if (page.predictor == .float) {
        const width = page.bits / 8;
        var rest = out;
        while (rest.len > 0) : (rest = rest[row_bytes..]) {
            for (shape.step..row_bytes) |i| rest[i] +%= rest[i - shape.step];
            joined(rest[0..row_bytes], width, held[0..row_bytes]);
        }
        return;
    }
    if (endian == .big and page.bits >= 16) switch (page.bits) {
        inline 16, 32, 64 => |bits| {
            const T = @Int(.unsigned, bits);
            var rest = out;
            while (rest.len > 0) : (rest = rest[@sizeOf(T)..]) std.mem.writeInt(T, rest[0..@sizeOf(T)], std.mem.readInt(T, rest[0..@sizeOf(T)], .big), .little);
        },
        else => aegis.assert.never("samples past 8 bits that are whole bytes are of 16, 32 or 64 (Page.read)"),
    };
    if (page.predictor == .horizontal) switch (page.bits) {
        inline 8, 16, 32, 64 => |bits| {
            const T = @Int(.unsigned, bits);
            const n = @sizeOf(T);
            var rest = out;
            while (rest.len > 0) : (rest = rest[row_bytes..]) {
                var at = shape.step * n;
                while (at < row_bytes) : (at += n) {
                    const before = std.mem.readInt(T, rest[at - (shape.step * n) ..][0..n], .little);
                    std.mem.writeInt(T, rest[at..][0..n], before +% std.mem.readInt(T, rest[at..][0..n], .little), .little);
                }
            }
        },
        else => aegis.assert.never("a predictor is of samples of 8, 16, 32 or 64 bits (Page.read)"),
    };
}

/// A row whose samples' highest bytes stand first, all of them, then the next:
/// each sample's put together. `held` is as long.
fn joined(row: []u8, width: usize, held: []u8) void {
    @memcpy(held, row);
    const count = row.len / width;
    for (0..count) |i| for (row[i * width ..][0..width], 0..) |*b, k| {
        b.* = held[((width - 1 - k) * count) + i];
    };
}

test "PackBits' own example, and one that ends early" {
    const testing = std.testing;
    const coded = "\xFE\xAA\x02\x80\x00\x2A\xFD\xAA\x03\x80\x00\x2A\x22\xF7\xAA";
    const want = "\xAA\xAA\xAA\x80\x00\x2A\xAA\xAA\xAA\xAA\x80\x00\x2A\x22\xAA\xAA\xAA\xAA\xAA\xAA\xAA\xAA\xAA\xAA";
    var out: [want.len]u8 = undefined;
    try packbits("\x80" ++ coded, &out);
    try testing.expectEqualSlices(u8, want, &out);
    for (0..coded.len) |n| try testing.expectError(error.Invalid, packbits(coded[0..n], &out));
}
