//! A plain format's bytes, taken in order from the caller's reader, with
//! the offset kept for the diagnostic.

const std = @import("std");
const Io = std.Io;
const Diagnostic = @import("Diagnostic.zig");

const Source = @This();

in: *Io.Reader,
diagnostic: ?*Diagnostic,
/// The input's bytes read, or where in a file its first one lies.
offset: u64 = 0,

pub const Error = error{ Truncated, ReadFailed };

/// `err`, with the diagnostic set to `reason` at byte `at`.
pub fn fail(s: *const Source, err: anytype, reason: Diagnostic.Reason, at: u64) @TypeOf(err) {
    if (s.diagnostic) |p| p.* = .{ .offset = .fromRaw(at), .reason = reason };
    return err;
}

/// The next byte, or null at the input's end.
pub fn next(s: *Source) error{ReadFailed}!?u8 {
    const b = s.in.takeByte() catch |err| return switch (err) {
        error.EndOfStream => null,
        error.ReadFailed => error.ReadFailed,
    };
    s.offset += 1;
    return b;
}

pub fn byte(s: *Source) Error!u8 {
    return try s.next() orelse s.fail(error.Truncated, .truncated, s.offset);
}

/// Fills `out`.
pub fn take(s: *Source, out: []u8) Error!void {
    const n = try s.in.readSliceShort(out);
    s.offset += n;
    if (n < out.len) return s.fail(error.Truncated, .truncated, s.offset);
}

pub fn int(s: *Source, comptime T: type, endian: std.lang.Endian) Error!T {
    var b: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
    try s.take(&b);
    return std.mem.readInt(T, &b, endian);
}

/// The most bytes read past at once. The reader adds them to where it stands
/// in its buffer, and with a file's 32 bits of them that sum would pass a
/// `usize` of 32.
const max_skip = 1 << 30;

/// Reads past `n` bytes.
pub fn skip(s: *Source, n: u64) Error!void {
    var left = n;
    while (left > 0) {
        const some: usize = @intCast(@min(left, max_skip));
        s.in.discardAll(some) catch |err| return switch (err) {
            error.EndOfStream => s.fail(error.Truncated, .truncated, s.offset),
            error.ReadFailed => error.ReadFailed,
        };
        left -= some;
    }
    s.offset += n;
}

test "bytes are counted as they are taken, and an end inside a take is named" {
    const testing = std.testing;
    var diagnostic: Diagnostic = .{ .reason = .limit };
    var r: Io.Reader = .fixed("\x01\x02\x03\x04\x05\x06\x07");
    var s: Source = .{ .in = &r, .diagnostic = &diagnostic, .offset = 100 };
    try testing.expectEqual(@as(u16, 0x0201), try s.int(u16, .little));
    try s.skip(1);
    try testing.expectEqual(@as(u8, 4), try s.byte());
    try testing.expectEqual(@as(u64, 104), s.offset);
    var out: [4]u8 = undefined;
    try testing.expectError(error.Truncated, s.take(&out));
    try testing.expectEqual(@as(u64, 107), diagnostic.offset.raw());
    try testing.expectEqual(Diagnostic.Reason.truncated, diagnostic.reason);
    try testing.expectEqual(@as(?u8, null), try s.next());
    try testing.expectError(error.Truncated, s.byte());
    try testing.expectError(error.Truncated, s.skip(1));
}

test "a skip as long as any number a file has ends at the input's end, from anywhere in the buffer" {
    const testing = std.testing;
    for ([_]u64{ 8, std.math.maxInt(u32), std.math.maxInt(u64) }) |n| {
        var r: Io.Reader = .fixed("\x01\x02\x03\x04\x05\x06\x07");
        var diagnostic: Diagnostic = .{};
        var s: Source = .{ .in = &r, .diagnostic = &diagnostic };
        try s.skip(3);
        try testing.expectError(error.Truncated, s.skip(n));
        try testing.expectEqual(@as(u64, 3), diagnostic.offset.raw());
    }
}
