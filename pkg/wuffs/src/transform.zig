//! Decompresses a whole buffer with one of Wuffs' io_transformer
//! decoders, such as `zlib` or `deflate`, growing the output as needed.
const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("wuffs_c");
const Error = @import("error.zig").Error;
const check = @import("error.zig").check;

/// The Wuffs decoders this can drive. Each name is the `wuffs_<name>__`
/// prefix of the decoder's C API.
pub const Format = enum { zlib, deflate };

/// Decode all of `data`. `size_hint` is the expected output size when
/// known; the output may grow up to `limit` bytes. Fails if the stream is
/// truncated, corrupt, or followed by more input.
pub fn decode(
    comptime format: Format,
    log: anytype,
    alloc: Allocator,
    data: []const u8,
    limit: usize,
    size_hint: ?usize,
) Error![]u8 {
    const prefix = "wuffs_" ++ @tagName(format) ++ "__decoder";
    const Decoder = @field(c, prefix);
    const sizeOf = @field(c, "sizeof__" ++ prefix);
    const initialize = @field(c, prefix ++ "__initialize");
    const transformIo = @field(c, prefix ++ "__transform_io");

    if (limit == 0) return error.Overflow;

    // Wuffs' translated decoder is opaque, so allocate its storage with Zig.
    // Request alignment explicitly since a byte allocation need not satisfy
    // the alignment of the underlying C struct.
    const decoder_buf = try alloc.alignedAlloc(u8, .@"16", sizeOf());
    defer alloc.free(decoder_buf);
    const decoder: ?*Decoder = @ptrCast(decoder_buf);
    {
        const status = initialize(
            decoder,
            sizeOf(),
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
        const status = transformIo(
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
