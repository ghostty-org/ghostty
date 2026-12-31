//! Hangul syllable composition, from section 3.12 of the Unicode Standard,
//! "Conjoining Jamo Behavior".
//!
//! Korean text can be encoded two ways. Each of the 11,172 modern syllables
//! has a precomposed code point in the Hangul Syllables block
//! (U+AC00..U+D7A3), and the same syllable can also be written as a sequence
//! of conjoining jamo: a leading consonant (L, U+1100..U+1112), a vowel
//! (V, U+1161..U+1175) and an optional trailing consonant
//! (T, U+11A8..U+11C2). The two are canonically equivalent.
//!
//! The precomposed syllables are laid out so that composition is arithmetic.
//! The Unicode Character Database does not list their decompositions, so
//! the formulas here are the only source of the mapping.

const std = @import("std");

// The constants as the standard names them.

/// The first precomposed syllable, U+AC00 (가).
const s_base = 0xAC00;

/// The first modern leading consonant, U+1100 (ᄀ).
const l_base = 0x1100;

/// The first modern vowel, U+1161 (ᅡ).
const v_base = 0x1161;

/// One before the first modern trailing consonant, U+11A8 (ᆨ). A trailing
/// consonant index of zero means "no trailing consonant", so U+11A7 itself
/// is never one.
const t_base = 0x11A7;

const l_count = 19;
const v_count = 21;

/// The 27 trailing consonants plus the "none" at index zero.
const t_count = 28;

/// The number of syllables that share a leading consonant.
const n_count = v_count * t_count;

/// The number of precomposed syllables, 11,172.
const s_count = l_count * n_count;

/// The precomposed syllable that a grapheme of conjoining jamo is
/// canonically equivalent to. `cp` is the grapheme's first code point and
/// `rest` the code points that follow it.
///
/// Two shapes compose:
///
///   - L V [T]: a leading consonant, a vowel and an optional trailing
///     consonant. The LV syllable is
///     `s_base + (l_index * v_count + v_index) * t_count`.
///   - LV T: a precomposed syllable with no trailing consonant, followed by
///     a trailing consonant. Adding the trailing consonant's index to an LV
///     syllable gives the LVT syllable. Canonical composition produces this
///     shape as an intermediate step, and text can arrive in it too.
///
/// Returns null unless the whole grapheme composes to a single syllable.
/// In particular it returns null for:
///
///   - a lone syllable or jamo, which has nothing to compose with;
///   - an LVT syllable followed by another trailing consonant;
///   - Old Hangul jamo, the fillers U+115F and U+1160, and the extended
///     jamo blocks, none of which have precomposed syllables;
///   - anything left over after one syllable, such as a second trailing
///     consonant or a combining mark.
pub fn composeSyllable(cp: u21, rest: []const u21) ?u21 {
    // First compose the leading consonant and the vowel, or take an LV
    // syllable that is already composed.
    const lv: u21, const tail: []const u21 = if (cp >= l_base and cp < l_base + l_count) lv: {
        if (rest.len == 0) return null;
        const v = rest[0];
        if (v < v_base or v >= v_base + v_count) return null;
        const l_index = cp - l_base;
        const v_index = v - v_base;
        break :lv .{
            s_base + (l_index * v_count + v_index) * t_count,
            rest[1..],
        };
    } else if (cp >= s_base and cp < s_base + s_count and (cp - s_base) % t_count == 0) lv: {
        // An LV syllable on its own is already precomposed, so there is
        // nothing to do unless a trailing consonant follows it.
        if (rest.len == 0) return null;
        break :lv .{ cp, rest };
    } else return null;

    // Then add the optional trailing consonant. Its index starts at one,
    // because zero is the "no trailing consonant" that `lv` already has.
    return switch (tail.len) {
        0 => lv,
        1 => if (tail[0] > t_base and tail[0] < t_base + t_count)
            lv + (tail[0] - t_base)
        else
            null,
        else => null,
    };
}

test composeSyllable {
    const testing = std.testing;

    // 한: leading, vowel and trailing consonant
    try testing.expectEqual(0xD55C, composeSyllable(0x1112, &.{ 0x1161, 0x11AB }));
    // 하: leading and vowel
    try testing.expectEqual(0xD558, composeSyllable(0x1112, &.{0x1161}));
    // 하 followed by a trailing consonant
    try testing.expectEqual(0xD55C, composeSyllable(0xD558, &.{0x11AB}));
    // The first and last syllables
    try testing.expectEqual(0xAC00, composeSyllable(0x1100, &.{0x1161}));
    try testing.expectEqual(0xD7A3, composeSyllable(0x1112, &.{ 0x1175, 0x11C2 }));

    // A syllable on its own is not decomposed
    try testing.expectEqual(null, composeSyllable(0xD558, &.{}));
    // A leading consonant on its own
    try testing.expectEqual(null, composeSyllable(0x1112, &.{}));
    // A syllable that already has a trailing consonant
    try testing.expectEqual(null, composeSyllable(0xD55C, &.{0x11AB}));
    // Old Hangul jamo have no precomposed syllable
    try testing.expectEqual(null, composeSyllable(0x1113, &.{0x1161}));
    try testing.expectEqual(null, composeSyllable(0x1112, &.{0x1176}));
    try testing.expectEqual(null, composeSyllable(0x1112, &.{ 0x1161, 0x11C3 }));
    // The fillers have no precomposed syllable
    try testing.expectEqual(null, composeSyllable(0x115F, &.{0x1161}));
    try testing.expectEqual(null, composeSyllable(0x1112, &.{0x1160}));
    // U+11A7 is not a trailing consonant
    try testing.expectEqual(null, composeSyllable(0x1112, &.{ 0x1161, 0x11A7 }));
    // Anything more than one syllable
    try testing.expectEqual(null, composeSyllable(0x1112, &.{ 0x1161, 0x11AB, 0x11AB }));
    try testing.expectEqual(null, composeSyllable(0x1112, &.{ 0x1161, 0x0301 }));
}
