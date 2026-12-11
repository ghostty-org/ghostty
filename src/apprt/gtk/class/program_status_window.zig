//! A window that lists the program status records (OSC 7501) of every
//! surface, as a tree.
//!
//! Each top level row is a surface that has records. A surface's root
//! record, the one a program reports without an id, is shown on the
//! surface's own row, and the records with ids are its children.
//!
//! When a surface's records change but the tree keeps its shape, as it
//! does while a program reports progress, the rows are updated in place.
//! Rebuilding them would replace the widgets under the pointer many times
//! a second and lose the user's clicks. When records come or go, the
//! surface's rows are rebuilt, keeping the rows the user collapsed
//! collapsed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

const adw = @import("adw");
const gdk = @import("gdk");
const gio = @import("gio");
const gobject = @import("gobject");
const gtk = @import("gtk");

const build_config = @import("../../../build_config.zig");
const i18n = @import("../../../os/i18n.zig");
const CoreSurface = @import("../../../Surface.zig");
const gresource = @import("../build/gresource.zig");
const Common = @import("../class.zig").Common;
const Application = @import("application.zig").Application;
const Surface = @import("surface.zig").Surface;
const WeakRef = @import("../weak_ref.zig").WeakRef;
const ProgramStatus = @import("../program_status.zig");

const log = std.log.scoped(.gtk_ghostty_program_status_window);

/// How often an indeterminate progress bar pulses, matching the progress
/// bars on the surfaces.
const progress_pulse_ms = 200;

pub const ProgramStatusWindow = extern struct {
    const Self = @This();
    parent_instance: Parent,
    pub const Parent = adw.ApplicationWindow;
    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "GhosttyProgramStatusWindow",
        .instanceInit = &init,
        .classInit = &Class.init,
        .parent_class = &Class.parent,
        .private = .{ .Type = Private, .offset = &Private.offset },
    });

    const Private = struct {
        /// One `Node` per surface that has records.
        roots: *gio.ListStore,

        /// The tree of `Node`s that the view shows.
        model: *gtk.TreeListModel,

        // Template bindings
        stack: *gtk.Stack,
        view: *gtk.ListView,

        pub var offset: c_int = 0;
    };

    //---------------------------------------------------------------
    // Virtual Methods

    fn init(self: *Self, _: *Class) callconv(.c) void {
        gtk.Widget.initTemplate(self.as(gtk.Widget));

        if (comptime build_config.is_debug) {
            self.as(gtk.Widget).addCssClass("devel");
        }
        self.as(gtk.Window).setIconName(build_config.bundle_id);

        const priv = self.private();
        priv.roots = gio.ListStore.new(Node.getGObjectType());

        // The tree list model and the selection each take ownership of
        // the model they are given, so give them references of their own.
        _ = priv.roots.as(gobject.Object).ref();
        priv.model = gtk.TreeListModel.new(
            priv.roots.as(gio.ListModel),
            @intFromBool(false),
            @intFromBool(true),
            &createChildren,
            null,
            null,
        );
        _ = priv.model.as(gobject.Object).ref();
        const selection = gtk.SingleSelection.new(
            priv.model.as(gio.ListModel),
        );
        defer selection.unref();
        priv.view.setModel(selection.as(gtk.SelectionModel));

        const factory = gtk.SignalListItemFactory.new();
        defer factory.unref();
        _ = gtk.SignalListItemFactory.signals.setup.connect(
            factory,
            *Self,
            factorySetup,
            self,
            .{},
        );
        _ = gtk.SignalListItemFactory.signals.bind.connect(
            factory,
            *Self,
            factoryBind,
            self,
            .{},
        );
        _ = gtk.SignalListItemFactory.signals.unbind.connect(
            factory,
            *Self,
            factoryUnbind,
            self,
            .{},
        );
        priv.view.setFactory(factory.as(gtk.ListItemFactory));

        self.refreshAll();
    }

    fn dispose(self: *Self) callconv(.c) void {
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
        priv.model.unref();
        priv.roots.unref();

        gobject.Object.virtual_methods.finalize.call(
            Class.parent,
            self.as(Parent),
        );
    }

    //---------------------------------------------------------------
    // Public methods

    pub fn new(app: *Application) *Self {
        return gobject.ext.newInstance(Self, .{
            .application = app,
        });
    }

    /// Show the window and bring it to the front.
    pub fn present(self: *Self) void {
        const window = self.as(gtk.Window);
        const app = Application.default();

        // When this is asked for from the main menu, GTK pops the menu
        // down before it runs the action, and gtk_window_present then
        // proves the request was wanted by naming the menu's popup, which
        // is already gone. Mutter refuses that and only shows a "Ghostty
        // is ready" notification.
        //
        // Focus stealing prevention keeps other applications from taking
        // the focus. If one of our windows has it, moving it to this one
        // takes nothing from anybody, so we can skip the proof. Without
        // the focus we go through GTK and let the compositor decide, so
        // that anything on the session bus activating
        // app.toggle-program-status can't use it to steal the focus.
        const focused = focused: {
            const active = app.as(gtk.Application).getActiveWindow() orelse
                break :focused false;
            break :focused active.isActive() != 0;
        };

        // An unmapped window has nothing on the compositor's side to
        // activate, so GTK has to show it first. Mutter keeps an activation
        // for a window that hasn't mapped yet, the last one replacing any
        // earlier, so ours takes the place of the one GTK just made.
        const visible = self.as(gtk.Widget).isVisible() != 0;
        if (visible and focused and app.winproto().forceActivate(window)) return;
        window.present();
        if (!visible and focused) _ = app.winproto().forceActivate(window);
    }

    /// Rebuild the rows of every surface.
    pub fn refreshAll(self: *Self) void {
        const priv = self.private();

        // Drop rows whose surface is gone.
        var i: c_uint = 0;
        while (i < priv.roots.as(gio.ListModel).getNItems()) {
            const node = self.rootAt(i);
            defer node.unref();
            if (node.getSurface()) |surface| {
                surface.unref();
                i += 1;
            } else {
                priv.roots.remove(i);
            }
        }

        const core_app = Application.default().core();
        for (core_app.surfaces.items) |apprt_surface| {
            self.refreshSurface(apprt_surface.gobj());
        }

        self.syncStack();
    }

    /// Rebuild the rows of one surface from its records.
    pub fn refreshSurface(self: *Self, surface: *Surface) void {
        const priv = self.private();
        const core_surface = surface.core() orelse {
            self.removeSurface(surface);
            return;
        };

        var arena: ArenaAllocator = .init(Application.default().allocator());
        defer arena.deinit();
        const alloc = arena.allocator();

        // Copy the records while the terminal is locked, and build the
        // rows afterwards.
        var copy: Copy = .{ .alloc = alloc };
        core_surface.programStatus(&copy, Copy.visit);
        if (copy.failed) {
            log.warn("out of memory copying program status records", .{});
            return;
        }

        const pos = self.findSurface(surface);
        if (copy.entries.items.len == 0) {
            if (pos) |p| priv.roots.remove(p);
            self.syncStack();
            return;
        }

        if (pos) |p| {
            const existing = self.rootAt(p);
            defer existing.unref();
            const updated = existing.updateInPlace(surface, copy.entries.items) catch |err| {
                log.warn("unable to update program status rows err={}", .{err});
                return;
            };
            if (updated) return;
        }

        const collapsed = self.collapsedKeys(alloc) catch |err| {
            log.warn("unable to remember collapsed rows err={}", .{err});
            return;
        };

        const node = Node.build(surface, core_surface.id, copy.entries.items) catch |err| {
            log.warn("unable to build program status rows err={}", .{err});
            return;
        };
        defer node.unref();

        var additions = [_]*gobject.Object{node.as(gobject.Object)};
        if (pos) |p| {
            priv.roots.splice(p, 1, &additions, additions.len);
        } else {
            priv.roots.append(node.as(gobject.Object));
        }

        self.recollapse(collapsed);
        self.syncStack();
    }

    /// Remove the rows of a surface that is going away.
    pub fn removeSurface(self: *Self, surface: *Surface) void {
        const pos = self.findSurface(surface) orelse return;
        self.private().roots.remove(pos);
        self.syncStack();
    }

    //---------------------------------------------------------------
    // Private methods

    /// The root node at `i`, with a reference the caller must release.
    fn rootAt(self: *Self, i: c_uint) *Node {
        const obj = self.private().roots.as(gio.ListModel).getObject(i).?;
        return gobject.ext.cast(Node, obj).?;
    }

    fn findSurface(self: *Self, surface: *Surface) ?c_uint {
        const n = self.private().roots.as(gio.ListModel).getNItems();
        var i: c_uint = 0;
        while (i < n) : (i += 1) {
            const node = self.rootAt(i);
            defer node.unref();
            if (node.private().surface_addr == @intFromPtr(surface)) return i;
        }

        return null;
    }

    fn syncStack(self: *Self) void {
        const priv = self.private();
        const empty = priv.roots.as(gio.ListModel).getNItems() == 0;
        priv.stack.setVisibleChildName(if (empty) "empty" else "list");
    }

    /// The keys of the rows the user collapsed. Rows are expanded when
    /// they are added, so only collapsed ones need remembering.
    fn collapsedKeys(self: *Self, alloc: Allocator) Allocator.Error!std.StringHashMapUnmanaged(void) {
        var keys: std.StringHashMapUnmanaged(void) = .empty;
        const model = self.private().model;
        var i: c_uint = 0;
        while (i < model.as(gio.ListModel).getNItems()) : (i += 1) {
            const row = model.getRow(i) orelse continue;
            defer row.unref();
            if (row.isExpandable() == 0 or row.getExpanded() != 0) continue;

            const node = nodeOf(row) orelse continue;
            defer node.unref();
            try keys.put(alloc, try node.key(alloc), {});
        }

        return keys;
    }

    fn recollapse(self: *Self, keys: std.StringHashMapUnmanaged(void)) void {
        if (keys.count() == 0) return;

        var buf: [256]u8 = undefined;
        const model = self.private().model;
        var i: c_uint = 0;
        // Collapsing a row removes the rows after it, so the count is
        // read again on every step.
        while (i < model.as(gio.ListModel).getNItems()) : (i += 1) {
            const row = model.getRow(i) orelse continue;
            defer row.unref();
            if (row.isExpandable() == 0) continue;

            const node = nodeOf(row) orelse continue;
            defer node.unref();
            var fba: std.heap.FixedBufferAllocator = .init(&buf);
            const key = node.key(fba.allocator()) catch continue;
            if (keys.contains(key)) row.setExpanded(@intFromBool(false));
        }
    }

    /// The `Node` of a row, with a reference the caller must release.
    fn nodeOf(row: *gtk.TreeListRow) ?*Node {
        const obj = row.getItem() orelse return null;
        return gobject.ext.cast(Node, obj) orelse {
            obj.unref();
            return null;
        };
    }

    fn createChildren(item: *gobject.Object, _: ?*anyopaque) callconv(.c) ?*gio.ListModel {
        const node = gobject.ext.cast(Node, item) orelse return null;
        const children = node.private().children orelse return null;
        _ = children.as(gobject.Object).ref();
        return children.as(gio.ListModel);
    }

    //---------------------------------------------------------------
    // Rows
    //
    // TreeExpander
    // └ Box row
    //   ├ Image icon
    //   ├ Box text (vertical)
    //   │ ├ Box heading
    //   │ │ ├ Label title
    //   │ │ └ Label app
    //   │ └ Label msg
    //   ├ ProgressBar progress
    //   └ Button dismiss

    fn factorySetup(
        _: *gtk.SignalListItemFactory,
        obj: *gobject.Object,
        _: *Self,
    ) callconv(.c) void {
        const item = gobject.ext.cast(gtk.ListItem, obj) orelse return;

        const row = gtk.Box.new(.horizontal, 10);
        row.as(gtk.Widget).setMarginTop(4);
        row.as(gtk.Widget).setMarginBottom(4);

        const icon = gtk.Image.new();
        row.append(icon.as(gtk.Widget));

        const text = gtk.Box.new(.vertical, 2);
        text.as(gtk.Widget).setHexpand(@intFromBool(true));
        text.as(gtk.Widget).setValign(.center);
        row.append(text.as(gtk.Widget));

        const heading = gtk.Box.new(.horizontal, 8);
        text.append(heading.as(gtk.Widget));

        const title = gtk.Label.new(null);
        title.setXalign(0);
        title.setEllipsize(.end);
        heading.append(title.as(gtk.Widget));

        const app = gtk.Label.new(null);
        app.setXalign(0);
        app.setEllipsize(.end);
        app.as(gtk.Widget).addCssClass("dim-label");
        app.as(gtk.Widget).addCssClass("caption");
        heading.append(app.as(gtk.Widget));

        const msg = gtk.Label.new(null);
        msg.setXalign(0);
        msg.setEllipsize(.end);
        msg.setSingleLineMode(@intFromBool(true));
        msg.as(gtk.Widget).addCssClass("dim-label");
        text.append(msg.as(gtk.Widget));

        const progress = gtk.ProgressBar.new();
        progress.as(gtk.Widget).setValign(.center);
        progress.as(gtk.Widget).setSizeRequest(80, -1);
        row.append(progress.as(gtk.Widget));

        const dismiss = gtk.Button.newFromIconName("window-close-symbolic");
        dismiss.as(gtk.Widget).setValign(.center);
        dismiss.as(gtk.Widget).addCssClass("flat");
        dismiss.as(gtk.Widget).addCssClass("circular");
        dismiss.as(gtk.Widget).setTooltipText(i18n._("Dismiss"));
        _ = gtk.Button.signals.clicked.connect(
            dismiss,
            *gtk.ListItem,
            dismissClicked,
            item,
            .{},
        );
        row.append(dismiss.as(gtk.Widget));

        const expander = gtk.TreeExpander.new();
        expander.setChild(row.as(gtk.Widget));
        item.setChild(expander.as(gtk.Widget));
    }

    fn factoryBind(
        _: *gtk.SignalListItemFactory,
        obj: *gobject.Object,
        _: *Self,
    ) callconv(.c) void {
        const item = gobject.ext.cast(gtk.ListItem, obj) orelse return;
        const list_row = gobject.ext.cast(gtk.TreeListRow, item.getItem() orelse return) orelse return;
        const node = nodeOf(list_row) orelse return;
        defer node.unref();

        const expander = gobject.ext.cast(gtk.TreeExpander, item.getChild() orelse return).?;
        expander.setListRow(list_row);

        // Follow the node's changes for as long as this row shows it.
        _ = Node.signals.changed.connect(
            node,
            *gtk.ListItem,
            nodeChanged,
            item,
            .{},
        );
        syncRow(item, node);
    }

    fn factoryUnbind(
        _: *gtk.SignalListItemFactory,
        obj: *gobject.Object,
        _: *Self,
    ) callconv(.c) void {
        const item = gobject.ext.cast(gtk.ListItem, obj) orelse return;
        const list_row = gobject.ext.cast(gtk.TreeListRow, item.getItem() orelse return) orelse return;
        const node = nodeOf(list_row) orelse return;
        defer node.unref();
        _ = gobject.signalHandlersDisconnectMatched(
            node.as(gobject.Object),
            .{ .data = true },
            0,
            0,
            null,
            null,
            item,
        );
    }

    fn nodeChanged(node: *Node, item: *gtk.ListItem) callconv(.c) void {
        syncRow(item, node);
    }

    /// Show what a node says in the row widgets of a list item.
    fn syncRow(item: *gtk.ListItem, node: *Node) void {
        const priv = node.private();
        const expander = gobject.ext.cast(gtk.TreeExpander, item.getChild() orelse return).?;
        const row = expander.getChild().?;
        const icon = gobject.ext.cast(gtk.Image, row.getFirstChild().?).?;
        const text = icon.as(gtk.Widget).getNextSibling().?;
        const progress = gobject.ext.cast(gtk.ProgressBar, text.getNextSibling().?).?;
        const heading = text.getFirstChild().?;
        const title = gobject.ext.cast(gtk.Label, heading.getFirstChild().?).?;
        const app = gobject.ext.cast(gtk.Label, title.as(gtk.Widget).getNextSibling().?).?;
        const msg = gobject.ext.cast(gtk.Label, heading.getNextSibling().?).?;

        // Labels are plain text. The text comes from programs and must
        // never be read as markup.
        title.setText(priv.label);
        if (priv.id == null) {
            title.as(gtk.Widget).addCssClass("heading");
        } else {
            title.as(gtk.Widget).removeCssClass("heading");
        }
        if (priv.state == null and priv.id != null) {
            title.as(gtk.Widget).addCssClass("dim-label");
        } else {
            title.as(gtk.Widget).removeCssClass("dim-label");
        }

        app.setText(priv.app orelse "");
        app.as(gtk.Widget).setVisible(@intFromBool(priv.app != null));

        const icon_name: ?[:0]const u8 = if (priv.state) |state|
            ProgramStatus.icon(state, priv.kind)
        else if (priv.id == null)
            "utilities-terminal-symbolic"
        else
            null;
        icon.setFromIconName(if (icon_name) |n| n.ptr else null);

        const detail: ?[*:0]const u8 = if (priv.msg) |m|
            m.ptr
        else if (priv.state) |state|
            ProgramStatus.describe(state, priv.kind)
        else
            null;
        msg.setText(detail orelse "");
        msg.as(gtk.Widget).setVisible(@intFromBool(detail != null));
        row.setTooltipText(if (priv.msg) |m| m.ptr else null);

        const show_progress = if (priv.state) |state| switch (state) {
            .working, .blocked => true,
            .idle, .done, .@"error" => false,
        } else false;
        progress.as(gtk.Widget).setVisible(@intFromBool(show_progress));
        if (priv.progress) |p| {
            progress.setFraction(@as(f64, @floatFromInt(p)) / 100.0);
        }
        setPulsing(progress, show_progress and priv.progress == null);
    }

    /// The object data key holding a progress bar's pulse tick callback.
    const pulse_tick_key = "ghostty-program-status-pulse";

    /// The object data key holding the frame clock interval in which a
    /// progress bar last pulsed.
    const pulse_at_key = "ghostty-program-status-pulse-at";

    /// Pulse a progress bar on the frame clock while its record has no
    /// progress, at the same pace as the surfaces' progress bars. The
    /// tick runs only while the bar is mapped, and is removed when the
    /// row's record has progress again or the row shows another record.
    fn setPulsing(bar: *gtk.ProgressBar, on: bool) void {
        const obj = bar.as(gobject.Object);
        const id: c_uint = @intCast(@intFromPtr(obj.getData(pulse_tick_key)));
        if (on and id == 0) {
            bar.pulse();
            const new_id = bar.as(gtk.Widget).addTickCallback(pulseTick, null, null);
            obj.setData(pulse_tick_key, @ptrFromInt(new_id));
        } else if (!on and id != 0) {
            bar.as(gtk.Widget).removeTickCallback(id);
            obj.setData(pulse_tick_key, null);
        }
    }

    fn pulseTick(
        widget: *gtk.Widget,
        clock: *gdk.FrameClock,
        _: ?*anyopaque,
    ) callconv(.c) c_int {
        const bar = gobject.ext.cast(gtk.ProgressBar, widget) orelse return 0;
        const obj = bar.as(gobject.Object);

        // Frame times are in microseconds. Store the interval plus one so
        // that the first interval is not mistaken for no data.
        const interval: usize = @intCast(@divFloor(
            clock.getFrameTime(),
            progress_pulse_ms * std.time.us_per_ms,
        ) + 1);
        if (@intFromPtr(obj.getData(pulse_at_key)) != interval) {
            obj.setData(pulse_at_key, @ptrFromInt(interval));
            bar.pulse();
        }

        return 1;
    }

    fn dismissClicked(_: *gtk.Button, item: *gtk.ListItem) callconv(.c) void {
        const list_row = gobject.ext.cast(gtk.TreeListRow, item.getItem() orelse return) orelse return;
        const node = nodeOf(list_row) orelse return;
        defer node.unref();

        const surface = node.getSurface() orelse return;
        defer surface.unref();
        const core_surface = surface.core() orelse return;

        // A surface's own row dismisses everything it reported.
        core_surface.programStatusDismiss(node.private().id);
    }

    //---------------------------------------------------------------
    // Signal handlers

    fn rowActivated(_: *gtk.ListView, position: c_uint, self: *Self) callconv(.c) void {
        const row = self.private().model.getRow(position) orelse return;
        defer row.unref();
        const node = nodeOf(row) orelse return;
        defer node.unref();

        const surface = node.getSurface() orelse return;
        defer surface.unref();
        surface.present(0);
    }

    const C = Common(Self, Private);
    pub const as = C.as;
    pub const ref = C.ref;
    pub const refSink = C.refSink;
    pub const unref = C.unref;
    const private = C.private;

    pub const Class = extern struct {
        parent_class: Parent.Class,
        var parent: *Parent.Class = undefined;
        pub const Instance = Self;

        fn init(class: *Class) callconv(.c) void {
            gtk.Widget.Class.setTemplateFromResource(
                class.as(gtk.Widget.Class),
                comptime gresource.blueprint(.{
                    .major = 1,
                    .minor = 4,
                    .name = "program-status-window",
                }),
            );

            // Template Bindings
            class.bindTemplateChildPrivate("stack", .{});
            class.bindTemplateChildPrivate("view", .{});

            // Template callbacks
            class.bindTemplateCallback("row_activated", &rowActivated);

            // Virtual methods
            gobject.Object.virtual_methods.dispose.implement(class, &dispose);
            gobject.Object.virtual_methods.finalize.implement(class, &finalize);
        }

        pub const as = C.Class.as;
        pub const bindTemplateChildPrivate = C.Class.bindTemplateChildPrivate;
        pub const bindTemplateCallback = C.Class.bindTemplateCallback;
    };
};

/// One record, copied out of the core while the terminal is locked.
const CopyEntry = struct {
    id: []const u8,
    name: []const u8,
    depth: u8,
    placeholder: bool,
    state: ProgramStatus.State,
    kind: ?ProgramStatus.Kind,
    progress: ?u8,
    app: ?[]const u8,
    title: ?[]const u8,
    msg: ?[]const u8,
};

const Copy = struct {
    alloc: Allocator,
    entries: std.ArrayList(CopyEntry) = .empty,
    failed: bool = false,

    fn visit(self: *Copy, entry: CoreSurface.ProgramStatusEntry) void {
        self.add(entry) catch {
            self.failed = true;
        };
    }

    fn add(self: *Copy, entry: CoreSurface.ProgramStatusEntry) Allocator.Error!void {
        const r = entry.record;
        try self.entries.append(self.alloc, .{
            .id = try self.alloc.dupe(u8, entry.id),
            .name = try self.alloc.dupe(u8, entry.name),
            .depth = entry.depth,
            .placeholder = r == null,
            .state = if (r) |v| v.state else .idle,
            .kind = if (r) |v| v.kind else null,
            .progress = if (r) |v| v.progress else null,
            // Only the record's own app is shown. An inherited one would
            // repeat on every row beneath it.
            .app = if (r) |v| if (v.app) |a| try self.alloc.dupe(u8, a) else null else null,
            .title = if (r) |v| if (v.title) |t| try self.alloc.dupe(u8, t) else null else null,
            .msg = if (r) |v| if (v.msg) |m| try self.alloc.dupe(u8, m) else null else null,
        });
    }
};

/// A row of the program status window: a surface, or one of its
/// records.
const Node = extern struct {
    const Self = @This();
    pub const Parent = gobject.Object;
    parent: Parent,

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "GhosttyProgramStatusNode",
        .instanceInit = &init,
        .classInit = Class.init,
        .parent_class = &Class.parent,
        .private = .{ .Type = Private, .offset = &Private.offset },
    });

    pub const signals = struct {
        /// What the node says changed, but not its place in the tree.
        pub const changed = struct {
            pub const name = "changed";
            pub const connect = impl.connect;
            const impl = gobject.ext.defineSignal(
                name,
                Self,
                &.{},
                void,
            );
        };
    };

    const Private = struct {
        /// The memory behind the record's strings. Reset whenever the
        /// node is given a new record.
        arena: ArenaAllocator,

        /// The surface this row belongs to.
        surface: WeakRef(Surface) = .empty,

        /// The surface's address, to find its row even once it's gone.
        surface_addr: usize = 0,

        /// The core surface's id, which identifies rows across rebuilds.
        surface_id: u64 = 0,

        /// The record's id, or null for a surface's row.
        id: ?[]const u8 = null,

        /// What the row is called: the record's title, the last part of
        /// its id, or the surface's title.
        label: [:0]const u8 = "",

        app: ?[:0]const u8 = null,
        msg: ?[:0]const u8 = null,

        /// The record's state, or null for a placeholder or a surface
        /// without a root record.
        state: ?ProgramStatus.State = null,
        kind: ?ProgramStatus.Kind = null,
        progress: ?u8 = null,

        /// The rows beneath this one, if there are any.
        children: ?*gio.ListStore = null,

        pub var offset: c_int = 0;
    };

    fn init(self: *Self, _: *Class) callconv(.c) void {
        self.private().* = .{ .arena = .init(Application.default().allocator()) };
    }

    fn dispose(self: *Self) callconv(.c) void {
        const priv = self.private();
        priv.surface.deinit();
        if (priv.children) |v| {
            v.unref();
            priv.children = null;
        }

        gobject.Object.virtual_methods.dispose.call(
            Class.parent,
            self.as(Parent),
        );
    }

    fn finalize(self: *Self) callconv(.c) void {
        self.private().arena.deinit();
        gobject.Object.virtual_methods.finalize.call(
            Class.parent,
            self.as(Parent),
        );
    }

    /// Build the row of a surface and the rows of its records. `entries`
    /// are in tree order, as the core visits them.
    fn build(
        surface: *Surface,
        surface_id: u64,
        entries: []const CopyEntry,
    ) Allocator.Error!*Self {
        const root = gobject.ext.newInstance(Self, .{});
        errdefer root.unref();
        const priv = root.private();
        priv.surface.set(surface);
        priv.surface_addr = @intFromPtr(surface);
        priv.surface_id = surface_id;

        // The most recent node at each depth, so that each record finds
        // its parent. Depth 0 is the surface's row.
        var path: [9]*Self = undefined;
        path[0] = root;

        try root.assignRoot(surface, entries);

        for (entries) |entry| {
            if (entry.depth == 0) continue;

            const node = gobject.ext.newInstance(Self, .{});
            defer node.unref();
            const node_priv = node.private();
            node_priv.surface.set(surface);
            node_priv.surface_addr = priv.surface_addr;
            node_priv.surface_id = surface_id;
            try node.assign(entry);

            const parent = path[entry.depth - 1];
            parent.childStore().append(node.as(gobject.Object));
            path[entry.depth] = node;
        }

        return root;
    }

    /// If `entries` have the same ids in the same places as the rows
    /// beneath this surface's row, update every row from them and return
    /// true. Otherwise change nothing and return false.
    fn updateInPlace(
        self: *Self,
        surface: *Surface,
        entries: []const CopyEntry,
    ) Allocator.Error!bool {
        var i: usize = 0;
        if (!self.sameShape(entries, &i)) return false;
        if (i != recordCount(entries)) return false;

        try self.assignRoot(surface, entries);
        i = 0;
        try self.assignChildren(entries, &i);
        return true;
    }

    /// Whether the rows beneath this one match `entries`, starting at
    /// the record index `i.*` (counting only records with an id).
    fn sameShape(self: *Self, entries: []const CopyEntry, i: *usize) bool {
        const children = self.private().children orelse return true;
        const n = children.as(gio.ListModel).getNItems();
        var c: c_uint = 0;
        while (c < n) : (c += 1) {
            const child = childAt(children, c);
            defer child.unref();
            const entry = nthRecord(entries, i.*) orelse return false;
            i.* += 1;
            if (!std.mem.eql(u8, child.private().id.?, entry.id)) return false;
            if (!child.sameShape(entries, i)) return false;
        }

        return true;
    }

    fn assignChildren(self: *Self, entries: []const CopyEntry, i: *usize) Allocator.Error!void {
        const children = self.private().children orelse return;
        const n = children.as(gio.ListModel).getNItems();
        var c: c_uint = 0;
        while (c < n) : (c += 1) {
            const child = childAt(children, c);
            defer child.unref();
            try child.assign(nthRecord(entries, i.*).?);
            i.* += 1;
            try child.assignChildren(entries, i);
        }
    }

    fn childAt(store: *gio.ListStore, i: c_uint) *Self {
        return gobject.ext.cast(Self, store.as(gio.ListModel).getObject(i).?).?;
    }

    /// The `n`th entry with an id. The root record is shown on the
    /// surface's row, not as a child.
    fn nthRecord(entries: []const CopyEntry, n: usize) ?CopyEntry {
        var seen: usize = 0;
        for (entries) |entry| {
            if (entry.depth == 0) continue;
            if (seen == n) return entry;
            seen += 1;
        }
        return null;
    }

    fn recordCount(entries: []const CopyEntry) usize {
        var n: usize = 0;
        for (entries) |entry| n += @intFromBool(entry.depth > 0);
        return n;
    }

    /// Show the surface and its root record, if it has one, on this
    /// surface's row.
    fn assignRoot(self: *Self, surface: *Surface, entries: []const CopyEntry) Allocator.Error!void {
        const priv = self.private();
        _ = priv.arena.reset(.retain_capacity);
        const alloc = priv.arena.allocator();

        priv.label = try ProgramStatus.sanitize(
            alloc,
            surface.getEffectiveTitle() orelse std.mem.span(i18n._("Terminal")),
        );
        try self.assignRecord(for (entries) |entry| {
            if (entry.depth == 0) break entry;
        } else null);
    }

    /// Show a record with an id on this row.
    fn assign(self: *Self, entry: CopyEntry) Allocator.Error!void {
        const priv = self.private();
        _ = priv.arena.reset(.retain_capacity);
        const alloc = priv.arena.allocator();

        priv.id = try alloc.dupe(u8, entry.id);
        priv.label = try ProgramStatus.sanitize(alloc, entry.title orelse entry.name);
        try self.assignRecord(if (entry.placeholder) null else entry);
    }

    /// Copy what a record says into this node, after its arena was reset,
    /// and tell the row showing it.
    fn assignRecord(self: *Self, entry_: ?CopyEntry) Allocator.Error!void {
        const priv = self.private();
        const alloc = priv.arena.allocator();

        priv.state = null;
        priv.kind = null;
        priv.progress = null;
        priv.app = null;
        priv.msg = null;
        if (entry_) |entry| {
            priv.state = entry.state;
            priv.kind = entry.kind;
            priv.progress = entry.progress;
            if (entry.app) |v| priv.app = try ProgramStatus.sanitize(alloc, v);
            if (entry.msg) |v| priv.msg = try ProgramStatus.sanitize(alloc, v);
        }

        signals.changed.impl.emit(self, null, .{}, null);
    }

    fn childStore(self: *Self) *gio.ListStore {
        const priv = self.private();
        if (priv.children == null) priv.children = gio.ListStore.new(getGObjectType());
        return priv.children.?;
    }

    /// The surface of this row, with a reference the caller must release,
    /// or null if it's gone.
    fn getSurface(self: *Self) ?*Surface {
        return self.private().surface.get();
    }

    /// A key that identifies this row across rebuilds.
    fn key(self: *Self, alloc: Allocator) Allocator.Error![]const u8 {
        const priv = self.private();
        return if (priv.id) |id|
            std.fmt.allocPrint(alloc, "{x}/{s}", .{ priv.surface_id, id })
        else
            std.fmt.allocPrint(alloc, "{x}", .{priv.surface_id});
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
            signals.changed.impl.register(.{});
            gobject.Object.virtual_methods.dispose.implement(class, &dispose);
            gobject.Object.virtual_methods.finalize.implement(class, &finalize);
        }
    };
};
