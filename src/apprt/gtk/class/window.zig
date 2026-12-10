const std = @import("std");
const Allocator = std.mem.Allocator;
const build_config = @import("../../../build_config.zig");
const assert = @import("../../../quirks.zig").inlineAssert;
const adw = @import("adw");
const gdk = @import("gdk");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");

const i18n = @import("../../../os/main.zig").i18n;
const apprt = @import("../../../apprt.zig");
const configpkg = @import("../../../config.zig");
const TitlebarStyle = configpkg.Config.GtkTitlebarStyle;
const input = @import("../../../input.zig");
const CoreSurface = @import("../../../Surface.zig");
const ext = @import("../ext.zig");
const gtk_version = @import("../gtk_version.zig");
const gresource = @import("../build/gresource.zig");
const winprotopkg = @import("../winproto.zig");
const Common = @import("../class.zig").Common;
const Config = @import("config.zig").Config;
const Application = @import("application.zig").Application;
const CloseConfirmationDialog = @import("close_confirmation_dialog.zig").CloseConfirmationDialog;
const SplitTree = @import("split_tree.zig").SplitTree;
const Surface = @import("surface.zig").Surface;
const Tab = @import("tab.zig").Tab;
const DebugWarning = @import("debug_warning.zig").DebugWarning;
const CommandPalette = @import("command_palette.zig").CommandPalette;
const WeakRef = @import("../weak_ref.zig").WeakRef;
const TitleDialog = @import("title_dialog.zig").TitleDialog;
const TabColorDialog = @import("tab_color_dialog.zig").TabColorDialog;
const Overrides = @import("Overrides.zig");

const log = std.log.scoped(.gtk_ghostty_window);

pub const Window = extern struct {
    const Self = @This();
    parent_instance: Parent,
    pub const Parent = adw.ApplicationWindow;
    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "GhosttyWindow",
        .instanceInit = &init,
        .classInit = &Class.init,
        .parent_class = &Class.parent,
        .private = .{ .Type = Private, .offset = &Private.offset },
    });

    pub const properties = struct {
        /// The active surface is the focus that should be receiving all
        /// surface-targeted actions. This is usually the focused surface,
        /// but may also not be focused if the user has selected a non-surface
        /// widget.
        pub const @"active-surface" = struct {
            pub const name = "active-surface";
            const impl = gobject.ext.defineProperty(
                name,
                Self,
                ?*Surface,
                .{
                    .accessor = gobject.ext.typedAccessor(
                        Self,
                        ?*Surface,
                        .{
                            .getter = Self.getActiveSurface,
                        },
                    ),
                },
            );
        };

        pub const config = struct {
            pub const name = "config";
            const impl = gobject.ext.defineProperty(
                name,
                Self,
                ?*Config,
                .{
                    .accessor = C.privateObjFieldAccessor("config"),
                },
            );
        };

        pub const debug = struct {
            pub const name = "debug";
            const impl = gobject.ext.defineProperty(
                name,
                Self,
                bool,
                .{
                    .default = build_config.is_debug,
                    .accessor = gobject.ext.typedAccessor(Self, bool, .{
                        .getter = struct {
                            pub fn getter(_: *Self) bool {
                                return build_config.is_debug;
                            }
                        }.getter,
                    }),
                },
            );
        };

        pub const @"titlebar-style" = struct {
            pub const name = "titlebar-style";
            const impl = gobject.ext.defineProperty(
                name,
                Self,
                TitlebarStyle,
                .{
                    .default = .native,
                    .accessor = gobject.ext.typedAccessor(
                        Self,
                        TitlebarStyle,
                        .{
                            .getter = Self.getTitlebarStyle,
                        },
                    ),
                },
            );
        };

        pub const @"headerbar-visible" = struct {
            pub const name = "headerbar-visible";
            const impl = gobject.ext.defineProperty(
                name,
                Self,
                bool,
                .{
                    .default = true,
                    .accessor = gobject.ext.typedAccessor(Self, bool, .{
                        .getter = Self.getHeaderbarVisible,
                    }),
                },
            );
        };

        pub const @"quick-terminal" = struct {
            pub const name = "quick-terminal";
            const impl = gobject.ext.defineProperty(
                name,
                Self,
                bool,
                .{
                    .default = true,
                    .accessor = gobject.ext.privateFieldAccessor(
                        Self,
                        Private,
                        &Private.offset,
                        "quick_terminal",
                    ),
                },
            );
        };

        pub const @"tabs-autohide" = struct {
            pub const name = "tabs-autohide";
            const impl = gobject.ext.defineProperty(
                name,
                Self,
                bool,
                .{
                    .default = true,
                    .accessor = gobject.ext.typedAccessor(Self, bool, .{
                        .getter = Self.getTabsAutohide,
                    }),
                },
            );
        };

        pub const @"tabs-inverted" = struct {
            pub const name = "tabs-inverted";
            const impl = gobject.ext.defineProperty(name, Self, bool, .{
                .default = false,
                .accessor = gobject.ext.typedAccessor(
                    Self,
                    bool,
                    .{
                        .getter = Self.getTabsInverted,
                    },
                ),
            });
        };

        pub const @"tabs-wide" = struct {
            pub const name = "tabs-wide";
            const impl = gobject.ext.defineProperty(
                name,
                Self,
                bool,
                .{
                    .default = true,
                    .accessor = gobject.ext.typedAccessor(Self, bool, .{
                        .getter = Self.getTabsWide,
                    }),
                },
            );
        };

        pub const @"tabs-visible" = struct {
            pub const name = "tabs-visible";
            const impl = gobject.ext.defineProperty(
                name,
                Self,
                bool,
                .{
                    .default = true,
                    .accessor = gobject.ext.typedAccessor(Self, bool, .{
                        .getter = Self.getTabsVisible,
                    }),
                },
            );
        };

        pub const @"toolbar-style" = struct {
            pub const name = "toolbar-style";
            const impl = gobject.ext.defineProperty(
                name,
                Self,
                adw.ToolbarStyle,
                .{
                    .default = .raised,
                    .accessor = gobject.ext.typedAccessor(
                        Self,
                        adw.ToolbarStyle,
                        .{
                            .getter = Self.getToolbarStyle,
                        },
                    ),
                },
            );
        };

        pub const @"title-override" = struct {
            pub const name = "title-override";
            const impl = gobject.ext.defineProperty(
                name,
                Self,
                ?[:0]const u8,
                .{
                    .default = null,
                    .accessor = C.privateStringFieldAccessor("title_override"),
                },
            );
        };
    };

    const Private = struct {
        /// Whether this window is a quick terminal. If it is then it
        /// behaves slightly differently under certain scenarios.
        quick_terminal: bool = false,

        /// Whether or not this window has had its opacity overridden to be
        /// fully opaque. Set by the `toggle_background_opacity` action.
        background_opaque: bool = false,

        /// The undo ID of the closed window this window restored, so undo
        /// entries recorded for that window restore into this one.
        undo_id: ?c_uint = null,

        /// Timeout source to react to this window becoming (in)active.
        handle_active_state_source: ?c_uint = null,

        /// The window decoration override. If this is not set then we'll
        /// inherit whatever the config has. This allows overriding the
        /// config on a per-window basis.
        window_decoration: ?configpkg.WindowDecoration = null,

        /// Binding group for our active tab.
        tab_bindings: *gobject.BindingGroup,

        /// The configuration that this surface is using.
        config: ?*Config = null,

        /// State and logic for windowing protocol for a window.
        winproto: winprotopkg.Window,

        /// Kind of hacky to have this but this lets us know if we've
        /// initialized any single surface yet. We need this because we
        /// gate default size on this so that we don't resize the window
        /// after surfaces already exist.
        ///
        /// I think long term we can probably get rid of this by implementing
        /// a property or method that gets us all the surfaces in all the
        /// tabs and checking if we have zero or one that isn't initialized.
        ///
        /// For now, this logic is more similar to our legacy GTK side.
        surface_init: bool = false,

        /// True if the running program requested a resize (see
        /// resizeSurface) that toplevelComputeSize should not override.
        resize_requested: bool = false,

        /// See tabOverviewOpen for why we have this.
        tab_overview_focus_timer: ?c_uint = null,

        /// A weak reference to a command palette.
        command_palette: WeakRef(CommandPalette) = .empty,

        /// Tab page that the context menu was opened for.
        /// setup by `setup-menu`.
        context_menu_page: ?*adw.TabPage = null,

        confirmed_close_tab: ?*Tab = null,

        /// The manually overridden title.
        title_override: ?[:0]const u8 = null,

        // Template bindings
        tab_overview: *adw.TabOverview,
        tab_bar: *adw.TabBar,
        tab_view: *adw.TabView,
        toolbar: *adw.ToolbarView,
        toast_overlay: *adw.ToastOverlay,

        pub var offset: c_int = 0;
    };

    pub fn new(
        app: *Application,
        overrides: struct {
            title: ?[:0]const u8 = null,

            pub const none: @This() = .{};
        },
    ) *Self {
        // The role must be set at construction. Set on the class, it does
        // not reach the accessible, and screen readers can't find the
        // window.
        const win = gobject.ext.newInstance(Self, .{
            .application = app,
            .@"accessible-role" = gtk.AccessibleRole.window,
        });

        if (overrides.title) |title| {
            // If the overrides have a title set, we set that immediately
            // so that any applications inspecting the window states see an
            // immediate title set when the window appears, rather than waiting
            // possibly a few event loop ticks for it to sync from the surface.
            win.as(gtk.Window).setTitle(title);
        }

        return win;
    }

    fn init(self: *Self, _: *Class) callconv(.c) void {
        gtk.Widget.initTemplate(self.as(gtk.Widget));

        // If our configuration is null then we get the configuration
        // from the application.
        const priv = self.private();

        const config = config: {
            if (priv.config) |config| break :config config.get();
            const app = Application.default();
            const config = app.getConfig();
            priv.config = config;
            break :config config.get();
        };

        // We initialize our windowing protocol to none because we can't
        // actually initialize this until we get realized.
        priv.winproto = .none;

        // Add our dev CSS class if we're in debug mode.
        if (comptime build_config.is_debug) {
            self.as(gtk.Widget).addCssClass("devel");
        }

        // Setup our tab binding group. This ensures certain properties
        // are only synced from the currently active tab.
        priv.tab_bindings = gobject.BindingGroup.new();
        priv.tab_bindings.bind("title", self.as(gobject.Object), "title", .{});

        // Set our window icon. We can't set this in the blueprint file
        // because its dependent on the build config.
        self.as(gtk.Window).setIconName(build_config.bundle_id);

        // Initialize our actions
        self.initActionMap();

        // Start states based on config.
        if (config.maximize) self.as(gtk.Window).maximize();
        if (config.fullscreen != .false) self.as(gtk.Window).fullscreen();

        // If we have an explicit title set, we set that immediately
        // so that any applications inspecting the window states see
        // an immediate title set when the window appears, rather than
        // waiting possibly a few event loop ticks for it to sync from
        // the surface.
        if (config.title) |title| {
            self.as(gtk.Window).setTitle(title);
        }

        // We always sync our appearance at the end because loading our
        // config and such can affect our bindings which are setup initially
        // in initTemplate.
        self.syncAppearance();

        // We need to do this so that the title initializes properly,
        // I think because its a dynamic getter.
        self.as(gobject.Object).notifyByPspec(properties.@"active-surface".impl.param_spec);
    }

    /// Setup our action map.
    fn initActionMap(self: *Self) void {
        const s_variant_type = glib.ext.VariantType.newFor([:0]const u8);
        defer s_variant_type.free();

        const actions = [_]ext.actions.Action(Self){
            .init("about", actionAbout, null),
            .init("close", actionClose, null),
            .init("close-tab", actionCloseTab, s_variant_type),
            .init("new-tab", actionNewTab, null),
            .init("new-window", actionNewWindow, null),
            .init("prompt-surface-title", actionPromptSurfaceTitle, null),
            .init("prompt-tab-title", actionPromptTabTitle, null),
            .init("prompt-context-tab-title", actionPromptContextTabTitle, null),
            .init("prompt-context-tab-color", actionPromptContextTabColor, null),
            .init("prompt-window-title", actionPromptWindowTitle, null),
            .init("ring-bell", actionRingBell, null),
            .init("split-right", actionSplitRight, null),
            .init("split-left", actionSplitLeft, null),
            .init("split-up", actionSplitUp, null),
            .init("split-down", actionSplitDown, null),
            .init("copy", actionCopy, null),
            .init("paste", actionPaste, null),
            .init("reset", actionReset, null),
            .init("clear", actionClear, null),
            // TODO: accept the surface that toggled the command palette
            .init("toggle-command-palette", actionToggleCommandPalette, null),
            .init("toggle-inspector", actionToggleInspector, null),
        };

        ext.actions.add(Self, self, &actions);
    }

    /// Winproto backend for this window.
    pub fn winproto(self: *Self) *winprotopkg.Window {
        return &self.private().winproto;
    }

    /// Create a new tab with the given parent. The tab will be inserted
    /// at the position dictated by the `window-new-tab-position` config.
    /// The new tab will be selected.
    pub fn newTab(self: *Self, parent_: ?*CoreSurface, overrides: Overrides) void {
        _ = self.newTabPage(parent_, .tab, .{
            .command = overrides.command,
            .shell_integration = overrides.shell_integration,
            .working_directory = overrides.working_directory,
            .title = overrides.title,
        });
    }

    pub fn newTabForWindow(self: *Self, parent_: ?*CoreSurface, overrides: Overrides) void {
        _ = self.newTabPage(
            parent_,
            .window,
            .{
                .command = overrides.command,
                .shell_integration = overrides.shell_integration,
                .working_directory = overrides.working_directory,
                .title = overrides.title,
            },
        );
    }

    fn newTabPage(
        self: *Self,
        parent_: ?*CoreSurface,
        context: apprt.surface.NewSurfaceContext,
        overrides: Overrides,
    ) *adw.TabPage {
        const priv: *Private = self.private();
        const tab_view = priv.tab_view;

        // Create our new tab object
        const tab = Tab.new(
            priv.config,
            .{
                .command = overrides.command,
                .shell_integration = overrides.shell_integration,
                .working_directory = overrides.working_directory,
                .title = overrides.title,
            },
        );

        if (parent_) |p| {
            // For a new window's first tab, inherit the parent's initial size hints.
            if (context == .window) {
                surfaceInit(p.rt_surface.gobj(), self);
            }
            tab.setParentWithContext(p, context);
        }

        // Get the position that we should insert the new tab at.
        const config = if (priv.config) |v| v.get() else {
            // If we don't have a config we just append it at the end.
            // This should never happen.
            return tab_view.append(tab.as(gtk.Widget));
        };
        const position = switch (config.@"window-new-tab-position") {
            .current => current: {
                const selected = tab_view.getSelectedPage() orelse
                    break :current tab_view.getNPages();
                const current = tab_view.getPagePosition(selected);
                break :current current + 1;
            },

            .end => tab_view.getNPages(),
        };

        // Add the page and select it
        const page = tab_view.insert(tab.as(gtk.Widget), position);
        tab_view.setSelectedPage(page);

        // Create some property bindings
        _ = tab.as(gobject.Object).bindProperty(
            "title",
            page.as(gobject.Object),
            "title",
            .{ .sync_create = true },
        );
        _ = tab.as(gobject.Object).bindProperty(
            "tooltip",
            page.as(gobject.Object),
            "tooltip",
            .{ .sync_create = true },
        );

        self.retainCreation(if (context == .window) .window else .{ .tab = tab }, parent_, overrides, false);
        return page;
    }

    const CreationTarget = union(enum) { window, tab: *Tab };
    const Creation = struct {
        arena: std.heap.ArenaAllocator,
        window: WeakRef(Self) = .empty,
        tab: ?WeakRef(Tab) = null,
        parent: WeakRef(Surface) = .empty,
        overrides: Overrides,
        recreate: bool,
        window_id: c_uint,
    };

    fn retainCreation(self: *Self, target: CreationTarget, parent: ?*CoreSurface, overrides: Overrides, recreate: bool) void {
        const app = Application.default();
        if (!app.undoEnabled()) return;
        var arena: std.heap.ArenaAllocator = .init(app.allocator());
        const state = arena.allocator().create(Creation) catch |err| {
            log.warn("unable to record creation: {}", .{err});
            arena.deinit();
            return;
        };
        const copy = overrides.clone(arena.allocator()) catch |err| {
            log.warn("unable to record creation: {}", .{err});
            arena.deinit();
            return;
        };
        state.* = .{
            .arena = arena,
            .overrides = copy,
            .recreate = recreate,
            .window_id = self.getUndoId(),
        };
        state.window.set(self);
        if (parent) |surface| state.parent.set(surface.rt_surface.gobj());
        if (target == .tab) {
            state.tab = .empty;
            state.tab.?.set(target.tab);
        }
        app.registerUndo(.{
            .context = state,
            .window = windowForCreation,
            .restore = undoCreation,
            .release = releaseCreation,
            .confirmation = confirmCreation,
        }) catch |err| {
            log.warn("unable to record creation: {}", .{err});
            releaseCreation(state, app);
        };
    }

    fn windowForCreation(context: *anyopaque, app: *Application) ?*Self {
        const state: *Creation = @ptrCast(@alignCast(context));
        if (state.recreate) {
            if (state.tab == null) return app.windowForUndo(0);
            if (state.parent.get()) |parent| {
                defer parent.unref();
                if (ext.getAncestor(Self, parent.as(gtk.Widget))) |window| return window;
            }
            return app.windowForUndo(state.window_id);
        }
        if (state.tab) |*reference| {
            const tab = reference.get() orelse return null;
            defer tab.unref();
            return ext.getAncestor(Self, tab.as(gtk.Widget));
        }
        return windowForClose(&state.window, app);
    }

    fn undoCreation(context: *anyopaque, window: *Self) bool {
        const state: *Creation = @ptrCast(@alignCast(context));
        const parent = state.parent.get();
        defer if (parent) |surface| surface.unref();
        const core = if (parent) |surface| surface.core() else null;
        if (state.recreate) {
            _ = window.newTabPage(core, if (state.tab == null) .window else .tab, state.overrides);
            window.as(gtk.Window).present();
            return true;
        }
        const tab = if (state.tab) |*reference| reference.get() orelse return false else null;
        defer if (tab) |value| value.unref();
        const app = Application.default();
        // Creation redo starts a new session, so child history cannot survive it.
        if (tab) |value| {
            app.removeUndoActions(value.as(gobject.Object));
        } else {
            const view = window.getTabView();
            for (0..@intCast(view.getNPages())) |i| {
                app.removeUndoActions(view.getNthPage(@intCast(i)).getChild().as(gobject.Object));
            }
        }
        window.retainCreation(if (tab) |value| .{ .tab = value } else .window, core, state.overrides, true);
        app.disableUndo();
        defer app.enableUndo();
        if (tab) |value| window.closeConfirmedTab(value) else window.closeImmediately();
        return true;
    }

    fn confirmCreation(context: *anyopaque) ?Application.UndoConfirmation {
        const state: *Creation = @ptrCast(@alignCast(context));
        if (state.recreate) return null;
        const window = windowForCreation(context, Application.default()) orelse return null;
        if (state.tab) |*reference| {
            const tab = reference.get() orelse return null;
            defer tab.unref();
            return .{ .window = window, .target = .tab, .required = tab.getNeedsConfirmQuit() };
        }
        return .{ .window = window, .target = .window, .required = window.getNeedsConfirmQuit() };
    }

    fn releaseCreation(context: *anyopaque, _: *Application) void {
        const state: *Creation = @ptrCast(@alignCast(context));
        state.window.deinit();
        if (state.tab) |*reference| reference.deinit();
        state.parent.deinit();
        var arena = state.arena;
        arena.deinit();
    }

    pub const TabState = struct {
        tab: *Tab,
        window_id: c_uint,
        position: c_int,
        pinned: bool,
        focused: ?*Surface = null,
        geometry: ?Geometry = null,
    };

    const Geometry = struct {
        width: c_int,
        height: c_int,
        maximized: bool,
        fullscreen: bool,

        fn capture(window: *gtk.Window) Geometry {
            var state: Geometry = .{
                .width = 0,
                .height = 0,
                .maximized = window.isMaximized() != 0,
                .fullscreen = window.isFullscreen() != 0,
            };
            window.getDefaultSize(&state.width, &state.height);
            return state;
        }

        fn restore(self: Geometry, window: *gtk.Window) void {
            window.setDefaultSize(self.width, self.height);
            if (self.maximized) window.maximize() else window.unmaximize();
            if (self.fullscreen) window.fullscreen() else window.unfullscreen();
        }
    };

    pub fn getUndoId(self: *Self) c_uint {
        return self.private().undo_id orelse self.as(gtk.ApplicationWindow).getId();
    }

    pub fn getTabState(self: *Self, tab: *Tab) TabState {
        const view = self.getTabView();
        const page = view.getPage(tab.as(gtk.Widget));
        return .{
            .tab = tab,
            .window_id = self.getUndoId(),
            .position = view.getPagePosition(page),
            .pinned = page.getPinned() != 0,
            .focused = tab.getActiveSurface(),
            .geometry = Geometry.capture(self.as(gtk.Window)),
        };
    }

    const ClosedWindow = struct {
        tabs: []TabState,
        selected: c_int,
    };

    pub fn closeImmediately(self: *Self) void {
        const app = Application.default();
        if (app.undoEnabled()) self.retainClosedWindow() catch |err| {
            log.warn("unable to retain closed window: {}", .{err});
        };
        self.as(gtk.Window).destroy();
    }

    fn retainClosedWindow(self: *Self) Allocator.Error!void {
        const app = Application.default();
        const alloc = app.allocator();
        const tab_view = self.getTabView();
        if (tab_view.getNPages() == 0) return;
        const state = try alloc.create(ClosedWindow);
        errdefer alloc.destroy(state);
        const tabs = try alloc.alloc(TabState, @intCast(tab_view.getNPages()));
        errdefer alloc.free(tabs);
        for (tabs, 0..) |*tab, i| {
            const page = tab_view.getNthPage(@intCast(i));
            tab.* = self.getTabState(gobject.ext.cast(Tab, page.getChild()).?);
            _ = tab.tab.ref();
        }
        errdefer for (tabs) |tab| tab.tab.unref();
        state.* = .{
            .tabs = tabs,
            .selected = if (tab_view.getSelectedPage()) |page| tab_view.getPagePosition(page) else 0,
        };
        try app.registerUndo(.{
            .context = state,
            .window = windowForClosedWindow,
            .restore = undoClosedWindow,
            .release = releaseClosedWindow,
        });
    }

    fn windowForClosedWindow(_: *anyopaque, app: *Application) ?*Self {
        return app.windowForUndo(0);
    }

    fn undoClosedWindow(context: *anyopaque, window: *Self) bool {
        const state: *ClosedWindow = @ptrCast(@alignCast(context));
        window.private().undo_id = state.tabs[0].window_id;
        for (state.tabs) |tab| window.restoreTab(tab);
        const view = window.getTabView();
        view.setSelectedPage(view.getNthPage(state.selected));
        window.retainWindowClose();
        window.as(gtk.Window).present();
        return true;
    }

    fn releaseClosedWindow(context: *anyopaque, app: *Application) void {
        const state: *ClosedWindow = @ptrCast(@alignCast(context));
        for (state.tabs) |tab| tab.tab.unref();
        app.allocator().free(state.tabs);
        app.allocator().destroy(state);
    }

    fn retainWindowClose(self: *Self) void {
        const app = Application.default();
        if (!app.undoEnabled()) return;
        const state = app.allocator().create(WeakRef(Self)) catch |err| {
            log.warn("unable to record window close: {}", .{err});
            return;
        };
        state.* = .empty;
        state.set(self);
        app.registerUndo(.{
            .context = state,
            .window = windowForClose,
            .restore = undoWindowClose,
            .release = releaseWindowClose,
            .confirmation = confirmWindowClose,
        }) catch |err| {
            log.warn("unable to record window close: {}", .{err});
            releaseWindowClose(state, app);
        };
    }

    fn windowForClose(context: *anyopaque, _: *Application) ?*Self {
        const state: *WeakRef(Self) = @ptrCast(@alignCast(context));
        const window = state.get() orelse return null;
        defer window.unref();
        if (window.as(gtk.Widget).getRealized() == 0) return null;
        return window;
    }

    fn undoWindowClose(_: *anyopaque, window: *Self) bool {
        window.closeImmediately();
        return true;
    }

    fn confirmWindowClose(context: *anyopaque) ?Application.UndoConfirmation {
        const window = windowForClose(context, Application.default()) orelse return null;
        return .{ .window = window, .target = .window, .required = window.getNeedsConfirmQuit() };
    }

    fn releaseWindowClose(context: *anyopaque, app: *Application) void {
        const state: *WeakRef(Self) = @ptrCast(@alignCast(context));
        state.deinit();
        app.allocator().destroy(state);
    }

    fn retainClosedTab(self: *Self, page: *adw.TabPage) void {
        const app = Application.default();
        if (!app.undoEnabled()) return;
        const tab = gobject.ext.cast(Tab, page.getChild()) orelse return;
        // An exited tab has nothing to restore, and retaining it would delay quitting.
        if (tab.getSplitTree().getChildrenExited()) return;
        const state = app.allocator().create(TabState) catch |err| {
            log.warn("unable to retain closed tab: {}", .{err});
            return;
        };
        state.* = self.getTabState(tab);
        _ = tab.as(gobject.Object).ref();
        app.registerUndo(.{
            .context = state,
            .window = windowForClosedTab,
            .restore = undoClosedTab,
            .release = releaseClosedTab,
        }) catch |err| {
            log.warn("unable to retain closed tab: {}", .{err});
            releaseClosedTab(state, app);
        };
    }

    fn windowForClosedTab(context: *anyopaque, app: *Application) ?*Self {
        const state: *TabState = @ptrCast(@alignCast(context));
        if (state.tab.getSurfaceTree() == null) return null;
        return app.windowForUndo(state.window_id);
    }

    fn undoClosedTab(context: *anyopaque, window: *Self) bool {
        const state: *TabState = @ptrCast(@alignCast(context));
        window.restoreTab(state.*);
        retainTabClose(state.tab);
        gtk.Window.present(window.as(gtk.Window));
        return true;
    }

    pub fn restoreTab(self: *Self, state: TabState) void {
        const tab_view = self.private().tab_view;
        const position = restoredTabPosition(
            state.position,
            state.pinned,
            tab_view.getNPinnedPages(),
            tab_view.getNPages(),
        );
        const page = if (state.pinned)
            tab_view.insertPinned(state.tab.as(gtk.Widget), position)
        else
            tab_view.insert(state.tab.as(gtk.Widget), position);
        _ = state.tab.as(gobject.Object).bindProperty(
            "title",
            page.as(gobject.Object),
            "title",
            .{ .sync_create = true },
        );
        _ = state.tab.as(gobject.Object).bindProperty(
            "tooltip",
            page.as(gobject.Object),
            "tooltip",
            .{ .sync_create = true },
        );
        if (state.focused) |surface| state.tab.getSplitTree().restoreFocus(surface);
        tab_view.setSelectedPage(page);
        // Restored surfaces were initialized before, so their init signal
        // won't fire again to size a new window.
        if (state.tab.getActiveSurface()) |surface| {
            if (surface.core() != null) surfaceInit(surface, self);
        }
        if (self.as(gtk.Widget).getRealized() == 0) {
            if (state.geometry) |geometry| geometry.restore(self.as(gtk.Window));
        }
    }

    fn releaseClosedTab(context: *anyopaque, app: *Application) void {
        const state: *TabState = @ptrCast(@alignCast(context));
        state.tab.as(gobject.Object).unref();
        app.allocator().destroy(state);
    }

    const TabClose = struct {
        tab: WeakRef(Tab) = .empty,
    };

    fn retainTabClose(tab: *Tab) void {
        const app = Application.default();
        if (!app.undoEnabled()) return;
        const state = app.allocator().create(TabClose) catch |err| {
            log.warn("unable to record tab close: {}", .{err});
            return;
        };
        state.* = .{};
        state.tab.set(tab);
        app.registerUndo(.{
            .context = state,
            .window = windowForTabClose,
            .restore = undoTabClose,
            .release = releaseTabClose,
            .confirmation = confirmTabClose,
        }) catch |err| {
            log.warn("unable to record tab close: {}", .{err});
            releaseTabClose(state, app);
        };
    }

    fn windowForTabClose(context: *anyopaque, _: *Application) ?*Self {
        const state: *TabClose = @ptrCast(@alignCast(context));
        const tab = state.tab.get() orelse return null;
        defer tab.unref();
        return ext.getAncestor(Self, tab.as(gtk.Widget));
    }

    fn undoTabClose(context: *anyopaque, window: *Self) bool {
        const state: *TabClose = @ptrCast(@alignCast(context));
        const tab = state.tab.get() orelse return false;
        defer tab.unref();
        window.closeConfirmedTab(tab);
        return true;
    }

    fn confirmTabClose(context: *anyopaque) ?Application.UndoConfirmation {
        const state: *TabClose = @ptrCast(@alignCast(context));
        const tab = state.tab.get() orelse return null;
        defer tab.unref();
        return .{
            .window = ext.getAncestor(Self, tab.as(gtk.Widget)) orelse return null,
            .target = .tab,
            .required = tab.getNeedsConfirmQuit(),
        };
    }

    fn releaseTabClose(context: *anyopaque, app: *Application) void {
        const state: *TabClose = @ptrCast(@alignCast(context));
        state.tab.deinit();
        app.allocator().destroy(state);
    }

    pub fn windowForClosedSplit(context: *anyopaque, app: *Application) ?*Self {
        const state: *SplitTree.ClosedSplit = @ptrCast(@alignCast(context));
        if (state.surface.core() == null) return null;

        if (state.tab.get()) |tab| {
            defer tab.unref();
            if (ext.getAncestor(Self, tab.as(gtk.Widget))) |window| return window;
        }

        for ([_]*WeakRef(Surface){ &state.anchor, &state.sibling_end }) |reference| {
            const surface = reference.get() orelse continue;
            defer surface.unref();
            if (ext.getAncestor(Self, surface.as(gtk.Widget))) |window| return window;
        }

        return app.windowForUndo(state.window_id);
    }

    pub fn undoClosedSplit(context: *anyopaque, window: *Self) bool {
        const state: *SplitTree.ClosedSplit = @ptrCast(@alignCast(context));
        const anchor = state.anchor.get();
        defer if (anchor) |surface| surface.unref();
        const end = state.sibling_end.get();
        defer if (end) |surface| surface.unref();

        if (state.tab.get()) |tab| {
            defer tab.unref();
            if (ext.getAncestor(Self, tab.as(gtk.Widget)) == window and
                window.restoreSplitInTab(state, tab, anchor, end)) return true;
        }
        for ([_]?*Surface{ anchor, end }) |candidate| {
            const surface = candidate orelse continue;
            const tab = ext.getAncestor(Tab, surface.as(gtk.Widget)) orelse continue;
            if (ext.getAncestor(Self, tab.as(gtk.Widget)) != window) continue;
            if (window.restoreSplitInTab(state, tab, anchor, end)) return true;
        }

        window.restoreTab(.{
            .tab = Tab.newFromSurface(window.getConfig(), state.surface),
            .window_id = state.window_id,
            .position = state.tab_position,
            .pinned = state.pinned,
        });
        SplitTree.retainSurfaceClose(state.surface);
        gtk.Window.present(window.as(gtk.Window));
        return true;
    }

    fn restoreSplitInTab(
        self: *Self,
        state: *const SplitTree.ClosedSplit,
        tab: *Tab,
        anchor: ?*Surface,
        end: ?*Surface,
    ) bool {
        const tab_view = self.getTabView();
        tab_view.setSelectedPage(tab_view.getPage(tab.as(gtk.Widget)));
        if (!tab.getSplitTree().restoreClosedSplitState(state, anchor, end)) return false;
        SplitTree.retainSurfaceClose(state.surface);
        gtk.Window.present(self.as(gtk.Window));
        return true;
    }

    pub fn closeConfirmedTab(self: *Self, tab: *Tab) void {
        const tab_view = self.private().tab_view;
        const page = tab_view.getPage(tab.as(gtk.Widget));
        if (tab.getCloseDialog()) |dialog| {
            tab.setCloseDialog(null);
            tab_view.closePageFinish(page, @intFromBool(false));
            dialog.close();
            dialog.unref();
        }
        self.private().confirmed_close_tab = tab;
        tab_view.closePage(page);
    }

    const CloseTabsRequest = struct {
        window: WeakRef(Self) = .empty,
        selected: WeakRef(Tab) = .empty,
        tabs: std.ArrayList(*Tab) = .empty,

        fn close(_: ?*CloseConfirmationDialog, self: *CloseTabsRequest) callconv(.c) void {
            const window = self.window.get() orelse return;
            defer window.unref();
            const app = Application.default();
            app.beginUndoGroup();
            defer app.endUndoGroup();
            var closed = false;
            var remaining = self.tabs.items.len;
            while (remaining > 0) {
                remaining -= 1;
                const tab = self.tabs.items[remaining];
                if (ext.getAncestor(Self, tab.as(gtk.Widget)) != window) continue;
                if (!closed) {
                    if (self.selected.get()) |selected| {
                        defer selected.unref();
                        retainTabFocus(selected);
                    }
                }
                window.closeConfirmedTab(tab);
                closed = true;
            }
        }

        fn destroy(self: *CloseTabsRequest) callconv(.c) void {
            const alloc = Application.default().allocator();
            self.window.deinit();
            self.selected.deinit();
            for (self.tabs.items) |tab| tab.unref();
            self.tabs.deinit(alloc);
            alloc.destroy(self);
        }
    };

    pub fn closeTabs(self: *Self, page: *adw.TabPage, mode: apprt.action.CloseTabMode) void {
        const alloc = Application.default().allocator();
        const request = alloc.create(CloseTabsRequest) catch |err| {
            log.warn("unable to close tabs: {}", .{err});
            return;
        };
        request.* = .{};
        request.window.set(self);
        const view = self.getTabView();
        if (view.getSelectedPage()) |selected| request.selected.set(gobject.ext.cast(Tab, selected.getChild()));
        const position = view.getPagePosition(page);
        var confirm = false;
        for (0..@intCast(view.getNPages())) |i| {
            const candidate = view.getNthPage(@intCast(i));
            if (candidate == page or candidate.getPinned() != 0) continue;
            if (mode == .right and i <= position) continue;
            const tab = gobject.ext.cast(Tab, candidate.getChild()) orelse continue;
            request.tabs.append(alloc, tab) catch |err| {
                log.warn("unable to close tabs: {}", .{err});
                CloseTabsRequest.destroy(request);
                return;
            };
            _ = tab.ref();
            confirm = confirm or tab.getNeedsConfirmQuit();
        }
        if (request.tabs.items.len == 0) {
            CloseTabsRequest.destroy(request);
            return;
        }
        if (confirm) {
            const dialog: *CloseConfirmationDialog = .new(.tabs);
            _ = CloseConfirmationDialog.signals.@"close-request".connect(dialog, *CloseTabsRequest, CloseTabsRequest.close, request, .{
                .destroyData = CloseTabsRequest.destroy,
            });
            dialog.present(self.as(gtk.Widget));
        } else {
            defer CloseTabsRequest.destroy(request);
            CloseTabsRequest.close(null, request);
        }
    }

    fn retainTabFocus(tab: *Tab) void {
        const app = Application.default();
        if (!app.undoEnabled()) return;
        const state = app.allocator().create(TabClose) catch |err| {
            log.warn("unable to record tab focus: {}", .{err});
            return;
        };
        state.* = .{};
        state.tab.set(tab);
        app.registerUndo(.{
            .context = state,
            .window = windowForTabClose,
            .restore = undoTabFocus,
            .release = releaseTabClose,
        }) catch |err| {
            log.warn("unable to record tab focus: {}", .{err});
            releaseTabClose(state, app);
        };
    }

    fn undoTabFocus(context: *anyopaque, window: *Self) bool {
        const state: *TabClose = @ptrCast(@alignCast(context));
        const tab = state.tab.get() orelse return false;
        defer tab.unref();
        const view = window.getTabView();
        view.setSelectedPage(view.getPage(tab.as(gtk.Widget)));
        if (tab.getActiveSurface()) |surface| surface.grabFocus();
        retainTabFocus(tab);
        return true;
    }

    pub const SelectTab = union(enum) {
        previous,
        next,
        last,
        n: usize,
    };

    /// Select the tab as requested. Returns true if the tab selection
    /// changed.
    pub fn selectTab(self: *Self, n: SelectTab) bool {
        const priv = self.private();
        const tab_view = priv.tab_view;

        // Get our current tab numeric position
        const selected = tab_view.getSelectedPage() orelse return false;
        const current = tab_view.getPagePosition(selected);

        // Get our total
        const total = tab_view.getNPages();

        const goto: c_int = switch (n) {
            .previous => if (current > 0)
                current - 1
            else
                total - 1,

            .next => if (current < total - 1)
                current + 1
            else
                0,

            .last => total - 1,

            .n => |v| n: {
                // 1-indexed
                if (v == 0) return false;

                const n_int = std.math.cast(
                    c_int,
                    v,
                ) orelse return false;
                break :n @min(n_int - 1, total - 1);
            },
        };
        assert(goto >= 0);
        assert(goto < total);

        // If our target is the same as our current then we do nothing.
        if (goto == current) return false;

        // Add the page and select it
        const page = tab_view.getNthPage(goto);
        tab_view.setSelectedPage(page);

        return true;
    }

    /// Move the tab containing the given surface by the given amount.
    /// Returns if this affected any tab positioning.
    pub fn moveTab(
        self: *Self,
        surface: *Surface,
        amount: isize,
    ) bool {
        const priv = self.private();
        const tab_view = priv.tab_view;

        // If we have one tab we never move.
        const total = tab_view.getNPages();
        if (total == 1) return false;

        // Get the tab that contains the given surface.
        const tab = ext.getAncestor(
            Tab,
            surface.as(gtk.Widget),
        ) orelse return false;

        // Get the page position that contains the tab.
        const page = tab_view.getPage(tab.as(gtk.Widget));
        const pos = tab_view.getPagePosition(page);

        // Move it
        const desired_pos: c_int = desired: {
            const initial: c_int = @intCast(pos + amount);
            const max = total - 1;
            break :desired if (initial < 0)
                max + initial + 1
            else if (initial > max)
                initial - max - 1
            else
                initial;
        };
        assert(desired_pos >= 0);
        assert(desired_pos < total);

        return tab_view.reorderPage(page, desired_pos) != 0;
    }

    pub fn moveTabToNewWindow(self: *Self, surface: *Surface) bool {
        const tab_view = self.private().tab_view;
        const tab = ext.getAncestor(
            Tab,
            surface.as(gtk.Widget),
        ) orelse return false;
        const page = tab_view.getPage(tab.as(gtk.Widget));

        // Skip if this is the only tab in the existing window
        if (tab_view.getNPages() <= 1) return false;

        const app = Application.default();
        const window = Window.new(app, .none);

        tab_view.transferPage(
            page,
            window.private().tab_view,
            0,
        );
        window.as(gtk.Window).present();
        return true;
    }

    pub fn toggleTabOverview(self: *Self) void {
        const priv = self.private();
        const tab_overview = priv.tab_overview;
        const is_open = tab_overview.getOpen() != 0;
        tab_overview.setOpen(@intFromBool(!is_open));
    }

    /// Toggle the visible property.
    pub fn toggleVisibility(self: *Self) void {
        const widget = self.as(gtk.Widget);
        widget.setVisible(@intFromBool(widget.isVisible() == 0));
    }

    /// Updates various appearance properties. This should always be safe
    /// to call multiple times. This should be called whenever a change
    /// happens that might affect how the window appears (config change,
    /// fullscreen, etc.).
    fn syncAppearance(self: *Self) void {
        const priv = self.private();
        const widget = self.as(gtk.Widget);

        // Toggle style classes based on whether we're using CSDs or SSDs.
        //
        // These classes are defined in the gtk.Window documentation:
        // https://docs.gtk.org/gtk4/class.Window.html#css-nodes.
        {
            // Reset all style classes first
            inline for (&.{
                "ssd",
                "csd",
                "solid-csd",
                "no-border-radius",
            }) |class|
                widget.removeCssClass(class);

            const csd_enabled = priv.winproto.clientSideDecorationEnabled();
            self.as(gtk.Window).setDecorated(@intFromBool(csd_enabled));

            if (csd_enabled) {
                const display = widget.getDisplay();

                // We do the exact same check GTK is doing internally and toggle
                // either the `csd` or `solid-csd` style, based on whether the user's
                // window manager is deemed _non-compositing_.
                //
                // In practice this only impacts users of traditional X11 window
                // managers (e.g. i3, dwm, awesomewm, etc.) and not X11 desktop
                // environments or Wayland compositors/DEs.
                if (display.isRgba() != 0 and display.isComposited() != 0) {
                    widget.addCssClass("csd");
                } else {
                    widget.addCssClass("solid-csd");
                }
            } else {
                widget.addCssClass("ssd");
                // Fix any artifacting that may occur in window corners.
                widget.addCssClass("no-border-radius");
            }
        }

        // Trigger all our dynamic properties that depend on the config.
        inline for (&.{
            "headerbar-visible",
            "tabs-autohide",
            "tabs-inverted",
            "tabs-visible",
            "tabs-wide",
            "toolbar-style",
            "titlebar-style",
        }) |key| {
            self.as(gobject.Object).notifyByPspec(
                @field(properties, key).impl.param_spec,
            );
        }

        // Remainder uses the config
        const config = if (priv.config) |v| v.get() else return;

        // Only add a solid background if we're opaque, either through the
        // window override action, or by the configured background opacity.
        self.toggleCssClass(
            "background",
            priv.background_opaque or config.@"background-opacity" >= 1,
        );

        // Move the tab bar to the proper location.
        priv.toolbar.remove(priv.tab_bar.as(gtk.Widget));
        switch (config.@"gtk-tabs-location") {
            .top => priv.toolbar.addTopBar(priv.tab_bar.as(gtk.Widget)),
            .bottom => priv.toolbar.addBottomBar(priv.tab_bar.as(gtk.Widget)),
        }

        // Do our window-protocol specific appearance sync.
        priv.winproto.syncAppearance() catch |err| {
            log.warn("failed to sync winproto appearance error={}", .{err});
        };
    }

    /// Sync the state of any actions on this window.
    fn syncActions(self: *Self) void {
        const has_selection = selection: {
            const surface = self.getActiveSurface() orelse
                break :selection false;
            const core_surface = surface.core() orelse
                break :selection false;
            break :selection core_surface.hasSelection();
        };

        const action_map: *gio.ActionMap = gobject.ext.cast(
            gio.ActionMap,
            self,
        ) orelse return;
        const action: *gio.SimpleAction = gobject.ext.cast(
            gio.SimpleAction,
            action_map.lookupAction("copy") orelse return,
        ) orelse return;
        action.setEnabled(@intFromBool(has_selection));
    }

    fn toggleCssClass(self: *Self, class: [:0]const u8, value: bool) void {
        const widget = self.as(gtk.Widget);
        if (value)
            widget.addCssClass(class.ptr)
        else
            widget.removeCssClass(class.ptr);
    }

    /// Perform a binding action on the window's active surface.
    fn performBindingAction(
        self: *Self,
        action: input.Binding.Action,
    ) void {
        const surface = self.getActiveSurface() orelse return;
        const core_surface = surface.core() orelse return;
        _ = core_surface.performBindingAction(action) catch |err| {
            log.warn("error performing binding action error={}", .{err});
            return;
        };
    }

    /// Queue a simple text-based toast. All text-based toasts share the
    /// same timeout for consistency.
    ///
    // This is not `pub` because we should be using signals emitted by
    // other widgets to trigger our toasts. Other objects should not
    // trigger toasts directly.
    fn addToast(self: *Self, title: [*:0]const u8) void {
        const toast = adw.Toast.new(title);
        toast.setTimeout(3);
        self.private().toast_overlay.addToast(toast);
    }

    fn connectSurfaceHandlers(
        self: *Self,
        tree: *const Surface.Tree,
    ) void {
        const priv = self.private();
        var it = tree.iterator();
        while (it.next()) |entry| {
            const surface = entry.view;
            // Before adding any new signal handlers, disconnect any that we may
            // have added before. Otherwise we may get multiple handlers for the
            // same signal.
            _ = gobject.signalHandlersDisconnectMatched(
                surface.as(gobject.Object),
                .{ .data = true },
                0,
                0,
                null,
                null,
                self,
            );

            _ = Surface.signals.@"present-request".connect(
                surface,
                *Self,
                surfacePresentRequest,
                self,
                .{},
            );
            _ = Surface.signals.@"clipboard-write".connect(
                surface,
                *Self,
                surfaceClipboardWrite,
                self,
                .{},
            );
            _ = Surface.signals.menu.connect(
                surface,
                *Self,
                surfaceMenu,
                self,
                .{},
            );
            _ = Surface.signals.@"toggle-fullscreen".connect(
                surface,
                *Self,
                surfaceToggleFullscreen,
                self,
                .{},
            );
            _ = Surface.signals.@"toggle-maximize".connect(
                surface,
                *Self,
                surfaceToggleMaximize,
                self,
                .{},
            );

            // If we've never had a surface initialize yet, then we register
            // this signal. Its theoretically possible to launch multiple surfaces
            // before init so we could register this on multiple and that is not
            // a problem because we'll check the flag again in each handler.
            if (!priv.surface_init) {
                _ = Surface.signals.init.connect(
                    surface,
                    *Self,
                    surfaceInit,
                    self,
                    .{},
                );
            }
        }
    }

    /// Disconnect all the surface handlers for the given tree. This should
    /// be called whenever a tree is no longer present in the window, e.g.
    /// when a tab is detached or the tree changes.
    fn disconnectSurfaceHandlers(
        self: *Self,
        tree: *const Surface.Tree,
    ) void {
        var it = tree.iterator();
        while (it.next()) |entry| {
            const surface = entry.view;
            _ = gobject.signalHandlersDisconnectMatched(
                surface.as(gobject.Object),
                .{ .data = true },
                0,
                0,
                null,
                null,
                self,
            );
        }
    }

    /// Callback to handle this window becoming active or inactive.
    /// Triggered by propIsActive with a timeout to debounce temporary
    /// changes in active state.
    fn handleActiveState(ud: ?*anyopaque) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(ud orelse return 0));
        const priv = self.private();
        priv.handle_active_state_source = null;

        // Hide quick-terminal if set to autohide
        if (self.isQuickTerminal()) {
            if (self.getConfig()) |cfg| {
                if (cfg.get().@"quick-terminal-autohide" and
                    self.as(gtk.Window).isActive() == 0 and
                    self.as(gtk.Widget).isVisible() == 1)
                {
                    self.toggleVisibility();
                }
            }
        }

        // Don't change urgency if we're not the active window.
        if (self.as(gtk.Window).isActive() == 0) return 0;

        self.winproto().setUrgent(false) catch |err| {
            log.warn(
                "winproto failed to reset urgency={}",
                .{err},
            );
        };
        return 0;
    }

    //---------------------------------------------------------------
    // Properties

    /// Whether this terminal is a quick terminal or not.
    pub fn isQuickTerminal(self: *Self) bool {
        return self.private().quick_terminal;
    }

    /// Get the currently active surface. See the "active-surface" property.
    /// This does not ref the value.
    pub fn getActiveSurface(self: *Self) ?*Surface {
        const tab = self.getSelectedTab() orelse return null;
        return tab.getActiveSurface();
    }

    /// Returns the configuration for this window. The reference count
    /// is not increased.
    pub fn getConfig(self: *Self) ?*Config {
        return self.private().config;
    }

    /// Get the tab view for this window.
    pub fn getTabView(self: *Self) *adw.TabView {
        return self.private().tab_view;
    }

    /// Get the current window decoration value for this window.
    pub fn getWindowDecoration(self: *Self) configpkg.WindowDecoration {
        const priv = self.private();
        if (priv.window_decoration) |v| return v;
        if (priv.config) |v| return v.get().@"window-decoration";
        return .auto;
    }

    /// Resize the window so that the given surface is the given size, as
    /// requested by the running program. See `apprt.action.ResizeWindow`.
    /// This is only done if the surface is the only terminal in the window
    /// and the compositor doesn't own the window size.
    pub fn resizeSurface(
        self: *Self,
        surface: *Surface,
        size: apprt.action.ResizeWindow,
    ) bool {
        if (self.isQuickTerminal() or
            self.isMaximized() or
            self.isFullscreen() or
            self.isTiled()) return false;
        if (self.getTabView().getNPages() != 1) return false;
        const tree = ext.getAncestor(
            SplitTree,
            surface.as(gtk.Widget),
        ) orelse return false;
        if (tree.getIsSplit()) return false;

        // The requested size is in the surface's content scale, which also
        // includes the font DPI, so we compute the change in device pixels
        // and then convert it to the window's logical pixels. Resizing the
        // window by the change accounts for the headerbar and tab bar.
        const scale = surface.getContentScale();
        const current = surface.getSize();
        const factor: f32 = @floatFromInt(self.as(gtk.Widget).getScaleFactor());
        const dw = resizeDelta(size.width, scale.x, current.width, factor);
        const dh = resizeDelta(size.height, scale.y, current.height, factor);

        const widget = self.as(gtk.Widget);
        self.private().resize_requested = true;
        self.as(gtk.Window).setDefaultSize(
            widget.getWidth() + dw,
            widget.getHeight() + dh,
        );
        return true;
    }

    /// Returns the change in logical pixels from the current device pixel
    /// size to the requested size, or zero if the requested size is zero.
    fn resizeDelta(requested: u32, scale: f32, current: u32, factor: f32) c_int {
        if (requested == 0) return 0;
        const px = @as(f32, @floatFromInt(requested)) * scale;
        return @intFromFloat(@round((px - @as(f32, @floatFromInt(current))) / factor));
    }

    /// Window-level handler for the `toggle_background_opacity` action;
    /// toggles the window background opacity between transparent and opaque.
    pub fn toggleBackgroundOpacity(self: *Self) void {
        const priv = self.private();
        priv.background_opaque = !priv.background_opaque;
        self.syncAppearance();
    }

    /// Toggle the window decorations for this window.
    pub fn toggleWindowDecorations(self: *Self) void {
        const priv = self.private();

        if (priv.window_decoration) |_| {
            // Unset any previously set window decoration settings
            self.setWindowDecoration(null);
            return;
        }

        const config = if (priv.config) |v| v.get() else return;
        self.setWindowDecoration(switch (config.@"window-decoration") {
            // Use auto when the decoration is initially none
            .none => .auto,

            // Anything non-none to none
            .auto, .client, .server => .none,
        });
    }

    /// Set the window decoration override for this window. If this is null,
    /// then we'll revert back to the configuration's default.
    fn setWindowDecoration(
        self: *Self,
        new_: ?configpkg.WindowDecoration,
    ) void {
        const priv = self.private();
        priv.window_decoration = new_;
        self.syncAppearance();
    }

    /// Get the currently selected tab as a Tab object.
    fn getSelectedTab(self: *Self) ?*Tab {
        const priv = self.private();
        const page = priv.tab_view.getSelectedPage() orelse return null;
        const child = page.getChild();
        assert(gobject.ext.isA(child, Tab));
        return gobject.ext.cast(Tab, child);
    }

    /// Returns true if this window needs confirmation before quitting.
    pub fn getNeedsConfirmQuit(self: *Self) bool {
        const priv = self.private();
        const n = priv.tab_view.getNPages();
        assert(n >= 0);

        for (0..@intCast(n)) |i| {
            const page = priv.tab_view.getNthPage(@intCast(i));
            const child = page.getChild();
            const tab = gobject.ext.cast(Tab, child) orelse {
                log.warn("unexpected non-Tab child in tab view", .{});
                continue;
            };
            if (tab.getNeedsConfirmQuit()) return true;
        }

        return false;
    }

    fn isFullscreen(self: *Window) bool {
        return self.as(gtk.Window).isFullscreen() != 0;
    }

    fn isMaximized(self: *Window) bool {
        return self.as(gtk.Window).isMaximized() != 0;
    }

    fn isTiled(self: *Window) bool {
        const surface = self.as(gtk.Native).getSurface() orelse return false;
        const toplevel = gobject.ext.cast(gdk.Toplevel, surface) orelse return false;
        return toplevel.getState().tiled;
    }

    fn getHeaderbarVisible(self: *Self) bool {
        const priv = self.private();

        // Never display the header bar when CSDs are disabled.
        const csd_enabled = priv.winproto.clientSideDecorationEnabled();
        if (!csd_enabled) return false;

        // Never display the header bar as a quick terminal.
        if (priv.quick_terminal) return false;

        // If we're fullscreen we never show the header bar.
        if (self.isFullscreen()) return false;

        // The remainder needs a config
        const config_obj = self.private().config orelse return true;
        const config = config_obj.get();

        // *Conditionally* disable the header bar when maximized, and
        // gtk-titlebar-hide-when-maximized is set
        if (self.isMaximized() and config.@"gtk-titlebar-hide-when-maximized") {
            return false;
        }

        return switch (config.@"gtk-titlebar-style") {
            // If the titlebar style is tabs never show the titlebar.
            .tabs => false,

            // If the titlebar style is native show the titlebar if configured
            // to do so.
            .native => config.@"gtk-titlebar",
        };
    }

    fn getTabsAutohide(self: *Self) bool {
        const priv = self.private();
        const config = if (priv.config) |v| v.get() else return true;

        return switch (config.@"gtk-titlebar-style") {
            // If the titlebar style is tabs we cannot autohide.
            .tabs => false,

            .native => switch (config.@"window-show-tab-bar") {
                // Auto we always autohide... obviously.
                .auto => true,

                // Always we never autohide because we always show the tab bar.
                .always => false,

                // Never we autohide because it doesn't actually matter,
                // since getTabsVisible will return false.
                .never => true,
            },
        };
    }

    fn getTabsVisible(self: *Self) bool {
        const priv = self.private();
        const config = if (priv.config) |v| v.get() else return true;

        switch (config.@"gtk-titlebar-style") {
            .tabs => {
                // *Conditionally* disable the tab bar when maximized, the titlebar
                // style is tabs, and gtk-titlebar-hide-when-maximized is set.
                if (self.isMaximized() and config.@"gtk-titlebar-hide-when-maximized") return false;

                // If the titlebar style is tabs the tab bar must always be visible.
                return true;
            },
            .native => {
                return switch (config.@"window-show-tab-bar") {
                    .always, .auto => true,
                    .never => false,
                };
            },
        }
    }

    fn getTabsInverted(self: *Self) bool {
        const priv = self.private();
        const config = if (priv.config) |v| v.get() else return false;
        return config.@"gtk-tabs-inverted";
    }

    fn getTabsWide(self: *Self) bool {
        const priv = self.private();
        const config = if (priv.config) |v| v.get() else return true;
        return config.@"gtk-wide-tabs";
    }

    fn getToolbarStyle(self: *Self) adw.ToolbarStyle {
        const priv = self.private();
        const config = if (priv.config) |v| v.get() else return .raised;
        return switch (config.@"gtk-toolbar-style") {
            .flat => .flat,
            .raised => .raised,
            .@"raised-border" => .raised_border,
        };
    }

    fn getTitlebarStyle(self: *Self) TitlebarStyle {
        const priv = self.private();
        const config = if (priv.config) |v| v.get() else return .native;
        return config.@"gtk-titlebar-style";
    }

    fn propConfig(
        _: *adw.ApplicationWindow,
        _: *gobject.ParamSpec,
        self: *Self,
    ) callconv(.c) void {
        const priv = self.private();
        if (priv.config) |config_obj| {
            const config = config_obj.get();
            if (config.@"app-notifications".@"config-reload") {
                self.addToast(i18n._("Reloaded the configuration"));
            }
        }

        self.syncAppearance();
    }

    fn propIsActive(
        _: *gtk.Window,
        _: *gobject.ParamSpec,
        self: *Self,
    ) callconv(.c) void {
        const priv = self.private();

        // Use a timeout callback to wait for focus state to settle,
        // because depending on the windowing backend the window might
        // become inactive and immediately active again. This happens
        // e.g. on Wayland when opening a context menu or a submenu
        // inside a context menu.
        if (priv.handle_active_state_source == null) {
            priv.handle_active_state_source = glib.timeoutAddFull(
                // Use priority of an idle callback instead of the higher
                // default timeout priority. This allows us to use a shorter
                // timeout duration.
                glib.PRIORITY_DEFAULT_IDLE,
                // 50ms was chosen to be conservative. From testing we know
                // that, depending on the backend and system performance, a
                // shorter timeout or just an idle callback can be enough for
                // the focus to settle. On the other hand a delay of e.g. 10ms
                // does not work reliably on some slow systems. The downside
                // of a high value is that some operations in handleActiveState,
                // e.g. hiding the quick-terminal, will be visibly delayed.
                // However, 50ms should barely be noticeable. We can change
                // this in the future if necessary.
                50,
                handleActiveState,
                self,
                null,
            );
        }
    }

    fn propGdkSurfaceDims(
        _: *gdk.Surface,
        _: *gobject.ParamSpec,
        self: *Self,
    ) callconv(.c) void {
        // X11 needs to fix blurring on resize, but winproto implementations
        // could do anything.
        self.private().winproto.resizeEvent() catch |err| {
            log.warn(
                "winproto resize event failed error={}",
                .{err},
            );
        };
    }

    fn toplevelComputeSize(
        _: *gdk.Toplevel,
        size: *gdk.ToplevelSize,
        self: *Self,
    ) callconv(.c) void {
        // The compositor/quick terminal own the size in these states.
        if (self.isMaximized() or
            self.isFullscreen() or
            self.isQuickTerminal()) return;

        // Let GTK apply the default size set by a requested resize.
        const priv = self.private();
        if (priv.resize_requested) {
            priv.resize_requested = false;
            return;
        }

        // If there's no GdkSurface yet these dimensions will be zero size which
        // will make the window start out as small as possible. These checks ensure
        // we don't start with a 0, 0 window size.
        const gdk_surface = self.as(gtk.Native).getSurface() orelse return;
        const w = gdk_surface.getWidth();
        const h = gdk_surface.getHeight();
        if (w <= 0 or h <= 0) return;

        // GTK clamps the requested size to the compositor-reported bounds, which
        // go stale when the window moves to a larger monitor. Only re-assert the
        // current size when it exceeds those bounds; otherwise let GTK's default
        // sizing win so a freshly-mapped window isn't forced to a tiny size.
        var bounds_w: c_int = undefined;
        var bounds_h: c_int = undefined;
        size.getBounds(&bounds_w, &bounds_h);

        if (bounds_w <= 0 or bounds_h <= 0) return;
        if (w <= bounds_w and h <= bounds_h) return;

        size.setSize(w, h);
    }

    fn propFullscreened(
        _: *adw.ApplicationWindow,
        _: *gobject.ParamSpec,
        self: *Self,
    ) callconv(.c) void {
        self.syncAppearance();
    }

    fn propMaximized(
        _: *adw.ApplicationWindow,
        _: *gobject.ParamSpec,
        self: *Self,
    ) callconv(.c) void {
        self.syncAppearance();
    }

    fn propMenuActive(
        button: *gtk.MenuButton,
        _: *gobject.ParamSpec,
        self: *Self,
    ) callconv(.c) void {
        // We only care if we're activating. If we're activating then
        // we need to check the validity of our menu items.
        const active = button.getActive() != 0;
        if (!active) return;

        self.syncActions();
    }

    fn propQuickTerminal(
        _: *adw.ApplicationWindow,
        _: *gobject.ParamSpec,
        self: *Self,
    ) callconv(.c) void {
        const priv = self.private();
        if (priv.surface_init) {
            log.warn("quick terminal property can't be changed after surfaces have been initialized", .{});
            return;
        }

        if (priv.quick_terminal) {
            // Initialize the quick terminal at the app-layer
            Application.default().winproto().initQuickTerminal(self) catch |err| {
                log.warn("failed to initialize quick terminal error={}", .{err});
                return;
            };
        }
    }

    fn propScaleFactor(
        _: *adw.ApplicationWindow,
        _: *gobject.ParamSpec,
        self: *Self,
    ) callconv(.c) void {
        // On some platforms (namely X11) we need to refresh our appearance when
        // the scale factor changes. In theory this could be more fine-grained as
        // a full refresh could be expensive, but a) this *should* be rare, and
        // b) quite noticeable visual bugs would occur if this is not present.
        self.private().winproto.syncAppearance() catch |err| {
            log.warn(
                "failed to sync appearance after scale factor has been updated={}",
                .{err},
            );
            return;
        };
    }

    fn closureTitlebarStyleIsTab(
        _: *Self,
        value: TitlebarStyle,
    ) callconv(.c) c_int {
        return @intFromBool(switch (value) {
            .native => false,
            .tabs => true,
        });
    }

    pub fn setTitleOverride(self: *Self, title: ?[]const u8) void {
        const priv: *Private = self.private();

        if (priv.title_override) |v| glib.free(@ptrCast(@constCast(v)));
        priv.title_override = null;

        if (title) |v| priv.title_override = glib.ext.dupeZ(u8, v);

        self.as(gobject.Object).notifyByPspec(properties.@"title-override".impl.param_spec);
    }

    fn titleDialogSet(_: *TitleDialog, title_: [*:0]const u8, self: *Self) callconv(.c) void {
        const title = std.mem.span(title_);
        self.setTitleOverride(if (title.len == 0) null else title);
    }

    pub fn promptWindowTitle(self: *Self) void {
        const priv: *Private = self.private();

        var value = std.mem.zeroes(gobject.Value);
        _ = value.init(gobject.ext.types.string);
        defer value.unset();

        self.as(gobject.Object).getProperty("title", &value);

        const title_: ?[*:0]const u8 = value.getString();
        const title: ?[:0]const u8 = if (title_) |v| std.mem.span(v) else null;

        const dialog = TitleDialog.new(.window, priv.title_override orelse title);
        _ = TitleDialog.signals.set.connect(
            dialog,
            *Self,
            titleDialogSet,
            self,
            .{},
        );

        dialog.present(self.as(gtk.Widget));
    }

    fn closureTitle(
        _: *Self,
        _: ?*Config,
        title_: ?[*:0]const u8,
        title_override_: ?[*:0]const u8,
    ) callconv(.c) ?[*:0]const u8 {
        if (title_override_) |v| return glib.ext.dupeZ(u8, std.mem.span(v));
        if (title_) |v| return glib.ext.dupeZ(u8, std.mem.span(v));
        return glib.ext.dupeZ(u8, "Ghostty");
    }

    fn closureSubtitle(
        _: *Self,
        config_: ?*Config,
        pwd_: ?[*:0]const u8,
    ) callconv(.c) ?[*:0]const u8 {
        const config = if (config_) |v| v.get() else return null;
        return switch (config.@"window-subtitle") {
            .false => null,
            .@"working-directory" => pwd: {
                const pwd = pwd_ orelse return null;
                break :pwd glib.ext.dupeZ(u8, std.mem.span(pwd));
            },
        };
    }

    //---------------------------------------------------------------
    // Virtual methods

    fn dispose(self: *Self) callconv(.c) void {
        const priv = self.private();

        if (priv.handle_active_state_source) |v| {
            if (glib.Source.remove(v) == 0) {
                log.warn("unable to remove handle active state source", .{});
            }
            priv.handle_active_state_source = null;
        }

        priv.command_palette.deinit();

        if (priv.config) |v| {
            v.unref();
            priv.config = null;
        }

        priv.tab_bindings.setSource(null);

        gtk.Widget.disposeTemplate(
            self.as(gtk.Widget),
            getGObjectType(),
        );

        gobject.Object.virtual_methods.dispose.call(
            Class.parent,
            self.as(Parent),
        );
    }

    fn finalize(self: *Self) callconv(.c) void {
        const priv = self.private();
        priv.tab_bindings.unref();
        priv.winproto.deinit();
        if (priv.title_override) |v| glib.free(@ptrCast(@constCast(v)));

        gobject.Object.virtual_methods.finalize.call(
            Class.parent,
            self.as(Parent),
        );
    }

    //---------------------------------------------------------------
    // Signal handlers

    fn windowRealize(_: *gtk.Widget, self: *Window) callconv(.c) void {
        const app = Application.default();

        // Initialize our window protocol logic
        if (winprotopkg.Window.init(
            app.allocator(),
            app.winproto(),
            self,
        )) |wp| {
            self.private().winproto = wp;
        } else |err| {
            log.warn("failed to initialize window protocol error={}", .{err});
            return;
        }

        // We need to setup resize notifications on our surface,
        // which is only available after the window had been realized.
        if (self.as(gtk.Native).getSurface()) |gdk_surface| {
            _ = gobject.Object.signals.notify.connect(
                gdk_surface,
                *Self,
                propGdkSurfaceDims,
                self,
                .{ .detail = "width" },
            );
            _ = gobject.Object.signals.notify.connect(
                gdk_surface,
                *Self,
                propGdkSurfaceDims,
                self,
                .{ .detail = "height" },
            );
            // Connect after GTK's compute-size handler so our size wins.
            if (gobject.ext.cast(gdk.Toplevel, gdk_surface)) |toplevel| {
                _ = gdk.Toplevel.signals.compute_size.connect(
                    toplevel,
                    *Self,
                    toplevelComputeSize,
                    self,
                    .{ .after = true },
                );
            }
        }

        // Notify every displayed surface when the compositor changes the
        // Wayland xdg_toplevel suspended state.
        _ = gobject.Object.signals.notify.connect(
            self.as(gtk.Window),
            *Self,
            propSuspended,
            self,
            .{ .detail = "suspended" },
        );

        // When we are realized we always setup our appearance since this
        // calls some winproto functions.
        self.syncAppearance();
    }

    fn propSuspended(
        _: *gtk.Window,
        _: *gobject.ParamSpec,
        self: *Self,
    ) callconv(.c) void {
        const tab = self.getSelectedTab() orelse return;
        const tree = tab.getSurfaceTree() orelse return;

        var it = tree.iterator();
        while (it.next()) |entry| entry.view.updateOcclusion();
    }

    fn btnNewTab(_: *adw.SplitButton, self: *Self) callconv(.c) void {
        self.performBindingAction(.new_tab);
    }

    fn tabOverviewCreateTab(
        _: *adw.TabOverview,
        self: *Self,
    ) callconv(.c) *adw.TabPage {
        return self.newTabPage(if (self.getActiveSurface()) |v| v.core() else null, .tab, .none);
    }

    fn tabOverviewOpen(
        tab_overview: *adw.TabOverview,
        _: *gobject.ParamSpec,
        self: *Self,
    ) callconv(.c) void {
        // We only care about when the tab overview is closed.
        if (tab_overview.getOpen() != 0) return;

        // On tab overview close, focus is sometimes lost. This is an
        // upstream issue in libadwaita[1]. When this is resolved we
        // can put a runtime version check here to avoid this workaround.
        //
        // Our workaround is to start a timer after 500ms to refocus
        // the currently selected tab. We choose 500ms because the adw
        // animation is 400ms.
        //
        // [1]: https://gitlab.gnome.org/GNOME/libadwaita/-/issues/670

        // If we have an old timer remove it
        const priv = self.private();
        if (priv.tab_overview_focus_timer) |timer| {
            _ = glib.Source.remove(timer);
        }

        // Restart our timer
        priv.tab_overview_focus_timer = glib.timeoutAdd(
            500,
            tabOverviewFocusTimer,
            self,
        );
    }

    fn tabOverviewFocusTimer(
        ud: ?*anyopaque,
    ) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(ud orelse return 0));

        // Always note our timer is removed
        self.private().tab_overview_focus_timer = null;

        // Get our currently active surface which should respect the newly
        // selected tab. Grab focus.
        const surface = self.getActiveSurface() orelse return 0;
        surface.grabFocus();

        // Remove the timer
        return 0;
    }

    fn windowCloseRequest(
        _: *gtk.Window,
        self: *Self,
    ) callconv(.c) c_int {
        if (self.getNeedsConfirmQuit()) {
            // Show a confirmation dialog
            const dialog: *CloseConfirmationDialog = .new(.window);
            _ = CloseConfirmationDialog.signals.@"close-request".connect(
                dialog,
                *Self,
                closeConfirmationClose,
                self,
                .{},
            );

            // Show it
            dialog.present(self.as(gtk.Widget));
            return @intFromBool(true);
        }

        self.closeImmediately();
        return @intFromBool(true);
    }

    fn closeConfirmationClose(
        _: *CloseConfirmationDialog,
        self: *Self,
    ) callconv(.c) void {
        self.closeImmediately();
    }

    /// Finish closing a tab page, honoring the `window-close-tab-focus`
    /// config. AdwTabView selects the following page when the selected
    /// page closes, which is the right neighbor in left-to-right layouts
    /// and the left neighbor in right-to-left layouts where the tab bar
    /// is mirrored. When the configured direction points the other way,
    /// select the preceding page first.
    fn finishCloseTab(self: *Self, page: *adw.TabPage) void {
        const priv = self.private();
        const tab_view = priv.tab_view;

        select_preceding: {
            const config = if (priv.config) |v| v.get() else break :select_preceding;
            const rtl = self.as(gtk.Widget).getDirection() == .rtl;
            const preceding_is_left = !rtl;
            const want_left = config.@"window-close-tab-focus" == .left;
            if (want_left != preceding_is_left) break :select_preceding;

            // Only reroute focus when we're closing the selected page.
            const selected = tab_view.getSelectedPage() orelse break :select_preceding;
            if (selected != page) break :select_preceding;

            // The first page has no preceding page; fall back to default.
            const pos = tab_view.getPagePosition(page);
            if (pos <= 0) break :select_preceding;

            tab_view.setSelectedPage(tab_view.getNthPage(pos - 1));
        }

        self.retainClosedTab(page);
        tab_view.closePageFinish(page, @intFromBool(true));
    }

    fn closeConfirmationCloseTab(
        dialog: *CloseConfirmationDialog,
        page: *adw.TabPage,
    ) callconv(.c) void {
        const tab = gobject.ext.cast(Tab, page.getChild()) orelse return;
        const pending = tab.getCloseDialog() orelse return;
        defer pending.unref();
        if (pending != dialog) return;
        tab.setCloseDialog(null);
        const window = ext.getAncestor(
            Self,
            page.getChild().as(gtk.Widget),
        ) orelse {
            log.warn("close confirmation called for non-existent page", .{});
            return;
        };
        window.finishCloseTab(page);
    }

    fn closeConfirmationCancelTab(
        dialog: *CloseConfirmationDialog,
        page: *adw.TabPage,
    ) callconv(.c) void {
        const tab = gobject.ext.cast(Tab, page.getChild()) orelse return;
        const pending = tab.getCloseDialog() orelse return;
        defer pending.unref();
        if (pending != dialog) return;
        tab.setCloseDialog(null);
        const tab_view = ext.getAncestor(
            adw.TabView,
            page.getChild().as(gtk.Widget),
        ) orelse {
            log.warn("close confirmation called for non-existent page", .{});
            return;
        };
        tab_view.closePageFinish(page, @intFromBool(false));
    }

    fn tabViewClosePage(
        _: *adw.TabView,
        page: *adw.TabPage,
        self: *Self,
    ) callconv(.c) c_int {
        const priv = self.private();
        const child = page.getChild();
        const tab = gobject.ext.cast(Tab, child) orelse
            return @intFromBool(false);

        if (priv.confirmed_close_tab == tab) {
            priv.confirmed_close_tab = null;
            self.finishCloseTab(page);
            return @intFromBool(true);
        }

        // If the tab says it doesn't need confirmation then we go ahead
        // and close immediately.
        if (!tab.getNeedsConfirmQuit()) {
            self.finishCloseTab(page);
            return @intFromBool(true);
        }

        // Show a confirmation dialog
        const dialog: *CloseConfirmationDialog = .new(.tab);
        _ = CloseConfirmationDialog.signals.@"close-request".connect(
            dialog,
            *adw.TabPage,
            closeConfirmationCloseTab,
            page,
            .{},
        );
        _ = CloseConfirmationDialog.signals.cancel.connect(
            dialog,
            *adw.TabPage,
            closeConfirmationCancelTab,
            page,
            .{},
        );
        tab.setCloseDialog(dialog);

        // Show it
        dialog.present(child);
        return @intFromBool(true);
    }

    fn tabViewSelectedPage(
        _: *adw.TabView,
        _: *gobject.ParamSpec,
        self: *Self,
    ) callconv(.c) void {
        const priv = self.private();

        // Always reset our binding source in case we have no pages.
        priv.tab_bindings.setSource(null);

        // Get our current page which MUST be a Tab object.
        const page = priv.tab_view.getSelectedPage() orelse return;
        const child = page.getChild();
        assert(gobject.ext.isA(child, Tab));

        // Setup our binding group. This ensures things like the title
        // are synced from the active tab.
        priv.tab_bindings.setSource(child.as(gobject.Object));

        // If the tab was previously marked as needing attention
        // (e.g. due to a bell character), we now unmark that
        page.setNeedsAttention(@intFromBool(false));
    }

    fn tabViewPageAttached(
        _: *adw.TabView,
        page: *adw.TabPage,
        _: c_int,
        self: *Self,
    ) callconv(.c) void {
        // Get the attached page which must be a Tab object.
        const child = page.getChild();
        const tab = gobject.ext.cast(Tab, child) orelse return;

        // Attach listeners for the tab.
        _ = Tab.signals.@"close-request".connect(
            tab,
            *Self,
            tabCloseRequest,
            self,
            .{},
        );

        // Attach listeners for the surface.
        //
        // Interesting behavior here that was previously undocumented but
        // I'm going to make it explicit here: we accept all the signals here
        // (like toggle-fullscreen) regardless of whether the surface or tab
        // is focused. At the time of writing this we have no API that could
        // really trigger these that way but its theoretically possible.
        //
        // What is DEFINITELY possible is something like OSC52 triggering
        // a clipboard-write signal on an unfocused tab/surface. We definitely
        // want to show the user a notification about that but our notification
        // right now is a toast that doesn't make it clear WHO used the
        // clipboard. We probably want to change that in the future.
        //
        // I'm not sure how desirable all the above is, and we probably
        // should be thoughtful about future signals here. But all of this
        // behavior is consistent with macOS and the previous GTK apprt,
        // but that behavior was all implicit and not documented, so here
        // I am.
        if (tab.getSurfaceTree()) |tree| {
            self.connectSurfaceHandlers(tree);
        }

        // Keep our surface handlers in sync as the tree changes. This is
        // connected here rather than when the tab is created so that tabs
        // moved between windows notify the window that they are in.
        _ = SplitTree.signals.changed.connect(
            tab.getSplitTree(),
            *Self,
            tabSplitTreeChanged,
            self,
            .{},
        );

        tab.syncColorIndicator();
    }

    fn tabViewPageDetached(
        _: *adw.TabView,
        page: *adw.TabPage,
        _: c_int,
        self: *Self,
    ) callconv(.c) void {
        // We need to get the tab to disconnect the signals.
        const child = page.getChild();
        const tab = gobject.ext.cast(Tab, child) orelse return;
        _ = gobject.signalHandlersDisconnectMatched(
            tab.as(gobject.Object),
            .{ .data = true },
            0,
            0,
            null,
            null,
            self,
        );

        _ = gobject.signalHandlersDisconnectMatched(
            tab.getSplitTree().as(gobject.Object),
            .{ .data = true },
            0,
            0,
            null,
            null,
            self,
        );

        // Remove the tree handlers
        if (tab.getSurfaceTree()) |tree| {
            self.disconnectSurfaceHandlers(tree);
        }
    }

    fn tabViewCreateWindow(
        _: *adw.TabView,
        _: *Self,
    ) callconv(.c) *adw.TabView {
        // Create a new window without creating a new tab.
        const win = gobject.ext.newInstance(
            Self,
            .{
                .application = Application.default(),
            },
        );

        // We have to show it otherwise it'll just be hidden.
        gtk.Window.present(win.as(gtk.Window));

        // Get our tab view
        return win.private().tab_view;
    }

    fn tabCloseRequest(
        tab: *Tab,
        self: *Self,
    ) callconv(.c) void {
        const priv = self.private();
        const page = priv.tab_view.getPage(tab.as(gtk.Widget));
        // TODO: connect close page handler to tab to check for confirmation
        priv.tab_view.closePage(page);
    }

    fn tabViewNPages(
        _: *adw.TabView,
        _: *gobject.ParamSpec,
        self: *Self,
    ) callconv(.c) void {
        const priv = self.private();
        if (priv.tab_view.getNPages() == 0) {
            // If we have no pages left then we want to close window.

            // If the tab overview is open, then we don't close the window
            // because its a rather abrupt experience. This also fixes an
            // issue where dragging out the last tab in the tab overview
            // won't cause Ghostty to exit.
            if (priv.tab_overview.getOpen() != 0) return;

            self.as(gtk.Window).close();
        }
    }
    fn setupTabMenu(
        _: *adw.TabView,
        page: ?*adw.TabPage,
        self: *Self,
    ) callconv(.c) void {
        self.private().context_menu_page = page;
    }

    fn surfaceClipboardWrite(
        _: *Surface,
        clipboard_type: apprt.Clipboard,
        _: [*:0]const u8,
        cleared: bool,
        self: *Self,
    ) callconv(.c) void {
        // We only toast for the standard clipboard.
        if (clipboard_type != .standard) return;

        // We only toast if configured to
        const priv = self.private();
        const config_obj = priv.config orelse return;
        const config = config_obj.get();
        if (!config.@"app-notifications".@"clipboard-copy") {
            return;
        }

        if (!cleared)
            self.addToast(i18n._("Copied to clipboard"))
        else
            self.addToast(i18n._("Cleared clipboard"));
    }

    fn surfaceMenu(
        _: *Surface,
        self: *Self,
    ) callconv(.c) void {
        self.syncActions();
    }

    fn surfacePresentRequest(
        surface: *Surface,
        self: *Self,
    ) callconv(.c) void {
        // Verify that this surface is actually in this window.
        {
            const surface_window = ext.getAncestor(
                Self,
                surface.as(gtk.Widget),
            ) orelse {
                log.warn(
                    "present request called for non-existent surface",
                    .{},
                );
                return;
            };
            if (surface_window != self) {
                log.warn(
                    "present request called for surface in different window",
                    .{},
                );
                return;
            }
        }

        // Get the tab for this surface.
        const tab = ext.getAncestor(
            Tab,
            surface.as(gtk.Widget),
        ) orelse {
            log.warn("present request surface not found", .{});
            return;
        };

        // Get the page that contains this tab
        const priv = self.private();
        const tab_view = priv.tab_view;
        const page = tab_view.getPage(tab.as(gtk.Widget));
        tab_view.setSelectedPage(page);

        // Grab focus
        surface.grabFocus();

        // Bring the window to the front.
        self.as(gtk.Window).present();
    }

    fn surfaceToggleFullscreen(
        surface: *Surface,
        self: *Self,
    ) callconv(.c) void {
        _ = surface;
        if (self.as(gtk.Window).isFullscreen() != 0) {
            self.as(gtk.Window).unfullscreen();
        } else {
            self.as(gtk.Window).fullscreen();
        }

        // We react to the changes in the propFullscreen callback
    }

    fn surfaceToggleMaximize(
        surface: *Surface,
        self: *Self,
    ) callconv(.c) void {
        _ = surface;
        if (self.as(gtk.Window).isMaximized() != 0) {
            self.as(gtk.Window).unmaximize();
        } else {
            self.as(gtk.Window).maximize();
        }

        // We react to the changes in the propMaximized callback
    }

    fn surfaceInit(
        surface: *Surface,
        self: *Self,
    ) callconv(.c) void {
        const priv = self.private();

        // Make sure we init only once
        if (priv.surface_init) return;
        priv.surface_init = true;

        // Setup our default and minimum size.
        if (surface.getDefaultSize()) |size| {
            self.as(gtk.Window).setDefaultSize(
                @intCast(size.width),
                @intCast(size.height),
            );
        }
        if (surface.getMinSize()) |size| {
            self.as(gtk.Widget).setSizeRequest(
                @intCast(size.width),
                @intCast(size.height),
            );
        }
    }

    fn tabSplitTreeChanged(
        _: *SplitTree,
        old_tree: ?*const Surface.Tree,
        new_tree: ?*const Surface.Tree,
        self: *Self,
    ) callconv(.c) void {
        if (old_tree) |tree| {
            self.disconnectSurfaceHandlers(tree);
        }

        if (new_tree) |tree| {
            self.connectSurfaceHandlers(tree);
        }
    }

    fn actionAbout(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Self,
    ) callconv(.c) void {
        const name = "Ghostty";
        const icon = "com.mitchellh.ghostty";
        const website = "https://ghostty.org";

        adw.showAboutDialog(
            self.as(gtk.Widget),
            "application-name",
            name,
            "developer-name",
            i18n._("Ghostty Developers"),
            "application-icon",
            icon,
            "version",
            build_config.version_string.ptr,
            "issue-url",
            "https://github.com/ghostty-org/ghostty/issues",
            "website",
            website,
            @as(?*anyopaque, null),
        );
    }

    fn actionClose(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Self,
    ) callconv(.c) void {
        self.as(gtk.Window).close();
    }

    fn actionCloseTab(
        _: *gio.SimpleAction,
        param_: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        const param = param_ orelse {
            log.warn("win.close-tab called without a parameter", .{});
            return;
        };

        var str: ?[*:0]const u8 = null;
        param.get("&s", &str);

        const mode = std.meta.stringToEnum(
            input.Binding.Action.CloseTabMode,
            std.mem.span(
                str orelse {
                    log.warn("invalid mode provided to win.close-tab", .{});
                    return;
                },
            ),
        ) orelse {
            log.warn("invalid mode provided to win.close-tab: {s}", .{str.?});
            return;
        };

        self.performBindingAction(.{ .close_tab = mode });
    }

    fn actionNewWindow(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        self.performBindingAction(.new_window);
    }

    fn actionNewTab(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        self.performBindingAction(.new_tab);
    }

    fn actionPromptContextTabTitle(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Self,
    ) callconv(.c) void {
        const priv = self.private();
        const page = priv.context_menu_page orelse return;
        const child = page.getChild();
        const tab = gobject.ext.cast(Tab, child) orelse return;
        tab.promptTabTitle();
    }

    fn actionPromptContextTabColor(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Self,
    ) callconv(.c) void {
        const page = self.private().context_menu_page orelse return;
        const tab = gobject.ext.cast(Tab, page.getChild()) orelse return;
        self.promptTabColor(tab);
    }

    /// Adwaita menus omit GMenu icons; use a dialog of swatch buttons instead.
    fn promptTabColor(_: *Self, tab: *Tab) void {
        const dialog = TabColorDialog.new(tab);
        dialog.present(tab.as(gtk.Widget));
    }

    fn actionPromptSurfaceTitle(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        self.performBindingAction(.prompt_surface_title);
    }

    fn actionPromptTabTitle(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        self.performBindingAction(.prompt_tab_title);
    }

    fn actionPromptWindowTitle(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        self.performBindingAction(.prompt_window_title);
    }

    fn actionSplitRight(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        self.performBindingAction(.{ .new_split = .right });
    }

    fn actionSplitLeft(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        self.performBindingAction(.{ .new_split = .left });
    }

    fn actionSplitUp(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        self.performBindingAction(.{ .new_split = .up });
    }

    fn actionSplitDown(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        self.performBindingAction(.{ .new_split = .down });
    }

    fn actionCopy(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        self.performBindingAction(.{ .copy_to_clipboard = .mixed });
    }

    fn actionPaste(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        self.performBindingAction(.paste_from_clipboard);
    }

    fn actionReset(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        self.performBindingAction(.reset);
    }

    fn actionClear(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        self.performBindingAction(.clear_screen);
    }

    fn actionRingBell(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        const priv = self.private();
        const config = if (priv.config) |v| v.get() else return;

        if (config.@"bell-features".system) system: {
            const native = self.as(gtk.Native).getSurface() orelse {
                log.warn("unable to get native surface from window", .{});
                break :system;
            };
            native.beep();
        }

        if (config.@"bell-features".attention) attention: {
            // Dont set urgency if the window is already active.
            if (self.as(gtk.Window).isActive() != 0) break :attention;

            // Request user attention
            self.winproto().setUrgent(true) catch |err| {
                log.warn("winproto failed to set urgency={}", .{err});
            };
        }
    }

    /// Toggle the command palette.
    ///
    /// TODO: accept the surface that toggled the command palette as a parameter
    fn toggleCommandPalette(self: *Window) void {
        const priv = self.private();

        // Get a reference to a command palette. First check the weak reference
        // that we save to see if we already have one stored. If we don't then
        // create a new one.
        const command_palette = priv.command_palette.get() orelse command_palette: {
            // Create a fresh command palette.
            const command_palette = CommandPalette.new();

            // Synchronize our config to the command palette's config.
            _ = gobject.Object.bindProperty(
                self.as(gobject.Object),
                "config",
                command_palette.as(gobject.Object),
                "config",
                .{ .sync_create = true },
            );

            // Listen to the activate signal to know if the user selected an option in
            // the command palette.
            _ = CommandPalette.signals.trigger.connect(
                command_palette,
                *Window,
                signalCommandPaletteTrigger,
                self,
                .{},
            );

            // Save a weak reference to the command palette. We use a weak reference to avoid
            // reference counting cycles that might cause problems later.
            priv.command_palette.set(command_palette);

            break :command_palette command_palette;
        };
        defer command_palette.unref();

        // Tell the command palette to toggle itself. If the dialog gets
        // presented (instead of hidden) it will be modal over our window.
        command_palette.toggle(self);
    }

    // React to a signal from a command palette asking an action to be performed.
    fn signalCommandPaletteTrigger(_: *CommandPalette, action: *const input.Binding.Action, self: *Self) callconv(.c) void {
        // If the activation actually has an action, perform it.
        self.performBindingAction(action.*);
    }

    /// React to a GTK action requesting that the command palette be toggled.
    fn actionToggleCommandPalette(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        // TODO: accept the surface that toggled the command palette as a
        // parameter
        self.toggleCommandPalette();
    }

    /// Toggle the Ghostty inspector for the active surface.
    fn toggleInspector(self: *Self) void {
        const surface = self.getActiveSurface() orelse return;
        _ = surface.controlInspector(.toggle);
    }

    /// React to a GTK action requesting that the Ghostty inspector be toggled.
    fn actionToggleInspector(
        _: *gio.SimpleAction,
        _: ?*glib.Variant,
        self: *Window,
    ) callconv(.c) void {
        // TODO: accept the surface that toggled the command palette as a
        // parameter
        self.toggleInspector();
    }

    const C = Common(Self, Private);
    pub const as = C.as;
    pub const ref = C.ref;
    pub const unref = C.unref;
    const private = C.private;

    pub const Class = extern struct {
        parent_class: Parent.Class,
        var parent: *Parent.Class = undefined;
        pub const Instance = Self;

        fn init(class: *Class) callconv(.c) void {
            gobject.ext.ensureType(DebugWarning);
            gobject.ext.ensureType(SplitTree);
            gobject.ext.ensureType(Surface);
            gobject.ext.ensureType(Tab);
            gobject.ext.ensureType(TabColorDialog);
            gtk.Widget.Class.setTemplateFromResource(
                class.as(gtk.Widget.Class),
                comptime gresource.blueprint(.{
                    .major = 1,
                    .minor = 4,
                    .name = "window",
                }),
            );

            // Properties
            gobject.ext.registerProperties(class, &.{
                properties.@"active-surface".impl,
                properties.config.impl,
                properties.debug.impl,
                properties.@"headerbar-visible".impl,
                properties.@"quick-terminal".impl,
                properties.@"tabs-autohide".impl,
                properties.@"tabs-inverted".impl,
                properties.@"tabs-visible".impl,
                properties.@"tabs-wide".impl,
                properties.@"toolbar-style".impl,
                properties.@"titlebar-style".impl,
                properties.@"title-override".impl,
            });

            // Bindings
            class.bindTemplateChildPrivate("tab_overview", .{});
            class.bindTemplateChildPrivate("tab_bar", .{});
            class.bindTemplateChildPrivate("tab_view", .{});
            class.bindTemplateChildPrivate("toolbar", .{});
            class.bindTemplateChildPrivate("toast_overlay", .{});

            // Template Callbacks
            class.bindTemplateCallback("realize", &windowRealize);
            class.bindTemplateCallback("new_tab", &btnNewTab);
            class.bindTemplateCallback("overview_create_tab", &tabOverviewCreateTab);
            class.bindTemplateCallback("overview_notify_open", &tabOverviewOpen);
            class.bindTemplateCallback("close_request", &windowCloseRequest);
            class.bindTemplateCallback("close_page", &tabViewClosePage);
            class.bindTemplateCallback("page_attached", &tabViewPageAttached);
            class.bindTemplateCallback("page_detached", &tabViewPageDetached);
            class.bindTemplateCallback("setup_tab_menu", &setupTabMenu);
            class.bindTemplateCallback("tab_create_window", &tabViewCreateWindow);
            class.bindTemplateCallback("notify_n_pages", &tabViewNPages);
            class.bindTemplateCallback("notify_selected_page", &tabViewSelectedPage);
            class.bindTemplateCallback("notify_config", &propConfig);
            class.bindTemplateCallback("notify_fullscreened", &propFullscreened);
            class.bindTemplateCallback("notify_is_active", &propIsActive);
            class.bindTemplateCallback("notify_maximized", &propMaximized);
            class.bindTemplateCallback("notify_menu_active", &propMenuActive);
            class.bindTemplateCallback("notify_quick_terminal", &propQuickTerminal);
            class.bindTemplateCallback("notify_scale_factor", &propScaleFactor);
            class.bindTemplateCallback("titlebar_style_is_tabs", &closureTitlebarStyleIsTab);
            class.bindTemplateCallback("computed_title", &closureTitle);
            class.bindTemplateCallback("computed_subtitle", &closureSubtitle);

            // Virtual methods
            gobject.Object.virtual_methods.dispose.implement(class, &dispose);
            gobject.Object.virtual_methods.finalize.implement(class, &finalize);
        }

        pub const as = C.Class.as;
        pub const bindTemplateChildPrivate = C.Class.bindTemplateChildPrivate;
        pub const bindTemplateCallback = C.Class.bindTemplateCallback;
    };
};

fn restoredTabPosition(position: c_int, pinned: bool, n_pinned: c_int, n_pages: c_int) c_int {
    return if (pinned) @min(position, n_pinned) else std.math.clamp(position, n_pinned, n_pages);
}

test "restored tab position" {
    const testing = std.testing;
    for ([_]struct {
        position: c_int,
        pinned: bool,
        n_pinned: c_int,
        n_pages: c_int,
        expected: c_int,
    }{
        .{ .position = 1, .pinned = true, .n_pinned = 2, .n_pages = 4, .expected = 1 },
        .{ .position = 3, .pinned = true, .n_pinned = 1, .n_pages = 4, .expected = 1 },
        .{ .position = 2, .pinned = true, .n_pinned = 0, .n_pages = 2, .expected = 0 },
        .{ .position = 1, .pinned = true, .n_pinned = 0, .n_pages = 0, .expected = 0 },
        .{ .position = 2, .pinned = false, .n_pinned = 1, .n_pages = 4, .expected = 2 },
        .{ .position = 3, .pinned = false, .n_pinned = 1, .n_pages = 2, .expected = 2 },
        .{ .position = 0, .pinned = false, .n_pinned = 2, .n_pages = 4, .expected = 2 },
        .{ .position = 3, .pinned = false, .n_pinned = 0, .n_pages = 0, .expected = 0 },
    }) |case| {
        try testing.expectEqual(case.expected, restoredTabPosition(
            case.position,
            case.pinned,
            case.n_pinned,
            case.n_pages,
        ));
    }
}
