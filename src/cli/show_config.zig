const std = @import("std");
const args = @import("args.zig");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Action = @import("ghostty.zig").Action;
const configpkg = @import("../config.zig");
const Config = configpkg.Config;
const Key = Config.Key;
const diagnostics = @import("diagnostics.zig");
const Pager = @import("Pager.zig");
const global = @import("../global.zig");

pub const Options = struct {
    /// Set by the CLI parser for deinit.
    _arena: ?ArenaAllocator = null,

    /// Requested options. Null means every option.
    _include: ?std.EnumSet(Key) = null,

    /// If true, do not load the user configuration, only load the defaults.
    default: bool = false,

    /// Only show the options that have been changed from the default.
    /// On by default. Listing options turns it off unless explicitly
    /// enabled. This has no effect if `--default` is specified.
    @"changes-only": ?bool = null,

    /// If true print the documentation above each option as a comment,
    /// if available.
    docs: bool = false,

    /// Disable automatic paging of output.
    @"no-pager": bool = false,

    /// Errors found in the arguments, both in flags and in option names.
    _diagnostics: diagnostics.DiagnosticList = .{},

    pub fn deinit(self: *Options) void {
        if (self._arena) |arena| arena.deinit();
        self.* = undefined;
    }

    /// Enables `-h` and `--help` to work.
    pub fn help(self: Options) !void {
        _ = self;
        return Action.help_error;
    }

    pub const ParseManuallyHookError = Allocator.Error || @TypeOf(Action.help_error);

    /// Manual parse hook. For each argument:
    ///   - If it's a literal `--`, consume the rest as option names.
    ///   - If it isn't a flag, consume it and the rest as option names.
    ///   - Otherwise, return true for the generic parser to handle.
    pub fn parseManuallyHook(
        self: *Options,
        alloc: Allocator,
        arg: []const u8,
        iter: anytype,
    ) ParseManuallyHookError!bool {
        var next: ?[]const u8 = arg;
        var include: std.EnumSet(Key) = .empty;

        if (std.mem.eql(u8, arg, "--")) {
            next = iter.next() orelse return false;
        } else if (std.mem.startsWith(u8, arg, "-")) return true;

        while (next) |name| : (next = iter.next()) {
            // Never an option name, so help is always meant.
            if (std.mem.eql(u8, name, "--help") or std.mem.eql(u8, name, "-h"))
                return Action.help_error;

            if (std.mem.cutPrefix(u8, name, "--")) |rest| misplaced: {
                // A bare `--` is treated as an option name.
                if (rest.len == 0) break :misplaced;

                const flag = std.mem.sliceTo(rest, '=');
                try self._diagnostics.append(alloc, .{
                    .location = try .fromIter(iter, alloc),
                    .key = try alloc.dupeSentinel(u8, flag, 0),
                    .message = "flags must come before option names",
                });
                continue;
            }

            const trimmed = std.mem.trim(u8, name, &std.ascii.whitespace);
            if (trimmed.len == 0) {
                try self._diagnostics.append(alloc, .{
                    .location = try .fromIter(iter, alloc),
                    .message = "option name required",
                });
                continue;
            }

            const key = std.meta.stringToEnum(Key, trimmed) orelse {
                try self._diagnostics.append(alloc, .{
                    .location = try .fromIter(iter, alloc),
                    .key = try alloc.dupeSentinel(u8, trimmed, 0),
                    .message = "unknown configuration option",
                });
                continue;
            };
            include.insert(key);
        }
        self._include = include;
        return false;
    }
};

/// The `show-config` command shows the current configuration in a valid Ghostty
/// configuration file format.
///
/// When executed without any arguments this will output the current
/// configuration that is different from the default configuration. If you're
/// using the default configuration this will output nothing.
///
/// To show only specific options, list their names after any flags or a `--`
/// separator, for example `ghostty +show-config --docs font-family font-size`.
/// All listed options are shown unless `--changes-only` is explicitly enabled.
///
/// If you are a new user and want to see all available options with
/// documentation, run `ghostty +show-config --default --docs`.
///
/// The output is not in any specific order, but the order should be consistent
/// between runs. The output is not guaranteed to exactly match the input
/// configuration files, but it will result in the same behavior. Comments,
/// whitespace, and other formatting is not preserved from user configuration
/// files.
///
/// Flags:
///
///   * `--default`: Show the default configuration instead of loading
///     the user configuration.
///
///   * `--changes-only`: Only show the options that have been changed from
///     the default. On by default. Listing options turns it off unless
///     explicitly enabled. This has no effect if `--default` is specified.
///
///   * `--docs`: Print the documentation above each option as a comment.
///     This is very noisy but is very useful to learn about available
///     options, especially paired with `--default`.
///
///   * `--no-pager`: Disable automatic paging of output.
pub fn run(alloc: Allocator) !u8 {
    var opts: Options = .{};
    defer opts.deinit();

    {
        var iter = try args.argsIterator(alloc, global.args());
        defer iter.deinit();
        try args.parse(Options, alloc, &opts, &iter);
    }

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(global.io(), &stderr_buffer);
    const stderr = &stderr_writer.interface;

    if (!opts._diagnostics.empty()) {
        defer stderr.flush() catch {};
        for (opts._diagnostics.items()) |diag| {
            try stderr.print("Error: {f}\n", .{diag});
        }
        return 1;
    }

    var config = if (opts.default) try Config.default(alloc) else try Config.load(alloc);
    defer config.deinit();

    var pager: Pager = if (!opts.@"no-pager") .init() else .{};
    defer pager.deinit();
    var buffer: [4096]u8 = undefined;
    const writer = pager.writer(&buffer);

    runInner(alloc, &opts, &config, writer) catch |err| {
        writer.flush() catch {};
        return err;
    };
    try writer.flush();
    return 0;
}

fn runInner(
    alloc: Allocator,
    opts: *const Options,
    config: *const Config,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    // Listed options are wanted for their values, even if unchanged.
    const changes_only = opts.@"changes-only" orelse (opts._include == null);

    const configfmt: configpkg.FileFormatter = .{
        .alloc = alloc,
        .config = config,
        .include = opts._include orelse .full,
        .changed = !opts.default and changes_only,
        .docs = opts.docs,
    };
    try configfmt.format(writer);
}

fn parseTestArgs(opts: *Options, line: []const u8) !void {
    const alloc = std.testing.allocator;
    var it: std.process.Args.IteratorGeneral(.{}) = try .init(alloc, line);
    defer it.deinit();
    try args.parse(Options, alloc, opts, &it);
}

test "parseManuallyHook: help" {
    const cases = [_][]const u8{
        "font-size --help",
        "font_size -h",
        "-- --help",
        "--help",
        "-h",
    };

    for (cases) |line| {
        errdefer std.debug.print("case: '{s}'\n", .{line});

        var opts: Options = .{};
        defer opts.deinit();
        const result = parseTestArgs(&opts, line);
        try std.testing.expectError(Action.help_error, result);
    }
}

test "parseManuallyHook: valid input" {
    const testing = std.testing;
    const cases = [_][]const u8{
        "--docs font-size \" font-family\n\" font-size",
        "--docs -- font-size \" font-family\n\" font-size",
    };

    for (cases) |line| {
        errdefer std.debug.print("case: '{s}'\n", .{line});

        var opts: Options = .{ .docs = false };
        defer opts.deinit();
        try parseTestArgs(&opts, line);

        try testing.expect(opts.docs);

        const keys: []const Key = &.{ .@"font-size", .@"font-family" };
        try testing.expect(opts._include.?.eql(.initMany(keys)));

        try testing.expect(opts._diagnostics.empty());
    }
}

test "parseManuallyHook: misplaced flags are errors" {
    const testing = std.testing;
    var opts: Options = .{ .docs = false };
    defer opts.deinit();
    try parseTestArgs(&opts, "font-size --docs=true font-family --=foo");

    try testing.expect(!opts.docs);

    const keys: []const Key = &.{ .@"font-size", .@"font-family" };
    try testing.expect(opts._include.?.eql(.initMany(keys)));

    const message = "flags must come before option names";
    const diags = opts._diagnostics.items();
    try testing.expectEqual(2, diags.len);

    try testing.expectEqualStrings("docs", diags[0].key);
    try testing.expectEqualStrings(message, diags[0].message);

    try testing.expectEqualStrings("", diags[1].key);
    try testing.expectEqualStrings(message, diags[1].message);
}

test "parseManuallyHook: unknown names are errors" {
    const testing = std.testing;
    var opts: Options = .{};
    defer opts.deinit();
    try parseTestArgs(&opts, "font_size -x -- \" --docs\"");

    try testing.expect(opts._include.?.eql(.empty));

    const message = "unknown configuration option";
    const diags = opts._diagnostics.items();
    try testing.expectEqual(4, diags.len);

    try testing.expectEqualStrings("font_size", diags[0].key);
    try testing.expectEqualStrings(message, diags[0].message);

    try testing.expectEqualStrings("-x", diags[1].key);
    try testing.expectEqualStrings(message, diags[1].message);

    try testing.expectEqualStrings("--", diags[2].key);
    try testing.expectEqualStrings(message, diags[2].message);

    try testing.expectEqualStrings("--docs", diags[3].key);
    try testing.expectEqualStrings(message, diags[3].message);
}

test "parseManuallyHook: empty names are errors" {
    const testing = std.testing;
    var opts: Options = .{};
    defer opts.deinit();
    try parseTestArgs(&opts, "\" \t\r\n\"");

    try testing.expect(opts._include.?.eql(.empty));

    const diags = opts._diagnostics.items();
    try testing.expectEqual(1, diags.len);

    try testing.expectEqualStrings("", diags[0].key);
    try testing.expectEqualStrings("option name required", diags[0].message);
}

test "runInner: writes the requested options" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var config = try Config.default(alloc);
    defer config.deinit();
    config.@"font-size" = 42;

    const cases = [_]struct { []const u8, []const u8 }{
        .{ "--", "font-size = 42\n" },
        .{ "cursor-style", "cursor-style = block\n" },
        .{ "--changes-only cursor-style", "" },
        .{ "--changes-only --changes-only= cursor-style", "cursor-style = block\n" },
        .{ "--changes-only --default cursor-style", "cursor-style = block\n" },
    };

    for (cases) |case| {
        const line, const expected = case;
        errdefer std.debug.print("case: '{s}'\n", .{line});

        var opts: Options = .{};
        defer opts.deinit();
        try parseTestArgs(&opts, line);
        try testing.expect(opts._diagnostics.empty());

        var output: std.Io.Writer.Allocating = .init(alloc);
        defer output.deinit();
        try runInner(alloc, &opts, &config, &output.writer);

        try testing.expectEqualStrings(expected, output.written());
    }
}
