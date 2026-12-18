//! Shared pieces for showing program status (OSC 7501) in GTK.
//!
//! The records themselves are kept by the core, in
//! `termio.program_status`. A GTK surface keeps a `Summary` of the record
//! that wants the user's attention most, which drives its progress bar,
//! its tab's indicators, and its notifications.

const std = @import("std");
const Allocator = std.mem.Allocator;
const i18n = @import("../../os/i18n.zig");
const termio = @import("../../termio.zig");

pub const State = termio.program_status.State;
pub const Kind = termio.program_status.Kind;

/// What a surface shows: its chosen record, without the text.
pub const Summary = struct {
    state: State,
    kind: ?Kind = null,
    progress: ?u8 = null,

    /// The summary that wants the user's attention most, as the core
    /// ranks records. Ties go to `a`.
    pub fn moreUrgent(a: ?Summary, b: ?Summary) ?Summary {
        const x = a orelse return b;
        const y = b orelse return a;
        return if (y.state.rank() > x.state.rank()) y else x;
    }

    /// Whether a tab in this state should be marked as needing attention
    /// when it isn't selected.
    pub fn needsAttention(self: Summary) bool {
        return switch (self.state) {
            .blocked, .done, .@"error" => true,
            .idle, .working => false,
        };
    }
};

/// The symbolic icon for a state, or null if the state has none.
pub fn icon(state: State, kind: ?Kind) ?[:0]const u8 {
    return switch (state) {
        .idle => null,
        .working => "content-loading-symbolic",
        .done => "object-select-symbolic",
        .blocked => if (kind) |k| switch (k) {
            .permission => "dialog-warning-symbolic",
            .question => "dialog-question-symbolic",
            .auth => "dialog-password-symbolic",
        } else "dialog-question-symbolic",
        .@"error" => "dialog-error-symbolic",
    };
}

/// A short, translated description of a state, for people.
pub fn describe(state: State, kind: ?Kind) [*:0]const u8 {
    return switch (state) {
        .idle => i18n._("Idle"),
        .working => i18n._("Working"),
        .done => i18n._("Done"),
        .blocked => if (kind) |k| switch (k) {
            .permission => i18n._("Waiting for permission"),
            .question => i18n._("Waiting for an answer"),
            .auth => i18n._("Waiting for credentials"),
        } else i18n._("Waiting for you"),
        .@"error" => i18n._("Failed"),
    };
}

/// Whether a code point changes the direction of text or is invisible
/// formatting. Programs could use these to make text shown outside the
/// terminal read differently from what it says, so they are removed. The
/// core has already refused control characters.
fn isFormatting(cp: u21) bool {
    return switch (cp) {
        0x00AD, // soft hyphen
        0x034F, // combining grapheme joiner
        0x061C, // arabic letter mark
        0x115F,
        0x1160, // hangul fillers
        0x17B4,
        0x17B5, // khmer inherent vowels
        0x180B...0x180F, // mongolian variation selectors and vowel separator
        0x200B...0x200F, // zero width space, joiners, marks
        0x202A...0x202E, // embeddings and overrides
        0x2060...0x206F, // word joiner, invisible operators, isolates
        0x3164, // hangul filler
        0xFE00...0xFE0F, // variation selectors
        0xFEFF, // zero width no-break space
        0xFFA0, // halfwidth hangul filler
        0xFFF9...0xFFFB, // interlinear annotations
        0x1D173...0x1D17A, // musical formatting
        0xE0000...0xE007F, // tags
        0xE0100...0xE01EF, // variation selectors supplement
        => true,
        else => false,
    };
}

/// Copy untrusted text from a program, without the characters that
/// `isFormatting` matches, as a NUL terminated string for GTK. The text
/// must already be valid UTF-8, which the core guarantees. It must still
/// never be treated as markup.
pub fn sanitize(alloc: Allocator, text: []const u8) Allocator.Error![:0]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(alloc, text.len + 1);
    errdefer out.deinit(alloc);

    var it = (std.unicode.Utf8View.init(text) catch {
        // Not reachable for text from the core; show nothing rather than
        // text we can't vouch for.
        return try out.toOwnedSliceSentinel(alloc, 0);
    }).iterator();
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch unreachable;
        if (isFormatting(cp)) continue;
        out.appendSliceAssumeCapacity(slice);
    }

    return try out.toOwnedSliceSentinel(alloc, 0);
}

test "sanitize removes direction overrides and invisible formatting" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const plain = try sanitize(alloc, "Deploy to eu-west ✓");
    defer alloc.free(plain);
    try testing.expectEqualStrings("Deploy to eu-west ✓", plain);

    // "approve" with a right-to-left override, an isolate, and zero
    // width characters in it.
    const tricky = try sanitize(
        alloc,
        "ap\u{202E}pr\u{2067}o\u{2069}v\u{200B}e\u{FEFF}\u{E0041}",
    );
    defer alloc.free(tricky);
    try testing.expectEqualStrings("approve", tricky);

    const empty = try sanitize(alloc, "");
    defer alloc.free(empty);
    try testing.expectEqualStrings("", empty);
}

test "moreUrgent follows the core's ranking" {
    const testing = std.testing;
    const working: Summary = .{ .state = .working };
    const blocked: Summary = .{ .state = .blocked };
    const done: Summary = .{ .state = .done, .progress = 1 };

    try testing.expectEqual(@as(?Summary, null), Summary.moreUrgent(null, null));
    try testing.expectEqual(@as(?Summary, working), Summary.moreUrgent(null, working));
    try testing.expectEqual(@as(?Summary, blocked), Summary.moreUrgent(working, blocked));
    try testing.expectEqual(@as(?Summary, working), Summary.moreUrgent(working, done));

    const other_done: Summary = .{ .state = .done, .progress = 2 };
    try testing.expectEqual(@as(?Summary, done), Summary.moreUrgent(done, other_done));
}
