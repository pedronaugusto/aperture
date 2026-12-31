//! JPEG's byte stream: markers, the segments after them, and the
//! entropy-coded bytes between them (0xFF stuffed as 0xFF 0x00, a marker
//! ending them), read through the caller's reader with the offset kept for
//! the diagnostic.

const std = @import("std");
const Io = std.Io;
const Diagnostic = @import("../Diagnostic.zig");

pub const soi = 0xD8;
pub const eoi = 0xD9;
pub const sos = 0xDA;
pub const dqt = 0xDB;
pub const dri = 0xDD;
pub const dht = 0xC4;
pub const dac = 0xCC;
pub const dnl = 0xDC;
pub const com = 0xFE;
pub const tem = 0x01;

/// What an APP1 segment holds before an XMP packet (XMP's part 3, 1.1.3).
pub const xmp_tag = "http://ns.adobe.com/xap/1.0/\x00";

/// The most pixels along a side, read or written: libjpeg's
/// JPEG_MAX_DIMENSION, under the 65535 a frame header can say.
pub const max_side = 65500;

pub fn isRst(m: u8) bool {
    return m >= 0xD0 and m <= 0xD7;
}

pub fn isApp(m: u8) bool {
    return m >= 0xE0 and m <= 0xEF;
}

pub const Source = struct {
    in: *Io.Reader,
    diagnostic: ?*Diagnostic,
    /// The input's bytes read.
    offset: u64 = 0,
    /// A marker met while reading entropy-coded bytes, not yet handled.
    marker: ?u8 = null,

    /// `err`, with the diagnostic set to `reason` at byte `at`.
    pub fn fail(s: *const Source, err: anytype, reason: Diagnostic.Reason, at: u64) @TypeOf(err) {
        if (s.diagnostic) |p| p.* = .{ .offset = .fromRaw(at), .reason = reason };
        return err;
    }

    pub fn byte(s: *Source) error{ Truncated, ReadFailed }!u8 {
        const b = s.in.takeByte() catch |err| return switch (err) {
            error.EndOfStream => s.fail(error.Truncated, .truncated, s.offset),
            error.ReadFailed => error.ReadFailed,
        };
        s.offset += 1;
        return b;
    }

    pub fn word(s: *Source) error{ Truncated, ReadFailed }!u16 {
        const hi = try s.byte();
        return (@as(u16, hi) << 8) | try s.byte();
    }

    pub fn take(s: *Source, buf: []u8) error{ Truncated, ReadFailed }!void {
        s.in.readSliceAll(buf) catch |err| return switch (err) {
            error.EndOfStream => s.fail(error.Truncated, .truncated, s.offset),
            error.ReadFailed => error.ReadFailed,
        };
        s.offset += buf.len;
    }

    pub fn skip(s: *Source, n: usize) error{ Truncated, ReadFailed }!void {
        s.in.discardAll(n) catch |err| return switch (err) {
            error.EndOfStream => s.fail(error.Truncated, .truncated, s.offset),
            error.ReadFailed => error.ReadFailed,
        };
        s.offset += n;
    }

    /// The next marker, after any 0xFF fill bytes: a marker met in
    /// entropy-coded data first. Any other byte before it is extraneous,
    /// which libjpeg warns of and aperture refuses.
    pub fn nextMarker(s: *Source) error{ Invalid, Truncated, ReadFailed }!u8 {
        if (s.marker) |m| {
            s.marker = null;
            return m;
        }
        const at = s.offset;
        if (try s.byte() != 0xFF) return s.fail(error.Invalid, .jpeg_marker, at);
        while (true) {
            const c = try s.byte();
            if (c == 0xFF) continue;
            // 0xFF 0x00 is stuffed data, not a marker: extraneous here.
            if (c == 0) return s.fail(error.Invalid, .jpeg_marker, at);
            return c;
        }
    }

    /// The next `n` entropy-coded bytes (1 to 8) as `n` calls of
    /// `entropyByte` give them, the first the most significant; null, and
    /// nothing read, where the reader holds too few or a 0xFF is among them.
    pub fn entropyBytes(s: *Source, n: u7) ?u64 {
        if (s.marker != null) return null;
        const ahead = s.in.buffered();
        if (ahead.len < 8) return null;
        const v = std.mem.readInt(u64, ahead[0..8], .big) >> @intCast(64 - 8 * n);
        // A byte of 0xFF: one that is 0 in the complement.
        const ones = 0x0101010101010101;
        if ((~v -% ones) & v & (ones << 7) != 0) return null;
        s.in.toss(n);
        s.offset += n;
        return v;
    }

    /// The next entropy-coded byte, or null once a marker ends them (the
    /// marker kept for `nextMarker`). 0xFF 0x00 is a 0xFF byte; 0xFF fill
    /// bytes before either are skipped, as libjpeg skips them.
    pub fn entropyByte(s: *Source) error{ Truncated, ReadFailed }!?u8 {
        if (s.marker != null) return null;
        const b = try s.byte();
        if (b != 0xFF) return b;
        while (true) {
            const c = try s.byte();
            if (c == 0xFF) continue;
            if (c == 0) return 0xFF;
            s.marker = c;
            return null;
        }
    }
};

test "entropy-coded bytes read at once are those read one by one, and none past a 0xFF" {
    const testing = std.testing;
    // 0xFE and 0x00 beside each other, where a borrow could pass for a 0xFF.
    const file = [_]u8{ 0xFE, 0x00, 0x7F, 0x80, 0xFE, 0x01, 0x00, 0x05, 0xFF, 0x00, 1, 2, 3, 4, 5, 6 };
    for (0..file.len) |start| for (1..9) |n| {
        var in: Io.Reader = .fixed(file[start..]);
        var s: Source = .{ .in = &in, .diagnostic = null };
        const stuffed = std.mem.findScalar(u8, file[start..][0..@min(n, file.len - start)], 0xFF) != null;
        if (file.len - start < 8 or stuffed) {
            try testing.expectEqual(@as(?u64, null), s.entropyBytes(@intCast(n)));
            try testing.expectEqual(@as(u64, 0), s.offset);
            continue;
        }
        var want: u64 = 0;
        for (file[start..][0..n]) |b| want = (want << 8) | b;
        try testing.expectEqual(want, s.entropyBytes(@intCast(n)).?);
        try testing.expectEqual(@as(u64, n), s.offset);
        try testing.expectEqualSlices(u8, file[start + n ..], in.buffered());
    };
}
