//! Specialized encodings used in some OSC protocols.
const std = @import("std");

/// Kitty defines "Escape code safe UTF-8" as valid UTF-8 with the
/// additional requirement of not containing any C0 escape codes
/// (0x00-0x1f), DEL (0x7f) and C1 escape codes (0x80-0x9f).
///
/// Used by OSC 66 (text sizing) and OSC 99 (Kitty notifications).
///
/// See: https://sw.kovidgoyal.net/kitty/desktop-notifications/#safe-utf8
pub fn isSafeUtf8(s: []const u8) bool {
    const utf8 = std.unicode.Utf8View.init(s) catch {
        @branchHint(.cold);
        return false;
    };

    var it = utf8.iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        0x00...0x1f, 0x7f, 0x80...0x9f => {
            @branchHint(.cold);
            return false;
        },
        else => {},
    };

    return true;
}

test isSafeUtf8 {
    const testing = std.testing;

    try testing.expect(isSafeUtf8("Hello world!"));
    try testing.expect(isSafeUtf8("安全的ユニコード☀️"));
    try testing.expect(!isSafeUtf8("No linebreaks\nallowed"));
    try testing.expect(!isSafeUtf8("\x07no bells"));
    try testing.expect(!isSafeUtf8("\x1b]9;no OSCs\x1b\\\x1b[m"));
    try testing.expect(!isSafeUtf8("\x9f8-bit escapes are clever, but no"));
}

/// Decode standard base64 text into `buf` and return the part of `buf` it
/// fills. Padding is optional, but it must be correct if present.
///
/// Returns `error.TooLong` if the text doesn't fit, and
/// `error.InvalidText` if it isn't base64 or isn't escape code safe UTF-8
/// (see `isSafeUtf8`).
///
/// Used by OSC 7501 (program status) and OSC 7577 (program resume).
pub fn decodeBase64SafeUtf8(
    encoded: []const u8,
    buf: []u8,
) error{ InvalidText, TooLong }![]const u8 {
    const decoder = if (std.mem.endsWith(u8, encoded, "="))
        std.base64.standard.Decoder
    else
        std.base64.standard_no_pad.Decoder;

    const len = decoder.calcSizeForSlice(encoded) catch
        return error.InvalidText;
    if (len > buf.len) return error.TooLong;

    const decoded = buf[0..len];
    decoder.decode(decoded, encoded) catch return error.InvalidText;
    if (!isSafeUtf8(decoded)) return error.InvalidText;
    return decoded;
}

/// An iterator over the `key=value` pairs in `buf`, which are separated by
/// `delimiter`. Each value is everything after the first `=` of its pair,
/// or null if the pair has no `=`. Keys and values are slices of `buf`.
///
/// Example:
///
/// ```zig
/// var pairs: encoding.KV = .init("a=1:b:c=x=y", ':');
/// pairs.next(); // .{ "a", "1" }
/// pairs.next(); // .{ "b", null }
/// pairs.next(); // .{ "c", "x=y" }
/// pairs.next(); // null
/// ```
///
/// Used by OSC 21 (Kitty color), OSC 7501 (program status) and OSC 7577
/// (program resume).
pub const KV = struct {
    it: std.mem.SplitIterator(u8, .scalar),

    pub fn init(buf: []const u8, delimiter: u8) KV {
        return .{ .it = std.mem.splitScalar(
            u8,
            buf,
            delimiter,
        ) };
    }

    /// Return the next key and value, or null when there are no pairs
    /// left. Out of line so that a parser looping over the pairs several
    /// times shares one copy of the code.
    pub noinline fn next(self: *KV) ?struct { []const u8, ?[]const u8 } {
        const pair = self.it.next() orelse return null;
        const key, const value = std.mem.cutScalar(u8, pair, '=') orelse
            return .{ pair, null };
        return .{ key, value };
    }
};

test KV {
    const testing = std.testing;
    const cases: []const struct {
        data: []const u8,
        want: []const struct { []const u8, ?[]const u8 },
    } = &.{
        .{ .data = "", .want = &.{.{ "", null }} },
        .{ .data = "a=1", .want = &.{.{ "a", "1" }} },
        .{ .data = "a=", .want = &.{.{ "a", "" }} },
        .{ .data = "=1", .want = &.{.{ "", "1" }} },
        .{ .data = "a", .want = &.{.{ "a", null }} },
        .{ .data = "a=x=y", .want = &.{.{ "a", "x=y" }} },
        .{ .data = "a=1:b:c=", .want = &.{ .{ "a", "1" }, .{ "b", null }, .{ "c", "" } } },
        .{ .data = "a=1::b=2", .want = &.{ .{ "a", "1" }, .{ "", null }, .{ "b", "2" } } },
        .{ .data = ":", .want = &.{ .{ "", null }, .{ "", null } } },
    };
    for (cases) |case| {
        var pairs: KV = .init(case.data, ':');
        for (case.want) |want| {
            const got = pairs.next().?;
            try testing.expectEqualStrings(want[0], got[0]);
            try testing.expectEqualDeep(want[1], got[1]);
        }
        try testing.expect(pairs.next() == null);
    }
}
