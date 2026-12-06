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

/// Record a notification and wake the main thread with `msg`, unless an
/// earlier notification of the same kind hasn't been taken yet. Never
/// blocks. Called on the renderer thread.
///
/// `mailbox` is anything with `push(msg, timeout)`, normally the
/// renderer's `apprt.surface.Mailbox`.
pub fn post(
    self: *SurfaceNotify,
    comptime kind: Kind,
    mailbox: anytype,
    msg: Message(@TypeOf(mailbox)),
) void {
    // A message for this kind is already on its way, or it was dropped
    // and the main thread will find the flag after its next drain.
    if (self.flag(kind).swap(true, .acq_rel)) return;

    // If the mailbox is full this fails, and that's fine. See above.
    _ = mailbox.push(msg, .instant);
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

/// The type of message the mailbox's `push` takes.
fn Message(comptime Mailbox: type) type {
    return @typeInfo(@TypeOf(Mailbox.push)).@"fn".param_types[1].?;
}

fn flag(self: *SurfaceNotify, kind: Kind) *std.atomic.Value(bool) {
    return switch (kind) {
        .redraw => &self.redraw,
        .health => &self.health,
    };
}

const TestMailbox = struct {
    const Queue = @import("../datastruct/main.zig").BlockingQueue(u8, 2);

    queue: *Queue,

    fn push(self: TestMailbox, msg: u8, timeout: Queue.Timeout) Queue.Size {
        return self.queue.push(std.testing.io, msg, timeout);
    }
};

test "post doesn't block on a full mailbox and take still sees it" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const queue = try TestMailbox.Queue.create(alloc);
    defer queue.destroy(alloc);
    const mailbox: TestMailbox = .{ .queue = queue };

    // Fill the mailbox with other messages, as busy surfaces would.
    _ = mailbox.push(0, .instant);
    _ = mailbox.push(0, .instant);

    // A `.forever` push would block here until the main thread made
    // room. post must return, leaving the notification in its flag.
    var notify: SurfaceNotify = .{};
    notify.post(.redraw, mailbox, 1);
    notify.post(.health, mailbox, 2);

    // The main thread drains the mailbox, which has no message for us...
    var popped: usize = 0;
    while (queue.pop(testing.io)) |msg| : (popped += 1) {
        try testing.expectEqual(@as(u8, 0), msg);
    }
    try testing.expectEqual(@as(usize, 2), popped);

    // ...and then finds the dropped notifications, once each.
    try testing.expect(notify.take(.redraw));
    try testing.expect(notify.take(.health));
    try testing.expect(!notify.take(.redraw));
    try testing.expect(!notify.take(.health));
}

test "post sends one message until the notification is taken" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const queue = try TestMailbox.Queue.create(alloc);
    defer queue.destroy(alloc);
    const mailbox: TestMailbox = .{ .queue = queue };

    // Many frames before the main thread gets to them send one message,
    // so a fast renderer can't fill the mailbox with redraws.
    var notify: SurfaceNotify = .{};
    notify.post(.redraw, mailbox, 1);
    notify.post(.redraw, mailbox, 1);
    notify.post(.redraw, mailbox, 1);
    try testing.expectEqual(@as(?u8, 1), queue.pop(testing.io));
    try testing.expectEqual(@as(?u8, null), queue.pop(testing.io));

    // Once it's taken, the next frame sends a message again.
    try testing.expect(notify.take(.redraw));
    notify.post(.redraw, mailbox, 1);
    try testing.expectEqual(@as(?u8, 1), queue.pop(testing.io));
}
