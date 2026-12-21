const std = @import("std");

const glib = @import("glib");
const gobject = @import("gobject");
const gdk = @import("gdk");
const gtk = @import("gtk");

const global = @import("../../../global.zig");
const Application = @import("application.zig").Application;
const Common = @import("../class.zig").Common;
const scale_util = @import("../scale.zig");
const CoreSurface = @import("../../../Surface.zig");
const rendererpkg = @import("../../../renderer.zig");
const ExportedFrame = rendererpkg.Renderer.ExportedFrame;
const Dmabuf = @import("../../../renderer/Dmabuf.zig");
const Planes = Dmabuf.Planes;

const log = std.log.scoped(.gtk_render_surface);

/// A widget that displays the rendered output of the Ghostty renderer.
///
/// In the past, Ghostty relied on GTK's builtin `GLArea` to display the
/// rendered output within the GTK-based UI, but this had numerous
/// debilitating limitations.
///
/// Its most significant limitation is that GTK's render lifecycle lives
/// **exclusively on the main UI thread**, from initialization to drawing the
/// rendered framebuffers. This is not only inefficient but also error-prone,
/// as we offload our render work to a dedicated render thread which has
/// to be careful not to access the renderer at the same time as the main
/// thread. Initialization is also far more complex as we had to wait for
/// GTK's OpenGL context to initialize, then we can proceed with initializing
/// the renderer and then the core surface. (The GTK surface widget could not
/// assume it always has a valid core surface, which is obviously absurd!)
/// It was a messy, chicken-and-egg relationship that held us back a lot.
///
/// With our custom `RenderSurface`, the renderer instead renders frames,
/// exports them into DMABUFs, then pushes them into a queue that this widget
/// can consume at its own pace on the main thread, whenever GTK calls for it
/// to be snapshotted. This also allowed us to do triple-buffering and should
/// greatly reduce tearing. Initialization is done on the render thread and
/// always completes before the core surface is created. Furthermore, this
/// surface is actually OpenGL-agnostic, since it operates exclusively on
/// DMABUFs which can also be produced by other graphics APIs like Vulkan.
pub const RenderSurface = extern struct {
    const Self = @This();
    parent_instance: Parent,
    pub const Parent = gtk.Widget;
    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "GhosttyRenderSurface",
        .classInit = &Class.init,
        .parent_class = &Class.parent,
        .private = .{ .Type = Private, .offset = &Private.offset },
    });

    const C = Common(Self, Private);

    pub const Private = struct {
        /// The core surface, used to pull presents from the renderer.
        /// Set by the apprt Surface when it realizes the render surface.
        core_surface: ?*CoreSurface = null,

        /// The GDK Texture currently being displayed.
        texture: ?*gdk.Texture = null,

        /// `notify::scale` handler id on `scale_surface`.
        scale_notify_id: c_ulong = 0,

        /// GdkSurface we connected; ref'd so a replacement cannot dangle the handler.
        scale_surface: ?*gdk.Surface = null,

        /// One-shot so we log the first real allocation, not every size-allocate.
        scale_logged_size: bool = false,

        /// Whether `resize` has been emitted at least once. The first
        /// allocation is reported right away so that the apprt surface can
        /// initialize the core surface as early as possible.
        resized: bool = false,

        /// Set by `size-allocate` once we have resized at least once.
        /// The resize itself is emitted from `snapshot`, so that it is
        /// emitted at most once per frame with the final allocation.
        resize_pending: bool = false,

        pub var offset: c_int = 0;
    };

    const private = C.private;
    pub const as = C.as;

    pub const signals = struct {
        pub const resize = struct {
            pub const name = "resize";
            const impl = gobject.ext.defineSignal(
                name,
                Self,
                &.{ c_int, c_int },
                void,
            );
        };

        /// Emitted on the main thread when a new frame is drawn. A redraw
        /// of the same frame does not emit.
        pub const present = struct {
            pub const name = "present";
            const impl = gobject.ext.defineSignal(
                name,
                Self,
                &.{},
                void,
            );
        };
    };

    //---------------------------------------------------------------
    // Virtual methods

    fn realize(self: *Self) callconv(.c) void {
        // Call the parent realize.
        gtk.Widget.virtual_methods.realize.call(
            Class.parent,
            self.as(gtk.Widget),
        );

        // Request a draw in case frames were produced before we
        // realized. The snapshot will pull from the renderer's queue.
        self.connectScaleNotify();
        self.as(gtk.Widget).queueDraw();
    }

    fn unrealize(self: *Self) callconv(.c) void {
        const priv = self.private();

        self.disconnectScaleNotify();

        if (priv.texture) |tex| {
            tex.as(gobject.Object).unref();
            priv.texture = null;
        }

        gtk.Widget.virtual_methods.unrealize.call(
            Class.parent,
            self.as(gtk.Widget),
        );
    }

    fn sizeAllocate(
        self: *Self,
        width: c_int,
        height: c_int,
        baseline: c_int,
    ) callconv(.c) void {
        self.connectScaleNotify();
        self.scheduleResize(width, height);

        gtk.Widget.virtual_methods.size_allocate.call(
            Class.parent,
            self.as(gtk.Widget),
            width,
            height,
            baseline,
        );

        const priv = self.private();
        if (!priv.scale_logged_size and width > 0 and height > 0) {
            self.logScale("allocated", width, height);
            priv.scale_logged_size = true;
        }
    }

    fn snapshot(self: *Self, snap: *gtk.Snapshot) callconv(.c) void {
        const priv = self.private();

        // Report the allocation that this frame is actually drawn at.
        // See `scheduleResize`.
        if (priv.resize_pending) {
            priv.resize_pending = false;
            const widget = self.as(gtk.Widget);
            _ = self.emitDeviceResize(widget.getWidth(), widget.getHeight());
        }

        // Take the latest present from the renderer's queue, if any, and
        // build a texture from it. `take` closes any present that was
        // still unconsumed in the queue, but not the texture we're
        // currently displaying.
        if (priv.core_surface) |core| {
            if (core.renderer.takeFrame()) |frame| {
                self.rebuildTexture(frame) catch |err| switch (err) {
                    // GTK can't import our DMABUFs, e.g. due to an
                    // incompatible format modifier on multi-GPU setups.
                    // Report unhealthy presentation health so the
                    // renderer presents via CPU readback instead.
                    error.DmabufBuildFailed => {
                        log.warn(
                            "failed to import dmabuf, asking renderer for CPU presentation",
                            .{},
                        );
                        core.reportPresentationHealth(.unhealthy);
                    },

                    else => log.warn("error building texture from frame err={}", .{err}),
                };

                signals.present.impl.emit(self, null, .{}, null);
            }
        }

        // If we have a texture, draw it.
        const texture = priv.texture orelse return;

        const widget = self.as(gtk.Widget);
        if (widget.getWidth() == 0 or widget.getHeight() == 0) return;

        // Map one texture texel to one device pixel. Widget CSS size would
        // stretch a fractionally scaled buffer. Snap the surface-relative
        // origin so parent chrome cannot place the texture between pixels.
        const layout = scale_util.widgetLayout(widget);
        const origin = layout.snapOrigin();
        const scale: f32 = @floatCast(layout.scale);
        const css_w: f32 = @as(f32, @floatFromInt(texture.getWidth())) / scale;
        const css_h: f32 = @as(f32, @floatFromInt(texture.getHeight())) / scale;

        // Frames arrive top row first on every backend; OpenGL flips its
        // bottom-up framebuffer during export (see opengl/Target.zig).
        snap.appendTexture(texture, &.{
            .f_origin = .{ .f_x = @floatCast(origin.x), .f_y = @floatCast(origin.y) },
            .f_size = .{ .f_width = css_w, .f_height = css_h },
        });
    }

    //---------------------------------------------------------------
    // Presenting

    /// Return the size of this surface in device pixels. Used by the
    /// apprt surface to report the size to the renderer.
    pub fn deviceSize(self: *Self) struct { width: u32, height: u32 } {
        const size = scale_util.widgetLayout(self.as(gtk.Widget)).size;
        return .{ .width = size.width, .height = size.height };
    }

    /// Report a new allocation.
    ///
    /// A widget can be allocated more than once in a single layout pass,
    /// and the allocations before the last are not ones it will ever be
    /// drawn at. A `GtkScrolledWindow` with non-overlay scrollbars does
    /// this all the time: it allocates its child as if the scrollbar were
    /// hidden, looks at the adjustment, and allocates it again narrower to
    /// make room for the scrollbar. Emitting `resize` for each of those
    /// resizes the terminal back and forth, and anything that queues a
    /// resize in response, such as the resize overlay, starts the next
    /// layout pass and keeps it going indefinitely.
    ///
    /// So, as `GtkGLArea` did, only the first allocation is emitted
    /// immediately and later ones are deferred to `snapshot`, which runs
    /// once per frame after layout has settled.
    fn scheduleResize(self: *Self, css_w: c_int, css_h: c_int) void {
        const priv = self.private();
        if (!priv.resized) {
            priv.resized = self.emitDeviceResize(css_w, css_h);
            return;
        }

        priv.resize_pending = true;
        self.as(gtk.Widget).queueDraw();
    }

    /// Emit `resize` with the device size for the given CSS size. Returns
    /// false, without emitting, if the device size is empty.
    fn emitDeviceResize(self: *Self, css_w: c_int, css_h: c_int) bool {
        const size = scale_util.widgetLayoutForSize(self.as(gtk.Widget), css_w, css_h).size;
        if (size.width == 0 or size.height == 0) return false;
        signals.resize.impl.emit(
            self,
            null,
            .{ @intCast(size.width), @intCast(size.height) },
            null,
        );
        return true;
    }

    fn connectScaleNotify(self: *Self) void {
        const native = self.as(gtk.Widget).getNative() orelse return;
        const surface = native.getSurface() orelse return;

        const priv = self.private();
        if (priv.scale_notify_id != 0) {
            if (priv.scale_surface == surface) return;
            self.disconnectScaleNotify();
        }

        _ = surface.as(gobject.Object).ref();
        priv.scale_surface = surface;
        priv.scale_logged_size = false;
        priv.scale_notify_id = gobject.Object.signals.notify.connect(
            surface,
            *Self,
            onScaleNotify,
            self,
            .{ .detail = "scale" },
        );
        const widget = self.as(gtk.Widget);
        self.logScale("connected", widget.getWidth(), widget.getHeight());
    }

    fn disconnectScaleNotify(self: *Self) void {
        const priv = self.private();
        if (priv.scale_notify_id == 0) return;
        if (priv.scale_surface) |surface| {
            gobject.signalHandlerDisconnect(
                surface.as(gobject.Object),
                priv.scale_notify_id,
            );
            surface.as(gobject.Object).unref();
        }
        priv.scale_notify_id = 0;
        priv.scale_surface = null;
    }

    fn onScaleNotify(
        _: *gdk.Surface,
        _: *gobject.ParamSpec,
        self: *Self,
    ) callconv(.c) void {
        const widget = self.as(gtk.Widget);
        self.logScale("changed", widget.getWidth(), widget.getHeight());
        _ = self.emitDeviceResize(widget.getWidth(), widget.getHeight());
        widget.queueDraw();
    }

    fn logScale(self: *Self, event: []const u8, css_width: c_int, css_height: c_int) void {
        const widget = self.as(gtk.Widget);
        const native = widget.getNative() orelse return;
        const surface = native.getSurface() orelse return;
        const layout = scale_util.widgetLayoutForSize(widget, css_width, css_height);

        log.debug(
            "surface scale {s}: css={}x{} device={}x{} surface={d} effective={d} surface_factor={} widget_factor={}",
            .{
                event,
                css_width,
                css_height,
                layout.size.width,
                layout.size.height,
                surface.getScale(),
                layout.scale,
                surface.getScaleFactor(),
                widget.getScaleFactor(),
            },
        );
    }

    /// Set the core surface to pull presents from. Nothing will
    /// render when this is unset.
    pub fn setCoreSurface(self: *Self, core: ?*CoreSurface) void {
        self.private().core_surface = core;
    }

    /// Build a `GdkTexture` from the present and set it as our current
    /// texture, unrefing any previous texture.
    fn rebuildTexture(self: *Self, frame: ExportedFrame) !void {
        switch (frame) {
            .dmabuf => |dmabuf| try self.rebuildDmabufTexture(dmabuf),
            .memory => |memory| try self.rebuildMemoryTexture(memory),
        }
    }

    /// Build a `GdkDmabufTexture` from the present and set it as our
    /// current texture, unrefing any previous texture.
    fn rebuildDmabufTexture(self: *Self, frame: Dmabuf) !void {
        // We own the DMABUF FDs until GTK takes them with the texture
        // below, so close them on any failure before that.
        errdefer frame.deinit();

        const priv = self.private();
        const widget = self.as(gtk.Widget);
        const display = widget.getDisplay();

        const builder = gdk.DmabufTextureBuilder.new();
        defer builder.unref();

        builder.setDisplay(display);
        builder.setWidth(frame.width);
        builder.setHeight(frame.height);
        builder.setFourcc(frame.fourcc);
        builder.setModifier(frame.modifier);
        builder.setPremultiplied(@intFromBool(frame.premultiplied));
        builder.setNPlanes(@intCast(frame.planes.count));

        for (0..frame.planes.count) |i| {
            builder.setFd(@intCast(i), frame.planes.fds[i]);
            builder.setOffset(@intCast(i), @intCast(frame.planes.offsets[i]));
            builder.setStride(@intCast(i), @intCast(frame.planes.strides[i]));
        }

        // Build the texture. We retain ownership over the DMABUF FDs
        // until the asynchronous texture building process is complete,
        // so we have to make a heap copy of them, send them to GTK,
        // and then destroy them once successful.
        const app = Application.default();
        const alloc = app.allocator();

        const planes = try alloc.create(Planes);
        errdefer alloc.destroy(planes);
        planes.* = frame.planes;

        var err_: ?*glib.Error = null;
        defer if (err_) |err| err.free();
        const texture = builder.build(
            dmabufDestroy,
            planes,
            &err_,
        ) orelse {
            if (err_) |err|
                log.warn("failed to build dmabuf err={s}", .{err.f_message orelse "(unknown)"});
            return error.DmabufBuildFailed;
        };

        // The texture owns the planes now and frees them through
        // `dmabufDestroy`, so an error from here on would free them twice.
        errdefer comptime unreachable;

        // Swap out the old texture.
        if (priv.texture) |old| old.as(gobject.Object).unref();
        priv.texture = texture;
    }

    /// Destroy callback for `GdkDmabufTexture`. GDK calls this when the
    /// texture is released; we close the FDs and free the holder.
    fn dmabufDestroy(data: ?*anyopaque) callconv(.c) void {
        const app = Application.default();
        const alloc = app.allocator();

        const planes: *Planes = @ptrCast(@alignCast(data orelse return));
        planes.deinit();
        alloc.destroy(planes);
    }

    /// Holder for the pixel data backing a `GdkMemoryTexture`. GTK
    /// ref-counts the `GBytes` we hand it and calls `memoryDestroy`
    /// when it no longer needs the data, at which point we can return
    /// the pixels to the allocator.
    const MemoryHolder = struct {
        alloc: std.mem.Allocator,
        pixels: []u8,
    };

    /// Build a `GdkMemoryTexture` from a CPU memory frame and set it as
    /// our current texture, unrefing any previous texture. This is the
    /// fallback path for drivers that can't export DMA-BUFs.
    fn rebuildMemoryTexture(self: *Self, frame: ExportedFrame.Memory) !void {
        const priv = self.private();

        const app = Application.default();
        const alloc = app.allocator();

        const holder = alloc.create(MemoryHolder) catch |err| {
            // We own the pixels; make sure they don't leak.
            frame.deinit();
            return err;
        };
        errdefer alloc.destroy(holder);
        holder.* = .{ .alloc = alloc, .pixels = frame.pixels };

        // `GdkMemoryTexture` keeps a reference to the `GBytes` for as
        // long as it needs the pixel data, so we hand it our holder and
        // get the pixels freed via the destroy notify below.
        const bytes = glib.Bytes.newWithFreeFunc(
            holder.pixels.ptr,
            holder.pixels.len,
            &memoryDestroy,
            holder,
        );

        // The bytes own the holder now and free it through
        // `memoryDestroy`, so an error from here on would free it twice.
        errdefer comptime unreachable;

        const texture = gdk.MemoryTexture.new(
            @intCast(frame.width),
            @intCast(frame.height),
            .r8g8b8a8_premultiplied,
            bytes,
            frame.width * 4, // stride
        );

        // The texture holds its own reference to the bytes now.
        bytes.unref();

        // Swap out the old texture.
        if (priv.texture) |old| old.as(gobject.Object).unref();
        priv.texture = texture.as(gdk.Texture);
    }

    /// Destroy callback for the `GBytes` backing a `GdkMemoryTexture`.
    fn memoryDestroy(data: ?*anyopaque) callconv(.c) void {
        const holder: *MemoryHolder = @ptrCast(@alignCast(data orelse return));
        holder.alloc.free(holder.pixels);
        holder.alloc.destroy(holder);
    }

    //---------------------------------------------------------------
    // Class

    pub const Class = extern struct {
        parent_class: Parent.Class,
        var parent: *Parent.Class = undefined;
        pub const Instance = Self;

        fn init(class: *Class) callconv(.c) void {
            // Virtual methods
            gtk.Widget.virtual_methods.realize.implement(class, &realize);
            gtk.Widget.virtual_methods.unrealize.implement(class, &unrealize);
            gtk.Widget.virtual_methods.size_allocate.implement(class, &sizeAllocate);
            gtk.Widget.virtual_methods.snapshot.implement(class, &snapshot);

            // Signals
            signals.resize.impl.register(.{});
            signals.present.impl.register(.{});
        }

        pub const as = C.Class.as;
        pub const bindTemplateChildPrivate = C.Class.bindTemplateChildPrivate;
        pub const bindTemplateCallback = C.Class.bindTemplateCallback;
    };
};
