const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const wuffs = @import("wuffs");
const terminal = @import("../terminal/main.zig");
const global = @import("../global.zig");

const Renderer = @import("../renderer.zig").Renderer;
const GraphicsAPI = Renderer.API;
const Texture = GraphicsAPI.Texture;
const Overlay = @import("Overlay.zig");

const log = std.log.scoped(.renderer_image);

/// Generic image rendering state for the renderer. This stores all
/// images and their placements and exposes only a limited public API
/// for adding images and placements and drawing them.
pub const State = struct {
    /// The full image state for the renderer that specifies what images
    /// need to be uploaded, pruned, etc.
    images: ImageMap,

    /// The placements for the Kitty image protocol, sorted by layer and
    /// then by z-index.
    kitty_placements: std.ArrayList(Placement),

    /// Where the layers of `kitty_placements` end. Placements before
    /// `kitty_bg_end` are drawn below the cell backgrounds. Placements
    /// from `kitty_bg_end` up to `kitty_text_end` are drawn below the
    /// text, and the rest are drawn above it.
    kitty_bg_end: u32,
    kitty_text_end: u32,

    /// The render state's `imagePlacementsGeneration` when
    /// `kitty_placements` was last built. Every Kitty placement comes
    /// from the render state, so a different value means
    /// `kitty_placements` is out of date.
    kitty_placements_generation: u64,

    /// The active screen's `ImageStorage.generation` when
    /// `kitty_placements` was last built. Some changes to the images
    /// don't change any placement but still need an update. For example,
    /// deleting an image that has no placements leaves the placements as
    /// they were, but its texture must be unloaded.
    kitty_storage_generation: u64,

    /// Overlays
    overlay_placements: std.ArrayList(Placement),

    /// The vertex data for all placements: the Kitty placements followed
    /// by the overlay placements. This is only used by `syncVertices` and
    /// is kept to reuse its memory.
    vertices: std.ArrayList(GraphicsAPI.shaders.Image),

    /// GPU buffer that holds the vertex data for all placements.
    pub const VertexBuffer = GraphicsAPI.Buffer(GraphicsAPI.shaders.Image);

    pub const empty: State = .{
        .images = .empty,
        .kitty_placements = .empty,
        .kitty_bg_end = 0,
        .kitty_text_end = 0,
        .kitty_placements_generation = 0,
        .kitty_storage_generation = 0,
        .overlay_placements = .empty,
        .vertices = .empty,
    };

    pub fn deinit(self: *State, alloc: Allocator) void {
        {
            var it = self.images.iterator();
            while (it.next()) |kv| kv.value_ptr.image.deinit(alloc);
            self.images.deinit(alloc);
        }
        self.kitty_placements.deinit(alloc);
        self.overlay_placements.deinit(alloc);
        self.vertices.deinit(alloc);
    }

    /// Upload any images to the GPU that need to be uploaded,
    /// and remove any images that are no longer needed on the GPU.
    ///
    /// If any uploads fail, they are ignored. The return value
    /// can be used to detect if upload was a total success (true)
    /// or not (false).
    pub fn upload(
        self: *State,
        alloc: Allocator,
        api: *GraphicsAPI,
    ) bool {
        var success: bool = true;
        var image_it = self.images.iterator();
        while (image_it.next()) |kv| {
            const img = &kv.value_ptr.image;
            if (img.isUnloading()) {
                img.deinit(alloc);
                self.images.removeByPtr(kv.key_ptr);
                continue;
            }

            if (img.isPending()) {
                img.upload(
                    alloc,
                    api,
                ) catch |err| {
                    log.warn("error uploading image to GPU err={}", .{err});
                    success = false;
                };
            }
        }

        return success;
    }

    /// Write the vertex data for all placements to the given buffer.
    ///
    /// This must be called before `draw`, once per frame, and again if the
    /// placements change. The GPU must not be using the buffer.
    pub fn syncVertices(
        self: *State,
        alloc: Allocator,
        buffer: *VertexBuffer,
    ) !void {
        const kitty = self.kitty_placements.items;
        const overlay = self.overlay_placements.items;
        if (kitty.len + overlay.len == 0) return;

        self.vertices.clearRetainingCapacity();
        try self.vertices.ensureTotalCapacity(alloc, kitty.len + overlay.len);
        for (kitty) |p| self.vertices.appendAssumeCapacity(p.vertex());
        for (overlay) |p| self.vertices.appendAssumeCapacity(p.vertex());
        try buffer.sync(self.vertices.items);
    }

    pub const DrawPlacements = enum {
        kitty_below_bg,
        kitty_below_text,
        kitty_above_text,
        overlay,
    };

    /// Draw the given named set of placements.
    ///
    /// The vertices must have been written by `syncVertices`. If they are
    /// null then nothing is drawn.
    ///
    /// Any placements that have non-uploaded images are ignored. Any
    /// graphics API errors during drawing are also ignored.
    pub fn draw(
        self: *State,
        vertices_: ?*const VertexBuffer,
        pipeline: GraphicsAPI.Pipeline,
        pass: *GraphicsAPI.RenderPass,
        placement_type: DrawPlacements,
    ) void {
        const vertices = vertices_ orelse return;

        const placements: []const Placement = switch (placement_type) {
            .kitty_below_bg => self.kitty_placements.items[0..self.kitty_bg_end],
            .kitty_below_text => self.kitty_placements.items[self.kitty_bg_end..self.kitty_text_end],
            .kitty_above_text => self.kitty_placements.items[self.kitty_text_end..],
            .overlay => self.overlay_placements.items,
        };

        // The index in the vertex buffer of the next batch.
        var index: usize = switch (placement_type) {
            .kitty_below_bg => 0,
            .kitty_below_text => self.kitty_bg_end,
            .kitty_above_text => self.kitty_text_end,
            .overlay => self.kitty_placements.items.len,
        };

        var it: BatchIterator = .{ .placements = placements };
        while (it.next()) |batch| {
            const batch_index = index;
            index += batch.len;

            // Every placement in a batch has the same image.
            const image_id = batch[0].image_id;

            // Look up the image
            const image = self.images.get(image_id) orelse {
                log.warn("image not found for placement image_id={}", .{image_id});
                continue;
            };

            // Get the texture
            const texture = switch (image.image) {
                .ready,
                .unload_ready,
                => |t| t,
                else => {
                    log.warn("image not ready for placement image_id={}", .{image_id});
                    continue;
                },
            };

            pass.step(.{
                .pipeline = pipeline,
                .buffers = &.{vertices.buffer},
                .vertex_offset = batch_index * @sizeOf(GraphicsAPI.shaders.Image),
                .textures = &.{texture},
                .draw = .{
                    .type = .triangle_strip,
                    .vertex_count = 4,
                    .instance_count = batch.len,
                },
            });
        }
    }

    /// Update our overlay state. Null value deletes any existing overlay.
    pub fn overlayUpdate(
        self: *State,
        alloc: Allocator,
        overlay_: ?Overlay,
    ) !void {
        const overlay = overlay_ orelse {
            // If we don't have an overlay, remove any existing one.
            if (self.images.getPtr(.overlay)) |data| {
                data.image.markForUnload();
            }
            return;
        };

        // Overlays are always considered new content, so we take a
        // fresh generation stamp to force replacing any existing one.
        const generation = terminal.kitty.graphics.nextGeneration(global.io());

        // Ensure we have space for our overlay placement. Do this before
        // we upload our image so we don't have to deal with cleaning
        // that up.
        self.overlay_placements.clearRetainingCapacity();
        try self.overlay_placements.ensureUnusedCapacity(alloc, 1);

        // Setup our image.
        const pending = overlay.pendingImage();
        try self.prepImage(
            alloc,
            .overlay,
            generation,
            pending,
        );
        errdefer comptime unreachable;

        // Setup our placement
        self.overlay_placements.appendAssumeCapacity(.{
            .image_id = .overlay,
            .layer = .above_text,
            .x = 0,
            .y = 0,
            .z = 0,
            .width = pending.width,
            .height = pending.height,
            .cell_offset_x = 0,
            .cell_offset_y = 0,
            .source_x = 0,
            .source_y = 0,
            .source_width = pending.width,
            .source_height = pending.height,
        });
    }

    /// Returns true if `kittyUpdate` must run, because the placements or
    /// the images changed since it last ran. `render_state` must have
    /// just been updated from `t`.
    ///
    /// Most frames return false. A frame that only changes text returns
    /// false unless that text had or now has Kitty placeholder cells.
    ///
    /// This does not read or write state used by drawing.
    pub fn kittyRequiresUpdate(
        self: *const State,
        t: *const terminal.Terminal,
        render_state: *const terminal.RenderState,
    ) bool {
        // The placements changed.
        if (render_state.imagePlacementsGeneration() != self.kitty_placements_generation) return true;

        // The images changed. This catches changes that don't move any
        // placement, such as deleting an image with no placements.
        if (t.screens.active.kitty_images.generation != self.kitty_storage_generation) return true;

        return false;
    }

    /// Rebuild the Kitty placements from the render state, and prepare
    /// or unload the textures they need. `render_state` must have just
    /// been updated from `t`. The terminal is only read to look up
    /// images.
    ///
    /// This reads and writes state used by drawing.
    pub fn kittyUpdate(
        self: *State,
        alloc: Allocator,
        t: *const terminal.Terminal,
        render_state: *const terminal.RenderState,
    ) void {
        const storage = &t.screens.active.kitty_images;

        // Remember what we are building from, so that kittyRequiresUpdate
        // can tell when it changes.
        self.kitty_placements_generation = render_state.imagePlacementsGeneration();
        self.kitty_storage_generation = storage.generation;

        // We always clear our previous placements no matter what because
        // we rebuild them from scratch.
        self.kitty_placements.clearRetainingCapacity();

        // Go through our known images and if there are any that are no longer
        // in use then mark them to be freed.
        //
        // This never conflicts with the below because a placement can't
        // reference an image that doesn't exist.
        {
            var it = self.images.iterator();
            while (it.next()) |kv| {
                switch (kv.key_ptr.*) {
                    // We're only looking at Kitty images
                    .kitty => |id| if (storage.imageById(id)) |image| {
                        // An image whose displayed pixels are pending must
                        // not keep an older texture for the same ID drawable
                        // while its placements wait. For an animation, the
                        // displayed pixels are the current frame's.
                        if (image.renderData().isPending()) {
                            kv.value_ptr.image.markForUnload();
                        }
                    } else {
                        kv.value_ptr.image.markForUnload();
                    },

                    .overlay => {},
                }
            }
        }

        // The render state has already positioned every placement. It
        // was updated under the same lock and only returns placements it
        // can draw, so their images exist and are fully loaded.
        var it = render_state.imagePlacementIterator();
        while (it.next()) |p| {
            const image = switch (p.protocol) {
                .kitty => storage.imageById(p.image_id) orelse continue,
            };

            // For errors we log and continue. We try to place other
            // placements even if one fails.
            self.prepKittyImage(alloc, &image) catch |err| {
                log.warn("error preparing kitty placement err={}", .{err});
                continue;
            };
            self.kitty_placements.append(alloc, .{
                .image_id = .{ .kitty = image.id },
                .layer = p.layer,
                .x = p.x,
                .y = p.y,
                .z = p.z,
                .width = p.width,
                .height = p.height,
                .cell_offset_x = p.offset_x,
                .cell_offset_y = p.offset_y,
                .source_x = p.source_x,
                .source_y = p.source_y,
                .source_width = p.source_width,
                .source_height = p.source_height,
            }) catch |err| {
                log.warn("error preparing kitty placement err={}", .{err});
            };
        }

        // Sort the placements by layer, then by z-index. Placements with
        // the same z-index are ordered by image, so that the order is
        // stable from frame to frame.
        std.mem.sortUnstable(
            Placement,
            self.kitty_placements.items,
            {},
            struct {
                fn lessThan(
                    ctx: void,
                    lhs: Placement,
                    rhs: Placement,
                ) bool {
                    _ = ctx;
                    const lhs_layer = @backingInt(lhs.layer);
                    const rhs_layer = @backingInt(rhs.layer);
                    if (lhs_layer != rhs_layer) return lhs_layer < rhs_layer;
                    return lhs.z < rhs.z or
                        (lhs.z == rhs.z and lhs.image_id.zLessThan(rhs.image_id));
                }
            }.lessThan,
        );

        self.kitty_bg_end = layerEnd(self.kitty_placements.items, .below_background);
        self.kitty_text_end = layerEnd(self.kitty_placements.items, .below_text);
    }

    /// Returns the index of the first placement drawn above `layer`, or
    /// the number of placements if there is none. `placements` must be
    /// sorted by layer.
    fn layerEnd(
        placements: []const Placement,
        layer: terminal.RenderState.ImageLayer,
    ) u32 {
        for (placements, 0..) |p, i| {
            if (@backingInt(p.layer) > @backingInt(layer)) return @intCast(i);
        }
        return @intCast(placements.len);
    }

    /// Prepare an image for upload to the GPU.
    fn prepImage(
        self: *State,
        alloc: Allocator,
        id: Id,
        generation: u64,
        pending: Image.Pending,
    ) Allocator.Error!void {
        // A screen switch can queue this image for removal and bring it
        // back before the next upload. Reuse it only if the pixels match.
        const gop = try self.images.getOrPut(alloc, id);
        if (gop.found_existing and gop.value_ptr.generation == generation) {
            gop.value_ptr.image.cancelUnload();
            return;
        }

        // Store it in the map
        const new_image: Image = if (pending.convertCopy(alloc)) |v| v else |_| {
            if (!gop.found_existing) {
                // If this is a new entry we can just remove it since it
                // was never sent to the GPU.
                _ = self.images.remove(id);
            } else {
                // Keep the previous generation intact in case it becomes
                // visible again before the next upload.
                gop.value_ptr.image.markForUnload();
            }

            return error.OutOfMemory;
        };

        // convertCopy already prepared the payload for upload. Install it
        // with its generation only after all fallible work has succeeded.
        if (gop.found_existing) {
            gop.value_ptr.image.markForReplace(alloc, new_image);
            gop.value_ptr.generation = generation;
        } else {
            gop.value_ptr.* = .{ .image = new_image, .generation = generation };
        }
    }

    /// Prepare the provided Kitty image for upload to the GPU by copying its
    /// data with our allocator and setting it to the pending state.
    fn prepKittyImage(
        self: *State,
        alloc: Allocator,
        image: *const terminal.kitty.graphics.Image,
    ) Allocator.Error!void {
        // For animated images this is the current animation frame;
        // the image generation changes whenever the current frame
        // does, so the upload cache stays coherent.
        const data = image.renderData().bytes() orelse unreachable;
        try self.prepImage(
            alloc,
            .{ .kitty = image.id },
            image.generation,
            .{
                .width = image.width,
                .height = image.height,
                .pixel_format = switch (image.format) {
                    .gray => .gray,
                    .gray_alpha => .gray_alpha,
                    .rgb => .rgb,
                    .rgba => .rgba,
                    .png => unreachable, // should be decoded by now
                },

                // constCasts are always gross but this one is safe is because
                // the data is only read from here and copied into its own
                // buffer.
                .data = @constCast(data.ptr),
            },
        );
    }
};

/// Represents a single image placement on the grid.
/// A placement is a request to render an instance of an image.
pub const Placement = struct {
    /// The image being rendered. This MUST be in the image map.
    image_id: Id,

    /// The layer the placement is drawn in. Kitty placements are sorted
    /// by layer first and then by z-index. Overlays are always drawn
    /// above the text.
    layer: terminal.RenderState.ImageLayer,

    /// The grid x/y where this placement is located.
    x: i32,
    y: i32,
    z: i32,

    /// The width/height of the placed image.
    width: u32,
    height: u32,

    /// The offset in pixels from the top left of the cell.
    /// This is clamped to the size of a cell.
    cell_offset_x: u32,
    cell_offset_y: u32,

    /// The source rectangle of the placement.
    source_x: u32,
    source_y: u32,
    source_width: u32,
    source_height: u32,

    /// The vertex data to draw this placement.
    fn vertex(self: Placement) GraphicsAPI.shaders.Image {
        return .{
            .grid_pos = .{
                @floatFromInt(self.x),
                @floatFromInt(self.y),
            },

            .cell_offset = .{
                @floatFromInt(self.cell_offset_x),
                @floatFromInt(self.cell_offset_y),
            },

            .source_rect = .{
                @floatFromInt(self.source_x),
                @floatFromInt(self.source_y),
                @floatFromInt(self.source_width),
                @floatFromInt(self.source_height),
            },

            .dest_size = .{
                @floatFromInt(self.width),
                @floatFromInt(self.height),
            },
        };
    }
};

/// Splits placements into batches that can each be drawn with a single
/// instanced draw call. A batch is a run of adjacent placements that all
/// show the same image.
///
/// Only adjacent placements are batched because placements can overlap, so
/// they must be drawn in order. Instances are drawn in order, too.
const BatchIterator = struct {
    /// The placements that have not been returned yet.
    placements: []const Placement,

    /// Returns the next batch, which is never empty, or null at the end.
    fn next(self: *BatchIterator) ?[]const Placement {
        if (self.placements.len == 0) return null;

        const id = self.placements[0].image_id;
        const len = for (self.placements[1..], 1..) |p, i| {
            if (!std.meta.eql(p.image_id, id)) break i;
        } else self.placements.len;

        defer self.placements = self.placements[len..];
        return self.placements[0..len];
    }
};

/// Image identifier used to store and lookup images.
///
/// This is tagged by different image types to make it easier to
/// store different kinds of images in the same map without having
/// to worry about ID collisions.
pub const Id = union(enum) {
    /// Image sent to the terminal state via the kitty graphics protocol.
    /// The value is the ID assigned by the terminal.
    kitty: u32,

    /// Debug overlay. This is always composited down to a single
    /// image for now. In the future we can support layers here if we want.
    overlay,

    /// Z-ordering tie-breaker for images with the same z value.
    pub fn zLessThan(lhs: Id, rhs: Id) bool {
        // If our tags aren't the same, we sort by tag.
        if (std.meta.activeTag(lhs) != std.meta.activeTag(rhs)) {
            return switch (lhs) {
                // Kitty images always sort before (lower z) non-kitty images.
                .kitty => true,

                .overlay => false,
            };
        }

        switch (lhs) {
            .kitty => |lhs_id| {
                const rhs_id = rhs.kitty;
                return lhs_id < rhs_id;
            },

            // No sensical ordering
            .overlay => return false,
        }
    }
};

/// The map used for storing images.
pub const ImageMap = std.AutoHashMapUnmanaged(Id, struct {
    image: Image,

    /// The generation of the terminal image this was created from
    /// (see terminal.kitty.graphics.Image.generation). Used to detect
    /// staleness: a differing generation for the same ID means the
    /// contents changed and the texture must be replaced.
    generation: u64,
});

/// The state for a single image that is to be rendered.
pub const Image = union(enum) {
    /// The image data is pending upload to the GPU.
    ///
    /// This data is owned by this union so it must be freed once uploaded.
    pending: Pending,

    /// This is the same as the pending states but there is
    /// a texture already allocated that we want to replace.
    replace: Replace,

    /// The image is uploaded and ready to be used.
    ready: Texture,

    /// The image isn't uploaded yet but is scheduled to be unloaded.
    unload_pending: Pending,
    /// The image is uploaded and is scheduled to be unloaded.
    unload_ready: Texture,
    /// The image is uploaded and scheduled to be replaced
    /// with new data, but it's also scheduled to be unloaded.
    unload_replace: Replace,

    pub const Replace = struct {
        texture: Texture,
        pending: Pending,
    };

    /// Pending image data that needs to be uploaded to the GPU.
    pub const Pending = struct {
        height: u32,
        width: u32,
        pixel_format: PixelFormat,

        /// Data is always expected to be (width * height * bpp).
        data: [*]u8,

        pub fn dataSlice(self: Pending) []u8 {
            return self.data[0..self.len()];
        }

        pub fn len(self: Pending) usize {
            return self.width * self.height * self.pixel_format.bpp();
        }

        pub const PixelFormat = enum {
            /// 1 byte per pixel grayscale.
            gray,
            /// 2 bytes per pixel grayscale + alpha.
            gray_alpha,
            /// 3 bytes per pixel RGB.
            rgb,
            /// 3 bytes per pixel BGR.
            bgr,
            /// 4 byte per pixel RGBA.
            rgba,
            /// 4 byte per pixel BGRA.
            bgra,

            /// Get bytes per pixel for this format.
            pub inline fn bpp(self: PixelFormat) usize {
                return switch (self) {
                    .gray => 1,
                    .gray_alpha => 2,
                    .rgb => 3,
                    .bgr => 3,
                    .rgba => 4,
                    .bgra => 4,
                };
            }
        };

        /// Converts the image data to a copy with a format that can be uploaded to the GPU.
        fn convertCopy(self: *const Image.Pending, alloc: Allocator) wuffs.Error!Image {
            // As things stand, we currently convert all images to RGBA before
            // uploading to the GPU. This just makes things easier. In the future
            // we may want to support other formats.
            const data = self.dataSlice();
            const rgba = try switch (self.pixel_format) {
                .gray => wuffs.swizzle.gToRgba(alloc, data),
                .gray_alpha => wuffs.swizzle.gaToRgba(alloc, data),
                .rgb => wuffs.swizzle.rgbToRgba(alloc, data),
                .bgr => wuffs.swizzle.bgrToRgba(alloc, data),
                .rgba => alloc.dupe(u8, data),
                .bgra => wuffs.swizzle.bgraToRgba(alloc, data),
            };
            const result: Image = .{ .pending = .{
                .height = self.height,
                .width = self.width,
                .pixel_format = .rgba,
                .data = rgba.ptr,
            } };
            return result;
        }
    };

    pub fn deinit(self: Image, alloc: Allocator) void {
        switch (self) {
            .pending,
            .unload_pending,
            => |p| alloc.free(p.dataSlice()),

            .replace, .unload_replace => |r| {
                alloc.free(r.pending.dataSlice());
                r.texture.deinit();
            },

            .ready,
            .unload_ready,
            => |t| t.deinit(),
        }
    }

    /// Mark this image for unload whatever state it is in.
    pub fn markForUnload(self: *Image) void {
        self.* = switch (self.*) {
            .unload_pending,
            .unload_replace,
            .unload_ready,
            => return,

            .ready => |t| .{ .unload_ready = t },
            .pending => |p| .{ .unload_pending = p },
            .replace => |r| .{ .unload_replace = r },
        };
    }

    /// Undo `markForUnload`, keeping the texture and any pending pixels.
    /// Does nothing if the image isn't marked for unload.
    fn cancelUnload(self: *Image) void {
        self.* = switch (self.*) {
            .unload_ready => |t| .{ .ready = t },
            .unload_pending => |p| .{ .pending = p },
            .unload_replace => |r| .{ .replace = r },
            .ready, .pending, .replace => return,
        };
    }

    /// Mark the current image to be replaced with a pending one. This will
    /// attempt to update the existing texture if we have one, otherwise it
    /// will act like a new upload.
    pub fn markForReplace(self: *Image, alloc: Allocator, img: Image) void {
        assert(img.isPending());

        // If we have pending data right now, free it.
        if (self.getPending()) |p| {
            alloc.free(p.dataSlice());
        }
        // If we have an existing texture, use it in the replace.
        if (self.getTexture()) |t| {
            self.* = .{ .replace = .{
                .texture = t,
                .pending = img.getPending().?,
            } };
            return;
        }
        // Otherwise we just become a pending image.
        self.* = .{ .pending = img.getPending().? };
    }

    /// Returns true if this image is pending upload.
    pub fn isPending(self: Image) bool {
        return self.getPending() != null;
    }

    /// Returns true if this image has an associated texture.
    pub fn hasTexture(self: Image) bool {
        return self.getTexture() != null;
    }

    /// Returns true if this image is marked for unload.
    pub fn isUnloading(self: Image) bool {
        return switch (self) {
            .unload_pending,
            .unload_replace,
            .unload_ready,
            => true,

            .pending,
            .replace,
            .ready,
            => false,
        };
    }

    /// Upload the pending image to the GPU and change the state of this
    /// image to ready.
    pub fn upload(
        self: *Image,
        alloc: Allocator,
        api: *const GraphicsAPI,
    ) error{
        /// Texture creation failed, usually a GPU memory issue.
        UploadFailed,
    }!void {
        assert(self.isPending());

        // Get our pending info
        const p = self.getPending().?;
        assert(p.pixel_format == .rgba);

        // Create our texture
        const texture = Texture.init(
            api.imageTextureOptions(.rgba, true),
            @intCast(p.width),
            @intCast(p.height),
            p.dataSlice(),
        ) catch return error.UploadFailed;
        errdefer comptime unreachable;

        // Uploaded. We can now clear our data and change our state.
        //
        // NOTE: For the `replace` state, this will free the old texture.
        //       We don't currently actually replace the existing texture
        //       in-place but that is an optimization we can do later.
        self.deinit(alloc);
        self.* = .{ .ready = texture };
    }

    /// Returns any pending image data for this image that requires upload.
    ///
    /// If there is no pending data to upload, returns null.
    fn getPending(self: Image) ?Pending {
        return switch (self) {
            .pending,
            .unload_pending,
            => |p| p,

            .replace,
            .unload_replace,
            => |r| r.pending,

            else => null,
        };
    }

    /// Returns the texture for this image.
    ///
    /// If there is no texture for it yet, returns null.
    fn getTexture(self: Image) ?Texture {
        return switch (self) {
            .ready,
            .unload_ready,
            => |t| t,

            .replace,
            .unload_replace,
            => |r| r.texture,

            else => null,
        };
    }
};

test "kitty renderer ignores pending payloads and removes replaced placements" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try terminal.Terminal.init(io, alloc, .{ .rows = 3, .cols = 3 });
    defer t.deinit(alloc);
    t.width_px = 30;
    t.height_px = 30;

    var state: State = .empty;
    defer state.deinit(alloc);
    var render_state: terminal.RenderState = .empty;
    defer render_state.deinit(alloc);

    const storage = &t.screens.active.kitty_images;
    const tracked = t.screens.active.pages.countTrackedPins();
    const pending = try storage.addPendingImage(io, alloc, t.screens.active, .{
        .id = 1,
        .width = 1,
        .height = 1,
        .format = .rgba,
        .data = .{ .pending = 4 },
    });
    const pin = try t.screens.active.pages.trackPin(
        t.screens.active.cursor.page_pin.*,
    );
    try storage.addPlacement(io, alloc, t.screens.active, 1, 1, .{
        .location = .{ .pin = pin },
        .columns = 1,
        .rows = 1,
    });

    try render_state.update(alloc, &t);
    state.kittyUpdate(alloc, &t, &render_state);
    try testing.expectEqual(@as(usize, 1), storage.placements.count());
    try testing.expectEqual(@as(usize, 0), state.kitty_placements.items.len);
    try testing.expect(state.images.get(.{ .kitty = 1 }) == null);

    const pixels = try alloc.dupe(u8, "rgba");
    try testing.expect(pending.complete(storage, io, pixels));
    try render_state.update(alloc, &t);
    state.kittyUpdate(alloc, &t, &render_state);
    try testing.expectEqual(@as(usize, 1), state.kitty_placements.items.len);
    try testing.expectEqual(
        storage.imageById(1).?.generation,
        state.images.get(.{ .kitty = 1 }).?.generation,
    );

    // A newer pending replacement deletes the native placement and marks the
    // copied texture data for unload.
    _ = try storage.addPendingImage(io, alloc, t.screens.active, .{
        .id = 1,
        .width = 1,
        .height = 1,
        .format = .rgba,
        .data = .{ .pending = 4 },
    });
    try render_state.update(alloc, &t);
    state.kittyUpdate(alloc, &t, &render_state);
    try testing.expectEqual(@as(usize, 0), storage.placements.count());
    try testing.expectEqual(tracked, t.screens.active.pages.countTrackedPins());
    try testing.expectEqual(@as(usize, 0), state.kitty_placements.items.len);
    try testing.expect(state.images.get(.{ .kitty = 1 }).?.image.isUnloading());
}

test "kitty renderer uses the intersected source rectangle" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try terminal.Terminal.init(io, alloc, .{ .rows = 3, .cols = 3 });
    defer t.deinit(alloc);
    t.width_px = 30;
    t.height_px = 30;

    var state: State = .empty;
    defer state.deinit(alloc);
    var render_state: terminal.RenderState = .empty;
    defer render_state.deinit(alloc);

    const storage = &t.screens.active.kitty_images;
    const pixels = try alloc.alloc(u8, 4 * 3 * 3);
    @memset(pixels, 0);
    try storage.addImage(io, alloc, t.screens.active, .{
        .id = 1,
        .width = 4,
        .height = 3,
        .format = .rgb,
        .data = .{ .complete = pixels },
    });
    const pin = try t.screens.active.pages.trackPin(
        t.screens.active.cursor.page_pin.*,
    );
    try storage.addPlacement(io, alloc, t.screens.active, 1, 1, .{
        .location = .{ .pin = pin },
        .source_x = 3,
        .source_y = 1,
    });

    try render_state.update(alloc, &t);
    state.kittyUpdate(alloc, &t, &render_state);
    try testing.expectEqual(@as(usize, 1), state.kitty_placements.items.len);

    const placement = state.kitty_placements.items[0];
    try testing.expectEqual(@as(u32, 1), placement.width);
    try testing.expectEqual(@as(u32, 2), placement.height);
    try testing.expectEqual(@as(u32, 3), placement.source_x);
    try testing.expectEqual(@as(u32, 1), placement.source_y);
    try testing.expectEqual(@as(u32, 1), placement.source_width);
    try testing.expectEqual(@as(u32, 2), placement.source_height);
}

test "kitty renderer positions relative placements from the parent pin" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try terminal.Terminal.init(io, alloc, .{ .rows = 10, .cols = 10 });
    defer t.deinit(alloc);
    t.width_px = 100;
    t.height_px = 100;

    var state: State = .empty;
    defer state.deinit(alloc);
    var render_state: terminal.RenderState = .empty;
    defer render_state.deinit(alloc);

    const storage = &t.screens.active.kitty_images;
    const pixels = try alloc.alloc(u8, 3);
    @memset(pixels, 0);
    try storage.addImage(io, alloc, t.screens.active, .{
        .id = 1,
        .width = 1,
        .height = 1,
        .format = .rgb,
        .data = .{ .complete = pixels },
    });

    // Parent at (2, 1).
    const pin = try t.screens.active.pages.trackPin(
        t.screens.active.pages.pin(.{ .active = .{ .x = 2, .y = 1 } }).?,
    );
    try storage.addPlacement(io, alloc, t.screens.active, 1, 1, .{
        .location = .{ .pin = pin },
        .columns = 1,
        .rows = 1,
    });

    // Child offset (3, 2) cells from the parent.
    try storage.addPlacement(io, alloc, t.screens.active, 1, 2, .{
        .location = .{ .relative = .{
            .parent = .{
                .image_id = 1,
                .placement_id = .{ .tag = .external, .id = 1 },
            },
            .horizontal_offset = 3,
            .vertical_offset = 2,
        } },
        .columns = 1,
        .rows = 1,
        .z = 1,
    });

    try render_state.update(alloc, &t);
    state.kittyUpdate(alloc, &t, &render_state);
    try testing.expectEqual(@as(usize, 2), state.kitty_placements.items.len);

    // Sorted by z: parent (z=0) first, child (z=1) second.
    const parent = state.kitty_placements.items[0];
    try testing.expectEqual(@as(i32, 2), parent.x);
    try testing.expectEqual(@as(i32, 1), parent.y);
    const child = state.kitty_placements.items[1];
    try testing.expectEqual(@as(i32, 5), child.x);
    try testing.expectEqual(@as(i32, 3), child.y);

    // The update stored the generations it was built from, so nothing
    // needs another update.
    try testing.expectEqual(render_state.imagePlacementsGeneration(), state.kitty_placements_generation);
    try testing.expectEqual(storage.generation, state.kitty_storage_generation);
    try testing.expect(!state.kittyRequiresUpdate(&t, &render_state));
}

test "kitty renderer relative placement with negative offsets" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try terminal.Terminal.init(io, alloc, .{ .rows = 10, .cols = 10 });
    defer t.deinit(alloc);
    t.width_px = 100;
    t.height_px = 100;

    var state: State = .empty;
    defer state.deinit(alloc);
    var render_state: terminal.RenderState = .empty;
    defer render_state.deinit(alloc);

    const storage = &t.screens.active.kitty_images;
    const pixels = try alloc.alloc(u8, 3);
    @memset(pixels, 0);
    try storage.addImage(io, alloc, t.screens.active, .{
        .id = 1,
        .width = 1,
        .height = 1,
        .format = .rgb,
        .data = .{ .complete = pixels },
    });

    const pin = try t.screens.active.pages.trackPin(
        t.screens.active.pages.pin(.{ .active = .{ .x = 2, .y = 2 } }).?,
    );
    try storage.addPlacement(io, alloc, t.screens.active, 1, 1, .{
        .location = .{ .pin = pin },
        .columns = 1,
        .rows = 1,
    });

    // Hangs up and to the left of the viewport but still has visible
    // cells at (0, 0), so it must be kept with a negative position.
    try storage.addPlacement(io, alloc, t.screens.active, 1, 2, .{
        .location = .{ .relative = .{
            .parent = .{
                .image_id = 1,
                .placement_id = .{ .tag = .external, .id = 1 },
            },
            .horizontal_offset = -3,
            .vertical_offset = -3,
        } },
        .columns = 2,
        .rows = 2,
        .z = 1,
    });

    // Entirely off the left edge of the screen: culled.
    try storage.addPlacement(io, alloc, t.screens.active, 1, 3, .{
        .location = .{ .relative = .{
            .parent = .{
                .image_id = 1,
                .placement_id = .{ .tag = .external, .id = 1 },
            },
            .horizontal_offset = -9,
        } },
        .columns = 2,
        .rows = 2,
        .z = 2,
    });

    try render_state.update(alloc, &t);
    state.kittyUpdate(alloc, &t, &render_state);
    try testing.expectEqual(@as(usize, 2), state.kitty_placements.items.len);
    const child = state.kitty_placements.items[1];
    try testing.expectEqual(@as(i32, -1), child.x);
    try testing.expectEqual(@as(i32, -1), child.y);
}

test "kitty renderer positions relative placements from virtual parent placeholders" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try terminal.Terminal.init(io, alloc, .{ .rows = 5, .cols = 5 });
    defer t.deinit(alloc);
    t.width_px = 50;
    t.height_px = 50;
    t.modes.set(.grapheme_cluster, true);

    var state: State = .empty;
    defer state.deinit(alloc);
    var render_state: terminal.RenderState = .empty;
    defer render_state.deinit(alloc);

    const storage = &t.screens.active.kitty_images;
    const pixels = try alloc.alloc(u8, 10 * 10 * 3);
    @memset(pixels, 0);
    try storage.addImage(io, alloc, t.screens.active, .{
        .id = 1,
        .width = 10,
        .height = 10,
        .format = .rgb,
        .data = .{ .complete = pixels },
    });
    try storage.addPlacement(io, alloc, t.screens.active, 1, 1, .{
        .location = .{ .virtual = {} },
    });

    // Placeholder cells for the virtual placement at (1, 1) and
    // (3, 2): the minimum cell (1, 1) is the anchor for relative
    // placements rooted at the virtual placement.
    try t.setAttribute(.{ .@"256_fg" = 1 });
    try t.setAttribute(.{ .@"256_underline_color" = 1 });
    t.screens.active.cursorAbsolute(1, 1);
    try t.printString("\u{10EEEE}\u{0305}\u{0305}");
    t.screens.active.cursorAbsolute(3, 2);
    try t.printString("\u{10EEEE}\u{0305}\u{0305}");

    // Child of the virtual placement, offset (1, 2) cells.
    try storage.addPlacement(io, alloc, t.screens.active, 1, 2, .{
        .location = .{ .relative = .{
            .parent = .{
                .image_id = 1,
                .placement_id = .{ .tag = .external, .id = 1 },
            },
            .horizontal_offset = 1,
            .vertical_offset = 2,
        } },
        .columns = 1,
        .rows = 1,
        .z = 5,
    });

    try render_state.update(alloc, &t);
    state.kittyUpdate(alloc, &t, &render_state);
    try testing.expectEqual(render_state.imagePlacementsGeneration(), state.kitty_placements_generation);
    try testing.expectEqual(storage.generation, state.kitty_storage_generation);

    // Two placeholder runs (z=-1) plus the child (z=5), sorted by z.
    try testing.expectEqual(@as(usize, 3), state.kitty_placements.items.len);
    const child = state.kitty_placements.items[2];
    try testing.expectEqual(@as(i32, 5), child.z);
    try testing.expectEqual(@as(i32, 2), child.x);
    try testing.expectEqual(@as(i32, 3), child.y);
}

test "kitty renderer skips updates for rows without placeholder cells" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try terminal.Terminal.init(io, alloc, .{ .rows = 5, .cols = 5 });
    defer t.deinit(alloc);
    t.width_px = 50;
    t.height_px = 50;
    t.modes.set(.grapheme_cluster, true);

    var state: State = .empty;
    defer state.deinit(alloc);
    var render_state: terminal.RenderState = .empty;
    defer render_state.deinit(alloc);

    const storage = &t.screens.active.kitty_images;
    const pixels = try alloc.alloc(u8, 10 * 10 * 3);
    @memset(pixels, 0);
    try storage.addImage(io, alloc, t.screens.active, .{
        .id = 1,
        .width = 10,
        .height = 10,
        .format = .rgb,
        .data = .{ .complete = pixels },
    });
    try storage.addPlacement(io, alloc, t.screens.active, 1, 1, .{
        .location = .{ .virtual = {} },
    });
    try t.setAttribute(.{ .@"256_fg" = 1 });
    try t.setAttribute(.{ .@"256_underline_color" = 1 });
    t.screens.active.cursorAbsolute(1, 1);
    try t.printString("\u{10EEEE}\u{0305}\u{0305}");
    try t.setAttribute(.{ .unset = {} });

    try render_state.update(alloc, &t);
    try testing.expect(state.kittyRequiresUpdate(&t, &render_state));
    state.kittyUpdate(alloc, &t, &render_state);
    try testing.expectEqual(render_state.imagePlacementsGeneration(), state.kitty_placements_generation);
    try testing.expectEqual(storage.generation, state.kitty_storage_generation);
    try testing.expectEqual(@as(usize, 1), state.kitty_placements.items.len);

    // A row without placeholder cells changes. The render state is
    // dirty, but its placements are not.
    t.screens.active.pages.pin(.{ .active = .{ .y = 3 } }).?.markDirty();
    try render_state.update(alloc, &t);
    try testing.expect(render_state.dirty != .false);
    try testing.expect(!state.kittyRequiresUpdate(&t, &render_state));

    // Overwriting the placeholder cells removes the image.
    t.screens.active.cursorAbsolute(1, 1);
    try t.printString("x");
    try render_state.update(alloc, &t);
    try testing.expect(state.kittyRequiresUpdate(&t, &render_state));
    state.kittyUpdate(alloc, &t, &render_state);
    try testing.expectEqual(@as(usize, 0), state.kitty_placements.items.len);
}

test "kitty renderer skips updates for rows without placeholder cells with fixed placements" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try terminal.Terminal.init(io, alloc, .{ .rows = 5, .cols = 5 });
    defer t.deinit(alloc);
    t.width_px = 50;
    t.height_px = 50;
    t.modes.set(.grapheme_cluster, true);

    var state: State = .empty;
    defer state.deinit(alloc);
    var render_state: terminal.RenderState = .empty;
    defer render_state.deinit(alloc);

    const storage = &t.screens.active.kitty_images;
    const pixels = try alloc.alloc(u8, 10 * 10 * 3);
    @memset(pixels, 0);
    try storage.addImage(io, alloc, t.screens.active, .{
        .id = 1,
        .width = 10,
        .height = 10,
        .format = .rgb,
        .data = .{ .complete = pixels },
    });

    // A virtual placement shown with placeholder cells on row 1, and a
    // fixed placement at (3, 0).
    try storage.addPlacement(io, alloc, t.screens.active, 1, 1, .{
        .location = .{ .virtual = {} },
    });
    const pin = try t.screens.active.pages.trackPin(
        t.screens.active.pages.pin(.{ .active = .{ .x = 3, .y = 0 } }).?,
    );
    try storage.addPlacement(io, alloc, t.screens.active, 1, 2, .{
        .location = .{ .pin = pin },
        .columns = 1,
        .rows = 1,
    });
    try t.setAttribute(.{ .@"256_fg" = 1 });
    try t.setAttribute(.{ .@"256_underline_color" = 1 });
    t.screens.active.cursorAbsolute(1, 1);
    try t.printString("\u{10EEEE}\u{0305}\u{0305}");
    try t.setAttribute(.{ .unset = {} });

    try render_state.update(alloc, &t);
    try testing.expect(state.kittyRequiresUpdate(&t, &render_state));
    state.kittyUpdate(alloc, &t, &render_state);
    try testing.expectEqual(@as(usize, 2), state.kitty_placements.items.len);

    // A row without placeholder cells changes. The render state is
    // dirty, but neither placement is affected.
    t.screens.active.pages.pin(.{ .active = .{ .y = 3 } }).?.markDirty();
    try render_state.update(alloc, &t);
    try testing.expect(render_state.dirty != .false);
    try testing.expect(!state.kittyRequiresUpdate(&t, &render_state));
}

test "kitty renderer unloads the texture of a deleted image without placements" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try terminal.Terminal.init(io, alloc, .{ .rows = 3, .cols = 3 });
    defer t.deinit(alloc);
    t.width_px = 30;
    t.height_px = 30;

    var state: State = .empty;
    defer state.deinit(alloc);
    var render_state: terminal.RenderState = .empty;
    defer render_state.deinit(alloc);

    const storage = &t.screens.active.kitty_images;
    const pixels = try alloc.alloc(u8, 3);
    @memset(pixels, 0);
    try storage.addImage(io, alloc, t.screens.active, .{
        .id = 1,
        .width = 1,
        .height = 1,
        .format = .rgb,
        .data = .{ .complete = pixels },
    });
    const pin = try t.screens.active.pages.trackPin(
        t.screens.active.cursor.page_pin.*,
    );
    try storage.addPlacement(io, alloc, t.screens.active, 1, 1, .{
        .location = .{ .pin = pin },
        .columns = 1,
        .rows = 1,
    });
    try render_state.update(alloc, &t);
    state.kittyUpdate(alloc, &t, &render_state);
    try testing.expectEqual(@as(usize, 1), state.kitty_placements.items.len);

    // Delete the placement but keep the image. The texture stays.
    storage.delete(io, alloc, &t, .{ .id = .{ .image_id = 1, .placement_id = 1 } });
    try testing.expect(storage.imageById(1) != null);
    try render_state.update(alloc, &t);
    try testing.expect(state.kittyRequiresUpdate(&t, &render_state));
    state.kittyUpdate(alloc, &t, &render_state);
    try testing.expectEqual(@as(usize, 0), state.kitty_placements.items.len);
    try testing.expect(!state.images.get(.{ .kitty = 1 }).?.image.isUnloading());

    // Delete the image. The render state's placements don't change, but
    // the texture must still be unloaded.
    const placements_generation = render_state.imagePlacementsGeneration();
    storage.delete(io, alloc, &t, .{ .id = .{ .image_id = 1, .delete = true } });
    try testing.expect(storage.imageById(1) == null);
    try render_state.update(alloc, &t);
    try testing.expectEqual(placements_generation, render_state.imagePlacementsGeneration());
    try testing.expect(state.kittyRequiresUpdate(&t, &render_state));
    state.kittyUpdate(alloc, &t, &render_state);
    try testing.expect(state.images.get(.{ .kitty = 1 }).?.image.isUnloading());
    try testing.expect(!state.kittyRequiresUpdate(&t, &render_state));
}

test "kitty renderer uploads the current animation frame" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try terminal.Terminal.init(io, alloc, .{ .rows = 3, .cols = 3 });
    defer t.deinit(alloc);
    t.width_px = 30;
    t.height_px = 30;

    var state: State = .empty;
    defer state.deinit(alloc);
    var render_state: terminal.RenderState = .empty;
    defer render_state.deinit(alloc);

    const storage = &t.screens.active.kitty_images;
    try storage.addImage(io, alloc, t.screens.active, .{
        .id = 1,
        .width = 1,
        .height = 1,
        .format = .rgba,
        .data = .{ .complete = try alloc.dupe(u8, &.{ 255, 0, 0, 255 }) },
    });
    const pin = try t.screens.active.pages.trackPin(
        t.screens.active.cursor.page_pin.*,
    );
    try storage.addPlacement(io, alloc, t.screens.active, 1, 1, .{
        .location = .{ .pin = pin },
        .columns = 1,
        .rows = 1,
    });

    try render_state.update(alloc, &t);
    state.kittyUpdate(alloc, &t, &render_state);
    const gen1 = state.images.get(.{ .kitty = 1 }).?.generation;
    try testing.expectEqualSlices(
        u8,
        &.{ 255, 0, 0, 255 },
        state.images.get(.{ .kitty = 1 }).?.image.pending.dataSlice(),
    );

    // Attach an animation and make its extra frame current, the way
    // an animation tick would.
    const img = storage.images.getPtr(1).?;
    const anim = try alloc.create(terminal.kitty.graphics.Animation);
    anim.* = .{};
    img.animation = anim;
    try anim.frames.append(alloc, .{
        .data = try alloc.dupe(u8, &.{ 0, 0, 255, 255 }),
        .gap_ms = 40,
    });
    anim.current_index = 1;
    storage.markImageContentChanged(io, img);

    // The renderer must pick up the frame's pixels under a fresh
    // generation.
    try render_state.update(alloc, &t);
    state.kittyUpdate(alloc, &t, &render_state);
    const entry = state.images.get(.{ .kitty = 1 }).?;
    try testing.expect(entry.generation > gen1);
    try testing.expectEqualSlices(
        u8,
        &.{ 0, 0, 255, 255 },
        entry.image.pending.dataSlice(),
    );
}

test "kitty renderer restores RGB images before a queued unload" {
    const testing = std.testing;
    const alloc = testing.allocator;
    for ([_][]const u8{
        "\x1b_Ga=T,f=24,s=1,v=1,i=1,C=1;/wAA\x1b\\",
        "\x1b_Ga=T,f=32,s=1,v=1,i=1,C=1;/wAA/w==\x1b\\",
    }) |transmit| {
        var t = try terminal.Terminal.init(testing.io, alloc, .{ .rows = 3, .cols = 3 });
        defer t.deinit(alloc);
        t.width_px = 30;
        t.height_px = 30;
        var stream = t.vtStream();
        defer stream.deinit();
        var state: State = .empty;
        defer state.deinit(alloc);
        var render_state: terminal.RenderState = .empty;
        defer render_state.deinit(alloc);

        const id: Id = .{ .kitty = 1 };
        stream.nextSlice(transmit);
        try render_state.update(alloc, &t);
        try testing.expect(state.kittyRequiresUpdate(&t, &render_state));
        state.kittyUpdate(alloc, &t, &render_state);

        const original = state.images.get(id).?.image.pending.data;

        // Switch screens twice without an intervening upload.
        stream.nextSlice("\x1b[?1049h");
        try render_state.update(alloc, &t);
        try testing.expect(state.kittyRequiresUpdate(&t, &render_state));
        state.kittyUpdate(alloc, &t, &render_state);
        try testing.expect(state.images.get(id).?.image.isUnloading());
        stream.nextSlice("\x1b[?1049l");
        try render_state.update(alloc, &t);
        try testing.expect(state.kittyRequiresUpdate(&t, &render_state));
        state.kittyUpdate(alloc, &t, &render_state);
        try testing.expectEqual(1, state.kitty_placements.items.len);
        const image = state.images.get(id).?.image;
        try testing.expect(image == .pending);
        try testing.expectEqual(original, image.pending.data);
        try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, image.pending.dataSlice());

        // A different image on the alternate screen can reuse the same
        // ID. Each switch must select the pixels belonging to that screen.
        stream.nextSlice("\x1b[?1049h\x1b_Ga=T,f=24,s=1,v=1,i=1,C=1;AP8A\x1b\\");
        try render_state.update(alloc, &t);
        try testing.expect(state.kittyRequiresUpdate(&t, &render_state));
        state.kittyUpdate(alloc, &t, &render_state);
        const alternate = state.images.get(id).?.image;
        try testing.expect(alternate == .pending);
        try testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, alternate.pending.dataSlice());
        stream.nextSlice("\x1b[?1049l");
        try render_state.update(alloc, &t);
        try testing.expect(state.kittyRequiresUpdate(&t, &render_state));
        state.kittyUpdate(alloc, &t, &render_state);
        const primary = state.images.get(id).?.image;
        try testing.expect(primary == .pending);
        try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, primary.pending.dataSlice());
    }
}

test "kitty renderer cancels unload without copying or replacing a texture" {
    const testing = std.testing;
    var state: State = .empty;
    // Only the map owns memory. No real texture is created in this test.
    defer state.images.deinit(testing.allocator);
    const id: Id = .{ .kitty = 1 };
    var texture: Texture = undefined;
    texture.width = 42;
    var pixel = [_]u8{ 255, 0, 0, 255 };
    const pending: Image.Pending = .{
        .width = 1,
        .height = 1,
        .pixel_format = .rgba,
        .data = &pixel,
    };
    try state.images.put(testing.allocator, id, .{
        .generation = 1,
        .image = .{ .unload_ready = texture },
    });
    const entry = state.images.getPtr(id).?;
    try state.prepImage(testing.failing_allocator, id, 1, pending);
    try testing.expect(entry.image == .ready);
    try testing.expectEqual(42, entry.image.ready.width);
    try testing.expect(!entry.image.isPending());

    // A failed conversion must leave the last good generation intact.
    try testing.expectError(error.OutOfMemory, state.prepImage(testing.failing_allocator, id, 2, pending));
    try testing.expectEqual(1, entry.generation);
    try testing.expect(entry.image.isUnloading());
    try state.prepImage(testing.failing_allocator, id, 1, pending);
    try testing.expect(entry.image == .ready);
    try testing.expectEqual(42, entry.image.ready.width);

    entry.image = .{ .unload_replace = .{ .texture = texture, .pending = pending } };
    try state.prepImage(testing.failing_allocator, id, 1, pending);
    try testing.expect(entry.image == .replace);
    try testing.expectEqual(42, entry.image.replace.texture.width);
    try testing.expectEqual(pending.data, entry.image.replace.pending.data);
}

test "placement batches" {
    const testing = std.testing;

    const Run = struct { id: Id, len: usize };
    const kitty1: Id = .{ .kitty = 1 };
    const kitty2: Id = .{ .kitty = 2 };

    const cases: []const struct {
        runs: []const Run,
        expected: []const usize,
    } = &.{
        .{ .runs = &.{}, .expected = &.{} },
        .{ .runs = &.{.{ .id = kitty1, .len = 1 }}, .expected = &.{1} },

        // Placements of the same image that aren't adjacent stay separate,
        // so that the drawing order doesn't change.
        .{
            .runs = &.{
                .{ .id = kitty1, .len = 3 },
                .{ .id = kitty2, .len = 1 },
                .{ .id = kitty1, .len = 2 },
                .{ .id = .overlay, .len = 1 },
            },
            .expected = &.{ 3, 1, 2, 1 },
        },
    };

    for (cases) |case| {
        var placements: std.ArrayList(Placement) = .empty;
        defer placements.deinit(testing.allocator);
        for (case.runs) |run| {
            // Only the image ID matters for batching.
            var p: Placement = undefined;
            p.image_id = run.id;
            try placements.appendNTimes(testing.allocator, p, run.len);
        }

        // The batches must cover every placement once and in order.
        var it: BatchIterator = .{ .placements = placements.items };
        var start: usize = 0;
        for (case.expected) |len| {
            const batch = it.next().?;
            try testing.expectEqual(placements.items[start..].ptr, batch.ptr);
            try testing.expectEqual(len, batch.len);
            for (batch) |p| try testing.expectEqual(batch[0].image_id, p.image_id);
            start += len;
        }
        try testing.expectEqual(null, it.next());
        try testing.expectEqual(placements.items.len, start);
    }
}
