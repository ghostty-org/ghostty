const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("wuffs_c");
const Error = @import("error.zig").Error;
const transform = @import("transform.zig");

const log = std.log.scoped(.wuffs_zlib);

/// Decode a complete RFC 1950 zlib stream. `size_hint` is the expected output
/// size when known; the output may grow up to `limit` bytes.
pub fn decode(
    alloc: Allocator,
    data: []const u8,
    limit: usize,
    size_hint: ?usize,
) Error![]u8 {
    return transform.decode(.zlib, log, alloc, data, limit, size_hint);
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
