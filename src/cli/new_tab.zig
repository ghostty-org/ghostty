const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Action = @import("../cli.zig").ghostty.Action;
const args = @import("args.zig");
const diagnostics = @import("diagnostics.zig");
const new_surface = @import("new_surface.zig");
const global = @import("../global.zig");

pub const Options = struct {
    /// We store an I/O implementation to make maintenance easier.
    _io: std.Io,

    /// This is set by the CLI parser for deinit.
    _arena: ?ArenaAllocator = null,

    /// If set, open up a new tab in a custom instance of Ghostty.
    class: ?[:0]const u8 = null,

    /// The surface to target.
    @"surface-id": ?u64 = null,

    /// Did the user specify a `--working-directory` argument on the command line?
    _working_directory_seen: bool = false,

    /// All of the arguments after `+new-tab`. They will be sent to Ghosttty
    /// for processing.
    _arguments: std.ArrayList([:0]const u8) = .empty,

    /// Enable arg parsing diagnostics so that we don't get an error if
    /// there is a "normal" config setting on the cli.
    _diagnostics: diagnostics.DiagnosticList = .{},

    /// Manual parse hook, collect all of the arguments after `+new-tab`.
    pub fn parseManuallyHook(self: *Options, alloc: Allocator, arg: []const u8, iter: anytype) new_surface.CheckArgError!bool {
        try new_surface.collectArguments(self, alloc, arg, iter);
        return false;
    }

    pub fn checkArg(self: *Options, alloc: Allocator, arg: []const u8) new_surface.CheckArgError!?[:0]const u8 {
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

/// The `new-tab` will use native platform IPC to open up a new tab in a running
/// instance of Ghostty.
///
/// If the `--class` flag is not set, the `new-tab` command will try and connect
/// to a running instance of Ghostty based on what optimizations the Ghostty
/// CLI was compiled with. Otherwise the `new-tab` command will try and contact
/// a running Ghostty instance that was configured with the same `class` as was
/// given on the command line.
///
/// All of the arguments after the `+new-tab` argument (except for the `--class`
/// and `--surface-id` flag) will be sent to the remote Ghostty instance and
/// will be parsed as command line flags. These flags will override certain
/// settings when creating the first surface in the new tab. Currently, only
/// `--working-directory`, `--command`, `--shell-integration=<mode>`, and
/// `--title` are supported. `-e` will also work as an alias for `--command`, except that if
/// `-e` is found on the command line all following arguments will become part
/// of the command and no more arguments will be parsed for configuration
/// settings.
///
/// If `--working-directory` is found on the command line and is a relative
/// path (i.e. doesn't start with `/`) it will be resolved to an absolute
/// path relative to the current working directory that the `ghostty +new-tab`
/// command is run from. `~/` prefixes will also be expanded to the user's home
/// directory.
///
/// If `--working-directory` is _not_ found on the command line, the working
/// directory that `ghostty +new-tab` is run from will be passed to Ghostty.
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
/// On GTK, D-Bus activation must be properly configured. Ghostty does not need
/// to be running for this to open a new tab, making it suitable for binding
/// to keys in your window manager (if other methods for configuring global
/// shortcuts are unavailable). D-Bus will handle launching a new instance
/// of Ghostty if it is not already running. See the Ghostty website for
/// information on properly configuring D-Bus activation.
///
/// Only supported on GTK.
///
/// Flags:
///
///   * `--class=<class>`: If set, open up a new window in a custom instance of
///     Ghostty. The class must be a valid GTK application ID.
///
///   * `--surface-id=<surface id>`: If set, specifies a Ghostty surface ID.
///     This is used to identify the window that the new tab will be added to.
///     If the surface ID is not specified, the `GHOSTTY_SURFACE_ID` environment
///     variable is used. If the variable is not set, or the surface ID is `0`
///     or does not exist, the currently focused surface will be used.
///
///   * `--command=<command>`: The command to be executed in the first surface of the new tab.
///
///   * `--shell-integration=<mode>`: Whether to enable shell integration and
///     which shell to use. See the main configuration documentation for
///     supported values.
///
///   * `--working-directory=<directory>`: The working directory to pass to Ghostty.
///     `home` uses the home directory. `inherit` uses the same directory as a
///     tab created with a keybind. The default is the directory that the
///     command is run from, which is usually the home directory if it is run
///     from a window manager shortcut. `inherit` avoids that.
///
///   * `--title=<title>`: A title that will override the title of the first surface in
///     the new tab. The title override may be edited or removed later.
///
///   * `-e`: Any arguments after this will be interpreted as a command to
///     execute inside the first surface of the new tab instead of the
///     default command.
///
/// Available since: 1.4.0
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
        else => {
            try stderr.print("Error parsing args: {}\n", .{err});
            return 1;
        },
    };

    if (!try new_surface.prepare(&opts, stderr)) return 1;

    return try new_surface.send(alloc_gpa, opts.class, "+new-tab", .new_tab, .{
        .surface_id = new_surface.surfaceId(&opts),
        .arguments = new_surface.arguments(&opts),
    }, stderr);
}

test "new-tab: --help and -h request help" {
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

test "new-tab: --help after -e is part of the command" {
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
