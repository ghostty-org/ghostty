//! Tells a surface on the main thread about things that happened on its
//! renderer thread, without ever blocking the renderer thread.
//!
//! The main thread is the only consumer of the app mailbox, and it pushes
//! into the renderer's mailbox with a `.forever` timeout. If the renderer
//! also pushed into the app mailbox with `.forever`, both mailboxes could
//! fill at once and each thread would wait on the other forever. So the
//! renderer records each notification in an atomic flag instead, and only
//! pushes a message to wake the main thread, with an `.instant` timeout.
//!
//! The main thread calls `take` when it handles one of those messages, and
//! again for every surface after it drains the app mailbox. A push only
//! fails when the mailbox is full, and a full mailbox is about to be
//! drained, so a notification whose message was dropped is still seen.
const SurfaceNotify = @This();

const std = @import("std");

/// The renderer exported a new frame for the surface to draw.
redraw: std.atomic.Value(bool) = .init(false),

/// The renderer's health changed. The surface reads the current value.
health: std.atomic.Value(bool) = .init(false),

pub const Kind = enum { redraw, health };

/// Record a notification. Returns true if the caller should push a message
/// to wake the main thread, which is when no earlier notification of this
/// kind is still waiting to be taken. Push it with `.instant`: if the
/// mailbox is full the push fails, and the flag is still seen after the
/// next drain. Called on the renderer thread.
pub fn mark(self: *SurfaceNotify, kind: Kind) bool {
    return !self.flag(kind).swap(true, .acq_rel);
}

/// Take a pending notification. Returns true if there was one. Called on
/// the main thread.
pub fn take(self: *SurfaceNotify, kind: Kind) bool {
    const f = self.flag(kind);

    // Check before swapping so that the main thread doesn't write the
    // flag's cache line on every tick when nothing is pending.
    if (!f.load(.acquire)) return false;
    return f.swap(false, .acq_rel);
}

fn flag(self: *SurfaceNotify, kind: Kind) *std.atomic.Value(bool) {
    return switch (kind) {
        .redraw => &self.redraw,
        .health => &self.health,
    };
}

test "mark asks for one message until the notification is taken" {
    const testing = std.testing;

    // Many frames before the main thread gets to them ask for one
    // message, so a fast renderer can't fill the mailbox with redraws.
    var notify: SurfaceNotify = .{};
    try testing.expect(notify.mark(.redraw));
    try testing.expect(!notify.mark(.redraw));
    try testing.expect(!notify.mark(.redraw));

    // Once it's taken, the next frame asks for a message again.
    try testing.expect(notify.take(.redraw));
    try testing.expect(notify.mark(.redraw));
}

test "take sees a notification whose message was dropped, once" {
    const testing = std.testing;

    // The renderer marked both, but the mailbox was full and both
    // pushes failed. Marking again doesn't ask for another message...
    var notify: SurfaceNotify = .{};
    try testing.expect(notify.mark(.redraw));
    try testing.expect(notify.mark(.health));
    try testing.expect(!notify.mark(.redraw));
    try testing.expect(!notify.mark(.health));

    // ...because the main thread finds them after its next drain.
    try testing.expect(notify.take(.redraw));
    try testing.expect(notify.take(.health));
    try testing.expect(!notify.take(.redraw));
    try testing.expect(!notify.take(.health));
}

test "kinds are independent" {
    const testing = std.testing;

    var notify: SurfaceNotify = .{};
    try testing.expect(!notify.take(.health));
    try testing.expect(notify.mark(.redraw));
    try testing.expect(!notify.take(.health));
    try testing.expect(notify.mark(.health));
    try testing.expect(notify.take(.redraw));
    try testing.expect(notify.take(.health));
}
