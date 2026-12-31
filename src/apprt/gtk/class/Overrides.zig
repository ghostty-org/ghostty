const std = @import("std");
const Allocator = std.mem.Allocator;

const glib = @import("glib");

const cli = @import("../../../cli.zig");
const configpkg = @import("../../../config.zig");

const log = std.log.scoped(.gtk_ghostty_overrides);

const Overrides = @This();
const ParseError = Allocator.Error || error{ValueRequired};

command: ?configpkg.Command,
shell_integration: ?configpkg.Config.ShellIntegration,
working_directory: ?[:0]const u8,
title: ?[:0]const u8,

/// The directory the CLI was run from, sent if the user did not request one.
/// An inherited directory should be preferred. Only `+new-split` sends and
/// reads this.
working_directory_fallback: ?[:0]const u8 = null,

pub const none: Overrides = .{
    .command = null,
    .shell_integration = null,
    .working_directory = null,
    .title = null,
};

pub fn parse(arena_alloc: Allocator, arguments_it: *glib.VariantIter) ParseError!Overrides {
    var args: std.ArrayList([:0]const u8) = .empty;

    var working_directory: ?[:0]const u8 = null;
    var working_directory_fallback: ?[:0]const u8 = null;
    var title: ?[:0]const u8 = null;
    var command: ?configpkg.Command = null;
    var parsed_shell_integration: struct {
        @"shell-integration": ?configpkg.Config.ShellIntegration = null,
    } = .{};

    const s_variant_type = glib.VariantType.new("s");
    defer s_variant_type.free();

    var e_seen: bool = false;
    var i: usize = 0;

    while (arguments_it.nextValue()) |value| : (i += 1) {
        defer value.unref();

        // just to be sure
        if (value.isOfType(s_variant_type) == 0) continue;

        var len: usize = undefined;
        const buf = value.getString(&len);
        const str = buf[0..len];

        log.debug("argument: {d} {s}", .{ i, str });

        if (e_seen) {
            const copy = arena_alloc.dupeSentinel(u8, str, 0) catch |err| {
                log.warn("unable to duplicate argument {d} {s}: {t}", .{ i, str, err });
                return err;
            };
            args.append(arena_alloc, copy) catch |err| {
                log.warn("unable to append argument {d} {s}: {t}", .{ i, str, err });
                return err;
            };
            continue;
        }

        if (std.mem.eql(u8, str, "-e")) {
            e_seen = true;
            continue;
        }

        if (std.mem.cutPrefix(u8, str, "--command=")) |v| {
            var cmd: configpkg.Command = undefined;
            cmd.parseCLI(arena_alloc, v) catch |err| {
                log.warn("unable to parse command: {t}", .{err});
                return err;
            };
            command = cmd;
            continue;
        }

        if (std.mem.cutPrefix(u8, str, "--shell-integration=")) |v| {
            cli.args.parseIntoField(
                @TypeOf(parsed_shell_integration),
                arena_alloc,
                &parsed_shell_integration,
                "shell-integration",
                std.mem.trim(u8, v, &std.ascii.whitespace),
            ) catch |err| {
                log.warn("unable to parse shell integration {s}: {t}", .{ v, err });
                continue;
            };
            continue;
        }

        if (std.mem.cutPrefix(u8, str, "--working-directory=")) |v| {
            working_directory = arena_alloc.dupeSentinel(u8, std.mem.trim(u8, v, &std.ascii.whitespace), 0) catch |err| {
                log.warn("unable to duplicate working directory: {t}", .{err});
                return err;
            };
            continue;
        }

        // Sent by the CLI when the user did not give a working directory.
        if (std.mem.cutPrefix(u8, str, "--working-directory-fallback=")) |v| {
            working_directory_fallback = arena_alloc.dupeSentinel(u8, v, 0) catch |err| {
                log.warn("unable to duplicate working directory: {t}", .{err});
                return err;
            };
            continue;
        }

        if (std.mem.cutPrefix(u8, str, "--title=")) |v| {
            title = arena_alloc.dupeSentinel(u8, std.mem.trim(u8, v, &std.ascii.whitespace), 0) catch |err| {
                log.warn("unable to duplicate title: {t}", .{err});
                return err;
            };
            continue;
        }
    }

    if (args.items.len > 0) {
        command = .{
            .direct = args.items,
        };
    }

    return .{
        .command = command,
        .shell_integration = parsed_shell_integration.@"shell-integration",
        .working_directory = working_directory,
        .title = title,
        .working_directory_fallback = working_directory_fallback,
    };
}

fn parseTestArguments(alloc: Allocator, arguments: []const [:0]const u8) !Overrides {
    const as_variant_type = glib.VariantType.new("as");
    defer as_variant_type.free();

    var builder: glib.VariantBuilder = undefined;
    builder.init(as_variant_type);
    for (arguments) |argument| builder.addValue(glib.Variant.newString(argument));

    const variant = builder.end().refSink();
    defer variant.unref();

    const it = variant.iterNew();
    defer it.free();
    return try parse(alloc, it);
}

test "gtk: overrides separate a requested directory from the fallback" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const overrides = try parseTestArguments(alloc, &.{
        "--working-directory-fallback=/srv",
        "--working-directory=/tmp",
    });
    try testing.expectEqualStrings("/tmp", overrides.working_directory.?);
    try testing.expectEqualStrings("/srv", overrides.working_directory_fallback.?);

    // `+new-tab` and `+new-window` do not read the fallback, so it must not
    // be reported as a requested directory.
    const fallback = try parseTestArguments(alloc, &.{"--working-directory-fallback=/srv"});
    try testing.expect(fallback.working_directory == null);
}
