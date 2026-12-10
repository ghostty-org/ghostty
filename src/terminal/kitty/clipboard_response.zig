//! Kitty clipboard protocol (OSC 5522) response encoding.

const std = @import("std");
const assert = @import("../../quirks.zig").inlineAssert;
const clipboard = @import("../clipboard.zig");
const oscpkg = @import("../osc.zig");
const protocol = @import("../osc/parsers/kitty_clipboard_protocol.zig");
const command = @import("clipboard_command.zig");

const b64 = std.base64.standard.Encoder;
const Content = clipboard.Content;
const Operation = protocol.Operation;
const Status = protocol.Status;
const Terminator = oscpkg.Terminator;

/// Maximum raw (pre-base64) bytes per DATA packet in read responses.
/// This is specified by the protocol.
pub const read_chunk_size = 4096;

/// Maximum requested MIME types served by a single read request.
/// Requests beyond this simply see no DATA packets for the extras,
/// which is how the protocol communicates an unavailable type anyway.
pub const max_read_mimes = 4;

/// The special MIME type that requests the list of available types.
pub const targets_mime = ".";

/// Maximum MIME types reported in a paste event's targets listing.
pub const max_listing_mimes = 16;

/// A single response packet.
pub const Response = struct {
    op: Operation,
    status: Status,
    primary: bool = false,
    id: []const u8 = "",
    mime: ?[]const u8 = null,
    pw: ?[]const u8 = null,
    /// The raw payload; the encoder base64-encodes it. An empty payload
    /// emits no payload section at all (no ';').
    payload: []const u8 = "",
    terminator: Terminator = .st,

    /// Encode the response. Errors may result in partially written data
    /// so it is up to callers to buffer it if they need to.
    pub fn encode(
        self: *const Response,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        try self.encodeMetadata(writer);
        if (self.payload.len > 0) {
            try writer.writeAll(";");
            try b64.encodeWriter(writer, self.payload);
        }
        try writer.writeAll(self.terminator.string());
    }

    /// Encode the escape prefix and metadata section only: everything
    /// up to (and not including) the payload section and terminator.
    fn encodeMetadata(
        self: *const Response,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        // The exact order of fields here matches what Kitty does.
        try writer.print("\x1b]5522;type={t}:status={t}", .{ self.op, self.status });
        if (self.primary) try writer.writeAll(":loc=primary");
        if (self.id.len > 0) try writer.print(":id={s}", .{self.id});
        if (self.mime) |mime| {
            try writer.writeAll(":mime=");
            try b64.encodeWriter(writer, mime);
        }
        if (self.pw) |pw| {
            try writer.writeAll(":pw=");
            try b64.encodeWriter(writer, pw);
        }
    }
};

/// Encode a full successful read response: the OK packet, the targets
/// listing if requested, DATA chunks for each served representation,
/// and the final DONE packet. This is also the shape of an unsolicited
/// paste event (list=true, pw set to the one-time password).
pub const ReadSuccess = struct {
    primary: bool = false,
    id: []const u8 = "",

    /// One-time password echoed in every packet. Only used for
    /// terminal-initiated paste events.
    pw: ?[]const u8 = null,

    /// True when the targets ('.') listing was requested.
    list: bool = false,

    /// The MIME types available on the clipboard, reported by the
    /// targets listing. Kitty reports these space-separated in one
    /// packet with a trailing newline when non-empty.
    available: []const []const u8 = &.{},

    /// The representations to serve, in request order. Each entry's
    /// data is chunked into DATA packets under its own MIME type. An
    /// entry with empty data produces no packets, which is how the
    /// protocol communicates an unavailable type.
    contents: []const Content = &.{},

    terminator: Terminator = .st,

    pub fn encode(
        self: *const ReadSuccess,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        // Initial read response
        try (Response{
            .op = .read,
            .status = .OK,
            .primary = self.primary,
            .id = self.id,
            .pw = self.pw,
            .terminator = self.terminator,
        }).encode(writer);

        // Listing of mimes if requested
        if (self.list) try self.encodeListing(writer);

        // Encoding of each mime-type + content
        for (self.contents) |content| {
            var i: usize = 0;
            while (i < content.data.len) {
                const n = @min(content.data.len - i, read_chunk_size);
                try (Response{
                    .op = .read,
                    .status = .DATA,
                    .id = self.id,
                    .mime = content.mime,
                    .pw = self.pw,
                    .payload = content.data[i..][0..n],
                    .terminator = self.terminator,
                }).encode(writer);
                i += n;
            }
        }

        // Trailing done.
        try (Response{
            .op = .read,
            .status = .DONE,
            .id = self.id,
            .pw = self.pw,
            .terminator = self.terminator,
        }).encode(writer);
    }

    /// Encode the targets ('.') listing packet. The listing gets a
    /// trailing newline when non-empty.
    fn encodeListing(
        self: *const ReadSuccess,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        const listing: Response = .{
            .op = .read,
            .status = .DATA,
            .id = self.id,
            .mime = targets_mime,
            .pw = self.pw,
            .terminator = self.terminator,
        };
        try listing.encodeMetadata(writer);
        if (self.available.len > 0) {
            try writer.writeAll(";");

            // Join the types into one chunk before encoding. The
            // listing is a DATA packet, so it shares the pre-encoding
            // chunk size bound of any other data packet; types that
            // don't fit are dropped (a listing that large doesn't
            // happen in practice).
            var raw: [read_chunk_size]u8 = undefined;
            var fixed: std.Io.Writer = .fixed(&raw);
            for (self.available, 0..) |mime, i| {
                const sep: usize = if (i > 0) 1 else 0;
                if (fixed.end + sep + mime.len + "\n".len > raw.len) break;
                if (i > 0) fixed.writeAll(" ") catch unreachable;
                fixed.writeAll(mime) catch unreachable;
            }
            fixed.writeAll("\n") catch unreachable;
            try b64.encodeWriter(writer, fixed.buffered());
        }
        try writer.writeAll(self.terminator.string());
    }
};

/// An unsolicited Kitty paste event (mode 5522): a read response that
/// lists the clipboard's available MIME types and carries the one-time
/// password the program uses for its follow-up read.
pub const PasteEvent = struct {
    /// True if the paste came from the primary selection, reported as
    /// `loc=primary` on the OK packet.
    primary: bool = false,

    /// The one-time password, echoed in every packet.
    pw: []const u8,

    /// The MIME types available on the clipboard.
    available: []const []const u8,

    terminator: Terminator = .st,

    pub fn encode(
        self: *const PasteEvent,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        try (ReadSuccess{
            .primary = self.primary,
            .pw = self.pw,
            .list = true,
            .available = self.available,
            .terminator = self.terminator,
        }).encode(writer);
    }
};

/// What the reply to one read request echoes and serves: everything
/// `encodeReadReply` needs besides the result.
pub const ReadRequest = struct {
    primary: bool = false,
    id: []const u8 = "",

    /// The requested types, in request order; only these are served.
    mimes: []const []const u8 = &.{},

    /// True when the targets ('.') listing was requested.
    list: bool = false,

    terminator: Terminator = .st,
};

/// Encode the reply to a read request: for a failure the matching status
/// packet, and for a success the full sequence (see `ReadSuccess`),
/// serving only the requested representations in request order.
pub fn encodeReadReply(
    writer: *std.Io.Writer,
    req: *const ReadRequest,
    result: clipboard.Read.Result,
) std.Io.Writer.Error!void {
    const status: Status = switch (result) {
        .denied => .EPERM,
        .unsupported => .ENOSYS,
        .busy => .EBUSY,
        .io_error => .EIO,
        .success => |success| {
            var served_buf: [max_read_mimes]Content = undefined;
            var served_len: usize = 0;
            for (req.mimes[0..@min(req.mimes.len, max_read_mimes)]) |mime| {
                for (success.contents) |content| {
                    if (!std.mem.eql(u8, content.mime, mime)) continue;
                    served_buf[served_len] = content;
                    served_len += 1;
                    break;
                }
            }

            return (ReadSuccess{
                .primary = req.primary,
                .id = req.id,
                .list = req.list,
                .available = success.available,
                .contents = served_buf[0..served_len],
                .terminator = req.terminator,
            }).encode(writer);
        },
    };

    try (Response{
        .op = .read,
        .status = status,
        .id = req.id,
        .terminator = req.terminator,
    }).encode(writer);
}

/// A read request whose reply is given later (see
/// `clipboard.Read.deferReply`). What the reply echoes is copied into
/// buffers sized by the protocol's limits, so this owns nothing and may
/// be kept, copied, and used from any thread.
pub const DeferredRead = struct {
    primary: bool,
    list: bool,
    terminator: Terminator,
    id_len: u16 = 0,
    pw_len: u16 = 0,
    mimes_len: u8 = 0,
    mime_lens: [max_read_mimes]u16 = @splat(0),
    id_buf: [command.max_id_len]u8 = undefined,
    pw_buf: [command.max_pw_len]u8 = undefined,
    mime_bufs: [max_read_mimes][command.max_mime_len]u8 = undefined,

    /// Copy `req` and the request's effective password (empty for
    /// none). The id and password come from a parsed request, so they
    /// fit. A MIME type that is too long, or beyond `max_read_mimes`, is
    /// dropped: it is simply never served, which is how the protocol
    /// reports an unavailable type.
    pub fn init(req: *const ReadRequest, pw_: []const u8) DeferredRead {
        assert(req.id.len <= command.max_id_len);
        assert(pw_.len <= command.max_pw_len);
        var d: DeferredRead = .{
            .primary = req.primary,
            .list = req.list,
            .terminator = req.terminator,
            .id_len = @intCast(req.id.len),
            .pw_len = @intCast(pw_.len),
        };
        @memcpy(d.id_buf[0..d.id_len], req.id);
        @memcpy(d.pw_buf[0..d.pw_len], pw_);
        for (req.mimes) |m| {
            if (d.mimes_len == max_read_mimes) break;
            if (m.len > command.max_mime_len) continue;
            const i = d.mimes_len;
            d.mime_lens[i] = @intCast(m.len);
            @memcpy(d.mime_bufs[i][0..m.len], m);
            d.mimes_len += 1;
        }
        return d;
    }

    /// The request's id, empty if it had none.
    pub fn id(self: *const DeferredRead) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    /// The request's password, empty if it had none.
    pub fn pw(self: *const DeferredRead) []const u8 {
        return self.pw_buf[0..self.pw_len];
    }

    /// The requested MIME type at `i`, below `mimes_len`.
    pub fn mime(self: *const DeferredRead, i: usize) []const u8 {
        return self.mime_bufs[i][0..self.mime_lens[i]];
    }

    /// The request this was copied from, with its MIME types in
    /// `mimes_buf`. Valid while both this and `mimes_buf` are.
    pub fn request(
        self: *const DeferredRead,
        mimes_buf: *[max_read_mimes][]const u8,
    ) ReadRequest {
        for (0..self.mimes_len) |i| mimes_buf[i] = self.mime(i);
        return .{
            .primary = self.primary,
            .id = self.id(),
            .mimes = mimes_buf[0..self.mimes_len],
            .list = self.list,
            .terminator = self.terminator,
        };
    }

    /// Encode the reply to the request. See `encodeReadReply`.
    pub fn reply(
        self: *const DeferredRead,
        writer: *std.Io.Writer,
        result: clipboard.Read.Result,
    ) std.Io.Writer.Error!void {
        var mimes: [max_read_mimes][]const u8 = undefined;
        try encodeReadReply(writer, &self.request(&mimes), result);
    }
};

/// The commit status that answers a write with `result`.
pub fn writeStatus(result: clipboard.Write.Result) Status {
    return switch (result) {
        .denied => .EPERM,
        .unsupported => .ENOSYS,
        .busy => .EBUSY,
        .invalid_data => .EINVAL,
        .io_error => .EIO,
        .success => .DONE,
    };
}

/// A write transaction whose commit status is given later (see
/// `clipboard.Write.deferReply`). What the reply echoes is copied into
/// buffers sized by the protocol's limits, so this owns nothing and may
/// be kept, copied, and used from any thread.
pub const DeferredWrite = struct {
    terminator: Terminator,
    id_len: u16 = 0,
    pw_len: u16 = 0,
    id_buf: [command.max_id_len]u8 = undefined,
    pw_buf: [command.max_pw_len]u8 = undefined,

    /// Copy the transaction's id and effective password (empty for
    /// none). Both come from a parsed request, so they fit.
    pub fn init(id_: []const u8, pw_: []const u8, terminator: Terminator) DeferredWrite {
        assert(id_.len <= command.max_id_len);
        assert(pw_.len <= command.max_pw_len);
        var d: DeferredWrite = .{
            .terminator = terminator,
            .id_len = @intCast(id_.len),
            .pw_len = @intCast(pw_.len),
        };
        @memcpy(d.id_buf[0..d.id_len], id_);
        @memcpy(d.pw_buf[0..d.pw_len], pw_);
        return d;
    }

    /// The transaction's id, empty if it had none.
    pub fn id(self: *const DeferredWrite) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    /// The transaction's password, empty if it had none.
    pub fn pw(self: *const DeferredWrite) []const u8 {
        return self.pw_buf[0..self.pw_len];
    }

    /// Encode the commit status that answers the write with `result`.
    pub fn reply(
        self: *const DeferredWrite,
        writer: *std.Io.Writer,
        result: clipboard.Write.Result,
    ) std.Io.Writer.Error!void {
        try (Response{
            .op = .write,
            .status = writeStatus(result),
            .id = self.id(),
            .terminator = self.terminator,
        }).encode(writer);
    }
};

test "deferred write: status and echoed id" {
    const testing = std.testing;

    const d: DeferredWrite = .init("42", "secret", .bel);
    try testing.expectEqualStrings("secret", d.pw());

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try d.reply(&writer, .denied);
    try testing.expectEqualStrings(
        "\x1b]5522;type=write:status=EPERM:id=42\x07",
        writer.buffered(),
    );

    writer = .fixed(&buf);
    try d.reply(&writer, .{ .success = .{} });
    try testing.expectEqualStrings(
        "\x1b]5522;type=write:status=DONE:id=42\x07",
        writer.buffered(),
    );
}

test "response: basic status packet" {
    const testing = std.testing;

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try (Response{ .op = .write, .status = .DONE }).encode(&writer);
    try testing.expectEqualStrings(
        "\x1b]5522;type=write:status=DONE\x1b\\",
        writer.buffered(),
    );
}

test "response: id echo and terminator" {
    const testing = std.testing;

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try (Response{
        .op = .write,
        .status = .EPERM,
        .id = "42",
        .terminator = .bel,
    }).encode(&writer);
    try testing.expectEqualStrings(
        "\x1b]5522;type=write:status=EPERM:id=42\x07",
        writer.buffered(),
    );
}

test "response: key order type,status,loc,id,mime,pw and payload" {
    const testing = std.testing;

    var buf: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try (Response{
        .op = .read,
        .status = .DATA,
        .primary = true,
        .id = "x",
        .mime = "text/plain",
        .pw = "otp",
        .payload = "Ghostty",
    }).encode(&writer);
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:status=DATA:loc=primary:id=x" ++
            ":mime=dGV4dC9wbGFpbg==:pw=b3Rw;R2hvc3R0eQ==\x1b\\",
        writer.buffered(),
    );
}

test "read success: empty request is OK then DONE" {
    const testing = std.testing;

    var buf: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try (ReadSuccess{ .id = "7" }).encode(&writer);
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:status=OK:id=7\x1b\\" ++
            "\x1b]5522;type=read:status=DONE:id=7\x1b\\",
        writer.buffered(),
    );
}

test "read success: targets listing with text" {
    const testing = std.testing;

    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try (ReadSuccess{ .list = true, .available = &.{"text/plain"} }).encode(&writer);
    // "." => "Lg==", "text/plain\n" => "dGV4dC9wbGFpbgo="
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:status=OK\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=Lg==;dGV4dC9wbGFpbgo=\x1b\\" ++
            "\x1b]5522;type=read:status=DONE\x1b\\",
        writer.buffered(),
    );
}

test "read success: targets listing joins multiple types" {
    const testing = std.testing;

    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try (ReadSuccess{
        .list = true,
        .available = &.{ "text/plain", "image/png" },
    }).encode(&writer);
    // Payload is base64 of "text/plain image/png\n".
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:status=OK\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=Lg==;dGV4dC9wbGFpbiBpbWFnZS9wbmcK\x1b\\" ++
            "\x1b]5522;type=read:status=DONE\x1b\\",
        writer.buffered(),
    );
}

test "read success: empty targets listing packet still sent" {
    const testing = std.testing;

    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try (ReadSuccess{ .list = true }).encode(&writer);
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:status=OK\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=Lg==\x1b\\" ++
            "\x1b]5522;type=read:status=DONE\x1b\\",
        writer.buffered(),
    );
}

test "read success: data chunks under requested mime" {
    const testing = std.testing;

    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try (ReadSuccess{
        .contents = &.{.{ .mime = "text/plain", .data = "Ghostty" }},
    }).encode(&writer);
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:status=OK\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;R2hvc3R0eQ==\x1b\\" ++
            "\x1b]5522;type=read:status=DONE\x1b\\",
        writer.buffered(),
    );
}

test "read success: each representation carries its own data" {
    const testing = std.testing;

    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try (ReadSuccess{
        .contents = &.{
            .{ .mime = "text/plain", .data = "hello" },
            .{ .mime = "image/png", .data = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a" },
        },
    }).encode(&writer);
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:status=OK\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;aGVsbG8=\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=aW1hZ2UvcG5n;iVBORw0KGgo=\x1b\\" ++
            "\x1b]5522;type=read:status=DONE\x1b\\",
        writer.buffered(),
    );
}

test "read success: chunking at read_chunk_size" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const data: [read_chunk_size + 1]u8 = @splat('z');
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    try (ReadSuccess{
        .contents = &.{.{ .mime = "text/plain", .data = &data }},
    }).encode(&aw.writer);

    // OK + 2 DATA packets + DONE = 4 packets.
    const count = std.mem.count(u8, aw.written(), "\x1b]5522;");
    try testing.expectEqual(@as(usize, 4), count);

    // The first chunk is exactly read_chunk_size bytes, base64 encoded
    // with padding.
    const Encoder = std.base64.standard.Encoder;
    var chunk_buf: [Encoder.calcSize(read_chunk_size)]u8 = undefined;
    const first = Encoder.encode(&chunk_buf, data[0..read_chunk_size]);
    try testing.expect(std.mem.indexOf(u8, aw.written(), first) != null);
}

test "read success: no data packets for empty clipboard" {
    const testing = std.testing;

    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try (ReadSuccess{
        .contents = &.{.{ .mime = "text/plain", .data = "" }},
    }).encode(&writer);
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:status=OK\x1b\\" ++
            "\x1b]5522;type=read:status=DONE\x1b\\",
        writer.buffered(),
    );
}

test "read success: paste event carries pw in every packet" {
    const testing = std.testing;

    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try (ReadSuccess{
        .list = true,
        .pw = "otp",
        .available = &.{"text/plain"},
    }).encode(&writer);
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:status=OK:pw=b3Rw\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=Lg==:pw=b3Rw;dGV4dC9wbGFpbgo=\x1b\\" ++
            "\x1b]5522;type=read:status=DONE:pw=b3Rw\x1b\\",
        writer.buffered(),
    );
}

test "paste event: pw in every packet, listing of every type" {
    const testing = std.testing;

    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try (PasteEvent{
        .pw = "otp",
        .available = &.{ "text/plain", "image/png" },
    }).encode(&writer);
    // Payload is base64 of "text/plain image/png\n".
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:status=OK:pw=b3Rw\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=Lg==:pw=b3Rw;dGV4dC9wbGFpbiBpbWFnZS9wbmcK\x1b\\" ++
            "\x1b]5522;type=read:status=DONE:pw=b3Rw\x1b\\",
        writer.buffered(),
    );
}

test "paste event: primary is reported only on the OK packet" {
    const testing = std.testing;

    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try (PasteEvent{
        .primary = true,
        .pw = "otp",
        .available = &.{"text/plain"},
        .terminator = .bel,
    }).encode(&writer);
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:status=OK:loc=primary:pw=b3Rw\x07" ++
            "\x1b]5522;type=read:status=DATA:mime=Lg==:pw=b3Rw;dGV4dC9wbGFpbgo=\x07" ++
            "\x1b]5522;type=read:status=DONE:pw=b3Rw\x07",
        writer.buffered(),
    );
}

test "paste event: empty listing packet is still sent" {
    const testing = std.testing;

    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try (PasteEvent{ .pw = "otp", .available = &.{} }).encode(&writer);
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:status=OK:pw=b3Rw\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=Lg==:pw=b3Rw\x1b\\" ++
            "\x1b]5522;type=read:status=DONE:pw=b3Rw\x1b\\",
        writer.buffered(),
    );
}

test "read reply: failures are status packets" {
    const testing = std.testing;

    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    const req: ReadRequest = .{ .id = "a", .mimes = &.{"text/plain"} };
    try encodeReadReply(&writer, &req, .denied);
    try encodeReadReply(&writer, &req, .unsupported);
    try encodeReadReply(&writer, &req, .busy);
    try encodeReadReply(&writer, &req, .io_error);
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:status=EPERM:id=a\x1b\\" ++
            "\x1b]5522;type=read:status=ENOSYS:id=a\x1b\\" ++
            "\x1b]5522;type=read:status=EBUSY:id=a\x1b\\" ++
            "\x1b]5522;type=read:status=EIO:id=a\x1b\\",
        writer.buffered(),
    );
}

test "read reply: serves only what was asked for, in request order" {
    const testing = std.testing;

    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try encodeReadReply(&writer, &.{
        .mimes = &.{ "text/html", "text/plain" },
    }, .{ .success = .{ .contents = &.{
        .{ .mime = "text/plain", .data = "hi" },
        .{ .mime = "image/png", .data = "png" },
        .{ .mime = "text/html", .data = "<b>" },
    } } });
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:status=OK\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=dGV4dC9odG1s;PGI+\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;aGk=\x1b\\" ++
            "\x1b]5522;type=read:status=DONE\x1b\\",
        writer.buffered(),
    );
}

test "deferred read: replies as the request it was made from" {
    const testing = std.testing;

    const req: ReadRequest = .{
        .primary = true,
        .id = "x1",
        .mimes = &.{"text/plain"},
        .list = true,
        .terminator = .bel,
    };
    const result: clipboard.Read.Result = .{ .success = .{
        .contents = &.{.{ .mime = "text/plain", .data = "hi" }},
        .available = &.{"text/plain"},
    } };

    var want_buf: [512]u8 = undefined;
    var want: std.Io.Writer = .fixed(&want_buf);
    try encodeReadReply(&want, &req, result);

    // A copy, taken from the request's memory and then used.
    const d = d: {
        var scratch: [2][16]u8 = undefined;
        @memcpy(scratch[0][0..2], "x1");
        @memcpy(scratch[1][0..10], "text/plain");
        break :d DeferredRead.init(&.{
            .primary = true,
            .id = scratch[0][0..2],
            .mimes = &.{scratch[1][0..10]},
            .list = true,
            .terminator = .bel,
        }, "secret");
    };
    var got_buf: [512]u8 = undefined;
    var got: std.Io.Writer = .fixed(&got_buf);
    try d.reply(&got, result);
    try testing.expectEqualStrings(want.buffered(), got.buffered());
    try testing.expectEqualStrings("secret", d.pw());
}

test "deferred read: drops MIME types past the limits" {
    const testing = std.testing;

    const long: [command.max_mime_len + 1]u8 = @splat('a');
    const d: DeferredRead = .init(&.{
        .mimes = &.{ "a", &long, "b", "c", "d", "e" },
    }, "");
    try testing.expectEqual(@as(u8, max_read_mimes), d.mimes_len);
    try testing.expectEqualStrings("a", d.mime(0));
    try testing.expectEqualStrings("b", d.mime(1));
    try testing.expectEqualStrings("d", d.mime(3));
    try testing.expectEqualStrings("", d.pw());
}
