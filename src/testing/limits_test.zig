//! What a decoder holds against its limits: an image `decode` gives is the
//! caller's, so a decoder that gave one gives the next under the limits that
//! held the first, after a call that was refused or canceled too.

const std = @import("std");
const testing = std.testing;
const aperture = @import("../aperture.zig");
const shakedown = @import("shakedown");

/// The file a corpus (name, file, verdict records after its header) holds under `name`.
fn record(corpus: []const u8, name: []const u8) []const u8 {
    var body = corpus[std.mem.find(u8, corpus, "\n\n").? + 2 ..];
    while (body.len > 0) {
        var fields: [3][]const u8 = undefined;
        for (&fields) |*f| {
            const n = std.mem.readInt(u32, body[0..4], .little);
            f.* = body[4..][0..n];
            body = body[4 + n ..];
        }
        if (std.mem.eql(u8, fields[0], name)) return fields[1];
    }
    std.debug.panic("no record {s} in the corpus", .{name});
}

/// Whether a new decoder's first `decode` of `file` gives its image within
/// `memory` bytes.
fn fits(comptime Decoder: type, file: []const u8, memory: usize) !bool {
    var r: std.Io.Reader = .fixed(file);
    var d = Decoder.init(testing.allocator, &r, .{ .limits = .{ .memory = .fromRaw(memory) } }) catch |err| switch (err) {
        error.TooLarge => return false,
        else => return err,
    };
    defer d.deinit();
    var image = d.decode(testing.io, .rgba8) catch |err| switch (err) {
        error.TooLarge => return false,
        else => return err,
    };
    image.deinit();
    return true;
}

/// The least memory limit one `decode` of `file` gives its image within.
fn least(comptime Decoder: type, file: []const u8) !usize {
    var refused: usize = 0;
    var held: usize = 1 << 26;
    try testing.expect(try fits(Decoder, file, held));
    while (held - refused > 1) {
        const limit = refused + (held - refused) / 2;
        if (try fits(Decoder, file, limit)) held = limit else refused = limit;
    }
    return held;
}

const webps = [_][]const u8{ "16x16-smooth-noisy-lossless", "16x16-smooth-noisy-lossy", "anim-mux-0-27x27-6" };

/// Every `decode` of one decoder gives its image within the memory the first
/// takes.
fn everyDecode(comptime Decoder: type, file: []const u8) !void {
    var r: std.Io.Reader = .fixed(file);
    var d: Decoder = try .init(testing.allocator, &r, .{ .limits = .{ .memory = .fromRaw(try least(Decoder, file)) } });
    defer d.deinit();
    for (0..5) |_| {
        var image = try d.decode(testing.io, .rgba8);
        image.deinit();
    }
}

test "every decode of a decoder gives its image within the memory the first takes" {
    for (webps) |name| try everyDecode(aperture.webp.Decoder, record(@embedFile("webp.corpus"), name));
    try everyDecode(aperture.gif.Decoder, record(@embedFile("gif.corpus"), "animated-red-blue"));
    try everyDecode(aperture.jpeg.Decoder, record(@embedFile("jpeg.corpus"), "testorig-422-baseline-q100"));
}

test "webp: decode gives its image within the memory it takes after a canceled call, and after one short of memory" {
    for (webps) |name| {
        const file = record(@embedFile("webp.corpus"), name);
        const limits: aperture.Limits = .{ .memory = .fromRaw(try least(aperture.webp.Decoder, file)) };
        var cancel: u32 = 1;
        while (true) : (cancel += 1) {
            const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{.{
                .at = .{ .nth = .{ .call = .checkCancel, .n = cancel } },
                .fault = .cancel,
            }} });
            defer fio.deinit();
            var r: std.Io.Reader = .fixed(file);
            var d: aperture.webp.Decoder = try .init(testing.allocator, &r, .{ .limits = limits });
            defer d.deinit();
            var first = d.decode(fio.io(), .rgba8) catch |err| {
                try testing.expectEqual(error.Canceled, err);
                var again = try d.decode(testing.io, .rgba8);
                again.deinit();
                continue;
            };
            first.deinit();
            break;
        }
        try testing.expect(cancel > 1);

        // Every allocation of the decode refused in turn, those `init` makes aside.
        var refused: usize = 0;
        while (true) : (refused += 1) {
            var failing: testing.FailingAllocator = .init(testing.allocator, .{});
            var r: std.Io.Reader = .fixed(file);
            var d: aperture.webp.Decoder = try .init(failing.allocator(), &r, .{ .limits = limits });
            defer d.deinit();
            failing.fail_index = failing.alloc_index + refused;
            var first = d.decode(testing.io, .rgba8) catch |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                failing.fail_index = std.math.maxInt(usize);
                var again = try d.decode(testing.io, .rgba8);
                again.deinit();
                continue;
            };
            first.deinit();
            break;
        }
        try testing.expect(refused > 1);
    }
}

test "webp: decode starts an animation again with the whole of the work limit" {
    const file = record(@embedFile("webp.corpus"), "anim-mux-0-27x27-6");
    var r: std.Io.Reader = .fixed(file);
    var probe: aperture.webp.Decoder = try .init(testing.allocator, &r, .{});
    const info = probe.info();
    probe.deinit();
    // The work of every frame, once.
    const work = @as(u64, info.width.raw()) * info.height.raw() * info.frames.?;
    var r2: std.Io.Reader = .fixed(file);
    var d: aperture.webp.Decoder = try .init(testing.allocator, &r2, .{ .limits = .{ .work = .fromRaw(work) } });
    defer d.deinit();
    for (0..3) |_| {
        var image = try d.decode(testing.io, .rgba8);
        defer image.deinit();
        var frames: u32 = 1;
        while (try d.nextFrame(testing.io, image.mutable())) |_| frames += 1;
        try testing.expectEqual(info.frames.?, frames);
    }
}
