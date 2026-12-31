//! OSC 7577: Program Resume Protocol
//!
//! Specification: https://www.superlogical.com/rex/docs/build/program-resume
//!
//! A program uses this protocol to tell the terminal which command brings
//! it back after a restart. Each report is a list of `key=value` pairs
//! separated by colons, and the last one is a hash called the `mac`:
//!
//! ```
//! ESC ] 7577 ; pid=74877:time=1795543200:argv=bnZpbQ==:mac=c651... ESC \
//! ```
//!
//! Every report ends in one of three ways:
//!
//! - **Ignored.** The report has no effect at all. Its `mac` is wrong, its
//!   time is more than a minute off, it doesn't name one process, or it is
//!   older than the last report from the same process.
//! - **Rejected.** The `mac` and time are good but something else is
//!   wrong. The process's command is removed, since it is out of date.
//! - **Accepted.** The report sets the process's command, or removes it
//!   with `clear=1`.
//!
//! The OSC parser has neither the token nor a clock, so it only splits the
//! `mac` from the rest. `Command.verify` does the checks, with the token
//! and the history of earlier reports that a `State` keeps. In
//! libghostty-vt, `stream_terminal.Handler` does all of this and calls its
//! `program_resume` effect, so most code never uses this file directly.
//!
//! Example:
//!
//! ```zig
//! var p: osc.Parser = .init(alloc);
//! defer p.deinit();
//! p.nextSlice("7577;pid=74877:time=1795543200:argv=bnZpbQ==:mac=c651...");
//! const cmd = p.end('\x1b').?.program_resume;
//!
//! var state: program_resume.State = try .init(token);
//! const report = cmd.verify(&state, now) orelse return; // ignored
//! report.pid; // 74877
//! report.argv; // "bnZpbQ==", or empty if rejected or cleared
//!
//! var it = report.args();
//! while (it.next()) |arg| try Report.writeText(arg, writer); // "nvim"
//! ```

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../../../quirks.zig").inlineAssert;
const lib = @import("../../lib.zig");
const osc = @import("../../osc.zig");
const encoding = @import("../encoding.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const Parser = osc.Parser;
const OSCCommand = osc.Command;

const log = std.log.scoped(.osc_program_resume);

/// How far a report's `time` may be from the terminal's clock, in either
/// direction. This comes from the specification.
pub const time_window_seconds = 60;

/// The most `argv` elements accepted. This comes from the specification.
pub const max_argv = 64;

const mac_prefix = ":mac=";
const mac_len = Sha256.digest_length * 2;

/// Parse OSC 7577. This only finds the final `:mac=`, which must be the
/// last key. Everything else is checked by `Command.verify`, because a
/// report must have no effect at all until its `mac` matches.
pub fn parse(parser: *Parser, _: ?u8) ?*OSCCommand {
    assert(parser.state == .@"7577");

    const cap = if (parser.capture) |*c| c else {
        parser.state = .invalid;
        return null;
    };

    // Values can't contain ":", so the mac is always at a fixed distance
    // from the end. This also ignores `?`, which is reserved.
    const data = cap.trailing();
    const suffix_len = mac_prefix.len + mac_len;
    if (data.len < suffix_len or !std.mem.startsWith(
        u8,
        data[data.len - suffix_len ..],
        mac_prefix,
    )) {
        parser.state = .invalid;
        return null;
    }

    parser.command = .{ .program_resume = .{
        .body = data[0 .. data.len - suffix_len],
        .mac = data[data.len - mac_len ..],
    } };

    return &parser.command;
}

/// State is the state that a caller needs to maintain to work with OSC7577.
/// Keep a single state for the duration of a single OSC7577 session
/// (usually a single terminal instance), and pass it to every
/// `Command.verify`.
///
/// ```zig
/// var state: State = try .init(token);
/// ```
///
/// Anyone who knows the token can choose a command that runs later, so
/// don't log it, save it or show it.
pub const State = struct {
    token: Token,
    history: History = .{},

    /// Start with `token` and no reports. Returns an error unless the
    /// token is 22 to 64 characters of `A-Z`, `a-z`, `0-9`, `_` and `-`.
    pub fn init(token: []const u8) error{InvalidToken}!State {
        return .{ .token = try .init(token) };
    }

    /// The secret that shows a report came from a program you started. Make a
    /// new random one for each program and put it in `OSC7577_TOKEN` in that
    /// program's environment. Never log or show it.
    pub const Token = struct {
        buf: [max_len]u8,
        len: u8,

        pub const min_len = 22;
        pub const max_len = 64;

        /// Copy a token. Returns an error unless it is 22 to 64 characters
        /// of `A-Z`, `a-z`, `0-9`, `_` and `-`.
        pub fn init(str: []const u8) error{InvalidToken}!Token {
            if (str.len < min_len or str.len > max_len) return error.InvalidToken;
            for (str) |c| switch (c) {
                'A'...'Z', 'a'...'z', '0'...'9', '_', '-' => {},
                else => return error.InvalidToken,
            };
            var result: Token = .{ .buf = undefined, .len = @intCast(str.len) };
            @memcpy(result.buf[0..str.len], str);
            return result;
        }

        fn slice(self: *const Token) []const u8 {
            return self.buf[0..self.len];
        }
    };

    /// Remembers when each process last reported, so that an older report
    /// can't replace a newer one. A recording of the terminal could otherwise
    /// bring back a command the program just cleared.
    ///
    /// This remembers 16 processes. When another one reports, it replaces the
    /// process whose last report is the oldest. From then on, a process that
    /// isn't remembered can only report at or after the oldest time still
    /// remembered. So every older report from a replaced process is refused,
    /// not just the one it was replaced for.
    const History = struct {
        /// Zero is never a valid pid or time, so it marks a free entry.
        entries: [16]Entry = @splat(.{ .pid = 0, .time = 0 }),

        const Entry = struct { pid: u32, time: u64 };

        /// Record a report's time, including a report with an empty `argv`.
        /// Returns false if the report is older than the last one from the
        /// same process, or than every report remembered when its process
        /// isn't. The report must then be ignored.
        fn advance(self: *History, pid: u32, time: u64) bool {
            var entry = &self.entries[0];
            for (&self.entries) |*e| {
                if (e.pid == pid) {
                    entry = e;
                    break;
                }
                if (e.time < entry.time) entry = e;
            }

            if (time < entry.time) return false;
            entry.* = .{ .pid = pid, .time = time };
            return true;
        }
    };
};

/// A report as the OSC parser found it. Nothing has checked it yet, and
/// any text the terminal displays can produce one. Use `verify` to read it.
pub const Command = struct {
    pub const C = void;

    /// The body up to the final `:mac=`.
    body: []const u8,

    /// The 64 characters after the final `:mac=`.
    mac: []const u8,

    /// Check the report with `state`, and record it there if it counts.
    /// `now` is the current time in seconds since the Unix epoch.
    ///
    /// Returns null if the report must have no effect at all. That happens
    /// when the hash is wrong, when `time` is missing, malformed or more
    /// than a minute away from `now`, when the report doesn't name exactly
    /// one process, and when it is older than the last report from that
    /// process.
    ///
    /// Any other mistake returns a report with an empty `argv`, because
    /// the process's earlier command is out of date. The reason goes to
    /// the log.
    ///
    /// ```zig
    /// const report = cmd.verify(&state, now) orelse return;
    /// ```
    pub fn verify(self: Command, state: *State, now: u64) ?Report {
        var sha: Sha256 = .init(.{});
        sha.update(self.body);
        sha.update(":");
        sha.update(state.token.slice());

        // Compare as text, because the specification only allows
        // lowercase and a decoder would accept uppercase too.
        const expected = std.fmt.bytesToHex(sha.finalResult(), .lower);
        if (self.mac.len != expected.len) return null;
        if (!std.crypto.timing_safe.eql(
            [mac_len]u8,
            expected,
            self.mac[0..mac_len].*,
        )) return null;

        const report = self.read(now, .native) orelse return null;
        if (!state.history.advance(report.pid, report.time)) return null;
        return report;
    }

    /// Read the body. Only call this after the `mac` matches. Returns null
    /// if the report must be ignored, and a report with an empty `argv` if
    /// it is rejected.
    fn read(self: Command, now: u64, path_type: PathType) ?Report {
        // Find out who this is about first, and skip anything else that is
        // wrong. A broken report still has an owner whose command must be
        // removed.
        var pid: ?u32 = null;
        var time: ?u64 = null;
        var pairs: encoding.KV = .init(self.body, ':');
        while (pairs.next()) |pair| {
            const key, const maybe_value = pair;
            const value = maybe_value orelse continue;
            switch (Key.parse(key) orelse continue) {
                .pid => {
                    if (pid != null) return null;
                    // The specification allows 1 to 2^31 - 1. The type
                    // is wider so the API stays the same if that grows.
                    const n = parseNumber(u32, value) orelse return null;
                    if (n > std.math.maxInt(i32)) return null;
                    pid = n;
                },
                .time => {
                    const t = parseNumber(u64, value) orelse return null;
                    if (@max(t, now) - @min(t, now) > time_window_seconds) {
                        log.warn("ignored OSC 7577 report time={d} now={d}", .{ t, now });
                        return null;
                    }
                    time = t;
                },
                else => {},
            }
        }

        var report: Report = .{
            .pid = pid orelse return null,
            .time = time orelse return null,
        };
        self.readCommand(path_type, &report) catch |err| {
            // Never log the body. Arguments can contain secrets.
            log.warn("rejected OSC 7577 report pid={d} err={}", .{ report.pid, err });
        };
        return report;
    }

    /// Check every pair, and set `argv` and `cwd` if they are all good.
    fn readCommand(self: Command, path_type: PathType, report: *Report) error{
        InvalidPair,
        RepeatedKey,
        UnsupportedNeed,
        InvalidArgv,
        TooManyArguments,
        InvalidCwd,
        InvalidText,
    }!void {
        var argv_value: ?[]const u8 = null;
        var cwd_value: ?[]const u8 = null;
        var clear = false;

        var pairs: encoding.KV = .init(self.body, ':');
        while (pairs.next()) |pair| {
            // Extract key/value
            const key, const maybe_value = pair;
            const value = maybe_value orelse return error.InvalidPair;

            // Validate key
            if (key.len == 0) return error.InvalidPair;
            for (key) |c| if (!std.ascii.isLower(c)) return error.InvalidPair;

            // Validate value
            for (value) |c| switch (c) {
                'A'...'Z', 'a'...'z', '0'...'9', '_', '.', ',', '+', '/', '=', '-' => {},
                else => return error.InvalidPair,
            };

            // Unknown keys may not repeat either.
            var rest = pairs;
            while (rest.next()) |other| {
                if (other[1] != null and std.mem.eql(u8, key, other[0]))
                    return error.RepeatedKey;
            }

            switch (Key.parse(key) orelse continue) {
                // Already read by `read`.
                .pid, .time => {},

                // The real one was split off by the parser.
                .mac => return error.RepeatedKey,

                // Actual state we care to store
                .argv => argv_value = value,
                .cwd => cwd_value = value,
                .clear => {
                    if (!std.mem.eql(u8, value, "1")) return error.InvalidPair;
                    clear = true;
                },

                // When we see need, we parse the value and make sure all
                // values are understood as keys.
                .need => {
                    var names = std.mem.splitScalar(u8, value, ',');
                    while (names.next()) |name| {
                        _ = Key.parse(name) orelse return error.UnsupportedNeed;
                    }
                },
            }
        }

        // Clear can't be set when we have args...
        if (clear == (argv_value != null)) return error.InvalidArgv;

        // Decode the text to check it, but keep it encoded. Callers
        // decode only what they use, with `Report.writeText`. Decoding
        // shrinks text, so this fits anything the parser can hold and
        // `TooLong` can't happen.
        var buf: [Parser.MAX_BUF]u8 = undefined;
        if (cwd_value) |value| {
            const cwd = encoding.decodeBase64SafeUtf8(
                value,
                &buf,
            ) catch |err| switch (err) {
                error.InvalidText => return error.InvalidText,
                error.TooLong => unreachable,
            };
            if (!path_type.isAbsolute(cwd)) return error.InvalidCwd;
        }

        const argv = argv_value orelse return;
        var it: Report.ArgIterator = .{ .rest = argv };
        var len: usize = 0;
        while (it.next()) |element| : (len += 1) {
            if (len == max_argv) return error.TooManyArguments;
            const arg = encoding.decodeBase64SafeUtf8(
                element,
                &buf,
            ) catch |err| switch (err) {
                error.InvalidText => return error.InvalidText,
                error.TooLong => unreachable,
            };
            if (len == 0 and !path_type.isCommand(arg)) return error.InvalidArgv;
        }

        report.argv = argv;
        report.cwd = cwd_value;
    }
};

/// The current resume command of one process. It replaces every earlier
/// command of that process.
///
/// The text is still base64, as the program sent it, and points into the
/// `Command` it came from. `verify` has already checked that it decodes,
/// so decode only what you use, with `writeText`:
///
/// ```zig
/// var argv: std.ArrayList([]const u8) = .empty;
/// var it = report.args();
/// while (it.next()) |arg| {
///     var aw: std.Io.Writer.Allocating = .init(arena);
///     try Report.writeText(arg, &aw.writer);
///     try argv.append(arena, aw.written());
/// }
/// ```
pub const Report = struct {
    /// The process the command belongs to.
    pid: u32,

    /// When the program made the report, in seconds since the Unix epoch.
    time: u64,

    /// The command and its arguments, separated by commas. Read them with
    /// `args`. Empty if the process must not be resumed, because it sent
    /// `clear` or its report broke a rule. The two cases look the same on
    /// purpose: both remove the command.
    argv: []const u8 = "",

    /// The absolute directory to resume in, or null if the program didn't
    /// send one.
    cwd: ?[]const u8 = null,

    /// Iterate the command and its arguments, in order. There are none if
    /// `argv` is empty.
    pub fn args(self: Report) ArgIterator {
        return .{ .rest = if (self.argv.len > 0) self.argv else null };
    }

    pub const ArgIterator = struct {
        rest: ?[]const u8,

        /// Return the next argument, still encoded, or null when there are
        /// none left. An argument can be empty.
        pub fn next(self: *ArgIterator) ?[]const u8 {
            const rest = self.rest orelse return null;
            const arg, self.rest = if (std.mem.indexOfScalar(
                u8,
                rest,
                ',',
            )) |i|
                .{ rest[0..i], rest[i + 1 ..] }
            else
                .{ rest, null };
            return arg;
        }
    };

    /// Write the decoded text of `cwd` or of an argument from `args` to
    /// `writer`. It is valid UTF-8 with no control characters, but it is
    /// still text from the program.
    ///
    /// Only pass text from a report that `verify` returned. Anything else
    /// may not decode.
    pub fn writeText(
        encoded: []const u8,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        // `verify` already checked that this decodes, so it can't fail.
        var buf: [Parser.MAX_BUF]u8 = undefined;
        try writer.writeAll(encoding.decodeBase64SafeUtf8(
            encoded,
            &buf,
        ) catch unreachable);
    }
};

/// The rules for paths in a report according to the spec and dependent
/// on the OS we're running.
const PathType = enum {
    posix,
    windows,

    const native: PathType = if (builtin.target.os.tag == .windows) .windows else .posix;

    /// Whether `path` is absolute. On POSIX that means it starts with `/`.
    ///
    /// On Windows we only accept the two kinds of path that always mean
    /// the same place no matter what the current drive or directory is:
    ///
    /// - A drive and a root, as in `C:\x` or `C:/x`.
    /// - A network share, as in `\\server\share\x`.
    ///
    /// We don't use `std.fs.path.isAbsoluteWindows` because it also
    /// accepts `\x` and `/x`, which are relative to the current drive, and
    /// `/C:/x`, which is the current drive's root followed by a name
    /// Windows doesn't allow.
    fn isAbsolute(self: PathType, path: []const u8) bool {
        switch (self) {
            .posix => return std.mem.startsWith(u8, path, "/"),
            .windows => {
                // The shortest absolute path is a drive and a root, `C:\`.
                if (path.len < 3) return false;

                // A drive must be followed by a separator. Without one,
                // as in `C:x`, the path is relative to the current
                // directory on that drive.
                if (hasDrive(path)) return isSeparator(path[2]);

                // Otherwise it must be a network share, which starts with
                // exactly two separators. A third one, as in `\\\x`,
                // would leave the server name empty.
                if (!isSeparator(path[0]) or !isSeparator(path[1])) return false;
                if (isSeparator(path[2])) return false;

                // Next is the server name. `?` and `.` aren't servers.
                // They start device paths like `\\?\C:\x` and
                // `\\.\pipe\x`, which skip the usual path rules and can
                // name things that aren't directories.
                var parts = std.mem.tokenizeAny(u8, path[2..], "/\\");
                const server = parts.next() orelse return false;
                if (std.mem.eql(u8, server, "?") or std.mem.eql(u8, server, ".")) return false;

                // A share needs a name after the server too, so `\\server`
                // alone isn't enough. Repeated separators between the parts
                // are fine, just as Windows allows them.
                return parts.next() != null;
            },
        }
    }

    /// Whether `argv[0]` can be run: a command name or an absolute path.
    fn isCommand(self: PathType, name: []const u8) bool {
        return isCommandName(name) or self.isAbsolute(name);
    }

    /// Whether this is a command name to look up on PATH, like `nvim`.
    ///
    /// The rule is the same on every system, so a path from another
    /// system is never taken for a name. A name can't contain `/` or `\`,
    /// and can't start with a drive, so `bin\x` and `C:nvim` are refused
    /// even on POSIX. It also can't start with `-`, which would read as an
    /// option.
    fn isCommandName(name: []const u8) bool {
        return name.len > 0 and
            name[0] != '-' and
            std.mem.indexOfAny(u8, name, "/\\") == null and
            !hasDrive(name);
    }

    /// Whether `path` starts with a Windows drive letter and a colon, as
    /// in `C:`.
    fn hasDrive(path: []const u8) bool {
        return path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':';
    }

    /// Windows accepts both `/` and `\` between the parts of a path.
    fn isSeparator(c: u8) bool {
        return c == '/' or c == '\\';
    }
};

/// Every key this parser implements, which is what `need` may name.
const Key = enum {
    pid,
    time,
    argv,
    cwd,
    clear,
    need,
    mac,

    /// Out of line because it is used in three places and inlines into a
    /// large lookup. It only runs on reports with a correct mac.
    noinline fn parse(name: []const u8) ?Key {
        return std.meta.stringToEnum(Key, name);
    }
};

/// Parse `[1-9][0-9]*`. This is a small wrapper because the OSC7577 spec
/// doesn't allow a leading 0 in the number.
fn parseNumber(comptime T: type, value: []const u8) ?T {
    if (std.mem.startsWith(u8, value, "0")) return null;
    return lib.parseInt(T, value, 10) catch null;
}

test "OSC 7577: vectors" {
    const testing = std.testing;
    const now = 1795543200;

    // The conformance vectors for revision 0.6 of the specification. The
    // macs come from its reference program, not from this file. `want` is
    // null when the report must have no effect at all, and a rejected
    // report wants an empty `argv`. `last` is the time of an earlier
    // report from the same pid.
    // S1 and S2 fill the minimum length with a long argument, and S3 and
    // E1 have many empty ones.
    const yyy: [482 * 4]u8 = @bitCast(@as([482][4]u8, @splat("YWFh".*)));
    const a1447: [1447]u8 = @splat('a');
    const a1448: [1448]u8 = @splat('a');
    const commas: [64]u8 = @splat(',');
    const empty: [63][]const u8 = @splat("");

    const Want = struct {
        pid: u32,
        time: u64,
        argv: []const []const u8 = &.{},
        cwd: ?[]const u8 = null,
    };
    const vectors = [_]struct {
        data: []const u8,
        path_type: PathType = .posix,
        last: u64 = 0,
        want: ?Want = null,
    }{
        // A1: bare name nvim
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==" ++ ":mac=c651a1c22fd8e73bc900e543977dd189651f39909532c348d515ed541b8bc9db", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{"nvim"} } },
        // A2: nvim -S, no padding
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ,LVM" ++ ":mac=bcd5f93e23534d33bab2db61c9141b90409135d9f1fee0563a610cc80a436511", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{ "nvim", "-S" } } },
        // A3: empty 2nd and last elements: nvim, , -S,
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==,,LVM=," ++ ":mac=2c27b207662a2f8dccbd8b9da410daf08e0e6576314f79f5c0194ebfc27ad4c6", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{ "nvim", "", "-S", "" } } },
        // A4: any order, unknown key, absolute argv[0], cwd /
        .{ .data = "7577;" ++ "argv=L3Vzci9iaW4vbnZpbQ==:future=x:time=1795543200:cwd=Lw==:pid=74877" ++ ":mac=5112d54890c5dea25f2defd72a2b6fc7574b71822a11d145942e6971a5d12fee", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{"/usr/bin/nvim"}, .cwd = "/" } },
        // A5: need names known keys; cwd itself absent
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:need=argv,cwd" ++ ":mac=5c955413be50fe6d59c5299f53165484556e1f434ca83213190d06f52447aa59", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{"nvim"} } },
        // A6: U+202E is allowed; embedder must escape it to show it
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==,4oCuZXZpbA==" ++ ":mac=019f31189110e8bc2dd86beeda8d28cc748e67c451b9c5b02b323c9730cc02b4", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{ "nvim", "\u{202E}evil" } } },
        // A7: largest pid
        .{ .data = "7577;" ++ "pid=2147483647:time=1795543200:argv=bnZpbQ==" ++ ":mac=0d561bd3225f29d44c30cf4a6e96a8eef464b6b92e11a40f35203ae8cb8e40db", .want = .{ .pid = 2147483647, .time = 1795543200, .argv = &.{"nvim"} } },
        // A8: exactly 60 s old
        .{ .data = "7577;" ++ "pid=74877:time=1795543140:argv=bnZpbQ==" ++ ":mac=7d8ef014da2e6444538a4864c5db1764e027a0b93b445e866d5a983cd7c533f6", .want = .{ .pid = 74877, .time = 1795543140, .argv = &.{"nvim"} } },
        // A9: exactly 60 s ahead
        .{ .data = "7577;" ++ "pid=74877:time=1795543260:argv=bnZpbQ==" ++ ":mac=4ba8c9301a0baabc4ce1fece9607b926cace4dd816b44de6f3eac9de180b72f2", .want = .{ .pid = 74877, .time = 1795543260, .argv = &.{"nvim"} } },
        // C1: clear with a valid cwd
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:clear=1:cwd=L3RtcA==" ++ ":mac=0396fe20540271164cdbb4a946648c2adb9fddc9624b08ec0992bbb2127f8079", .want = .{ .pid = 74877, .time = 1795543200 } },
        // I1: 61 s old (ignored: time outside window)
        .{ .data = "7577;" ++ "pid=74877:time=1795543139:argv=bnZpbQ==" ++ ":mac=4f247edca0d9ce4914fe5dc4ffd991132533233a1970859498ca3be2eb9be89b" },
        // I2: 61 s ahead (ignored: time outside window)
        .{ .data = "7577;" ++ "pid=74877:time=1795543261:argv=bnZpbQ==" ++ ":mac=8b52b8a87a6b3be3e26879fd13111dc3bafc6e96daafce8b89969331d03f0c8a" },
        // I3: no time (ignored: no time)
        .{ .data = "7577;" ++ "pid=74877:argv=bnZpbQ==" ++ ":mac=8179cbb493d7f04212e86552ac9dc21f83a4672a223ad103f010ee48b8a63db8" },
        // I4: time does not fit u64 (ignored: unusable time)
        .{ .data = "7577;" ++ "pid=74877:time=99999999999999999999:argv=bnZpbQ==" ++ ":mac=f095bc616623281cd6c9bc15a4e65ab2c618fbe97f3a43207af0222322f6d8a3" },
        // I5: parseInt would accept this + (ignored: unusable time)
        .{ .data = "7577;" ++ "pid=74877:time=+1795543200:argv=bnZpbQ==" ++ ":mac=312ae5f041ce666ed186acccf194fbc37d2f225b18673e473efedeeec46ca34c" },
        // I6: parseInt would accept these _ (ignored: unusable time)
        .{ .data = "7577;" ++ "pid=74877:time=1_795_543_200:argv=bnZpbQ==" ++ ":mac=ec39896798552148c71277c30e2755008a1e0c531abf0795c10de692c0ea83a4" },
        // I7: repeated time, one stale (ignored: time outside window)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:time=1000000000:argv=bnZpbQ==" ++ ":mac=7fe25a3b6963620840eb5b3cfd8c8d1847d8b4832207328c6aadef3162cc93cf" },
        // I8: empty body before the mac, so no time (ignored: no time)
        .{ .data = "7577;" ++ "" ++ ":mac=f5d840761bbc291ab098bf22ac6c1f32505d7839387d82b597d99531824f03e1" },
        // I9: last accepted time for 74877 is 1795543201; order check beats rejection (ignored: older than last accepted)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:clear=2" ++ ":mac=4b430718c7610be297b42abb46f8d7b0de8b4ec139ca377e3baffd04b45d8f09", .last = 1795543201 },
        // R1: repeated time, both in the window (rejected: repeated key)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:time=1795543200:argv=bnZpbQ==" ++ ":mac=db903eee261ac80ca74a06548499308295578fb2c2caa5283350cc5981a9074e", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R2: : before :mac=, an empty pair (rejected: malformed pair)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:" ++ ":mac=61c8f23aa4cde414923ee43c216fc40f7267752ed207de5a415d914c47152f13", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R3: doubled : (rejected: malformed pair)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200::argv=bnZpbQ==" ++ ":mac=2a97c76f6afffe12a88839cd81418da9033a9899c1224d7589eb942dc0ac1e5d", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R4: key is not [a-z]+ (rejected: malformed pair)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:Foo=1" ++ ":mac=e6edae1bc7d9e3c45da08b82483dfe722ed37c6915389424b9eaadcce26f77b7", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R5: pair has no = (rejected: malformed pair)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:foo" ++ ":mac=4fcbbcaecf49bd4805b41d8faff212a5d912f38de87b047b7f77a2bc3bc04ad9", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R6: malformed pair BEFORE pid; the owner still counts (rejected: malformed pair)
        .{ .data = "7577;" ++ "foo;:pid=74877:time=1795543200:argv=bnZpbQ==" ++ ":mac=3252aa9e2751c37e97e184b7c812e20020dfbf9e534d4e267ced35f455c36198", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R7: repeated unknown key (rejected: repeated key)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:foo=1:foo=2" ++ ":mac=d6d77b1a17f5cf042ddc8fd7cfb37c3935394eaed0186054afdc4239f4d81330", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R8: mac key repeats, final mac is right (rejected: repeated key)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:mac=0" ++ ":mac=cf0c1986c979c672a38f30a7a9eec1af0dd7b9217c00476bee51fca5ef7d8981", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R9: unknown need (rejected: need not met)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:need=later" ++ ":mac=11e8578dae45909d493bbcba36849c5c0d3ba45008d08fa8511caa648ef1bd61", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R10: empty name in need (rejected: need not met)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:need=cwd," ++ ":mac=855fb70516d1875bc2030d3ddf5ec6a8dc820efa3d92dd7c8b3523641edab9a5", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R11: neither argv nor clear (rejected: needs exactly one of argv and clear)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:cwd=Lw==" ++ ":mac=e29d35f8fcfe0f0c275267d15f9e60ed559566c1fdb2b3925914e8ade115b0c5", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R12: empty argv (rejected: bad first element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=" ++ ":mac=b925f004d4d542fff261e5696df30b6d44feedef319d296ff7b0349ae2d69bf5", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R13: first element empty (rejected: bad first element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=,bnZpbQ==" ++ ":mac=50f8aaf2517a9f67cfe18ada86b0044ff394f7c3bc80644535b60d40c3e9d46b", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R14: first element -S (rejected: bad first element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=LVM=" ++ ":mac=2a5256b1e853aabfc0d9879bb4b41cb56b6688474b8890abb7273a0dc8bf4b72", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R15: first element bin/x (rejected: bad first element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=YmluL3g=" ++ ":mac=00a30b19398d9ec36a1fd522ac8d54694384742d635b2e3561f6140cf61b2950", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R16: wrong padding amount (rejected: bad element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ=" ++ ":mac=ba45c0dbe9d290db0ff2aa1d1cebf1efce6ecd7cdb657384a5f97a89c0ebae56", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R17: non-canonical trailing bits (rejected: bad element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbR==" ++ ":mac=af76d7659ab7746f11cfb470cf085fd99d575491a9a32335a17199f7dadfa188", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R18: invalid UTF-8 (0xFF) (rejected: bad element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==,/w==" ++ ":mac=99810c8e0ce826c233340a6b3c74a65c1a49909e8cf93ce4fa25ed70be210898", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R19: C0: a\nb (rejected: bad element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==,YQpi" ++ ":mac=098e0e047b7ef8bf44f45d9ac77f12b5f2ae0276f8cc174a55ce9f2942dac10c", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R20: DEL (rejected: bad element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==,fw==" ++ ":mac=334c0ff064d35041d58993ea6220940973ec757a70c7f08c1b45ca910167fb20", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R21: C1: U+009B (rejected: bad element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==,wps=" ++ ":mac=685bb75c972bd451709e95f6f5198b4c3dacabae619b05f309e206e3f958fdb2", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R22: URL-safe alphabet: fits value, is not standard base64 (rejected: bad element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==,-_8" ++ ":mac=ee9578248dd694de4a4532dc15b1640446e3f3ce18f53759fb9225787906ba71", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R23: empty cwd is not absolute (rejected: bad cwd)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:cwd=" ++ ":mac=05a5f33566b31ef95e6b4334f3d5e9e45c1422ceebeaa6485c59bca12a42b626", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R24: relative cwd src (rejected: bad cwd)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:cwd=c3Jj" ++ ":mac=bba95f514c3876a6b568a0e9af46724b618bef88646bf16a5f924286fa2cb242", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R25: clear is not 1; same removal as a clear (rejected: bad clear)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:clear=0" ++ ":mac=a7ac2ade238eef2a1ff90cecb4d463c1e794d2172b607f4bda3af824eb28752c", .want = .{ .pid = 74877, .time = 1795543200 } },
        // R26: argv and clear together (rejected: needs exactly one of argv and clear)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:clear=1:argv=bnZpbQ==" ++ ":mac=1442f0267c57538119e18701354b895ddc3aec44224ffe0f2f256250f0a0b177", .want = .{ .pid = 74877, .time = 1795543200 } },
        // N1: no pid, so no owner: no effect (rejected: no usable pid)
        .{ .data = "7577;" ++ "time=1795543200:argv=bnZpbQ==" ++ ":mac=4c5609123e3fa48f8eb56c2dfa03e185a07f8d05bb3ad39cacd6ee63e43911a0" },
        // N2: pid does not fit its key (rejected: no usable pid)
        .{ .data = "7577;" ++ "pid=0:time=1795543200:clear=1" ++ ":mac=e798caa4d73fd3f72782a1f8b7fdfeaed4562fe026500644a747df1fed7fe912" },
        // N3: pid over 2^31-1 (recommended limit) (rejected: no usable pid)
        .{ .data = "7577;" ++ "pid=2147483648:time=1795543200:clear=1" ++ ":mac=a03d4970f8c1e6e698a45357cb69a94b2293300cbb9877fa8b80d77609f48928" },
        // N4: repeated pid, so no single owner (rejected: no usable pid)
        .{ .data = "7577;" ++ "pid=74877:pid=74877:time=1795543200:clear=1" ++ ":mac=8362f682cc4fc737f92de747bd7cfa53ed5b9863629989fa6ba4821873a06425" },
        // W1: C:\x\nvim.exe, Windows rule
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=QzpceFxudmltLmV4ZQ==" ++ ":mac=09f0dfcc673204331bd942582ea292f070c104f7058589f8721319d563a433a6", .path_type = .windows, .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{"C:\\x\\nvim.exe"} } },
        // W2: UNC path, Windows rule
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=XFxzcnZcc2hhcmVceC5leGU=" ++ ":mac=68ad52f612847a367644ef45ed43f347a8204bc32da4a438e297b8161aba9898", .path_type = .windows, .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{"\\\\srv\\share\\x.exe"} } },
        // W3: cwd \code, Windows rule (Zig says absolute) (rejected: bad cwd)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:cwd=XGNvZGU=" ++ ":mac=17a254dce8b35c8ce6cb595f60b323f13b0e09a7e8a94a91bd86b6a7b3874056", .path_type = .windows, .want = .{ .pid = 74877, .time = 1795543200 } },
        // W4: cwd /C:/Users/me, Windows rule (Zig says absolute) (rejected: bad cwd)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:cwd=L0M6L1VzZXJzL21l" ++ ":mac=308727dfd4720254895e28d0240b8c252d39c8be0c7a6bf252a5b56e141b71b2", .path_type = .windows, .want = .{ .pid = 74877, .time = 1795543200 } },
        // W5: C:x, Windows rule (rejected: bad first element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=Qzp4" ++ ":mac=03456a1503d075718654cea76e9968288eb89fa09dda58b0e18a2e140058c7ec", .path_type = .windows, .want = .{ .pid = 74877, .time = 1795543200 } },
        // W7: W1 again under the POSIX rule: not absolute, and \ is not allowed in a bare name (rejected: bad first element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=QzpceFxudmltLmV4ZQ==" ++ ":mac=09f0dfcc673204331bd942582ea292f070c104f7058589f8721319d563a433a6", .want = .{ .pid = 74877, .time = 1795543200 } },
        // W6: POSIX path, Windows rule; accepted under POSIX (rejected: bad first element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=L3Vzci9iaW4vbnZpbQ==" ++ ":mac=59c707b3970de38b7e9fe51a2aaff9fc4dea72fcef0807564ff8eff3ee89ee11", .path_type = .windows, .want = .{ .pid = 74877, .time = 1795543200 } },
        // S1: exactly 2048 bytes with ESC \
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==," ++ &yyy ++ "YQ" ++ ":mac=25b8bfeb3f97e2eaf724104de29e1b6b6163aa5d645eaa565dc08c0c441f749e", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{ "nvim", &a1447 } } },
        // S2: exactly 2048 bytes with BEL
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==," ++ &yyy ++ "YWE" ++ ":mac=f77c75e599a1c7553ca41cef5e3fe098c1eeac8774021c895ef1f2c96ec5a0ac", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{ "nvim", &a1448 } } },
        // S3: 64 elements, 63 empty
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==" ++ commas[0..63] ++ ":mac=2108be09a7f360cab1a1203089c548a35c0d2c27b90ae821e29d938722a9154b", .want = .{ .pid = 74877, .time = 1795543200, .argv = &([_][]const u8{"nvim"} ++ empty) } },
        // E1: 65 elements (rejected: too many elements)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==" ++ &commas ++ ":mac=626b117b6024b9bfbb451619d6110f920fcbe4c05dc9c7719c2b35e8ba3606f1", .want = .{ .pid = 74877, .time = 1795543200 } },
        // E2: an hour old with a broken argv (ignored: time outside window)
        .{ .data = "7577;" ++ "pid=74877:time=1795539600:argv=YmluL3g=" ++ ":mac=6357fd980367379ec2684df3769de8aacdfaed81839cc6c9cce2e87cbaab9a25" },
        // E3: need with an empty name (rejected: need not met)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:need=" ++ ":mac=527f05fd0f513b7689394841a7ce883dd200845b2437387abbb5e26294dc4af2", .want = .{ .pid = 74877, .time = 1795543200 } },
        // E5: a bare pid with no "=" (rejected: malformed pair)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:pid:argv=bnZpbQ==" ++ ":mac=37200f34d03b1cf7db80fc445d03aef5323de57933261962cd7545a4a36348b9", .want = .{ .pid = 74877, .time = 1795543200 } },
        // E6: a bare time with no "=" (rejected: malformed pair)
        .{ .data = "7577;" ++ "time:pid=74877:time=1795543200:argv=bnZpbQ==" ++ ":mac=75f777aafe26dcaa852a76e5ba3b9616be5b41699a461409c4450899ae337ab2", .want = .{ .pid = 74877, .time = 1795543200 } },
        // E4: no ";" (ignored: no trailing mac)
        .{ .data = "7577" },
        // X1: no trailing mac
        .{ .data = "7577;" ++ "?" },
        // X2: no trailing mac
        .{ .data = "7577;" ++ "" },
        // X3: no trailing mac
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==" },
        // X4: no trailing mac
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:mac=c651a1c22fd8e73bc900e543977dd189651f39909532c348d515ed541b8bc9db:" },
        // X5: no trailing mac
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:mac=C651A1C22FD8E73BC900E543977DD189651F39909532C348D515ED541B8BC9DB", .path_type = .native },
        // X6: no trailing mac
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:mac=c651a1c22fd8e73bc900e543977dd189651f39909532c348d515ed541b8bc9d" },
        // X7: mac mismatch
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:mac=6e5c020f2d049b1744a2e9633aa40ef2218a041de97f80dcf5827328f2a25599", .path_type = .native },
        // X8: mac mismatch
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:mac=ebf05a35171efe961a793cfcc9f8b7456a99b68882b985d07cc7970d7b3c1028", .path_type = .native },
    };

    var p: Parser = .init(null);
    defer p.deinit();
    for (vectors, 0..) |v, i| {
        errdefer std.debug.print("vector {d}: {s}\n", .{ i, v.data[0..@min(v.data.len, 80)] });

        var state: State = try .init("dummy-token-replace-me");
        if (v.last > 0) try testing.expect(state.history.advance(74877, v.last));

        p.reset();
        p.nextSlice(v.data);
        const report: ?Report = report: {
            const cmd = (p.end('\x1b') orelse break :report null).program_resume;
            if (v.path_type == PathType.native) break :report cmd.verify(&state, now);

            // The other system's path rules skip the mac check, so vectors
            // with a wrong mac always use the native rules.
            const report = cmd.read(now, v.path_type) orelse break :report null;
            if (!state.history.advance(report.pid, report.time)) break :report null;
            break :report report;
        };

        // Decode everything to compare it.
        var text: [Parser.MAX_BUF]u8 = undefined;
        var w: std.Io.Writer = .fixed(&text);
        var argv: [max_argv][]const u8 = undefined;
        const got: ?Want = if (report) |r| got: {
            var len: usize = 0;
            var it = r.args();
            while (it.next()) |arg| : (len += 1) {
                const start = w.end;
                try Report.writeText(arg, &w);
                argv[len] = text[start..w.end];
            }
            const cwd = if (r.cwd) |cwd| cwd: {
                const start = w.end;
                try Report.writeText(cwd, &w);
                break :cwd text[start..w.end];
            } else null;
            break :got .{ .pid = r.pid, .time = r.time, .argv = argv[0..len], .cwd = cwd };
        } else null;
        try testing.expectEqualDeep(v.want, got);
    }
}

test "OSC 7577: paths" {
    const testing = std.testing;

    // A report's paths follow the system the program runs on, so both
    // rules are tested everywhere. A first argument is accepted if it is a
    // command name or an absolute path.
    const cases = [_]struct {
        path: []const u8,
        posix: bool,
        windows: bool,
        name: bool = false,
    }{
        .{ .path = "", .posix = false, .windows = false },
        .{ .path = "nvim", .posix = false, .windows = false, .name = true },
        .{ .path = "nvim.exe", .posix = false, .windows = false, .name = true },
        .{ .path = ".", .posix = false, .windows = false, .name = true },
        .{ .path = "-S", .posix = false, .windows = false },
        .{ .path = "bin/x", .posix = false, .windows = false },
        .{ .path = "bin\\x", .posix = false, .windows = false },
        .{ .path = "/", .posix = true, .windows = false },
        .{ .path = "/usr/bin/nvim", .posix = true, .windows = false },
        .{ .path = "/C:/Users/me", .posix = true, .windows = false },
        .{ .path = "\\code", .posix = false, .windows = false },
        .{ .path = "C:", .posix = false, .windows = false },
        .{ .path = "C:x", .posix = false, .windows = false },
        .{ .path = "C:\\", .posix = false, .windows = true },
        .{ .path = "C:/x", .posix = false, .windows = true },
        .{ .path = "c:\\x\\nvim.exe", .posix = false, .windows = true },
        .{ .path = "\\\\srv\\share", .posix = false, .windows = true },
        .{ .path = "\\\\srv\\\\share", .posix = false, .windows = true },
        .{ .path = "//srv/share/x", .posix = true, .windows = true },
        .{ .path = "\\\\srv", .posix = false, .windows = false },
        .{ .path = "\\\\srv\\", .posix = false, .windows = false },
        .{ .path = "\\\\\\srv\\share", .posix = false, .windows = false },
        .{ .path = "\\\\?\\C:\\x", .posix = false, .windows = false },
        .{ .path = "\\\\.\\pipe\\x", .posix = false, .windows = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("path: {s}\n", .{case.path});
        try testing.expectEqual(case.posix, PathType.posix.isAbsolute(case.path));
        try testing.expectEqual(case.windows, PathType.windows.isAbsolute(case.path));
        try testing.expectEqual(case.name, PathType.isCommandName(case.path));
    }
}

test "OSC 7577: history" {
    const testing = std.testing;

    var history: State.History = .{};

    // A replay of an older report is refused. The same second is allowed,
    // and other processes are not affected.
    try testing.expect(history.advance(1, 100));
    try testing.expect(history.advance(1, 105));
    try testing.expect(!history.advance(1, 100));
    try testing.expect(history.advance(1, 105));
    try testing.expect(history.advance(2, 90));

    // Fill the table, then report again without taking a new entry.
    for (3..history.entries.len + 1) |pid| {
        try testing.expect(history.advance(@intCast(pid), 200 + pid));
    }
    try testing.expect(history.advance(3, 203));
    try testing.expect(!history.advance(3, 202));

    // One more process replaces pid 2, the oldest.
    try testing.expect(history.advance(100, 300));
    try testing.expect(!history.advance(100, 299));

    // pid 2 is forgotten. Its reports are refused until they reach the
    // oldest time still remembered, pid 1 at 105, even though they are
    // newer than its own last one. So are a new process's.
    try testing.expect(!history.advance(2, 91));
    try testing.expect(!history.advance(101, 104));

    // At 105 pid 2 comes back, and replaces pid 1.
    try testing.expect(history.advance(2, 105));
    try testing.expect(!history.advance(1, 104));
    try testing.expect(!history.advance(2, 104));
    try testing.expect(history.advance(16, 216));
    try testing.expect(!history.advance(100, 299));
}

test "OSC 7577: token" {
    const testing = std.testing;

    const long: [65]u8 = @splat('a');
    for ([_]usize{ 22, 64 }) |len| _ = try State.Token.init(long[0..len]);
    for ([_]usize{ 0, 21, 65 }) |len| {
        try testing.expectError(error.InvalidToken, State.Token.init(long[0..len]));
    }
    for (0..256) |c| {
        var buf: [22]u8 = @splat('a');
        buf[10] = @intCast(c);
        const valid = std.ascii.isAlphanumeric(buf[10]) or c == '_' or c == '-';
        if (valid) _ = try State.Token.init(&buf) else try testing.expectError(
            error.InvalidToken,
            State.Token.init(&buf),
        );
    }
}
