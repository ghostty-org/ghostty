const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Action = @import("../cli.zig").ghostty.Action;
const apprt = @import("../apprt.zig");
const args = @import("args.zig");
const diagnostics = @import("diagnostics.zig");
const new_surface = @import("new_surface.zig");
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

    pub const CheckArgError = error{ InvalidDirection, UnexpectedArgument } || new_surface.CheckArgError;

    /// Manual parse hook, collect all of the arguments after `+new-split`.
    pub fn parseManuallyHook(self: *Options, alloc: Allocator, arg: []const u8, iter: anytype) CheckArgError!bool {
        try new_surface.collectArguments(self, alloc, arg, iter);
        return false;
    }

    pub fn checkArg(self: *Options, alloc: Allocator, arg: []const u8) CheckArgError!?[:0]const u8 {
        if (std.mem.cutPrefix(u8, arg, "--direction=")) |rest| {
            const direction = std.mem.trim(u8, rest, &std.ascii.whitespace);
            self.direction = std.meta.stringToEnum(Direction, direction) orelse return error.InvalidDirection;
            return null;
        }

        // Reject positional words such as `down`. Forwarding them would
        // silently leave the direction at auto.
        if (!std.mem.startsWith(u8, arg, "-")) return error.UnexpectedArgument;

        return try new_surface.checkArg(self, alloc, arg);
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
/// directory.
///
/// If `--working-directory` is _not_ found on the command line, the working
/// directory that `ghostty +new-split` is run from will be passed to Ghostty.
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
///     or does not exist, the currently focused surface will be used. Inside a
///     terminal multiplexer such as tmux the variable may name a different
///     pane. Use `--surface-id=0` there to split the focused one.
///
///   * `--direction=<direction>`: Split direction. One of `left`, `right`,
///     `up`, `down`, or `auto`. The default is `auto`. `auto` splits right
///     when the target pane is wider than it is tall, otherwise down.
///
///   * `--command=<command>`: The command to be executed in the new split.
///
///   * `--shell-integration=<mode>`: Whether to enable shell integration and
///     which shell to use. See the main configuration documentation for
///     supported values.
///
///   * `--working-directory=<directory>`: The working directory to pass to Ghostty.
///     `home` uses the home directory. `inherit` uses the same directory as a
///     split created with a keybind. The default is the directory that the
///     command is run from, which is usually the home directory if it is run
///     from a window manager shortcut. `inherit` avoids that.
///
///   * `--title=<title>`: A title that will override the title of the new split. The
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
            try stderr.print("+new-split does not accept positional arguments. Flags take values as --flag=value, for example --direction=down.\n", .{});
            return 1;
        },
        else => {
            try stderr.print("Error parsing args: {}\n", .{err});
            return 1;
        },
    };

    if (!try new_surface.prepare(&opts, stderr)) return 1;

    return try new_surface.send(alloc_gpa, opts.class, "+new-split", .new_split, .{
        .surface_id = new_surface.surfaceId(&opts),
        .direction = opts.direction,
        .arguments = new_surface.arguments(&opts),
    }, stderr);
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
        try new_surface.parseTestArgs(&opts, case.line);
        try testing.expectEqual(case.direction, opts.direction);
        try testing.expect(!argumentHasPrefix(&opts, "--direction"));
    }
}

test "new-split: -e foo --direction=up leaves direction at auto" {
    const testing = std.testing;
    var opts: Options = .{ ._io = testing.io };
    defer opts.deinit();
    try new_surface.parseTestArgs(&opts, "-e foo --direction=up");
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
            new_surface.parseTestArgs(&opts, line),
        );
    }
}

test "new-split: --help after -e is part of the command" {
    const testing = std.testing;
    var opts: Options = .{ ._io = testing.io };
    defer opts.deinit();
    try new_surface.parseTestArgs(&opts, "--title=foo -e vim --help");
    try testing.expectEqual(@as(usize, 4), opts._arguments.items.len);
    try testing.expectEqualStrings("--title=foo", opts._arguments.items[0]);
    try testing.expectEqualStrings("-e", opts._arguments.items[1]);
    try testing.expectEqualStrings("vim", opts._arguments.items[2]);
    try testing.expectEqualStrings("--help", opts._arguments.items[3]);
}

test "new-split: bare and unknown flags are ignored like in +new-tab" {
    const testing = std.testing;
    var opts: Options = .{ ._io = testing.io };
    defer opts.deinit();
    try new_surface.parseTestArgs(&opts, "--direction --surface-id -x --unknown");
    try testing.expectEqual(.auto, opts.direction);
    try testing.expect(opts.@"surface-id" == null);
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
    try expectRunError("down", "--direction=down");
    try expectRunError("--command htop", "--flag=value");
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
