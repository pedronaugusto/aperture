//! PNG's text chunks (PNG third edition, 11.3.3): tEXt and zTXt, in Latin-1,
//! and iTXt, in UTF-8 with a language. aperture gives and takes UTF-8.

const std = @import("std");
const chunks = @import("chunks.zig");
const Info = @import("../Info.zig");

/// The keyword of the iTXt chunk that holds an XMP packet.
pub const xmp_keyword = "XML:com.adobe.xmp";

/// The longest keyword, in Latin-1's bytes.
pub const max_keyword = 79;

/// Whether a chunk is one of the three.
pub fn is(t: chunks.Type) bool {
    return chunks.is(t, "tEXt") or chunks.is(t, "zTXt") or chunks.is(t, "iTXt");
}

/// A text chunk's data, taken apart and not decoded.
pub const Stored = struct {
    /// Latin-1, 1 to 79 bytes.
    keyword: []const u8,
    language: []const u8 = "",
    /// The keyword in that language, in UTF-8.
    translated: []const u8 = "",
    text: []const u8,
    /// `text` is a zlib stream.
    compressed: bool = false,
    /// `text` is UTF-8, else Latin-1.
    utf8: bool = false,
};

/// `raw`, the data of a chunk that `is` one of the three; null where it is
/// not laid out as PNG has it.
pub fn parse(t: chunks.Type, raw: []const u8) ?Stored {
    const keyword, const rest = split(raw) orelse return null;
    if (keyword.len == 0 or keyword.len > max_keyword) return null;
    if (chunks.is(t, "tEXt")) return .{ .keyword = keyword, .text = rest };
    if (chunks.is(t, "zTXt")) {
        // Method 0, zlib, is the one there is.
        if (rest.len == 0 or rest[0] != 0) return null;
        return .{ .keyword = keyword, .text = rest[1..], .compressed = true };
    }
    if (rest.len < 2 or rest[0] > 1 or (rest[0] == 1 and rest[1] != 0)) return null;
    const language, const after = split(rest[2..]) orelse return null;
    const translated, const text = split(after) orelse return null;
    if (!isLanguage(language) or !std.unicode.utf8ValidateSlice(translated)) return null;
    return .{ .keyword = keyword, .language = language, .translated = translated, .text = text, .compressed = rest[0] == 1, .utf8 = true };
}

/// What stands before the first zero byte, and what after it.
fn split(bytes: []const u8) ?struct { []const u8, []const u8 } {
    const at = std.mem.findScalar(u8, bytes, 0) orelse return null;
    return .{ bytes[0..at], bytes[at + 1 ..] };
}

/// Whether `s` has only what a language tag (BCP 47) is made of.
fn isLanguage(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return true;
}

/// The bytes `latin` takes in UTF-8.
pub fn utf8Len(latin: []const u8) usize {
    var n = latin.len;
    for (latin) |c| n += c >> 7;
    return n;
}

/// `latin` as UTF-8 into the start of `out`, which holds `utf8Len` of it.
pub fn toUtf8(latin: []const u8, out: []u8) void {
    var at: usize = 0;
    for (latin) |c| {
        if (c < 0x80) {
            out[at] = c;
            at += 1;
        } else {
            out[at..][0..2].* = .{ 0xC0 | (c >> 6), 0x80 | (c & 0x3F) };
            at += 2;
        }
    }
}

/// `utf8` as Latin-1 into the start of `out`, no shorter than it; null where
/// it is not UTF-8 or has a character Latin-1 lacks.
pub fn toLatin(utf8: []const u8, out: []u8) ?[]u8 {
    var at: usize = 0;
    var i: usize = 0;
    while (i < utf8.len) : (at += 1) {
        const c = utf8[i];
        if (c < 0x80) {
            out[at] = c;
            i += 1;
        } else {
            // 0x80 to 0xFF are the two leading bytes 0xC2 and 0xC3.
            if (c & 0xFE != 0xC2 or i + 1 == utf8.len or utf8[i + 1] & 0xC0 != 0x80) return null;
            out[at] = (c << 6) | (utf8[i + 1] & 0x3F);
            i += 2;
        }
    }
    return out[0..at];
}

/// `keyword` in Latin-1 into `out`; null where PNG does not take it: 1 to 79
/// printable characters, no space at either end and no two together.
pub fn keywordOf(keyword: []const u8, out: *[2 * max_keyword]u8) ?[]const u8 {
    if (keyword.len == 0 or keyword.len > out.len) return null;
    const latin = toLatin(keyword, out) orelse return null;
    if (latin.len > max_keyword) return null;
    var before: u8 = ' ';
    for (latin) |c| {
        if (c < 32 or (c > 126 and c < 161) or (c == ' ' and before == ' ')) return null;
        before = c;
    }
    return if (before == ' ') null else latin;
}

/// Whether PNG takes `t` as it is: its keyword (`keywordOf`) and not XMP's,
/// which is written of itself; a language tag; and UTF-8 without a zero byte.
pub fn writable(t: Info.Text) bool {
    var latin: [2 * max_keyword]u8 = undefined;
    if (keywordOf(t.keyword, &latin) == null or std.mem.eql(u8, t.keyword, xmp_keyword)) return false;
    return isLanguage(t.language) and isText(t.translated) and isText(t.text);
}

/// UTF-8 without a zero byte.
pub fn isText(s: []const u8) bool {
    return std.mem.findScalar(u8, s, 0) == null and std.unicode.utf8ValidateSlice(s);
}

test "each chunk is taken apart as PNG lays it out, or not at all" {
    const testing = std.testing;
    const t = parse("tEXt".*, "Title\x00a\x00b").?;
    try testing.expectEqualStrings("Title", t.keyword);
    try testing.expectEqualStrings("a\x00b", t.text);
    try testing.expect(!t.compressed and !t.utf8);
    const z = parse("zTXt".*, "K\x00\x00zz").?;
    try testing.expectEqualStrings("zz", z.text);
    try testing.expect(z.compressed and !z.utf8);
    const i = parse("iTXt".*, "K\x00\x01\x00pt-BR\x00Chave\x00zz").?;
    try testing.expectEqualStrings("pt-BR", i.language);
    try testing.expectEqualStrings("Chave", i.translated);
    try testing.expectEqualStrings("zz", i.text);
    try testing.expect(i.compressed and i.utf8);
    try testing.expect(!parse("iTXt".*, "K\x00\x00\x07\x00\x00").?.compressed);

    // No keyword, none that ends, one too long.
    const k80: [80]u8 = @splat('k');
    try testing.expect(parse("tEXt".*, "\x00a") == null);
    try testing.expect(parse("tEXt".*, "abc") == null);
    try testing.expect(parse("tEXt".*, &(k80 ++ [1]u8{0})) == null);
    try testing.expect(parse("tEXt".*, k80[1..] ++ [1]u8{0}) != null);
    // A method PNG does not define; every field cut short.
    try testing.expect(parse("zTXt".*, "K\x00\x01zz") == null);
    try testing.expect(parse("iTXt".*, "K\x00\x01\x01\x00\x00") == null);
    try testing.expect(parse("iTXt".*, "K\x00\x02\x00\x00\x00") == null);
    for ([_][]const u8{ "K\x00", "K\x00\x00", "K\x00\x00\x00", "K\x00\x00\x00en", "K\x00\x00\x00en\x00x" }) |cut| try testing.expect(parse("iTXt".*, cut) == null);
    // A language that is none, a translation that is no UTF-8.
    try testing.expect(parse("iTXt".*, "K\x00\x00\x00e n\x00\x00") == null);
    try testing.expect(parse("iTXt".*, "K\x00\x00\x00en\x00\xff\x00") == null);
}

test "Latin-1 to UTF-8 and back, every byte; what Latin-1 lacks has none" {
    const testing = std.testing;
    var all: [256]u8 = undefined;
    for (&all, 0..) |*b, i| b.* = @intCast(i);
    var utf8: [384]u8 = undefined;
    try testing.expectEqual(@as(usize, 384), utf8Len(&all));
    toUtf8(&all, &utf8);
    try testing.expect(std.unicode.utf8ValidateSlice(&utf8));
    var back: [384]u8 = undefined;
    try testing.expectEqualSlices(u8, &all, toLatin(&utf8, &back).?);
    for ([_][]const u8{ "\u{100}", "\u{20AC}", "\xc3", "\xc3a", "\x80", "\xc0\x80" }) |s| try testing.expect(toLatin(s, &back) == null);
}

test "a keyword is PNG's, or refused" {
    const testing = std.testing;
    var buf: [2 * max_keyword]u8 = undefined;
    const letters: [80]u8 = @splat('a');
    const pairs: [80][2]u8 = @splat("é".*);
    const accents: *const [160]u8 = @ptrCast(&pairs);
    try testing.expectEqualStrings("Creation Time", keywordOf("Creation Time", &buf).?);
    try testing.expectEqualStrings("\xe9t\xe9", keywordOf("été", &buf).?);
    try testing.expect(keywordOf(accents[2..], &buf) != null);
    for ([_][]const u8{ "", " a", "a ", "a  b", "a\nb", "a\u{A0}b", "\u{20AC}", &letters, accents }) |bad| try testing.expect(keywordOf(bad, &buf) == null);
    try testing.expect(writable(.{ .keyword = "a", .text = "\u{20AC}", .language = "pt-BR", .translated = "ã" }));
    try testing.expect(!writable(.{ .keyword = xmp_keyword, .text = "" }));
    try testing.expect(!writable(.{ .keyword = "a", .text = "b\x00" }));
    try testing.expect(!writable(.{ .keyword = "a", .text = "\xff" }));
    try testing.expect(!writable(.{ .keyword = "a", .text = "", .language = "pt_BR" }));
}
