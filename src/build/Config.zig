/// Build configuration. This is the configuration that is populated
/// during `zig build` to control the rest of the build process.
const Config = @This();

const std = @import("std");
const builtin = @import("builtin");

const ApprtRuntime = @import("../apprt/runtime.zig").Runtime;
const FontBackend = @import("../font/backend.zig").Backend;
const RendererBackend = @import("../renderer/backend.zig").Backend;
const TerminalBuildOptions = @import("../terminal/build_options.zig").Options;
const XCFrameworkTarget = @import("xcframework.zig").Target;
const WasmTarget = @import("../os/wasm/target.zig").Target;
const expandPath = @import("../os/path.zig").expand;

const gtk = @import("gtk.zig");
const GitVersion = @import("GitVersion.zig");

/// Standard build configuration options.
optimize: std.lang.Optimize,
target: std.Build.ResolvedTarget,
xcframework_target: XCFrameworkTarget = .universal,
wasm_target: WasmTarget,

/// Comptime interfaces
app_runtime: ApprtRuntime = .none,
renderer: RendererBackend = .opengl,
font_backend: FontBackend = .freetype,

/// Feature flags
x11: bool = false,
wayland: bool = false,
sentry: bool = true,
simd: bool = true,
i18n: bool = true,
wasm_shared: bool = true,

/// Ghostty exe properties
exe_entrypoint: ExeEntrypoint = .ghostty,
version: std.SemanticVersion = .{ .major = 0, .minor = 0, .patch = 0 },
lib_version: std.SemanticVersion = .{ .major = 0, .minor = 0, .patch = 0 },

/// The absolute path the Ghostty executable is installed at, for the Linux
/// desktop, D-Bus and systemd files that launch it. Null means they name
/// the executable alone.
installed_exe_path: ?[]const u8 = null,

/// Binary properties
pie: bool = false,
strip: bool = false,
/// Whether to strip debug info and symbols from libghostty-vt. Both
/// this and `strip` come from the `-Dstrip` option, but their defaults
/// differ, so they are stored separately.
strip_lib_vt: bool = false,
patchelf: ?PatchElf = null,

/// Artifacts
flatpak: bool = false,
snap: bool = false,
emit_bench: bool = false,
emit_docs: bool = false,
emit_exe: bool = false,
emit_helpgen: bool = false,
emit_lib_vt: bool = false,
emit_macos_app: bool = false,
emit_terminfo: bool = false,
emit_termcap: bool = false,
emit_test_exe: bool = false,
emit_themes: bool = false,
emit_xcframework: bool = false,
emit_webdata: bool = false,
emit_unicode_table_gen: bool = false,

/// Feature gates for libghostty-vt artifacts (-Dvt-features). The full
/// Ghostty application ignores this and always enables everything.
vt_features: TerminalBuildOptions.Features = .{},

/// True when Ghostty is being built as a dependency of another project
/// rather than as the root project.
is_dep: bool = false,

/// Environmental properties
env: *const std.process.Environ.Map,

/// The native Windows executable embeds libghostty-vt directly.
pub fn win32App(self: *const Config) bool {
    return self.target.result.os.tag == .windows and self.app_runtime == .none and self.emit_exe;
}

/// libghostty-vt releases are tagged `vt-X.Y.Z`. App releases are `vX.Y.Z`.
const lib_tag_prefix = "vt-";

/// The versions that `init` starts from. A version file, when present,
/// replaces its constant.
pub const Versions = struct {
    /// From build.zig.zon.
    app: []const u8,

    /// The VERSION file in an app source tarball.
    app_file: ?[]const u8 = null,

    /// The `lib_version` constant in build.zig.
    lib: []const u8,

    /// The LIB_VERSION file in a libghostty-vt source tarball.
    lib_file: ?[]const u8 = null,
};

pub fn init(b: *std.Build, versions: Versions) !Config {
    // Setup our standard Zig target and optimize options, i.e.
    // `-Doptimize` and `-Dtarget`.
    const optimize = b.standardOptimizeOption(.{});

    // Default dependency builds to libghostty-vt-only mode. Consumers can
    // still explicitly disable this to request the full Ghostty build.
    const is_dep = b.dep_prefix.len > 0;
    const emit_lib_vt = b.option(
        bool,
        "emit-lib-vt",
        "Build and install libghostty-vt only. Disables the xcframework, " ++
            "macOS app, and docs by default. Without this, libghostty-vt " ++
            "is not installed unless Ghostty is a dependency.",
    ) orelse (is_dep or
        // A libghostty-vt source tarball has LIB_VERSION but no VERSION.
        (versions.lib_file != null and versions.app_file == null));
    const emit_exe = b.option(
        bool,
        "emit-exe",
        "Build and install main executables with 'build'",
    ) orelse !emit_lib_vt;
    const target = target: {
        var result = b.standardTargetOptions(.{});

        // If we're building for macOS and we're on macOS, we need to
        // use a generic target to workaround compilation issues.
        if (result.result.os.tag == .macos and
            builtin.target.os.tag.isDarwin())
        {
            result = genericMacOSTarget(
                b,
                result.query.cpu_arch,
                result.query.os_version_min,
            );
        }

        // Build the standalone Win32 app with Zig's bundled GNU toolchain.
        // For libraries default to the MSVC ABI so that produced COFF
        // objects (including compiler_rt) are compatible with the MSVC
        // linker. Zig defaults to the GNU ABI which produces objects
        // with invalid COMDAT sections that MSVC rejects (LNK1143).
        // Only override when no explicit ABI was requested.
        if (result.result.os.tag == .windows and
            result.query.abi == null)
        {
            var query = result.query;
            query.abi = if (emit_exe and !emit_lib_vt) .gnu else .msvc;
            result = b.resolveTargetQuery(query);
        }

        // On wasm, default to enabling the simd128 feature. Every
        // browser engine has supported it since 2023 or earlier
        // (Chrome 91, Firefox 89, Safari 16.4) and it is a large
        // performance win for the terminal hot paths (50%+ on
        // print-heavy VT streams). Only apply when no explicit CPU
        // was requested; targets for exotic non-browser runtimes
        // can opt out with `-Dcpu=generic`.
        if (result.result.cpu.arch.isWasm() and
            result.query.cpu_model == .determined_by_arch_os and
            result.query.cpu_features_add.isEmpty() and
            result.query.cpu_features_sub.isEmpty())
        {
            var query = result.query;
            query.cpu_features_add.addFeature(
                @backingInt(std.Target.wasm.Feature.simd128),
            );
            result = b.resolveTargetQuery(query);
        }

        // The full Ghostty build no longer supports iOS; Fail early
        // with a clear message rather than partway through the build.
        if (result.result.os.tag == .ios and !emit_lib_vt) {
            std.log.err(
                "iOS is not a supported target for the full Ghostty build; " ++
                    "only libghostty-vt supports iOS (-Demit-lib-vt)",
                .{},
            );
            return error.UnsupportedTarget;
        }

        // If we have no minimum OS version, we set the default based on
        // our tag. Not all tags have a minimum so this may be null.
        if (result.query.os_version_min == null) {
            result.query.os_version_min = if (emit_lib_vt)
                osVersionMinLibVt(result.result.os.tag)
            else
                osVersionMin(result.result.os.tag);
        }

        break :target result;
    };

    // This is set to true when we're building a system package. For now
    // this is trivially detected using the "system_package_mode" bool
    // but we may want to make this more sophisticated in the future.
    const system_package = b.graph.system_package_mode;

    // This specifies our target wasm runtime. For now only one semi-usable
    // one exists so this is hardcoded.
    const wasm_target: WasmTarget = .browser;

    // Determine whether GTK supports X11 and Wayland. This is always safe
    // to run even on non-Linux platforms because any failures result in
    // defaults.
    const gtk_targets = gtk.targets(b);

    // Grab the environment from build state
    const env = &b.graph.environ_map;

    // We use env vars throughout the build so we grab them immediately here.
    var config: Config = .{
        .optimize = optimize,
        .target = target,
        .wasm_target = wasm_target,
        .is_dep = is_dep,
        .env = env,
    };

    //---------------------------------------------------------------
    // Target-specific properties
    config.xcframework_target = b.option(
        XCFrameworkTarget,
        "xcframework-target",
        "The target for the xcframework.",
    ) orelse .universal;

    //---------------------------------------------------------------
    // Comptime Interfaces
    config.font_backend = b.option(
        FontBackend,
        "font-backend",
        "The font backend to use for discovery and rasterization.",
    ) orelse FontBackend.default(target.result, wasm_target);

    config.app_runtime = b.option(
        ApprtRuntime,
        "app-runtime",
        "The app runtime to use. Not all values supported on all platforms.",
    ) orelse ApprtRuntime.default(target.result);

    config.renderer = b.option(
        RendererBackend,
        "renderer",
        "The app runtime to use. Not all values supported on all platforms.",
    ) orelse RendererBackend.default(target.result, wasm_target);

    //---------------------------------------------------------------
    // Feature Flags

    config.flatpak = b.option(
        bool,
        "flatpak",
        "Build for Flatpak (integrates with Flatpak APIs). Only has an effect targeting Linux.",
    ) orelse false;

    config.snap = b.option(
        bool,
        "snap",
        "Build for Snap (do specific Snap operations). Only has an effect targeting Linux.",
    ) orelse false;

    config.sentry = b.option(
        bool,
        "sentry",
        "Build with Sentry crash reporting. Default for macOS is true, false for any other system.",
    ) orelse sentry: {
        switch (target.result.os.tag) {
            .macos, .ios => break :sentry true,

            // Note its false for linux because the crash reports on Linux
            // don't have much useful information.
            else => break :sentry false,
        }
    };

    config.simd = b.option(
        bool,
        "simd",
        "Build with SIMD-accelerated code paths. Results in significant performance improvements.",
    ) orelse simd: {
        // We can't build our SIMD dependencies for Wasm or freestanding
        // targets. Note that we may still use SIMD features in the Wasm-builds.
        if (target.result.cpu.arch.isWasm() or
            target.result.os.tag == .freestanding) break :simd false;

        break :simd true;
    };

    config.wayland = b.option(
        bool,
        "gtk-wayland",
        "Enables linking against Wayland libraries when using the GTK rendering backend.",
    ) orelse gtk_targets.wayland;

    config.x11 = b.option(
        bool,
        "gtk-x11",
        "Enables linking against X11 libraries when using the GTK rendering backend.",
    ) orelse gtk_targets.x11;

    config.i18n = b.option(
        bool,
        "i18n",
        "Enables gettext-based internationalization. Enabled by default only for macOS, and other Unix-like systems like Linux and FreeBSD when using glibc.",
    ) orelse switch (target.result.os.tag) {
        .macos, .ios => true,
        .linux, .freebsd => target.result.isGnuLibC(),
        else => false,
    };

    //---------------------------------------------------------------
    // Ghostty Exe Properties

    const version_string = b.option(
        []const u8,
        "version-string",
        "A specific version string to use for the build. " ++
            "If not specified, git will be used. This must be a semantic version.",
    );

    config.version = if (version_string) |v|
        // If an explicit version is given, we always use it.
        try std.SemanticVersion.parse(v)
    else version: {
        const app_version = try std.SemanticVersion.parse(versions.app_file orelse versions.app);

        // Is ghostty a dependency? If so, skip git detection.
        if (is_dep) break :version .{
            .major = app_version.major,
            .minor = app_version.minor,
            .patch = app_version.patch,
        };

        // If no explicit version is given, we try to detect it from git.
        const vsn = GitVersion.detect(b) catch |err| switch (err) {
            // If Git isn't available we just make an unknown dev version.
            error.GitNotFound,
            error.GitNotRepository,
            => break :version .{
                .major = app_version.major,
                .minor = app_version.minor,
                .patch = app_version.patch,
                .pre = "dev",
                .build = "0000000",
            },

            else => return err,
        };
        for (vsn.tags) |tag| {
            // libghostty-vt release tags are checked by libVersion.
            if (std.mem.startsWith(u8, tag, lib_tag_prefix)) continue;

            // Tip releases behave just like any other pre-release so we skip.
            if (std.mem.eql(u8, tag, "tip")) continue;

            const expected = b.fmt("v{d}.{d}.{d}", .{
                app_version.major,
                app_version.minor,
                app_version.patch,
            });

            if (!std.mem.eql(u8, tag, expected)) {
                @panic("tagged releases must be in vX.Y.Z format matching build.zig");
            }

            break :version .{
                .major = app_version.major,
                .minor = app_version.minor,
                .patch = app_version.patch,
            };
        }

        break :version .{
            .major = app_version.major,
            .minor = app_version.minor,
            .patch = app_version.patch,
            .pre = vsn.branch,
            .build = vsn.short_hash,
        };
    };

    // libghostty-vt properties

    const lib_version_string = b.option(
        []const u8,
        "lib-version-string",
        "A specific version string to use for the build of libghostty-vt. " ++
            "If not specified, the LIB_VERSION file or git will be used. " ++
            "This must be a semantic version.",
    );

    config.lib_version = if (lib_version_string) |v|
        try std.SemanticVersion.parse(v)
    else
        try libVersion(b, versions, is_dep);

    // The install prefix is only known once the build runs, too late to
    // write it into the files that launch Ghostty, so a build installing
    // anywhere systemd doesn't search has to say where the executable goes.
    config.installed_exe_path = b.option(
        []const u8,
        "installed-exe-path",
        "Absolute path the ghostty executable will be installed at, written " ++
            "into the Linux desktop, D-Bus and systemd files. If not specified, " ++
            "they name the executable alone, which systemd only finds in " ++
            "/usr/bin or /usr/local/bin.",
    );
    if (config.installed_exe_path) |exe_path| {
        if (!std.fs.path.isAbsolute(exe_path)) {
            std.log.err(
                "-Dinstalled-exe-path must be an absolute path, got '{s}'",
                .{exe_path},
            );
            return error.InvalidInstalledExePath;
        }
    }

    //---------------------------------------------------------------
    // Binary Properties

    // On NixOS, the built binary from `zig build` needs to patch the interp
    // and rpath into the built binary for it to be portable across the NixOS
    // system it was built for. We default this to true if we can detect we're
    // in a Nix shell.
    //
    // Note that this option is only available on Linux and if building
    // natively.
    //
    // NOTE: Zig does now have an option to pass in the dynamic linker
    // (-Ddynamic-linker), but it does seem to have some issues in 0.16.0 that
    // may be fixed in 0.17.0. We may want to revisit this afterwards; although
    // I'm not too sure if that helps to clean up rpath, this may just be the
    // better option. See https://codeberg.org/ziglang/zig/issues/31760.
    if (b.option(
        []const u8,
        "patch-interp",
        "Inject the supplied path as the dynamic linker in the built binary. " ++
            "Under Nix, this defaults to the dynamic linker found in PATH.",
    )) |interp| {
        PatchElf.setInterp(&config, interp);
    } else patch_interp: {
        if (!(target.result.os.tag == .linux) or !target.query.isNativeCpu()) break :patch_interp;
        if (env.get("IN_NIX_SHELL") == null) break :patch_interp;

        if (b.findProgram(.{ .names = &.{"ld.so"} })) |ld_so| {
            PatchElf.setInterp(
                &config,
                std.Io.Dir.realPathFileAbsoluteAlloc(b.graph.io, ld_so, b.allocator) catch break :patch_interp,
            );
        } else {}
    }

    if (b.option(
        []const u8,
        "patch-rpath",
        "Inject the supplied colon-delimited search path as the rpath in the built binary. " ++
            "This defaults to LD_LIBRARY_PATH if we're in a Nix shell environment.",
    )) |rpath| {
        PatchElf.setRpath(&config, rpath);
    } else patch_rpath: {
        if (!(target.result.os.tag == .linux) or !target.query.isNativeCpu()) break :patch_rpath;
        if (env.get("IN_NIX_SHELL") == null) break :patch_rpath;

        if (env.get("LD_LIBRARY_PATH")) |ld_library_path| {
            if (ld_library_path.len > 0) {
                PatchElf.setRpath(&config, ld_library_path);
            }
        }

        // The dev shell also exports the library path with every
        // propagated library, which the test binaries need (see
        // addLoaderArgs and nix/devShell.nix).
        if (env.get("GHOSTTY_TEST_LIBRARY_PATH")) |path| {
            if (path.len > 0) {
                PatchElf.setTestLibraryPath(&config, path);
            }
        }
    }

    config.pie = b.option(
        bool,
        "pie",
        "Build a Position Independent Executable. Default true for system packages.",
    ) orelse system_package;

    const strip = b.option(
        bool,
        "strip",
        "Strip debug info and symbols from the final artifacts. For the " ++
            "app, defaults to true for ReleaseFast and ReleaseSmall. For " ++
            "libghostty-vt, defaults to true only for ReleaseSmall, so " ++
            "packagers can split out debug info.",
    );
    config.strip = strip orelse switch (optimize) {
        .debug => false,
        .safe => false,
        .fast, .small => true,
    };

    // Distributions usually ship a library's debug info in a separate
    // package, which they can only do if the build leaves it in. So
    // libghostty-vt keeps its debug info unless asked otherwise.
    // ReleaseSmall is the exception. Zig strips it by default, and
    // keeping that means the wasm build stays small.
    config.strip_lib_vt = strip orelse (optimize == .small);

    //---------------------------------------------------------------
    // Artifacts to Emit

    config.emit_lib_vt = emit_lib_vt;

    config.vt_features = features: {
        const list = b.option(
            []const u8,
            "vt-features",
            "Comma-separated libghostty-vt feature modifications applied " ++
                "to the default all-enabled set, -Dcpu style: `+feature` " ++
                "or `feature` enables, `-feature` disables, and `all` " ++
                "means every feature (e.g. `-all,+render-state` for a " ++
                "render-only build). Only applies to lib artifacts.",
        ) orelse break :features .{};
        break :features TerminalBuildOptions.Features.parse(list) catch {
            var valid: std.ArrayList(u8) = .empty;
            inline for (@typeInfo(TerminalBuildOptions.Features).@"struct".field_names) |name| {
                if (valid.items.len > 0) try valid.appendSlice(b.allocator, ", ");
                try valid.appendSlice(b.allocator, name);
            }
            std.log.err(
                "-Dvt-features={s} contains an unknown feature. Valid features: all, {s}",
                .{ list, valid.items },
            );
            return error.UnknownVtFeature;
        };
    };

    config.emit_exe = emit_exe;

    config.emit_test_exe = b.option(
        bool,
        "emit-test-exe",
        "Build and install test executables with 'build'",
    ) orelse false;

    config.emit_unicode_table_gen = b.option(
        bool,
        "emit-unicode-table-gen",
        "Build and install executables that generate unicode tables with 'build'",
    ) orelse false;

    config.emit_bench = b.option(
        bool,
        "emit-bench",
        "Build and install the benchmark executables.",
    ) orelse false;

    config.emit_helpgen = b.option(
        bool,
        "emit-helpgen",
        "Build and install the helpgen executable.",
    ) orelse false;

    config.emit_docs = b.option(
        bool,
        "emit-docs",
        "Build and install auto-generated documentation (requires pandoc)",
    ) orelse emit_docs: {
        // If we are emitting any other artifacts then we default to false.
        // libghostty-vt with an explicit -Demit-exe still gets the app's
        // docs, so one build installs what the two separate builds would.
        if (config.emit_bench or
            config.emit_test_exe or
            config.emit_helpgen or
            (config.emit_lib_vt and !config.emit_exe)) break :emit_docs false;

        // We always emit docs in system package mode.
        if (system_package) break :emit_docs true;

        // We only default to true if we can find pandoc.
        const path = expandPath(b.graph.io, b.allocator, &b.graph.environ_map, "pandoc") catch
            break :emit_docs false;
        defer if (path) |p| b.allocator.free(p);
        break :emit_docs path != null;
    };

    config.emit_terminfo = b.option(
        bool,
        "emit-terminfo",
        "Install Ghostty terminfo source file",
    ) orelse switch (target.result.os.tag) {
        .windows => true,
        else => switch (optimize) {
            .debug => true,
            .safe, .fast, .small => false,
        },
    };

    config.emit_termcap = b.option(
        bool,
        "emit-termcap",
        "Install Ghostty termcap file",
    ) orelse switch (optimize) {
        .debug => true,
        .safe, .fast, .small => false,
    };

    config.emit_themes = b.option(
        bool,
        "emit-themes",
        "Install bundled iTerm2-Color-Schemes Ghostty themes",
    ) orelse switch (target.result.os.tag) {
        // The Win32 frontend doesn't load bundled themes. Asking for the
        // package downloads and unpacks it on every build, whichever
        // steps were requested. Some theme names (e.g. ones with a colon)
        // aren't valid Windows file names, so unpacking it there fails and
        // takes builds that never use the themes, such as
        // `zig build test-lib-vt`, down with it.
        .windows => false,
        else => true,
    };

    config.emit_webdata = b.option(
        bool,
        "emit-webdata",
        "Build the website data for the website.",
    ) orelse false;

    config.emit_xcframework = b.option(
        bool,
        "emit-xcframework",
        "Build and install the xcframework for the macOS library. With " ++
            "-Demit-lib-vt, this builds the libghostty-vt xcframework " ++
            "instead. That requires Xcode, so it defaults to false.",
    ) orelse emit_xcfw: {
        if (!builtin.target.os.tag.isDarwin() or target.result.os.tag != .macos)
            break :emit_xcfw false;
        // Building the libghostty-vt xcframework needs xcodebuild, and
        // only Apple app developers use it. Someone packaging the plain
        // libraries on macOS shouldn't need Xcode, so it is opt-in.
        if (config.emit_lib_vt) break :emit_xcfw false;
        break :emit_xcfw config.app_runtime == .none and
            (!config.emit_bench and
                !config.emit_test_exe and
                !config.emit_helpgen);
    };

    config.emit_macos_app = b.option(
        bool,
        "emit-macos-app",
        "Build and install the macOS app bundle.",
    ) orelse !config.emit_lib_vt and config.emit_xcframework;

    //---------------------------------------------------------------
    // System Packages

    // These are all our dependencies that can be used with system
    // packages if they exist. We set them up here so that we can set
    // their defaults early. The first call configures the integration and
    // subsequent calls just return the configured value. This lets them
    // show up properly in `--help`.

    {
        // GTK's own libraries load the system freetype, harfbuzz,
        // fontconfig, zlib and libpng (Pango alone uses the first three).
        // If we also statically linked our own copies, the process would
        // have two of each: the executable exports the functions of our
        // copies that the system libraries call, so those calls would go
        // to our copies and the rest to the system ones, with objects and
        // global state passed between the two. So with GTK we always use
        // the system libraries for any of these we link at all.
        const is_gtk = config.app_runtime == .gtk;
        for ([_]struct { []const u8, bool }{
            .{ "freetype", is_gtk },
            .{ "harfbuzz", is_gtk and config.font_backend.hasHarfbuzz() },
            .{ "fontconfig", is_gtk and config.font_backend.hasFontconfig() },
            .{ "zlib", is_gtk },
            .{ "libpng", is_gtk },
            .{ "oniguruma", false },
        }) |entry| {
            const dep, const gtk_requires_system = entry;
            const system = b.systemIntegrationOption(dep, .{
                .default = if (gtk_requires_system)
                    true
                else if (target.result.os.tag.isDarwin())
                    // On macOS we don't want to use system libraries
                    // because we generally want a fat binary. This can
                    // be overridden with the `-fsys` flag.
                    false
                else
                    // Otherwise use whatever the default is via the
                    // system package mode.
                    null,
            });
            if (gtk_requires_system and !system) {
                std.log.err(
                    "the GTK application runtime requires the system {s} " ++
                        "library, which GTK itself uses; remove -fno-sys={s}",
                    .{ dep, dep },
                );
                return error.GtkRequiresSystemLibrary;
            }
        }

        // These default to false because they're rarely available as
        // system packages so we usually want to statically link them.
        for (&[_][]const u8{
            "glslang",
            "spirv-cross",
            "simdutf",
        }) |dep| {
            _ = b.systemIntegrationOption(dep, .{ .default = false });
        }

        // These are dynamic libraries we default to true, preferring
        // to use system packages over building and installing libs
        // as they require additional ldconfig of library paths or
        // patching the rpath of the program to discover the dynamic library
        // at runtime
        for (&[_][]const u8{"gtk4-layer-shell"}) |dep| {
            _ = b.systemIntegrationOption(dep, .{ .default = true });
        }
    }

    return config;
}

const PatchElf = struct {
    interp: ?[]const u8 = null,
    rpath: ?[]const u8 = null,
    test_library_path: ?[]const u8 = null,

    fn setInterp(config: *Config, interp: []const u8) void {
        if (config.patchelf) |*patchelf| {
            patchelf.interp = interp;
            return;
        }

        config.patchelf = .{ .interp = interp };
    }

    fn setRpath(config: *Config, rpath: []const u8) void {
        if (config.patchelf) |*patchelf| {
            patchelf.rpath = rpath;
            return;
        }

        config.patchelf = .{ .rpath = rpath };
    }

    fn setTestLibraryPath(config: *Config, path: []const u8) void {
        if (config.patchelf) |*patchelf| {
            patchelf.test_library_path = path;
            return;
        }

        config.patchelf = .{ .test_library_path = path };
    }
};

/// Add a patchelf step for the supplied `artifact`, depending on the supplied
/// `step`, if `patchelf` is present in the config. Returns the patchelf step
/// so that other steps can depend on it too. patchelf rewrites the artifact
/// in place, so patch each artifact once and share the step.
pub fn addPatchElf(self: *const Config, artifact: *std.Build.Step.Compile, step: *std.Build.Step) ?*std.Build.Step.Run {
    const b = artifact.step.owner;
    std.debug.assert(b == step.owner);

    const patchelf = self.patchelf orelse return null;
    const run = std.Build.Step.Run.create(b, "patchelf");
    run.addArgs(&.{"patchelf"});
    if (patchelf.interp) |interp| run.addArgs(&.{ "--set-interpreter", interp });
    if (patchelf.rpath) |rpath| run.addArgs(&.{ "--set-rpath", rpath });
    run.addArtifactArg(artifact);
    step.dependOn(&run.step);
    return run;
}

/// Starts `run`'s command with the Nix dev shell's dynamic linker and
/// library path, so the program finds its libraries in the Nix store
/// the way a binary patched by addPatchElf would. Call this before
/// adding the program itself. For example, a run of ghostty-test
/// becomes:
///
///     /nix/store/...-glibc/lib/ld-linux-x86-64.so.2 \
///         --inhibit-rpath "" \
///         --library-path /nix/store/...-glibc/lib:/nix/store/...-freetype/lib:... \
///         ghostty-test
///
/// Zig records every library directory it searched as the binary's
/// RUNPATH, and on a host with a system glibc (any non-NixOS Linux,
/// including the CI runners) that includes the system library
/// directory. Followed, it hands the program the system libc.so.6, or a
/// system libpango with dependencies that aren't there, and the program
/// dies at startup. `--inhibit-rpath ""` makes ld.so ignore the
/// program's own RUNPATH, so its libraries all come from the library
/// path: the loader's directory for glibc, then the dev shell's
/// GHOSTTY_TEST_LIBRARY_PATH, which unlike LD_LIBRARY_PATH also has the
/// libraries that the inputs propagate (gtk4 propagates pango, cairo
/// and more, and the self-hosted linker records every one of them as a
/// direct dependency). The libraries' own RUNPATHs still apply, which
/// is how their dependencies are found. patchelf got the same effect by
/// replacing the RUNPATH outright.
///
/// Use this for binaries that patchelf can't rewrite, such as test
/// binaries built by Zig's self-hosted x86_64 backend. They can't be
/// built with the right dynamic linker either, because Zig 0.17 ignores
/// one set on the target query. Outside the Nix dev shell there is no
/// dynamic linker to add, so this does nothing and the program runs
/// as is.
pub fn addLoaderArgs(self: *const Config, run: *std.Build.Step.Run) void {
    const patchelf = self.patchelf orelse return;
    const interp = patchelf.interp orelse return;
    run.addArgs(&.{ interp, "--inhibit-rpath", "" });
    const glibc_lib = std.fs.path.dirname(interp) orelse return;
    const b = run.step.owner;
    const libs = patchelf.test_library_path orelse patchelf.rpath;
    run.addArgs(&.{ "--library-path", if (libs) |path|
        b.fmt("{s}:{s}", .{ glibc_lib, path })
    else
        glibc_lib });
}

/// Configure the build options with our values.
pub fn addOptions(self: *const Config, step: *std.Build.Step.Options) !void {
    // We need to break these down individual because addOption doesn't
    // support all types.
    step.addOption(bool, "flatpak", self.flatpak);
    step.addOption(bool, "snap", self.snap);
    step.addOption(bool, "x11", self.x11);
    step.addOption(bool, "wayland", self.wayland);
    step.addOption(bool, "sentry", self.sentry);
    step.addOption(bool, "simd", self.simd);
    step.addOption(bool, "i18n", self.i18n);
    step.addOption(ApprtRuntime, "app_runtime", self.app_runtime);
    step.addOption(FontBackend, "font_backend", self.font_backend);
    step.addOption(RendererBackend, "renderer", self.renderer);
    step.addOption(ExeEntrypoint, "exe_entrypoint", self.exe_entrypoint);
    step.addOption(WasmTarget, "wasm_target", self.wasm_target);
    step.addOption(bool, "wasm_shared", self.wasm_shared);

    // Our version. We also add the string version so we don't need
    // to do any allocations at runtime. This has to be long enough to
    // accommodate realistic large branch names for dev versions.
    var app_version_buf: [1024]u8 = undefined;
    step.addOption(std.SemanticVersion, "app_version", self.version);
    step.addOption([:0]const u8, "app_version_string", try std.mem.printSentinel(
        &app_version_buf,
        "{f}",
        .{self.version},
        0,
    ));
    var lib_version_buf: [1024]u8 = undefined;
    step.addOption(std.SemanticVersion, "lib_version", self.lib_version);
    step.addOption([:0]const u8, "lib_version_string", try std.mem.printSentinel(
        &lib_version_buf,
        "{f}",
        .{self.lib_version},
        0,
    ));
    step.addOption(
        ReleaseChannel,
        "release_channel",
        channel: {
            const pre = self.version.pre orelse break :channel .stable;
            if (pre.len == 0) break :channel .stable;
            break :channel .tip;
        },
    );
}

/// Returns the build options for the terminal module. This assumes a
/// Ghostty executable being built. Callers should modify this as needed.
pub fn terminalOptions(
    self: *const Config,
    artifact: TerminalBuildOptions.Artifact,
    optimize: std.lang.Optimize,
) TerminalBuildOptions {
    return .{
        .artifact = artifact,
        .simd = self.simd,
        .oniguruma = true,
        .c_abi = false,
        // The application requires every feature; only lib artifacts
        // may trim them.
        .features = switch (artifact) {
            .ghostty => .{},
            .lib => self.vt_features,
        },
        .version = switch (artifact) {
            .ghostty => self.version,
            .lib => self.lib_version,
        },
        .slow_runtime_safety = switch (optimize) {
            .debug => true,
            .safe,
            .small,
            .fast,
            => false,
        },
    };
}

/// Returns a baseline CPU target retaining all the other CPU configs.
pub fn baselineTarget(self: *const Config, io: std.Io) std.Build.ResolvedTarget {
    // Set our cpu model as baseline. There may need to be other modifications
    // we need to make such as resetting CPU features but for now this works.
    var q = self.target.query;
    q.cpu_model = .baseline;

    // Same logic as build.resolveTargetQuery but we don't need to
    // handle the native case.
    return .{
        .query = q,
        .result = std.zig.system.resolveTargetQuery(io, q) catch
            @panic("unable to resolve baseline query"),
    };
}

/// Rehydrate our Config from the comptime options. Note that not all
/// options are available at comptime, so look closely at this implementation
/// to see what is and isn't available.
pub fn fromOptions() Config {
    const options = @import("build_options");
    return .{
        // Unused at runtime.
        .optimize = undefined,
        .target = undefined,
        .env = undefined,

        .version = options.app_version,
        .flatpak = options.flatpak,
        .app_runtime = std.meta.stringToEnum(ApprtRuntime, @tagName(options.app_runtime)).?,
        .font_backend = std.meta.stringToEnum(FontBackend, @tagName(options.font_backend)).?,
        .renderer = std.meta.stringToEnum(RendererBackend, @tagName(options.renderer)).?,
        .snap = options.snap,
        .exe_entrypoint = std.meta.stringToEnum(ExeEntrypoint, @tagName(options.exe_entrypoint)).?,
        .wasm_target = std.meta.stringToEnum(WasmTarget, @tagName(options.wasm_target)).?,
        .wasm_shared = options.wasm_shared,
        .i18n = options.i18n,
    };
}

/// Whether release artifacts should omit frame pointers.
///
/// Stripped release builds omit them in general, but we always keep frame
/// pointers on Apple platforms: the Apple arm64 ABI expects x29 to
/// be a valid frame pointer and Apple's profiling and crash reporting
/// tools rely on it for backtraces.
pub fn omitFramePointer(self: *const Config) bool {
    if (self.target.result.os.tag.isDarwin()) return false;
    return self.strip;
}

/// Returns the libghostty-vt version when `-Dlib-version-string` isn't set.
///
/// A LIB_VERSION file is used as is, and so is `lib_version` when Ghostty
/// is a dependency or git isn't available. Otherwise the version depends
/// on the commit's `vt-` tag. With `lib_version = "0.1.0-dev"`:
///
///   | Commit                 | Version             |
///   | ---------------------- | ------------------- |
///   | Tagged `vt-0.1.0`      | 0.1.0               |
///   | Tagged `vt-0.2.0`      | panic, tag mismatch |
///   | Untagged, at c7f68a7f4 | 0.1.0-dev+c7f68a7f4 |
///
/// The untagged version leaves out the branch name, unlike the app
/// version, so it doesn't change when switching branches.
fn libVersion(
    b: *std.Build,
    versions: Versions,
    is_dep: bool,
) !std.SemanticVersion {
    if (versions.lib_file) |v| return try std.SemanticVersion.parse(v);

    const lib_version = try std.SemanticVersion.parse(versions.lib);
    if (is_dep) return lib_version;

    const vsn = GitVersion.detect(b) catch |err| switch (err) {
        error.GitNotFound,
        error.GitNotRepository,
        => return lib_version,

        else => return err,
    };

    for (vsn.tags) |tag| {
        if (!std.mem.startsWith(u8, tag, lib_tag_prefix)) continue;

        const expected = b.fmt("{s}{d}.{d}.{d}", .{
            lib_tag_prefix,
            lib_version.major,
            lib_version.minor,
            lib_version.patch,
        });

        if (!std.mem.eql(u8, tag, expected)) std.debug.panic(
            "libghostty-vt release tag {s} doesn't match lib_version " ++
                "\"{s}\" in build.zig. Expected the tag {s}.",
            .{ tag, versions.lib, expected },
        );

        return .{
            .major = lib_version.major,
            .minor = lib_version.minor,
            .patch = lib_version.patch,
        };
    }

    return .{
        .major = lib_version.major,
        .minor = lib_version.minor,
        .patch = lib_version.patch,
        .pre = lib_version.pre orelse "dev",
        .build = vsn.short_hash,
    };
}

/// Returns the minimum OS version for the given OS tag. This shouldn't
/// be used generally, it should only be used for Darwin-based OS currently.
pub fn osVersionMin(tag: std.Target.Os.Tag) ?std.Target.Query.OsVersion {
    return switch (tag) {
        // We support back to the earliest officially supported version
        // of macOS by Apple. EOL versions are not supported.
        .macos => .{ .semver = .{
            .major = 13,
            .minor = 0,
            .patch = 0,
        } },

        // This should never happen currently. If we add a new target then
        // we should add a new case here.
        else => null,
    };
}

/// Returns the minimum OS version for lib-vt build.
///
/// This should only be used for Darwin targets.
pub fn osVersionMinLibVt(tag: std.Target.Os.Tag) ?std.Target.Query.OsVersion {
    // lib-vt is the only thing we still build for iOS, so its deployment
    // target lives here rather than in osVersionMin.
    if (tag == .ios) return .{ .semver = .{ .major = 13, .minor = 0, .patch = 0 } };
    // The oldest macOS that libc++ supports since LLVM 22.
    if (tag == .macos) return .{ .semver = .{ .major = 11, .minor = 0, .patch = 0 } };
    return osVersionMin(tag);
}

// Returns a ResolvedTarget for a mac with a `target.result.cpu.model.name` of `generic`.
// `b.standardTargetOptions()` returns a more specific cpu like `apple_a15`.
//
// This is used to workaround compilation issues on macOS.
// (see for example https://github.com/mitchellh/ghostty/issues/1640).
pub fn genericMacOSTarget(
    b: *std.Build,
    arch: ?std.Target.Cpu.Arch,
    os_version_min: ?std.Target.Query.OsVersion,
) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{
        .cpu_arch = arch orelse builtin.target.cpu.arch,
        .os_tag = .macos,
        .os_version_min = os_version_min,
    });
}

/// The possible entrypoints for the exe artifact. This has no effect on
/// other artifact types (i.e. lib, wasm_module).
///
/// The whole existence of this enum is to workaround the fact that Zig
/// doesn't allow the main function to be in a file in a subdirctory
/// from the "root" of the module, and I don't want to pollute our root
/// directory with a bunch of individual zig files for each entrypoint.
///
/// Therefore, main.zig uses this to switch between the different entrypoints.
pub const ExeEntrypoint = enum {
    ghostty,
    helpgen,
    mdgen_ghostty_1,
    mdgen_ghostty_5,
    webgen_config,
    webgen_actions,
    webgen_commands,
};

/// The release channel for the build.
pub const ReleaseChannel = enum {
    /// Unstable builds on every commit.
    tip,

    /// Stable tagged releases.
    stable,
};
