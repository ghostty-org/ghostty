//! Shared implementation of the CLI actions that ask a running Ghostty to
//! create a surface: `+new-window`, `+new-tab`, and `+new-split`.
//!
//! The functions that take `opts` expect a pointer to the `Options` of one of
//! those actions. It must have the `class`, `_arena`, `_arguments`,
//! `_diagnostics`, and `_working_directory_seen` fields, and a `checkArg`
//! function. The `surface-id` field is optional.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Action = @import("../cli.zig").ghostty.Action;
const apprt = @import("../apprt.zig");
const args = @import("args.zig");
const configpkg = @import("../config.zig");
const homedir = @import("../os/homedir.zig");
const global = @import("../global.zig");

pub const CheckArgError = error{
    InvalidValue,
    Unexpected,
    ActionHelpRequested,
} || std.fmt.ParseIntError || homedir.ExpandError || std.Io.Dir.RealPathFileError || Allocator.Error;

/// Collect all of the arguments after the action. Use this to implement
/// `parseManuallyHook`.
pub fn collectArguments(opts: anytype, alloc: Allocator, arg: []const u8, iter: anytype) !void {
    var e_seen: bool = std.mem.eql(u8, arg, "-e");

    // Include the argument that triggered the manual parse hook.
    if (try opts.checkArg(alloc, arg)) |a| try opts._arguments.append(alloc, a);

    // Gather up the rest of the arguments to use as the command.
    while (iter.next()) |param| {
        if (e_seen) {
            try opts._arguments.append(alloc, try alloc.dupeSentinel(u8, param, 0));
            continue;
        }
        if (std.mem.eql(u8, param, "-e")) {
            e_seen = true;
            try opts._arguments.append(alloc, try alloc.dupeSentinel(u8, param, 0));
            continue;
        }
        if (try opts.checkArg(alloc, param)) |a| try opts._arguments.append(alloc, a);
    }
}

/// Handle the flags that the actions have in common. Returns the argument to
/// send to Ghostty, or null if the CLI consumed it.
pub fn checkArg(opts: anytype, alloc: Allocator, arg: []const u8) CheckArgError!?[:0]const u8 {
    // The generic parser only checks for help after the manual hook has run, and
    // the hook consumes every argument, so check for it here. This is never
    // reached for arguments after `-e`, which belong to the command.
    if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
        return Action.help_error;
    }

    if (comptime @hasField(@TypeOf(opts.*), "surface-id")) {
        if (std.mem.cutPrefix(u8, arg, "--surface-id=")) |rest| {
            opts.@"surface-id" = try std.fmt.parseUnsigned(u64, std.mem.trim(u8, rest, &std.ascii.whitespace), 0);
            return null;
        }
    }

    if (std.mem.cutPrefix(u8, arg, "--class=")) |rest| {
        opts.class = try alloc.dupeSentinel(u8, std.mem.trim(u8, rest, &std.ascii.whitespace), 0);
        return null;
    }

    if (std.mem.cutPrefix(u8, arg, "--working-directory=")) |rest| {
        opts._working_directory_seen = true;

        // Ghostty resolves these.
        const stripped = std.mem.trim(u8, rest, &std.ascii.whitespace);
        if (std.mem.eql(u8, stripped, "home")) return "--working-directory=home";
        if (std.mem.eql(u8, stripped, "inherit")) return "--working-directory=inherit";

        // Every other path is relative to this process, not to Ghostty.
        var env = try global.environMap();
        defer env.deinit();
        var expand_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const expanded = try homedir.expandHome(global.io(), &env, stripped, &expand_buf);
        var realpath_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        return try alloc.printSentinel(
            "--working-directory={s}",
            .{try realPath(expanded, &realpath_buf)},
            0,
        );
    }

    return try alloc.dupeSentinel(u8, arg, 0);
}

/// Prepare the parsed options for sending. Returns false if there was an error,
/// which has then been printed to `stderr`.
pub fn prepare(opts: anytype, stderr: *std.Io.Writer) !bool {
    return try prepareFrom(opts, ".", stderr);
}

fn prepareFrom(opts: anytype, cwd: []const u8, stderr: *std.Io.Writer) !bool {
    // Print out any diagnostics, unless it's likely that the diagnostic was
    // generated trying to parse a "normal" configuration setting.
    var ok: bool = true;
    outer: for (opts._diagnostics.items()) |diagnostic| {
        if (diagnostic.location != .cli) continue :outer;
        inner: inline for (@typeInfo(@TypeOf(opts.*)).@"struct".field_names) |field| {
            if (field[0] == '_') continue :inner;
            if (std.mem.eql(u8, field, diagnostic.key)) {
                try stderr.print("config error: {f}\n", .{diagnostic});
                ok = false;
            }
        }
    }
    if (!ok) return false;

    // D-Bus strings must be UTF-8, and GLib aborts the process if they are not.
    for (opts._arguments.items) |argument| {
        if (!std.unicode.utf8ValidateSlice(argument)) {
            try stderr.print("Arguments must be valid UTF-8\n", .{});
            return false;
        }
    }

    // Ghostty ignores the request if it cannot parse the command, and the CLI
    // would not find out.
    const has_command = checkCommand(opts) catch |err| switch (err) {
        error.ValueRequired => {
            try stderr.print("--command requires a value\n", .{});
            return false;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };

    if (!try addCurrentWorkingDirectory(opts, cwd)) {
        // The command may mean something else in another directory.
        if (has_command) {
            try stderr.print("Cannot use the current directory. Choose one with --working-directory.\n", .{});
            return false;
        }
        try stderr.print("Cannot use the current directory. Ghostty will choose one.\n", .{});
    }
    return true;
}

/// Check every `--command` the way that Ghostty will parse it. Returns whether
/// the user gave a command.
fn checkCommand(opts: anytype) !bool {
    var found = false;
    for (opts._arguments.items) |argument| {
        if (std.mem.eql(u8, argument, "-e")) return true;
        const value = std.mem.cutPrefix(u8, argument, "--command=") orelse continue;
        var command: configpkg.Command = undefined;
        try command.parseCLI(opts._arena.?.allocator(), value);
        found = true;
    }
    return found;
}

/// If the user did not give a working directory, send the directory the CLI was
/// run from. Returns false if that directory was deleted, or cannot be sent
/// over D-Bus because its name is not UTF-8.
fn addCurrentWorkingDirectory(opts: anytype, path: []const u8) Allocator.Error!bool {
    if (opts._working_directory_seen) return true;

    const alloc = opts._arena.?.allocator();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const wd = realPath(path, &buf) catch return false;
    if (!std.unicode.utf8ValidateSlice(wd)) return false;
    // This should be inserted at the beginning of the list, just in case `-e` was used.
    try opts._arguments.insert(alloc, 0, try alloc.printSentinel(
        "--working-directory={s}",
        .{wd},
        0,
    ));
    return true;
}

/// The surface to target: `--surface-id`, then `GHOSTTY_SURFACE_ID`, then zero
/// for the focused surface.
pub fn surfaceId(opts: anytype) u64 {
    if (opts.@"surface-id") |id| return id;
    var env = global.environMap() catch return 0;
    defer env.deinit();
    const value = env.get("GHOSTTY_SURFACE_ID") orelse return 0;
    return std.fmt.parseUnsigned(u64, value, 0) catch 0;
}

/// The arguments to send, or null if there are none.
pub fn arguments(opts: anytype) ?[][:0]const u8 {
    return if (opts._arguments.items.len == 0) null else opts._arguments.items;
}

/// Send the request and return the exit code. `name` is used in errors.
pub fn send(
    alloc_gpa: Allocator,
    class: ?[:0]const u8,
    comptime name: []const u8,
    comptime action: apprt.ipc.Action.Key,
    value: apprt.ipc.Action.Value(action),
    stderr: *std.Io.Writer,
) !u8 {
    var arena = ArenaAllocator.init(alloc_gpa);
    defer arena.deinit();

    if (apprt.App.performIpc(
        arena.allocator(),
        if (class) |v| .{ .class = v } else .detect,
        action,
        value,
    ) catch |err| switch (err) {
        error.IPCFailed => {
            // The apprt should have printed a more specific error message
            // already.
            return 1;
        },
        else => {
            try stderr.print("Sending the IPC failed: {}\n", .{err});
            return 1;
        },
    }) return 0;

    // If we get here, the platform is not supported.
    try stderr.print("{s} is not supported on this platform.\n", .{name});
    return 1;
}

fn realPath(path: []const u8, buf: []u8) ![]const u8 {
    const cwd: std.Io.Dir = .cwd();
    return buf[0..try cwd.realPathFile(global.io(), path, buf)];
}

/// Parse a command line in a test. The caller must deinit `opts`.
pub fn parseTestArgs(opts: anytype, line: []const u8) !void {
    const testing = std.testing;
    var iter = try std.process.Args.IteratorGeneral(.{}).init(testing.allocator, line);
    defer iter.deinit();
    try args.parse(@TypeOf(opts.*), testing.allocator, opts, &iter);
}

const TestOptions = @import("new_tab.zig").Options;

test "new-surface: home and inherit are forwarded" {
    const testing = std.testing;
    inline for (.{ "--working-directory=home", "--working-directory=inherit" }) |line| {
        var opts: TestOptions = .{ ._io = testing.io };
        defer opts.deinit();
        try parseTestArgs(&opts, line);
        try testing.expect(try addCurrentWorkingDirectory(&opts, "."));
        try testing.expectEqual(@as(usize, 1), opts._arguments.items.len);
        try testing.expectEqualStrings(line, opts._arguments.items[0]);
    }
}

test "new-surface: a relative working directory is resolved by the CLI" {
    const testing = std.testing;
    var opts: TestOptions = .{ ._io = testing.io };
    defer opts.deinit();
    try parseTestArgs(&opts, "--working-directory=.");
    try testing.expect(try addCurrentWorkingDirectory(&opts, "/"));

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), opts._arguments.items.len);
    try testing.expectEqualStrings(
        try realPath(".", &buf),
        std.mem.cutPrefix(u8, opts._arguments.items[0], "--working-directory=").?,
    );
}

test "new-surface: the CLI directory is sent before -e if none was requested" {
    const testing = std.testing;
    var opts: TestOptions = .{ ._io = testing.io };
    defer opts.deinit();
    try parseTestArgs(&opts, "-e foo");
    try testing.expect(try addCurrentWorkingDirectory(&opts, "."));

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqual(@as(usize, 3), opts._arguments.items.len);
    try testing.expectEqualStrings(
        try realPath(".", &buf),
        std.mem.cutPrefix(u8, opts._arguments.items[0], "--working-directory=").?,
    );
    try testing.expectEqualStrings("-e", opts._arguments.items[1]);
}

fn expectPrepare(line: []const u8, cwd: []const u8, ok: bool, message: []const u8) !void {
    const testing = std.testing;
    var opts: TestOptions = .{ ._io = testing.io };
    defer opts.deinit();
    try parseTestArgs(&opts, line);
    var stderr: std.Io.Writer.Allocating = .init(testing.allocator);
    defer stderr.deinit();
    try testing.expectEqual(ok, try prepareFrom(&opts, cwd, &stderr.writer));
    try testing.expectEqualStrings(message, stderr.written());
}

test "new-surface: an empty command is an error" {
    const message = "--command requires a value\n";
    try expectPrepare("--command=", ".", false, message);
    try expectPrepare("\"--command=  \"", ".", false, message);
    try expectPrepare("--command=direct:", ".", false, message);
    try expectPrepare("--command=shell:", ".", false, message);
    try expectPrepare("--command=top", ".", true, "");
    // This belongs to the command, so it is not ours to check.
    try expectPrepare("-e foo --command=", ".", true, "");
}

test "new-surface: a command needs a usable directory" {
    const missing = "ghostty-new-surface-does-not-exist";
    const message = "Cannot use the current directory. Choose one with --working-directory.\n";
    try expectPrepare("-e make", missing, false, message);
    try expectPrepare("--command=make", missing, false, message);
    try expectPrepare("--working-directory=inherit -e make", missing, true, "");
    try expectPrepare("", missing, true, "Cannot use the current directory. Ghostty will choose one.\n");
}

test "new-surface: --surface-id accepts decimal and hex" {
    const testing = std.testing;
    inline for (.{ "--surface-id=16", "--surface-id=0x10" }) |line| {
        var opts: TestOptions = .{ ._io = testing.io };
        defer opts.deinit();
        try parseTestArgs(&opts, line);
        try testing.expectEqual(@as(?u64, 16), opts.@"surface-id");
        try testing.expectEqual(@as(usize, 0), opts._arguments.items.len);
    }
}
