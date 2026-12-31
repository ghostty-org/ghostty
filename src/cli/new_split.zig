const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Action = @import("../cli.zig").ghostty.Action;
const apprt = @import("../apprt.zig");
const args = @import("args.zig");
const diagnostics = @import("diagnostics.zig");
const homedir = @import("../os/homedir.zig");
const global = @import("../global.zig");
const build_config = @import("../build_config.zig");

pub const Options = struct {
    /// We store an I/O implementation to make maintenance easier.
    _io: std.Io,

    /// This is set by the CLI parser for deinit.
    _arena: ?ArenaAllocator = null,

    /// If set, open up a new split in a custom instance of Ghostty.
    class: ?[:0]const u8 = null,

    /// The surface to target.
    @"surface-id": ?u64 = null,

    /// The direction of the new split.
    direction: Direction = .auto,

    /// Did the user specify a `--working-directory` argument on the command line?
    _working_directory_seen: bool = false,

    /// All of the arguments after `+new-split`. They will be sent to Ghostty
    /// for processing.
    _arguments: std.ArrayList([:0]const u8) = .empty,

    /// Enable arg parsing diagnostics so that we don't get an error if
    /// there is a "normal" config setting on the cli.
    _diagnostics: diagnostics.DiagnosticList = .{},

    pub const Direction = apprt.ipc.Action.NewSplit.Direction;

    /// Manual parse hook, collect all of the arguments after `+new-split`.
    pub fn parseManuallyHook(self: *Options, alloc: Allocator, arg: []const u8, iter: anytype) CheckArgError!bool {
        var e_seen: bool = std.mem.eql(u8, arg, "-e");

        // Include the argument that triggered the manual parse hook.
        if (try self.checkArg(alloc, arg)) |a| try self._arguments.append(alloc, a);

        // Gather up the rest of the arguments to use as the command.
        while (iter.next()) |param| {
            if (e_seen) {
                try self._arguments.append(alloc, try alloc.dupeSentinel(u8, param, 0));
                continue;
            }
            if (std.mem.eql(u8, param, "-e")) {
                e_seen = true;
                try self._arguments.append(alloc, try alloc.dupeSentinel(u8, param, 0));
                continue;
            }
            if (try self.checkArg(alloc, param)) |a| try self._arguments.append(alloc, a);
        }

        return false;
    }

    pub const CheckArgError = error{
        InvalidDirection,
        UnexpectedArgument,
        InvalidValue,
        Unexpected,
        ActionHelpRequested,
    } || std.fmt.ParseIntError || homedir.ExpandError || std.Io.Dir.RealPathFileError || Allocator.Error;

    fn checkArg(self: *Options, alloc: Allocator, arg: []const u8) CheckArgError!?[:0]const u8 {
        // The generic parser only checks for help after this hook has run, and
        // this hook consumes every argument, so check for it here. This is
        // never reached for arguments after `-e`, which belong to the command.
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return Action.help_error;
        }

        if (std.mem.cutPrefix(u8, arg, "--surface-id=")) |rest| {
            self.@"surface-id" = try std.fmt.parseUnsigned(u64, std.mem.trim(u8, rest, &std.ascii.whitespace), 0);
            return null;
        }

        if (std.mem.cutPrefix(u8, arg, "--class=")) |rest| {
            self.class = try alloc.dupeSentinel(u8, std.mem.trim(u8, rest, &std.ascii.whitespace), 0);
            return null;
        }

        if (std.mem.cutPrefix(u8, arg, "--direction=")) |rest| {
            const name = std.mem.trim(u8, rest, &std.ascii.whitespace);
            self.direction = std.meta.stringToEnum(Direction, name) orelse return error.InvalidDirection;
            return null;
        }

        if (std.mem.cutPrefix(u8, arg, "--working-directory=")) |rest| {
            self._working_directory_seen = true;
            return try resolveWorkingDirectory(alloc, arg, rest);
        }

        // Only this CLI sends this flag, see `addFallbackWorkingDirectory`.
        // Ignore it like any other unknown flag.
        if (std.mem.startsWith(u8, arg, "--working-directory-fallback=")) return null;

        // Reject positional words such as `down`. Forwarding them would
        // silently leave the direction at auto.
        if (!std.mem.startsWith(u8, arg, "-")) return error.UnexpectedArgument;

        return try alloc.dupeSentinel(u8, arg, 0);
    }

    pub fn deinit(self: *Options) void {
        if (self._arena) |arena| arena.deinit();
        self.* = undefined;
    }

    /// Enables "-h" and "--help" to work.
    pub fn help(self: Options) !void {
        _ = self;
        return Action.help_error;
    }
};

/// The `new-split` will use native platform IPC to split a pane in a running
/// instance of Ghostty.
///
/// If the `--class` flag is not set, the `new-split` command will try and connect
/// to a running instance of Ghostty based on what optimizations the Ghostty
/// CLI was compiled with. Otherwise the `new-split` command will try and contact
/// a running Ghostty instance that was configured with the same `class` as was
/// given on the command line.
///
/// All of the arguments after the `+new-split` argument (except for the `--class`,
/// `--surface-id`, and `--direction` flags) will be sent to the remote Ghostty
/// instance and will be parsed as command line flags. These flags will override
/// certain settings when creating the new split. Currently, only
/// `--working-directory`, `--command`, `--shell-integration=<mode>`, and
/// `--title` are supported. `-e` will also work as an alias for `--command`,
/// except that if `-e` is found on the command line all following arguments
/// will become part of the command and no more arguments will be parsed for
/// configuration settings.
///
/// If `--working-directory` is found on the command line and is a relative
/// path (i.e. doesn't start with `/`) it will be resolved to an absolute
/// path relative to the current working directory that the `ghostty +new-split`
/// command is run from. `~/` prefixes will also be expanded to the user's home
/// directory. `home` is resolved to the home directory. `inherit` asks Ghostty
/// to use the target pane's directory.
///
/// If `--working-directory` is _not_ found on the command line, the new split
/// uses the target pane's directory. If that directory is unknown, or
/// `split-inherit-working-directory` is `false`, the new split uses the
/// directory that `ghostty +new-split` is run from. Without shell integration
/// Ghostty may only know the directory that the target pane was started in.
/// Use `--working-directory=.` to always use the current directory.
///
/// Positional arguments are rejected. The direction is selected with
/// `--direction`, not with a bare word such as `down`.
///
/// GTK uses an application ID to identify instances of applications. If Ghostty
/// is compiled with release optimizations, the default application ID will be
/// `com.mitchellh.ghostty`. If Ghostty is compiled with debug optimizations,
/// the default application ID will be `com.mitchellh.ghostty-debug`.  The
/// `class` configuration entry can be used to set up a custom application
/// ID. The class name must follow the requirements defined [in the GTK
/// documentation](https://docs.gtk.org/gio/type_func.Application.id_is_valid.html)
/// or it will be ignored and Ghostty will use the default as defined above.
///
/// If there is no pane to split, a new window is opened instead and
/// `--direction` is ignored.
///
/// On GTK, D-Bus activation must be properly configured. Ghostty does not need
/// to be running for this to work, making it suitable for binding to keys in
/// your window manager (if other methods for configuring global shortcuts are
/// unavailable). D-Bus will handle launching a new instance of Ghostty if it is
/// not already running. See the Ghostty website for information on properly
/// configuring D-Bus activation.
///
/// Only supported on GTK.
///
/// Flags:
///
///   * `--class=<class>`: If set, open up a new split in a custom instance of
///     Ghostty. The class must be a valid GTK application ID.
///
///   * `--surface-id=<surface id>`: If set, specifies a Ghostty surface ID.
///     This is used to identify the pane that will be split. If the surface ID
///     is not specified, the `GHOSTTY_SURFACE_ID` environment variable is used.
///     Ghostty sets it in every pane, so running `ghostty +new-split` in a pane
///     splits that pane. If the variable is not set, or the surface ID is `0`
///     or does not exist, the currently focused surface will be used.
///
///   * `--direction=<direction>`: Split direction. One of `left`, `right`,
///     `up`, `down`, or `auto`. The default is `auto`. `auto` splits right
///     when the target pane is wider than it is tall, otherwise down.
///
///   * `--command`: The command to be executed in the new split.
///
///   * `--shell-integration=<mode>`: Whether to enable shell integration and
///     which shell to use. See the main configuration documentation for
///     supported values.
///
///   * `--working-directory=<directory>`: The working directory to pass to Ghostty.
///     `home` uses the home directory. `inherit` uses the target pane's directory.
///
///   * `--title`: A title that will override the title of the new split. The
///     title override may be edited or removed later.
///
///   * `-e`: Any arguments after this will be interpreted as a command to
///     execute inside the new split instead of the default command.
///
///     Ghostty still reads arguments that start with `+`, and the argument
///     `--version`, as its own even after `-e`. To use them in the command,
///     quote the whole command and run it with a shell:
///     `-e sh -c 'date +%F'` or `--command='date +%F'`. Quoting only the
///     argument (`-e date '+%F'`) does not work because the shell removes the
///     quotes before Ghostty sees them.
///
/// Available since: 1.5.0
pub fn run(alloc: Allocator) !u8 {
    var iter = try args.argsIterator(alloc, global.args());
    defer iter.deinit();

    var buffer: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(global.io(), &buffer);
    const stderr = &stderr_writer.interface;

    const result = runArgs(alloc, &iter, stderr);
    stderr.flush() catch {};
    return result;
}

fn runArgs(
    alloc_gpa: Allocator,
    argsIter: anytype,
    stderr: *std.Io.Writer,
) !u8 {
    var opts: Options = .{ ._io = global.io() };
    defer opts.deinit();

    args.parse(Options, alloc_gpa, &opts, argsIter) catch |err| switch (err) {
        error.ActionHelpRequested => return err,
        error.InvalidDirection => {
            try stderr.print("--direction must be left, right, up, down, or auto\n", .{});
            return 1;
        },
        error.UnexpectedArgument => {
            try stderr.print("+new-split does not accept positional arguments. Use --direction=<direction> to choose a direction.\n", .{});
            return 1;
        },
        else => {
            try stderr.print("Error parsing args: {}\n", .{err});
            return 1;
        },
    };

    // Print out any diagnostics, unless it's likely that the diagnostic was
    // generated trying to parse a "normal" configuration setting. Exit with an
    // error code if any diagnostics were printed.
    if (!opts._diagnostics.empty()) {
        var exit: bool = false;
        outer: for (opts._diagnostics.items()) |diagnostic| {
            if (diagnostic.location != .cli) continue :outer;
            inner: inline for (@typeInfo(Options).@"struct".field_names) |field| {
                if (field[0] == '_') continue :inner;
                if (std.mem.eql(u8, field, diagnostic.key)) {
                    try stderr.print("config error: {f}\n", .{diagnostic});
                    exit = true;
                }
            }
        }
        if (exit) return 1;
    }

    // D-Bus strings must be UTF-8, and GLib aborts the process if they are not.
    for (opts._arguments.items) |argument| {
        if (!std.unicode.utf8ValidateSlice(argument)) {
            try stderr.print("+new-split arguments must be valid UTF-8\n", .{});
            return 1;
        }
    }

    try addFallbackWorkingDirectory(&opts, ".");

    var arena = ArenaAllocator.init(alloc_gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const surface_id = opts.@"surface-id" orelse surfaceIdFromEnv();

    if (apprt.App.performIpc(
        alloc,
        if (opts.class) |class| .{ .class = class } else .detect,
        .new_split,
        .{
            .surface_id = surface_id,
            .direction = opts.direction,
            .arguments = if (opts._arguments.items.len == 0) null else opts._arguments.items,
        },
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
    try stderr.print("+new-split is not supported on this platform.\n", .{});
    return 1;
}

/// `inherit` is forwarded as written. `home` and every other path are
/// resolved against the CLI process before the request is sent.
fn resolveWorkingDirectory(
    alloc: Allocator,
    arg: []const u8,
    rest: []const u8,
) ![:0]const u8 {
    const stripped = std.mem.trim(u8, rest, &std.ascii.whitespace);
    if (std.mem.eql(u8, stripped, "inherit")) {
        return try alloc.dupeSentinel(u8, arg, 0);
    }

    var env = try global.environMap();
    defer env.deinit();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = if (std.mem.eql(u8, stripped, "home"))
        (homedir.home(global.io(), &env, &path_buf) catch null) orelse return error.HomeDetectionFailed
    else
        try homedir.expandHome(global.io(), &env, stripped, &path_buf);

    var realpath_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const realpath = try realPath(path, &realpath_buf);
    return try alloc.printSentinel("--working-directory={s}", .{realpath}, 0);
}

/// If the user did not give a working directory, send the directory the CLI was
/// run from as a fallback. It has its own name so that Ghostty can tell it apart
/// from a requested directory, which replaces the target pane's directory.
///
/// This is best effort. A directory that was deleted, or that cannot be sent
/// over D-Bus because its name is not UTF-8, must not stop a split that would
/// usually use the target pane's directory anyway.
fn addFallbackWorkingDirectory(opts: *Options, path: []const u8) Allocator.Error!void {
    if (opts._working_directory_seen) return;

    const alloc = opts._arena.?.allocator();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const wd = realPath(path, &buf) catch return;
    if (!std.unicode.utf8ValidateSlice(wd)) return;
    // This should be inserted at the beginning of the list, just in case `-e` was used.
    try opts._arguments.insert(alloc, 0, try alloc.printSentinel(
        "--working-directory-fallback={s}",
        .{wd},
        0,
    ));
}

fn realPath(path: []const u8, buf: []u8) ![]const u8 {
    const cwd: std.Io.Dir = .cwd();
    return buf[0..try cwd.realPathFile(global.io(), path, buf)];
}

fn surfaceIdFromEnv() u64 {
    var env = global.environMap() catch return 0;
    defer env.deinit();
    const value = env.get("GHOSTTY_SURFACE_ID") orelse return 0;
    return std.fmt.parseUnsigned(u64, value, 0) catch 0;
}

fn parseTestArgs(opts: *Options, line: []const u8) !void {
    const testing = std.testing;
    var iter = try std.process.Args.IteratorGeneral(.{}).init(testing.allocator, line);
    defer iter.deinit();
    try args.parse(Options, testing.allocator, opts, &iter);
}

fn argumentHasPrefix(opts: *const Options, prefix: []const u8) bool {
    for (opts._arguments.items) |argument| {
        if (std.mem.startsWith(u8, argument, prefix)) return true;
    }
    return false;
}

test "new-split: all five directions, last one wins, and direction is not forwarded" {
    const testing = std.testing;
    const cases = [_]struct { line: []const u8, direction: Options.Direction }{
        .{ .line = "--direction=left", .direction = .left },
        .{ .line = "--direction=right", .direction = .right },
        .{ .line = "--direction=up", .direction = .up },
        .{ .line = "--direction=down", .direction = .down },
        .{ .line = "--direction=auto", .direction = .auto },
        .{ .line = "--direction=left --direction=down", .direction = .down },
    };
    for (cases) |case| {
        var opts: Options = .{ ._io = testing.io };
        defer opts.deinit();
        try parseTestArgs(&opts, case.line);
        try testing.expectEqual(case.direction, opts.direction);
        try testing.expect(!argumentHasPrefix(&opts, "--direction"));
    }
}

test "new-split: -e foo --direction=up leaves direction at auto" {
    const testing = std.testing;
    var opts: Options = .{ ._io = testing.io };
    defer opts.deinit();
    try parseTestArgs(&opts, "-e foo --direction=up");
    try testing.expectEqual(Options.Direction.auto, opts.direction);
    try testing.expectEqual(@as(usize, 3), opts._arguments.items.len);
    try testing.expectEqualStrings("-e", opts._arguments.items[0]);
    try testing.expectEqualStrings("foo", opts._arguments.items[1]);
    try testing.expectEqualStrings("--direction=up", opts._arguments.items[2]);
}

test "new-split: --help and -h request help" {
    const testing = std.testing;
    inline for (.{ "--help", "-h", "--title=foo --help", "--class=com.example.foo -h" }) |line| {
        var opts: Options = .{ ._io = testing.io };
        defer opts.deinit();
        try testing.expectError(
            error.ActionHelpRequested,
            parseTestArgs(&opts, line),
        );
    }
}

test "new-split: --help after -e is part of the command" {
    const testing = std.testing;
    var opts: Options = .{ ._io = testing.io };
    defer opts.deinit();
    try parseTestArgs(&opts, "--title=foo -e vim --help");
    try testing.expectEqual(@as(usize, 4), opts._arguments.items.len);
    try testing.expectEqualStrings("--title=foo", opts._arguments.items[0]);
    try testing.expectEqualStrings("-e", opts._arguments.items[1]);
    try testing.expectEqualStrings("vim", opts._arguments.items[2]);
    try testing.expectEqualStrings("--help", opts._arguments.items[3]);
}

test "new-split: home is resolved to the home directory" {
    const testing = std.testing;

    // Packaging sandboxes often set HOME to a directory that does not exist.
    var env = try global.environMap();
    defer env.deinit();
    var home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home_path = (try homedir.home(testing.io, &env, &home_buf)) orelse
        return error.SkipZigTest;
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = realPath(home_path, &real_buf) catch return error.SkipZigTest;

    var opts: Options = .{ ._io = testing.io };
    defer opts.deinit();
    try parseTestArgs(&opts, "--working-directory=home");
    try testing.expect(opts._working_directory_seen);
    try testing.expectEqual(@as(usize, 1), opts._arguments.items.len);
    try testing.expectEqualStrings(
        home,
        std.mem.cutPrefix(u8, opts._arguments.items[0], "--working-directory=").?,
    );
}

test "new-split: inherit is forwarded as written" {
    const testing = std.testing;
    var opts: Options = .{ ._io = testing.io };
    defer opts.deinit();
    try parseTestArgs(&opts, "--working-directory=inherit");
    try testing.expect(opts._working_directory_seen);
    try testing.expectEqual(@as(usize, 1), opts._arguments.items.len);
    try testing.expectEqualStrings("--working-directory=inherit", opts._arguments.items[0]);
}

test "new-split: the CLI directory is only sent as a fallback" {
    const testing = std.testing;
    {
        var opts: Options = .{ ._io = testing.io };
        defer opts.deinit();
        try parseTestArgs(&opts, "-e foo");
        try addFallbackWorkingDirectory(&opts, ".");

        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cwd = try realPath(".", &buf);
        const first = opts._arguments.items[0];
        try testing.expectEqualStrings(
            cwd,
            std.mem.cutPrefix(u8, first, "--working-directory-fallback=").?,
        );
        try testing.expect(!argumentHasPrefix(&opts, "--working-directory="));
        try testing.expectEqualStrings("-e", opts._arguments.items[1]);
    }
    {
        var opts: Options = .{ ._io = testing.io };
        defer opts.deinit();
        try parseTestArgs(&opts, "--working-directory=/");
        try addFallbackWorkingDirectory(&opts, ".");
        try testing.expectEqual(@as(usize, 1), opts._arguments.items.len);
        try testing.expectEqualStrings("--working-directory=/", opts._arguments.items[0]);
    }
}

test "new-split: a relative working directory is resolved by the CLI" {
    const testing = std.testing;
    var opts: Options = .{ ._io = testing.io };
    defer opts.deinit();
    try parseTestArgs(&opts, "--working-directory=.");

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), opts._arguments.items.len);
    try testing.expectEqualStrings(
        try realPath(".", &buf),
        std.mem.cutPrefix(u8, opts._arguments.items[0], "--working-directory=").?,
    );
}

test "new-split: an unusable CLI directory is not sent" {
    const testing = std.testing;
    var opts: Options = .{ ._io = testing.io };
    defer opts.deinit();
    try parseTestArgs(&opts, "");
    try addFallbackWorkingDirectory(&opts, "ghostty-new-split-does-not-exist");
    try testing.expectEqual(@as(usize, 0), opts._arguments.items.len);
}

test "new-split: bare and unknown flags are ignored like in +new-tab" {
    const testing = std.testing;
    var opts: Options = .{ ._io = testing.io };
    defer opts.deinit();
    try parseTestArgs(&opts, "--direction --surface-id -x --unknown --working-directory-fallback=/tmp");
    try testing.expectEqual(.auto, opts.direction);
    try testing.expect(opts.@"surface-id" == null);
    try testing.expect(!argumentHasPrefix(&opts, "--working-directory-fallback"));
}

test "new-split: --surface-id accepts decimal and hex" {
    const testing = std.testing;
    {
        var opts: Options = .{ ._io = testing.io };
        defer opts.deinit();
        try parseTestArgs(&opts, "--surface-id=42");
        try testing.expectEqual(@as(?u64, 42), opts.@"surface-id");
        try testing.expectEqual(@as(usize, 0), opts._arguments.items.len);
    }
    {
        var opts: Options = .{ ._io = testing.io };
        defer opts.deinit();
        try parseTestArgs(&opts, "--surface-id=0x10");
        try testing.expectEqual(@as(?u64, 16), opts.@"surface-id");
        try testing.expectEqual(@as(usize, 0), opts._arguments.items.len);
    }
}

fn expectRunError(line: []const u8, message: []const u8) !void {
    const testing = std.testing;
    var iter = try std.process.Args.IteratorGeneral(.{}).init(testing.allocator, line);
    defer iter.deinit();
    var stderr_writer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer stderr_writer.deinit();
    const code = try runArgs(testing.allocator, &iter, &stderr_writer.writer);
    try testing.expectEqual(@as(u8, 1), code);
    try testing.expect(std.mem.indexOf(u8, stderr_writer.written(), message) != null);
}

test "new-split: errors name the problem" {
    try expectRunError("--direction=DOWN", "--direction");
    try expectRunError("--surface-id=nope", "Error parsing args");
    try expectRunError("--working-directory=ghostty-new-split-does-not-exist", "Error parsing args");
    try expectRunError("down", "--direction=<direction>");
    try expectRunError("--title=\xff", "UTF-8");
    try expectRunError("-e echo \xff", "UTF-8");
}

test "new-split: unsupported platform prints the refusal" {
    if (comptime build_config.app_runtime != .none) return error.SkipZigTest;

    const testing = std.testing;
    var iter = try std.process.Args.IteratorGeneral(.{}).init(testing.allocator, "--direction=down");
    defer iter.deinit();
    var stderr_writer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer stderr_writer.deinit();
    const code = try runArgs(testing.allocator, &iter, &stderr_writer.writer);
    try testing.expectEqual(@as(u8, 1), code);
    try testing.expectEqualStrings(
        "+new-split is not supported on this platform.\n",
        stderr_writer.written(),
    );
}
