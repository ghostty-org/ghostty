const std = @import("std");
const osc = @import("osc.zig");
const kitty_clipboard = @import("kitty/clipboard.zig");

/// The clipboard destination for a write.
pub const Location = enum(c_int) {
    standard = 0,
    selection = 1,
    primary = 2,
    _,
};

/// MIME types that name plain text across the platforms terminals run
/// on. We accept the union everywhere since serving text under any of these
/// names is harmless.
pub fn isTextMime(mime: []const u8) bool {
    const names: []const []const u8 = &.{
        "text/plain",
        "text/plain;charset=utf-8",
        "UTF8_STRING",
        "TEXT",
        "STRING",
    };
    for (names) |n| if (std.mem.eql(u8, mime, n)) return true;
    return false;
}

/// A single representation of clipboard data.
///
/// The MIME type and data are borrowed and only valid for the duration of a
/// clipboard write callback. Data is binary-safe.
pub const Content = struct {
    mime: []const u8,
    data: []const u8,
};

/// Requests content of a specific mime-type. For now this is used for
/// on-demand clipboard access since content can be large (particularly
/// non-text content), but it is generic so that this could handle other
/// mime-typed sources in the future like maybe drag-and-drop.
///
/// C: GhosttyMimeReader
pub const MimeReader = struct {
    /// Passed through to `read_fn`.
    ctx: ?*anyopaque = null,

    /// Write all the data of the representation named by `mime` to
    /// `sink`, in as many writes as is convenient. The mime and sink
    /// are borrowed, only valid for the duration of the call, and
    /// nothing written to the sink is retained, so the data may be
    /// borrowed from anywhere. Return error.ReadFailed if the data
    /// can't be produced and propagate error.WriteFailed from the
    /// sink.
    read_fn: *const fn (
        ctx: ?*anyopaque,
        mime: []const u8,
        sink: *std.Io.Writer,
    ) Error!void,

    pub const Error = error{
        /// The data could not be read.
        ReadFailed,
    } || std.Io.Writer.Error;

    pub fn read(
        self: MimeReader,
        mime: []const u8,
        sink: *std.Io.Writer,
    ) Error!void {
        return self.read_fn(self.ctx, mime, sink);
    }
};

/// A request from the running program to write a clipboard.
///
/// Writes are synchronous: the effect callback must answer through `reply`
/// before it returns, and the request (including its reply context) is
/// invalid afterwards. An embedder that needs user consent must block until
/// it has an answer; the VT stream waits with it. Protocols without a write
/// acknowledgement (OSC 52, OSC 1337 Copy) discard the reply.
///
/// Or the request can be deferred with `deferReply`, which takes the
/// reply out of the terminal's hands so the embedder can ask the user,
/// or finish the write, without blocking the stream and answer later.
///
/// Contents are borrowed and only valid for the duration of the callback.
/// An empty contents slice clears the destination.
pub const Write = struct {
    location: Location,
    contents: []const Content,

    /// Name of the writing program for permission prompts, if the
    /// protocol carries one. Empty otherwise.
    name: []const u8,

    /// True if the terminal already holds a session grant for this
    /// request (kitty clipboard protocol passwords). The embedder should
    /// skip any permission prompt and perform the write.
    granted: bool,

    /// True if the program supplied a session password, so the embedder
    /// may offer to remember the user's decision via
    /// Result.Success.remember. When false, remember is ignored.
    can_remember: bool,

    /// Terminal-owned reply state, only valid during the callback.
    reply_ctx: *anyopaque,
    reply_fn: *const fn (*anyopaque, Result) void,

    /// Terminal-owned. Set only for requests that may be answered after
    /// the callback returns; see `deferReply`.
    defer_fn: ?*const fn (*anyopaque) ?Deferred = null,

    /// Answer the write. May be called at most once; later calls are
    /// ignored.
    pub fn reply(self: Write, result: Result) void {
        self.reply_fn(self.reply_ctx, result);
    }

    /// Answer the write later instead of during the callback. The
    /// terminal sends nothing for this request, and the returned value
    /// writes the reply whenever the embedder has one. The contents are
    /// still borrowed only for the duration of the callback, so an
    /// embedder that defers copies what it keeps.
    ///
    /// Returns null if this request can't be deferred or was already
    /// answered; the callback must then reply as usual. Counts as the
    /// one answer `reply` allows.
    ///
    /// The program may give up waiting for an OSC 5522 commit status, so
    /// drop a deferred reply that is no longer wanted rather than sending
    /// it long after the request.
    pub fn deferReply(self: Write) ?Deferred {
        const func = self.defer_fn orelse return null;
        return func(self.reply_ctx);
    }

    /// A deferred write reply. This is a plain value that owns nothing,
    /// so it may be kept for as long as needed, copied, and used from
    /// any thread. An OSC 5522 program is waiting for the commit status,
    /// so use it once.
    ///
    /// `Handler.replyClipboardWrite` answers it through the terminal,
    /// which is the way to honor `Result.Success.remember`; `reply`
    /// writes the same bytes anywhere, and remembers nothing.
    pub const Deferred = union(enum) {
        /// A write on a protocol without a write acknowledgement (OSC 52,
        /// OSC 1337 Copy). Its reply writes nothing, so an embedder can
        /// treat every write alike.
        none,

        /// A Kitty clipboard protocol (OSC 5522) write, answered with its
        /// commit status.
        kitty: kitty_clipboard.DeferredWrite,

        /// Write the reply to `writer`, which the embedder then delivers
        /// to the program (e.g. its pty). See
        /// `kitty_clipboard.DeferredWrite.reply`.
        pub fn reply(
            self: *const Deferred,
            writer: *std.Io.Writer,
            result: Result,
        ) std.Io.Writer.Error!void {
            switch (self.*) {
                .none => {},
                .kitty => |*k| try k.reply(writer, result),
            }
        }
    };

    /// The status of a clipboard write reply.
    pub const Status = enum(c_int) {
        success = 0,
        denied = 1,
        unsupported = 2,
        busy = 3,
        invalid_data = 4,
        io_error = 5,
        _,
    };

    /// The reply to a clipboard write.
    pub const Result = union(enum) {
        /// The write was denied by policy or the user.
        denied,

        /// The embedder cannot write this clipboard.
        unsupported,

        /// The clipboard is temporarily unavailable.
        busy,

        /// One or more representations contain invalid data.
        invalid_data,

        /// Writing the clipboard failed.
        io_error,

        /// The write succeeded.
        success: Success,

        pub const Success = struct {
            /// Record a session grant so future requests from the same
            /// program skip the permission prompt. Only honored when the
            /// request set `can_remember`.
            remember: bool = false,
        };
    };
};

/// A request from the running program to read a clipboard.
///
/// Reads are synchronous: the effect callback must answer through `reply`
/// before it returns, and the request (including its reply context) is
/// invalid afterwards. An embedder that needs user consent must block until
/// it has an answer; the VT stream waits with it.
///
/// Or the request can be deferred with `deferReply`, which takes the
/// reply out of the terminal's hands so the embedder can ask the user
/// without blocking the stream and answer later.
pub const Read = struct {
    location: Location,

    /// The MIME types the program wants, in order of preference. The
    /// reply should carry every requested representation the clipboard
    /// has; unrequested ones are ignored. Protocols that only carry text
    /// (OSC 52) request "text/plain".
    mimes: []const []const u8,

    /// The program also wants the list of MIME types available on the
    /// clipboard, delivered as Result.Success.available.
    list: bool,

    /// Name of the requesting program for permission prompts, if the
    /// protocol carries one. Empty otherwise.
    name: []const u8,

    /// True if the terminal already holds a session grant for this
    /// request (kitty clipboard protocol passwords). The embedder should
    /// skip any permission prompt and serve the read.
    ///
    /// Always false when mimes is empty: such a request is served
    /// without a prompt (kitty's targets-listing exemption), so the
    /// terminal never consults grants for it and a one-time password
    /// is preserved for the follow-up data read.
    granted: bool,

    /// True if the program supplied a session password, so the embedder
    /// may offer to remember the user's decision via
    /// Result.Success.remember. When false, remember is ignored.
    can_remember: bool,

    /// Terminal-owned reply state, only valid during the callback.
    ///
    /// The result is delivered through a call rather than returned so
    /// the terminal consumes it while the embedder's memory is still
    /// alive; a returned slice would have to outlive the callback.
    reply_ctx: *anyopaque,
    reply_fn: *const fn (*anyopaque, Result) void,

    /// Terminal-owned. Set only for requests that may be answered after
    /// the callback returns; see `deferReply`.
    defer_fn: ?*const fn (*anyopaque) ?Deferred = null,

    /// Answer the read. May be called at most once; later calls are
    /// ignored. Result memory is borrowed only for the duration of this
    /// call.
    pub fn reply(self: Read, result: Result) void {
        self.reply_fn(self.reply_ctx, result);
    }

    /// Answer the read later instead of during the callback. The
    /// terminal sends nothing for this request, and the returned value
    /// writes the reply whenever the embedder has one.
    ///
    /// Returns null if this request can't be deferred or was already
    /// answered; the callback must then reply as usual. Counts as the
    /// one answer `reply` allows.
    ///
    /// The program may give up waiting, and an OSC 52 reply carries
    /// nothing that ties it to its request, so a reply sent long after
    /// the request, or after the program it came from has exited, can
    /// arrive as input to something else. Drop a deferred reply that is
    /// no longer wanted rather than sending it late.
    pub fn deferReply(self: Read) ?Deferred {
        const func = self.defer_fn orelse return null;
        return func(self.reply_ctx);
    }

    /// A deferred read reply. This is a plain value that owns nothing,
    /// so it may be kept for as long as needed, copied, and used from
    /// any thread. The program is waiting for the answer, so use it
    /// once.
    ///
    /// `Handler.replyClipboardRead` answers it through the terminal,
    /// which is the way to honor `Result.Success.remember`; `reply`
    /// writes the same bytes anywhere, and remembers nothing.
    pub const Deferred = union(enum) {
        /// An OSC 52 read.
        osc52: Osc52,

        /// A Kitty clipboard protocol (OSC 5522) read, answered in that
        /// protocol with every requested type the result has.
        kitty: kitty_clipboard.DeferredRead,

        /// What the reply to an OSC 52 read echoes.
        pub const Osc52 = struct {
            location: Location,
            terminator: osc.Terminator,

            /// Write the reply to `writer`. It carries only text: the
            /// first representation with a text MIME type (see
            /// `isTextMime`) on success, and an empty clipboard for any
            /// failure.
            pub fn reply(
                self: *const Osc52,
                writer: *std.Io.Writer,
                result: Result,
            ) std.Io.Writer.Error!void {
                const data: []const u8 = switch (result) {
                    .denied, .unsupported, .busy, .io_error => "",
                    .success => |s| for (s.contents) |c| {
                        if (isTextMime(c.mime)) break c.data;
                    } else "",
                };
                const kind: u8 = switch (self.location) {
                    .selection => 's',
                    .primary => 'p',
                    .standard, _ => 'c',
                };
                try writer.print("\x1b]52;{c};", .{kind});
                try std.base64.standard.Encoder.encodeWriter(writer, data);
                try writer.writeAll(self.terminator.string());
            }
        };

        /// Write the reply to `writer`, which the embedder then delivers
        /// to the program (e.g. its pty). See `Osc52.reply` and
        /// `kitty_clipboard.DeferredRead.reply`.
        pub fn reply(
            self: *const Deferred,
            writer: *std.Io.Writer,
            result: Result,
        ) std.Io.Writer.Error!void {
            switch (self.*) {
                inline else => |*v| try v.reply(writer, result),
            }
        }
    };

    /// The status of a clipboard read reply.
    pub const Status = enum(c_int) {
        success = 0,
        denied = 1,
        unsupported = 2,
        busy = 3,
        io_error = 4,
        _,
    };

    /// The reply to a clipboard read.
    pub const Result = union(enum) {
        /// The read was denied by policy or the user.
        denied,

        /// The embedder cannot read this clipboard.
        unsupported,

        /// The clipboard is temporarily unavailable.
        busy,

        /// Reading the clipboard failed.
        io_error,

        /// The read succeeded. All memory is borrowed for the duration
        /// of the reply call.
        success: Success,

        pub const Success = struct {
            /// Representations of the clipboard contents, one per
            /// requested MIME type the clipboard has. Protocols that
            /// carry a single text value use the first entry with a
            /// text MIME type (see isTextMime).
            contents: []const Content = &.{},

            /// All MIME types available on the clipboard. Only used when
            /// the request set `list`.
            available: []const []const u8 = &.{},

            /// Record a session grant so future requests from the same
            /// program skip the permission prompt. Only honored when the
            /// request set `can_remember`.
            remember: bool = false,
        };
    };
};

test isTextMime {
    const testing = std.testing;
    try testing.expect(isTextMime("text/plain"));
    try testing.expect(isTextMime("UTF8_STRING"));
    try testing.expect(!isTextMime("image/png"));
    try testing.expect(!isTextMime("."));
}
