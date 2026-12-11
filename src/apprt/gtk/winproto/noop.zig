const std = @import("std");
const Allocator = std.mem.Allocator;

const gdk = @import("gdk");
const gtk = @import("gtk");

const Config = @import("../../../config.zig").Config;
const input = @import("../../../input.zig");
const ApprtWindow = @import("../class/window.zig").Window;
const GlobalShortcuts = @import("../class/global_shortcuts.zig").GlobalShortcuts;

const log = std.log.scoped(.winproto_noop);

pub const App = struct {
    pub fn init(
        _: Allocator,
        _: *gdk.Display,
        _: [:0]const u8,
        _: *const Config,
    ) !?App {
        return null;
    }

    pub fn deinit(self: *App) void {
        _ = self;
    }

    pub fn eventMods(
        _: *App,
        _: ?*gdk.Device,
        _: gdk.ModifierType,
    ) ?input.Mods {
        return null;
    }

    pub fn supportsQuickTerminal(_: App) bool {
        return false;
    }
    pub fn initQuickTerminal(_: *App, _: *ApprtWindow) !void {}

    pub fn bindGlobalShortcuts(
        _: *App,
        _: *GlobalShortcuts,
        _: *const Config,
    ) bool {
        return false;
    }

    pub fn clearGlobalShortcuts(_: *App) void {}

    pub fn forceActivate(_: *App, _: *gtk.Window) bool {
        return false;
    }
};

pub const Window = struct {
    pub fn init(
        _: Allocator,
        _: *App,
        _: *ApprtWindow,
    ) !Window {
        return .{};
    }

    pub fn deinit(self: *Window) void {
        _ = self;
    }

    pub fn updateConfigEvent(
        _: *Window,
        _: *const ApprtWindow.DerivedConfig,
    ) !void {}

    pub fn resizeEvent(_: *Window) !void {}

    pub fn syncAppearance(_: *Window) !void {}

    /// This returns true if CSD is enabled for this window. This
    /// should be the actual present state of the window, not the
    /// desired state.
    pub fn clientSideDecorationEnabled(self: Window) bool {
        _ = self;
        return true;
    }

    pub fn addSubprocessEnv(_: *Window, _: *std.process.Environ.Map) !void {}

    pub fn setUrgent(_: *Window, _: bool) !void {}

    pub fn forceActivate(_: *Window) bool {
        return false;
    }
};
