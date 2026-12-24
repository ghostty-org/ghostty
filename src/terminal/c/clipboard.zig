//! Deferred clipboard replies: answering a clipboard read or write after
//! the clipboard_read or clipboard_write callback has returned.

const std = @import("std");
const testing = std.testing;
const lib = @import("../lib.zig");
const clipboard = @import("../clipboard.zig");
const terminal_c = @import("terminal.zig");
const Terminal = terminal_c.Terminal;
const Effects = terminal_c.Effects;
const ClipboardRead = terminal_c.ClipboardRead;
const ClipboardReadReply = terminal_c.ClipboardReadReply;
const ClipboardWrite = terminal_c.ClipboardWrite;
const ClipboardWriteReply = terminal_c.ClipboardWriteReply;
const Result = @import("result.zig").Result;

/// C: GhosttyClipboardReadDeferred
///
/// An owned clipboard read whose reply is given later.
pub const ReadDeferred = ?*ReadDeferredImpl;

pub const ReadDeferredImpl = struct {
    alloc: std.mem.Allocator,

    /// The terminal the request came from. Only compared, never followed,
    /// so it may dangle once that terminal is freed.
    terminal: Terminal,

    deferred: clipboard.Read.Deferred,
};

/// C: GhosttyClipboardWriteDeferred
///
/// An owned clipboard write whose reply is given later.
pub const WriteDeferred = ?*WriteDeferredImpl;

pub const WriteDeferredImpl = struct {
    alloc: std.mem.Allocator,

    /// The terminal the request came from. Only compared, never followed,
    /// so it may dangle once that terminal is freed.
    terminal: Terminal,

    deferred: clipboard.Write.Deferred,
};

pub fn read_defer(
    request_: ?*const ClipboardRead,
    out_: ?*ReadDeferred,
) callconv(lib.calling_conv) Result {
    const out = out_ orelse return .invalid_value;
    out.* = null;
    const request = request_ orelse return .invalid_value;
    const ctx: *const Effects.ClipboardReadCtx = @ptrCast(@alignCast(request.ctx));

    // Allocate before taking the reply, so running out of memory leaves
    // the request to be answered as usual.
    const alloc = ctx.wrapper.terminal.gpa();
    const d = alloc.create(ReadDeferredImpl) catch return .out_of_memory;
    const deferred = ctx.read.deferReply() orelse {
        alloc.destroy(d);
        return .no_value;
    };
    d.* = .{ .alloc = alloc, .terminal = ctx.wrapper, .deferred = deferred };
    out.* = d;
    return .success;
}

pub fn read_deferred_free(deferred_: ReadDeferred) callconv(lib.calling_conv) void {
    const d = deferred_ orelse return;
    d.alloc.destroy(d);
}

pub fn terminal_read_reply(
    terminal_: Terminal,
    deferred_: ReadDeferred,
    reply_: ?*const ClipboardReadReply,
) callconv(lib.calling_conv) Result {
    const wrapper = terminal_ orelse return .invalid_value;
    const d = deferred_ orelse return .invalid_value;
    const c_reply = reply_ orelse return .invalid_value;
    if (d.terminal != wrapper) return .invalid_value;
    if (!lib.sizedCheck(.input, c_reply)) return .invalid_value;

    const Answer = struct {
        handler: *terminal_c.Handler,
        deferred: *const clipboard.Read.Deferred,

        pub fn reply(self: @This(), result: clipboard.Read.Result) void {
            self.handler.replyClipboardRead(self.deferred, result);
        }
    };
    Effects.clipboardReadAnswer(wrapper.terminal.gpa(), c_reply, Answer{
        .handler = &wrapper.stream.handler,
        .deferred = &d.deferred,
    }) catch return .out_of_memory;

    read_deferred_free(d);
    return .success;
}

pub fn write_defer(
    request_: ?*const ClipboardWrite,
    out_: ?*WriteDeferred,
) callconv(lib.calling_conv) Result {
    const out = out_ orelse return .invalid_value;
    out.* = null;
    const request = request_ orelse return .invalid_value;
    const ctx: *const Effects.ClipboardWriteCtx = @ptrCast(@alignCast(request.ctx));

    // Allocate before taking the reply, so running out of memory leaves
    // the request to be answered as usual.
    const alloc = ctx.wrapper.terminal.gpa();
    const d = alloc.create(WriteDeferredImpl) catch return .out_of_memory;
    const deferred = ctx.write.deferReply() orelse {
        alloc.destroy(d);
        return .no_value;
    };
    d.* = .{ .alloc = alloc, .terminal = ctx.wrapper, .deferred = deferred };
    out.* = d;
    return .success;
}

pub fn write_deferred_free(deferred_: WriteDeferred) callconv(lib.calling_conv) void {
    const d = deferred_ orelse return;
    d.alloc.destroy(d);
}

pub fn terminal_write_reply(
    terminal_: Terminal,
    deferred_: WriteDeferred,
    reply_: ?*const ClipboardWriteReply,
) callconv(lib.calling_conv) Result {
    const wrapper = terminal_ orelse return .invalid_value;
    const d = deferred_ orelse return .invalid_value;
    const reply = reply_ orelse return .invalid_value;
    if (d.terminal != wrapper) return .invalid_value;
    if (!lib.sizedCheck(.input, reply)) return .invalid_value;

    wrapper.stream.handler.replyClipboardWrite(
        &d.deferred,
        Effects.clipboardWriteResult(reply),
    );
    write_deferred_free(d);
    return .success;
}

/// Test effects that defer every clipboard request.
const TestDefer = struct {
    var written: std.ArrayList(u8) = .empty;
    var read: ReadDeferred = null;
    var write: WriteDeferred = null;
    var defer_result: Result = .success;
    var second_defer: Result = .success;
    var granted: bool = false;

    fn reset() void {
        written.deinit(testing.allocator);
        written = .empty;
        read = null;
        write = null;
        defer_result = .success;
        second_defer = .success;
        granted = false;
    }

    fn writePty(_: Terminal, _: ?*anyopaque, ptr: [*]const u8, len: usize) callconv(lib.calling_conv) void {
        written.appendSlice(testing.allocator, ptr[0..len]) catch @panic("OOM");
    }

    fn clipboardRead(_: Terminal, _: ?*anyopaque, request: *const ClipboardRead) callconv(lib.calling_conv) void {
        granted = request.granted;
        defer_result = read_defer(request, &read);

        // Already answered by deferring: both are ignored.
        var again: ReadDeferred = null;
        second_defer = read_defer(request, &again);
        const reply: ClipboardReadReply = .{
            .size = @sizeOf(ClipboardReadReply),
            .result = .denied,
            .contents = null,
            .contents_len = 0,
            .available = null,
            .available_len = 0,
            .remember = false,
        };
        request.reply(request, &reply);
    }

    fn clipboardWrite(_: Terminal, _: ?*anyopaque, request: *const ClipboardWrite) callconv(lib.calling_conv) void {
        granted = request.granted;
        defer_result = write_defer(request, &write);
        const reply: ClipboardWriteReply = .{
            .size = @sizeOf(ClipboardWriteReply),
            .result = .io_error,
            .remember = false,
        };
        request.reply(request, &reply);
    }

    fn readReply(result: clipboard.Read.Status, data: []const u8, remember: bool) ClipboardReadReply {
        const S = struct {
            var contents: [1]terminal_c.ClipboardContent = undefined;
        };
        const mime: []const u8 = "text/plain";
        S.contents[0] = .{ .mime = .init(mime), .data = .init(data) };
        return .{
            .size = @sizeOf(ClipboardReadReply),
            .result = result,
            .contents = &S.contents,
            .contents_len = 1,
            .available = null,
            .available_len = 0,
            .remember = remember,
        };
    }

    fn newTerminal() !Terminal {
        var t: Terminal = null;
        try testing.expectEqual(Result.success, terminal_c.new(&lib.alloc.test_allocator, &t, 80, 24));
        errdefer terminal_c.free(t);
        try testing.expectEqual(Result.success, terminal_c.set(t, .write_pty, @ptrCast(&writePty)));
        try testing.expectEqual(Result.success, terminal_c.set(t, .clipboard_read, @ptrCast(&clipboardRead)));
        try testing.expectEqual(Result.success, terminal_c.set(t, .clipboard_write, @ptrCast(&clipboardWrite)));
        return t;
    }
};

test "deferred clipboard read is answered after the callback" {
    const S = TestDefer;
    S.reset();
    defer S.reset();
    const t = try S.newTerminal();
    defer terminal_c.free(t);

    // Nothing is sent while the callback runs, and the reply it tried to
    // give after deferring is ignored, as is a second defer.
    const osc52 = "\x1B]52;c;?\x1B\\";
    terminal_c.vt_write(t, osc52, osc52.len);
    try testing.expectEqual(Result.success, S.defer_result);
    try testing.expectEqual(Result.no_value, S.second_defer);
    try testing.expectEqual(0, S.written.items.len);

    var reply = S.readReply(.success, "hello", false);
    try testing.expectEqual(Result.success, terminal_read_reply(t, S.read, &reply));
    try testing.expectEqualStrings("\x1B]52;c;aGVsbG8=\x1B\\", S.written.items);

    // An OSC 5522 read, whose reply asks to remember: the next request
    // with the same password arrives granted. pw="secret", name="app".
    S.written.clearRetainingCapacity();
    const kitty = "\x1B]5522;type=read:id=1:pw=c2VjcmV0:name=YXBw;dGV4dC9wbGFpbg==\x07";
    terminal_c.vt_write(t, kitty, kitty.len);
    try testing.expect(!S.granted);
    try testing.expectEqual(0, S.written.items.len);
    reply = S.readReply(.success, "hi", true);
    try testing.expectEqual(Result.success, terminal_read_reply(t, S.read, &reply));
    try testing.expectEqualStrings(
        "\x1B]5522;type=read:status=OK:id=1\x07" ++
            "\x1B]5522;type=read:status=DATA:id=1:mime=dGV4dC9wbGFpbg==;aGk=\x07" ++
            "\x1B]5522;type=read:status=DONE:id=1\x07",
        S.written.items,
    );

    S.written.clearRetainingCapacity();
    terminal_c.vt_write(t, kitty, kitty.len);
    try testing.expect(S.granted);
    reply = S.readReply(.denied, "", false);
    try testing.expectEqual(Result.success, terminal_read_reply(t, S.read, &reply));
    try testing.expectEqualStrings("\x1B]5522;type=read:status=EPERM:id=1\x07", S.written.items);
}

test "deferred clipboard read rejects misuse and frees without a terminal" {
    const S = TestDefer;
    S.reset();
    defer S.reset();
    const t = try S.newTerminal();
    const other = try S.newTerminal();
    defer terminal_c.free(other);

    try testing.expectEqual(Result.invalid_value, read_defer(null, &S.read));

    const osc52 = "\x1B]52;c;?\x1B\\";
    terminal_c.vt_write(t, osc52, osc52.len);
    const d = S.read;
    try testing.expect(d != null);

    // Another terminal, a missing reply, or one too small to hold its
    // result leave the handle untouched.
    var reply = S.readReply(.success, "hello", false);
    try testing.expectEqual(Result.invalid_value, terminal_read_reply(other, d, &reply));
    try testing.expectEqual(Result.invalid_value, terminal_read_reply(t, d, null));
    try testing.expectEqual(Result.invalid_value, terminal_read_reply(t, null, &reply));
    reply.size = @offsetOf(ClipboardReadReply, "result");
    try testing.expectEqual(Result.invalid_value, terminal_read_reply(t, d, &reply));
    try testing.expectEqual(0, S.written.items.len);

    // The handle outlives its terminal and can still be freed.
    terminal_c.free(t);
    read_deferred_free(d);
    read_deferred_free(null);
}

test "deferred clipboard write is answered after the callback" {
    const S = TestDefer;
    S.reset();
    defer S.reset();
    const t = try S.newTerminal();
    defer terminal_c.free(t);

    // An OSC 5522 write sends nothing at its commit, and its status
    // later. pw="secret", name="app".
    const begin = "\x1B]5522;type=write:id=7:pw=c2VjcmV0:name=YXBw\x07";
    const data = "\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;aGk=\x07";
    const commit = "\x1B]5522;type=wdata\x07";
    terminal_c.vt_write(t, begin, begin.len);
    terminal_c.vt_write(t, data, data.len);
    terminal_c.vt_write(t, commit, commit.len);
    try testing.expectEqual(Result.success, S.defer_result);
    try testing.expect(!S.granted);
    try testing.expectEqual(0, S.written.items.len);

    var reply: ClipboardWriteReply = .{
        .size = @sizeOf(ClipboardWriteReply),
        .result = .success,
        .remember = true,
    };
    try testing.expectEqual(Result.invalid_value, terminal_write_reply(t, S.write, null));
    try testing.expectEqual(Result.success, terminal_write_reply(t, S.write, &reply));
    try testing.expectEqualStrings("\x1B]5522;type=write:status=DONE:id=7\x07", S.written.items);

    // It was remembered.
    S.written.clearRetainingCapacity();
    terminal_c.vt_write(t, begin, begin.len);
    terminal_c.vt_write(t, data, data.len);
    terminal_c.vt_write(t, commit, commit.len);
    try testing.expect(S.granted);
    write_deferred_free(S.write);
    try testing.expectEqual(0, S.written.items.len);

    // An OSC 52 write defers too, and its reply sends nothing.
    const osc52 = "\x1B]52;c;aGk=\x1B\\";
    terminal_c.vt_write(t, osc52, osc52.len);
    try testing.expectEqual(Result.success, S.defer_result);
    reply.remember = false;
    try testing.expectEqual(Result.success, terminal_write_reply(t, S.write, &reply));
    try testing.expectEqual(0, S.written.items.len);
}
