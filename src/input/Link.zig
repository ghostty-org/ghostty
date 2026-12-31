//! A link is a clickable element that can be used to trigger some action.
//! A link is NOT just a URL that opens in a browser. A link is any generic
//! regular expression match over terminal text that can trigger various
//! action types.
const Link = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const oni = @import("oniguruma");
const key = @import("key.zig");
const global = @import("../global.zig");
const Mods = key.Mods;

/// The regular expression that will be used to match the link. Ownership
/// of this memory is up to the caller. The link will never free this memory.
regex: []const u8,

/// The action that will be triggered when the link is clicked.
action: Action,

/// The situations in which the link will be highlighted. A link is only
/// clickable by the mouse when it is highlighted, so this also controls
/// when the link is clickable.
highlight: Highlight,

pub const Action = union(enum) {
    /// Open the full matched value using the default open program.
    /// For example, on macOS this is "open" and on Linux this is "xdg-open".
    open: void,

    /// Open the OSC8 hyperlink under the mouse position. _-prefixed means
    /// this can't be user-specified, it's only used internally.
    _open_osc8: void,
};

pub const Highlight = union(enum) {
    /// Always highlight the link.
    always: void,

    /// Only highlight the link when the mouse is hovering over it.
    hover: void,

    /// Highlight anytime the given mods are pressed, either when
    /// hovering or always. For always, all links will be highlighted
    /// when the mods are pressed regardless of if the mouse is hovering
    /// over them.
    ///
    /// Note that if "shift" is specified here, this will NEVER match in
    /// TUI programs that capture mouse events. "Shift" with mouse capture
    /// escapes the mouse capture but strips the "shift" so it can't be
    /// detected.
    always_mods: Mods,
    hover_mods: Mods,
};

/// Returns true if the mouse mods `have` match the mods `want` of a
/// `hover_mods` link (or of an OSC 8 hyperlink, which uses ctrl/super).
///
/// Switchboard: a link that opens with ctrl (Linux) or super (macOS) also
/// opens with no modifier. Plain hover underlines it and shows the pointer,
/// and a plain click opens it. Selecting text still works: a press that
/// drags opens nothing (see Surface.releaseOpensLink).
pub fn hoverModsMatch(want: Mods, have: Mods) bool {
    if (have.equal(want)) return true;
    return have.empty() and want.equal(key.ctrlOrSuper(.{}));
}

/// Returns a new oni.Regex that can be used to match the link.
pub fn oniRegex(self: *const Link) !oni.Regex {
    return try oni.Regex.init(
        self.regex,
        .{},
        oni.Encoding.utf8,
        oni.Syntax.default,
        null,
    );
}

/// The compiled regex for this link, shared by every surface and renderer
/// that uses the same pattern. Compiling the default URL regex costs about
/// 200 KB, and every terminal compiled it twice (once for clicks, once for
/// the renderer's highlights). Oniguruma keeps all search state per call,
/// so one compiled regex can be searched from several threads at once.
/// Pair every call with `releaseSharedRegex`.
pub fn sharedRegex(self: *const Link) !oni.Regex {
    SharedRegexes.mutex.lockUncancelable(global.io());
    defer SharedRegexes.mutex.unlock(global.io());

    for (SharedRegexes.list.items) |*e| {
        if (std.mem.eql(u8, e.pattern, self.regex)) {
            e.refs += 1;
            return e.regex;
        }
    }

    const alloc = std.heap.c_allocator;
    var regex = try self.oniRegex();
    errdefer regex.deinit();
    const pattern = try alloc.dupe(u8, self.regex);
    errdefer alloc.free(pattern);
    try SharedRegexes.list.append(alloc, .{ .pattern = pattern, .regex = regex, .refs = 1 });
    return regex;
}

/// Give back a regex from `sharedRegex`. The last user frees it.
pub fn releaseSharedRegex(regex: *oni.Regex) void {
    SharedRegexes.mutex.lockUncancelable(global.io());
    defer SharedRegexes.mutex.unlock(global.io());

    for (SharedRegexes.list.items, 0..) |*e, i| {
        if (e.regex.value != regex.value) continue;
        e.refs -= 1;
        if (e.refs == 0) {
            e.regex.deinit();
            std.heap.c_allocator.free(e.pattern);
            _ = SharedRegexes.list.swapRemove(i);
        }
        return;
    }

    // Not from `sharedRegex`: it is this caller's own.
    regex.deinit();
}

const SharedRegexes = struct {
    const Entry = struct {
        pattern: []const u8,
        regex: oni.Regex,
        refs: usize,
    };
    var mutex: std.Io.Mutex = .init;
    var list: std.ArrayList(Entry) = .empty;
};

/// Deep clone the link.
pub fn clone(self: *const Link, alloc: Allocator) Allocator.Error!Link {
    return .{
        .regex = try alloc.dupe(u8, self.regex),
        .action = self.action,
        .highlight = self.highlight,
    };
}

/// Check if two links are equal.
pub fn equal(self: *const Link, other: *const Link) bool {
    return std.meta.eql(self.action, other.action) and
        std.meta.eql(self.highlight, other.highlight) and
        std.mem.eql(u8, self.regex, other.regex);
}

test "hoverModsMatch: ctrl/super links also match no modifier" {
    const testing = std.testing;
    const link_mods = key.ctrlOrSuper(.{});
    try testing.expect(hoverModsMatch(link_mods, link_mods));
    try testing.expect(hoverModsMatch(link_mods, .{}));
    try testing.expect(!hoverModsMatch(link_mods, .{ .shift = true }));
    try testing.expect(!hoverModsMatch(link_mods, .{ .alt = true }));
    try testing.expect(!hoverModsMatch(link_mods, key.ctrlOrSuper(.{ .shift = true })));

    // Other mods still need exactly those mods.
    try testing.expect(hoverModsMatch(.{ .shift = true }, .{ .shift = true }));
    try testing.expect(!hoverModsMatch(.{ .shift = true }, .{}));
}
