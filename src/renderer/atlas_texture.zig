const std = @import("std");
const testing = std.testing;
const Atlas = @import("../font/Atlas.zig");

/// Sync one frame's texture while holding the shared font grid lock.
/// The caller owns the frame until it submits it to the GPU.
pub fn sync(
    api: anytype,
    atlas: *const Atlas,
    texture: anytype,
    modified: *usize,
) !void {
    const generation = atlas.modified.load(.monotonic);
    if (atlas.size > texture.width) {
        // A new texture needs every row. Keep the old one until the
        // replacement is fully initialized so a failed upload can retry.
        const replacement = try api.initAtlasTexture(atlas);
        errdefer replacement.deinit();
        try replacement.replaceRegion(0, 0, atlas.size, atlas.size, atlas.data);
        texture.deinit();
        texture.* = replacement;
    } else if (atlas.modifiedRows(modified.*)) |rows| {
        // Both backends expect tightly packed pixels. Full-width rows
        // already have the right stride, even if the texture is larger.
        const stride = @as(usize, atlas.size) * atlas.format.depth();
        try texture.replaceRegion(
            0,
            rows.start,
            atlas.size,
            rows.end - rows.start,
            atlas.data[rows.start * stride .. rows.end * stride],
        );
    }

    // Empty writes also advance the generation. Errors above leave this
    // frame's pending changes intact.
    modified.* = generation;
}

// Model the texture in memory so we can check the uploaded pixels, byte
// count and resource lifetime without a graphics context.
const TestApi = struct {
    uploaded: usize = 0,
    fail: enum { none, allocate, upload } = .none,

    fn initAtlasTexture(self: *TestApi, atlas: *const Atlas) !Texture {
        if (self.fail == .allocate) return error.OutOfMemory;
        const pixels = try testing.allocator.alloc(u8, atlas.data.len);
        @memset(pixels, 0xaa);
        return .{
            .api = self,
            .width = atlas.size,
            .depth = atlas.format.depth(),
            .pixels = pixels,
        };
    }

    const Texture = struct {
        api: *TestApi,
        width: usize,
        depth: usize,
        pixels: []u8,

        fn deinit(self: Texture) void {
            testing.allocator.free(self.pixels);
        }

        fn replaceRegion(
            self: Texture,
            x: usize,
            y: usize,
            width: usize,
            height: usize,
            data: []const u8,
        ) !void {
            if (self.api.fail == .upload) return error.UploadFailed;
            try testing.expectEqual(0, x);
            try testing.expectEqual(self.width, width);
            const stride = width * self.depth;
            try testing.expectEqual(height * stride, data.len);
            @memcpy(self.pixels[y * stride ..][0..data.len], data);
            self.api.uploaded += data.len;
        }
    };
};

test "sync uploads only the pending atlas rows" {
    for ([_]Atlas.Format{ .grayscale, .bgra }) |format| {
        var atlas = try Atlas.init(testing.allocator, 16, format);
        defer atlas.deinit(testing.allocator);
        var api: TestApi = .{};
        var texture = try api.initAtlasTexture(&atlas);
        defer texture.deinit();

        // A frame can reuse an existing texture after a font grid change.
        var modified: usize = 0;
        try sync(&api, &atlas, &texture, &modified);
        try testing.expectEqual(atlas.data.len, api.uploaded);
        try testing.expectEqualSlices(u8, atlas.data, texture.pixels);

        api.uploaded = 0;
        const pixels = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
        atlas.set(.{ .x = 2, .y = 3, .width = 1, .height = 2 }, pixels[0 .. 2 * format.depth()]);
        try sync(&api, &atlas, &texture, &modified);
        try testing.expectEqual(2 * atlas.size * format.depth(), api.uploaded);
        try testing.expectEqualSlices(u8, atlas.data, texture.pixels);

        // Neither an unchanged atlas nor an empty write needs a transfer.
        api.uploaded = 0;
        try sync(&api, &atlas, &texture, &modified);
        atlas.set(.{ .x = 0, .y = 0, .width = 0, .height = 0 }, &.{});
        try sync(&api, &atlas, &texture, &modified);
        try testing.expectEqual(0, api.uploaded);
        try testing.expectEqual(atlas.modified.load(.monotonic), modified);
    }
}

test "sync retries failed uploads and texture replacements" {
    var atlas = try Atlas.init(testing.allocator, 8, .grayscale);
    defer atlas.deinit(testing.allocator);
    var api: TestApi = .{};
    var texture = try api.initAtlasTexture(&atlas);
    defer texture.deinit();
    var modified: usize = 0;
    try sync(&api, &atlas, &texture, &modified);

    const before_write = modified;
    atlas.set(.{ .x = 1, .y = 2, .width = 1, .height = 1 }, &.{42});
    api.fail = .upload;
    try testing.expectError(error.UploadFailed, sync(&api, &atlas, &texture, &modified));
    try testing.expectEqual(before_write, modified);
    api.fail = .none;
    try sync(&api, &atlas, &texture, &modified);
    try testing.expectEqualSlices(u8, atlas.data, texture.pixels);

    const before_grow = modified;
    const old_pixels = texture.pixels;
    try atlas.grow(testing.allocator, 16);
    api.fail = .allocate;
    try testing.expectError(error.OutOfMemory, sync(&api, &atlas, &texture, &modified));
    try testing.expectEqual(before_grow, modified);
    try testing.expectEqual(old_pixels.ptr, texture.pixels.ptr);
    api.fail = .upload;
    try testing.expectError(error.UploadFailed, sync(&api, &atlas, &texture, &modified));
    try testing.expectEqual(before_grow, modified);
    try testing.expectEqual(old_pixels.ptr, texture.pixels.ptr);

    api.fail = .none;
    api.uploaded = 0;
    try sync(&api, &atlas, &texture, &modified);
    try testing.expectEqual(atlas.data.len, api.uploaded);
    try testing.expectEqualSlices(u8, atlas.data, texture.pixels);
    try testing.expectEqual(atlas.modified.load(.monotonic), modified);
}
