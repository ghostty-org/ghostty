//! The window title stack, saved and restored with XTWINOPS
//! `CSI 22 ; Ps ; n t` (push) and `CSI 23 ; Ps ; n t` (pop).
//!
//! This follows xterm, whose behavior is read from its source:
//!
//!   * There are 10 slots. A push without an index (`n` omitted or 0)
//!     saves the title as the new top entry, overwriting the oldest once
//!     the stack is full. A pop without an index removes the top entry
//!     and restores it, or does nothing if the stack is empty.
//!
//!   * An index `n` from 1 names slot `(n - 1) % 10` directly. An
//!     indexed push writes that slot and an indexed pop restores it, and
//!     neither moves the top of the stack or removes anything.
//!
//!   * There is one stack for the terminal, shared by the primary and
//!     alternate screens. xterm keeps it on its `TScreen`, which is the
//!     whole window rather than one screen buffer, so switching screens
//!     doesn't change which stack is used. (Discussion in
//!     https://github.com/ghostty-org/ghostty/issues/2668 assumed one
//!     stack per screen; xterm's source doesn't do that.)
//!
//!   * Neither a full reset (RIS) nor a soft reset (DECSTR) clears it.
//!
//! Only the window title is saved. xterm also saves an icon title, which
//! `Ps` chooses between, but Ghostty has no icon title, so `Ps` 0 (both)
//! and 2 (window) are the same here and `Ps` 1 (icon) is not accepted by
//! the parser.
//!
//! A slot holds one of three things. It can be empty, because it was
//! never written or its entry was popped, and then restoring it does
//! nothing. Otherwise it holds the title that was current at the push,
//! which may be no title at all. Restoring "no title" clears the title,
//! so a program that pushes before setting a title and pops when it
//! exits leaves the terminal untitled again.
//!
//! The terminfo `smcup` and `rmcup` entries are deliberately not changed
//! to push and pop the title, as xterm's are. Doing so would change the
//! title behavior of every program that uses the alternate screen, which
//! is a separate decision from supporting the sequences themselves.
const TitleStack = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// The number of slots, as in xterm.
pub const len = 10;

/// A saved title.
pub const Entry = union(enum) {
    /// Never written, or already popped. Restoring it does nothing.
    empty,

    /// Pushed while no title was set. Restoring it clears the title.
    untitled,

    /// Pushed while this title was set. The slice owns its memory,
    /// including the sentinel, which has to be freed with it.
    title: [:0]u8,

    pub fn deinit(self: Entry, alloc: Allocator) void {
        switch (self) {
            .empty, .untitled => {},
            .title => |t| alloc.free(t),
        }
    }
};

slots: [len]Entry = @splat(.empty),

/// The number of unindexed pushes minus unindexed pops. The top entry is
/// at `(used - 1) % len`. As in xterm, this keeps counting past `len`, so
/// after 12 pushes the last 2 of 12 pops find empty slots and do nothing.
used: usize = 0,

pub fn deinit(self: *TitleStack, alloc: Allocator) void {
    for (self.slots) |entry| entry.deinit(alloc);
    self.* = undefined;
}

/// Save `title` (null when no title is set) at `index`, where 0 means
/// a push onto the top of the stack.
///
/// If the title can't be copied, "no title" is saved instead, so that
/// pushes and pops still pair up.
pub fn push(
    self: *TitleStack,
    alloc: Allocator,
    index: u16,
    title: ?[]const u8,
) void {
    const slot = if (index == 0) slot: {
        const slot = self.used % len;
        self.used +|= 1;
        break :slot slot;
    } else (index - 1) % len;

    const entry: Entry = if (title) |t|
        if (alloc.dupeSentinel(u8, t, 0)) |copy|
            .{ .title = copy }
        else |_|
            .untitled
    else
        .untitled;

    self.slots[slot].deinit(alloc);
    self.slots[slot] = entry;
}

/// Take the entry to restore for `index`, where 0 means a pop from the
/// top of the stack. The result is `.empty` if there is nothing to
/// restore.
///
/// A pop moves the entry out of its slot and the caller owns it. An
/// indexed read leaves the entry in place, so the caller borrows it and
/// must not free it or keep it past the next change to the stack.
pub fn pop(self: *TitleStack, index: u16) Entry {
    if (index != 0) return self.slots[(index - 1) % len];
    if (self.used == 0) return .empty;
    self.used -= 1;
    const slot = self.used % len;
    const entry = self.slots[slot];
    self.slots[slot] = .empty;
    return entry;
}

fn expectEntry(expected: ?[]const u8, actual: Entry) !void {
    if (expected) |e| {
        try testing.expect(actual == .title);
        try testing.expectEqualStrings(e, actual.title);
    } else {
        try testing.expect(actual == .untitled);
    }
}

test "TitleStack push and pop" {
    const alloc = testing.allocator;
    var s: TitleStack = .{};
    defer s.deinit(alloc);

    s.push(alloc, 0, "one");
    s.push(alloc, 0, null);
    s.push(alloc, 0, "three");

    inline for (.{ "three", null, "one" }) |expected| {
        const entry = s.pop(0);
        defer entry.deinit(alloc);
        try expectEntry(expected, entry);
    }

    try testing.expect(s.pop(0) == .empty);
}

test "TitleStack push past the end overwrites the oldest" {
    const alloc = testing.allocator;
    var s: TitleStack = .{};
    defer s.deinit(alloc);

    var buf: [8]u8 = undefined;
    for (0..len + 2) |i| s.push(alloc, 0, try std.fmt.bufPrint(&buf, "{d}", .{i}));

    // The newest `len` titles come back, then nothing.
    var i: usize = len + 2;
    while (i > 2) {
        i -= 1;
        const entry = s.pop(0);
        defer entry.deinit(alloc);
        try expectEntry(try std.fmt.bufPrint(&buf, "{d}", .{i}), entry);
    }
    try testing.expect(s.pop(0) == .empty);
    try testing.expect(s.pop(0) == .empty);
    try testing.expect(s.pop(0) == .empty);
}

test "TitleStack indexed access doesn't move the top" {
    const alloc = testing.allocator;
    var s: TitleStack = .{};
    defer s.deinit(alloc);

    // Slots are numbered from 1, modulo the stack size.
    s.push(alloc, 3, "three");
    try expectEntry("three", s.pop(3));
    try expectEntry("three", s.pop(3 + len));

    // An indexed read leaves the entry where it is.
    try expectEntry("three", s.pop(3));

    // The top of the stack hasn't moved.
    try testing.expect(s.pop(0) == .empty);
    s.push(alloc, 0, "top");
    try expectEntry("top", s.pop(1));
    const entry = s.pop(0);
    defer entry.deinit(alloc);
    try expectEntry("top", entry);

    // A slot that was never written is empty.
    try testing.expect(s.pop(5) == .empty);
}

test "TitleStack saves no title when the copy fails" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = failing.allocator();
    var s: TitleStack = .{};
    defer s.deinit(alloc);

    s.push(alloc, 0, "kept");
    failing.fail_index = failing.alloc_index;
    s.push(alloc, 0, "lost");

    // The failed push still pairs with a pop.
    try expectEntry(null, s.pop(0));
    const entry = s.pop(0);
    defer entry.deinit(alloc);
    try expectEntry("kept", entry);
}
