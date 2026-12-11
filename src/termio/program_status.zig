//! The program status records of one terminal.
//!
//! Programs report what they are doing with the Program Status Protocol
//! (OSC 7501): idle, working, done, waiting on the user, or failed. The
//! parser lives in `terminal.osc.program_status`, and it only reads one
//! report at a time. This file keeps the records those reports describe
//! and applies the protocol's lifetime rules to them:
//!
//! - Each report replaces its record completely. A record is addressed
//!   by its id, and ids form a tree: `deploy/us-east` is a child of
//!   `deploy`. A report without an id is about the root record.
//! - `clear` removes a record and everything beneath it.
//! - A new prompt or the end of the program drops `working`, `blocked`,
//!   and `idle` records. `done` and `error` survive until the user has
//!   seen them, which here means pressing a key in the terminal.
//! - A full reset (RIS) removes every record.
//!
//! OSC 9;4 progress reports are mapped onto the root record, as the
//! specification allows, so that one model drives everything a GUI shows.
//! Once a program sends a real OSC 7501 report, OSC 9;4 is ignored until
//! the next full reset, because a mapped progress report would wipe the
//! `kind` and `msg` of the real one. A root record that came from OSC 9;4
//! is removed if it isn't updated for `progress_report_timeout_ms`, as
//! before. Records from OSC 7501 never time out: the specification
//! forbids it.
//!
//! The store is shared between threads. The termio thread writes it
//! while it parses, and the app thread reads it to show it and writes it
//! when the user acknowledges or dismisses records. Every caller must
//! hold the renderer state mutex, the same lock that guards the
//! terminal. That lets the apprt read the records where they are,
//! without copying a snapshot for every change. The cost is that readers
//! must be quick: copy what is needed and do any slow work, such as
//! building widgets, after letting go of the lock.
//!
//! Time is passed in by the caller as milliseconds on a monotonic clock,
//! so that the store is easy to test.

const std = @import("std");
const Allocator = std.mem.Allocator;
const terminal = @import("../terminal/main.zig");
const global = @import("../global.zig");

const protocol = terminal.osc.program_status;
pub const Report = protocol.Report;
pub const Kind = protocol.Kind;
pub const ProgressReport = terminal.osc.Command.ProgressReport;

/// The most records a terminal keeps, as the specification suggests.
/// When a report would add one more, the least recently updated record
/// is removed.
pub const max_records = 256;

/// How long a root record that came from OSC 9;4 lasts without an
/// update. Programs that use OSC 9;4 often forget to remove their
/// progress when they stop.
pub const progress_report_timeout_ms = 15 * std.time.ms_per_s;

/// The state of a record. This is the protocol's state without `clear`,
/// which removes records rather than describing one.
pub const State = enum {
    idle,
    working,
    done,
    blocked,
    @"error",

    fn init(state: protocol.State) ?State {
        return switch (state) {
            .idle => .idle,
            .working => .working,
            .done => .done,
            .blocked => .blocked,
            .@"error" => .@"error",
            .clear => null,
        };
    }

    /// How much a record in this state wants the user's attention. When
    /// only one record can be shown, show the one with the highest rank.
    /// A program that is blocked needs the user now; one that failed
    /// needs them soon; one that is working is worth watching; one that
    /// is done can wait; and one that is idle needs nothing.
    pub fn rank(self: State) u8 {
        return switch (self) {
            .idle => 0,
            .done => 1,
            .working => 2,
            .@"error" => 3,
            .blocked => 4,
        };
    }

    /// Whether the record lasts only while the program is running. These
    /// records are dropped at the next prompt and when the program ends.
    pub fn transient(self: State) bool {
        return switch (self) {
            .idle, .working, .blocked => true,
            .done, .@"error" => false,
        };
    }
};

/// Where a record came from.
pub const Source = enum {
    /// An OSC 7501 report.
    program_status,

    /// An OSC 9;4 progress report, mapped onto the root record.
    progress_report,
};

/// One record. The strings are owned by the store and are valid until
/// the store next changes.
pub const Record = struct {
    /// The record's id, or the empty string for the root record.
    id: []const u8,

    state: State,

    /// What a blocked program needs from the user. Only set when the
    /// state is `blocked`.
    kind: ?Kind = null,

    /// How far along the work is, from 0 to 100. Only set when the state
    /// is `working` or `blocked`. Null means the work is indeterminate.
    progress: ?u8 = null,

    /// The program's machine readable name, as it was sent. Use the
    /// `app` of an `Entry` to get the name inherited from a parent.
    app: ?[]const u8 = null,

    /// A short label for people. Untrusted text, already decoded: valid
    /// UTF-8 without control characters.
    title: ?[]const u8 = null,

    /// One line of text for people. Untrusted text, already decoded:
    /// valid UTF-8 without control characters.
    msg: ?[]const u8 = null,

    /// Increases with every update to any record of the store, so it
    /// orders records by how recently they were updated.
    updated: u64,

    source: Source = .program_status,

    /// The memory behind every string of this record.
    buf: []u8 = &.{},
};

/// One node of the record tree, as visited by `Iterator`.
pub const Entry = struct {
    /// The id of the node, or the empty string for the root record.
    id: []const u8,

    /// The last part of the id.
    name: []const u8,

    /// The number of parts of the id. The root record is depth 0.
    depth: u8,

    /// The record, or null when no record has this id but records
    /// beneath it exist. The root record is never a placeholder: when it
    /// doesn't exist, the iterator doesn't visit it.
    record: ?*const Record,

    /// The record's `app`, or that of its nearest ancestor that has one.
    app: ?[]const u8,

    /// Whether this is the record returned by `Store.chosen`.
    chosen: bool = false,
};

pub const Store = struct {
    /// Records in tree order: depth first, parents before children,
    /// siblings sorted by id. The root record, when present, is first.
    records: std.ArrayList(Record) = .empty,

    /// The value of `Record.updated` for the next update.
    next_update: u64 = 1,

    /// Whether an OSC 7501 report has arrived since the last full reset.
    /// While it is set, OSC 9;4 is ignored.
    seen_program_status: bool = false,

    /// When a root record from OSC 9;4 should be removed, in
    /// milliseconds.
    progress_report_deadline: ?i64 = null,

    pub fn deinit(self: *Store, alloc: Allocator) void {
        for (self.records.items) |r| alloc.free(r.buf);
        self.records.deinit(alloc);
        self.* = undefined;
    }

    /// Apply an OSC 7501 report. Returns true if the records changed.
    pub fn apply(self: *Store, alloc: Allocator, report: Report) Allocator.Error!bool {
        self.seen_program_status = true;

        const id = report.readOption(.id) orelse "";
        const state = State.init(report.state) orelse
            return self.removeSubtree(alloc, report.readOption(.id));

        var title_buf: [protocol.max_title_bytes]u8 = undefined;
        var title_writer: std.Io.Writer = .fixed(&title_buf);
        report.writeText(.title, &title_writer) catch unreachable;
        const title = title_writer.buffered();

        var msg_buf: [protocol.max_msg_bytes]u8 = undefined;
        var msg_writer: std.Io.Writer = .fixed(&msg_buf);
        report.writeText(.msg, &msg_writer) catch unreachable;
        const msg = msg_writer.buffered();

        const app = report.readOption(.app) orelse "";

        // One allocation for every string of the record.
        const buf = try alloc.alloc(u8, id.len + app.len + title.len + msg.len);
        errdefer alloc.free(buf);
        var rest = buf;
        const owned_id = take(&rest, id);
        const owned_app = take(&rest, app);
        const owned_title = take(&rest, title);
        const owned_msg = take(&rest, msg);

        try self.put(alloc, .{
            .id = owned_id,
            .state = state,
            .kind = report.readOption(.kind),
            .progress = report.readOption(.progress),
            .app = if (owned_app.len > 0) owned_app else null,
            .title = if (owned_title.len > 0) owned_title else null,
            .msg = if (owned_msg.len > 0) owned_msg else null,
            .updated = undefined,
            .buf = buf,
        });

        // A real report replaced any root record from OSC 9;4.
        if (id.len == 0) self.progress_report_deadline = null;
        return true;
    }

    /// Apply an OSC 9;4 progress report to the root record. `now` is the
    /// current time in milliseconds. Returns true if the records changed.
    ///
    /// Progress reports are ignored once an OSC 7501 report has arrived,
    /// until the next full reset.
    pub fn applyProgressReport(
        self: *Store,
        alloc: Allocator,
        report: ProgressReport,
        now: i64,
    ) Allocator.Error!bool {
        if (self.seen_program_status) return false;

        const state: State, const progress: ?u8 = switch (report.state) {
            .remove => {
                const i = self.find("") orelse return false;
                self.removeAt(alloc, i);
                return true;
            },
            .set => .{ .working, report.progress },
            .indeterminate => .{ .working, null },
            // OSC 7501 has no paused state, so a paused bar is shown as
            // working at its last percentage.
            .pause => .{ .working, report.progress },
            .@"error" => .{ .@"error", null },
        };

        try self.put(alloc, .{
            .id = "",
            .state = state,
            .progress = if (progress) |p| @min(p, 100) else null,
            .updated = undefined,
            .source = .progress_report,
        });

        self.progress_report_deadline = now + progress_report_timeout_ms;
        return true;
    }

    /// When `expire` next has something to do, in milliseconds, or null
    /// if nothing is waiting.
    pub fn nextDeadline(self: *const Store) ?i64 {
        return self.progress_report_deadline;
    }

    /// Remove a root record from OSC 9;4 that hasn't been updated in
    /// time. Returns true if the records changed.
    pub fn expire(self: *Store, alloc: Allocator, now: i64) bool {
        const deadline = self.progress_report_deadline orelse return false;
        if (now < deadline) return false;
        self.progress_report_deadline = null;

        const i = self.find("") orelse return false;
        if (self.records.items[i].source != .progress_report) return false;
        self.removeAt(alloc, i);
        return true;
    }

    /// The program ended: a new prompt started, or the process exited.
    /// Removes the records that only last while a program runs. Returns
    /// true if the records changed.
    pub fn programEnded(self: *Store, alloc: Allocator) bool {
        return self.removeWhere(alloc, State.transient, true);
    }

    /// The user has seen the terminal. Removes `done` and `error`
    /// records. Returns true if the records changed.
    pub fn acknowledge(self: *Store, alloc: Allocator) bool {
        return self.removeWhere(alloc, State.transient, false);
    }

    /// The user dismissed a record. Removes it and every record beneath
    /// it, exactly as a `clear` report for the same id would. A null id
    /// removes every record. Returns true if the records changed.
    pub fn dismiss(self: *Store, alloc: Allocator, id: ?[]const u8) bool {
        return self.removeSubtree(alloc, id);
    }

    /// A full reset (RIS): remove every record and accept OSC 9;4 again.
    /// Returns true if the records changed.
    pub fn reset(self: *Store, alloc: Allocator) bool {
        self.seen_program_status = false;
        return self.removeSubtree(alloc, null);
    }

    /// The record that wants the user's attention most, or null if there
    /// are no records. See `State.rank`. Among records of the same rank,
    /// the most recently updated one wins.
    pub fn chosen(self: *const Store) ?*const Record {
        var best: ?*const Record = null;
        for (self.records.items) |*r| {
            const b = best orelse {
                best = r;
                continue;
            };

            const r_rank = r.state.rank();
            const b_rank = b.state.rank();
            if (r_rank > b_rank or (r_rank == b_rank and r.updated > b.updated)) best = r;
        }

        return best;
    }

    /// The record with this id, or null.
    pub fn get(self: *const Store, id: []const u8) ?*const Record {
        const i = self.find(id) orelse return null;
        return &self.records.items[i];
    }

    pub fn count(self: *const Store) usize {
        return self.records.items.len;
    }

    /// Visit the record tree in tree order, including placeholders for
    /// ids that have records beneath them but no record of their own.
    pub fn iterator(self: *const Store) Iterator {
        return .{ .records = self.records.items, .chosen = self.chosen() };
    }

    /// Insert or replace a record. Sets `updated`, and takes ownership of
    /// `record.buf`.
    fn put(self: *Store, alloc: Allocator, record: Record) Allocator.Error!void {
        var r = record;
        r.updated = self.next_update;
        self.next_update += 1;

        if (self.find(r.id)) |i| {
            alloc.free(self.records.items[i].buf);
            self.records.items[i] = r;
            return;
        }

        // Make room first, so the new record can't be the one evicted.
        if (self.records.items.len >= max_records) {
            var oldest: usize = 0;
            for (self.records.items, 0..) |existing, i| {
                if (existing.updated < self.records.items[oldest].updated) oldest = i;
            }
            self.removeAt(alloc, oldest);
        }

        const pos = self.insertionIndex(r.id);
        try self.records.insert(alloc, pos, r);
    }

    fn removeAt(self: *Store, alloc: Allocator, i: usize) void {
        const r = self.records.orderedRemove(i);
        if (r.id.len == 0) self.progress_report_deadline = null;
        alloc.free(r.buf);
    }

    /// Remove the record `id` and every record beneath it. A null id
    /// removes every record.
    fn removeSubtree(self: *Store, alloc: Allocator, id: ?[]const u8) bool {
        const changed = self.records.items.len;
        var i: usize = 0;
        while (i < self.records.items.len) {
            const rid = self.records.items[i].id;
            const remove = if (id) |root| isWithin(rid, root) else true;
            if (remove) self.removeAt(alloc, i) else i += 1;
        }

        return self.records.items.len != changed;
    }

    /// Remove every record whose `pred(state)` is `value`.
    fn removeWhere(
        self: *Store,
        alloc: Allocator,
        comptime pred: fn (State) bool,
        value: bool,
    ) bool {
        const before = self.records.items.len;
        var i: usize = 0;
        while (i < self.records.items.len) {
            if (pred(self.records.items[i].state) == value) {
                self.removeAt(alloc, i);
            } else i += 1;
        }

        return self.records.items.len != before;
    }

    fn find(self: *const Store, id: []const u8) ?usize {
        for (self.records.items, 0..) |r, i| {
            if (std.mem.eql(u8, r.id, id)) return i;
        }

        return null;
    }

    fn insertionIndex(self: *const Store, id: []const u8) usize {
        for (self.records.items, 0..) |r, i| {
            if (treeOrder(id, r.id) == .lt) return i;
        }

        return self.records.items.len;
    }
};

/// Walks the record tree in tree order. See `Store.iterator`.
///
/// Invalidated by any change to the store.
pub const Iterator = struct {
    records: []const Record,
    chosen: ?*const Record,
    index: usize = 0,

    /// The ids of the nodes from depth 1 down to the node last visited,
    /// and the `app` each of them resolves to. Entry 0 is depth 1.
    path: [protocol.max_id_depth][]const u8 = undefined,
    apps: [protocol.max_id_depth]?[]const u8 = undefined,
    path_len: u8 = 0,

    /// The `app` of the root record.
    root_app: ?[]const u8 = null,

    pub fn next(self: *Iterator) ?Entry {
        if (self.index >= self.records.len) return null;
        const r = &self.records[self.index];

        if (r.id.len == 0) {
            self.index += 1;
            self.root_app = r.app;
            return .{
                .id = "",
                .name = "",
                .depth = 0,
                .record = r,
                .app = r.app,
                .chosen = self.chosen == r,
            };
        }

        const depth = segmentCount(r.id);

        // Pop the nodes of the path that aren't ancestors of this record.
        var common: u8 = 0;
        while (common < self.path_len and common < depth) : (common += 1) {
            if (!std.mem.eql(u8, self.path[common], prefix(r.id, common + 1))) break;
        }
        self.path_len = common;

        const parent_app = if (self.path_len > 0)
            self.apps[self.path_len - 1]
        else
            self.root_app;

        // A missing ancestor is visited as a placeholder.
        if (self.path_len + 1 < depth) {
            const id = prefix(r.id, self.path_len + 1);
            self.push(id, parent_app);
            return .{
                .id = id,
                .name = lastSegment(id),
                .depth = self.path_len,
                .record = null,
                .app = parent_app,
            };
        }

        self.index += 1;
        const app = r.app orelse parent_app;
        self.push(r.id, app);
        return .{
            .id = r.id,
            .name = lastSegment(r.id),
            .depth = depth,
            .record = r,
            .app = app,
            .chosen = self.chosen == r,
        };
    }

    fn push(self: *Iterator, id: []const u8, app: ?[]const u8) void {
        self.path[self.path_len] = id;
        self.apps[self.path_len] = app;
        self.path_len += 1;
    }
};

/// The current time for the store and the throttle, in milliseconds on
/// a monotonic clock.
pub fn currentTime() i64 {
    return std.Io.Timestamp.now(global.io(), .awake).toMilliseconds();
}

/// Copy `src` to the front of `rest` and advance it.
fn take(rest: *[]u8, src: []const u8) []const u8 {
    const dst = rest.*[0..src.len];
    @memcpy(dst, src);
    rest.* = rest.*[src.len..];
    return dst;
}

/// Whether `id` is `root` or beneath it.
fn isWithin(id: []const u8, root: []const u8) bool {
    if (!std.mem.startsWith(u8, id, root)) return false;
    return id.len == root.len or id[root.len] == '/';
}

/// The number of parts of an id. The root id has none.
fn segmentCount(id: []const u8) u8 {
    if (id.len == 0) return 0;
    return @intCast(std.mem.count(u8, id, "/") + 1);
}

/// The first `n` parts of an id.
fn prefix(id: []const u8, n: u8) []const u8 {
    var seen: u8 = 0;
    for (id, 0..) |c, i| {
        if (c != '/') continue;
        seen += 1;
        if (seen == n) return id[0..i];
    }

    return id;
}

fn lastSegment(id: []const u8) []const u8 {
    const i = std.mem.findScalarLast(u8, id, '/') orelse return id;
    return id[i + 1 ..];
}

/// Orders ids depth first, parents before children. This is byte order
/// with `/` sorting before everything else, so that `a/b` comes right
/// after `a` and before `a.c`.
fn treeOrder(a: []const u8, b: []const u8) std.math.Order {
    const n = @min(a.len, b.len);
    for (a[0..n], b[0..n]) |x, y| {
        const xk: u8 = if (x == '/') 0 else x;
        const yk: u8 = if (y == '/') 0 else y;
        if (xk != yk) return std.math.order(xk, yk);
    }

    return std.math.order(a.len, b.len);
}

/// Decides when to tell the apprt that the records changed. A program
/// can send hundreds of reports a second, and each one would have the
/// apprt read every record again. The throttle lets through at most one
/// notification per `interval_ms`, and always the last one of a burst.
/// A change to the state of the chosen record goes through at once,
/// because that is what people notice.
pub const Throttle = struct {
    pub const interval_ms = 100;

    /// When the last notification was sent.
    last_sent: ?i64 = null,

    /// The state of the chosen record when the last notification was
    /// sent. Null when there were no records.
    last_state: ?State = null,

    /// Whether a change is waiting to be sent.
    pending: bool = false,

    pub const Decision = union(enum) {
        /// Notify now.
        send,

        /// Call `fire` at this time. Nothing was already scheduled.
        schedule: i64,

        /// Do nothing. A notification is already scheduled.
        wait,
    };

    /// The records changed. `state` is the state of the chosen record
    /// after the change, or null if there are no records.
    pub fn changed(self: *Throttle, now: i64, state: ?State) Decision {
        const last = self.last_sent orelse return self.send(now, state);
        if (state != self.last_state) return self.send(now, state);
        if (now - last >= interval_ms) return self.send(now, state);
        if (self.pending) return .wait;
        self.pending = true;
        return .{ .schedule = last + interval_ms };
    }

    /// A scheduled time arrived. Returns true if a notification should be
    /// sent now.
    pub fn fire(self: *Throttle, now: i64, state: ?State) bool {
        if (!self.pending) return false;
        _ = self.send(now, state);
        return true;
    }

    /// When `fire` should be called, or null if nothing is pending.
    pub fn deadline(self: *const Throttle) ?i64 {
        if (!self.pending) return null;
        return (self.last_sent orelse 0) + interval_ms;
    }

    fn send(self: *Throttle, now: i64, state: ?State) Decision {
        self.last_sent = now;
        self.last_state = state;
        self.pending = false;
        return .send;
    }
};

const testing = std.testing;

/// Parse an OSC 7501 report the way the terminal does.
fn testReport(parser: *terminal.osc.Parser, body: []const u8) Report {
    parser.reset();
    parser.nextSlice("7501;");
    parser.nextSlice(body);
    const cmd = parser.end('\x1b') orelse @panic("report did not parse");
    return cmd.program_status.report;
}

fn testApply(store: *Store, parser: *terminal.osc.Parser, body: []const u8) !bool {
    return try store.apply(testing.allocator, testReport(parser, body));
}

/// The ids in tree order, with placeholders marked by a `?`.
fn testTree(store: *const Store, buf: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var it = store.iterator();
    var first = true;
    while (it.next()) |e| {
        if (!first) try w.writeAll(" ");
        first = false;
        try w.writeAll(if (e.id.len == 0) "<root>" else e.id);
        if (e.record == null) try w.writeAll("?");
    }

    return w.buffered();
}

test "program status store: report creates and replaces a record" {
    var p: terminal.osc.Parser = .init(testing.allocator);
    defer p.deinit();
    var s: Store = .{};
    defer s.deinit(testing.allocator);

    // msg is "Syncing", title is "Sync"
    try testing.expect(try testApply(&s, &p, "state=working:app=cargo:progress=40:title=U3luYw:msg=U3luY2luZw"));
    const r = s.get("").?;
    try testing.expectEqual(State.working, r.state);
    try testing.expectEqual(@as(?u8, 40), r.progress);
    try testing.expectEqualStrings("cargo", r.app.?);
    try testing.expectEqualStrings("Sync", r.title.?);
    try testing.expectEqualStrings("Syncing", r.msg.?);

    // A report replaces its record completely.
    try testing.expect(try testApply(&s, &p, "state=blocked:kind=auth"));
    const r2 = s.get("").?;
    try testing.expectEqual(State.blocked, r2.state);
    try testing.expectEqual(@as(?Kind, .auth), r2.kind);
    try testing.expectEqual(@as(?u8, null), r2.progress);
    try testing.expectEqual(@as(?[]const u8, null), r2.app);
    try testing.expectEqual(@as(?[]const u8, null), r2.title);
    try testing.expectEqual(@as(?[]const u8, null), r2.msg);
    try testing.expectEqual(@as(usize, 1), s.count());
}

test "program status store: records are kept in tree order with placeholders" {
    var p: terminal.osc.Parser = .init(testing.allocator);
    defer p.deinit();
    var s: Store = .{};
    defer s.deinit(testing.allocator);

    _ = try testApply(&s, &p, "state=working:id=b");
    _ = try testApply(&s, &p, "state=working:id=a.c");
    _ = try testApply(&s, &p, "state=working:id=a/x/y");
    _ = try testApply(&s, &p, "state=working:id=a/w");
    _ = try testApply(&s, &p, "state=idle");

    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "<root> a? a/w a/x? a/x/y a.c b",
        try testTree(&s, &buf),
    );

    var it = s.iterator();
    try testing.expect(!it.next().?.chosen);
    const a = it.next().?;
    try testing.expect(!a.chosen);
    try testing.expectEqual(@as(u8, 1), a.depth);
    try testing.expectEqualStrings("a", a.name);
    // The most recently updated of the working records.
    try testing.expect(it.next().?.chosen);
    _ = it.next();
    const y = it.next().?;
    try testing.expectEqual(@as(u8, 3), y.depth);
    try testing.expectEqualStrings("y", y.name);
}

test "program status store: app is inherited from the nearest ancestor" {
    var p: terminal.osc.Parser = .init(testing.allocator);
    defer p.deinit();
    var s: Store = .{};
    defer s.deinit(testing.allocator);

    _ = try testApply(&s, &p, "state=working:app=deploy");
    _ = try testApply(&s, &p, "state=working:id=eu/db");
    _ = try testApply(&s, &p, "state=working:id=us:app=terraform");
    _ = try testApply(&s, &p, "state=working:id=us/db");

    var it = s.iterator();
    try testing.expectEqualStrings("deploy", it.next().?.app.?); // root
    try testing.expectEqualStrings("deploy", it.next().?.app.?); // eu?
    try testing.expectEqualStrings("deploy", it.next().?.app.?); // eu/db
    try testing.expectEqualStrings("terraform", it.next().?.app.?); // us
    try testing.expectEqualStrings("terraform", it.next().?.app.?); // us/db
    try testing.expect(it.next() == null);
}

test "program status store: clear removes a subtree, or everything without an id" {
    var p: terminal.osc.Parser = .init(testing.allocator);
    defer p.deinit();
    var s: Store = .{};
    defer s.deinit(testing.allocator);

    _ = try testApply(&s, &p, "state=working");
    _ = try testApply(&s, &p, "state=working:id=a");
    _ = try testApply(&s, &p, "state=working:id=a/b");
    _ = try testApply(&s, &p, "state=working:id=ab");

    try testing.expect(try testApply(&s, &p, "state=clear:id=a"));
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("<root> ab", try testTree(&s, &buf));

    try testing.expect(!try testApply(&s, &p, "state=clear:id=zzz"));
    try testing.expect(try testApply(&s, &p, "state=clear"));
    try testing.expectEqual(@as(usize, 0), s.count());
}

test "program status store: the least recently updated record is evicted" {
    var p: terminal.osc.Parser = .init(testing.allocator);
    defer p.deinit();
    var s: Store = .{};
    defer s.deinit(testing.allocator);

    var buf: [32]u8 = undefined;
    for (0..max_records) |i| {
        _ = try testApply(&s, &p, try std.fmt.bufPrint(&buf, "state=working:id=r{d}", .{i}));
    }

    // Updating r0 makes r1 the oldest.
    _ = try testApply(&s, &p, "state=working:id=r0");
    _ = try testApply(&s, &p, "state=working:id=new");
    try testing.expectEqual(@as(usize, max_records), s.count());
    try testing.expect(s.get("r0") != null);
    try testing.expect(s.get("r1") == null);
    try testing.expect(s.get("new") != null);
}

test "program status store: chosen ranks blocked, error, working, done, idle" {
    var p: terminal.osc.Parser = .init(testing.allocator);
    defer p.deinit();
    var s: Store = .{};
    defer s.deinit(testing.allocator);

    try testing.expect(s.chosen() == null);
    _ = try testApply(&s, &p, "state=idle");
    _ = try testApply(&s, &p, "state=done:id=a");
    try testing.expectEqualStrings("a", s.chosen().?.id);
    _ = try testApply(&s, &p, "state=working:id=b");
    try testing.expectEqualStrings("b", s.chosen().?.id);
    _ = try testApply(&s, &p, "state=error:id=c");
    try testing.expectEqualStrings("c", s.chosen().?.id);
    _ = try testApply(&s, &p, "state=blocked:id=d");
    try testing.expectEqualStrings("d", s.chosen().?.id);

    // Ties go to the most recently updated.
    _ = try testApply(&s, &p, "state=blocked:id=e");
    try testing.expectEqualStrings("e", s.chosen().?.id);
    _ = try testApply(&s, &p, "state=blocked:id=d");
    try testing.expectEqualStrings("d", s.chosen().?.id);
}

test "program status store: program end drops transient records, acknowledge drops the rest" {
    var p: terminal.osc.Parser = .init(testing.allocator);
    defer p.deinit();
    var s: Store = .{};
    defer s.deinit(testing.allocator);

    _ = try testApply(&s, &p, "state=idle");
    _ = try testApply(&s, &p, "state=working:id=a");
    _ = try testApply(&s, &p, "state=blocked:id=b");
    _ = try testApply(&s, &p, "state=done:id=c");
    _ = try testApply(&s, &p, "state=error:id=d");

    try testing.expect(s.programEnded(testing.allocator));
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("c d", try testTree(&s, &buf));
    try testing.expect(!s.programEnded(testing.allocator));

    try testing.expect(s.acknowledge(testing.allocator));
    try testing.expectEqual(@as(usize, 0), s.count());
    try testing.expect(!s.acknowledge(testing.allocator));
}

test "program status store: dismiss removes a subtree" {
    var p: terminal.osc.Parser = .init(testing.allocator);
    defer p.deinit();
    var s: Store = .{};
    defer s.deinit(testing.allocator);

    _ = try testApply(&s, &p, "state=done");
    _ = try testApply(&s, &p, "state=done:id=a/b");
    _ = try testApply(&s, &p, "state=done:id=c");
    try testing.expect(s.dismiss(testing.allocator, "a"));
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("<root> c", try testTree(&s, &buf));
    try testing.expect(s.dismiss(testing.allocator, null));
    try testing.expectEqual(@as(usize, 0), s.count());
}

test "program status store: progress reports map onto the root record" {
    const alloc = testing.allocator;
    var s: Store = .{};
    defer s.deinit(alloc);

    try testing.expect(try s.applyProgressReport(alloc, .{ .state = .set, .progress = 40 }, 0));
    var r = s.get("").?;
    try testing.expectEqual(State.working, r.state);
    try testing.expectEqual(@as(?u8, 40), r.progress);
    try testing.expectEqual(Source.progress_report, r.source);

    _ = try s.applyProgressReport(alloc, .{ .state = .indeterminate }, 0);
    try testing.expectEqual(@as(?u8, null), s.get("").?.progress);

    _ = try s.applyProgressReport(alloc, .{ .state = .pause, .progress = 70 }, 0);
    r = s.get("").?;
    try testing.expectEqual(State.working, r.state);
    try testing.expectEqual(@as(?u8, 70), r.progress);

    _ = try s.applyProgressReport(alloc, .{ .state = .@"error", .progress = 70 }, 0);
    r = s.get("").?;
    try testing.expectEqual(State.@"error", r.state);
    try testing.expectEqual(@as(?u8, null), r.progress);

    try testing.expect(try s.applyProgressReport(alloc, .{ .state = .remove }, 0));
    try testing.expectEqual(@as(usize, 0), s.count());
    try testing.expectEqual(@as(?i64, null), s.nextDeadline());
    try testing.expect(!try s.applyProgressReport(alloc, .{ .state = .remove }, 0));
}

test "program status store: progress reports time out, program status reports don't" {
    const alloc = testing.allocator;
    var p: terminal.osc.Parser = .init(alloc);
    defer p.deinit();
    var s: Store = .{};
    defer s.deinit(alloc);

    _ = try s.applyProgressReport(alloc, .{ .state = .set, .progress = 1 }, 1000);
    try testing.expectEqual(@as(?i64, 1000 + progress_report_timeout_ms), s.nextDeadline());
    try testing.expect(!s.expire(alloc, 1000 + progress_report_timeout_ms - 1));
    try testing.expect(s.expire(alloc, 1000 + progress_report_timeout_ms));
    try testing.expectEqual(@as(usize, 0), s.count());
    try testing.expectEqual(@as(?i64, null), s.nextDeadline());

    // A real report replacing the root record cancels the timeout.
    _ = try s.applyProgressReport(alloc, .{ .state = .set, .progress = 1 }, 0);
    _ = try testApply(&s, &p, "state=working");
    try testing.expectEqual(@as(?i64, null), s.nextDeadline());
    try testing.expect(!s.expire(alloc, progress_report_timeout_ms));
    try testing.expectEqual(@as(usize, 1), s.count());
}

test "program status store: progress reports are ignored after a program status report until reset" {
    const alloc = testing.allocator;
    var p: terminal.osc.Parser = .init(alloc);
    defer p.deinit();
    var s: Store = .{};
    defer s.deinit(alloc);

    // Even a report about another record turns off the mapping, but the
    // mapped root record keeps its timeout.
    _ = try s.applyProgressReport(alloc, .{ .state = .set, .progress = 1 }, 0);
    _ = try testApply(&s, &p, "state=working:id=a");
    try testing.expect(!try s.applyProgressReport(alloc, .{ .state = .set, .progress = 2 }, 0));
    try testing.expectEqual(@as(?u8, 1), s.get("").?.progress);
    try testing.expect(s.expire(alloc, progress_report_timeout_ms));
    try testing.expect(s.get("a") != null);

    try testing.expect(s.reset(alloc));
    try testing.expectEqual(@as(usize, 0), s.count());
    try testing.expect(try s.applyProgressReport(alloc, .{ .state = .set, .progress = 3 }, 0));
}

test "program status store: program end removes a mapped progress report and its timeout" {
    const alloc = testing.allocator;
    var s: Store = .{};
    defer s.deinit(alloc);

    _ = try s.applyProgressReport(alloc, .{ .state = .set, .progress = 1 }, 0);
    try testing.expect(s.programEnded(alloc));
    try testing.expectEqual(@as(?i64, null), s.nextDeadline());
}

test "program status store: throttle lets the first change and state changes through" {
    var t: Throttle = .{};
    try testing.expectEqual(Throttle.Decision.send, t.changed(0, .working));

    // Within the interval, the same state is scheduled once.
    try testing.expectEqual(Throttle.Decision{ .schedule = 100 }, t.changed(10, .working));
    try testing.expectEqual(Throttle.Decision.wait, t.changed(20, .working));
    try testing.expectEqual(@as(?i64, 100), t.deadline());

    // A new state goes through at once, and the scheduled call is moot.
    try testing.expectEqual(Throttle.Decision.send, t.changed(30, .blocked));
    try testing.expect(!t.fire(100, .blocked));
    try testing.expectEqual(@as(?i64, null), t.deadline());

    // Records disappearing is a state change too.
    try testing.expectEqual(Throttle.Decision.send, t.changed(40, null));
}

test "program status store: throttle sends the last change of a burst" {
    var t: Throttle = .{};
    _ = t.changed(0, .working);
    try testing.expectEqual(Throttle.Decision{ .schedule = 100 }, t.changed(50, .working));
    try testing.expect(t.fire(100, .working));
    try testing.expect(!t.fire(110, .working));

    // After the interval, a change goes straight through.
    try testing.expectEqual(Throttle.Decision.send, t.changed(200, .working));
}
