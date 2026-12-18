//! Benchmark BitmapAllocator allocation and probing.
//!
//! The `sequential` mode models repeatedly allocating same sized chunks
//! without calling free.
//! The `fragmented` mode models probing for space when there is exactly one
//! free chunk at the very end. This is useful for measuring probing speed.
//! The `mixed` mode models a initial random state of the bitmap with at least
//! room for one chunk. Then allocates and frees up to a fixed sized chunk.
//! This is more realistic for a long lived bitmap.
const BitmapAllocator = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const bitmap = @import("../terminal/bitmap_allocator.zig");
const Benchmark = @import("Benchmark.zig");

const log = std.log.scoped(.@"bitmap-allocator-bench");

/// The chunk_size's in use in terminal/page.zig are
/// 16 for GraphemeAlloc and 32 for StringAlloc.
/// The chunk_size can be fixed to 1 for benchmarking since
/// findFreeChunk uses the ratio n = byte_count / chunk_size.
const BitmapAlloc = bitmap.BitmapAllocator(1);

opts: Options,
buf: []align(BitmapAlloc.base_align.toByteUnits()) u8,
bitmap_alloc: BitmapAlloc,

pub const Options = struct {
    mode: Mode = .fragmented,

    /// Allocation size in chunks. Maximum allocation size in mixed.
    chunks: usize = 7,

    /// Number of u64 bitmap words.
    words: usize = 64,

    /// Number of operations per benchmark step.
    loops: u16 = 10_000,

    /// Prng seed used for mixed mode.
    seed: u64 = 789,
};

pub const Mode = enum {
    /// Allocate sequentially fixed chunks until OOM.
    sequential,

    /// Fill the bitmap with blockers and leave exactly one allocation spot
    /// at the end.
    fragmented,

    /// Randomly fill the bitmap and leave at least one allocation spot
    /// at the end.
    mixed,
};

pub fn create(alloc: Allocator, opts: Options) !*BitmapAllocator {
    if (opts.words == 0) {
        log.err("words must be greater than 0", .{});
        return error.InvalidWords;
    }
    if (opts.chunks == 0 or opts.chunks > opts.words * 64) {
        log.err("chunks must be in 1..{}", .{opts.words * 64});
        return error.InvalidChunks;
    }
    if (opts.mode == .fragmented) {
        if (opts.chunks < 2) {
            log.err("fragment mode requires chunks greater than 1", .{});
            return error.InvalidChunks;
        }
    }
    // Fragmented expects to be able to place a blocker every opts.chunks - 1 bits.
    // If placing that blocker is not possible or placing that blocker
    // would cause allocation to fail, we error.
    if (opts.mode == .fragmented or opts.mode == .mixed) {
        const tail_words = @divCeil(opts.chunks, 64);
        if (opts.words <= tail_words) {
            log.err("insufficient words to fragment expected_at_least={} actual={}", .{ tail_words + 1, opts.words });
            return error.InvalidWords;
        }
    }

    const ptr = try alloc.create(BitmapAllocator);
    errdefer alloc.destroy(ptr);

    const layout = BitmapAlloc.layout(opts.words * 64);
    const buf = try alloc.alignedAlloc(u8, BitmapAlloc.base_align, layout.total_size);
    errdefer alloc.free(buf);

    const bitmap_alloc: BitmapAlloc = .init(.init(buf), layout);
    const bitmaps = bitmap_alloc.bitmap.ptr(buf);
    switch (opts.mode) {
        .sequential => {},
        .fragmented => {
            // Set blockers with opts.chunks - 1 gaps leaving only 1 spot to allocate.
            const blocker_limit = (opts.words - @divCeil(opts.chunks, 64)) * 64;
            var pos: usize = opts.chunks - 1;
            while (pos < blocker_limit) : (pos += opts.chunks) {
                bitmaps[pos / 64] |= @as(u64, 1) << @intCast(pos % 64);
            }
        },
        .mixed => {
            // Randomly set each bitmap leaving at least 1 spot to allocate at the back.
            var prng = std.Random.DefaultPrng.init(opts.seed);
            const rand = prng.random();
            const random_limit = opts.words - @divCeil(opts.chunks, 64);
            for (bitmaps[0..random_limit]) |*w| {
                w.* = rand.int(u64);
            }
        },
    }

    ptr.* = .{
        .opts = opts,
        .buf = buf,
        .bitmap_alloc = bitmap_alloc,
    };
    return ptr;
}

pub fn destroy(self: *BitmapAllocator, alloc: Allocator) void {
    alloc.free(self.buf);
    alloc.destroy(self);
}

pub fn benchmark(self: *BitmapAllocator) Benchmark {
    return .init(self, .{
        .stepFn = switch (self.opts.mode) {
            .sequential => stepSequential,
            .fragmented => stepFragmented,
            .mixed => stepMixed,
        },
    });
}

// Calls alloc until OOM, so need to init each loop.
fn stepSequential(ptr: *anyopaque) Benchmark.Error!void {
    const self: *BitmapAllocator = @ptrCast(@alignCast(ptr));
    const layout = BitmapAlloc.layout(self.opts.words * 64);
    for (0..self.opts.loops) |_| {
        self.bitmap_alloc = .init(.init(self.buf), layout);
        while (self.bitmap_alloc.alloc(u8, self.buf, self.opts.chunks)) |s| {
            std.mem.doNotOptimizeAway(s);
        } else |_| {}
    }
}

// Calls alloc and then free. The alloc happens at the last possible bitmap.
fn stepFragmented(ptr: *anyopaque) Benchmark.Error!void {
    const self: *BitmapAllocator = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        const s = self.bitmap_alloc.alloc(u8, self.buf, self.opts.chunks) catch
            return error.BenchmarkFailed;
        std.mem.doNotOptimizeAway(s);
        self.bitmap_alloc.free(self.buf, s);
    }
}

// Calls alloc and then free. The alloc will succeed at the last possible bitmap,
// but by randomness may happen earlier instead.
fn stepMixed(ptr: *anyopaque) Benchmark.Error!void {
    const self: *BitmapAllocator = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        for (1..self.opts.chunks + 1) |n| {
            const s = self.bitmap_alloc.alloc(u8, self.buf, n) catch
                return error.BenchmarkFailed;
            std.mem.doNotOptimizeAway(s);
            self.bitmap_alloc.free(self.buf, s);
        }
    }
}

test BitmapAllocator {
    const alloc = std.testing.allocator;

    inline for (.{ Mode.fragmented, Mode.sequential, Mode.mixed }) |mode| {
        const impl = try BitmapAllocator.create(alloc, .{
            .mode = mode,
            .chunks = 7,
            .words = 8,
            .loops = 4,
        });
        defer impl.destroy(alloc);

        const bench = impl.benchmark();
        _ = try bench.run(.once);
    }
}
