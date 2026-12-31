const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("terminal_options");
const lib = @import("../lib/main.zig");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const assert = @import("../quirks.zig").inlineAssert;
const testing = std.testing;
const posix = std.posix;
const windows = @import("../os/windows.zig");
const fastmem = @import("../fastmem.zig");
const color = @import("color.zig");
const hyperlink = @import("hyperlink.zig");
const kitty = @import("kitty.zig");
const stylepkg = @import("style.zig");
const Style = stylepkg.Style;
const StyleId = stylepkg.Id;
const StyleSet = stylepkg.Set;
const size = @import("size.zig");
const getOffset = size.getOffset;
const Offset = size.Offset;
const OffsetBuf = size.OffsetBuf;
const BitmapAllocator = @import("bitmap_allocator.zig").BitmapAllocator;
const hash_map = @import("hash_map.zig");
const AutoOffsetHashMap = hash_map.AutoOffsetHashMap;
const alignForward = std.mem.alignForward;

const log = std.log.scoped(.page);

/// Page-aligned allocator used for terminal page backing memory. Pages
/// require page-aligned, zeroed memory obtained directly from the OS
/// (not the Zig allocator) because the allocation fast-path is
/// performance-critical and the OS guarantees zeroed pages.
const PageAlloc = switch (builtin.target.os.tag) {
    .windows => AllocWindows,
    else => AllocPosix,
};

/// Allocate page-aligned, zeroed backing memory using mmap with
/// MAP_PRIVATE | MAP_ANONYMOUS which guarantees zeroed pages.
const AllocPosix = struct {
    pub fn alloc(n: usize) ![]align(std.heap.page_size_min) u8 {
        return try posix.mmap(
            null,
            n,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
    }

    pub fn free(mem: []align(std.heap.page_size_min) u8) void {
        posix.munmap(mem);
    }
};

/// Allocate page-aligned, zeroed backing memory using VirtualAlloc with
/// MEM_COMMIT | MEM_RESERVE which guarantees zeroed pages.
const AllocWindows = struct {
    pub fn alloc(n: usize) error{OutOfMemory}![]align(std.heap.page_size_min) u8 {
        const addr = windows.exp.kernel32.VirtualAlloc(
            null,
            n,
            windows.MEM_COMMIT | windows.MEM_RESERVE,
            windows.PAGE_READWRITE,
        ) orelse return error.OutOfMemory;

        return @as(
            [*]align(std.heap.page_size_min) u8,
            @ptrCast(@alignCast(addr)),
        )[0..n];
    }

    pub fn free(mem: []align(std.heap.page_size_min) u8) void {
        _ = windows.exp.kernel32.VirtualFree(
            @ptrCast(@alignCast(mem.ptr)),
            0,
            windows.MEM_RELEASE,
        );
    }
};

/// The allocator to use for multi-codepoint grapheme data. We use
/// a chunk size of 4 codepoints. It'd be best to set this empirically
/// but it is currently set based on vibes. My thinking around 4 codepoints
/// is that most skin-tone emoji are <= 4 codepoints, letter combiners
/// are usually <= 4 codepoints, and 4 codepoints is a nice power of two
/// for alignment.
const grapheme_chunk_len = 4;
const grapheme_chunk = grapheme_chunk_len * @sizeOf(u21);
pub const grapheme_max_len = 64;
const GraphemeAlloc = BitmapAllocator(grapheme_chunk);
const grapheme_count_default = GraphemeAlloc.bitmap_bit_size;
pub const grapheme_bytes_default = grapheme_count_default * grapheme_chunk;
const GraphemeMap = AutoOffsetHashMap(
    Offset(Cell),
    Offset(u21).Slice,
    hash_map.default_max_load_percentage,
);

/// The allocator used for shared utf8-encoded strings within a page.
/// Note the chunk size below is the minimum size of a single allocation
/// and requires a single bit of metadata in our bitmap allocator. Therefore
/// it should be tuned carefully (too small and we waste metadata, too large
/// and we have fragmentation). We can probably use a better allocation
/// strategy in the future.
///
/// At the time of writing this, the strings table is only used for OSC8
/// IDs and URIs. IDs are usually short and URIs are usually longer. I chose
/// 32 bytes as a compromise between these two since it represents single
/// domain links quite well and is not too wasteful for short IDs. We can
/// continue to tune this as we see how it's used.
const string_chunk_len = 32;
const string_chunk = string_chunk_len * @sizeOf(u8);
const StringAlloc = BitmapAllocator(string_chunk);
const string_count_default = StringAlloc.bitmap_bit_size;
pub const string_bytes_default = string_count_default * string_chunk;

/// Default number of unique hyperlinks we support.
const hyperlink_count_default = 4;
const hyperlink_bytes_default = hyperlink_count_default * @sizeOf(hyperlink.Set.Item);

/// The number of linked cells per unique hyperlink that the default
/// capacity assumes. The hyperlink map is sized from
/// `Capacity.hyperlink_cells` on its own, so this only derives the
/// default below and converts the single hyperlink capacity hint in
/// snapshots, which predates `hyperlink_cells`, to and from both fields.
pub const hyperlink_cell_multiplier = 16;

/// Default number of cells with a hyperlink we support.
const hyperlink_cells_default = hyperlink_count_default * hyperlink_cell_multiplier;

/// The alignment of the start of a page's cell array. Align it to a cache
/// line so that row cells always start on a cache line. This avoids
/// a scenario where cells in every row always start mid-cache line and
/// straddle an extra.
const cells_align: usize = @max(
    @alignOf(Cell),
    @min(
        std.atomic.cache_line,
        // Cap it at page size for freestanding targets.
        std.heap.page_size_min,
    ),
);

/// A page represents a specific section of terminal screen. The primary
/// idea of a page is that it is a fully self-contained unit that can be
/// serialized, copied, etc. as a convenient way to represent a section
/// of the screen.
///
/// This property is useful for renderers which want to copy just the pages
/// for the visible portion of the screen, or for infinite scrollback where
/// we may want to serialize and store pages that are sufficiently far
/// away from the current viewport.
///
/// Pages are always backed by a single contiguous block of memory that is
/// aligned on a page boundary. This makes it easy and fast to copy pages
/// around. Within the contiguous block of memory, the contents of a page are
/// thoughtfully laid out to optimize primarily for terminal IO (VT streams)
/// and to minimize memory usage.
pub const Page = struct {
    comptime {
        // The alignment of our members. We want to ensure that the page
        // alignment is always divisible by this.
        assert(std.heap.page_size_min % @max(
            @alignOf(Row),
            cells_align,
            MetaLayout.alignment,
        ) == 0);
    }

    /// The backing memory for the page. A page is always made up of a
    /// a single contiguous block of memory that is aligned on a page
    /// boundary and is a multiple of the system page size.
    memory: []align(std.heap.page_size_min) u8,

    /// The array of rows in the page. The rows are always in row order
    /// (i.e. index 0 is the top row, index 1 is the row below that, etc.)
    rows: Offset(Row),

    /// The array of cells in the page. The cells are NOT in row order,
    /// but they are in column order. To determine the mapping of cells
    /// to row, you must use the `rows` field. From the pointer to the
    /// first column, all cells in that row are laid out in column order.
    cells: Offset(Cell),

    /// Set to true when an operation is performed that dirties all rows in
    /// the page. See `Row.dirty` for more information on dirty tracking.
    ///
    /// NOTE: A value of false does NOT indicate that
    ///       the page has no dirty rows in it, only
    ///       that no full-page-dirtying operations
    ///       have occurred since it was last cleared.
    dirty: bool,

    /// The string allocator for this page used for shared utf-8 encoded
    /// strings. Liveness of strings and memory management is deferred to
    /// the individual use case.
    string_alloc: StringAlloc,

    /// The multi-codepoint grapheme data for this page. This is where
    /// any cell that has more than one codepoint will be stored. This is
    /// relatively rare (typically only emoji) so this defaults to a very small
    /// size and we force page realloc when it grows.
    grapheme_alloc: GraphemeAlloc,

    /// The mapping of cell to grapheme data. The exact mapping is the
    /// cell offset to the grapheme data offset. Therefore, whenever a
    /// cell is moved (i.e. `erase`) then the grapheme data must be updated.
    /// Grapheme data is relatively rare so this is considered a slow
    /// path.
    grapheme_map: GraphemeMap,

    /// The available set of styles in use on this page.
    styles: StyleSet,

    /// The structures used for tracking hyperlinks within the page.
    /// The map maps cell offsets to hyperlink IDs and the IDs are in
    /// the ref counted set. The strings within the hyperlink structures
    /// are allocated in the string allocator.
    hyperlink_map: hyperlink.Map,
    hyperlink_set: hyperlink.Set,

    /// The current dimensions of the page. The capacity may be larger
    /// than this. This allows us to allocate a larger page than necessary
    /// and also to resize a page smaller without reallocating.
    size: Size,

    /// The capacity of this page. This is the full size of the backing
    /// memory and is fixed at page creation time.
    capacity: Capacity,

    /// If this is true then verifyIntegrity will do nothing. This is
    /// only present with runtime safety enabled.
    pause_integrity_checks: if (build_options.slow_runtime_safety) usize else void =
        if (build_options.slow_runtime_safety) 0 else {},

    /// Initialize a new page, allocating the required backing memory.
    /// The size of the initialized page defaults to the full capacity.
    ///
    /// The backing memory is always allocated using mmap directly.
    /// You cannot use custom allocators with this structure because
    /// it is critical to performance that we use mmap.
    pub inline fn init(cap: Capacity) !Page {
        const l = layout(cap);

        // We allocate page-aligned zeroed memory directly to avoid Zig
        // allocator overhead (small but meaningful for this path). Both
        // mmap (POSIX) and VirtualAlloc (Windows) guarantee zeroed pages,
        // which is a critical property for us.
        assert(l.total_size % std.heap.page_size_min == 0);
        const backing = try PageAlloc.alloc(l.total_size);
        errdefer PageAlloc.free(backing);

        const buf = OffsetBuf.init(backing);
        return initBuf(buf, l);
    }

    /// Initialize a new page using the given backing memory.
    /// It is up to the caller to not call deinit on these pages.
    ///
    /// The backing memory must be zero-filled. A page treats zero as the
    /// empty state everywhere: cells are blank when zero, and every
    /// metadata member initializes from zeroed memory without writing
    /// anything. Only the row headers are written, so the OS pages behind
    /// everything else stay untouched until first use.
    pub inline fn initBuf(buf: OffsetBuf, l: Layout) Page {
        const cap = l.capacity;

        // A page must always have at least one row.
        assert(cap.rows > 0);

        const rows = buf.member(Row, l.rows_start);
        const cells = buf.member(Cell, l.cells_start);

        // We need to go through and initialize all the rows so that
        // they point to a valid offset into the cells, since the rows
        // zero-initialized aren't valid.
        const cells_len = @as(usize, cap.cols) * @as(usize, cap.rows);
        const cells_ptr = cells.ptr(buf)[0..cells_len];
        for (rows.ptr(buf)[0..cap.rows], 0..) |*row, y| {
            const start = y * cap.cols;
            row.* = .{
                .cells = getOffset(Cell, buf, &cells_ptr[start]),
            };
        }

        return .{
            .memory = @alignCast(buf.start()[0..l.total_size]),
            .rows = rows,
            .cells = cells,
            .styles = StyleSet.initAssumeZeroed(
                buf.add(l.styles_start),
                l.styles_layout,
                .{},
            ),
            .string_alloc = .initAssumeZeroed(
                buf.add(l.string_alloc_start),
                l.string_alloc_layout,
            ),
            .grapheme_alloc = .initAssumeZeroed(
                buf.add(l.grapheme_alloc_start),
                l.grapheme_alloc_layout,
            ),
            .grapheme_map = .initAssumeZeroed(
                buf.add(l.grapheme_map_start),
                l.grapheme_map_layout,
            ),
            .hyperlink_map = .initAssumeZeroed(
                buf.add(l.hyperlink_map_start),
                l.hyperlink_map_layout,
            ),
            .hyperlink_set = .initAssumeZeroed(
                buf.add(l.hyperlink_set_start),
                l.hyperlink_set_layout,
                .{},
            ),
            .size = .{ .cols = cap.cols, .rows = cap.rows },
            .capacity = cap,
            .dirty = false,
        };
    }

    /// Deinitialize the page, freeing any backing memory. Do NOT call
    /// this if you allocated the backing memory yourself (i.e. you used
    /// initBuf).
    pub inline fn deinit(self: *Page) void {
        PageAlloc.free(self.memory);
        self.* = undefined;
    }

    /// Reinitialize the page with the same capacity.
    pub inline fn reinit(self: *Page) void {
        self.zeroMemory();
        self.* = initBuf(.init(self.memory), layout(self.capacity));
    }

    /// Zero the backing memory for reuse. The page must be reinitialized
    /// with `initBuf` before it is used again. This skips cells that are
    /// already known to be zero (see `Row.extent`).
    ///
    /// Cells outside `size` must be zeroed when removed (see `resetRow`),
    /// since growing the page can expose them again without clearing them.
    pub fn zeroMemory(self: *Page) void {
        const rows = self.rows.ptr(self.memory)[0..self.size.rows];
        const cells_len = @as(usize, self.capacity.rows) * self.capacity.cols;

        // Zeroing row by row only pays off when most of the grid is still
        // zero. For a page that is a quarter full or more, one memset over
        // all of the memory is faster.
        const dense = cells_len / 4;
        var written: usize = 0;
        for (rows) |row| {
            written += row.extent;
            if (written >= dense) {
                @memset(@as([]u64, @ptrCast(self.memory)), 0);
                return;
            }
        }

        for (rows) |*row| {
            Cell.zeroAll(self.getContentCells(row));
        }

        // The row headers, then the metadata after the grid (see `layout`).
        const all_rows = self.rows.ptr(self.memory)[0..self.capacity.rows];
        @memset(std.mem.sliceAsBytes(all_rows), 0);
        @memset(self.memory[self.cells.offset + cells_len * @sizeOf(Cell) ..], 0);
    }

    pub const IntegrityError = error{
        ZeroRowCount,
        ZeroColCount,
        UnmarkedGraphemeRow,
        MissingGraphemeData,
        InvalidGraphemeCount,
        UnmarkedGraphemeCell,
        MissingStyle,
        UnmarkedStyleRow,
        MismatchedStyleRef,
        InvalidStyleCount,
        MissingHyperlinkData,
        MismatchedHyperlinkRef,
        UnmarkedHyperlinkCell,
        UnmarkedHyperlinkRow,
        InvalidSpacerTailLocation,
        InvalidSpacerHeadLocation,
        UnwrappedSpacerHead,
        BlankRowHasManagedMemory,
        ExtentBeyondCols,
        ContentBeyondExtent,
    };

    /// Temporarily pause integrity checks. This is useful when you are
    /// doing a lot of operations that would trigger integrity check
    /// violations but you know the page will end up in a consistent state.
    pub inline fn pauseIntegrityChecks(self: *Page, v: bool) void {
        if (build_options.slow_runtime_safety) {
            if (v) {
                self.pause_integrity_checks += 1;
            } else {
                self.pause_integrity_checks -= 1;
            }
        }
    }

    /// A helper that can be used to assert the integrity of the page when
    /// runtime safety is enabled. This is a no-op when runtime safety is
    /// disabled or the target is freestanding. This uses the libc allocator.
    pub inline fn assertIntegrity(self: *const Page) void {
        if (comptime build_options.slow_runtime_safety and builtin.target.os.tag != .freestanding) {
            var debug_allocator: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
            defer _ = debug_allocator.deinit();
            const alloc = debug_allocator.allocator();
            self.verifyIntegrity(alloc) catch |err| {
                log.err("page integrity violation, crashing. err={}", .{err});
                @panic("page integrity violation");
            };
        }
    }

    /// Verifies the integrity of the page data. This is not fast,
    /// but it is useful for assertions, deserialization, etc. The
    /// allocator is only used for temporary allocations -- all memory
    /// is freed before this function returns.
    ///
    /// Integrity errors are also logged as warnings.
    pub fn verifyIntegrity(self: *const Page, alloc_gpa: Allocator) !void {
        // Some things that seem like we should check but do not:
        //
        // - We do not check that the style ref count is exact, only that
        //   it is at least what we see. We do this because some fast paths
        //   trim rows without clearing data.
        // - We do not check that styles seen is exactly the same as the
        //   styles count in the page for the same reason as above.
        // - We only check that we saw less graphemes than the total memory
        //   used for the same reason as styles above.
        //

        // We don't run integrity checks on Valgrind because its soooooo slow,
        // Valgrind is our integrity checker, and we run these during unit
        // tests (non-Valgrind) anyways so we're verifying anyways.
        if (std.valgrind.runningOnValgrind() > 0) return;

        if (build_options.slow_runtime_safety) {
            if (self.pause_integrity_checks > 0) return;
        }

        if (self.size.rows == 0) {
            log.warn("page integrity violation zero row count", .{});
            return IntegrityError.ZeroRowCount;
        }
        if (self.size.cols == 0) {
            log.warn("page integrity violation zero col count", .{});
            return IntegrityError.ZeroColCount;
        }

        var arena = ArenaAllocator.init(alloc_gpa);
        defer arena.deinit();
        const alloc = arena.allocator();

        var graphemes_seen: usize = 0;
        var styles_seen = std.AutoHashMap(StyleId, usize).init(alloc);
        defer styles_seen.deinit();
        var hyperlinks_seen = std.AutoHashMap(hyperlink.Id, usize).init(alloc);
        defer hyperlinks_seen.deinit();

        const grapheme_count = self.graphemeCount();

        const rows = self.rows.ptr(self.memory)[0..self.size.rows];
        for (rows, 0..) |*row, y| {
            const graphemes_start = graphemes_seen;
            const cells = row.cells.ptr(self.memory)[0..self.size.cols];

            // A blank row must not use any managed memory, and no row may
            // have content at or right of its extent. See Row.extent.
            if (row.isBlank() and row.managedMemory()) {
                log.warn(
                    "page integrity violation y={} blank row has managed memory",
                    .{y},
                );
                return IntegrityError.BlankRowHasManagedMemory;
            }
            if (row.extent > cells.len) {
                log.warn(
                    "page integrity violation y={} extent={} beyond cols",
                    .{ y, row.extent },
                );
                return IntegrityError.ExtentBeyondCols;
            }
            for (cells[row.extent..], row.extent..) |*cell, x| {
                if (!cell.isZero()) {
                    log.warn(
                        "page integrity violation y={} x={} content beyond row extent={}",
                        .{ y, x, row.extent },
                    );
                    return IntegrityError.ContentBeyondExtent;
                }
            }

            for (cells, 0..) |*cell, x| {
                if (cell.hasGrapheme()) {
                    // If a cell has grapheme data, it must be present in
                    // the grapheme map.
                    _ = self.lookupGrapheme(cell) orelse {
                        log.warn(
                            "page integrity violation y={} x={} grapheme data missing",
                            .{ y, x },
                        );
                        return IntegrityError.MissingGraphemeData;
                    };

                    graphemes_seen += 1;
                } else if (grapheme_count > 0) {
                    // It should not have grapheme data if it isn't marked.
                    // The grapheme_count check above is just an optimization
                    // to speed up integrity checks.
                    if (self.lookupGrapheme(cell) != null) {
                        log.warn(
                            "page integrity violation y={} x={} cell not marked as grapheme",
                            .{ y, x },
                        );
                        return IntegrityError.UnmarkedGraphemeCell;
                    }
                }

                if (cell.style_id != stylepkg.default_id) {
                    // If a cell has a style, it must be present in the styles
                    // set. Accessing it with `get` asserts that.
                    _ = self.styles.get(
                        self.memory,
                        cell.style_id,
                    );

                    if (!row.styled) {
                        log.warn(
                            "page integrity violation y={} x={} row not marked as styled",
                            .{ y, x },
                        );
                        return IntegrityError.UnmarkedStyleRow;
                    }

                    const gop = try styles_seen.getOrPut(cell.style_id);
                    if (!gop.found_existing) gop.value_ptr.* = 0;
                    gop.value_ptr.* += 1;
                }

                if (cell.hyperlink) {
                    const id = self.lookupHyperlink(cell) orelse {
                        log.warn(
                            "page integrity violation y={} x={} hyperlink data missing",
                            .{ y, x },
                        );
                        return IntegrityError.MissingHyperlinkData;
                    };

                    if (!row.hyperlink) {
                        log.warn(
                            "page integrity violation y={} x={} row not marked as hyperlink",
                            .{ y, x },
                        );
                        return IntegrityError.UnmarkedHyperlinkRow;
                    }

                    const gop = try hyperlinks_seen.getOrPut(id);
                    if (!gop.found_existing) gop.value_ptr.* = 0;
                    gop.value_ptr.* += 1;

                    // Hyperlink ID should be valid. This just straight crashes
                    // if this fails due to assertions.
                    _ = self.hyperlink_set.get(self.memory, id);
                } else {
                    // It should not have hyperlink data if it isn't marked
                    if (self.lookupHyperlink(cell) != null) {
                        log.warn(
                            "page integrity violation y={} x={} cell not marked as hyperlink",
                            .{ y, x },
                        );
                        return IntegrityError.UnmarkedHyperlinkCell;
                    }
                }

                switch (cell.wide) {
                    .narrow => {},
                    .wide => {},

                    .spacer_tail => {
                        // Spacer tails can't be at the start because they follow
                        // a wide char.
                        if (x == 0) {
                            log.warn(
                                "page integrity violation y={} x={} spacer tail at start",
                                .{ y, x },
                            );
                            return IntegrityError.InvalidSpacerTailLocation;
                        }

                        // Spacer tails must follow a wide char
                        const prev = cells[x - 1];
                        if (prev.wide != .wide) {
                            log.warn(
                                "page integrity violation y={} x={} spacer tail not following wide",
                                .{ y, x },
                            );
                            return IntegrityError.InvalidSpacerTailLocation;
                        }
                    },

                    .spacer_head => {
                        // Spacer heads must be at the end
                        if (x != self.size.cols - 1) {
                            log.warn(
                                "page integrity violation y={} x={} spacer head not at end",
                                .{ y, x },
                            );
                            return IntegrityError.InvalidSpacerHeadLocation;
                        }

                        // The row must be wrapped
                        if (!row.wrap) {
                            log.warn(
                                "page integrity violation y={} spacer head not wrapped",
                                .{y},
                            );
                            return IntegrityError.UnwrappedSpacerHead;
                        }
                    },
                }
            }

            // Check row grapheme data
            if (graphemes_seen > graphemes_start) {
                // If a cell in a row has grapheme data, the row must
                // be marked as having grapheme data.
                if (!row.grapheme) {
                    log.warn(
                        "page integrity violation y={} grapheme data but row not marked",
                        .{y},
                    );
                    return IntegrityError.UnmarkedGraphemeRow;
                }
            }
        }

        // Our graphemes seen should exactly match the grapheme count
        if (graphemes_seen > self.graphemeCount()) {
            log.warn(
                "page integrity violation grapheme count mismatch expected={} actual={}",
                .{ graphemes_seen, self.graphemeCount() },
            );
            return IntegrityError.InvalidGraphemeCount;
        }

        // Verify all our styles have the correct ref count.
        {
            var it = styles_seen.iterator();
            while (it.next()) |entry| {
                const ref_count = self.styles.refCount(self.memory, entry.key_ptr.*);
                if (ref_count < entry.value_ptr.*) {
                    log.warn(
                        "page integrity violation style ref count mismatch id={} expected={} actual={}",
                        .{ entry.key_ptr.*, entry.value_ptr.*, ref_count },
                    );
                    return IntegrityError.MismatchedStyleRef;
                }
            }
        }

        // Verify all our hyperlinks have the correct ref count.
        {
            var it = hyperlinks_seen.iterator();
            while (it.next()) |entry| {
                const ref_count = self.hyperlink_set.refCount(self.memory, entry.key_ptr.*);
                if (ref_count < entry.value_ptr.*) {
                    log.warn(
                        "page integrity violation hyperlink ref count mismatch id={} expected={} actual={}",
                        .{ entry.key_ptr.*, entry.value_ptr.*, ref_count },
                    );
                    return IntegrityError.MismatchedHyperlinkRef;
                }
            }
        }

        // Verify there are no zombie styles, that is, styles in the
        // set with ref counts > 0, which are not present in the page.
        {
            const styles_table = self.styles.table.ptr(self.memory)[0..self.styles.layout.table_cap];
            const styles_items = self.styles.items.ptr(self.memory)[0..self.styles.layout.cap];

            var zombies: usize = 0;

            for (styles_table) |id| {
                if (id == 0) continue;
                const item = styles_items[id];
                if (item.meta.ref == 0) continue;

                const expected = styles_seen.get(id) orelse 0;
                if (expected > 0) continue;

                if (item.meta.ref > expected) {
                    zombies += 1;
                }
            }

            // NOTE: This is currently disabled because @qwerasd says that
            // certain fast paths can cause this but its okay.
            // Just 1 zombie style might be the cursor style, so ignore it.
            // if (zombies > 1) {
            //     log.warn(
            //         "page integrity violation zombie styles count={}",
            //         .{zombies},
            //     );
            //     return IntegrityError.ZombieStyles;
            // }
        }
    }

    /// Clone the contents of this page. This will allocate new memory
    /// using the page allocator. If you want to manage memory manually,
    /// use cloneBuf.
    pub inline fn clone(self: *const Page) !Page {
        const backing = try PageAlloc.alloc(self.memory.len);
        errdefer PageAlloc.free(backing);
        return self.cloneBuf(backing);
    }

    /// Clone the entire contents of this page.
    ///
    /// The buffer must be at least the size of self.memory.
    pub inline fn cloneBuf(self: *const Page, buf: []align(std.heap.page_size_min) u8) Page {
        assert(buf.len >= self.memory.len);

        // The entire concept behind a page is that everything is stored
        // as offsets so we can do a simple linear copy of the backing
        // memory and copy all the offsets and everything will work.
        var result = self.*;
        result.memory = buf[0..self.memory.len];

        // This is a memcpy. We may want to investigate if there are
        // faster ways to do this (i.e. copy-on-write tricks) but I suspect
        // they'll be slower. I haven't experimented though.
        // std.log.warn("copy bytes={}", .{self.memory.len});
        fastmem.copy(u8, result.memory, self.memory);

        return result;
    }

    pub const StyleSetError = error{
        StyleSetOutOfMemory,
        StyleSetNeedsRehash,
    };

    pub const HyperlinkError = error{
        StringAllocOutOfMemory,
        HyperlinkSetOutOfMemory,
        HyperlinkSetNeedsRehash,
        HyperlinkMapOutOfMemory,
    };

    pub const GraphemeError = error{
        GraphemeMapOutOfMemory,
        GraphemeAllocOutOfMemory,
    };

    pub const CloneFromError =
        StyleSetError ||
        HyperlinkError ||
        GraphemeError;

    /// Compute the exact capacity required to store a range of rows from
    /// this page.
    ///
    /// The returned capacity will have the same number of columns as this
    /// page and the number of rows equal to the range given. The returned
    /// capacity is by definition strictly less than or equal to this
    /// page's capacity, so the layout is guaranteed to succeed.
    ///
    /// Preconditions:
    /// - Range must be at least 1 row
    /// - Start and end must be valid for this page
    pub fn exactRowCapacity(
        self: *const Page,
        y_start: usize,
        y_end: usize,
    ) Capacity {
        assert(y_start < y_end);
        assert(y_end <= self.size.rows);

        // Track unique IDs using a bitset. Both style IDs and hyperlink IDs
        // are CellCountInt (u16), so we reuse this set for both to save
        // stack memory (~8KB instead of ~16KB).
        const CellCountSet = std.bit_set.Static(std.math.maxInt(size.CellCountInt) + 1);
        comptime assert(size.StyleCountInt == size.CellCountInt);
        comptime assert(size.HyperlinkCountInt == size.CellCountInt);

        // Accumulators
        var id_set: CellCountSet = .empty;
        var grapheme_bytes: usize = 0;
        var string_bytes: usize = 0;

        // First pass: count styles and grapheme bytes
        const rows = self.rows.ptr(self.memory)[y_start..y_end];
        for (rows) |*row| {
            const cells = row.cells.ptr(self.memory)[0..self.size.cols];
            for (cells) |*cell| {
                if (cell.style_id != stylepkg.default_id) {
                    id_set.set(cell.style_id);
                }

                if (cell.hasGrapheme()) {
                    if (self.lookupGrapheme(cell)) |cps| {
                        grapheme_bytes += GraphemeAlloc.bytesRequired(u21, cps.len);
                    }
                }
            }
        }
        const styles_cap = StyleSet.capacityForCount(id_set.count());

        // Second pass: count hyperlinks and string bytes
        // We count both unique hyperlinks (for hyperlink_set) and total
        // hyperlink cells (for hyperlink_map capacity).
        id_set = .empty;
        var hyperlink_cells: usize = 0;
        for (rows) |*row| {
            const cells = row.cells.ptr(self.memory)[0..self.size.cols];
            for (cells) |*cell| {
                if (cell.hyperlink) {
                    hyperlink_cells += 1;
                    if (self.lookupHyperlink(cell)) |id| {
                        // Only count each unique hyperlink once for set sizing
                        if (!id_set.isSet(id)) {
                            id_set.set(id);

                            // Get the hyperlink entry to compute string bytes
                            const entry = self.hyperlink_set.get(self.memory, id);
                            string_bytes += StringAlloc.bytesRequired(u8, entry.uri.len);

                            switch (entry.id) {
                                .implicit => {},
                                .explicit => |slice| {
                                    string_bytes += StringAlloc.bytesRequired(u8, slice.len);
                                },
                            }
                        }
                    }
                }
            }
        }

        const hyperlink_bytes = hyperlinkBytesForCount(id_set.count());

        // All the intCasts below are safe because we should have a
        // capacity strictly less than or equal to this page's capacity.
        //
        // The one exception is the linked cell count: the hyperlink map
        // rounds `hyperlink_cells` up (load factor, then a power of
        // two), so a page can hold more linked cells than its field
        // says. This clamps to the field's range; the rounding gives
        // the resulting map room for the count that was clamped away.
        return .{
            .cols = self.size.cols,
            .rows = @intCast(y_end - y_start),
            .styles = @intCast(styles_cap),
            .grapheme_bytes = @intCast(grapheme_bytes),
            .hyperlink_bytes = @intCast(hyperlink_bytes),
            .hyperlink_cells = @intCast(@min(
                hyperlink_cells,
                std.math.maxInt(size.HyperlinkCountInt),
            )),
            .string_bytes = @intCast(string_bytes),
        };
    }

    /// Return the smallest `Capacity.hyperlink_bytes` whose hyperlink
    /// set can store `unique` distinct hyperlinks.
    ///
    /// For large counts the result can exceed the range of
    /// `size.HyperlinkCountInt`. Callers must clamp it or check that it
    /// fits before casting it.
    pub fn hyperlinkBytesForCount(unique: usize) usize {
        return hyperlink.Set.capacityForCount(unique) * @sizeOf(hyperlink.Set.Item);
    }

    /// Clone the contents of another page into this page. The capacities
    /// can be different, but the size of the other page must fit into
    /// this page.
    ///
    /// The y_start and y_end parameters allow you to clone only a portion
    /// of the other page. This is useful for splitting a page into two
    /// or more pages.
    ///
    /// The column count of this page will always be the same as this page.
    /// If the other page has more columns, the extra columns will be
    /// truncated. If the other page has fewer columns, the extra columns
    /// will be zeroed.
    pub inline fn cloneFrom(
        self: *Page,
        other: *const Page,
        y_start: usize,
        y_end: usize,
    ) CloneFromError!void {
        assert(y_start <= y_end);
        assert(y_end <= other.size.rows);
        assert(y_end - y_start <= self.size.rows);

        const other_rows = other.rows.ptr(other.memory)[y_start..y_end];
        const rows = self.rows.ptr(self.memory)[0 .. y_end - y_start];
        {
            // In Debug builds, cloneRowFrom checks the whole page after
            // every row, so cloning a full page would check it thousands
            // of times. Pause the checks and check once below instead.
            self.pauseIntegrityChecks(true);
            defer self.pauseIntegrityChecks(false);
            for (rows, other_rows) |*dst_row, *src_row| {
                try self.cloneRowFrom(other, dst_row, src_row);
            }
        }

        // We should remain consistent
        self.assertIntegrity();
    }

    /// Clone a single row from another page into this page.
    pub inline fn cloneRowFrom(
        self: *Page,
        other: *const Page,
        dst_row: *Row,
        src_row: *const Row,
    ) CloneFromError!void {
        try self.clonePartialRowFrom(
            other,
            dst_row,
            src_row,
            0,
            self.size.cols,
        );
    }

    /// Clone a single row from another page into this page, supporting
    /// partial copy. cloneRowFrom calls this.
    pub fn clonePartialRowFrom(
        self: *Page,
        other: *const Page,
        dst_row: *Row,
        src_row: *const Row,
        x_start: usize,
        x_end_req: usize,
    ) CloneFromError!void {
        return self.clonePartialRowFromMode(
            .strict,
            other,
            dst_row,
            src_row,
            x_start,
            x_end_req,
        );
    }

    /// Like clonePartialRowFrom, but it always succeeds.
    ///
    /// If this page has no room for a cell's grapheme, hyperlink, or
    /// style, that one item is left out. The cell keeps its base
    /// character and everything else that fits.
    ///
    /// Use this only when the page can't be given more room and you
    /// can't return an error. Try the exact copy first:
    ///
    /// ```zig
    /// page.clonePartialRowFrom(src, dst_row, src_row, 0, cols) catch {
    ///     // Growing and splitting the page have both failed.
    ///     page.clonePartialRowFromLossy(src, dst_row, src_row, 0, cols);
    /// };
    /// ```
    ///
    /// The source must be a different page.
    pub fn clonePartialRowFromLossy(
        self: *Page,
        other: *const Page,
        dst_row: *Row,
        src_row: *const Row,
        x_start: usize,
        x_end_req: usize,
    ) void {
        assert(other != self);
        self.clonePartialRowFromMode(
            .lossy,
            other,
            dst_row,
            src_row,
            x_start,
            x_end_req,
        ) catch unreachable;
    }

    /// The shared body of clonePartialRowFrom and clonePartialRowFromLossy.
    ///
    /// The mode decides what happens when an item doesn't fit in this
    /// page. `.strict` stops and returns the error that says which
    /// capacity to grow. `.lossy` leaves the item out and continues,
    /// so it never returns an error.
    fn clonePartialRowFromMode(
        self: *Page,
        comptime mode: enum { strict, lossy },
        other: *const Page,
        dst_row: *Row,
        src_row: *const Row,
        x_start: usize,
        x_end_req: usize,
    ) CloneFromError!void {
        // This whole operation breaks integrity until the end.
        self.pauseIntegrityChecks(true);
        defer {
            self.pauseIntegrityChecks(false);
            self.assertIntegrity();
        }

        const cell_len = @min(self.size.cols, other.size.cols);
        const x_end = @min(x_end_req, cell_len);
        assert(x_start <= x_end);
        const other_cells = src_row.cells.ptr(other.memory)[x_start..x_end];
        const cells = dst_row.cells.ptr(self.memory)[x_start..x_end];

        // If our destination has styles or graphemes then we need to
        // clear some state. This will free up the managed memory as well.
        if (dst_row.managedMemory()) self.clearCells(dst_row, x_start, x_end, .{});

        // The copied cells have content only left of the source extent.
        // A copy starting at or past the source extent adds no content.
        const copied_end: usize = if (src_row.extent <= x_start) 0 else @min(x_end, src_row.extent);

        // Copy all the row metadata but keep our cells offset
        dst_row.* = copy: {
            var copy = src_row.*;

            // Until the copy succeeds, the extent also covers our old
            // cells, since a failed copy leaves some of them.
            copy.extent = @max(@as(u16, @intCast(copied_end)), dst_row.extent);

            // If we're not copying the full row then we want to preserve
            // some original state from our dst row.
            if ((x_end - x_start) < self.size.cols) {
                copy.wrap = dst_row.wrap;
                copy.wrap_continuation = dst_row.wrap_continuation;
                copy.grapheme = dst_row.grapheme;
                copy.hyperlink = dst_row.hyperlink;
                copy.styled = dst_row.styled;
                copy.dirty |= dst_row.dirty;

                // The kept part may have placeholders. Like styled, this
                // may overestimate, which only costs the renderer a scan.
                copy.kitty_virtual_placeholder = dst_row.kitty_virtual_placeholder or
                    src_row.kitty_virtual_placeholder;

                // Both parts may have prompt cells.
                copy.semantic_prompt = dst_row.semantic_prompt.combine(
                    src_row.semantic_prompt,
                );
            }

            // Our cell offset remains the same
            copy.cells = dst_row.cells;

            break :copy copy;
        };

        // If we have no managed memory in the source, then we can just
        // copy it directly.
        if (!src_row.managedMemory()) {
            // This is an integrity check: if the row claims it doesn't
            // have managed memory then all cells must also not have
            // managed memory.
            if (build_options.slow_runtime_safety) {
                for (other_cells) |cell| {
                    assert(!cell.hasGrapheme());
                    assert(!cell.hyperlink);
                    assert(cell.style_id == stylepkg.default_id);
                }
            }

            fastmem.copy(Cell, cells, other_cells);
        } else {
            // We have managed memory, so we have to do a slower copy to
            // get all of that right.
            for (cells, other_cells) |*dst_cell, *src_cell| {
                dst_cell.* = src_cell.*;

                // Reset any managed memory markers on the cell so that we don't
                // hit an integrity check if we have to return an error because
                // the page can't fit the new memory. In lossy mode, this is
                // also what the cell keeps for an item that doesn't fit.
                dst_cell.hyperlink = false;
                dst_cell.style_id = stylepkg.default_id;
                if (dst_cell.content_tag == .codepoint_grapheme) {
                    dst_cell.content_tag = .codepoint;
                }

                if (src_cell.hasGrapheme()) {
                    // Copy the grapheme codepoints
                    const cps = other.lookupGrapheme(src_cell).?;

                    // Safe to use setGraphemes because we cleared all
                    // managed memory for our destination cell range.
                    self.setGraphemes(dst_row, dst_cell, cps) catch |e| {
                        if (mode == .strict) return e;
                    };
                }
                if (src_cell.hyperlink) hyperlink: {
                    const id = other.lookupHyperlink(src_cell).?;

                    // Fast-path: same page we can add with the same id.
                    if (other == self) {
                        self.hyperlink_set.use(self.memory, id);
                        try self.setHyperlink(dst_row, dst_cell, id);
                        break :hyperlink;
                    }

                    // Slow-path: get the hyperlink from the other page,
                    // add it, and migrate.

                    // If our page can't support an additional cell with
                    // a hyperlink then we have to return an error.
                    if (self.hyperlinkCount() >= self.hyperlinkCapacity()) {
                        // The hyperlink map capacity needs to be increased.
                        if (mode == .lossy) break :hyperlink;
                        return error.HyperlinkMapOutOfMemory;
                    }

                    const other_link = other.hyperlink_set.get(other.memory, id);
                    const dst_id = dst_id: {
                        // First check if the link already exists in our page,
                        // and increment its refcount if so, since we're about
                        // to use it.
                        if (self.hyperlink_set.lookupContext(
                            self.memory,
                            other_link.*,
                            .{ .page = self, .src_page = @constCast(other) },
                        )) |i| {
                            self.hyperlink_set.use(self.memory, i);
                            break :dst_id i;
                        }

                        // If we don't have this link in our page yet then
                        // we need to clone it over and add it to our set.

                        // Clone the link.
                        const dst_link = other_link.dupe(other, self) catch |e| {
                            comptime assert(@TypeOf(e) == error{OutOfMemory});
                            // The string alloc capacity needs to be increased.
                            if (mode == .lossy) break :hyperlink;
                            return error.StringAllocOutOfMemory;
                        };

                        // Add it, preferring to use the same ID as the other
                        // page, since this *probably* speeds up full-page
                        // clones.
                        //
                        // TODO(qwerasd): verify the assumption that `addWithId`
                        // is ever actually useful, I think it may not be.
                        break :dst_id self.hyperlink_set.addWithIdContext(
                            self.memory,
                            dst_link,
                            id,
                            .{ .page = self },
                        ) catch |e| {
                            // The set didn't take the link, so nothing
                            // else will free the strings we just copied.
                            dst_link.free(self);
                            if (mode == .lossy) break :hyperlink;
                            switch (e) {
                                // The hyperlink set capacity needs to be increased.
                                error.OutOfMemory => return error.HyperlinkSetOutOfMemory,

                                // The hyperlink set needs to be rehashed.
                                error.NeedsRehash => return error.HyperlinkSetNeedsRehash,
                            }
                        } orelse id;
                    };

                    try self.setHyperlink(dst_row, dst_cell, dst_id);
                }
                if (src_cell.style_id != stylepkg.default_id) style: {
                    dst_row.styled = true;

                    if (other == self) {
                        // If it's the same page we don't have to worry about
                        // copying the style, we can use the style ID directly.
                        dst_cell.style_id = src_cell.style_id;
                        self.styles.use(self.memory, dst_cell.style_id);
                        break :style;
                    }

                    // Slow path: Get the style from the other
                    // page and add it to this page's style set.
                    const other_style = other.styles.get(other.memory, src_cell.style_id);
                    dst_cell.style_id = self.styles.addWithId(
                        self.memory,
                        other_style.*,
                        src_cell.style_id,
                    ) catch |e| {
                        if (mode == .lossy) break :style;
                        switch (e) {
                            // The style set capacity needs to be increased.
                            error.OutOfMemory => return error.StyleSetOutOfMemory,

                            // The style set needs to be rehashed.
                            error.NeedsRehash => return error.StyleSetNeedsRehash,
                        }
                    } orelse src_cell.style_id;
                }
                if (comptime build_options.kitty_graphics) {
                    if (src_cell.codepoint() == kitty.graphics.unicode.placeholder) {
                        dst_row.kitty_virtual_placeholder = true;
                    }
                }
            }
        }

        // If we are growing columns, then we need to ensure spacer heads
        // are cleared.
        if (self.size.cols > other.size.cols) {
            const last = &cells[other.size.cols - 1];
            if (last.wide == .spacer_head) {
                last.wide = .narrow;
            }
        }

        // A full copy replaced all of our old cells.
        if ((x_end - x_start) == self.size.cols) dst_row.markZeroFrom(copied_end);
    }

    /// Get a single row. y must be valid.
    pub inline fn getRow(self: *const Page, y: usize) *Row {
        assert(y < self.size.rows);
        return &self.rows.ptr(self.memory)[y];
    }

    /// Get the cells for a row.
    pub inline fn getCells(self: *const Page, row: *const Row) []Cell {
        if (build_options.slow_runtime_safety) {
            const rows = self.rows.ptr(self.memory);
            const cells = self.cells.ptr(self.memory);
            assert(@intFromPtr(row) >= @intFromPtr(rows));
            assert(@intFromPtr(row) < @intFromPtr(cells));
        }

        const cells = row.cells.ptr(self.memory);
        return cells[0..self.size.cols];
    }

    /// Get the prefix of a row that may contain nonzero cells.
    pub inline fn getContentCells(self: *const Page, row: *const Row) []Cell {
        return self.getCells(row)[0..row.extent];
    }

    /// Get the row and cell for the given X/Y within this page.
    pub inline fn getRowAndCell(self: *const Page, x: usize, y: usize) struct {
        row: *Row,
        cell: *Cell,
    } {
        assert(y < self.size.rows);
        assert(x < self.size.cols);

        const rows = self.rows.ptr(self.memory);
        const row = &rows[y];
        const cell = &row.cells.ptr(self.memory)[x];

        return .{ .row = row, .cell = cell };
    }

    /// Move a cell from one location to another. This will replace the
    /// previous contents with a blank cell. Because this is a move, this
    /// doesn't allocate and can't fail.
    pub fn moveCells(
        self: *Page,
        src_row: *Row,
        src_left: usize,
        dst_row: *Row,
        dst_left: usize,
        len: usize,
    ) void {
        defer self.assertIntegrity();

        const src_cells = src_row.cells.ptr(self.memory)[src_left .. src_left + len];
        const dst_cells = dst_row.cells.ptr(self.memory)[dst_left .. dst_left + len];

        // Clear our destination now matter what
        self.clearCells(dst_row, dst_left, dst_left + len, .{});

        // The source cells may have content.
        dst_row.markWritten(dst_left + len);

        // A partial move keeps the destination's other cells, so the row
        // needs a mark that covers both.
        dst_row.semantic_prompt = if (len == self.size.cols)
            src_row.semantic_prompt
        else
            dst_row.semantic_prompt.combine(src_row.semantic_prompt);

        // Styles are keyed by ID, so copying a cell keeps its style and
        // ref count exact. Graphemes and hyperlinks are keyed by cell
        // offset and have to be moved one cell at a time, and placeholders
        // have to be found to flag the destination row.
        if (!src_row.grapheme and
            !src_row.hyperlink and
            !src_row.kitty_virtual_placeholder)
        {
            fastmem.copy(Cell, dst_cells, src_cells);
        } else {
            // Source has graphemes, hyperlinks or placeholders...
            for (src_cells, dst_cells) |*src, *dst| {
                dst.* = src.*;
                if (src.hasGrapheme()) {
                    // Required for moveGrapheme assertions
                    dst.content_tag = .codepoint;
                    self.moveGrapheme(src, dst);
                    src.content_tag = .codepoint;
                    dst.content_tag = .codepoint_grapheme;
                    dst_row.grapheme = true;
                }
                if (src.hyperlink) {
                    dst.hyperlink = false;
                    self.moveHyperlink(src, dst);
                    dst.hyperlink = true;
                    dst_row.hyperlink = true;
                }
                if (comptime build_options.kitty_graphics) {
                    if (src.codepoint() == kitty.graphics.unicode.placeholder) {
                        dst_row.kitty_virtual_placeholder = true;
                    }
                }
            }
        }

        // The destination row has styles if any of the cells are styled
        if (!dst_row.styled) dst_row.styled = styled: for (dst_cells) |c| {
            if (c.style_id != stylepkg.default_id) break :styled true;
        } else false;

        // Clear our source row now that the copy is complete. We can NOT
        // use clearCells here because clearCells will garbage collect our
        // styles and graphames but we moved them above.
        //
        // Zero the cells as u64s since empirically this seems
        // to be a bit faster than using @memset(src_cells, .{})
        @memset(@as([]u64, @ptrCast(src_cells)), 0);
        if (src_cells.len == self.size.cols) {
            src_row.grapheme = false;
            src_row.hyperlink = false;
            src_row.styled = false;
            if (comptime build_options.kitty_graphics) {
                src_row.kitty_virtual_placeholder = false;
            }
        }
    }

    /// Swap two cells within the same row as quickly as possible.
    pub inline fn swapCells(
        self: *Page,
        src: *Cell,
        dst: *Cell,
    ) void {
        defer self.assertIntegrity();

        // Graphemes are keyed by cell offset so we do have to move them.
        // We do this first so that all our grapheme state is correct.
        if (src.hasGrapheme() or dst.hasGrapheme()) {
            if (src.hasGrapheme() and !dst.hasGrapheme()) {
                self.moveGrapheme(src, dst);
            } else if (!src.hasGrapheme() and dst.hasGrapheme()) {
                self.moveGrapheme(dst, src);
            } else {
                // Both had graphemes, so we have to manually swap
                const src_offset = getOffset(Cell, self.memory, src);
                const dst_offset = getOffset(Cell, self.memory, dst);
                var map = self.grapheme_map.map(self.memory);
                const src_entry = map.getEntry(src_offset).?;
                const dst_entry = map.getEntry(dst_offset).?;
                const src_value = src_entry.value_ptr.*;
                const dst_value = dst_entry.value_ptr.*;
                src_entry.value_ptr.* = dst_value;
                dst_entry.value_ptr.* = src_value;
            }
        }

        // Hyperlinks are keyed by cell offset.
        if (src.hyperlink or dst.hyperlink) {
            if (src.hyperlink and !dst.hyperlink) {
                self.moveHyperlink(src, dst);
            } else if (!src.hyperlink and dst.hyperlink) {
                self.moveHyperlink(dst, src);
            } else {
                // Both had hyperlinks, so we have to manually swap
                const src_offset = getOffset(Cell, self.memory, src);
                const dst_offset = getOffset(Cell, self.memory, dst);
                var map = self.hyperlink_map.map(self.memory);
                const src_entry = map.getEntry(src_offset).?;
                const dst_entry = map.getEntry(dst_offset).?;
                const src_value = src_entry.value_ptr.*;
                const dst_value = dst_entry.value_ptr.*;
                src_entry.value_ptr.* = dst_value;
                dst_entry.value_ptr.* = src_value;
            }
        }

        // Copy the metadata. Note that we do NOT have to worry about
        // styles because styles are keyed by ID and we're preserving the
        // exact ref count and row state here.
        const old_dst = dst.*;
        dst.* = src.*;
        src.* = old_dst;
    }

    /// Clear the cells from `left` to `end` in the given row to `blank`.
    /// This will reclaim memory used by graphemes, hyperlinks, and styles.
    /// Note that if the style cleared is still active, Page cannot know this
    /// and it will still be ref counted down. The best solution for this is
    /// to artificially increment the ref count prior to calling this function.
    ///
    /// This also updates the row's extent (see `Row.extent`). A clear with a
    /// zero blank cell that reaches the extent lowers it to `left`, and a
    /// colored blank cell raises it to `end`.
    ///
    /// Clearing cells at or right of the extent with a zero blank cell does
    /// nothing, since the cells are already zero and there is no managed
    /// memory to release. Full-screen programs often erase lines (EL, ECH)
    /// that are already empty, or their empty ends, when they redraw.
    pub inline fn clearCells(
        self: *Page,
        row: *Row,
        left: usize,
        end: usize,
        blank: Cell,
    ) void {
        assert(left <= end and end <= self.size.cols);
        if (comptime std.debug.runtime_safety) {
            const rows = self.rows.ptr(self.memory);
            assert(@intFromPtr(row) >= @intFromPtr(&rows[0]));
            assert(@intFromPtr(row) <= @intFromPtr(&rows[self.size.rows - 1]));
        }
        const blank_zero = blank.isZero();
        const row_cells = row.cells.ptr(self.memory)[0..self.size.cols];
        const range = row_cells[left..end];
        const cells = row_cells[left..std.math.clamp(row.extent, left, end)];
        if (blank_zero and cells.len == 0) return;

        // This whole operation does unsafe things, so we just want to assert
        // the end state.
        self.pauseIntegrityChecks(true);
        defer {
            self.pauseIntegrityChecks(false);
            self.assertIntegrity();
        }

        // Clearing from the start of the row through its extent leaves the
        // row without managed memory. Blank cells never have any.
        const reaches_extent = end >= row.extent;
        const emptied = left == 0 and reaches_extent;
        if (cells.len > 0 and row.managedMemory()) self.releaseCells(
            row,
            cells,
            emptied,
        );

        if (comptime build_options.kitty_graphics) {
            if (emptied) {
                row.kitty_virtual_placeholder = false;
            }
        }

        // Update the extent before writing the cells. The writes could
        // alias the row as far as the compiler knows, so updating it
        // after them would reload the row.
        if (blank_zero) {
            if (reaches_extent) row.markZeroFrom(left);
            Cell.zeroAll(cells);
        } else {
            row.markWritten(end);
            @memset(range, blank);
        }
    }

    /// Release the graphemes, hyperlinks, and styles of `cells` and update
    /// the row's flags. If `emptied`, the clear leaves no managed memory in
    /// the row. This is out of line so that clearCells stays small for rows
    /// without managed memory.
    fn releaseCells(self: *Page, row: *Row, cells: []Cell, emptied: bool) void {
        // Clearing a grapheme or hyperlink also clears the cell's flag,
        // so the scans see the cleared cells as empty.
        if (row.grapheme) {
            for (cells) |*cell| {
                if (cell.hasGrapheme())
                    @call(.always_inline, clearGrapheme, .{ self, cell });
            }
            if (emptied) row.grapheme = false else self.updateRowGraphemeFlag(row);
        }

        if (row.hyperlink) {
            for (cells) |*cell| {
                if (cell.hyperlink)
                    @call(.always_inline, clearHyperlink, .{ self, cell });
            }
            if (emptied) row.hyperlink = false else self.updateRowHyperlinkFlag(row);
        }

        if (row.styled) {
            // Styled cells overwhelmingly come in runs sharing the same
            // style (e.g. a colored status bar or a highlighted region),
            // so group them and release each run with a single ref-count
            // update rather than per cell.
            const StyleMask = Mask(Cell, &.{"style_id"}, 4);
            var released = false;
            var i: usize = 0;
            while (i < cells.len) {
                const id = cells[i].style_id;
                const j = StyleMask.eqlEnd(cells, i + 1, StyleMask.pattern(cells[i]));
                if (id != stylepkg.default_id) {
                    self.styles.releaseMultiple(self.memory, id, @intCast(j - i));
                    released = true;
                }
                i = j;
            }

            // The cleared cells keep their style IDs until the fill, so a
            // scan would find any we released and keep the flag set. Skip
            // it then. A later clear of unstyled cells clears the flag.
            if (emptied) {
                row.styled = false;
            } else if (!released) {
                self.updateRowStyledFlag(row);
            }
        }
    }

    /// Reset the given row to the default state: all cells zeroed and
    /// all row metadata reset, as if the row was never used. This
    /// reclaims memory used by graphemes, styles, etc. like clearCells.
    ///
    /// This must be used instead of clearCells whenever a row's storage
    /// is recycled. Clearing the cells alone is not enough because row
    /// metadata such as the wrap state and semantic prompt remain.
    pub inline fn resetRow(self: *Page, row: *Row) void {
        // The clear leaves the row blank, and the reset keeps that.
        self.clearCells(row, 0, self.size.cols, .{});
        row.reset();
    }

    /// Returns the hyperlink ID for the given cell.
    pub inline fn lookupHyperlink(self: *const Page, cell: *const Cell) ?hyperlink.Id {
        const cell_offset = getOffset(Cell, self.memory, cell);
        const map = self.hyperlink_map.map(self.memory);
        return map.get(cell_offset);
    }

    /// Clear the hyperlink from the given cell.
    ///
    /// In order to update the hyperlink flag on the row, call
    /// `updateRowHyperlinkFlag` after you finish clearing any
    /// hyperlinks in the row.
    pub fn clearHyperlink(self: *Page, cell: *Cell) void {
        defer self.assertIntegrity();

        // Get our ID
        const cell_offset = getOffset(Cell, self.memory, cell);
        var map = self.hyperlink_map.map(self.memory);
        const entry = map.getEntry(cell_offset) orelse return;

        // Release our usage of this, free memory, unset flag
        self.hyperlink_set.release(self.memory, entry.value_ptr.*);
        map.removeByPtr(entry.key_ptr);
        cell.hyperlink = false;
    }

    /// Checks if the row contains any hyperlinks and sets
    /// the hyperlink flag to false if none are found.
    ///
    /// Call after removing hyperlinks in a row.
    pub inline fn updateRowHyperlinkFlag(self: *Page, row: *Row) void {
        const cells = self.getContentCells(row);
        for (cells) |c| if (c.hyperlink) return;
        row.hyperlink = false;
    }

    pub const InsertHyperlinkError = error{
        /// string_alloc errors
        StringsOutOfMemory,

        /// hyperlink_set errors
        SetOutOfMemory,
        SetNeedsRehash,
    };

    /// Convert a hyperlink into a page entry, returning the ID.
    ///
    /// This does not de-dupe any strings, so if the URI, explicit ID,
    /// etc. is already in the strings table this will duplicate it.
    ///
    /// To release the memory associated with the given hyperlink,
    /// release the ID from the `hyperlink_set`. If the refcount reaches
    /// zero and the slot is needed then the context will reap the
    /// memory.
    pub fn insertHyperlink(
        self: *Page,
        link: hyperlink.Hyperlink,
    ) InsertHyperlinkError!hyperlink.Id {
        // Insert our URI into the page strings table.
        const page_uri: Offset(u8).Slice = uri: {
            const buf = self.string_alloc.alloc(
                u8,
                self.memory,
                link.uri.len,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.StringsOutOfMemory,
            };
            errdefer self.string_alloc.free(self.memory, buf);
            @memcpy(buf, link.uri);

            break :uri .{
                .offset = size.getOffset(u8, self.memory, &buf[0]),
                .len = link.uri.len,
            };
        };
        errdefer self.string_alloc.free(
            self.memory,
            page_uri.slice(self.memory),
        );

        // Allocate an ID for our page memory if we have to.
        const page_id: hyperlink.PageEntry.Id = switch (link.id) {
            .explicit => |id| explicit: {
                const buf = self.string_alloc.alloc(
                    u8,
                    self.memory,
                    id.len,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.StringsOutOfMemory,
                };
                errdefer self.string_alloc.free(self.memory, buf);
                @memcpy(buf, id);

                break :explicit .{
                    .explicit = .{
                        .offset = size.getOffset(u8, self.memory, &buf[0]),
                        .len = id.len,
                    },
                };
            },

            .implicit => |id| .{ .implicit = id },
        };
        errdefer switch (page_id) {
            .implicit => {},
            .explicit => |slice| self.string_alloc.free(
                self.memory,
                slice.slice(self.memory),
            ),
        };

        // Build our entry
        const entry: hyperlink.PageEntry = .{
            .id = page_id,
            .uri = page_uri,
        };

        // Put our hyperlink into the hyperlink set to get an ID
        const id = self.hyperlink_set.addContext(
            self.memory,
            entry,
            .{ .page = self },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.SetOutOfMemory,
            error.NeedsRehash => return error.SetNeedsRehash,
        };
        errdefer self.hyperlink_set.release(self.memory, id);

        return id;
    }

    /// Set the hyperlink for the given cell. If the cell already has a
    /// hyperlink, then this will handle memory management and refcount
    /// update for the prior hyperlink.
    ///
    /// DOES NOT increment the reference count for the new hyperlink!
    ///
    /// Caller is responsible for updating the refcount in the hyperlink
    /// set as necessary by calling `use` if the id was not acquired with
    /// `add`.
    pub inline fn setHyperlink(self: *Page, row: *Row, cell: *Cell, id: hyperlink.Id) error{HyperlinkMapOutOfMemory}!void {
        defer self.assertIntegrity();

        const cell_offset = getOffset(Cell, self.memory, cell);
        var map = self.hyperlink_map.map(self.memory);
        const gop = map.getOrPut(cell_offset) catch |e| {
            comptime assert(@TypeOf(e) == error{OutOfMemory});
            // The hyperlink map capacity needs to be increased.
            return error.HyperlinkMapOutOfMemory;
        };

        if (gop.found_existing) {
            // Always release the old hyperlink, because even if it's actually
            // the same as the one we're setting, we'd end up double-counting
            // if we left the reference count be, because the caller does not
            // know whether it's the same and will have increased the count
            // outside of this function.
            self.hyperlink_set.release(self.memory, gop.value_ptr.*);

            // If the hyperlink matches then we don't need to do anything.
            if (gop.value_ptr.* == id) {
                // It is possible for cell hyperlink to be false but row
                // must never be false. The cell hyperlink can be false because
                // in Terminal.print we clear the hyperlink for the cursor cell
                // before writing the cell again, so if someone prints over
                // a cell with a matching hyperlink this state can happen.
                // This is tested in Terminal.zig.
                assert(row.hyperlink);
                cell.hyperlink = true;
                return;
            }
        }

        // Set the hyperlink on the cell and in the map.
        gop.value_ptr.* = id;
        cell.hyperlink = true;
        row.hyperlink = true;
    }

    /// The number of cells that can still get a hyperlink before the
    /// hyperlink map is full (see `setHyperlinkRun`).
    pub inline fn hyperlinkCellsFree(self: *const Page) usize {
        const map = self.hyperlink_map.map(self.memory);
        return map.maxLoad() - map.count();
    }

    /// Link a run of freshly written cells in `row` to the hyperlink `id`:
    /// one map entry per cell and one reference per cell, exactly what
    /// `setHyperlink` and a `use` per cell would do, in bulk.
    ///
    /// The cells must already have their hyperlink flag set and must not
    /// have had a hyperlink before they were written, so none of them has
    /// a map entry (no old reference to release). The map must have room
    /// for every cell (see `hyperlinkCellsFree`); it can't grow here.
    pub fn setHyperlinkRun(
        self: *Page,
        row: *Row,
        cells: []const Cell,
        id: hyperlink.Id,
    ) void {
        defer self.assertIntegrity();
        assert(cells.len <= self.hyperlinkCellsFree());

        var map = self.hyperlink_map.map(self.memory);
        for (cells) |*cell| {
            map.putAssumeCapacityNoClobber(getOffset(Cell, self.memory, cell), id);
        }
        row.hyperlink = true;
        self.hyperlink_set.useMultiple(self.memory, id, @intCast(cells.len));
    }

    /// Move the hyperlink from one cell to another. This can't fail
    /// because we avoid any allocations since we're just moving data.
    /// Destination must NOT have a hyperlink.
    inline fn moveHyperlink(self: *Page, src: *Cell, dst: *Cell) void {
        assert(src.hyperlink);
        assert(!dst.hyperlink);

        const src_offset = getOffset(Cell, self.memory, src);
        const dst_offset = getOffset(Cell, self.memory, dst);
        var map = self.hyperlink_map.map(self.memory);
        const entry = map.getEntry(src_offset).?;
        const value = entry.value_ptr.*;
        map.removeByPtr(entry.key_ptr);
        map.putAssumeCapacityNoClobber(dst_offset, value);

        // NOTE: We must not set src/dst.hyperlink here because this
        // function is used in various cases where we swap cell contents
        // and its unsafe. The flip side: the caller must be careful
        // to set the proper cell state to represent the move.
    }

    /// Returns the number of hyperlinks in the page. This isn't the byte
    /// size but the total number of unique cells that have hyperlink data.
    pub inline fn hyperlinkCount(self: *const Page) usize {
        return self.hyperlink_map.map(self.memory).count();
    }

    /// Returns the hyperlink capacity for the page. This isn't the byte
    /// size but the number of unique cells that can have hyperlink data.
    pub inline fn hyperlinkCapacity(self: *const Page) usize {
        return self.hyperlink_map.map(self.memory).maxLoad();
    }

    /// Set the graphemes for the given cell. This asserts that the cell
    /// has no graphemes set, and only contains a single codepoint. Input
    /// beyond grapheme_max_len is ignored.
    pub inline fn setGraphemes(
        self: *Page,
        row: *Row,
        cell: *Cell,
        cps: []const u21,
    ) GraphemeError!void {
        defer self.assertIntegrity();

        assert(cell.codepoint() > 0);
        assert(cell.content_tag == .codepoint);

        const cell_offset = getOffset(Cell, self.memory, cell);
        var map = self.grapheme_map.map(self.memory);
        const stored_cps = cps[0..@min(cps.len, grapheme_max_len)];

        const slice = self.grapheme_alloc.alloc(u21, self.memory, stored_cps.len) catch |e| {
            comptime assert(@TypeOf(e) == error{OutOfMemory});
            // The grapheme alloc capacity needs to be increased.
            return error.GraphemeAllocOutOfMemory;
        };
        errdefer self.grapheme_alloc.free(self.memory, slice);
        @memcpy(slice, stored_cps);

        map.putNoClobber(cell_offset, .{
            .offset = getOffset(u21, self.memory, @ptrCast(slice.ptr)),
            .len = slice.len,
        }) catch |e| {
            comptime assert(@TypeOf(e) == error{OutOfMemory});
            // The grapheme map capacity needs to be increased.
            return error.GraphemeMapOutOfMemory;
        };
        errdefer map.remove(cell_offset);

        cell.content_tag = .codepoint_grapheme;
        row.grapheme = true;

        return;
    }

    /// Append a codepoint to the given cell as a grapheme. Once the cell has
    /// grapheme_max_len suffix codepoints, additional codepoints are ignored.
    pub fn appendGrapheme(self: *Page, row: *Row, cell: *Cell, cp: u21) Allocator.Error!void {
        defer self.assertIntegrity();

        if (build_options.slow_runtime_safety) assert(cell.codepoint() != 0);

        const cell_offset = getOffset(Cell, self.memory, cell);
        var map = self.grapheme_map.map(self.memory);

        // If this cell has no graphemes, we can go faster by knowing we
        // need to allocate a new grapheme slice and update the map.
        if (cell.content_tag != .codepoint_grapheme) {
            const cps = try self.grapheme_alloc.alloc(u21, self.memory, 1);
            errdefer self.grapheme_alloc.free(self.memory, cps);
            cps[0] = cp;

            try map.putNoClobber(cell_offset, .{
                .offset = getOffset(u21, self.memory, @ptrCast(cps.ptr)),
                .len = 1,
            });
            errdefer map.remove(cell_offset);

            cell.content_tag = .codepoint_grapheme;
            row.grapheme = true;

            return;
        }

        // The cell already has graphemes. We need to append to the existing
        // grapheme slice and update the map.
        assert(row.grapheme);

        const slice = map.getPtr(cell_offset).?;

        // Terminal input is untrusted. In addition to bounding memory, this
        // prevents repeated chunk growth and copying from becoming quadratic.
        if (slice.len >= grapheme_max_len) return;

        // If our slice len doesn't divide evenly by the grapheme chunk
        // length then we can utilize the additional chunk space.
        if (slice.len % grapheme_chunk_len != 0) {
            const cps = slice.offset.ptr(self.memory);
            cps[slice.len] = cp;
            slice.len += 1;
            return;
        }

        // We are out of chunk space. There is no fast path here. We need
        // to allocate a larger chunk. This is a very slow path. We expect
        // most graphemes to fit within our chunk size.
        const cps = try self.grapheme_alloc.alloc(u21, self.memory, slice.len + 1);
        errdefer self.grapheme_alloc.free(self.memory, cps);
        const old_cps = slice.slice(self.memory);
        fastmem.copy(u21, cps[0..old_cps.len], old_cps);
        cps[slice.len] = cp;
        slice.* = .{
            .offset = getOffset(u21, self.memory, @ptrCast(cps.ptr)),
            .len = slice.len + 1,
        };

        // Free our old chunk
        self.grapheme_alloc.free(self.memory, old_cps);
    }

    /// Returns the codepoints for the given cell. These are the codepoints
    /// in addition to the first codepoint. The first codepoint is NOT
    /// included since it is on the cell itself.
    pub inline fn lookupGrapheme(self: *const Page, cell: *const Cell) ?[]u21 {
        const cell_offset = getOffset(Cell, self.memory, cell);
        const map = self.grapheme_map.map(self.memory);
        const slice = map.get(cell_offset) orelse return null;
        return slice.slice(self.memory);
    }

    /// Move the graphemes from one cell to another. This can't fail
    /// because we avoid any allocations since we're just moving data.
    ///
    /// WARNING: This will NOT change the content_tag on the cells because
    /// there are scenarios where we want to move graphemes without changing
    /// the content tag. Callers beware but assertIntegrity should catch this.
    pub inline fn moveGrapheme(self: *Page, src: *Cell, dst: *Cell) void {
        if (build_options.slow_runtime_safety) {
            assert(src.hasGrapheme());
            assert(!dst.hasGrapheme());
        }

        const src_offset = getOffset(Cell, self.memory, src);
        const dst_offset = getOffset(Cell, self.memory, dst);
        var map = self.grapheme_map.map(self.memory);
        const entry = map.getEntry(src_offset).?;
        const value = entry.value_ptr.*;
        map.removeByPtr(entry.key_ptr);
        map.putAssumeCapacityNoClobber(dst_offset, value);
    }

    /// Clear the graphemes for a given cell.
    ///
    /// In order to update the grapheme flag on the row, call
    /// `updateRowGraphemeFlag` after you finish clearing any
    /// graphemes in the row.
    pub fn clearGrapheme(self: *Page, cell: *Cell) void {
        defer self.assertIntegrity();
        if (build_options.slow_runtime_safety) assert(cell.hasGrapheme());

        // Get our entry in the map, which must exist
        const cell_offset = getOffset(Cell, self.memory, cell);
        var map = self.grapheme_map.map(self.memory);
        const entry = map.getEntry(cell_offset).?;

        // Free our grapheme data
        const cps = entry.value_ptr.slice(self.memory);
        self.grapheme_alloc.free(self.memory, cps);

        // Remove the entry
        map.removeByPtr(entry.key_ptr);

        // Mark that we no longer have graphemes by changing the content tag.
        cell.content_tag = .codepoint;
    }

    /// Checks if the row contains any graphemes and sets
    /// the grapheme flag to false if none are found.
    ///
    /// Call after removing graphemes in a row.
    pub inline fn updateRowGraphemeFlag(self: *Page, row: *Row) void {
        const cells = self.getContentCells(row);
        for (cells) |c| if (c.hasGrapheme()) return;
        row.grapheme = false;
    }

    /// Returns the number of graphemes in the page. This isn't the byte
    /// size but the total number of unique cells that have grapheme data.
    pub inline fn graphemeCount(self: *const Page) usize {
        return self.grapheme_map.map(self.memory).count();
    }

    /// Returns the grapheme capacity for the page. This isn't the byte
    /// size but the number of unique cells that can have grapheme data.
    pub inline fn graphemeCapacity(self: *const Page) usize {
        return self.grapheme_map.map(self.memory).capacity();
    }

    /// Checks if the row contains any styles and sets
    /// the styled flag to false if none are found.
    ///
    /// Call after removing styles in a row.
    pub inline fn updateRowStyledFlag(self: *Page, row: *Row) void {
        const cells = self.getContentCells(row);
        const StyleMask = Mask(Cell, &.{"style_id"}, 4);
        if (StyleMask.eqlEnd(cells, 0, 0) == cells.len) row.styled = false;
    }

    /// Returns true if this page is dirty at all.
    pub inline fn isDirty(self: *const Page) bool {
        if (self.dirty) return true;
        for (self.rows.ptr(self.memory)[0..self.size.rows]) |row| {
            if (row.dirty) return true;
        }
        return false;
    }

    /// How much managed memory a page is using.
    pub const Usage = struct {
        /// Styles in use, out of the number of styles the style set can
        /// hold. Note that this capacity is not the `Capacity.styles`
        /// value, which is the size requested for the set's hash table.
        styles: Amount,

        /// Bytes of grapheme data in use, out of the bytes available.
        grapheme_bytes: Amount,

        /// Bytes of string data (such as hyperlink URIs) in use, out of
        /// the bytes available.
        string_bytes: Amount,

        /// Unique hyperlinks in use, out of the number of hyperlinks the
        /// hyperlink set can hold.
        hyperlink_set: Amount,

        /// Cells with a hyperlink, out of the number of cells the
        /// hyperlink map can hold.
        hyperlink_map: Amount,

        /// An amount in use and the amount available, in the same unit.
        pub const Amount = struct {
            used: usize,
            capacity: usize,
        };
    };

    /// Measures how much of its style, grapheme, string, and hyperlink
    /// storage this page uses. This only reads counters kept by each
    /// kind of storage and does not scan the page's cells.
    ///
    /// This is useful to decide what capacity a page with similar
    /// contents needs. For example, a page that holds 300 styles in a
    /// set with room for 1664 could get by with a smaller style set:
    ///
    ///     const u = page.usage();
    ///     if (u.styles.used * 3 < u.styles.capacity) {
    ///         // Less than a third of the style set is in use.
    ///     }
    ///
    /// To measure exactly what a range of rows needs instead, see
    /// `exactRowCapacity`.
    pub fn usage(self: *const Page) Usage {
        return .{
            .styles = .{
                .used = self.styles.count(),
                .capacity = self.styles.layout.cap,
            },
            .grapheme_bytes = .{
                .used = self.grapheme_alloc.usedBytes(self.memory),
                .capacity = self.grapheme_alloc.capacityBytes(),
            },
            .string_bytes = .{
                .used = self.string_alloc.usedBytes(self.memory),
                .capacity = self.string_alloc.capacityBytes(),
            },
            .hyperlink_set = .{
                .used = self.hyperlink_set.count(),
                .capacity = self.hyperlink_set.layout.cap,
            },
            .hyperlink_map = .{
                .used = self.hyperlinkCount(),
                .capacity = self.hyperlinkCapacity(),
            },
        };
    }

    pub const Layout = struct {
        total_size: usize,
        rows_start: usize,
        rows_size: usize,
        cells_start: usize,
        cells_size: usize,
        styles_start: usize,
        styles_layout: StyleSet.Layout,
        grapheme_alloc_start: usize,
        grapheme_alloc_layout: GraphemeAlloc.Layout,
        grapheme_map_start: usize,
        grapheme_map_layout: GraphemeMap.Layout,
        string_alloc_start: usize,
        string_alloc_layout: StringAlloc.Layout,
        hyperlink_map_start: usize,
        hyperlink_map_layout: hyperlink.Map.Layout,
        hyperlink_set_start: usize,
        hyperlink_set_layout: hyperlink.Set.Layout,
        capacity: Capacity,

        /// Returns how much storage this layout has for the capacity
        /// field `field`, once `layout` has rounded the requested value.
        /// For example, the sets and maps round up to a power of two, so
        /// two different requested values can give the same storage.
        /// Only useful to compare two layouts: the unit depends on the
        /// field.
        pub fn fieldCapacity(
            self: Layout,
            comptime field: std.meta.FieldEnum(Capacity),
        ) usize {
            return switch (field) {
                .cols => self.capacity.cols,
                .rows => self.capacity.rows,
                .styles => self.styles_layout.cap,
                .grapheme_bytes => self.grapheme_alloc_layout.total_size,
                .string_bytes => self.string_alloc_layout.total_size,
                .hyperlink_bytes => self.hyperlink_set_layout.cap,
                .hyperlink_cells => self.hyperlink_map_layout.capacity,
            };
        }
    };

    /// The memory layout for a page given a desired minimum cols
    /// and rows size.
    ///
    /// The backing memory is laid out as the row headers, the cell
    /// array, and then the metadata block (see `MetaLayout`):
    ///
    ///   [rows][cells][styles, graphemes, strings, hyperlinks]
    ///
    /// Row headers always start at offset zero. The cell array is aligned
    /// to a cache line (see `cells_align`). Initializing a page writes only
    /// the row headers: the cells and every metadata member treat zero as
    /// their empty state, so the OS pages behind everything past the row
    /// headers stay untouched until something is stored in them.
    pub inline fn layout(cap: Capacity) Layout {
        const meta: MetaLayout = .init(cap);

        const rows_count: usize = @intCast(cap.rows);
        const rows_start = 0;
        const rows_end: usize = rows_start + (rows_count * @sizeOf(Row));

        const cells_count: usize = @as(usize, cap.cols) * @as(usize, cap.rows);
        const cells_start = alignForward(usize, rows_end, cells_align);
        const cells_end = cells_start + (cells_count * @sizeOf(Cell));

        const meta_start = alignForward(usize, cells_end, MetaLayout.alignment);
        const meta_end = meta_start + meta.total_size;

        const total_size = alignForward(usize, meta_end, std.heap.page_size_min);

        return .{
            .total_size = total_size,
            .rows_start = rows_start,
            .rows_size = rows_end - rows_start,
            .cells_start = cells_start,
            .cells_size = cells_end - cells_start,
            .styles_start = meta_start + meta.styles_start,
            .styles_layout = meta.styles_layout,
            .grapheme_alloc_start = meta_start + meta.grapheme_alloc_start,
            .grapheme_alloc_layout = meta.grapheme_alloc_layout,
            .grapheme_map_start = meta_start + meta.grapheme_map_start,
            .grapheme_map_layout = meta.grapheme_map_layout,
            .string_alloc_start = meta_start + meta.string_alloc_start,
            .string_alloc_layout = meta.string_alloc_layout,
            .hyperlink_map_start = meta_start + meta.hyperlink_map_start,
            .hyperlink_map_layout = meta.hyperlink_map_layout,
            .hyperlink_set_start = meta_start + meta.hyperlink_set_start,
            .hyperlink_set_layout = meta.hyperlink_set_layout,
            .capacity = cap,
        };
    }

    /// Meta is everything that isn't the grid, such as styles, graphemes,
    /// etc. `layout` places it directly after the grid.
    pub const MetaLayout = struct {
        /// The size of the block including internal alignment padding.
        total_size: usize,
        styles_start: usize,
        styles_layout: StyleSet.Layout,
        grapheme_alloc_start: usize,
        grapheme_alloc_layout: GraphemeAlloc.Layout,
        grapheme_map_start: usize,
        grapheme_map_layout: GraphemeMap.Layout,
        string_alloc_start: usize,
        string_alloc_layout: StringAlloc.Layout,
        hyperlink_set_start: usize,
        hyperlink_set_layout: hyperlink.Set.Layout,
        hyperlink_map_start: usize,
        hyperlink_map_layout: hyperlink.Map.Layout,

        /// The alignment of the block's start: the largest alignment any
        /// member requires, so that the member offsets above don't depend
        /// on where the block is placed.
        pub const alignment = @max(
            StyleSet.base_align.toByteUnits(),
            GraphemeAlloc.base_align.toByteUnits(),
            GraphemeMap.base_align.toByteUnits(),
            StringAlloc.base_align.toByteUnits(),
            hyperlink.Set.base_align.toByteUnits(),
            hyperlink.Map.base_align.toByteUnits(),
        );

        /// Compute the layout of the block for the given capacity.
        pub fn init(cap: Capacity) MetaLayout {
            const styles_layout: StyleSet.Layout = .init(cap.styles);
            const styles_start = 0;
            const styles_end = styles_start + styles_layout.total_size;

            const grapheme_alloc_layout = GraphemeAlloc.layout(cap.grapheme_bytes);
            const grapheme_alloc_start = alignForward(usize, styles_end, GraphemeAlloc.base_align.toByteUnits());
            const grapheme_alloc_end = grapheme_alloc_start + grapheme_alloc_layout.total_size;

            const grapheme_count: usize = count: {
                if (cap.grapheme_bytes == 0) break :count 0;
                // Use divCeil to match GraphemeAlloc.layout() which uses alignForward,
                // ensuring grapheme_map has capacity when grapheme_alloc has chunks.
                const base = std.math.divCeil(usize, cap.grapheme_bytes, grapheme_chunk) catch unreachable;
                break :count std.math.ceilPowerOfTwo(usize, base) catch unreachable;
            };
            const grapheme_map_layout = GraphemeMap.layout(@intCast(grapheme_count));
            const grapheme_map_start = alignForward(usize, grapheme_alloc_end, GraphemeMap.base_align.toByteUnits());
            const grapheme_map_end = grapheme_map_start + grapheme_map_layout.total_size;

            const string_layout = StringAlloc.layout(cap.string_bytes);
            const string_start = alignForward(usize, grapheme_map_end, StringAlloc.base_align.toByteUnits());
            const string_end = string_start + string_layout.total_size;

            // The set and the map are sized independently: the set
            // from the number of unique hyperlinks, the map from the
            // number of cells that have one. The map layout adds its
            // load-factor headroom and rounds up to a power of two, so
            // it always holds at least `hyperlink_cells` entries.
            const hyperlink_count = @divFloor(cap.hyperlink_bytes, @sizeOf(hyperlink.Set.Item));
            const hyperlink_set_layout: hyperlink.Set.Layout = .init(@intCast(hyperlink_count));
            const hyperlink_set_start = alignForward(usize, string_end, hyperlink.Set.base_align.toByteUnits());
            const hyperlink_set_end = hyperlink_set_start + hyperlink_set_layout.total_size;

            const hyperlink_map_layout = hyperlink.Map.layout(cap.hyperlink_cells);
            const hyperlink_map_start = alignForward(usize, hyperlink_set_end, hyperlink.Map.base_align.toByteUnits());
            const hyperlink_map_end = hyperlink_map_start + hyperlink_map_layout.total_size;

            return .{
                .total_size = hyperlink_map_end,
                .styles_start = styles_start,
                .styles_layout = styles_layout,
                .grapheme_alloc_start = grapheme_alloc_start,
                .grapheme_alloc_layout = grapheme_alloc_layout,
                .grapheme_map_start = grapheme_map_start,
                .grapheme_map_layout = grapheme_map_layout,
                .string_alloc_start = string_start,
                .string_alloc_layout = string_layout,
                .hyperlink_set_start = hyperlink_set_start,
                .hyperlink_set_layout = hyperlink_set_layout,
                .hyperlink_map_start = hyperlink_map_start,
                .hyperlink_map_layout = hyperlink_map_layout,
            };
        }
    };
};

/// The standard capacity for a page that doesn't have special
/// requirements. This is enough to support a very large number of cells.
/// The standard capacity is chosen as the fast-path for allocation since
/// pages of standard capacity use a pooled allocator instead of single-use
/// mmaps.
pub const std_capacity: Capacity = .{
    .cols = 215,
    .rows = 215,
    .styles = 128,
    .grapheme_bytes = if (builtin.is_test) 512 else 8192,
};

/// The size of this page.
pub const Size = struct {
    cols: size.CellCountInt,
    rows: size.CellCountInt,
};

/// Capacity of this page.
///
/// This capacity can be maxed out (every field max) and still fit
/// within a 64-bit memory space. If you need more than this, you will
/// need to split data across separate pages.
///
/// For 32-bit systems, it is possible to overflow the addressable
/// space and this is something we still need to address in the future
/// likely by limiting the maximum capacity on 32-bit systems further.
pub const Capacity = struct {
    /// Number of columns and rows we can know about.
    cols: size.CellCountInt,
    rows: size.CellCountInt,

    /// Number of unique styles that can be used on this page.
    styles: size.StyleCountInt = 16,

    /// Number of bytes to allocate for the hyperlink set, which holds
    /// the unique hyperlinks on the page. Note that the amount of data
    /// used for hyperlinks in total is more than this because hyperlinks
    /// use string data as well as a small amount of lookup metadata.
    /// This number is a rough approximation.
    hyperlink_bytes: size.HyperlinkCountInt = hyperlink_bytes_default,

    /// Number of cells with a hyperlink that the hyperlink map can hold.
    /// This is independent of `hyperlink_bytes`: a page can have a few
    /// unique hyperlinks on many cells or many hyperlinks on a few.
    hyperlink_cells: size.HyperlinkCountInt = hyperlink_cells_default,

    /// Number of bytes to allocate for grapheme data.
    grapheme_bytes: size.GraphemeBytesInt = grapheme_bytes_default,

    /// Number of bytes to allocate for strings.
    string_bytes: size.StringBytesInt = string_bytes_default,

    /// The changes to make in `adjust`. Fields left as null are unchanged.
    pub const Adjustment = struct {
        /// The new number of columns. The number of rows changes to fit.
        cols: ?size.CellCountInt = null,
    };

    /// Returns the maximum number of columns that can be used with this
    /// capacity while still fitting at least one row. Returns null if even
    /// a single column cannot fit (which would indicate an unusable capacity).
    ///
    /// Note that this is the maximum number of columns that never increases
    /// the amount of memory the original capacity will take. If you modify
    /// the original capacity to add rows, then you can fit more columns.
    pub fn maxCols(self: Capacity) ?size.CellCountInt {
        const available = self.availableBytesForGrid();

        // A single row's header occupies a whole cell-aligned region
        // ahead of the cells. If we can't even fit that, return null.
        const row_region = alignForward(usize, @sizeOf(Row), cells_align);
        if (available <= row_region) return null;

        // We do the math of how many columns we can fit in the remaining
        // bytes ignoring the metadata of a row.
        const max_cols = (available - row_region) / @sizeOf(Cell);

        // Clamp to CellCountInt max
        return @min(std.math.maxInt(size.CellCountInt), max_cols);
    }

    /// Returns a copy of this capacity with the requested changes applied,
    /// without making the page use any more memory.
    ///
    /// Changing the number of columns changes how much memory each row
    /// needs. To stay within the original memory size, `adjust` changes the
    /// number of rows to match. Wider pages fit fewer rows and narrower pages
    /// fit more. All other fields, such as `styles`, are left unchanged.
    ///
    /// The result never uses more memory than the original, but it can use
    /// less. This happens for two reasons:
    ///
    ///   - Only whole rows are counted. Leftover memory that is too small
    ///     for one more row goes unused.
    ///   - The number of rows is capped at `maxInt(size.CellCountInt)`.
    ///     Narrowing a very wide page can free enough memory for more rows
    ///     than a page can hold. The extra memory goes unused.
    ///
    /// Returns `error.OutOfMemory` if not even one row of the requested
    /// width fits. Use `maxCols` to find the widest column count that fits.
    ///
    /// Example:
    ///
    ///     const cap: Capacity = .{ .cols = 80, .rows = 24 };
    ///
    ///     // More columns per row means fewer rows fit.
    ///     const wide = try cap.adjust(.{ .cols = 160 });
    ///     assert(wide.cols == 160);
    ///     assert(wide.rows < 24);
    ///
    ///     // Too many columns for even one row is an error.
    ///     const max = cap.maxCols().?;
    ///     _ = cap.adjust(.{ .cols = max + 1 }) catch |err| {
    ///         assert(err == error.OutOfMemory);
    ///     };
    pub fn adjust(self: Capacity, req: Adjustment) Allocator.Error!Capacity {
        var adjusted = self;
        if (req.cols) |cols| {
            adjusted.cols = cols;
            adjusted = adjusted.fitRows(Page.layout(self).total_size) orelse
                return error.OutOfMemory;
        }

        return adjusted;
    }

    /// Returns a copy of this capacity with as many rows as fit in
    /// `total_size` bytes, or null if not even one row fits.
    ///
    /// All other fields are unchanged. The memory left for rows is
    /// `total_size` minus what the rest of the page needs (styles,
    /// graphemes, and so on), so the result can have more or fewer rows
    /// than this capacity. It never has more than
    /// `maxInt(size.CellCountInt)` rows.
    pub fn fitRows(self: Capacity, total_size: usize) ?Capacity {
        const meta_size = Page.MetaLayout.init(self).total_size;
        if (meta_size >= total_size) return null;

        // The size per row is:
        //   - The row metadata itself
        //   - The cells per row (n=cols)
        const bytes_per_row: usize = @sizeOf(Row) + @sizeOf(Cell) * @as(usize, self.cols);

        // A page can't hold more than maxInt(CellCountInt) rows, so cap
        // the count here. Using fewer rows than would fit is always safe
        // because it only makes the page smaller.
        var rows: usize = @min(
            (total_size - meta_size) / bytes_per_row,
            std.math.maxInt(size.CellCountInt),
        );

        // The cell array is aligned to a cache line, so the padding
        // between the row headers and the cells depends on the row
        // count. Trim rows until the layout fits. The padding is less
        // than a cache line so this takes a handful of iterations at
        // most.
        var fitted = self;
        while (rows > 0) : (rows -= 1) {
            fitted.rows = @intCast(rows);
            if (Page.layout(fitted).total_size <= total_size) return fitted;
        }

        return null;
    }

    /// Computes the number of bytes available for the row headers and
    /// cells in the page: the page size minus the metadata block.
    fn availableBytesForGrid(self: Capacity) usize {
        const total_size = Page.layout(self).total_size;
        const meta_size = Page.MetaLayout.init(self).total_size;

        // Find the latest aligned offset where the metadata fits.
        // The grid can use all bytes before this offset.
        return std.mem.alignBackward(
            usize,
            total_size - meta_size,
            Page.MetaLayout.alignment,
        );
    }
};

pub const Row = packed struct(u64) {
    /// The cells in the row offset from the page.
    cells: Offset(Cell),

    /// True if this row is soft-wrapped. The first cell of the next
    /// row is a continuation of this row.
    wrap: bool = false,

    /// True if the previous row to this one is soft-wrapped and
    /// this row is a continuation of that row.
    wrap_continuation: bool = false,

    /// True if any of the cells in this row have multi-codepoint
    /// grapheme clusters. If this is true, some fast paths are not
    /// possible because erasing for example may need to clear existing
    /// grapheme data.
    grapheme: bool = false,

    /// True if any of the cells in this row have a ref-counted style.
    /// This can have false positives but never a false negative. Meaning:
    /// this will be set to true the first time a style is used, but it
    /// will not be set to false if the style is no longer used, because
    /// checking for that condition is too expensive.
    ///
    /// Why have this weird false positive flag at all? This makes VT operations
    /// that erase cells (such as insert lines, delete lines, erase chars,
    /// etc.) MUCH MUCH faster in the case that the row was never styled.
    /// At the time of writing this, the speed difference is around 4x.
    styled: bool = false,

    /// True if any of the cells in this row are part of a hyperlink.
    /// This is similar to styled: it can have false positives but never
    /// false negatives. This is used to optimize hyperlink operations.
    hyperlink: bool = false,

    /// The semantic prompt state for this row.
    ///
    /// This is ONLY meant to note if there are ANY cells in this
    /// row that are part of a prompt. This is an optimization for more
    /// efficiently implementing jump-to-prompt operations.
    ///
    /// This may contain false positives but never false negatives. If
    /// this is set, you should still check individual cells to see if they
    /// have prompt semantics.
    semantic_prompt: SemanticPrompt = .none,

    /// True if this row contains a virtual placeholder for the Kitty
    /// graphics protocol. (U+10EEEE)
    // Note: We keep this as memory-using even if the kitty graphics
    // feature is disabled because we want to keep our padding and
    // everything throughout the same.
    kitty_virtual_placeholder: bool = false,

    /// True if this row is dirty and requires a redraw. This is set to true
    /// by any operation that modifies the row's contents or position, and
    /// consumers of the page are expected to clear it when they redraw.
    ///
    /// Dirty status is only ever meant to convey that one or more cells in
    /// the row have changed visually. A cell which changes in a way that
    /// doesn't affect the visual representation may not be marked as dirty.
    ///
    /// Dirty tracking may have false positives but should never have false
    /// negatives. A false negative would result in a visual artifact on the
    /// screen.
    dirty: bool = false,

    /// Exclusive upper bound on the row's nonzero cells.
    /// Every cell at or right of the extent is the zero cell (no text,
    /// style, or background color). A row whose extent is 0 is blank (see
    /// `isBlank`) and also has no managed memory.
    ///
    /// The extent may be larger than needed, up to the column count, but
    /// must never be smaller. `Page.verifyIntegrity` checks this. The
    /// default of 0 matches zeroed memory, so a row in a new page starts
    /// blank. It is lowered only by code that zeroes the cells it
    /// excludes (`Page.resetRow`, or `Page.clearCells` with a zero blank
    /// cell) or by copying a row.
    ///
    /// Any code that writes cells must raise it to cover them, usually
    /// with `markWritten`. Otherwise `Screen.clearRows` may skip the row
    /// and leave the old content on screen.
    ///
    /// ```zig
    /// cells[x] = new_cell;
    /// row.markWritten(x + 1); // dirty = true, extent >= x + 1
    /// ```
    ///
    /// `Screen.clearRows` skips blank rows and does not mark them dirty.
    /// Their cells don't change, and the metadata it resets (wrap and
    /// semantic prompt state) doesn't change how the row looks.
    /// `Screen.clearCells` (and so EL and ECH) leaves cells at or right of
    /// the extent alone, and the emptiness scans in `PageList.scrollClear`
    /// and `PageList.trimTrailingBlankRows` don't read them.
    extent: u16 = 0,

    _padding: u7 = 0,

    /// The semantic prompt state of the row. See `semantic_prompt`.
    pub const SemanticPrompt = enum(u2) {
        /// No prompt cells in this row.
        none = 0,
        /// Prompt cells exist in this row and this is a primary prompt
        /// line. A primary prompt line is one that is not a continuation
        /// and is the beginning of a prompt.
        prompt = 1,
        /// Prompt cells exist in this row that had k=c set (continuation)
        /// line. This is used as a way to detect when a line should
        /// be considered part of some prior prompt. If no prior prompt
        /// is found, the last (most historical) prompt continuation line is
        /// considered the prompt.
        prompt_continuation = 2,

        /// Returns the mark for a row that holds cells from rows marked
        /// `self` and `other`, such as after a partial row move inside
        /// left and right margins. The order doesn't matter.
        ///
        /// ```zig
        /// dst_row.semantic_prompt = dst_row.semantic_prompt.combine(
        ///     src_row.semantic_prompt,
        /// );
        /// ```
        ///
        /// `.prompt` wins over `.prompt_continuation`, which wins over
        /// `.none`. A wrong start only adds a stop when jumping between
        /// prompts, but a wrong continuation would skip a prompt.
        pub fn combine(
            self: SemanticPrompt,
            other: SemanticPrompt,
        ) SemanticPrompt {
            if (self == .prompt or other == .prompt) return .prompt;
            if (self == .prompt_continuation or
                other == .prompt_continuation) return .prompt_continuation;
            return .none;
        }
    };

    /// The backing integer of this packed struct. Prefer this over
    /// hardcoding the integer type so that code is resilient to the
    /// size changing.
    pub const Backing = @typeInfo(Row).@"struct".backing_integer.?;

    /// C ABI type.
    pub const C = u64;

    /// Returns this row as a C ABI value.
    pub fn cval(self: Row) C {
        return @bitCast(self);
    }

    /// Mark the row dirty and raise its extent to at least `end`. Call
    /// this after writing cells left of `end`.
    ///
    /// This is equivalent to `dirty = true` and raising `extent`, but
    /// does a single load and store of the row instead of two. The
    /// difference is measurable when printing text.
    pub inline fn markWritten(self: *Row, end: usize) void {
        var row = self.*;
        row.dirty = true;
        row.extent = @max(row.extent, @as(u16, @intCast(end)));
        self.* = row;
    }

    /// Lower the extent to `x`, which must not be above it. Call this
    /// when zeroing every cell from `x` to the extent.
    pub inline fn markZeroFrom(self: *Row, x: usize) void {
        assert(x <= self.extent);
        self.extent = @intCast(x);
    }

    /// True if the row is known to contain only zero cells and no
    /// managed memory.
    pub inline fn isBlank(self: Row) bool {
        return self.extent == 0;
    }

    /// Returns true if this row has any managed memory outside of the
    /// row structure (graphemes, styles, etc.)
    pub inline fn managedMemory(self: Row) bool {
        // Ordered on purpose for likelihood.
        return self.styled or self.hyperlink or self.grapheme;
    }

    /// Reset all row metadata to the default state, preserving only
    /// the cells offset and extent, and mark the row dirty. This is a
    /// single 8-byte store.
    ///
    /// This must be applied to any row whose storage is recycled as a
    /// blank row or retired into unused page capacity, in addition to
    /// clearing its cells (in either order; this doesn't touch cell
    /// memory). See Page.resetRow, which does both, for details. This
    /// exists separately for callers that clear the cells in a
    /// specialized way (e.g. filling with a background-colored blank
    /// cell rather than zeroing).
    ///
    /// Asserts that the row has no managed memory: releasing that is
    /// the cell-clearing side's job and must happen while the flags
    /// are still accurate.
    pub inline fn reset(self: *Row) void {
        assert(!self.managedMemory());
        self.* = .{
            .cells = self.cells,
            .dirty = true,
            .extent = self.extent,
        };
    }
};

/// A cell represents a single terminal grid cell.
///
/// The zero value of this struct must be a valid cell representing empty,
/// since we zero initialize the backing memory for a page.
pub const Cell = packed struct(u64) {
    /// The content tag dictates the active tag in content and possibly
    /// some other behaviors.
    content_tag: ContentTag = .codepoint,

    /// The content of the cell. This is a union based on content_tag.
    content: packed union {
        /// The codepoint that this cell contains. If `grapheme` is false,
        /// then this is the only codepoint in the cell. If `grapheme` is
        /// true, then this is the first codepoint in the grapheme cluster.
        codepoint: packed struct(u24) {
            data: u21,
            _pad: u3 = 0,
        },

        /// The content is an empty cell with a background color.
        color_palette: packed struct(u24) {
            data: u8,
            _pad: u16 = 0,
        },
        color_rgb: RGB,
    } = .{ .codepoint = .{ .data = 0 } },

    /// The style ID to use for this cell within the style map. Zero
    /// is always the default style so no lookup is required.
    style_id: StyleId = 0,

    /// The wide property of this cell, for wide characters. Characters in
    /// a terminal grid can only be 1 or 2 cells wide. A wide character
    /// is always next to a spacer. This is used to determine both the width
    /// and spacer properties of a cell.
    wide: Wide = .narrow,

    /// Whether this was written with the protection flag set.
    protected: bool = false,

    /// Whether this cell is a hyperlink. If this is true then you must
    /// look up the hyperlink ID in the page hyperlink_map and the ID in
    /// the hyperlink_set to get the actual hyperlink data.
    hyperlink: bool = false,

    /// The semantic type of the content of this cell. This is used
    /// by the semantic prompt (OSC 133) set of sequences to understand
    /// boundary points for content.
    semantic_content: SemanticContent = .output,

    _padding: u16 = 0,

    pub const ContentTag = enum(u2) {
        /// A single codepoint, could be zero to be empty cell.
        codepoint = 0,

        /// A codepoint that is part of a multi-codepoint grapheme cluster.
        /// The codepoint tag is active in content, but also expect more
        /// codepoints in the grapheme data.
        codepoint_grapheme = 1,

        /// The cell has no text but only a background color. This is an
        /// optimization so that cells with only backgrounds don't take up
        /// style map space and also don't require a style map lookup.
        bg_color_palette = 2,
        bg_color_rgb = 3,
    };

    pub const RGB = packed struct {
        r: u8,
        g: u8,
        b: u8,
    };

    pub const Wide = enum(u2) {
        /// Not a wide character, cell width 1.
        narrow = 0,

        /// Wide character, cell width 2.
        wide = 1,

        /// Spacer after wide character. Do not render.
        spacer_tail = 2,

        /// Spacer at the end of a soft-wrapped line to indicate that a wide
        /// character is continued on the next line.
        spacer_head = 3,
    };

    pub const SemanticContent = enum(u2) {
        /// Regular output content, such as command output.
        output = 0,

        /// Content that is part of user input, such as the command
        /// to execute at a prompt.
        input = 1,

        /// Content that is part of prompt emitted by the interactive
        /// application, such as "user@host >"
        prompt = 2,
    };

    /// Metadata for the C representation. All physical bit offsets and
    /// widths are reflected from Cell.
    pub const CLayout = lib.Packed(Cell, .{ .fields = .{
        .content_tag = .{ .type_name = "GhosttyCellContentTag" },
        .content = .{ .encoding = .{ .tagged_union = lib.PackedTaggedUnion(
            Cell,
            .content,
            .content_tag,
            .{ .arms = .{
                .codepoint = .{ .codepoint = lib.Packed(
                    @FieldType(@FieldType(Cell, "content"), "codepoint"),
                    .{ .fields = .{
                        .data = .{ .name = "codepoint" },
                        ._pad = .{ .omit = true },
                    } },
                ) },
                .codepoint_grapheme = .{ .codepoint = lib.Packed(
                    @FieldType(@FieldType(Cell, "content"), "codepoint"),
                    .{ .fields = .{
                        .data = .{ .name = "codepoint" },
                        ._pad = .{ .omit = true },
                    } },
                ) },
                .bg_color_palette = .{ .color_palette = lib.Packed(
                    @FieldType(@FieldType(Cell, "content"), "color_palette"),
                    .{ .fields = .{
                        .data = .{
                            .name = "index",
                            .type_name = "GhosttyColorPaletteIndex",
                        },
                        ._pad = .{ .omit = true },
                    } },
                ) },
                .bg_color_rgb = .{ .color_rgb = lib.Packed(
                    @FieldType(@FieldType(Cell, "content"), "color_rgb"),
                    .{},
                ) },
            } },
        ) } },
        .style_id = .{ .type_name = "GhosttyStyleId" },
        .wide = .{ .type_name = "GhosttyCellWide" },
        .semantic_content = .{ .type_name = "GhosttyCellSemanticContent" },
        ._padding = .{ .omit = true },
    } });

    /// The backing integer of this packed struct. Prefer this over
    /// hardcoding the integer type so that code is resilient to the
    /// size changing.
    pub const Backing = @typeInfo(Cell).@"struct".backing_integer.?;

    /// C ABI type.
    pub const C = u64;

    /// Returns this cell as a C ABI value.
    pub fn cval(self: Cell) C {
        return @bitCast(self);
    }

    /// Helper to make a cell that just has a codepoint.
    pub fn init(cp: u21) Cell {
        // We have to use this bitCast here to ensure that our memory is
        // zeroed. Otherwise, the content below will leave some uninitialized
        // memory in the packed union. Valgrind verifies this.
        var cell: Cell = @bitCast(@as(u64, 0));
        cell.content_tag = .codepoint;
        cell.content = .{ .codepoint = .{ .data = cp } };
        return cell;
    }

    pub inline fn isZero(self: Cell) bool {
        return @as(u64, @bitCast(self)) == 0;
    }

    /// Set every cell to the zero cell. Most clears are short, and a few
    /// stores are quicker than a call to memset for those.
    pub inline fn zeroAll(cells: []Cell) void {
        const words: []u64 = @ptrCast(cells);
        switch (words.len) {
            0 => {},
            1 => words[0] = 0,
            // Two 16-byte stores, overlapping for 2 or 3 cells.
            2...4 => {
                words[0..2].* = @splat(0);
                words[words.len - 2 ..][0..2].* = @splat(0);
            },
            // Two 32-byte stores, overlapping for 5 to 7 cells.
            5...8 => {
                words[0..4].* = @splat(0);
                words[words.len - 4 ..][0..4].* = @splat(0);
            },
            else => @memset(words, 0),
        }
    }

    /// Returns true if this cell represents a cell with text to render.
    ///
    /// Cases this returns false:
    ///   - Cell text is blank
    ///   - Cell is styled but only with a background color and no text
    ///   - Cell has a unicode placeholder for Kitty graphics protocol
    pub inline fn hasText(self: Cell) bool {
        return switch (self.content_tag) {
            .codepoint,
            .codepoint_grapheme,
            => self.content.codepoint.data != 0,

            .bg_color_palette,
            .bg_color_rgb,
            => false,
        };
    }

    pub inline fn codepoint(self: Cell) u21 {
        return switch (self.content_tag) {
            .codepoint,
            .codepoint_grapheme,
            => self.content.codepoint.data,

            .bg_color_palette,
            .bg_color_rgb,
            => 0,
        };
    }

    /// The width in grid cells that this cell takes up.
    pub inline fn gridWidth(self: Cell) u2 {
        return switch (self.wide) {
            .narrow, .spacer_head, .spacer_tail => 1,
            .wide => 2,
        };
    }

    pub inline fn hasStyling(self: Cell) bool {
        return self.style_id != stylepkg.default_id;
    }

    /// Returns true if the cell has no text or styling.
    pub fn isEmpty(self: Cell) bool {
        return switch (self.content_tag) {
            .codepoint,
            .codepoint_grapheme,
            => self.isBlank(),

            .bg_color_palette,
            .bg_color_rgb,
            => false,
        };
    }

    /// Like isEmpty, but a cell with only a background color is blank.
    /// Wide spacers are meaningful, so they are never blank.
    pub fn isBlank(self: Cell) bool {
        return !self.hasText() and self.wide == .narrow;
    }

    pub inline fn hasGrapheme(self: Cell) bool {
        return self.content_tag == .codepoint_grapheme;
    }

    /// The bit of `content_tag` that is set for the two background color
    /// tags and clear for the two codepoint tags.
    const bg_tag_bit: Backing = bg: {
        assert(@backingInt(ContentTag.codepoint) & 2 == 0);
        assert(@backingInt(ContentTag.codepoint_grapheme) & 2 == 0);
        assert(@backingInt(ContentTag.bg_color_palette) & 2 != 0);
        assert(@backingInt(ContentTag.bg_color_rgb) & 2 != 0);
        break :bg @as(Backing, 2) << @bitOffsetOf(Cell, "content_tag");
    };

    /// The codepoint bits of `content`. For the background color tags
    /// these bits hold color data instead.
    const codepoint_bits: Backing = fieldMask(Cell, &.{"content.codepoint.data"});

    /// A cell is not empty (see `isEmpty`) exactly when one of these
    /// bits is set: a background color tag, a codepoint, or any wide
    /// state other than narrow.
    const non_empty_bits: Backing = bg_tag_bit | codepoint_bits |
        fieldMask(Cell, &.{"wide"});

    /// Cells checked at once by the group loops below.
    const any_group_len = 8;
    const AnyGroup = @Vector(any_group_len, Backing);

    /// Returns true if the set of cells has text in it.
    ///
    /// This is the same as calling `hasText` on each cell, but checks
    /// a group of cells at a time. The OR of a group's raw bits answers
    /// most groups without looking at single cells: with no codepoint
    /// bits set, no cell has text; with codepoint bits set and no
    /// background color tag in the group, some codepoint cell has a
    /// non-zero codepoint, which is text. Only a group mixing background
    /// color cells with codepoint bits is checked cell by cell.
    pub fn hasTextAny(cells: []const Cell) bool {
        var i: usize = 0;
        while (i + any_group_len <= cells.len) : (i += any_group_len) {
            const group: AnyGroup = @bitCast(cells[i..][0..any_group_len].*);
            const bits = @reduce(.Or, group);
            if (bits & codepoint_bits == 0) continue;
            if (bits & bg_tag_bit == 0) return true;
            for (cells[i..][0..any_group_len]) |cell| {
                if (cell.hasText()) return true;
            }
        }

        for (cells[i..]) |cell| {
            if (cell.hasText()) return true;
        }

        return false;
    }

    /// Returns true if every cell in the set is empty (see `isEmpty`).
    ///
    /// This is the same as calling `isEmpty` on each cell, but is exact
    /// on the OR of the cells' raw bits (see `non_empty_bits`), so it
    /// needs no per-cell branch and checks a group of cells at a time.
    pub fn isEmptyAll(cells: []const Cell) bool {
        var i: usize = 0;
        while (i + any_group_len <= cells.len) : (i += any_group_len) {
            const group: AnyGroup = @bitCast(cells[i..][0..any_group_len].*);
            if (@reduce(.Or, group) & non_empty_bits != 0) return false;
        }

        var bits: Backing = 0;
        for (cells[i..]) |cell| bits |= @as(Backing, @bitCast(cell));
        return bits & non_empty_bits == 0;
    }
};

/// Returns a mask with all bits set for the given fields of the packed
/// struct T, used for masked compares of raw backing-integer values
/// (e.g. `Row.Backing`, `Cell.Backing`). This is an implementation
/// detail of `Mask`, which is the public API built on top of this.
///
/// A field may be a dot-separated path (e.g. "content.codepoint.data")
/// to cover only a nested field of a packed struct or packed union
/// member. This allows a mask to be more precise than a whole
/// top-level field, e.g. covering the codepoint bits of a cell without
/// its padding.
fn fieldMask(
    comptime T: type,
    comptime fields: []const []const u8,
) @typeInfo(T).@"struct".backing_integer.? {
    // Backing int of the packed struct
    const Int = @typeInfo(T).@"struct".backing_integer.?;

    comptime var mask: Int = 0;
    inline for (fields) |path| {
        // Walk the path to find the total bit offset and the type of
        // the (possibly nested) field.
        comptime var offset = 0;
        comptime var Field = T;
        comptime var it = std.mem.splitScalar(u8, path, '.');
        inline while (comptime it.next()) |name| {
            offset += switch (@typeInfo(Field)) {
                .@"struct" => @bitOffsetOf(Field, name),

                // Packed union members all share bit offset zero.
                .@"union" => |u| offset: {
                    comptime assert(u.layout == .@"packed");
                    break :offset 0;
                },

                else => @compileError("invalid field path: " ++ path),
            };
            Field = @FieldType(Field, name);
        }

        // The type that fits all the bits we need to set.
        const Ones = @Int(.unsigned, @bitSizeOf(Field));

        // Mask out the ones
        mask |= @as(Int, std.math.maxInt(Ones)) << offset;
    }

    return mask;
}

/// A comptime-generated helper for classifying and comparing packed
/// struct values (e.g. Row, Cell) in bulk, using masked compares of
/// their raw backing integers.
///
/// Masked compares are the key to making bulk row/cell processing fast.
/// Rows and cells are small packed structs specifically so that a single
/// integer load observes every field at once. A masked compare can then
/// answer a multi-field question with one AND and one compare, instead
/// of extracting and branching on each field individually (each packed
/// field access compiles to its own shift/mask). Just as importantly,
/// the integer form vectorizes trivially: `@splat` the mask and expected
/// value, and whole groups of rows or cells can be classified with a
/// few SIMD instructions.
///
/// Some real examples of this in use:
///
///   - Terminal print fast path: a cell can be overwritten by the
///     simple/fast path only if its content tag is a plain codepoint,
///     it has no style, isn't wide, and isn't a hyperlink. Masking
///     with those fields and comparing against a template answers all
///     four questions in one compare per cell.
///
///   - Render state updates: a cell whose masked
///     `{content_tag, style_id}` bits are zero is a plain cell that
///     needs no managed-memory handling, so a vector OR-reduce can
///     skip entire groups of plain cells at once. Similarly, cells
///     whose masked bits equal the first cell's form a run sharing one
///     style, letting the update record one style lookup per run
///     rather than per cell.
///
///   - Dirty scans: OR-reducing groups of rows against the `dirty`
///     field mask finds whether any row in the group needs a rebuild
///     without touching each row's flag individually.
///
/// T is the packed struct type, fields are the fields covered by the
/// mask, and group_len is the number of values processed at once by
/// the group (vectorized) operations. Callers typically scan a slice
/// with the group operations and fall back to the scalar variants for
/// the remainder and for pinpointing values within a matched group.
pub fn Mask(
    comptime T: type,
    comptime fields: []const []const u8,
    comptime group_len_param: comptime_int,
) type {
    return struct {
        const Backing = @typeInfo(T).@"struct".backing_integer.?;
        const mask: Backing = fieldMask(T, fields);

        /// The number of values processed at once by group operations.
        pub const group_len = group_len_param;

        /// A group of raw values for the vectorized operations.
        const Group = @Vector(group_len, Backing);

        /// Load a group of values from the slice starting at index i.
        /// Asserts that at least group_len values are available.
        inline fn load(values: []const T, i: usize) Group {
            return @bitCast(values[i..][0..group_len].*);
        }

        /// Returns the raw backing bits of a single value.
        inline fn bits(v: T) Backing {
            return @bitCast(v);
        }

        /// Returns the masked bits of a single value: the bits of the
        /// masked fields with all other fields zeroed. Use this to
        /// build the expected value for the eql functions.
        pub inline fn pattern(v: T) Backing {
            return bits(v) & mask;
        }

        /// Returns the backing bits of a single value with the masked
        /// fields zeroed: the complement of `pattern`. Use this to
        /// compare values while ignoring the masked fields.
        pub inline fn strip(v: T) Backing {
            return bits(v) & ~mask;
        }

        /// Returns true if every value in the group of group_len
        /// values starting at index i matches, where a value matches
        /// when none of the masked fields have any bits set: false
        /// for bools, zero for ints, the zero tag for enums, and so
        /// on. Asserts that at least group_len values are available.
        pub inline fn match(values: []const T, i: usize) bool {
            return @reduce(.Or, load(values, i)) & mask == 0;
        }

        /// Scalar variant of `match` for a single value.
        pub inline fn matchScalar(v: T) bool {
            return bits(v) & mask == 0;
        }

        /// Returns true if the masked fields of every value in the
        /// group of group_len values starting at index i equal the
        /// expected pattern (see `pattern`).
        ///
        /// This is a masked compare: fields outside the mask may vary
        /// freely. Use this to detect runs of values that share the
        /// masked field contents while other fields differ, e.g. a run
        /// of cells with the same style ID but different codepoints.
        pub inline fn eql(
            values: []const T,
            i: usize,
            expected: Backing,
        ) bool {
            assert(expected & ~mask == 0);

            // OR the differences together and check the masked bits once.
            // This takes fewer vector operations on aarch64 and baseline
            // x86-64 than masking and comparing every lane.
            const diff = load(values, i) ^ @as(Group, @splat(expected));
            return @reduce(.Or, diff) & mask == 0;
        }

        /// Scalar variant of `eql` for a single value.
        pub inline fn eqlScalar(v: T, expected: Backing) bool {
            return pattern(v) == expected;
        }

        /// Returns true if any value in the group of group_len values
        /// starting at index i has masked fields equal to the expected
        /// pattern (see `pattern`). This is the "any" counterpart to
        /// `eql`: use it to detect the presence of a specific value
        /// within a group, e.g. a run scan that must stop when it
        /// encounters a sentinel codepoint anywhere in the group.
        pub inline fn eqlAny(
            values: []const T,
            i: usize,
            expected: Backing,
        ) bool {
            const masked = load(values, i) & @as(Group, @splat(mask));
            return @reduce(.Or, masked == @as(Group, @splat(expected)));
        }

        /// Like `eql` but returns the number of leading values whose
        /// masked fields equal the expected pattern, i.e. group_len if
        /// the entire group matches. This is useful for early-exit run
        /// scans that need to pinpoint exactly where a run ends rather
        /// than only whether the whole group matches.
        pub inline fn eqlPrefix(
            values: []const T,
            i: usize,
            expected: Backing,
        ) usize {
            const masked = load(values, i) & @as(Group, @splat(mask));
            const ok = masked == @as(Group, @splat(expected));

            // Test the whole group before extracting the prefix
            // count: turning a vector compare into a scalar bitmask
            // is expensive on some targets (e.g. NEON has no movemask
            // instruction) and run scans overwhelmingly see fully
            // matching groups, so we only pay for the extraction on
            // the final group of a run.
            if (@reduce(.And, ok)) {
                @branchHint(.likely);
                return group_len;
            }

            const ok_bits: @Int(
                .unsigned,
                group_len,
            ) = @bitCast(ok);
            return @ctz(~ok_bits);
        }

        /// Returns the index of the first value at or after i whose masked
        /// fields differ from the expected pattern (see `pattern`), or
        /// values.len if all remaining values match. Unlike `eqlPrefix`,
        /// this returns an index rather than a count, so a scan can
        /// continue from it.
        ///
        /// Runs are often only a value or two long (e.g. syntax
        /// highlighting changes style every few cells), so this checks
        /// the next value on its own before checking whole groups.
        pub inline fn eqlEnd(
            values: []const T,
            i: usize,
            expected: Backing,
        ) usize {
            var end = i;
            if (end < values.len and eqlScalar(values[end], expected)) {
                // The first group starts at the value we just checked
                // instead of the one after it. This checks that value
                // twice, but a run that is a whole number of groups
                // long then ends on a group boundary. Starting after it
                // would leave such a run with a tail of group_len - 1
                // values that are each checked on their own.
                while (values.len - end >= group_len) : (end += group_len) {
                    if (!eql(values, end, expected)) break;
                }

                // If the first group didn't match we still know that
                // the first value did.
                end = @max(end, i + 1);
                while (end < values.len and
                    eqlScalar(values[end], expected)) end += 1;
            }
            return end;
        }
    };
}

test "Mask" {
    const M = Mask(Cell, &.{ "content_tag", "style_id" }, 4);

    const plain: Cell = .init('A');
    var styled: Cell = .init('B');
    styled.style_id = 5;
    var styled2: Cell = .init('C');
    styled2.style_id = 5;
    var other: Cell = .init('D');
    other.style_id = 6;

    // match: plain cells only
    {
        var cells: [4]Cell = .{ plain, plain, plain, plain };
        try testing.expect(M.match(&cells, 0));
        try testing.expect(M.matchScalar(plain));

        cells[2] = styled;
        try testing.expect(!M.match(&cells, 0));
        try testing.expect(!M.matchScalar(styled));
    }

    // eql: runs of matching masked fields, other fields may vary
    {
        const expected = M.pattern(styled);
        var cells: [4]Cell = .{ styled, styled2, styled, styled2 };
        try testing.expect(M.eql(&cells, 0, expected));
        try testing.expect(M.eqlScalar(styled2, expected));

        cells[1] = other;
        try testing.expect(!M.eql(&cells, 0, expected));
        try testing.expect(!M.eqlScalar(other, expected));
    }

    // eqlPrefix: count of leading values matching the pattern
    {
        const expected = M.pattern(styled);
        var cells: [4]Cell = .{ styled, styled2, other, styled };
        try testing.expectEqual(2, M.eqlPrefix(&cells, 0, expected));

        cells[2] = styled;
        try testing.expectEqual(4, M.eqlPrefix(&cells, 0, expected));
    }

    // eqlEnd: end of the run of matching values, across groups
    {
        const expected = M.pattern(styled);
        var cells: [11]Cell = @splat(styled2);
        try testing.expectEqual(11, M.eqlEnd(&cells, 0, expected));
        try testing.expectEqual(11, M.eqlEnd(&cells, 3, expected));
        try testing.expectEqual(11, M.eqlEnd(&cells, 11, expected));

        // Ends within the second group, and in the scalar tail.
        cells[6] = other;
        try testing.expectEqual(6, M.eqlEnd(&cells, 0, expected));
        try testing.expectEqual(6, M.eqlEnd(&cells, 6, expected));
        cells[9] = plain;
        try testing.expectEqual(9, M.eqlEnd(&cells, 7, expected));

        // Ends at the last value of a group that ends with the values.
        cells[6] = styled2;
        cells[9] = styled2;
        cells[10] = other;
        try testing.expectEqual(10, M.eqlEnd(&cells, 3, expected));
    }

    // eqlEnd: every length, start index, and position of the first
    // non-matching value, for a style run and for a plain (zero) run.
    {
        const Case = struct { a: Cell, b: Cell, stop: Cell, expected: M.Backing };
        const cases = [_]Case{
            .{ .a = styled, .b = styled2, .stop = other, .expected = M.pattern(styled) },
            .{ .a = styled, .b = styled2, .stop = plain, .expected = M.pattern(styled) },
            .{ .a = plain, .b = .init('Z'), .stop = styled, .expected = 0 },
        };
        var buf: [3 * M.group_len + 3]Cell = undefined;
        for (cases) |case| for (0..buf.len + 1) |len| {
            // stop == len means every value matches.
            for (0..len + 1) |stop| for (0..len + 1) |i| {
                for (buf[0..len], 0..) |*c, j| c.* = if (j == stop)
                    case.stop
                else if (j % 2 == 0)
                    case.a
                else
                    case.b;

                // Values before i are never looked at.
                const want = if (stop >= i) stop else len;
                try testing.expectEqual(
                    want,
                    M.eqlEnd(buf[0..len], i, case.expected),
                );
            };
        };
    }

    // strip: compare values while ignoring the masked fields
    {
        var styled_other: Cell = .init('B');
        styled_other.style_id = 6;
        try testing.expectEqual(M.strip(styled), M.strip(styled_other));
        try testing.expect(M.strip(styled) != M.strip(styled2));
    }

    // eqlAny: presence of a matching value anywhere in the group
    {
        const expected = M.pattern(styled);
        var cells: [4]Cell = .{ plain, plain, plain, plain };
        try testing.expect(!M.eqlAny(&cells, 0, expected));

        cells[2] = styled;
        try testing.expect(M.eqlAny(&cells, 0, expected));

        // Masked compare: same masked fields with a different
        // codepoint still matches.
        cells[2] = styled2;
        try testing.expect(M.eqlAny(&cells, 0, expected));
    }
}

test "Mask nested field path" {
    // Mask only the codepoint data bits of the content field, not
    // the padding next to it or any other field.
    const M = Mask(Cell, &.{"content.codepoint.data"}, 4);

    const a: Cell = .init('A');
    var b: Cell = .init('A');
    b.style_id = 5;
    b.wide = .wide;
    const c: Cell = .init('C');

    // Same codepoint matches regardless of other fields.
    const expected = M.pattern(a);
    try testing.expect(M.eqlScalar(b, expected));
    try testing.expect(!M.eqlScalar(c, expected));

    // The mask must cover exactly the codepoint data bits.
    const cp_offset = @bitOffsetOf(Cell, "content");
    try testing.expectEqual(
        @as(u64, std.math.maxInt(u21)) << cp_offset,
        comptime fieldMask(Cell, &.{"content.codepoint.data"}),
    );

    // Group variants
    {
        var cells: [4]Cell = .{ a, b, a, b };
        try testing.expect(M.eql(&cells, 0, expected));
        try testing.expect(M.eqlAny(&cells, 0, expected));

        cells[1] = c;
        try testing.expect(!M.eql(&cells, 0, expected));
        try testing.expect(M.eqlAny(&cells, 0, expected));

        const none: [4]Cell = .{ c, c, c, c };
        try testing.expect(!M.eqlAny(&none, 0, expected));
    }
}

// Uncomment this when you want to do some math.
// test "Page size calculator" {
//     const total_size = alignForward(
//         usize,
//         Page.layout(.{
//             .cols = 250,
//             .rows = 250,
//             .styles = 128,
//             .grapheme_bytes = 1024,
//         }).total_size,
//         std.heap.page_size_min,
//     );
//
//     std.log.warn("total_size={} pages={}", .{
//         total_size,
//         total_size / std.heap.page_size_min,
//     });
// }
//
// test "Page std size" {
//     // We want to ensure that the standard capacity is what we
//     // expect it to be. Changing this is fine but should be done with care
//     // so we fail a test if it changes.
//     const total_size = Page.layout(std_capacity).total_size;
//     try testing.expectEqual(@as(usize, 524_288), total_size); // 512 KiB
//     //const pages = total_size / std.heap.page_size_min;
// }

test "Page.layout can take a maxed capacity" {
    // Our intention is for a maxed-out capacity to always fit
    // within a page layout without triggering runtime safety on any
    // overflow. This simplifies some of our handling downstream of the
    // call (relevant to: https://github.com/ghostty-org/ghostty/issues/10258)
    var cap: Capacity = undefined;
    inline for (@typeInfo(Capacity).@"struct".field_names, @typeInfo(Capacity).@"struct".field_types) |field, field_type| {
        @field(cap, field) = std.math.maxInt(field_type);
    }

    // Note that a max capacity will exceed our max_page_size so we
    // can't init a page with it, but it should layout.
    _ = Page.layout(cap);
}

test "Cell is zero by default" {
    const cell = Cell.init(0);
    const cell_int: u64 = @bitCast(cell);
    try std.testing.expectEqual(@as(u64, 0), cell_int);

    // The zero value should be output type for semantic content.
    // This is very important for our assumptions elsewhere.
    try std.testing.expectEqual(Cell.SemanticContent.output, cell.semantic_content);
}

test "Cell hasTextAny and isEmptyAll match the per-cell checks" {
    // Each case the bulk checks must tell apart. Every pair is tried at
    // every two positions of every row length up to past two groups, so
    // pairs share a group, sit in different groups, or sit in the tail.
    const cases = [_]Cell{
        .{},
        .{ .style_id = 7 }, // styled but empty
        .init('A'),
        .{ .content_tag = .codepoint, .content = .{ .codepoint = .{ .data = 'A' } }, .wide = .wide },
        .{ .content_tag = .codepoint_grapheme, .content = .{ .codepoint = .{ .data = 'e' } } },
        .{ .content_tag = .codepoint_grapheme }, // grapheme tag, no codepoint
        .{ .wide = .spacer_tail }, // not empty, no text
        .{ .wide = .spacer_head }, // not empty, no text
        .{ .content_tag = .bg_color_palette }, // color bits all zero
        .{ .content_tag = .bg_color_rgb, .content = .{ .color_rgb = .{ .r = 0xff, .g = 0xff, .b = 0xff } } },
        .{ .protected = true, .hyperlink = true }, // flags only
    };

    try testing.expect(!Cell.hasTextAny(&.{}));
    try testing.expect(Cell.isEmptyAll(&.{}));

    var row: [19]Cell = undefined;
    for (1..row.len + 1) |len| {
        for (0..len) |i| for (0..len) |j| for (cases) |a| for (cases) |b| {
            @memset(row[0..len], .{});
            row[i] = a;
            row[j] = b;

            var text = false;
            var empty = true;
            for (row[0..len]) |cell| {
                text = text or cell.hasText();
                empty = empty and cell.isEmpty();
            }
            try testing.expectEqual(text, Cell.hasTextAny(row[0..len]));
            try testing.expectEqual(empty, Cell.isEmptyAll(row[0..len]));
        };
    }
}

test "Page capacity adjust cols down" {
    const original = std_capacity;
    const original_size = Page.layout(original).total_size;
    const adjusted = try original.adjust(.{ .cols = original.cols / 2 });
    const adjusted_size = Page.layout(adjusted).total_size;
    try testing.expectEqual(original_size, adjusted_size);
    // If we layout a page with 1 more row and it's still the same size
    // then adjust is not producing enough rows.
    var bigger = adjusted;
    bigger.rows += 1;
    const bigger_size = Page.layout(bigger).total_size;
    try testing.expect(bigger_size > original_size);
}

test "Page capacity adjust cols down to 1" {
    const original = std_capacity;
    const original_size = Page.layout(original).total_size;
    const adjusted = try original.adjust(.{ .cols = 1 });
    const adjusted_size = Page.layout(adjusted).total_size;
    try testing.expectEqual(original_size, adjusted_size);
    // If we layout a page with 1 more row and it's still the same size
    // then adjust is not producing enough rows.
    var bigger = adjusted;
    bigger.rows += 1;
    const bigger_size = Page.layout(bigger).total_size;
    try testing.expect(bigger_size > original_size);
}

test "Page capacity adjust cols up" {
    const original = std_capacity;
    const original_size = Page.layout(original).total_size;
    const adjusted = try original.adjust(.{ .cols = original.cols * 2 });
    const adjusted_size = Page.layout(adjusted).total_size;
    try testing.expectEqual(original_size, adjusted_size);
    // If we layout a page with 1 more row and it's still the same size
    // then adjust is not producing enough rows.
    var bigger = adjusted;
    bigger.rows += 1;
    const bigger_size = Page.layout(bigger).total_size;
    try testing.expect(bigger_size > original_size);
}

test "Page capacity adjust cols sweep" {
    var cap = std_capacity;
    const original_cols = cap.cols;
    const original_size = Page.layout(cap).total_size;
    for (1..original_cols * 2) |c| {
        cap = try cap.adjust(.{ .cols = @as(u16, @intCast(c)) });
        const adjusted_size = Page.layout(cap).total_size;
        try testing.expectEqual(original_size, adjusted_size);
        // If we layout a page with 1 more row and it's still the same size
        // then adjust is not producing enough rows.
        var bigger = cap;
        bigger.rows += 1;
        const bigger_size = Page.layout(bigger).total_size;
        try testing.expect(bigger_size > original_size);
    }
}

test "Page capacity adjust cols too high" {
    const original = std_capacity;
    try testing.expectError(
        error.OutOfMemory,
        original.adjust(.{ .cols = std.math.maxInt(size.CellCountInt) }),
    );
}

test "Capacity maxCols basic" {
    const cap = std_capacity;
    const max = cap.maxCols().?;

    // maxCols should be >= current cols (since current capacity is valid)
    try testing.expect(max >= cap.cols);

    // Adjusting to maxCols should succeed with at least 1 row
    const adjusted = try cap.adjust(.{ .cols = max });
    try testing.expect(adjusted.rows >= 1);

    // Adjusting to maxCols + 1 should fail
    try testing.expectError(
        error.OutOfMemory,
        cap.adjust(.{ .cols = max + 1 }),
    );
}

test "Capacity maxCols preserves total size" {
    const cap = std_capacity;
    const original_size = Page.layout(cap).total_size;
    const max = cap.maxCols().?;
    const adjusted = try cap.adjust(.{ .cols = max });
    const adjusted_size = Page.layout(adjusted).total_size;
    try testing.expectEqual(original_size, adjusted_size);
}

test "Capacity maxCols with 1 row exactly" {
    const cap = std_capacity;
    const max = cap.maxCols().?;
    const adjusted = try cap.adjust(.{ .cols = max });
    try testing.expectEqual(@as(size.CellCountInt, 1), adjusted.rows);
}

test "Capacity adjust clamps rows to CellCountInt" {
    // A max-width page narrowed to one column frees enough memory for far
    // more rows than a page can hold. The row count must be capped, and
    // the page must still fit in the original memory size.
    const cap: Capacity = .{
        .cols = std.math.maxInt(size.CellCountInt),
        .rows = 4,
        .styles = 0,
        .grapheme_bytes = 0,
        .hyperlink_bytes = 0,
        .string_bytes = 0,
    };
    const adjusted = try cap.adjust(.{ .cols = 1 });
    try testing.expectEqual(std.math.maxInt(size.CellCountInt), adjusted.rows);
    try testing.expect(Page.layout(adjusted).total_size <= Page.layout(cap).total_size);
}

test "Capacity fitRows" {
    const cap = std_capacity;
    const total_size = Page.layout(cap).total_size;

    // The same size fits at least the same rows, and one row more
    // would not fit.
    const same = cap.fitRows(total_size).?;
    try testing.expect(same.rows >= cap.rows);
    try testing.expect(Page.layout(same).total_size <= total_size);
    var more = same;
    more.rows += 1;
    try testing.expect(Page.layout(more).total_size > total_size);

    // Half the size fits fewer rows and keeps every other field.
    const half = cap.fitRows(total_size / 2).?;
    try testing.expect(half.rows < cap.rows);
    try testing.expect(Page.layout(half).total_size <= total_size / 2);
    try testing.expectEqual(cap.cols, half.cols);
    try testing.expectEqual(cap.styles, half.styles);

    // No room for even one row.
    try testing.expectEqual(null, cap.fitRows(0));
    try testing.expectEqual(null, cap.fitRows(Page.MetaLayout.init(cap).total_size));
}

test "Page usage" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // An empty page uses nothing, out of everything it has room for.
    const empty = page.usage();
    try testing.expectEqual(0, empty.styles.used);
    try testing.expectEqual(page.styles.layout.cap, empty.styles.capacity);
    try testing.expectEqual(0, empty.grapheme_bytes.used);
    try testing.expectEqual(page.grapheme_alloc.capacityBytes(), empty.grapheme_bytes.capacity);
    try testing.expectEqual(0, empty.string_bytes.used);
    try testing.expectEqual(0, empty.hyperlink_set.used);
    try testing.expectEqual(0, empty.hyperlink_map.used);

    // One style.
    _ = try page.styles.add(page.memory, .{ .flags = .{ .bold = true } });
    try testing.expectEqual(1, page.usage().styles.used);

    // One hyperlink on one cell. The link's URI is string data.
    const id = try page.insertHyperlink(.{
        .id = .{ .implicit = 0 },
        .uri = "https://example.com",
    });
    {
        const rac = page.getRowAndCell(0, 0);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = 'X' } },
        };
        rac.row.markWritten(1);
        page.hyperlink_set.use(page.memory, id);
        try page.setHyperlink(rac.row, rac.cell, id);
    }
    const linked = page.usage();
    try testing.expect(linked.string_bytes.used > 0);
    try testing.expectEqual(1, linked.hyperlink_set.used);
    try testing.expectEqual(page.hyperlink_set.layout.cap, linked.hyperlink_set.capacity);
    try testing.expectEqual(1, linked.hyperlink_map.used);
    try testing.expectEqual(page.hyperlinkCapacity(), linked.hyperlink_map.capacity);

    // The same link on half the map's capacity fills the map and not
    // the set: the two tables are measured independently.
    const half_map = page.hyperlinkCapacity() / 2;
    for (1..half_map) |i| {
        const rac = page.getRowAndCell(i % page.size.cols, i / page.size.cols);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = 'X' } },
        };
        rac.row.markWritten(i % page.size.cols + 1);
        page.hyperlink_set.use(page.memory, id);
        try page.setHyperlink(rac.row, rac.cell, id);
    }
    const spread = page.usage();
    try testing.expectEqual(half_map, spread.hyperlink_map.used);
    try testing.expectEqual(1, spread.hyperlink_set.used);
}

test "Page init" {
    var page = try Page.init(.{
        .cols = 120,
        .rows = 80,
        .styles = 32,
    });
    defer page.deinit();
}

test "Page read and write cells" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    for (0..page.capacity.rows) |y| {
        const rac = page.getRowAndCell(1, y);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{
                .codepoint = .{ .data = @intCast(y) },
            },
        };
        rac.row.markWritten(2);
    }

    // Read it again
    for (0..page.capacity.rows) |y| {
        const rac = page.getRowAndCell(1, y);
        try testing.expectEqual(@as(u21, @intCast(y)), rac.cell.content.codepoint.data);
    }
}

test "Page appendGrapheme small" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    const rac = page.getRowAndCell(0, 0);
    rac.cell.* = .init(0x09);
    rac.row.markWritten(1);

    // One
    try page.appendGrapheme(rac.row, rac.cell, 0x0A);
    try testing.expect(rac.row.grapheme);
    try testing.expect(rac.cell.hasGrapheme());
    try testing.expectEqualSlices(u21, &.{0x0A}, page.lookupGrapheme(rac.cell).?);

    // Two
    try page.appendGrapheme(rac.row, rac.cell, 0x0B);
    try testing.expect(rac.row.grapheme);
    try testing.expect(rac.cell.hasGrapheme());
    try testing.expectEqualSlices(u21, &.{ 0x0A, 0x0B }, page.lookupGrapheme(rac.cell).?);

    // Clear it
    page.clearGrapheme(rac.cell);
    page.updateRowGraphemeFlag(rac.row);
    try testing.expect(!rac.row.grapheme);
    try testing.expect(!rac.cell.hasGrapheme());
}

test "Page appendGrapheme larger than chunk" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    const rac = page.getRowAndCell(0, 0);
    rac.cell.* = .init(0x09);
    rac.row.markWritten(1);

    const count = grapheme_chunk_len * 10;
    for (0..count) |i| {
        try page.appendGrapheme(rac.row, rac.cell, @intCast(0x0A + i));
    }

    const cps = page.lookupGrapheme(rac.cell).?;
    try testing.expectEqual(@as(usize, count), cps.len);
    for (0..count) |i| {
        try testing.expectEqual(@as(u21, @intCast(0x0A + i)), cps[i]);
    }
}

test "Page appendGrapheme caps codepoints per cell" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    const rac = page.getRowAndCell(0, 0);
    rac.cell.* = .init('A');
    rac.row.markWritten(1);

    for (0..grapheme_max_len + 16) |i| {
        try page.appendGrapheme(rac.row, rac.cell, @intCast(0x0300 + i));
    }

    const cps = page.lookupGrapheme(rac.cell).?;
    try testing.expectEqual(@as(usize, grapheme_max_len), cps.len);
    for (0..grapheme_max_len) |i| {
        try testing.expectEqual(@as(u21, @intCast(0x0300 + i)), cps[i]);
    }
}

test "Page setGraphemes caps codepoints per cell" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    var input: [grapheme_max_len + 16]u21 = undefined;
    for (&input, 0..) |*cp, i| cp.* = @intCast(0x0300 + i);

    const rac = page.getRowAndCell(0, 0);
    rac.cell.* = .init('A');
    rac.row.markWritten(1);
    try page.setGraphemes(rac.row, rac.cell, &input);

    try testing.expectEqual(
        @as(usize, grapheme_max_len),
        page.lookupGrapheme(rac.cell).?.len,
    );
}

test "Page clearGrapheme not all cells" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    const rac = page.getRowAndCell(0, 0);
    rac.cell.* = .init(0x09);
    rac.row.markWritten(1);
    try page.appendGrapheme(rac.row, rac.cell, 0x0A);

    const rac2 = page.getRowAndCell(1, 0);
    rac2.cell.* = .init(0x09);
    rac2.row.markWritten(2);
    try page.appendGrapheme(rac2.row, rac2.cell, 0x0A);

    // Clear it
    page.clearGrapheme(rac.cell);
    page.updateRowGraphemeFlag(rac.row);
    try testing.expect(rac.row.grapheme);
    try testing.expect(!rac.cell.hasGrapheme());
    try testing.expect(rac2.cell.hasGrapheme());
}

test "Page clearCells full row clears kitty placeholder flag" {
    if (comptime !build_options.kitty_graphics) return error.SkipZigTest;

    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    const rac = page.getRowAndCell(0, 0);
    rac.cell.* = .init(kitty.graphics.unicode.placeholder);
    rac.row.markWritten(1);
    rac.row.kitty_virtual_placeholder = true;

    page.clearCells(rac.row, 0, page.size.cols, .{});
    try testing.expect(!rac.row.kitty_virtual_placeholder);
}

test "Page clone" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Write
    for (0..page.capacity.rows) |y| {
        const rac = page.getRowAndCell(1, y);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = @intCast(y) } },
        };
        rac.row.markWritten(2);
    }

    // Clone
    var page2 = try page.clone();
    defer page2.deinit();
    try testing.expectEqual(page2.capacity, page.capacity);

    // Read it again
    for (0..page2.capacity.rows) |y| {
        const rac = page2.getRowAndCell(1, y);
        try testing.expectEqual(@as(u21, @intCast(y)), rac.cell.content.codepoint.data);
    }

    // Write again
    for (0..page.capacity.rows) |y| {
        const rac = page.getRowAndCell(1, y);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = 0 } },
        };
    }

    // Read it again, should be unchanged
    for (0..page2.capacity.rows) |y| {
        const rac = page2.getRowAndCell(1, y);
        try testing.expectEqual(@as(u21, @intCast(y)), rac.cell.content.codepoint.data);
    }

    // Read the original
    for (0..page.capacity.rows) |y| {
        const rac = page.getRowAndCell(1, y);
        try testing.expectEqual(@as(u21, 0), rac.cell.content.codepoint.data);
    }
}

test "Page clone graphemes" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Append some graphemes
    {
        const rac = page.getRowAndCell(0, 0);
        rac.cell.* = .init(0x09);
        rac.row.markWritten(1);
        try page.appendGrapheme(rac.row, rac.cell, 0x0A);
        try page.appendGrapheme(rac.row, rac.cell, 0x0B);
    }

    // Clone it
    var page2 = try page.clone();
    defer page2.deinit();
    {
        const rac = page2.getRowAndCell(0, 0);
        try testing.expect(rac.row.grapheme);
        try testing.expect(rac.cell.hasGrapheme());
        try testing.expectEqualSlices(u21, &.{ 0x0A, 0x0B }, page2.lookupGrapheme(rac.cell).?);
    }
}

test "Page clone styles" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Write with some styles
    {
        const id = try page.styles.add(page.memory, .{ .flags = .{
            .bold = true,
        } });

        for (0..page.size.cols) |x| {
            const rac = page.getRowAndCell(x, 0);
            rac.row.styled = true;
            rac.cell.* = .{
                .content_tag = .codepoint,
                .content = .{ .codepoint = .{ .data = @intCast(x + 1) } },
                .style_id = id,
            };
            rac.row.markWritten(x + 1);
            page.styles.use(page.memory, id);
        }
    }

    // Clone it
    var page2 = try page.clone();
    defer page2.deinit();
    {
        const id: u16 = style: {
            const rac = page2.getRowAndCell(0, 0);
            break :style rac.cell.style_id;
        };

        for (0..page.size.cols) |x| {
            const rac = page.getRowAndCell(x, 0);
            try testing.expect(rac.row.styled);
            try testing.expectEqual(id, rac.cell.style_id);
        }

        const style = page.styles.get(
            page.memory,
            id,
        );
        try testing.expect((Style{ .flags = .{
            .bold = true,
        } }).eql(style.*));
    }
}

test "Page cloneFrom" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Write
    for (0..page.capacity.rows) |y| {
        const rac = page.getRowAndCell(1, y);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = @intCast(y) } },
        };
        rac.row.markWritten(2);
    }

    // Clone
    var page2 = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page2.deinit();
    try page2.cloneFrom(&page, 0, page.size.rows);

    // Read it again
    for (0..page2.capacity.rows) |y| {
        const rac = page2.getRowAndCell(1, y);
        try testing.expectEqual(@as(u21, @intCast(y)), rac.cell.content.codepoint.data);
    }

    // Write again
    for (0..page.capacity.rows) |y| {
        const rac = page.getRowAndCell(1, y);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = 0 } },
        };
        rac.row.markWritten(2);
    }

    // Read it again, should be unchanged
    for (0..page2.capacity.rows) |y| {
        const rac = page2.getRowAndCell(1, y);
        try testing.expectEqual(@as(u21, @intCast(y)), rac.cell.content.codepoint.data);
    }

    // Read the original
    for (0..page.capacity.rows) |y| {
        const rac = page.getRowAndCell(1, y);
        try testing.expectEqual(@as(u21, 0), rac.cell.content.codepoint.data);
    }
}

test "Page cloneFrom shrink columns" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Write
    for (0..page.capacity.rows) |y| {
        const rac = page.getRowAndCell(1, y);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = @intCast(y) } },
        };
        rac.row.markWritten(2);
    }

    // Clone
    var page2 = try Page.init(.{
        .cols = 5,
        .rows = 10,
        .styles = 8,
    });
    defer page2.deinit();
    try page2.cloneFrom(&page, 0, page.size.rows);
    try testing.expectEqual(@as(size.CellCountInt, 5), page2.size.cols);

    // Read it again
    for (0..page2.capacity.rows) |y| {
        const rac = page2.getRowAndCell(1, y);
        try testing.expectEqual(@as(u21, @intCast(y)), rac.cell.content.codepoint.data);
    }
}

test "Page cloneFrom partial" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Write
    for (0..page.capacity.rows) |y| {
        const rac = page.getRowAndCell(1, y);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = @intCast(y) } },
        };
        rac.row.markWritten(2);
    }

    // Clone
    var page2 = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page2.deinit();
    try page2.cloneFrom(&page, 0, 5);

    // Read it again
    for (0..5) |y| {
        const rac = page2.getRowAndCell(1, y);
        try testing.expectEqual(@as(u21, @intCast(y)), rac.cell.content.codepoint.data);
    }
    for (5..page2.size.rows) |y| {
        const rac = page2.getRowAndCell(1, y);
        try testing.expectEqual(@as(u21, 0), rac.cell.content.codepoint.data);
    }
}

test "Page cloneFrom hyperlinks exact capacity" {
    var page = try Page.init(.{
        .cols = 50,
        .rows = 50,
    });
    defer page.deinit();

    // Ensure our page can accommodate the capacity.
    const hyperlink_cap = page.hyperlinkCapacity();
    try testing.expect(hyperlink_cap <= page.size.cols * page.size.rows);

    // Create a hyperlink.
    const hyperlink_id = try page.insertHyperlink(.{
        .id = .{ .implicit = 0 },
        .uri = "https://example.com",
    });

    // Fill the exact cap with cells.
    fill: for (0..page.size.cols) |x| {
        for (0..page.size.rows) |y| {
            const rac = page.getRowAndCell(x, y);
            rac.cell.* = .{
                .content_tag = .codepoint,
                .content = .{ .codepoint = .{ .data = 42 } },
            };
            rac.row.markWritten(x + 1);
            try page.setHyperlink(rac.row, rac.cell, hyperlink_id);
            page.hyperlink_set.use(page.memory, hyperlink_id);

            if (page.hyperlinkCount() == hyperlink_cap) {
                break :fill;
            }
        }
    }
    try testing.expectEqual(page.hyperlinkCount(), page.hyperlinkCapacity());

    // Clone the full page
    var page2 = try Page.init(page.capacity);
    defer page2.deinit();
    try page2.cloneFrom(&page, 0, page.size.rows);

    // We should have the same number of hyperlinks
    try testing.expectEqual(page2.hyperlinkCount(), page.hyperlinkCount());
}

test "Page insertHyperlink reclaims dead IDs once IDs run out" {
    var page = try Page.init(.{
        .cols = 20,
        .rows = 1,
        .hyperlink_bytes = 16 * @sizeOf(hyperlink.Set.Item),
        .string_bytes = 1024,
    });
    defer page.deinit();

    // Hand out every ID, one link per cell. Every link has an explicit
    // ID, so it owns two strings. All URIs and IDs are the same length,
    // so each link uses the same amount of string memory.
    const n = page.hyperlink_set.layout.cap - 1;
    var ids: [32]hyperlink.Id = undefined;
    var uri_buf: [32]u8 = undefined;
    var id_buf: [32]u8 = undefined;
    for (0..n) |x| {
        const uri = try std.fmt.bufPrint(&uri_buf, "https://example.com/{d:0>2}", .{x});
        const link_id = try std.fmt.bufPrint(&id_buf, "a{d:0>2}", .{x});
        ids[x] = try page.insertHyperlink(.{ .id = .{ .explicit = link_id }, .uri = uri });
        const rac = page.getRowAndCell(x, 0);
        rac.row.markWritten(x + 1);
        try page.setHyperlink(rac.row, rac.cell, ids[x]);
    }
    try testing.expectEqual(n + 1, page.hyperlink_set.next_id);
    const link_bytes = page.string_alloc.usedBytes(page.memory) / n;

    // Clear the even cells. Their items are dead but still in the table.
    // The last cell keeps its link so `add` can't just free IDs from the end.
    for (0..n) |x| if (x % 2 == 0) {
        page.clearHyperlink(page.getRowAndCell(x, 0).cell);
    };
    const strings_used = page.string_alloc.usedBytes(page.memory);

    // New links reuse dead IDs, and removing a dead item frees both of its
    // strings, so string memory never grows. Stop before 90% of IDs are
    // live.
    var x: usize = 0;
    while (x < 8) : (x += 2) {
        const uri = try std.fmt.bufPrint(&uri_buf, "https://example.org/{d:0>2}", .{x});
        const link_id = try std.fmt.bufPrint(&id_buf, "b{d:0>2}", .{x});
        const id = try page.insertHyperlink(.{ .id = .{ .explicit = link_id }, .uri = uri });
        const rac = page.getRowAndCell(x, 0);
        rac.row.markWritten(x + 1);
        try page.setHyperlink(rac.row, rac.cell, id);
        try testing.expectEqualStrings(
            uri,
            page.hyperlink_set.get(page.memory, id).uri.slice(page.memory),
        );
        try testing.expect(page.string_alloc.usedBytes(page.memory) <= strings_used);
    }

    // Live links' strings were not freed.
    try testing.expect(page.string_alloc.usedBytes(page.memory) >=
        page.hyperlink_set.count() * link_bytes);

    // Cells that kept their links still have the same ID and URI.
    for (0..n) |cx| if (cx % 2 == 1) {
        const cell = page.getRowAndCell(cx, 0).cell;
        try testing.expectEqual(ids[cx], page.lookupHyperlink(cell).?);
        const uri = try std.fmt.bufPrint(&uri_buf, "https://example.com/{d:0>2}", .{cx});
        try testing.expectEqualStrings(
            uri,
            page.hyperlink_set.get(page.memory, ids[cx]).uri.slice(page.memory),
        );
    };
}

test "Page cloneFrom graphemes" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Write
    for (0..page.capacity.rows) |y| {
        const rac = page.getRowAndCell(1, y);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = @intCast(y + 1) } },
        };
        rac.row.markWritten(2);
        try page.appendGrapheme(rac.row, rac.cell, 0x0A);
    }

    // Clone
    var page2 = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page2.deinit();
    try page2.cloneFrom(&page, 0, page.size.rows);

    // Read it again
    for (0..page2.capacity.rows) |y| {
        const rac = page2.getRowAndCell(1, y);
        try testing.expectEqual(@as(u21, @intCast(y + 1)), rac.cell.content.codepoint.data);
        try testing.expect(rac.row.grapheme);
        try testing.expect(rac.cell.hasGrapheme());
        try testing.expectEqualSlices(u21, &.{0x0A}, page2.lookupGrapheme(rac.cell).?);
    }

    // Write again
    for (0..page.capacity.rows) |y| {
        const rac = page.getRowAndCell(1, y);
        page.clearGrapheme(rac.cell);
        page.updateRowGraphemeFlag(rac.row);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = 0 } },
        };
        rac.row.markWritten(2);
    }

    // Read it again, should be unchanged
    for (0..page2.capacity.rows) |y| {
        const rac = page2.getRowAndCell(1, y);
        try testing.expectEqual(@as(u21, @intCast(y + 1)), rac.cell.content.codepoint.data);
        try testing.expect(rac.row.grapheme);
        try testing.expect(rac.cell.hasGrapheme());
        try testing.expectEqualSlices(u21, &.{0x0A}, page2.lookupGrapheme(rac.cell).?);
    }

    // Read the original
    for (0..page.capacity.rows) |y| {
        const rac = page.getRowAndCell(1, y);
        try testing.expectEqual(@as(u21, 0), rac.cell.content.codepoint.data);
    }
}

test "Page cloneFrom frees dst graphemes" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();
    for (0..page.capacity.rows) |y| {
        const rac = page.getRowAndCell(1, y);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = @intCast(y + 1) } },
        };
        rac.row.markWritten(2);
    }

    // Clone
    var page2 = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page2.deinit();
    for (0..page2.capacity.rows) |y| {
        const rac = page2.getRowAndCell(1, y);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = @intCast(y + 1) } },
        };
        rac.row.markWritten(2);
        try page2.appendGrapheme(rac.row, rac.cell, 0x0A);
    }

    // Clone from page which has no graphemes.
    try page2.cloneFrom(&page, 0, page.size.rows);

    // Read it again
    for (0..page2.capacity.rows) |y| {
        const rac = page2.getRowAndCell(1, y);
        try testing.expectEqual(@as(u21, @intCast(y + 1)), rac.cell.content.codepoint.data);
        try testing.expect(!rac.row.grapheme);
        try testing.expect(!rac.cell.hasGrapheme());
    }
    try testing.expectEqual(@as(usize, 0), page2.graphemeCount());
}

test "Page cloneRowFrom partial" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Write
    {
        const y = 0;
        for (0..page.size.cols) |x| {
            const rac = page.getRowAndCell(x, y);
            rac.cell.* = .{
                .content_tag = .codepoint,
                .content = .{ .codepoint = .{ .data = @intCast(x + 1) } },
            };
            rac.row.markWritten(x + 1);
        }
    }

    // Clone
    var page2 = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page2.deinit();
    try page2.clonePartialRowFrom(
        &page,
        page2.getRow(0),
        page.getRow(0),
        2,
        8,
    );

    // Read it again
    {
        const y = 0;
        for (0..page2.size.cols) |x| {
            const expected: u21 = if (x >= 2 and x < 8) @intCast(x + 1) else 0;
            const rac = page2.getRowAndCell(x, y);
            try testing.expectEqual(expected, rac.cell.content.codepoint.data);
        }
    }
}

test "Page cloneRowFrom frees the link strings when the hyperlink set is full" {
    var page = try Page.init(.{
        .cols = 20,
        .rows = 1,
        .hyperlink_bytes = 64 * @sizeOf(hyperlink.Set.Item),
        .string_bytes = 1024,
    });
    defer page.deinit();

    // One link per cell. Every URI is the same length, so each link
    // uses the same amount of string memory.
    var uri_buf: [32]u8 = undefined;
    for (0..page.size.cols) |x| {
        const uri = try std.fmt.bufPrint(&uri_buf, "https://example.com/{d:0>2}", .{x});
        const id = try page.insertHyperlink(.{ .id = .{ .implicit = @intCast(x) }, .uri = uri });
        const rac = page.getRowAndCell(x, 0);
        rac.cell.* = .init('x');
        rac.row.markWritten(x + 1);
        try page.setHyperlink(rac.row, rac.cell, id);
    }
    const link_bytes = page.string_alloc.usedBytes(page.memory) / page.size.cols;

    // The destination has room for every string but not for every link.
    var page2 = try Page.init(.{
        .cols = 20,
        .rows = 1,
        .hyperlink_bytes = 16 * @sizeOf(hyperlink.Set.Item),
        .string_bytes = 1024,
    });
    defer page2.deinit();
    try testing.expect(page2.hyperlink_set.layout.cap <= page.size.cols);
    try testing.expectError(error.HyperlinkSetOutOfMemory, page2.cloneRowFrom(
        &page,
        page2.getRow(0),
        page.getRow(0),
    ));

    // The only strings left are those of the links that fit.
    try testing.expectEqual(
        page2.hyperlink_set.count() * link_bytes,
        page2.string_alloc.usedBytes(page2.memory),
    );
}

test "Page clonePartialRowFromLossy drops only what doesn't fit" {
    // Enough room for the source row below.
    const roomy: Capacity = .{
        .cols = 20,
        .rows = 1,
        .styles = 64,
        .hyperlink_bytes = 64 * @sizeOf(hyperlink.Set.Item),
        .hyperlink_cells = 64,
        .string_bytes = 8192,
        .grapheme_bytes = 64 * grapheme_chunk,
    };
    var page = try Page.init(roomy);
    defer page.deinit();

    // Every cell has its own style, hyperlink, and grapheme.
    var uri_buf: [256]u8 = undefined;
    for (0..page.size.cols) |x| {
        const rac = page.getRowAndCell(x, 0);
        rac.cell.* = .init(@intCast('A' + x));
        rac.row.markWritten(x + 1);
        rac.cell.style_id = try page.styles.add(page.memory, .{
            .fg_color = .palette(@intCast(x)),
        });
        rac.row.styled = true;
        const uri = try std.fmt.bufPrint(&uri_buf, "https://example.com/{d:0>200}", .{x});
        const id = try page.insertHyperlink(.{ .id = .{ .implicit = @intCast(x) }, .uri = uri });
        try page.setHyperlink(rac.row, rac.cell, id);
        try page.appendGrapheme(rac.row, rac.cell, 0x0301);
    }
    try page.verifyIntegrity(testing.allocator);

    // Each destination is `roomy` with one capacity made too small.
    const Kind = enum { style, hyperlink, grapheme };
    const Case = struct {
        cap: Capacity,

        // The error an exact copy fails with.
        err: Page.CloneFromError,

        // The kind of item that the small capacity runs out of.
        short: Kind,
    };
    for ([_]Case{
        .{
            .cap = cap: {
                var cap = roomy;
                cap.styles = 8;
                break :cap cap;
            },
            .err = error.StyleSetOutOfMemory,
            .short = .style,
        },
        .{
            .cap = cap: {
                var cap = roomy;
                cap.hyperlink_bytes = 16 * @sizeOf(hyperlink.Set.Item);
                break :cap cap;
            },
            .err = error.HyperlinkSetOutOfMemory,
            .short = .hyperlink,
        },
        .{
            .cap = cap: {
                var cap = roomy;
                cap.hyperlink_cells = 8;
                break :cap cap;
            },
            .err = error.HyperlinkMapOutOfMemory,
            .short = .hyperlink,
        },
        .{
            .cap = cap: {
                var cap = roomy;
                cap.string_bytes = 1024;
                break :cap cap;
            },
            .err = error.StringAllocOutOfMemory,
            .short = .hyperlink,
        },
        .{
            .cap = cap: {
                var cap = roomy;
                cap.grapheme_bytes = 8 * grapheme_chunk;
                break :cap cap;
            },
            .err = error.GraphemeMapOutOfMemory,
            .short = .grapheme,
        },
    }) |case| {
        // An exact copy fails. It gets its own page because a failed
        // copy uses up some of the room.
        {
            var strict = try Page.init(case.cap);
            defer strict.deinit();
            try testing.expectError(case.err, strict.cloneRowFrom(
                &page,
                strict.getRow(0),
                page.getRow(0),
            ));
        }

        var page2 = try Page.init(case.cap);
        defer page2.deinit();
        page2.clonePartialRowFromLossy(
            &page,
            page2.getRow(0),
            page.getRow(0),
            0,
            page.size.cols,
        );
        try page2.verifyIntegrity(testing.allocator);

        // Every cell keeps its text. Count the styles, links, and
        // graphemes that were kept, and check they match the source.
        var kept: std.EnumArray(Kind, usize) = .initFill(0);
        for (0..page.size.cols) |x| {
            const src = page.getRowAndCell(x, 0).cell;
            const dst = page2.getRowAndCell(x, 0).cell;
            try testing.expectEqual(src.content.codepoint.data, dst.content.codepoint.data);

            if (dst.style_id != stylepkg.default_id) {
                kept.getPtr(.style).* += 1;
                try testing.expect(page.styles.get(page.memory, src.style_id).eql(
                    page2.styles.get(page2.memory, dst.style_id).*,
                ));
            }
            if (dst.hyperlink) {
                kept.getPtr(.hyperlink).* += 1;
                const src_link = page.hyperlink_set.get(page.memory, page.lookupHyperlink(src).?);
                const dst_link = page2.hyperlink_set.get(page2.memory, page2.lookupHyperlink(dst).?);
                try testing.expectEqualStrings(
                    src_link.uri.slice(page.memory),
                    dst_link.uri.slice(page2.memory),
                );
            }
            if (dst.hasGrapheme()) {
                kept.getPtr(.grapheme).* += 1;
                try testing.expectEqualSlices(
                    u21,
                    page.lookupGrapheme(src).?,
                    page2.lookupGrapheme(dst).?,
                );
            }
        }

        // Only the kind that ran out lost anything, and it kept
        // what fit.
        for (std.enums.values(Kind)) |kind| {
            const n = kept.get(kind);
            if (kind == case.short) {
                try testing.expect(n > 0 and n < page.size.cols);
            } else {
                try testing.expectEqual(@as(usize, page.size.cols), n);
            }
        }

        // The only strings left are those of the links that were kept.
        try testing.expectEqual(
            kept.get(.hyperlink) * (page.string_alloc.usedBytes(page.memory) / page.size.cols),
            page2.string_alloc.usedBytes(page2.memory),
        );
    }
}

test "Page cloneRowFrom partial grapheme in non-copied source region" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Write
    {
        const y = 0;
        for (0..page.size.cols) |x| {
            const rac = page.getRowAndCell(x, y);
            rac.cell.* = .{
                .content_tag = .codepoint,
                .content = .{ .codepoint = .{ .data = @intCast(x + 1) } },
            };
            rac.row.markWritten(x + 1);
        }
        {
            const rac = page.getRowAndCell(0, y);
            try page.appendGrapheme(rac.row, rac.cell, 0x0A);
        }
        {
            const rac = page.getRowAndCell(9, y);
            try page.appendGrapheme(rac.row, rac.cell, 0x0A);
        }
    }
    try testing.expectEqual(@as(usize, 2), page.graphemeCount());

    // Clone
    var page2 = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page2.deinit();
    try page2.clonePartialRowFrom(
        &page,
        page2.getRow(0),
        page.getRow(0),
        2,
        8,
    );

    // Read it again
    {
        const y = 0;
        for (0..page2.size.cols) |x| {
            const expected: u21 = if (x >= 2 and x < 8) @intCast(x + 1) else 0;
            const rac = page2.getRowAndCell(x, y);
            try testing.expectEqual(expected, rac.cell.content.codepoint.data);
            try testing.expect(!rac.cell.hasGrapheme());
        }
        {
            const rac = page2.getRowAndCell(9, y);
            try testing.expect(!rac.row.grapheme);
        }
    }
    try testing.expectEqual(@as(usize, 0), page2.graphemeCount());
}

test "Page cloneRowFrom partial grapheme in non-copied dest region" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Write
    {
        const y = 0;
        for (0..page.size.cols) |x| {
            const rac = page.getRowAndCell(x, y);
            rac.cell.* = .{
                .content_tag = .codepoint,
                .content = .{ .codepoint = .{ .data = @intCast(x + 1) } },
            };
            rac.row.markWritten(x + 1);
        }
    }
    try testing.expectEqual(@as(usize, 0), page.graphemeCount());

    // Clone
    var page2 = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page2.deinit();
    {
        const y = 0;
        for (0..page2.size.cols) |x| {
            const rac = page2.getRowAndCell(x, y);
            rac.cell.* = .{
                .content_tag = .codepoint,
                .content = .{ .codepoint = .{ .data = 0xBB } },
            };
            rac.row.markWritten(x + 1);
        }
        {
            const rac = page2.getRowAndCell(0, y);
            try page2.appendGrapheme(rac.row, rac.cell, 0x0A);
        }
        {
            const rac = page2.getRowAndCell(9, y);
            try page2.appendGrapheme(rac.row, rac.cell, 0x0A);
        }
    }
    try page2.clonePartialRowFrom(
        &page,
        page2.getRow(0),
        page.getRow(0),
        2,
        8,
    );

    // Read it again
    {
        const y = 0;
        for (0..page2.size.cols) |x| {
            const expected: u21 = if (x >= 2 and x < 8) @intCast(x + 1) else 0xBB;
            const rac = page2.getRowAndCell(x, y);
            try testing.expectEqual(expected, rac.cell.content.codepoint.data);
        }
        {
            const rac = page2.getRowAndCell(9, y);
            try testing.expect(rac.row.grapheme);
        }
    }
    try testing.expectEqual(@as(usize, 2), page2.graphemeCount());
}

test "Page cloneRowFrom partial hyperlink in same page copy" {
    var page = try Page.init(.{ .cols = 10, .rows = 10 });
    defer page.deinit();

    // We need to create a hyperlink.
    const hyperlink_id = try page.hyperlink_set.addContext(
        page.memory,
        .{ .id = .{ .implicit = 0 }, .uri = .{} },
        .{ .page = &page },
    );

    // Write
    {
        const y = 0;
        for (0..page.size.cols) |x| {
            const rac = page.getRowAndCell(x, y);
            rac.cell.* = .{
                .content_tag = .codepoint,
                .content = .{ .codepoint = .{ .data = @intCast(x + 1) } },
            };
            rac.row.markWritten(x + 1);
        }

        // Hyperlink in a single cell
        {
            const rac = page.getRowAndCell(7, y);
            try page.setHyperlink(rac.row, rac.cell, hyperlink_id);
        }
    }
    try testing.expectEqual(@as(usize, 1), page.hyperlinkCount());

    // Clone into the same page
    try page.clonePartialRowFrom(
        &page,
        page.getRow(1),
        page.getRow(0),
        2,
        8,
    );

    // Read it again
    {
        const y = 1;
        for (0..page.size.cols) |x| {
            const expected: u21 = if (x >= 2 and x < 8) @intCast(x + 1) else 0;
            const rac = page.getRowAndCell(x, y);
            try testing.expectEqual(expected, rac.cell.content.codepoint.data);
        }
        {
            const rac = page.getRowAndCell(7, y);
            try testing.expect(rac.row.hyperlink);
            try testing.expect(rac.cell.hyperlink);
        }
    }
    try testing.expectEqual(@as(usize, 2), page.hyperlinkCount());
}

test "Page cloneRowFrom partial hyperlink in same page omit" {
    var page = try Page.init(.{ .cols = 10, .rows = 10 });
    defer page.deinit();

    // We need to create a hyperlink.
    const hyperlink_id = try page.hyperlink_set.addContext(
        page.memory,
        .{ .id = .{ .implicit = 0 }, .uri = .{} },
        .{ .page = &page },
    );

    // Write
    {
        const y = 0;
        for (0..page.size.cols) |x| {
            const rac = page.getRowAndCell(x, y);
            rac.cell.* = .{
                .content_tag = .codepoint,
                .content = .{ .codepoint = .{ .data = @intCast(x + 1) } },
            };
            rac.row.markWritten(x + 1);
        }

        // Hyperlink in a single cell
        {
            const rac = page.getRowAndCell(7, y);
            try page.setHyperlink(rac.row, rac.cell, hyperlink_id);
        }
    }
    try testing.expectEqual(@as(usize, 1), page.hyperlinkCount());

    // Clone into the same page
    try page.clonePartialRowFrom(
        &page,
        page.getRow(1),
        page.getRow(0),
        2,
        6,
    );

    // Read it again
    {
        const y = 1;
        for (0..page.size.cols) |x| {
            const expected: u21 = if (x >= 2 and x < 6) @intCast(x + 1) else 0;
            const rac = page.getRowAndCell(x, y);
            try testing.expectEqual(expected, rac.cell.content.codepoint.data);
        }
        {
            const rac = page.getRowAndCell(7, y);
            try testing.expect(!rac.row.hyperlink);
            try testing.expect(!rac.cell.hyperlink);
        }
    }
    try testing.expectEqual(@as(usize, 1), page.hyperlinkCount());
}

test "Page moveCells text-only" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Write
    for (0..page.capacity.cols) |x| {
        const rac = page.getRowAndCell(x, 0);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = @intCast(x + 1) } },
        };
    }

    const src = page.getRow(0);
    src.markWritten(page.capacity.cols);
    const dst = page.getRow(1);
    page.moveCells(src, 0, dst, 0, page.capacity.cols);

    // New rows should have text
    for (0..page.capacity.cols) |x| {
        const rac = page.getRowAndCell(x, 1);
        try testing.expectEqual(
            @as(u21, @intCast(x + 1)),
            rac.cell.content.codepoint.data,
        );
    }

    // Old row should be blank
    for (0..page.capacity.cols) |x| {
        const rac = page.getRowAndCell(x, 0);
        try testing.expectEqual(
            @as(u21, 0),
            rac.cell.content.codepoint.data,
        );
    }
}

test "Page moveCells styled" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    const id = try page.styles.add(page.memory, .{ .flags = .{
        .bold = true,
    } });

    // Write
    for (0..page.size.cols) |x| {
        const rac = page.getRowAndCell(x, 0);
        rac.row.styled = true;
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = @intCast(x + 1) } },
            .style_id = id,
        };
        rac.row.markWritten(x + 1);
        page.styles.use(page.memory, id);
    }

    // The original style add would have incremented the
    // ref count too, so release it to balance that out.
    page.styles.release(page.memory, id);
    const original_refs = page.styles.refCount(page.memory, id);

    // Move the middle of the row, like a scroll within left and
    // right margins does.
    const src = page.getRow(0);
    const dst = page.getRow(1);
    page.moveCells(src, 2, dst, 2, 6);

    // The moved cells keep their style and the references move with them.
    try testing.expect(dst.styled);
    try testing.expect(src.styled);
    try testing.expectEqual(original_refs, page.styles.refCount(page.memory, id));
    for (0..page.size.cols) |x| {
        const moved = x >= 2 and x < 8;
        const src_cell = page.getRowAndCell(x, 0).cell;
        const dst_cell = page.getRowAndCell(x, 1).cell;
        const keep = if (moved) dst_cell else src_cell;
        const empty = if (moved) src_cell else dst_cell;
        try testing.expectEqual(@as(u21, @intCast(x + 1)), keep.content.codepoint.data);
        try testing.expectEqual(id, keep.style_id);
        try testing.expectEqual(@as(u21, 0), empty.content.codepoint.data);
        try testing.expectEqual(stylepkg.default_id, empty.style_id);
    }
    try page.verifyIntegrity(testing.allocator);
}

test "Page moveCells kitty placeholder" {
    if (comptime !build_options.kitty_graphics) return error.SkipZigTest;

    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    const rac = page.getRowAndCell(3, 0);
    rac.cell.* = .init(kitty.graphics.unicode.placeholder);
    rac.row.markWritten(4);
    rac.row.kitty_virtual_placeholder = true;

    const src = page.getRow(0);
    const dst = page.getRow(1);
    page.moveCells(src, 0, dst, 0, page.size.cols);

    try testing.expect(dst.kitty_virtual_placeholder);
    try testing.expect(!src.kitty_virtual_placeholder);
}

test "Page moveCells graphemes" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Write
    for (0..page.size.cols) |x| {
        const rac = page.getRowAndCell(x, 0);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = @intCast(x + 1) } },
        };
        rac.row.markWritten(x + 1);
        try page.appendGrapheme(rac.row, rac.cell, 0x0A);
    }
    const original_count = page.graphemeCount();

    const src = page.getRow(0);
    const dst = page.getRow(1);
    page.moveCells(src, 0, dst, 0, page.size.cols);
    try testing.expectEqual(original_count, page.graphemeCount());

    // New rows should have text
    for (0..page.size.cols) |x| {
        const rac = page.getRowAndCell(x, 1);
        try testing.expectEqual(
            @as(u21, @intCast(x + 1)),
            rac.cell.content.codepoint.data,
        );
        try testing.expectEqualSlices(
            u21,
            &.{0x0A},
            page.lookupGrapheme(rac.cell).?,
        );
    }

    // Old row should be blank
    for (0..page.size.cols) |x| {
        const rac = page.getRowAndCell(x, 0);
        try testing.expectEqual(
            @as(u21, 0),
            rac.cell.content.codepoint.data,
        );
    }
}

test "Page verifyIntegrity graphemes good" {
    // Too slow, and not really necessary because the integrity tests are
    // only run in debug builds and unit tests verify they work well enough.
    if (std.valgrind.runningOnValgrind() > 0) return error.SkipZigTest;

    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Write
    for (0..page.size.cols) |x| {
        const rac = page.getRowAndCell(x, 0);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = @intCast(x + 1) } },
        };
        rac.row.markWritten(x + 1);
        try page.appendGrapheme(rac.row, rac.cell, 0x0A);
    }

    try page.verifyIntegrity(testing.allocator);
}

test "Page verifyIntegrity grapheme row not marked" {
    // Too slow, and not really necessary because the integrity tests are
    // only run in debug builds and unit tests verify they work well enough.
    if (std.valgrind.runningOnValgrind() > 0) return error.SkipZigTest;

    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Write
    for (0..page.size.cols) |x| {
        const rac = page.getRowAndCell(x, 0);
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = @intCast(x + 1) } },
        };
        rac.row.markWritten(x + 1);
        try page.appendGrapheme(rac.row, rac.cell, 0x0A);
    }

    // Make invalid by unmarking the row
    page.getRow(0).grapheme = false;

    try testing.expectError(
        Page.IntegrityError.UnmarkedGraphemeRow,
        page.verifyIntegrity(testing.allocator),
    );
}

test "Page verifyIntegrity styles good" {
    // Too slow, and not really necessary because the integrity tests are
    // only run in debug builds and unit tests verify they work well enough.
    if (std.valgrind.runningOnValgrind() > 0) return error.SkipZigTest;

    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Upsert a style we'll use
    const id = try page.styles.add(page.memory, .{ .flags = .{
        .bold = true,
    } });

    // Write
    for (0..page.size.cols) |x| {
        const rac = page.getRowAndCell(x, 0);
        rac.row.styled = true;
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = @intCast(x + 1) } },
            .style_id = id,
        };
        rac.row.markWritten(x + 1);
        page.styles.use(page.memory, id);
    }

    // The original style add would have incremented the
    // ref count too, so release it to balance that out.
    page.styles.release(page.memory, id);

    try page.verifyIntegrity(testing.allocator);
}

test "Page verifyIntegrity styles ref count mismatch" {
    // Too slow, and not really necessary because the integrity tests are
    // only run in debug builds and unit tests verify they work well enough.
    if (std.valgrind.runningOnValgrind() > 0) return error.SkipZigTest;

    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Upsert a style we'll use
    const id = try page.styles.add(page.memory, .{ .flags = .{
        .bold = true,
    } });

    // Write
    for (0..page.size.cols) |x| {
        const rac = page.getRowAndCell(x, 0);
        rac.row.styled = true;
        rac.cell.* = .{
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = @intCast(x + 1) } },
            .style_id = id,
        };
        rac.row.markWritten(x + 1);
        page.styles.use(page.memory, id);
    }

    // The original style add would have incremented the
    // ref count too, so release it to balance that out.
    page.styles.release(page.memory, id);

    // Miss a ref
    page.styles.release(page.memory, id);

    try testing.expectError(
        Page.IntegrityError.MismatchedStyleRef,
        page.verifyIntegrity(testing.allocator),
    );
}

test "Page verifyIntegrity zero rows" {
    // Too slow, and not really necessary because the integrity tests are
    // only run in debug builds and unit tests verify they work well enough.
    if (std.valgrind.runningOnValgrind() > 0) return error.SkipZigTest;

    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();
    page.size.rows = 0;
    try testing.expectError(
        Page.IntegrityError.ZeroRowCount,
        page.verifyIntegrity(testing.allocator),
    );
}

test "Page verifyIntegrity zero cols" {
    // Too slow, and not really necessary because the integrity tests are
    // only run in debug builds and unit tests verify they work well enough.
    if (std.valgrind.runningOnValgrind() > 0) return error.SkipZigTest;

    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();
    page.size.cols = 0;
    try testing.expectError(
        Page.IntegrityError.ZeroColCount,
        page.verifyIntegrity(testing.allocator),
    );
}

test "Page verifyIntegrity content beyond row extent" {
    // Too slow, and not really necessary because the integrity tests are
    // only run in debug builds and unit tests verify they work well enough.
    if (std.valgrind.runningOnValgrind() > 0) return error.SkipZigTest;

    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // A new row is blank.
    const row = page.getRow(0);
    try testing.expect(row.isBlank());
    try page.verifyIntegrity(testing.allocator);

    // Content left of the extent is fine.
    page.getRowAndCell(2, 0).cell.* = .init('B');
    row.markWritten(3);
    try testing.expectEqual(3, row.extent);
    try page.verifyIntegrity(testing.allocator);

    // Content at the extent is not.
    page.getRowAndCell(3, 0).cell.* = .init('C');
    try testing.expectError(
        Page.IntegrityError.ContentBeyondExtent,
        page.verifyIntegrity(testing.allocator),
    );

    // Neither is an extent past the last column.
    row.markWritten(11);
    try testing.expectError(
        Page.IntegrityError.ExtentBeyondCols,
        page.verifyIntegrity(testing.allocator),
    );
}

test "Page resetRow marks the row blank" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    const rac = page.getRowAndCell(3, 0);
    rac.cell.* = .{
        .content_tag = .codepoint,
        .content = .{ .codepoint = .{ .data = 'A' } },
    };
    rac.row.wrap = true;

    page.resetRow(rac.row);
    try testing.expect(rac.row.isBlank());
    try testing.expect(rac.row.dirty);
    try testing.expect(!rac.row.wrap);

    // Row.reset resets the metadata but keeps the extent.
    rac.row.markWritten(5);
    rac.row.wrap = true;
    rac.row.reset();
    try testing.expectEqual(5, rac.row.extent);
    try testing.expect(!rac.row.wrap);
}

test "Page clearCells lowers the extent only when it reaches it" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    const row = page.getRow(0);
    for (page.getCells(row)[0..6], "ABCDEF") |*cell, c| cell.* = .init(c);
    row.markWritten(6);

    // A clear that stops short of the extent leaves it.
    page.clearCells(row, 1, 3, .{});
    try testing.expectEqual(6, row.extent);

    // A clear that reaches the extent lowers it to the clear's start.
    page.clearCells(row, 4, 10, .{});
    try testing.expectEqual(4, row.extent);
    try testing.expectEqual('A', page.getCells(row)[0].codepoint());
    try testing.expectEqual('D', page.getCells(row)[3].codepoint());
    try page.verifyIntegrity(testing.allocator);

    // Clearing only cells past the extent changes nothing.
    page.clearCells(row, 5, 10, .{});
    try testing.expectEqual(4, row.extent);

    // A clear from the start of the row makes it blank.
    page.clearCells(row, 0, 4, .{});
    try testing.expect(row.isBlank());
    try page.verifyIntegrity(testing.allocator);
}

test "Page clearCells of part of a row clears its styled flag" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    const id = try page.styles.add(page.memory, .{ .flags = .{ .bold = true } });
    const row = page.getRow(0);
    for (page.getCells(row)[0..3], "ABC") |*cell, c| {
        cell.* = .init(c);
        cell.style_id = id;
        page.styles.use(page.memory, id);
    }

    // Each cell holds a reference now, so drop the one from add.
    page.styles.release(page.memory, id);
    row.styled = true;
    row.markWritten(3);

    // The clear covers every styled cell but not the whole row. It still
    // empties the row, so it must reset the flag even though it released
    // a style. A blank row with the flag still set would fail the
    // integrity check.
    page.clearCells(row, 0, 5, .{});
    try testing.expect(row.isBlank());
    try testing.expect(!row.styled);
    try page.verifyIntegrity(testing.allocator);
}

test "Page zeroMemory zeroes all of the memory" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // One styled cell, so the style set has data.
    {
        const rac = page.getRowAndCell(0, 0);
        rac.cell.* = .init('A');
        rac.cell.style_id = try page.styles.add(page.memory, .{ .flags = .{ .bold = true } });
        rac.row.styled = true;
        rac.row.markWritten(1);
    }

    // Three cells, which take the overlapping stores in Cell.zeroAll.
    {
        const rac = page.getRowAndCell(0, 1);
        for (page.getCells(rac.row)[0..3], "ABC") |*cell, c| cell.* = .init(c);
        rac.row.markWritten(3);
    }

    // A full row with a grapheme, so the grapheme storage has data.
    {
        const rac = page.getRowAndCell(0, 2);
        for (page.getCells(rac.row)) |*cell| cell.* = .init('A');
        rac.row.markWritten(page.size.cols);
        try page.appendGrapheme(rac.row, rac.cell, 0x301);
    }

    try page.verifyIntegrity(testing.allocator);

    page.zeroMemory();
    try testing.expect(std.mem.allEqual(u8, page.memory, 0));
}

test "Page moveCells widens the destination extent" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    const src = page.getRowAndCell(0, 0);
    src.cell.* = .{
        .content_tag = .codepoint,
        .content = .{ .codepoint = .{ .data = 'A' } },
    };
    src.row.markWritten(1);
    const dst = page.getRow(1);

    // The extent may be larger than needed, but must cover the moved cells.
    page.moveCells(src.row, 0, dst, 2, 3);
    try testing.expect(dst.extent >= 5);
    try testing.expectEqual('A', page.getCells(dst)[2].codepoint());
    try page.verifyIntegrity(testing.allocator);
}

test "Page clonePartialRowFrom keeps the extent of both parts" {
    var src = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer src.deinit();
    var dst = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer dst.deinit();

    // Both blank: the result is blank.
    try dst.clonePartialRowFrom(&src, dst.getRow(0), src.getRow(0), 2, 8);
    try testing.expect(dst.getRow(0).isBlank());

    // The copied part has content: the result covers it, and no more.
    src.getRowAndCell(4, 1).cell.* = .init('A');
    src.getRow(1).markWritten(5);
    try dst.clonePartialRowFrom(&src, dst.getRow(1), src.getRow(1), 2, 8);
    try testing.expectEqual(5, dst.getRow(1).extent);
    try dst.verifyIntegrity(testing.allocator);

    // The kept part has content: the result keeps covering it.
    dst.getRowAndCell(9, 2).cell.* = .init('B');
    dst.getRow(2).markWritten(10);
    try dst.clonePartialRowFrom(&src, dst.getRow(2), src.getRow(2), 2, 8);
    try testing.expectEqual(10, dst.getRow(2).extent);
    try dst.verifyIntegrity(testing.allocator);
}

test "Page cloneRowFrom partial keeps kitty placeholder flag" {
    if (comptime !build_options.kitty_graphics) return error.SkipZigTest;

    var src = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer src.deinit();
    var dst = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer dst.deinit();

    // A placeholder in the kept part of the destination: the flag stays.
    {
        const rac = dst.getRowAndCell(0, 0);
        rac.cell.* = .init(kitty.graphics.unicode.placeholder);
        rac.row.markWritten(1);
        rac.row.kitty_virtual_placeholder = true;
    }
    try dst.clonePartialRowFrom(&src, dst.getRow(0), src.getRow(0), 2, 8);
    try testing.expect(dst.getRow(0).kitty_virtual_placeholder);
    try testing.expectEqual(
        kitty.graphics.unicode.placeholder,
        dst.getRowAndCell(0, 0).cell.codepoint(),
    );

    // A placeholder in the copied part of the source: the flag is set.
    {
        const rac = src.getRowAndCell(4, 1);
        rac.cell.* = .init(kitty.graphics.unicode.placeholder);
        rac.row.markWritten(5);
        rac.row.kitty_virtual_placeholder = true;
    }
    try dst.clonePartialRowFrom(&src, dst.getRow(1), src.getRow(1), 2, 8);
    try testing.expect(dst.getRow(1).kitty_virtual_placeholder);

    // No placeholders on either side: the flag stays clear.
    try dst.clonePartialRowFrom(&src, dst.getRow(2), src.getRow(2), 2, 8);
    try testing.expect(!dst.getRow(2).kitty_virtual_placeholder);

    try dst.verifyIntegrity(testing.allocator);
}

test "Page cloneRowFrom partial combines semantic prompt" {
    const SP = Row.SemanticPrompt;
    const cases = [_]struct { dst: SP, src: SP, expected: SP }{
        .{ .dst = .none, .src = .none, .expected = .none },
        .{ .dst = .none, .src = .prompt, .expected = .prompt },
        .{ .dst = .none, .src = .prompt_continuation, .expected = .prompt_continuation },
        .{ .dst = .prompt, .src = .none, .expected = .prompt },
        .{ .dst = .prompt, .src = .prompt, .expected = .prompt },
        .{ .dst = .prompt, .src = .prompt_continuation, .expected = .prompt },
        .{ .dst = .prompt_continuation, .src = .none, .expected = .prompt_continuation },
        .{ .dst = .prompt_continuation, .src = .prompt, .expected = .prompt },
        .{ .dst = .prompt_continuation, .src = .prompt_continuation, .expected = .prompt_continuation },
    };

    var src = try Page.init(.{
        .cols = 10,
        .rows = cases.len,
        .styles = 8,
    });
    defer src.deinit();
    var dst = try Page.init(.{
        .cols = 10,
        .rows = cases.len,
        .styles = 8,
    });
    defer dst.deinit();

    for (cases, 0..) |c, y| {
        dst.getRow(y).semantic_prompt = c.dst;
        src.getRow(y).semantic_prompt = c.src;
        try dst.clonePartialRowFrom(&src, dst.getRow(y), src.getRow(y), 2, 8);
        try testing.expectEqual(c.expected, dst.getRow(y).semantic_prompt);
    }
}

test "Page moveCells combines semantic prompt" {
    const SP = Row.SemanticPrompt;
    const cases = [_]struct { dst: SP, src: SP, expected: SP }{
        .{ .dst = .none, .src = .none, .expected = .none },
        .{ .dst = .none, .src = .prompt, .expected = .prompt },
        .{ .dst = .none, .src = .prompt_continuation, .expected = .prompt_continuation },
        .{ .dst = .prompt, .src = .none, .expected = .prompt },
        .{ .dst = .prompt, .src = .prompt, .expected = .prompt },
        .{ .dst = .prompt, .src = .prompt_continuation, .expected = .prompt },
        .{ .dst = .prompt_continuation, .src = .none, .expected = .prompt_continuation },
        .{ .dst = .prompt_continuation, .src = .prompt, .expected = .prompt },
        .{ .dst = .prompt_continuation, .src = .prompt_continuation, .expected = .prompt_continuation },
    };

    var page = try Page.init(.{
        .cols = 10,
        .rows = cases.len * 2,
        .styles = 8,
    });
    defer page.deinit();

    for (cases, 0..) |c, i| {
        const src = page.getRow(i * 2);
        const dst = page.getRow(i * 2 + 1);
        src.semantic_prompt = c.src;
        dst.semantic_prompt = c.dst;
        page.moveCells(src, 2, dst, 2, 6);
        try testing.expectEqual(c.expected, dst.semantic_prompt);

        // A full row move takes the source's mark.
        src.semantic_prompt = c.src;
        dst.semantic_prompt = c.dst;
        page.moveCells(src, 0, dst, 0, page.size.cols);
        try testing.expectEqual(c.src, dst.semantic_prompt);
    }
}

test "Page exactRowCapacity empty rows" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
        .hyperlink_bytes = 32 * @sizeOf(hyperlink.Set.Item),
        .string_bytes = 512,
    });
    defer page.deinit();

    // Empty page: all capacity fields should be 0 (except cols/rows)
    const cap = page.exactRowCapacity(0, 5);
    try testing.expectEqual(10, cap.cols);
    try testing.expectEqual(5, cap.rows);
    try testing.expectEqual(0, cap.styles);
    try testing.expectEqual(0, cap.grapheme_bytes);
    try testing.expectEqual(0, cap.hyperlink_bytes);
    try testing.expectEqual(0, cap.string_bytes);
}

test "Page exactRowCapacity styles" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // No styles: capacity should be 0
    {
        const cap = page.exactRowCapacity(0, 5);
        try testing.expectEqual(0, cap.styles);
    }

    // Add one style to a cell
    const style1_id = try page.styles.add(page.memory, .{ .flags = .{ .bold = true } });
    {
        const rac = page.getRowAndCell(0, 0);
        rac.row.styled = true;
        rac.cell.style_id = style1_id;
        rac.row.markWritten(1);
    }

    // One unique style - capacity accounts for load factor
    const cap_one_style = page.exactRowCapacity(0, 5);
    {
        try testing.expectEqual(StyleSet.capacityForCount(1), cap_one_style.styles);
    }

    // Add same style to another cell (duplicate) - capacity unchanged
    {
        const rac = page.getRowAndCell(1, 0);
        rac.cell.style_id = style1_id;
        rac.row.markWritten(2);
    }
    {
        const cap = page.exactRowCapacity(0, 5);
        try testing.expectEqual(cap_one_style.styles, cap.styles);
    }

    // Add a different style
    const style2_id = try page.styles.add(page.memory, .{ .flags = .{ .italic = true } });
    {
        const rac = page.getRowAndCell(2, 0);
        rac.cell.style_id = style2_id;
        rac.row.markWritten(3);
    }

    // Two unique styles - capacity accounts for load factor
    const cap_two_styles = page.exactRowCapacity(0, 5);
    {
        try testing.expectEqual(StyleSet.capacityForCount(2), cap_two_styles.styles);
        try testing.expect(cap_two_styles.styles > cap_one_style.styles);
    }

    // Style outside the row range should not be counted
    {
        const rac = page.getRowAndCell(0, 7);
        rac.row.styled = true;
        rac.cell.style_id = try page.styles.add(page.memory, .{ .flags = .{ .underline = .single } });
        rac.row.markWritten(1);
    }
    {
        const cap = page.exactRowCapacity(0, 5);
        try testing.expectEqual(cap_two_styles.styles, cap.styles);
    }

    // Full range includes the new style
    {
        const cap = page.exactRowCapacity(0, 10);
        try testing.expectEqual(StyleSet.capacityForCount(3), cap.styles);
    }

    // Verify clone works with exact capacity and produces same result
    {
        const cap = page.exactRowCapacity(0, 5);
        var cloned = try Page.init(cap);
        defer cloned.deinit();
        for (0..5) |y| {
            const src_row = &page.rows.ptr(page.memory)[y];
            const dst_row = &cloned.rows.ptr(cloned.memory)[y];
            try cloned.cloneRowFrom(&page, dst_row, src_row);
        }
        const cloned_cap = cloned.exactRowCapacity(0, 5);
        try testing.expectEqual(cap, cloned_cap);
    }
}

test "Page exactRowCapacity single style clone" {
    // Regression test: verify a single style can be cloned with exact capacity.
    // This tests that capacityForCount properly accounts for ID 0 being reserved.
    var page = try Page.init(.{
        .cols = 10,
        .rows = 2,
        .styles = 8,
    });
    defer page.deinit();

    // Add exactly one style to row 0
    const style_id = try page.styles.add(page.memory, .{ .flags = .{ .bold = true } });
    {
        const rac = page.getRowAndCell(0, 0);
        rac.row.styled = true;
        rac.cell.style_id = style_id;
        rac.row.markWritten(1);
    }

    // exactRowCapacity for just row 0 should give capacity for 1 style
    const cap = page.exactRowCapacity(0, 1);
    try testing.expectEqual(StyleSet.capacityForCount(1), cap.styles);

    // Create a new page with exact capacity and clone
    var cloned = try Page.init(cap);
    defer cloned.deinit();

    const src_row = &page.rows.ptr(page.memory)[0];
    const dst_row = &cloned.rows.ptr(cloned.memory)[0];

    // This must not fail with StyleSetOutOfMemory
    try cloned.cloneRowFrom(&page, dst_row, src_row);

    // Verify the style was cloned correctly
    const cloned_cell = &cloned.rows.ptr(cloned.memory)[0].cells.ptr(cloned.memory)[0];
    try testing.expect(cloned_cell.style_id != stylepkg.default_id);
}

test "Page exactRowCapacity styles max single row" {
    var page = try Page.init(.{
        .cols = std.math.maxInt(size.CellCountInt),
        .rows = 1,
        .styles = std.math.maxInt(size.StyleCountInt),
    });
    defer page.deinit();

    // Style our first row
    const row = &page.rows.ptr(page.memory)[0];
    row.styled = true;

    // Fill cells with styles until we get OOM, but limit to a reasonable count
    // to avoid overflow when computing capacityForCount near maxInt
    const cells = row.cells.ptr(page.memory)[0..page.size.cols];
    var count: usize = 0;
    const max_count: usize = 1000; // Limit to avoid overflow in capacity calculation
    for (cells, 0..) |*cell, i| {
        if (count >= max_count) break;
        const style_id = page.styles.add(page.memory, .{
            .fg_color = .rgb(.{
                .r = @intCast(i & 0xFF),
                .g = @intCast((i >> 8) & 0xFF),
                .b = 0,
            }),
        }) catch break;
        cell.style_id = style_id;
        count += 1;
    }
    row.markWritten(count);

    // Verify we added a meaningful number of styles
    try testing.expect(count > 0);

    // Capacity should be at least count (adjusted for load factor)
    const cap = page.exactRowCapacity(0, 1);
    try testing.expectEqual(StyleSet.capacityForCount(count), cap.styles);
}

test "Page exactRowCapacity grapheme_bytes" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // No graphemes: capacity should be 0
    {
        const cap = page.exactRowCapacity(0, 5);
        try testing.expectEqual(0, cap.grapheme_bytes);
    }

    // Add one grapheme (1 codepoint) to a cell - rounds up to grapheme_chunk
    {
        const rac = page.getRowAndCell(0, 0);
        rac.cell.* = .init('a');
        rac.row.markWritten(1);
        try page.appendGrapheme(rac.row, rac.cell, 0x0301); // combining acute accent
    }
    {
        const cap = page.exactRowCapacity(0, 5);
        // 1 codepoint = 4 bytes, rounds up to grapheme_chunk (16)
        try testing.expectEqual(grapheme_chunk, cap.grapheme_bytes);
    }

    // Add another grapheme to a different cell - should sum
    {
        const rac = page.getRowAndCell(1, 0);
        rac.cell.* = .init('e');
        rac.row.markWritten(2);
        try page.appendGrapheme(rac.row, rac.cell, 0x0300); // combining grave accent
    }
    {
        const cap = page.exactRowCapacity(0, 5);
        // 2 graphemes, each 1 codepoint = 2 * grapheme_chunk
        try testing.expectEqual(grapheme_chunk * 2, cap.grapheme_bytes);
    }

    // Add a larger grapheme (multiple codepoints) that fits in one chunk
    {
        const rac = page.getRowAndCell(2, 0);
        rac.cell.* = .init('o');
        rac.row.markWritten(3);
        try page.appendGrapheme(rac.row, rac.cell, 0x0301);
        try page.appendGrapheme(rac.row, rac.cell, 0x0302);
        try page.appendGrapheme(rac.row, rac.cell, 0x0303);
    }
    {
        const cap = page.exactRowCapacity(0, 5);
        // First two cells: 2 * grapheme_chunk
        // Third cell: 3 codepoints = 12 bytes, rounds up to grapheme_chunk
        try testing.expectEqual(grapheme_chunk * 3, cap.grapheme_bytes);
    }

    // Grapheme outside the row range should not be counted
    {
        const rac = page.getRowAndCell(0, 7);
        rac.cell.* = .init('x');
        rac.row.markWritten(1);
        try page.appendGrapheme(rac.row, rac.cell, 0x0304);
    }
    {
        const cap = page.exactRowCapacity(0, 5);
        try testing.expectEqual(grapheme_chunk * 3, cap.grapheme_bytes);
    }

    // Full range includes the new grapheme
    {
        const cap = page.exactRowCapacity(0, 10);
        try testing.expectEqual(grapheme_chunk * 4, cap.grapheme_bytes);
    }

    // Verify clone works with exact capacity and produces same result
    {
        const cap = page.exactRowCapacity(0, 5);
        var cloned = try Page.init(cap);
        defer cloned.deinit();
        for (0..5) |y| {
            const src_row = &page.rows.ptr(page.memory)[y];
            const dst_row = &cloned.rows.ptr(cloned.memory)[y];
            try cloned.cloneRowFrom(&page, dst_row, src_row);
        }
        const cloned_cap = cloned.exactRowCapacity(0, 5);
        try testing.expectEqual(cap, cloned_cap);
    }
}

test "Page exactRowCapacity grapheme_bytes larger than chunk" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
    });
    defer page.deinit();

    // Add a grapheme larger than one chunk (grapheme_chunk_len = 4 codepoints)
    const rac = page.getRowAndCell(0, 0);
    rac.cell.* = .init('a');
    rac.row.markWritten(1);

    // Add 6 codepoints - requires 2 chunks (6 * 4 = 24 bytes, rounds up to 32)
    for (0..6) |i| {
        try page.appendGrapheme(rac.row, rac.cell, @intCast(0x0300 + i));
    }

    const cap = page.exactRowCapacity(0, 1);
    // 6 codepoints = 24 bytes, alignForward(24, 16) = 32
    try testing.expectEqual(32, cap.grapheme_bytes);

    // Verify clone works with exact capacity and produces same result
    var cloned = try Page.init(cap);
    defer cloned.deinit();
    const src_row = &page.rows.ptr(page.memory)[0];
    const dst_row = &cloned.rows.ptr(cloned.memory)[0];
    try cloned.cloneRowFrom(&page, dst_row, src_row);
    const cloned_cap = cloned.exactRowCapacity(0, 1);
    try testing.expectEqual(cap, cloned_cap);
}

test "Page exactRowCapacity hyperlinks" {
    var page = try Page.init(.{
        .cols = 10,
        .rows = 10,
        .styles = 8,
        .hyperlink_bytes = 32 * @sizeOf(hyperlink.Set.Item),
        .string_bytes = 512,
    });
    defer page.deinit();

    // No hyperlinks: capacity should be 0
    {
        const cap = page.exactRowCapacity(0, 5);
        try testing.expectEqual(0, cap.hyperlink_bytes);
        try testing.expectEqual(0, cap.string_bytes);
    }

    // Add one hyperlink with implicit ID
    const uri1 = "https://example.com";
    const id1 = blk: {
        const rac = page.getRowAndCell(0, 0);

        // Create and add hyperlink entry
        const id = try page.insertHyperlink(.{
            .id = .{ .implicit = 1 },
            .uri = uri1,
        });
        rac.row.markWritten(1);
        try page.setHyperlink(rac.row, rac.cell, id);
        break :blk id;
    };
    // 1 hyperlink - capacity accounts for load factor
    const cap_one_link = page.exactRowCapacity(0, 5);
    {
        try testing.expectEqual(hyperlink.Set.capacityForCount(1) * @sizeOf(hyperlink.Set.Item), cap_one_link.hyperlink_bytes);
        // URI "https://example.com" = 19 bytes, rounds up to string_chunk (32)
        try testing.expectEqual(string_chunk, cap_one_link.string_bytes);
    }

    // Add same hyperlink to another cell (duplicate ID) - capacity unchanged
    {
        const rac = page.getRowAndCell(1, 0);

        // Use the same hyperlink ID for another cell
        page.hyperlink_set.use(page.memory, id1);
        rac.row.markWritten(2);
        try page.setHyperlink(rac.row, rac.cell, id1);
    }
    {
        const cap = page.exactRowCapacity(0, 5);
        try testing.expectEqual(cap_one_link.hyperlink_bytes, cap.hyperlink_bytes);
        try testing.expectEqual(cap_one_link.string_bytes, cap.string_bytes);
    }

    // Add a different hyperlink with explicit ID
    const uri2 = "https://other.example.org/path";
    const explicit_id = "my-link-id";
    {
        const rac = page.getRowAndCell(2, 0);

        const id = try page.insertHyperlink(.{
            .id = .{ .explicit = explicit_id },
            .uri = uri2,
        });
        rac.row.markWritten(3);
        try page.setHyperlink(rac.row, rac.cell, id);
    }
    // 2 hyperlinks - capacity accounts for load factor
    const cap_two_links = page.exactRowCapacity(0, 5);
    {
        try testing.expectEqual(hyperlink.Set.capacityForCount(2) * @sizeOf(hyperlink.Set.Item), cap_two_links.hyperlink_bytes);
        // First URI: 19 bytes -> 32, Second URI: 30 bytes -> 32, Explicit ID: 10 bytes -> 32
        try testing.expectEqual(string_chunk * 3, cap_two_links.string_bytes);
    }

    // Hyperlink outside the row range should not be counted
    {
        const rac = page.getRowAndCell(0, 7); // row 7 is outside range [0, 5)

        const id = try page.insertHyperlink(.{
            .id = .{ .implicit = 99 },
            .uri = "https://outside.example.com",
        });
        rac.row.markWritten(1);
        try page.setHyperlink(rac.row, rac.cell, id);
    }
    {
        const cap = page.exactRowCapacity(0, 5);
        try testing.expectEqual(cap_two_links.hyperlink_bytes, cap.hyperlink_bytes);
        try testing.expectEqual(cap_two_links.string_bytes, cap.string_bytes);
    }

    // Full range includes the new hyperlink
    {
        const cap = page.exactRowCapacity(0, 10);
        try testing.expectEqual(hyperlink.Set.capacityForCount(3) * @sizeOf(hyperlink.Set.Item), cap.hyperlink_bytes);
        // Third URI: 27 bytes -> 32
        try testing.expectEqual(string_chunk * 4, cap.string_bytes);
    }

    // Verify clone works with exact capacity and produces same result
    {
        const cap = page.exactRowCapacity(0, 5);
        var cloned = try Page.init(cap);
        defer cloned.deinit();
        for (0..5) |y| {
            const src_row = &page.rows.ptr(page.memory)[y];
            const dst_row = &cloned.rows.ptr(cloned.memory)[y];
            try cloned.cloneRowFrom(&page, dst_row, src_row);
        }
        const cloned_cap = cloned.exactRowCapacity(0, 5);
        try testing.expectEqual(cap, cloned_cap);
    }
}

test "Page exactRowCapacity single hyperlink clone" {
    // Regression test: verify a single hyperlink can be cloned with exact capacity.
    // This tests that capacityForCount properly accounts for ID 0 being reserved.
    var page = try Page.init(.{
        .cols = 10,
        .rows = 2,
        .styles = 8,
        .hyperlink_bytes = 32 * @sizeOf(hyperlink.Set.Item),
        .string_bytes = 512,
    });
    defer page.deinit();

    // Add exactly one hyperlink to row 0
    const uri = "https://example.com";
    const id = blk: {
        const rac = page.getRowAndCell(0, 0);
        const link_id = try page.insertHyperlink(.{
            .id = .{ .implicit = 1 },
            .uri = uri,
        });
        rac.row.markWritten(1);
        try page.setHyperlink(rac.row, rac.cell, link_id);
        break :blk link_id;
    };
    _ = id;

    // exactRowCapacity for just row 0 should give capacity for 1 hyperlink
    const cap = page.exactRowCapacity(0, 1);
    try testing.expectEqual(hyperlink.Set.capacityForCount(1) * @sizeOf(hyperlink.Set.Item), cap.hyperlink_bytes);

    // Create a new page with exact capacity and clone
    var cloned = try Page.init(cap);
    defer cloned.deinit();

    const src_row = &page.rows.ptr(page.memory)[0];
    const dst_row = &cloned.rows.ptr(cloned.memory)[0];

    // This must not fail with HyperlinkSetOutOfMemory
    try cloned.cloneRowFrom(&page, dst_row, src_row);

    // Verify the hyperlink was cloned correctly
    const cloned_cell = &cloned.rows.ptr(cloned.memory)[0].cells.ptr(cloned.memory)[0];
    try testing.expect(cloned_cell.hyperlink);
}

test "Page exactRowCapacity hyperlink map capacity for many cells" {
    // A single hyperlink spanning many cells requires hyperlink_map capacity
    // based on cell count, not unique hyperlink count.
    const cols = 50;
    var page = try Page.init(.{
        .cols = cols,
        .rows = 2,
        .styles = 8,
        .hyperlink_bytes = 32 * @sizeOf(hyperlink.Set.Item),
        .string_bytes = 512,
    });
    defer page.deinit();

    // Add one hyperlink spanning all 50 columns in row 0
    const uri = "https://example.com";
    const id = blk: {
        const rac = page.getRowAndCell(0, 0);
        const link_id = try page.insertHyperlink(.{
            .id = .{ .implicit = 1 },
            .uri = uri,
        });
        rac.row.markWritten(1);
        try page.setHyperlink(rac.row, rac.cell, link_id);
        break :blk link_id;
    };

    // Apply same hyperlink to remaining cells in row 0
    for (1..cols) |x| {
        const rac = page.getRowAndCell(@intCast(x), 0);
        page.hyperlink_set.use(page.memory, id);
        rac.row.markWritten(x + 1);
        try page.setHyperlink(rac.row, rac.cell, id);
    }

    // exactRowCapacity must account for 50 hyperlink cells in the map
    // and only 1 unique hyperlink in the set.
    const cap = page.exactRowCapacity(0, 1);
    try testing.expectEqual(cols, cap.hyperlink_cells);
    try testing.expectEqual(
        hyperlink.Set.capacityForCount(1) * @sizeOf(hyperlink.Set.Item),
        cap.hyperlink_bytes,
    );

    // Create a new page with exact capacity and clone - must not fail
    var cloned = try Page.init(cap);
    defer cloned.deinit();

    const src_row = &page.rows.ptr(page.memory)[0];
    const dst_row = &cloned.rows.ptr(cloned.memory)[0];

    // This must not fail with HyperlinkMapOutOfMemory
    try cloned.cloneRowFrom(&page, dst_row, src_row);

    // Verify all hyperlinks were cloned correctly
    for (0..cols) |x| {
        const cloned_cell = &cloned.rows.ptr(cloned.memory)[0].cells.ptr(cloned.memory)[x];
        try testing.expect(cloned_cell.hyperlink);
    }
}

test "Page layout avoids double rounding hyperlink map capacity" {
    const layout = Page.layout(.{
        .cols = 1,
        .rows = 1,
        .hyperlink_cells = 48,
    });

    // 48 usable map entries scaled for the 80% load factor need 60 raw
    // slots, which rounds once to 64. Rounding the request before
    // applying the load factor would allocate 128 slots.
    try std.testing.expectEqual(
        @as(u32, 64),
        layout.hyperlink_map_layout.capacity,
    );
}

test "Page layout sizes hyperlink map and set independently" {
    // Many linked cells with few unique links: a large map, a small set.
    {
        var page = try Page.init(.{
            .cols = 10,
            .rows = 10,
            .hyperlink_bytes = 2 * @sizeOf(hyperlink.Set.Item),
            .hyperlink_cells = 4000,
        });
        defer page.deinit();
        try testing.expect(page.hyperlinkCapacity() >= 4000);
        try testing.expect(page.hyperlink_set.layout.cap <= 2);
        const layout = Page.layout(page.capacity);
        try testing.expect(
            layout.hyperlink_set_layout.total_size <
                layout.hyperlink_map_layout.total_size,
        );
    }

    // Many unique links on few cells: a large set, a small map.
    {
        var page = try Page.init(.{
            .cols = 10,
            .rows = 10,
            .hyperlink_bytes = 512 * @sizeOf(hyperlink.Set.Item),
            .hyperlink_cells = 8,
        });
        defer page.deinit();
        try testing.expect(page.hyperlink_set.layout.cap >= 400);
        try testing.expect(page.hyperlinkCapacity() >= 8);
        try testing.expect(page.hyperlinkCapacity() < 64);
    }

    // The default capacity holds the same map as before the split: 64
    // entries request 80 raw slots, which round to 128.
    {
        const layout = Page.layout(.{ .cols = 1, .rows = 1 });
        try testing.expectEqual(@as(u32, 128), layout.hyperlink_map_layout.capacity);
    }

    // A zero map with a non-zero set and the reverse both lay out.
    {
        const no_map = Page.layout(.{ .cols = 1, .rows = 1, .hyperlink_cells = 0 });
        try testing.expectEqual(@as(u32, 0), no_map.hyperlink_map_layout.capacity);
        try testing.expect(no_map.hyperlink_set_layout.total_size > 0);
        const no_set = Page.layout(.{ .cols = 1, .rows = 1, .hyperlink_bytes = 0 });
        try testing.expectEqual(@as(u32, 128), no_set.hyperlink_map_layout.capacity);
    }
}
