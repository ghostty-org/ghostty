const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Action = @import("ghostty.zig").Action;
const args = @import("args.zig");
const diagnostics = @import("diagnostics.zig");
const font = @import("../font/main.zig");
const configpkg = @import("../config.zig");
const terminal = @import("../terminal/main.zig");
const Config = configpkg.Config;
const global = @import("../global.zig");

pub const Options = struct {
    /// This is set by the CLI parser for deinit.
    _arena: ?ArenaAllocator = null,

    /// The codepoint to search for.
    cp: ?u21 = null,

    /// Search for each grapheme cluster in the string.
    string: ?[]const u8 = null,

    /// Font style to search for.
    style: font.Style = .regular,

    /// If specified, force text or emoji presentation.
    presentation: ?font.Presentation = null,

    // Enable arg parsing diagnostics so that we don't get an error if
    // there is a "normal" config setting on the cli.
    _diagnostics: diagnostics.DiagnosticList = .{},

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

/// The `show-face` command shows what font face Ghostty will use to render a
/// specific codepoint, or each grapheme cluster of a string.
///
/// Flags:
///
///   * `--cp`: Find the face for a single codepoint. The codepoint may be specified
///     in decimal (`--cp=65`), hexadecimal (`--cp=0x41`), octal (`--cp=0o101`), or
///     binary (`--cp=0b1000001`).
///
///   * `--string`: Find the face for each grapheme cluster in a string, the
///     way a terminal session would: a cluster that no font supports as a
///     whole is drawn as something else, which is shown. Grapheme clustering
///     follows the `grapheme-width-method` configuration. The string must be
///     a valid UTF-8 sequence. Control characters are not drawn.
///
///   * `--style`: Search for a specific style. Valid options are `regular`, `bold`,
///     `italic`, and `bold_italic`.
///
///   * `--presentation`: If set, force searching for a specific presentation
///     style. Valid options are `text` and `emoji`. If unset, the presentation
///     style of a codepoint will be inferred from the Unicode standard. This
///     only applies to `--cp`: with `--string`, follow a character with
///     U+FE0E for text or U+FE0F for emoji presentation instead.
pub fn run(alloc: Allocator) !u8 {
    var iter = try args.argsIterator(alloc, global.args());
    defer iter.deinit();

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(global.io(), &stdout_buffer);
    const stdout = &stdout_writer.interface;

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stdout().writer(global.io(), &stderr_buffer);
    const stderr = &stderr_writer.interface;

    const result = runArgs(
        alloc,
        &iter,
        stdout,
        stderr,
    );
    stdout.flush() catch {};
    stderr.flush() catch {};
    return result;
}

fn runArgs(
    alloc_gpa: Allocator,
    argsIter: anytype,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    // Its possible to build Ghostty without font discovery!
    if (comptime font.Discover == void) {
        try stderr.print(
            \\Ghostty was built without a font discovery mechanism. This is a compile-time
            \\option. Please review how Ghostty was built from source, contact the
            \\maintainer to enable a font discovery mechanism, and try again.
        ,
            .{},
        );
        return 1;
    }

    var opts: Options = .{};
    defer opts.deinit();

    args.parse(Options, alloc_gpa, &opts, argsIter) catch |err| switch (err) {
        error.ActionHelpRequested => return err,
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

    var arena = ArenaAllocator.init(alloc_gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    if (opts.cp == null and opts.string == null) {
        try stderr.print("You must specify a codepoint with --cp or a string with --string\n", .{});
        return 1;
    }

    const view: ?std.unicode.Utf8View = if (opts.string) |string|
        std.unicode.Utf8View.init(string) catch |err| {
            try stderr.print("Unable to parse string as unicode: {}", .{err});
            return 1;
        }
    else
        null;

    var config = Config.load(alloc) catch |err| {
        try stderr.print("Unable to load config: {}", .{err});
        return 1;
    };
    defer config.deinit();

    // Print out any diagnostics generated from parsing the config, unless
    // the diagnostic might have been generated because it's actually an
    // action-specific argument.
    if (!config._diagnostics.empty()) {
        outer: for (config._diagnostics.items()) |diagnostic| {
            inner: inline for (@typeInfo(Options).@"struct".field_names) |field| {
                if (field[0] == '_') continue :inner;
                if (std.mem.eql(u8, field, diagnostic.key) and (diagnostic.location == .none or diagnostic.location == .cli)) continue :outer;
            }
            try stderr.print("config error: {f}\n", .{diagnostic});
        }
    }

    var font_grid_set = font.SharedGridSet.init(alloc) catch |err| {
        try stderr.print("Unable to initialize font grid set: {}", .{err});
        return 1;
    };
    errdefer font_grid_set.deinit();

    const font_size: font.face.DesiredSize = .{
        .points = config.@"font-size",
        .xdpi = 96,
        .ydpi = 96,
    };

    var font_config = font.SharedGridSet.DerivedConfig.init(alloc, config) catch |err| {
        try stderr.print("Unable to initialize font config: {}", .{err});
        return 1;
    };

    const font_grid_key, const font_grid = font_grid_set.ref(
        &font_config,
        font_size,
    ) catch |err| {
        try stderr.print("Unable to get font grid: {}", .{err});
        return 1;
    };
    defer font_grid_set.deref(font_grid_key);

    if (opts.cp) |cp| {
        if (try lookup(alloc, stdout, stderr, font_grid, opts.style, opts.presentation, cp)) |rc| return rc;
    }
    if (view) |v| {
        if (try lookupString(alloc, stdout, stderr, font_grid, &config, opts.style, v)) |rc| return rc;
    }

    return 0;
}

/// Look up each grapheme cluster of a string. The string is written to a
/// terminal so that it is clustered just as it would be in a terminal
/// session, and each cell's font is chosen just as the renderer does.
fn lookupString(
    alloc: std.mem.Allocator,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    font_grid: *font.SharedGrid,
    config: *const Config,
    style: font.Style,
    view: std.unicode.Utf8View,
) !?u8 {
    // Control characters are not drawn, so leave them out. Every other
    // codepoint takes at most two cells, so one row this wide never wraps.
    var cps: std.ArrayList(u21) = .empty;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7F and cp < 0xA0)) continue;
        try cps.append(alloc, cp);
    }
    if (cps.items.len == 0) return null;
    const cols = std.math.cast(terminal.size.CellCountInt, cps.items.len * 2) orelse {
        try stderr.print("The string is too long.\n", .{});
        return 1;
    };

    var t = try terminal.Terminal.init(global.io(), alloc, .{
        .cols = cols,
        .rows = 1,
        .default_modes = .{
            .grapheme_cluster = switch (config.@"grapheme-width-method") {
                .unicode => true,
                .legacy => false,
            },
        },
    });
    defer t.deinit(alloc);
    for (cps.items) |cp| try t.print(cp);

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    const cell_style: terminal.Style = .{ .flags = .{
        .bold = style == .bold or style == .bold_italic,
        .italic = style == .italic or style == .bold_italic,
    } };

    const cells = state.row_data.get(0).cells.slice();
    const raws = cells.items(.raw);
    const graphemes = cells.items(.grapheme);
    for (raws, graphemes) |*cell, grapheme| {
        switch (cell.wide) {
            .narrow, .wide => {},
            .spacer_head, .spacer_tail => continue,
        }
        if (cell.isEmpty()) continue;

        // The codepoints, then the cluster itself: U+1112 U+1161 « 한 »
        var label_buf: [256]u8 = undefined;
        var label: std.Io.Writer = .fixed(&label_buf);
        label.print("U+{X:0>2}", .{cell.codepoint()}) catch {};
        if (cell.hasGrapheme()) for (grapheme) |cp| {
            label.print(" U+{X:0>2}", .{cp}) catch {};
        };
        label.print(" « {u}", .{cell.codepoint()}) catch {};
        if (cell.hasGrapheme()) for (grapheme) |cp| {
            label.print("{u}", .{cp}) catch {};
        };
        label.writeAll(" »") catch {};

        const found = try font.shape.cellFont(
            font_grid,
            alloc,
            cell,
            if (cell.hasGrapheme()) grapheme else &.{},
            cell_style,
        );
        if (try printFace(
            stdout,
            stderr,
            font_grid,
            label.buffered(),
            found.idx,
            if (found.fallback) |cp| @intCast(cp) else null,
        )) |rc| return rc;
    }

    return null;
}

fn lookup(
    alloc: std.mem.Allocator,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    font_grid: *font.SharedGrid,
    style: font.Style,
    presentation: ?font.Presentation,
    cp: u21,
) !?u8 {
    var label_buf: [32]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "U+{0X:0>2} « {0u} »", .{cp}) catch unreachable;

    const idx = font_grid.resolver.getIndex(alloc, cp, style, presentation) orelse {
        try stdout.print("{s} not found.\n", .{label});
        return null;
    };

    return try printFace(stdout, stderr, font_grid, label, idx, null);
}

/// Print the face that draws `label`. If `instead` is set, that codepoint
/// is drawn in place of what `label` names.
fn printFace(
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    font_grid: *font.SharedGrid,
    label: []const u8,
    idx: font.Collection.Index,
    instead: ?u21,
) !?u8 {
    const face = font_grid.resolver.collection.getFace(idx) catch |err| switch (err) {
        error.SpecialHasNoFace => {
            try stdout.print("{s} is handled by Ghostty's internal sprites.\n", .{label});
            return null;
        },
        else => {
            try stderr.print("Unable to get face: {}", .{err});
            return 1;
        },
    };

    var buf: [1024]u8 = undefined;
    const name = face.name(&buf) catch |err| {
        try stderr.print("Unable to get name of face: {}", .{err});
        return 1;
    };

    if (instead) |cp| {
        try stdout.print("{s} is drawn as U+{1X:0>2} « {1u} » from face “{2s}”.\n", .{ label, cp, name });
    } else {
        try stdout.print("{s} found in face “{s}”.\n", .{ label, name });
    }

    return null;
}
