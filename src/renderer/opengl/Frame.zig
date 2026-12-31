//! Wrapper for handling render passes.
const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const gl = @import("opengl");

const global = @import("../../global.zig");
const Renderer = @import("../generic.zig").Renderer(OpenGL);
const OpenGL = @import("../OpenGL.zig");
const Target = @import("Target.zig");
const RenderPass = @import("RenderPass.zig");

const Health = @import("../../renderer.zig").Health;

const log = std.log.scoped(.opengl);

/// Options for beginning a frame.
pub const Options = struct {
    draw_framebuffer: gl.Framebuffer,
};

renderer: *Renderer,
target: *Target,
draw_framebuffer: gl.Framebuffer,

/// Begin encoding a frame.
pub fn begin(
    opts: Options,
    /// Once the frame has been completed, the `frameCompleted` method
    /// on the renderer is called with the health status of the frame.
    renderer: *Renderer,
    /// The target is presented via the provided renderer's API when completed.
    target: *Target,
) !Self {
    return .{
        .renderer = renderer,
        .target = target,
        .draw_framebuffer = opts.draw_framebuffer,
    };
}

/// Add a render pass to this frame with the provided attachments.
/// Returns a RenderPass which allows render steps to be added.
pub inline fn renderPass(
    self: *const Self,
    attachments: []const RenderPass.Options.Attachment,
) RenderPass {
    return RenderPass.begin(.{
        .attachments = attachments,
        .draw_framebuffer = self.draw_framebuffer,
    });
}

/// Complete this frame and present the target.
///
/// If `sync` is true, this will block until the frame is presented.
///
/// NOTE: For OpenGL, `sync` is ignored and we never block, instead
/// pushing the newly presented and exported frame to the frame queue.
pub fn complete(self: *const Self, sync: bool) void {
    _ = sync;

    // If there are any GL errors, consider the frame unhealthy.
    const health: Health = if (gl.errors.getError()) .healthy else |_| .unhealthy;

    // If the frame is healthy, draw it to an ExportedFrame
    // Then sync before exporting and pushing to the present queue.
    // The apprt pulls from this queue in its snapshot handler.
    const presented_frame: ?OpenGL.ExportedFrame = if (health == .healthy) frame: {
        const presentation_health = self.renderer.presentationHealth();
        const frame = self.renderer.api.present(
            self.target.*,
            self.draw_framebuffer,
            presentation_health,
        ) catch |err| {
            log.warn("failed to present render target: err={}", .{err});
            break :frame null;
        };

        // If we were allowed to export a DMABUF but got CPU memory back,
        // the export failed. That's usually permanent (e.g. a driver
        // without DMABUF export, like Mesa under WSL), so stop trying and
        // use CPU presentation from now on instead of failing every frame.
        if (presentation_health == .healthy and frame == .memory) {
            self.renderer.setPresentationHealth(.unhealthy);
        }

        break :frame frame;
    } else null;

    // Sync after frame draw AND frame present GL calls.
    // This blocks until submitted operations have completed,
    // the shared write texture owned by DrawTarget relies on
    // work being completed synchronously and is not thread safe.
    gl.finish();

    // At this point the ExportedFrame is finished and can be shared
    if (presented_frame) |frame| {
        self.renderer.pushFrame(frame);

        // Notify the surface that it should redraw
        _ = self.renderer.surface_mailbox.push(.redraw, .{ .forever = {} });
    }

    // Report the health to the renderer.
    self.renderer.frameCompleted(health);
}
