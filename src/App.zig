//! App is the primary GUI application for ghostty. This builds the window,
//! sets up the renderer, etc. The primary run loop is started by calling
//! the "run" function.
const App = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const apprt = @import("apprt.zig");
const Surface = @import("Surface.zig");
const input = @import("input.zig");
const configpkg = @import("config.zig");
const Config = configpkg.Config;
const BlockingQueue = @import("datastruct/main.zig").BlockingQueue;
const renderer = @import("renderer.zig");
const font = @import("font/main.zig");
const global = @import("global.zig");

const log = std.log.scoped(.app);

const SurfaceList = std.ArrayList(*apprt.Surface);

/// General purpose allocator
alloc: Allocator,

/// The list of surfaces that are currently active.
surfaces: SurfaceList,

/// This is true if the app that Ghostty is in is focused. This may
/// mean that no surfaces (terminals) are focused but the app is still
/// focused, i.e. may an about window. On macOS, this concept is known
/// as the "active" app while focused windows are known as the
/// "main" window.
///
/// This is used to determine if keyboard shortcuts that are non-global
/// should be processed. If the app is not focused, then we don't want
/// to process keyboard shortcuts that are not global.
///
/// This defaults to true since we assume that the app is focused when
/// Ghostty is initialized but a well behaved apprt should call
/// focusEvent to set this to the correct value right away.
focused: bool = true,

/// The last focused surface. This surface may not be valid;
/// you must always call hasSurface to validate it.
focused_surface: ?*Surface = null,

/// The mailbox that can be used to send this thread messages. Note
/// this is a blocking queue so if it is full you will get errors (or block).
mailbox: Mailbox.Queue,

/// Messages a `TeardownDrain` took off the mailbox while a surface was
/// being torn down. They're older than anything still in the mailbox, so
/// they're handled first. Only the app thread touches this, except while
/// a `TeardownDrain` is running, when only the drain's thread does.
deferred: std.ArrayList(Message) = .empty,

/// The set of font GroupCache instances shared by surfaces with the
/// same font configuration.
font_grid_set: font.SharedGridSet,

/// The app-scoped render device, shared by the renderers of all surfaces.
device: ?*renderer.Device,

// Used to rate limit desktop notifications. Some platforms (notably macOS) will
// run out of resources if desktop notifications are sent too fast and the OS
// will kill Ghostty.
last_notification_time: ?std.Io.Timestamp = null,
last_notification_digest: u64 = 0,

/// The conditional state of the configuration. See the equivalent field
/// in the Surface struct for more information. In this case, this applies
/// to the app-level config and as a default for new surfaces.
config_conditional_state: configpkg.ConditionalState,

/// Set to false once we've created at least one surface. This
/// never goes true again. This can be used by surfaces to determine
/// if they are the first surface.
first: bool = true,

pub const CreateError = Allocator.Error || font.SharedGridSet.InitError;

/// Create a new app instance. This returns a stable pointer to the app
/// instance which is required for callbacks.
pub fn create(alloc: Allocator) CreateError!*App {
    var app = try alloc.create(App);
    errdefer alloc.destroy(app);
    try app.init(alloc);

    // If font discovery supports warmup, then we call it. Some font
    // mechanisms (e.g. CoreText) have a multi-millisecond one-time cost
    // on startup.
    if (comptime @hasDecl(font.Discover, "warmup")) {
        if (std.Thread.spawn(
            .{},
            font.Discover.warmup,
            .{},
        )) |thr| thr.detach() else |err| {
            log.warn("font warmup thread spawn failed err={}", .{err});
        }
    }

    // Same for the renderer's graphics API (e.g. Metal), which pays
    // one-time framework initialization costs on first use.
    if (comptime @hasDecl(renderer.Device, "warmup")) {
        if (std.Thread.spawn(
            .{},
            renderer.Device.warmup,
            .{},
        )) |thr| thr.detach() else |err| {
            log.warn("renderer warmup thread spawn failed err={}", .{err});
        }
    }

    return app;
}

/// Initialize the main app instance. This creates the main window, sets
/// up the renderer state, compiles the shaders, etc. This is the primary
/// "startup" logic.
///
/// After calling this function, well behaved apprts should then call
/// `focusEvent` to set the initial focus state of the app.
pub fn init(
    self: *App,
    alloc: Allocator,
) CreateError!void {
    var font_grid_set = try font.SharedGridSet.init(alloc);
    errdefer font_grid_set.deinit();

    self.* = .{
        .alloc = alloc,
        .surfaces = .empty,
        .mailbox = .{},
        .font_grid_set = font_grid_set,
        .device = null,
        .config_conditional_state = .{},
    };
}

pub fn deinit(self: *App) void {
    // Clean up all our surfaces
    for (self.surfaces.items) |surface| surface.deinit();
    self.surfaces.deinit(self.alloc);

    // Clean up our font group cache
    // We should have zero items in the grid set at this point because
    // destroy only gets called when the app is shutting down and this
    // should gracefully close all surfaces.
    assert(self.font_grid_set.count() == 0);
    self.font_grid_set.deinit();

    // Free what's left in the mailbox and what surface teardowns set
    // aside. All surfaces are gone, so nothing else can be pushed.
    for (self.deferred.items) |*message| message.deinit();
    self.deferred.deinit(self.alloc);
    while (self.mailbox.pop(global.io())) |message| message.deinit();

    // Clean up our render device. This must happen after all surfaces
    // are gone since their renderers borrow it.
    if (self.device) |dev| dev.deinit(self.alloc);
}

pub fn destroy(self: *App) void {
    // Deinitialize the app
    self.deinit();

    // Free the app memory
    self.alloc.destroy(self);
}

/// Tick ticks the app loop. This will drain our mailbox and process those
/// events. This should be called by the application runtime on every loop
/// tick.
pub fn tick(self: *App, rt_app: *apprt.App) !void {
    // Drain our mailbox
    try self.drainMailbox(rt_app);
}

/// Update the configuration associated with the app. This can only be
/// called from the main thread. The caller owns the config memory. The
/// memory can be freed immediately when this returns.
pub fn updateConfig(self: *App, rt_app: *apprt.App, config: *const Config) !void {
    // Go through and update all of the surface configurations.
    for (self.surfaces.items) |surface| {
        try surface.core().handleMessage(.{ .change_config = config });
    }

    // Apply our conditional state. If we fail to apply the conditional state
    // then we log and attempt to move forward with the old config.
    // We only apply this to the app-level config because the surface
    // config applies its own conditional state.
    var applied_: ?configpkg.Config = config.changeConditionalState(
        self.config_conditional_state,
    ) catch |err| err: {
        log.warn("failed to apply conditional state to config err={}", .{err});
        break :err null;
    };
    defer if (applied_) |*c| c.deinit();
    const applied: *const configpkg.Config = if (applied_) |*c| c else config;

    // Notify the apprt that the app has changed configuration.
    _ = try rt_app.performAction(
        .app,
        .config_change,
        .{ .config = applied },
    );
}

/// Add an initialized surface. This is really only for the runtime
/// implementations to call and should NOT be called by general app users.
/// The surface must be from the pool.
pub fn addSurface(
    self: *App,
    rt_surface: *apprt.Surface,
) Allocator.Error!void {
    try self.surfaces.append(self.alloc, rt_surface);

    // Since we have non-zero surfaces, we can cancel the quit timer.
    // It is up to the apprt if there is a quit timer at all and if it
    // should be canceled.
    _ = rt_surface.rtApp().performAction(
        .app,
        .quit_timer,
        .stop,
    ) catch |err| {
        log.warn("error stopping quit timer err={}", .{err});
    };
}

/// Delete the surface from the known surface list. This will NOT call the
/// destructor or free the memory.
pub fn deleteSurface(self: *App, rt_surface: *apprt.Surface) void {
    // If this surface is the focused surface then we need to clear it.
    // There was a bug where we relied on hasSurface to return false and
    // just let focused surface be but the allocator was reusing addresses
    // after free and giving false positives, so we must clear it.
    if (self.focused_surface) |focused| {
        if (focused == rt_surface.core()) {
            self.focused_surface = null;
        }
    }

    var i: usize = 0;
    while (i < self.surfaces.items.len) {
        if (self.surfaces.items[i] == rt_surface) {
            _ = self.surfaces.swapRemove(i);
            continue;
        }

        i += 1;
    }

    // If we have no surfaces, we can start the quit timer. It is up to the
    // apprt to determine if this is necessary.
    if (self.surfaces.items.len == 0) _ = rt_surface.rtApp().performAction(
        .app,
        .quit_timer,
        .start,
    ) catch |err| {
        log.warn("error starting quit timer err={}", .{err});
    };
}

/// The last focused surface. This is only valid while on the main thread
/// before tick is called.
pub fn focusedSurface(self: *const App) ?*Surface {
    const surface = self.focused_surface orelse return null;
    if (!self.hasSurface(surface)) return null;
    return surface;
}

/// Returns true if confirmation is needed to quit the app. It is up to
/// the apprt to call this.
pub fn needsConfirmQuit(self: *const App) bool {
    for (self.surfaces.items) |v| {
        if (v.core().needsConfirmQuit()) return true;
    }

    return false;
}

/// Drain the mailbox.
fn drainMailbox(self: *App, rt_app: *apprt.App) !void {
    // Deferred messages are older than anything still in the mailbox, and
    // handling a message can tear down a surface and defer more, so check
    // them first on every pass to keep the messages in order.
    while (true) {
        const message = if (self.deferred.items.len > 0)
            self.deferred.orderedRemove(0)
        else
            self.mailbox.pop(global.io()) orelse return;
        if (!try self.processMessage(rt_app, message)) return;
    }
}

/// Process a single mailbox message. Returns false if draining should
/// stop.
fn processMessage(self: *App, rt_app: *apprt.App, message: Message) !bool {
    if (comptime std.log.logEnabled(.debug, .app)) {
        switch (message) {
            // these tend to be way too verbose for normal debugging
            else => log.debug("mailbox message={t}", .{message}),
        }
    }
    switch (message) {
        .open_config => |v| try self.performAction(
            rt_app,
            .{
                .open_config = switch (v) {
                    .os_open => .os_open,
                    .new_window => .new_window,
                },
            },
        ),
        .new_window => |msg| try self.newWindow(rt_app, msg),
        .surface_message => |msg| try self.surfaceMessage(msg.surface_id, msg.message),

        // If we're quitting, then we set the quit flag and stop
        // draining the mailbox immediately. This lets us defer
        // mailbox processing to the next tick so that the apprt
        // can try to quit as quickly as possible.
        .quit => {
            log.info("quit message received, short circuiting mailbox drain", .{});
            try self.performAction(rt_app, .quit);
            return false;
        },
    }

    return true;
}

pub fn focusSurface(self: *App, surface: *Surface) void {
    if (!self.hasSurface(surface)) return;
    self.focused_surface = surface;
}

/// Create a new window
pub fn newWindow(self: *App, rt_app: *apprt.App, msg: Message.NewWindow) !void {
    const target: apprt.Target = target: {
        const parent = msg.parent orelse break :target .app;
        if (self.hasSurface(parent)) break :target .{ .surface = parent };
        break :target .app;
    };

    _ = try rt_app.performAction(
        target,
        .new_window,
        {},
    );
}

/// Handle an app-level focus event. This should be called whenever
/// the focus state of the entire app containing Ghostty changes.
/// This is separate from surface focus events. See the `focused`
/// field for more information.
pub fn focusEvent(self: *App, focused: bool) void {
    // Prevent redundant focus events
    if (self.focused == focused) return;

    log.debug("focus event focused={}", .{focused});
    self.focused = focused;
}

/// Handle a key event at the app-scope. If this key event is used,
/// this will return true and the caller shouldn't continue processing
/// the event. If the event is not used, this will return false.
///
/// If the app currently has focus then all key events are processed.
/// If the app does not have focus then only global key events are
/// processed.
pub fn keyEvent(
    self: *App,
    rt_app: *apprt.App,
    event: input.KeyEvent,
) bool {
    switch (event.action) {
        // We don't care about key release events.
        .release => return false,

        // Continue processing key press events.
        .press, .repeat => {},
    }

    // Get the keybind entry for this event. We don't support key sequences
    // so we can look directly in the top-level set.
    const entry = rt_app.config.keybind.set.getEvent(event) orelse return false;
    const leaf: input.Binding.Set.GenericLeaf = switch (entry.value_ptr.*) {
        // Sequences aren't supported. Our configuration parser verifies
        // this for global keybinds but we may still get an entry for
        // a non-global keybind.
        .leader => return false,

        // Leaf entries are good
        inline .leaf, .leaf_chained => |leaf| leaf.generic(),
    };
    const actions: []const input.Binding.Action = leaf.actionsSlice();
    assert(actions.len > 0);

    // If we aren't focused, then we only process global keybinds.
    if (!self.focused and !leaf.flags.global) return false;

    // Global keybinds are done using performAll so that they
    // can target all surfaces too.
    if (leaf.flags.global) {
        self.performAllChainedAction(rt_app, actions);
        return true;
    }

    // Must be focused to process non-global keybinds
    assert(self.focused);
    assert(!leaf.flags.global);

    // If we are focused, then we process keybinds only if they are
    // app-scoped. Otherwise, we do nothing. Surface-scoped should
    // be processed by Surface.keyEvent. For chained actions, all
    // actions must be app-scoped.
    for (actions) |action| if (action.scoped(.app) == null) return false;
    for (actions) |action| {
        self.performAction(
            rt_app,
            action.scoped(.app).?,
        ) catch |err| {
            log.warn("error performing app keybind action action={s} err={}", .{
                @tagName(action),
                err,
            });
        };
    }

    return true;
}

/// Call to notify Ghostty that the color scheme for the app has changed.
/// "Color scheme" in this case refers to system themes such as "light/dark".
pub fn colorSchemeEvent(
    self: *App,
    rt_app: *apprt.App,
    scheme: apprt.ColorScheme,
) !void {
    const new_scheme: configpkg.ConditionalState.Theme = switch (scheme) {
        .light => .light,
        .dark => .dark,
    };

    // If our scheme didn't change, then we don't do anything.
    if (self.config_conditional_state.theme == new_scheme) return;

    // Setup our conditional state which has the current color theme.
    self.config_conditional_state.theme = new_scheme;

    // Request our configuration be reloaded because the new scheme may
    // impact the colors of the app.
    _ = try rt_app.performAction(
        .app,
        .reload_config,
        .{ .soft = true },
    );
}

/// Perform a binding action. This only accepts actions that are scoped
/// to the app. Callers can use performAllAction to perform any action
/// and any non-app-scoped actions will be performed on all surfaces.
pub fn performAction(
    self: *App,
    rt_app: *apprt.App,
    action: input.Binding.Action.Scoped(.app),
) !void {
    switch (action) {
        .unbind => unreachable,
        .ignore => {},
        .quit => _ = try rt_app.performAction(.app, .quit, {}),
        .new_window => _ = try self.newWindow(rt_app, .{ .parent = null }),
        .open_config => |v| _ = try rt_app.performAction(
            .app,
            .open_config,
            switch (v) {
                .os_open => .os_open,
                .new_window => .new_window,
            },
        ),
        .reload_config => _ = try rt_app.performAction(.app, .reload_config, .{}),
        .set_window_theme => |v| _ = try rt_app.performAction(
            .app,
            .set_window_theme,
            switch (v) {
                .config => .config,
                .system => .system,
                .light => .light,
                .dark => .dark,
            },
        ),
        .close_all_windows => _ = try rt_app.performAction(.app, .close_all_windows, {}),
        .toggle_quick_terminal => _ = try rt_app.performAction(.app, .toggle_quick_terminal, {}),
        .toggle_visibility => _ = try rt_app.performAction(.app, .toggle_visibility, {}),
        .check_for_updates => _ = try rt_app.performAction(.app, .check_for_updates, {}),
        .show_gtk_inspector => _ = try rt_app.performAction(.app, .show_gtk_inspector, {}),
        .undo => _ = try rt_app.performAction(.app, .undo, {}),

        .redo => _ = try rt_app.performAction(.app, .redo, {}),
    }
}

/// Performs a chained action. We will continue executing each action
/// even if there is a failure in a prior action.
pub fn performAllChainedAction(
    self: *App,
    rt_app: *apprt.App,
    actions: []const input.Binding.Action,
) void {
    for (actions) |action| {
        self.performAllAction(rt_app, action) catch |err| {
            log.warn("error performing chained action action={s} err={}", .{
                @tagName(action),
                err,
            });
        };
    }
}

/// Perform an app-wide binding action. If the action is surface-specific
/// then it will be performed on all surfaces. To perform only app-scoped
/// actions, use performAction.
pub fn performAllAction(
    self: *App,
    rt_app: *apprt.App,
    action: input.Binding.Action,
) !void {
    switch (action.scope()) {
        // App-scoped actions are handled by the app so that they aren't
        // repeated for each surface (since each surface forwards
        // app-scoped actions back up).
        .app => try self.performAction(
            rt_app,
            action.scoped(.app).?, // asserted through the scope match
        ),

        // Surface-scoped actions are performed on all surfaces. Errors
        // are logged but processing continues.
        .surface => for (self.surfaces.items) |surface| {
            _ = surface.core().performBindingAction(action) catch |err| {
                log.warn("error performing binding action on surface id={x} err={}", .{
                    surface.core().id,
                    err,
                });
            };
        },
    }
}

/// Handle a surface message
fn surfaceMessage(self: *App, surface_id: u64, msg: apprt.surface.Message) !void {
    // The surface may have closed before we handled the message.
    const surface = self.findSurfaceByID(surface_id) orelse {
        msg.deinit();
        return;
    };
    try surface.handleMessage(msg);
}

fn hasSurface(self: *const App, surface: *const Surface) bool {
    for (self.surfaces.items) |v| {
        if (v.core() == surface) return true;
    }

    return false;
}

/// Search for a surface by a 64 bit unique ID.
pub fn findSurfaceByID(self: *const App, id: u64) ?*Surface {
    for (self.surfaces.items) |v| {
        const surface: *Surface = v.core();
        if (surface.id == id) return surface;
    }

    return null;
}

/// The message types that can be sent to the app thread.
pub const Message = union(enum) {
    // Open the configuration file
    open_config: OpenConfig,

    /// Create a new terminal window.
    new_window: NewWindow,

    /// Quit
    quit: void,

    /// A message for a specific surface. The surface may be freed, and its
    /// address reused, before the message is handled.
    surface_message: struct {
        surface_id: u64,
        message: apprt.surface.Message,
    },

    /// Free resources owned by a message that will not be handled.
    /// The message is invalid after this call.
    pub fn deinit(self: *const Message) void {
        switch (self.*) {
            .surface_message => |msg| msg.message.deinit(),
            .open_config, .new_window, .quit => {},
        }
    }

    const NewWindow = struct {
        /// The parent surface. It must be alive when the message is
        /// handled, so only set it when calling `newWindow` directly. A
        /// message in the mailbox can outlive its surface, and the
        /// surface's address can be reused by a new one.
        parent: ?*Surface = null,
    };

    pub const OpenConfig = enum {
        /// Open the config in the OS default editor.
        os_open,
        /// Open the config in a new window using $EDITOR or $VISUAL
        new_window,
    };
};

/// Mailbox is the way that other threads send the app thread messages.
pub const Mailbox = struct {
    /// The type used for sending messages to the app thread.
    pub const Queue = BlockingQueue(Message, 64);

    rt_app: *apprt.App,
    mailbox: *Queue,

    /// Send a message to the surface.
    pub fn push(self: Mailbox, msg: Message, timeout: Queue.Timeout) Queue.Size {
        const result = self.mailbox.push(global.io(), msg, timeout);

        // Wake up our app loop
        self.rt_app.wakeup();

        return result;
    }
};

/// Keeps the mailbox moving while a surface joins its threads.
///
/// The app thread is the only consumer of the mailbox, and it's also the
/// thread that tears surfaces down. A surface's search, renderer and IO
/// threads can all be blocked pushing into a full mailbox, so if the app
/// thread simply joined them nothing would ever make room and the join
/// would never return (#14245). While this runs, another thread takes
/// messages off the mailbox and sets them aside in `deferred`, and the
/// app thread handles them ahead of the rest of the mailbox. If the
/// teardown happened inside a tick, that's later in the same tick;
/// otherwise every one of them was pushed with a wakeup, so the next
/// tick is already on its way.
///
/// Messages for the surface being torn down are kept too. Its apprt
/// removes it from `surfaces` before tearing it down, so by the time
/// they're handled `surfaceMessage` can't find it and frees them.
pub const TeardownDrain = Mailbox.Queue.DrainThread(
    *App,
    deferMessage,
    "app-drain",
);

/// Return a `TeardownDrain` for the app's mailbox. It isn't started.
pub fn teardownDrain(self: *App) TeardownDrain {
    return .{ .queue = &self.mailbox, .context = self };
}

/// Set a message a `TeardownDrain` took off the mailbox aside in
/// `deferred`.
fn deferMessage(self: *App, message: Message) void {
    self.deferred.append(self.alloc, message) catch |err| {
        log.warn("dropping app message during surface teardown err={}", .{err});
        message.deinit();
    };
}

// Wasm API.
pub const Wasm = if (!builtin.target.isWasm()) struct {} else struct {
    const wasm = @import("os/wasm.zig");
    const alloc = wasm.alloc;

    // export fn app_new(config: *Config) ?*App {
    //     return app_new_(config) catch |err| { log.err("error initializing app err={}", .{err});
    //         return null;
    //     };
    // }
    //
    // fn app_new_(config: *Config) !*App {
    //     const app = try App.create(alloc, config);
    //     errdefer app.destroy();
    //
    //     const result = try alloc.create(App);
    //     result.* = app;
    //     return result;
    // }
    //
    // export fn app_free(ptr: ?*App) void {
    //     if (ptr) |v| {
    //         v.destroy();
    //         alloc.destroy(v);
    //     }
    // }
};

test "TeardownDrain keeps every message in order" {
    const testing = std.testing;
    if (builtin.single_threaded) return error.SkipZigTest;
    const io = global.io();
    const capacity = @typeInfo(@FieldType(Mailbox.Queue, "data")).array.len;

    // Only the fields the drain touches are set up.
    var app: App = undefined;
    app.alloc = testing.allocator;
    app.mailbox = .{};
    app.deferred = .empty;
    defer {
        for (app.deferred.items) |*message| message.deinit();
        app.deferred.deinit(app.alloc);
    }

    // Too long for the small variant, so these pwd changes are allocated,
    // and testing.allocator reports them if they leak.
    const pwd: [apprt.surface.Message.WriteReq.Small.Max + 1]u8 = @splat('/');

    // Fill the mailbox with messages for two surfaces and the app.
    for (0..capacity) |i| {
        const message: Message = switch (i % 3) {
            0 => .{ .surface_message = .{ .surface_id = 1, .message = .ring_bell } },
            1 => .{ .new_window = .{} },
            else => .{ .surface_message = .{
                .surface_id = 2,
                .message = .{ .pwd_change = try .init(testing.allocator, @as([]const u8, &pwd)) },
            } },
        };
        try testing.expect(app.mailbox.push(io, message, .instant) > 0);
    }

    // What the closing surface's IO thread does in #14245: block pushing
    // into a mailbox nobody is draining.
    const S = struct {
        fn producer(mailbox: *Mailbox.Queue) void {
            _ = mailbox.push(global.io(), .{ .surface_message = .{
                .surface_id = 1,
                .message = .ring_bell,
            } }, .forever);
            _ = mailbox.push(global.io(), .quit, .forever);
        }
    };
    const thread = try std.Thread.spawn(.{}, S.producer, .{&app.mailbox});

    var drain = app.teardownDrain();
    drain.start(io);
    thread.join();
    drain.finish();

    // Everything was taken off the mailbox and kept, in order.
    try testing.expect(app.mailbox.pop(io) == null);
    const kept = app.deferred.items;
    try testing.expectEqual(capacity + 2, kept.len);
    for (kept[0..capacity], 0..) |message, i| switch (i % 3) {
        0 => try testing.expect(message.surface_message.surface_id == 1),
        1 => try testing.expect(message == .new_window),
        else => try testing.expect(message.surface_message.message == .pwd_change),
    };
    try testing.expect(kept[capacity].surface_message.surface_id == 1);
    try testing.expect(kept[capacity + 1] == .quit);
}

test "a deferred message for a torn-down surface is freed when handled" {
    const testing = std.testing;

    // surfaceMessage reaches into the app runtime's surfaces, which the
    // none runtime doesn't have.
    if (comptime apprt.runtime == apprt.none) return error.SkipZigTest;

    // Only the fields surfaceMessage touches are set up. No surfaces, as
    // after the one the message was for has been torn down.
    var app: App = undefined;
    app.surfaces = .empty;

    // Allocated, so testing.allocator reports it if it leaks.
    const pwd: [apprt.surface.Message.WriteReq.Small.Max + 1]u8 = @splat('/');
    try app.surfaceMessage(1, .{
        .pwd_change = try .init(testing.allocator, @as([]const u8, &pwd)),
    });
}
