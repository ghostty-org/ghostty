//! Zig bindings for GTK, libadwaita and the libraries under them, generated
//! at build time by zig-gobject's `translate-gir` from GIR files.
//!
//! In a Git checkout the GIR files come from the system: the directories in
//! `GIR_PATH` if it is set, or else where `g-ir-scanner` looks (see
//! `searchPath`). The Nix development shell and package set `GIR_PATH`.
//!
//! zig-gobject corrects mistakes in some GIR files with XSLT stylesheets.
//! We apply them with `xsltproc` before `translate-gir` runs, rather than
//! leaving `translate-gir` to, so that the corrected files are what goes
//! into the source tarball.
//!
//! `zig build dist` puts those corrected GIR files into the source tarball,
//! and a build from the tarball uses them instead of the system's. Every
//! build of one tarball therefore generates the same bindings wherever it is
//! built, and needs neither the GIR files (usually in a `-devel` package)
//! nor `xsltproc`.
const GObjectBindings = @This();

const std = @import("std");
const DistResource = @import("GhosttyDist.zig").Resource;

/// The generated source tree, which holds `src/<module>/<module>.zig` for
/// every module below.
bindings: std.Build.LazyPath,

/// The GIR files, one dist resource each, for `GhosttyDist` to put into the
/// source tarball.
gir_resources: []const DistResource,

/// Every GIR namespace the bindings are generated from: the ones Ghostty
/// uses and everything they include. Everything else is derived from this
/// table -- the GIR files read (and put into the source tarball), the
/// namespaces `translate-gir` is asked for, the modules made from its output
/// and the imports Ghostty's code gets.
///
/// A namespace missing here that one of these includes is an error naming
/// it: `translate-gir` cannot find its GIR file, or a generated module
/// imports a module that does not exist.
const namespaces = [_]Namespace{
    .{ .name = "Adw", .version = "1", .libraries = &.{"libadwaita-1"}, .import_as = "adw" },
    .{ .name = "GLib", .version = "2.0", .libraries = &.{"glib-2.0"}, .import_as = "glib" },
    .{ .name = "GLibUnix", .version = "2.0", .libraries = &.{"glib-2.0"}, .import_as = "glibunix" },
    .{ .name = "GModule", .version = "2.0", .libraries = &.{"gmodule-2.0"} },
    .{ .name = "GObject", .version = "2.0", .libraries = &.{"gobject-2.0"}, .import_as = "gobject" },
    .{ .name = "Gdk", .version = "4.0", .libraries = &.{"gtk4"}, .import_as = "gdk" },
    .{ .name = "GdkPixbuf", .version = "2.0", .libraries = &.{"gdk-pixbuf-2.0"} },
    .{ .name = "Gio", .version = "2.0", .libraries = &.{"gio-2.0"}, .import_as = "gio" },
    .{ .name = "Graphene", .version = "1.0", .libraries = &.{"graphene-gobject-1.0"}, .import_as = "graphene" },
    .{ .name = "Gsk", .version = "4.0", .libraries = &.{"gtk4"}, .import_as = "gsk" },
    .{ .name = "Gtk", .version = "4.0", .libraries = &.{"gtk4"}, .import_as = "gtk" },
    .{ .name = "HarfBuzz", .version = "0.0", .libraries = &.{ "harfbuzz", "harfbuzz-gobject" } },
    .{ .name = "Pango", .version = "1.0", .libraries = &.{"pango"} },
    .{ .name = "PangoCairo", .version = "1.0", .libraries = &.{"pangocairo"} },
    .{ .name = "cairo", .version = "1.0", .libraries = &.{"cairo-gobject"} },
    .{ .name = "freetype2", .version = "2.0", .libraries = &.{} },
    .{
        .name = "GdkWayland",
        .version = "4.0",
        .libraries = &.{"gtk4-wayland"},
        .import_as = "gdk_wayland",
        .windowing = .wayland,
    },
    .{
        .name = "GdkX11",
        .version = "4.0",
        .libraries = &.{"gtk4-x11"},
        .import_as = "gdk_x11",
        .windowing = .x11,
        .includes = &.{"xlib"},
    },
    .{ .name = "xlib", .version = "2.0", .libraries = &.{"x11"}, .import_as = "xlib", .windowing = .x11 },
};

const Namespace = struct {
    /// The namespace's name and version, as in its GIR file's name.
    name: []const u8,
    version: []const u8,

    /// The pkg-config packages its module links.
    libraries: []const []const u8,

    /// The name Ghostty's code imports its module by, if it does.
    import_as: ?[]const u8 = null,

    /// The windowing system it belongs to, if it does. Its module is then
    /// imported only by a build with that windowing system, and by the
    /// namespaces naming it in `includes`: a module in a compilation's
    /// import graph links its libraries whether or not any of its code is
    /// used.
    windowing: ?Windowing = null,

    /// The windowing namespaces, by `name`, that this one includes.
    /// Namespaces without a windowing system need not be listed: every
    /// module imports all of those.
    includes: []const []const u8 = &.{},

    /// The argument naming it to `translate-gir`, such as `Gtk-4.0`.
    fn qualified(self: Namespace, b: *std.Build) []const u8 {
        return b.fmt("{s}-{s}", .{ self.name, self.version });
    }

    fn girFile(self: Namespace, b: *std.Build) []const u8 {
        return b.fmt("{s}.gir", .{self.qualified(b)});
    }

    /// The name `translate-gir` gives its module: the name in lower case
    /// and the major version, such as `gtk4` or `gdkx114`.
    fn moduleName(self: Namespace, b: *std.Build) []const u8 {
        const major_end = std.mem.findScalar(u8, self.version, '.') orelse self.version.len;
        const lower = std.ascii.allocLowerString(b.allocator, self.name) catch @panic("OOM");
        return b.fmt("{s}{s}", .{ lower, self.version[0..major_end] });
    }
};

pub const Windowing = enum { x11, wayland };

/// Where the GIR files go in the source tarball.
const dist_dir = "src/apprt/gtk/gir";

/// The index in `namespaces` of the namespace named `name`.
fn find(name: []const u8) usize {
    for (namespaces, 0..) |ns, i| {
        if (std.mem.eql(u8, ns.name, name)) return i;
    }
    std.debug.panic("no GIR namespace named {s}", .{name});
}

/// Memoized result of `init`, keyed on the `*std.Build`, so that every
/// artifact linking GTK shares one run of `translate-gir`.
var memo: std.AutoHashMapUnmanaged(*std.Build, GObjectBindings) = .empty;

/// Returns the generated bindings, or null if zig-gobject has not been
/// fetched yet (the build runner fetches it and configures again).
pub fn init(b: *std.Build) ?GObjectBindings {
    if (memo.get(b)) |cached| return cached;

    const codegen_dep = b.lazyDependency("gobject_codegen", .{
        // Built for the machine running the build, and optimized: it reads
        // about 27 MB of XML on every clean build.
        .target = b.graph.host,
        .optimize = .ReleaseFast,
    }) orelse return null;

    // The files from the system, for a Git checkout and for `zig build
    // dist`, which is run from one.
    const system = systemGirFiles(b, codegen_dep);

    var resources: std.ArrayList(DistResource) = .empty;
    for (namespaces, system.files) |ns, file| resources.append(b.allocator, .{
        .dist = b.pathJoin(&.{ dist_dir, ns.girFile(b) }),
        .generated = file,
    }) catch @panic("OOM");

    // A source tarball has every file or none: they all go in together.
    const gir_dir: std.Build.LazyPath = if (resources.items[0].exists(b))
        b.path(dist_dir)
    else
        system.dir;

    const translate_gir = b.addRunArtifact(codegen_dep.artifact("translate-gir"));
    const bindings = translate_gir.addPrefixedOutputDirectoryArg("--output-dir=", "gobject-bindings");
    // No --gir-fixes-dir: the files have been corrected already.
    translate_gir.addPrefixedDirectoryArg("--gir-dir=", gir_dir);
    translate_gir.addPrefixedDirectoryArg("--bindings-dir=", codegen_dep.path("binding-overrides"));
    translate_gir.addPrefixedDirectoryArg("--extensions-dir=", codegen_dep.path("extensions"));
    // Every namespace rather than only the ones Ghostty uses, though
    // translate-gir would follow their includes to the rest: a namespace
    // missing from the table is then an error naming it.
    for (namespaces) |ns| translate_gir.addArg(ns.qualified(b));
    translate_gir.expectExitCode(0);

    const result: GObjectBindings = .{
        .bindings = bindings,
        .gir_resources = resources.items,
    };
    memo.put(b.allocator, b, result) catch @panic("OOM");
    return result;
}

const SystemGirFiles = struct {
    /// A directory holding the GIR files of all of `namespaces`.
    dir: std.Build.LazyPath,
    /// The GIR file of each of `namespaces`, corrected, in the same order.
    files: [namespaces.len]std.Build.LazyPath,
};

/// Copies the GIR files of `namespaces` out of the system's GIR directories into one
/// directory, applying zig-gobject's corrections on the way. A file that
/// cannot be found fails the build when the bindings are needed, not while
/// configuring, so that a build that does not need them is not stopped by
/// their absence.
fn systemGirFiles(b: *std.Build, codegen_dep: *std.Build.Dependency) SystemGirFiles {
    const io = b.graph.io;

    // This reads the environment and the file system, neither of which
    // Zig's configure cache keys on; without this a change to either would
    // be answered with a stale configuration.
    b.graph.poisonCache();

    const search = searchPath(b);

    const wf = b.addWriteFiles();
    var result: SystemGirFiles = .{ .dir = wf.getDirectory(), .files = undefined };
    var missing: std.ArrayList(u8) = .empty;
    for (namespaces, &result.files) |ns, *file| {
        const name = ns.girFile(b);
        const found: ?[]const u8 = for (search) |dir| {
            const candidate = b.pathJoin(&.{ dir, name });
            std.Io.Dir.cwd().access(io, candidate, .{}) catch continue;
            break candidate;
        } else null;

        if (found) |path| {
            const source: std.Build.LazyPath = .{ .cwd_relative = path };
            file.* = wf.addCopyFile(correct(b, codegen_dep, name, source), name);
        } else {
            missing.print(b.allocator, " {s}", .{name}) catch @panic("OOM");
            file.* = wf.getDirectory().path(b, name);
        }
    }

    if (missing.items.len > 0) {
        const fail = b.addFail(b.fmt(
            "GIR files not found:{s}. They are installed with the development " ++
                "packages of GTK 4, libadwaita and the libraries under them. Searched: {s}. " ++
                "Set GIR_PATH to the directories holding them, separated by ':'.",
            .{ missing.items, std.mem.join(b.allocator, ":", search) catch @panic("OOM") },
        ));
        wf.step.dependOn(&fail.step);
    }

    return result;
}

/// Returns `source`, the GIR file `name`, with zig-gobject's correction for
/// it applied, or `source` itself if there is none. This is exactly what
/// `translate-gir` would do given `--gir-fixes-dir`.
fn correct(
    b: *std.Build,
    codegen_dep: *std.Build.Dependency,
    name: []const u8,
    source: std.Build.LazyPath,
) std.Build.LazyPath {
    const stem = name[0 .. name.len - std.fs.path.extension(name).len];
    const fix = b.fmt("gir-fixes/{s}.xslt", .{stem});
    codegen_dep.builder.root.access(b.graph.io, fix, .{}) catch return source;

    const xsltproc = b.addSystemCommand(&.{"xsltproc"});
    xsltproc.setName(b.fmt("xsltproc {s}", .{name}));
    xsltproc.addFileArg(codegen_dep.path(fix));
    xsltproc.addFileArg(source);
    xsltproc.expectExitCode(0);
    return xsltproc.captureStdOut(.{ .basename = name });
}

/// The directories to look for GIR files in, most preferred first: those
/// in `GIR_PATH` if it is set, and otherwise those `g-ir-scanner` searches.
fn searchPath(b: *std.Build) []const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    const env = &b.graph.environ_map;

    if (env.get("GIR_PATH")) |gir_path| {
        appendList(b, &dirs, gir_path, null);
        return dirs.items;
    }

    if (env.get("GI_GIR_PATH")) |gi_gir_path| appendList(b, &dirs, gi_gir_path, null);
    if (env.get("XDG_DATA_DIRS")) |data_dirs| appendList(b, &dirs, data_dirs, "gir-1.0");
    for ([_][]const u8{
        "/usr/local/share/gir-1.0",
        "/usr/share/gir-1.0",
        "/usr/lib64/gir-1.0",
        "/usr/lib/gir-1.0",
    }) |dir| dirs.append(b.allocator, dir) catch @panic("OOM");

    // Debian and its derivatives put the GIR files of architecture-specific
    // libraries -- GLib's among them -- under the multiarch directory, such
    // as /usr/lib/x86_64-linux-gnu/gir-1.0.
    multiarch: {
        const io = b.graph.io;
        var lib = std.Io.Dir.cwd().openDir(io, "/usr/lib", .{ .iterate = true }) catch break :multiarch;
        defer lib.close(io);
        var it = lib.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory or std.mem.count(u8, entry.name, "-") < 2) continue;
            dirs.append(b.allocator, b.pathJoin(&.{ "/usr/lib", entry.name, "gir-1.0" })) catch @panic("OOM");
        }
    }

    return dirs.items;
}

/// Appends each directory in the `:`-separated `list`, with `sub` joined to
/// it if given.
fn appendList(
    b: *std.Build,
    dirs: *std.ArrayList([]const u8),
    list: []const u8,
    sub: ?[]const u8,
) void {
    var it = std.mem.tokenizeScalar(u8, list, ':');
    while (it.next()) |dir| dirs.append(
        b.allocator,
        if (sub) |s| b.pathJoin(&.{ dir, s }) else dir,
    ) catch @panic("OOM");
}

/// The binding modules, built for one target.
pub const Modules = struct {
    /// The module of each of `namespaces`, in the same order.
    modules: [namespaces.len]*std.Build.Module,

    /// The windowing systems a build includes.
    pub const Enabled = std.enums.EnumFieldStruct(Windowing, bool, false);

    /// Adds to `module` the imports Ghostty's code uses, by their
    /// `import_as` names, leaving out the windowing systems not `enabled`.
    pub fn addImports(self: Modules, module: *std.Build.Module, enabled: Enabled) void {
        for (namespaces, self.modules) |ns, m| {
            const name = ns.import_as orelse continue;
            if (ns.windowing) |w| switch (w) {
                inline else => |tag| if (!@field(enabled, @tagName(tag))) continue,
            };
            module.addImport(name, m);
        }
    }

    /// The module Ghostty's code imports as `import_as`.
    pub fn get(self: Modules, import_as: []const u8) *std.Build.Module {
        for (namespaces, self.modules) |ns, m| {
            if (std.mem.eql(u8, ns.import_as orelse continue, import_as)) return m;
        }
        std.debug.panic("no GObject binding module imported as {s}", .{import_as});
    }
};

/// Creates the binding modules for `target` and `optimize`.
///
/// `translate-gir` also writes a `build.zig` that wires these together, but
/// a package's dependencies have to be known before the build graph runs,
/// and this one is made by it. So the modules are made here instead. Each
/// one imports every other except the windowing modules, a superset of what
/// the generated `build.zig` wires that saves keeping its graph here too.
pub fn createModules(
    self: GObjectBindings,
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) Modules {
    // Every artifact linking GTK asks for these, and two sets for one
    // target must not meet in a compilation: a file may be the root of only
    // one module.
    for (module_sets.items) |set| {
        if (set.b == b and set.optimize == optimize and set.query.eql(target.query))
            return set.modules;
    }
    const modules_ = self.createModulesUncached(b, target, optimize);
    module_sets.append(b.allocator, .{
        .b = b,
        .query = target.query,
        .optimize = optimize,
        .modules = modules_,
    }) catch @panic("OOM");
    return modules_;
}

/// Memoized result of `createModules`.
var module_sets: std.ArrayList(struct {
    b: *std.Build,
    query: std.Target.Query,
    optimize: std.builtin.OptimizeMode,
    modules: Modules,
}) = .empty;

fn createModulesUncached(
    self: GObjectBindings,
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) Modules {
    const compat = b.createModule(.{
        .root_source_file = self.bindings.path(b, "src/compat/compat.zig"),
        .target = target,
        .optimize = optimize,
    });

    var result: Modules = .{ .modules = undefined };
    for (namespaces, &result.modules) |ns, *m| {
        const name = ns.moduleName(b);
        m.* = b.createModule(.{
            .root_source_file = self.bindings.path(b, b.fmt("src/{s}/{s}.zig", .{ name, name })),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        for (ns.libraries) |library| m.*.linkSystemLibrary(library, .{ .use_pkg_config = .yes });
        m.*.addImport("compat", compat);
    }

    for (namespaces, result.modules, 0..) |ns, m, i| {
        for (namespaces, result.modules, 0..) |other, other_m, j| {
            if (other.windowing != null and i != j) continue;
            m.addImport(other.moduleName(b), other_m);
        }
        for (ns.includes) |name| {
            const j = find(name);
            m.addImport(namespaces[j].moduleName(b), result.modules[j]);
        }
    }
    return result;
}
