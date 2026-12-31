//! Benchmark BitmapAllocator allocation and probing.
//!
//! `sequential` mode models repeatedly allocating same sized chunks
//! without calling free.
//! `fragmented` mode models probing for space when there is exactly one
//! free chunk at the very end. This is useful for measuring probing speed.
//! `sustained` mode models a sequence of allocs and frees that keep the occupancy
//! for the bitmap allocator close to the desired occupancy range. This is more
//! realistic for a long lived bitmap.
const BitmapAllocator = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const bitmap = @import("../terminal/bitmap_allocator.zig");
const Benchmark = @import("Benchmark.zig");

const log = std.log.scoped(.@"bitmap-allocator-bench");

/// The chunk_sizes in use in terminal/page.zig are
/// 16 for GraphemeAlloc and 32 for StringAlloc.
/// The chunk_size can be fixed to 1 for benchmarking since
/// findFreeChunk uses the ratio n = byte_count / chunk_size.
const BitmapAlloc = bitmap.BitmapAllocator(1);

opts: Options,
buf: []align(BitmapAlloc.base_align.toByteUnits()) u8,
bitmap_alloc: BitmapAlloc,

operations: []Operation,
live_slots: [][]u8,

init_bitmap_alloc: BitmapAlloc,
init_bitmaps: []u64,
init_live: [][]u8,

pub const Options = struct {
    mode: Mode = .sustained,

    /// Allocation size in chunks. Maximum allocation size in sustained and noop modes.
    chunks: usize = 7,

    /// Number of u64 bitmap words.
    words: usize = 64,

    /// Number of operations per benchmark step in sustained and noop modes.
    ops: u32 = 8192,

    /// Number of times to run the benchmark. Per mode defaults.
    loops: ?u32 = null,

    /// Prng seed used for sustained and noop modes.
    seed: u64 = 789,

    /// Minimum occupancy percentage before forcing alloc.
    /// Starting occupancy in sustained and noop modes.
    @"min-occupancy": u8 = 70,

    /// Maximum occupancy percentage before forcing free.
    @"max-occupancy": u8 = 80,
};

pub const Mode = enum {
    /// Allocate fixed chunks sequentially until OOM.
    sequential,

    /// Fill the bitmap with blockers and leave exactly one allocation spot at the end.
    fragmented,

    /// Measure baseline setup costs for sustained mode.
    noop,

    /// Create a sequence of allocs and frees that hovers around the desired occupancy range.
    /// Allocs that would fail during sequence generation become frees instead.
    sustained,
};

pub const Operation = union(enum) {
    // Size to allocate.
    alloc: usize,
    // Index of live_slots to free.
    free: usize,
};

pub fn create(alloc: Allocator, opts: Options) !*BitmapAllocator {
    var mut_opts = opts;
    if (opts.loops == null) {
        switch (opts.mode) {
            .sequential => {
                mut_opts.loops = 1_000;
            },
            .fragmented => {
                mut_opts.loops = 200_000;
            },
            .noop, .sustained => {
                mut_opts.loops = 500;
            },
        }
    }
    if (opts.words == 0) {
        log.err("words must be > 0", .{});
        return error.InvalidWords;
    }
    if (opts.chunks == 0 or opts.chunks > opts.words * 64) {
        log.err("chunks must be in 1..{}", .{opts.words * 64});
        return error.InvalidChunks;
    }
    if (opts.@"max-occupancy" > 100) {
        log.err("max-occupancy must be in 0..100", .{});
        return error.InvalidOccupancy;
    }
    if (opts.@"min-occupancy" > 100) {
        log.err("min-occupancy must be in 0..100", .{});
        return error.InvalidOccupancy;
    }
    if (opts.@"max-occupancy" < opts.@"min-occupancy") {
        log.err("min-occupancy must be <= max-occupancy", .{});
        return error.InvalidOccupancy;
    }
    if (opts.mode == .fragmented) {
        if (opts.chunks < 2) {
            log.err("fragment mode requires chunks > 1", .{});
            return error.InvalidChunks;
        }
    }
    // Fragmented expects to be able to place a blocker every opts.chunks - 1 bits.
    // If placing that blocker is not possible or placing that blocker
    // would cause allocation to fail, we error.
    if (opts.mode == .fragmented) {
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

    var bitmap_alloc: BitmapAlloc = .init(.init(buf), layout);
    const bitmaps = bitmap_alloc.bitmap.ptr(buf);

    var operations: []Operation = &.{};
    var live_slots: [][]u8 = &.{};

    var init_bitmap_alloc = bitmap_alloc;
    var init_bitmaps: []u64 = &.{};
    var init_live: [][]u8 = &.{};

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
        .noop, .sustained => {
            // Randomly seed operations.
            var prng = std.Random.DefaultPrng.init(opts.seed);
            const rand = prng.random();

            var live: std.ArrayList([]u8) = .empty;
            defer live.deinit(alloc);
            var ops: std.ArrayList(Operation) = try .initCapacity(alloc, opts.ops);
            errdefer ops.deinit(alloc);

            var used: usize = 0;
            var max_live: usize = 0;

            const total_chunks = opts.words * 64;
            const min_occupied = opts.@"min-occupancy" * total_chunks / 100;
            const max_occupied = opts.@"max-occupancy" * total_chunks / 100;

            // Alloc until close to min-occupancy.
            prefill: while (used < min_occupied) {
                var size = rand.intRangeAtMost(usize, 1, opts.chunks);
                while (size > 0) {
                    if (bitmap_alloc.alloc(u8, buf, size)) |s| {
                        try live.append(alloc, s);
                        max_live = @max(max_live, live.items.len);
                        used += size;
                        continue :prefill;
                    } else |_| {
                        // Failed alloc, decrease size.
                        size -= 1;
                    }
                }
            }
            init_bitmap_alloc = bitmap_alloc;
            init_bitmaps = try alloc.dupe(u64, bitmaps[0..opts.words]);
            errdefer alloc.free(init_bitmaps);
            init_live = try alloc.dupe([]u8, live.items);
            errdefer alloc.free(init_live);

            // Create sequence of length ops.
            for (0..opts.ops) |_| {
                const want_alloc = live.items.len == 0 or used < min_occupied or
                    (used < max_occupied and rand.boolean());

                if (want_alloc) {
                    const size = rand.intRangeAtMost(usize, 1, opts.chunks);
                    if (bitmap_alloc.alloc(u8, buf, size)) |s| {
                        try live.append(alloc, s);
                        max_live = @max(max_live, live.items.len);
                        used += size;
                        ops.appendAssumeCapacity(.{ .alloc = size });
                        continue;
                    } else |_| {
                        // Failed alloc, fall through to free.
                    }
                }

                const idx = rand.uintLessThan(usize, live.items.len);
                const s = live.swapRemove(idx);
                bitmap_alloc.free(buf, s);
                used -= s.len;
                ops.appendAssumeCapacity(.{ .free = idx });
            }

            operations = try ops.toOwnedSlice(alloc);
            errdefer alloc.free(operations);

            live_slots = try alloc.alloc([]u8, max_live);
        },
    }

    ptr.* = .{
        .opts = mut_opts,
        .buf = buf,
        .bitmap_alloc = bitmap_alloc,
        .operations = operations,
        .live_slots = live_slots,
        .init_bitmap_alloc = init_bitmap_alloc,
        .init_bitmaps = init_bitmaps,
        .init_live = init_live,
    };
    return ptr;
}

pub fn destroy(self: *BitmapAllocator, alloc: Allocator) void {
    alloc.free(self.buf);
    alloc.free(self.live_slots);
    alloc.free(self.operations);
    alloc.free(self.init_bitmaps);
    alloc.free(self.init_live);
    alloc.destroy(self);
}

pub fn benchmark(self: *BitmapAllocator) Benchmark {
    return .init(self, .{
        .stepFn = switch (self.opts.mode) {
            .noop => stepNoop,
            .sequential => stepSequential,
            .fragmented => stepFragmented,
            .sustained => stepSustained,
        },
    });
}

// Calls alloc until OOM, so need to init each loop.
fn stepSequential(ptr: *anyopaque) Benchmark.Error!void {
    const self: *BitmapAllocator = @ptrCast(@alignCast(ptr));
    const layout = BitmapAlloc.layout(self.opts.words * 64);
    for (0..self.opts.loops.?) |_| {
        self.bitmap_alloc = .init(.init(self.buf), layout);
        while (self.bitmap_alloc.alloc(u8, self.buf, self.opts.chunks)) |s| {
            std.mem.doNotOptimizeAway(s);
        } else |_| {}
    }
}

// Calls alloc and then free. The alloc happens at the last possible bitmap.
fn stepFragmented(ptr: *anyopaque) Benchmark.Error!void {
    const self: *BitmapAllocator = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops.?) |_| {
        const s = self.bitmap_alloc.alloc(u8, self.buf, self.opts.chunks) catch
            return error.BenchmarkFailed;
        std.mem.doNotOptimizeAway(s);
        self.bitmap_alloc.free(self.buf, s);
    }
}

fn stepNoop(ptr: *anyopaque) Benchmark.Error!void {
    const self: *BitmapAllocator = @ptrCast(@alignCast(ptr));
    const bitmaps = self.bitmap_alloc.bitmap.ptr(self.buf);
    for (0..self.opts.loops.?) |_| {
        // Reset to valid initial state.
        @memcpy(bitmaps[0..self.opts.words], self.init_bitmaps);
        self.bitmap_alloc = self.init_bitmap_alloc;
        @memcpy(self.live_slots[0..self.init_live.len], self.init_live);
        std.mem.doNotOptimizeAway(bitmaps);
        std.mem.doNotOptimizeAway(&self.bitmap_alloc);
        std.mem.doNotOptimizeAway(self.live_slots.ptr);
        for (self.operations) |op| {
            std.mem.doNotOptimizeAway(op);
        }
    }
}

// Calls alloc and free in predefined sequence. This is done to have bitmap_alloc
// hover between min and max occupancy options.
fn stepSustained(ptr: *anyopaque) Benchmark.Error!void {
    const self: *BitmapAllocator = @ptrCast(@alignCast(ptr));
    const bitmaps = self.bitmap_alloc.bitmap.ptr(self.buf);
    for (0..self.opts.loops.?) |_| {
        // Reset to valid initial state.
        @memcpy(bitmaps[0..self.opts.words], self.init_bitmaps);
        self.bitmap_alloc = self.init_bitmap_alloc;
        @memcpy(self.live_slots[0..self.init_live.len], self.init_live);
        var live_len: usize = self.init_live.len;

        for (self.operations) |op| {
            switch (op) {
                .alloc => |size| {
                    const s = self.bitmap_alloc.alloc(u8, self.buf, size) catch
                        return error.BenchmarkFailed;
                    std.mem.doNotOptimizeAway(s);
                    self.live_slots[live_len] = s;
                    live_len += 1;
                },
                .free => |idx| {
                    live_len -= 1;
                    const s = self.live_slots[idx];
                    self.live_slots[idx] = self.live_slots[live_len];
                    self.bitmap_alloc.free(self.buf, s);
                },
            }
        }
    }
}

test BitmapAllocator {
    const alloc = std.testing.allocator;

    inline for (.{ Mode.noop, Mode.fragmented, Mode.sequential, Mode.sustained }) |mode| {
        const impl = try BitmapAllocator.create(alloc, .{
            .mode = mode,
            .chunks = 7,
            .words = 16,
            .loops = 3,
            .ops = 10,
            .@"max-occupancy" = 50,
            .@"min-occupancy" = 20,
        });
        defer impl.destroy(alloc);

        const bench = impl.benchmark();
        _ = try bench.run(.once);
    }
}
