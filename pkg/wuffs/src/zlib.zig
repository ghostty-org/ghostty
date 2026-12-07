const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("wuffs_c");
const Error = @import("error.zig").Error;
const check = @import("error.zig").check;

const log = std.log.scoped(.wuffs_zlib);

/// Decode a complete RFC 1950 zlib stream. `size_hint` is the expected output
/// size when known; the output may grow up to `limit` bytes.
pub fn decode(
    alloc: Allocator,
    data: []const u8,
    limit: usize,
    size_hint: ?usize,
) Error![]u8 {
    if (limit == 0) return error.Overflow;

    // Wuffs' translated decoder is opaque, so allocate its storage with Zig.
    // Request alignment explicitly since a byte allocation need not satisfy
    // the alignment of the underlying C struct.
    const decoder_buf = try alloc.alignedAlloc(u8, .@"16", c.sizeof__wuffs_zlib__decoder());
    defer alloc.free(decoder_buf);
    const decoder: ?*c.wuffs_zlib__decoder = @ptrCast(decoder_buf);
    {
        const status = c.wuffs_zlib__decoder__initialize(
            decoder,
            c.sizeof__wuffs_zlib__decoder(),
            c.WUFFS_VERSION,
            0,
        );
        try check(log, &status);
    }

    var source: c.wuffs_base__io_buffer = .{
        .data = .{ .ptr = @ptrCast(@constCast(data.ptr)), .len = data.len },
        .meta = .{ .wi = data.len, .ri = 0, .pos = 0, .closed = true },
    };

    const initial_size = @max(1, @min(limit, size_hint orelse
        std.math.mul(usize, data.len, 2) catch limit));
    var destination = try alloc.alloc(u8, initial_size);
    errdefer alloc.free(destination);

    var output: c.wuffs_base__io_buffer = .{
        .data = .{ .ptr = @ptrCast(destination.ptr), .len = destination.len },
        .meta = .{ .wi = 0, .ri = 0, .pos = 0, .closed = false },
    };
    while (true) {
        const status = c.wuffs_zlib__decoder__transform_io(
            decoder,
            &output,
            &source,
            c.wuffs_base__empty_slice_u8(),
        );
        if (c.wuffs_base__status__is_ok(&status)) {
            if (source.meta.ri != data.len) return error.WuffsError;
            return try alloc.realloc(destination, output.meta.wi);
        }
        if (status.repr != c.wuffs_base__suspension__short_write) {
            try check(log, &status);
            unreachable;
        }
        if (output.meta.wi != destination.len) return error.WuffsError;
        if (destination.len == limit) return error.Overflow;

        const next_size = destination.len + @min(destination.len, limit - destination.len);
        destination = try alloc.realloc(destination, next_size);
        output.data = .{ .ptr = @ptrCast(destination.ptr), .len = destination.len };
    }
}

test "zlib decode grows output" {
    const compressed = [_]u8{
        0x78, 0x9c, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0x28, 0x2f,
        0x4d, 0x4b, 0x2b, 0x06, 0x00, 0x1a, 0x02, 0x04, 0x60,
    };
    const output = try decode(std.testing.allocator, &compressed, 64, 1);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("hello wuffs", output);
}

test "zlib decode enforces output limit" {
    const compressed = [_]u8{
        0x78, 0x9c, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0x28, 0x2f,
        0x4d, 0x4b, 0x2b, 0x06, 0x00, 0x1a, 0x02, 0x04, 0x60,
    };
    try std.testing.expectError(error.Overflow, decode(std.testing.allocator, &compressed, 10, null));
}

test "zlib decode accepts exact limit and rejects truncated input" {
    const compressed = [_]u8{
        0x78, 0x9c, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0x28, 0x2f,
        0x4d, 0x4b, 0x2b, 0x06, 0x00, 0x1a, 0x02, 0x04, 0x60,
    };
    const output = try decode(std.testing.allocator, &compressed, 11, 11);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("hello wuffs", output);
    try std.testing.expectError(error.WuffsError, decode(std.testing.allocator, compressed[0 .. compressed.len - 1], 64, null));
}

test "zlib decode aligns decoder in an unaligned allocator buffer" {
    const testing = std.testing;
    const memory = try testing.allocator.alignedAlloc(
        u8,
        .@"16",
        c.sizeof__wuffs_zlib__decoder() + 128,
    );
    defer testing.allocator.free(memory);

    // A byte allocation from this allocator starts at an unaligned address
    // unless the caller explicitly requests a stronger alignment.
    var fba = std.heap.FixedBufferAllocator.init(memory[1..]);
    const alloc = fba.allocator();
    const compressed = [_]u8{
        0x78, 0x9c, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0x28, 0x2f,
        0x4d, 0x4b, 0x2b, 0x06, 0x00, 0x1a, 0x02, 0x04, 0x60,
    };
    const output = try decode(alloc, &compressed, 64, 11);
    defer alloc.free(output);
    try testing.expectEqualStrings("hello wuffs", output);
}

test "zlib decode rejects corrupted checksum" {
    var compressed = [_]u8{
        0x78, 0x9c, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0x28, 0x2f,
        0x4d, 0x4b, 0x2b, 0x06, 0x00, 0x1a, 0x02, 0x04, 0x60,
    };
    // Change only the Adler-32 trailer, leaving the deflate data intact.
    compressed[compressed.len - 1] ^= 1;
    try std.testing.expectError(error.WuffsError, decode(std.testing.allocator, &compressed, 64, 11));
}

test "zlib decode back-references past the window" {
    // "ghostty " 10,000 times, compressed by Python's zlib at level 9:
    // 80,000 bytes of back-references, more than the 32 KiB window, from
    // a 149 byte stream.
    const compressed = [_]u8{
        0x78, 0xda, 0xed, 0xc5, 0x21, 0x01, 0x00, 0x30, 0x08, 0x00,
        0xb0, 0x2a, 0x6f, 0xc7, 0x1d, 0x02, 0x0c, 0xed, 0xb1, 0x84,
        0xd8, 0xcc, 0xe2, 0x67, 0x75, 0xcf, 0x0b, 0xdb, 0xb6, 0x6d,
        0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb,
        0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6,
        0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d,
        0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb,
        0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6,
        0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d,
        0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb,
        0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6,
        0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d,
        0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb,
        0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6, 0x6d, 0xdb, 0xb6,
        0x6d, 0xdb, 0xb6, 0xcf, 0x0b, 0xa3, 0x78, 0xd8, 0x65,
    };
    const output = try decode(std.testing.allocator, &compressed, 1024 * 1024, null);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqual(@as(usize, 80_000), output.len);
    var it = std.mem.window(u8, output, 8, 8);
    while (it.next()) |chunk| try std.testing.expectEqualStrings("ghostty ", chunk);
}
