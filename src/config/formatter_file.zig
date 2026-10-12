const std = @import("std");
const Allocator = std.mem.Allocator;
const Config = @import("Config.zig");
const Key = Config.Key;
const help_strings = @import("help_strings");
const formatter = @import("formatter.zig");

// IMPORTANT: This is in a separate file from formatter.zig because it
// puts a build-time dependency on Config.zig which brings in too much
// into libghostty-vt tests which reference some formattable types.

/// FileFormatter is a formatter implementation that outputs the
/// config in a file-like format. This uses more generous whitespace,
/// can include comments, etc.
pub const FileFormatter = struct {
    alloc: Allocator,
    config: *const Config,

    /// Only include these options in the output, or every option if null.
    include: ?std.EnumSet(Key) = null,

    /// Include comments for documentation of each key.
    docs: bool = false,

    /// Only include changed values from the default.
    changed: bool = false,

    /// Implements std.fmt so it can be used directly with std.fmt.
    pub fn format(
        self: FileFormatter,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        @setEvalBranchQuota(10_000);

        // Fast path in case no options are included.
        if (self.include) |in| if (in.count() == 0) return;

        // If we're change-tracking then we need the default config to
        // compare against.
        var default: ?Config = if (self.changed)
            Config.default(self.alloc) catch return error.WriteFailed
        else
            null;
        defer if (default) |*d| d.deinit();

        const info = @typeInfo(Config).@"struct";
        inline for (info.field_names, info.field_types) |field, field_type| {
            if (field[0] == '_') continue;

            const do_format = format: {
                const key = @field(Key, field);
                const show = if (self.include) |in| in.contains(key) else true;
                break :format show and if (default) |*d| d.changed(self.config, key) else true;
            };

            if (do_format) {
                const value = @field(self.config, field);
                const do_docs = self.docs and @hasDecl(help_strings.Config, field);
                if (do_docs) {
                    const help = @field(help_strings.Config, field);
                    var lines = std.mem.splitScalar(u8, help, '\n');
                    while (lines.next()) |line| {
                        try writer.print("# {s}\n", .{line});
                    }
                }

                formatter.formatEntry(
                    field_type,
                    field,
                    value,
                    writer,
                ) catch return error.WriteFailed;

                if (do_docs) try writer.print("\n", .{});
            }
        }
    }
};

test "format default config" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var cfg = try Config.default(alloc);
    defer cfg.deinit();

    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();

    // We just make sure this works without errors. We aren't asserting output.
    const fmt: FileFormatter = .{
        .alloc = alloc,
        .config = &cfg,
    };
    try fmt.format(&buf.writer);

    //std.log.warn("{s}", .{buf.written()});
}

test "format default config changed" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    cfg.@"font-size" = 42;

    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();

    // We just make sure this works without errors. We aren't asserting output.
    const fmt: FileFormatter = .{
        .alloc = alloc,
        .config = &cfg,
        .changed = true,
    };
    try fmt.format(&buf.writer);

    //std.log.warn("{s}", .{buf.written()});
}

test "format only included options" {
    const alloc = std.testing.allocator;
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    cfg.@"font-size" = 42;

    const include: std.EnumSet(Key) = .initMany(
        &.{ .@"font-size", .@"cursor-style" },
    );
    const fmt: FileFormatter = .{
        .alloc = alloc,
        .config = &cfg,
        .include = include,
        .changed = false,
    };
    try std.testing.expectFmt(
        "font-size = 42\ncursor-style = block\n",
        "{f}",
        .{fmt},
    );
}

test "format only changed included options" {
    const alloc = std.testing.allocator;
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    cfg.@"font-size" = 42;

    const include: std.EnumSet(Key) = .initMany(
        &.{ .@"font-size", .@"cursor-style" },
    );
    const fmt: FileFormatter = .{
        .alloc = alloc,
        .config = &cfg,
        .include = include,
        .changed = true,
    };
    try std.testing.expectFmt("font-size = 42\n", "{f}", .{fmt});
}

test "format empty include" {
    const alloc = std.testing.allocator;
    var cfg = try Config.default(alloc);
    defer cfg.deinit();

    const fmt: FileFormatter = .{
        .alloc = alloc,
        .config = &cfg,
        .include = .empty,
    };
    try std.testing.expectFmt("", "{f}", .{fmt});
}
