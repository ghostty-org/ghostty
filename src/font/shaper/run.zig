const std = @import("std");
const assert = @import("../../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const font = @import("../main.zig");
const shape = @import("../shape.zig");
const terminal = @import("../../terminal/main.zig");
const autoHash = std.hash.autoHash;
const Hasher = std.hash.Wyhash;

/// A single text run. A text run is only valid for one Shaper instance and
/// until the next run is created. A text run never goes across multiple
/// rows in a terminal, so it is guaranteed to always be one line.
pub const TextRun = struct {
    /// A unique hash for this run. This can be used to cache the shaping
    /// results. We don't provide a means to compare actual values if the
    /// hash is the same, so we should continue to improve this hash to
    /// lower the chance of hash collisions if they become a problem. If
    /// there are hash collisions, it would result in rendering issues but
    /// the core data would be correct.
    ///
    /// The hash is position-independent within the row by using relative
    /// cluster positions. This allows identical runs in different positions
    /// to share the same cache entry, improving cache efficiency.
    hash: u64,

    /// The offset in the row where this run started. This is added to the
    /// X position of the final shaped cells to get the absolute position
    /// in the row where they belong.
    offset: u16,

    /// The total number of cells produced by this run.
    cells: u16,

    /// The font grid that built this run.
    grid: *font.SharedGrid,

    /// The font index to use for the glyphs of this run.
    font_index: font.Collection.Index,
};

/// RunIterator is an iterator that yields text runs.
pub const RunIterator = struct {
    hooks: font.Shaper.RunIteratorHook,
    opts: shape.RunOptions,
    i: usize = 0,

    /// The end of the cells to shape. Trailing blank cells are skipped even
    /// with a background color, since the renderer draws backgrounds itself.
    max: usize,

    pub fn init(
        hooks: font.Shaper.RunIteratorHook,
        opts: shape.RunOptions,
    ) RunIterator {
        const cells = opts.cells.items(.raw);
        var max = cells.len;
        // A spacer head is only ever in the last column and has nothing to
        // shape, but isBlank keeps it because isEmpty counts it as content.
        if (max > 0 and cells[max - 1].wide == .spacer_head) max -= 1;
        while (max > 0 and cells[max - 1].isBlank()) max -= 1;
        return .{ .hooks = hooks, .opts = opts, .max = max };
    }

    pub fn next(self: *RunIterator, alloc: Allocator) !?TextRun {
        const slice = &self.opts.cells;
        const cells: []const terminal.page.Cell = slice.items(.raw);
        const graphemes: []const []const u21 = slice.items(.grapheme);
        const styles: []const terminal.Style = slice.items(.style);

        const max = self.max;

        // Invisible cells don't have any glyphs rendered,
        // so we explicitly skip them in the shaping process.
        while (self.i < max and
            (cells[self.i].hasStyling() and
                styles[self.i].flags.invisible)) self.i += 1;

        // We're over at the max
        if (self.i >= max) return null;

        // Track the font for our current run
        var current_font: font.Collection.Index = .{};

        // Allow the hook to prepare
        self.hooks.prepare();

        // Initialize our hash for this run.
        var hasher = Hasher.init(0);

        // Let's get our style that we'll expect for the run.
        const style: terminal.Style = if (cells[self.i].hasStyling()) styles[self.i] else .{};

        // Go through cell by cell and accumulate while we build our run.
        var j: usize = self.i;
        while (j < max) : (j += 1) {
            // Use relative cluster positions (offset from run start) to make
            // the shaping cache position-independent. This ensures that runs
            // with identical content but different starting positions in the
            // row produce the same hash, enabling cache reuse.
            const cluster = j - self.i;
            const cell: *const terminal.page.Cell = &cells[j];

            // If we have a selection and we're at a boundary point, then
            // we break the run here.
            if (self.opts.selection) |bounds| {
                if (j > self.i) {
                    if (bounds[0] > 0 and j == bounds[0]) break;
                    if (bounds[1] > 0 and j == bounds[1] + 1) break;
                }
            }

            // If we're a spacer, then we ignore it
            switch (cell.wide) {
                .narrow, .wide => {},
                .spacer_head, .spacer_tail => continue,
            }

            // If our cell attributes are changing, then we split the run.
            // This prevents a single glyph for ">=" to be rendered with
            // one color when the two components have different styling.
            if (j > self.i) style: {
                const prev_cell = cells[j - 1];

                // If the prev cell and this cell are both plain
                // codepoints then we check if they are commonly "bad"
                // ligatures and spit the run if they are.
                if (prev_cell.content_tag == .codepoint and
                    cell.content_tag == .codepoint)
                {
                    const prev_cp = prev_cell.codepoint();
                    switch (prev_cp) {
                        // fl, fi
                        'f' => {
                            const cp = cell.codepoint();
                            if (cp == 'l' or cp == 'i') break;
                        },

                        // st
                        's' => {
                            const cp = cell.codepoint();
                            if (cp == 't') break;
                        },

                        else => {},
                    }
                }

                // If the style is exactly the change then fast path out.
                if (prev_cell.style_id == cell.style_id) break :style;

                // The style is different. We allow differing background
                // styles but any other change results in a new run.
                const c1 = comparableStyle(style);
                const c2 = comparableStyle(if (cell.hasStyling()) styles[j] else .{});
                if (!c1.eql(c2)) break;
            }

            // Text runs break when font styles change so we need to get
            // the proper style.
            const font_style: font.Style = style: {
                if (style.flags.bold) {
                    if (style.flags.italic) break :style .bold_italic;
                    break :style .bold;
                }

                if (style.flags.italic) break :style .italic;
                break :style .regular;
            };

            // Determine the presentation format for this glyph.
            const presentation: ?font.Presentation = if (cell.hasGrapheme()) p: {
                // We only check the FIRST codepoint because I believe the
                // presentation format must be directly adjacent to the codepoint.
                const cps = graphemes[j];
                assert(cps.len > 0);
                if (cps[0] == 0xFE0E) break :p .text;
                if (cps[0] == 0xFE0F) break :p .emoji;

                // A skin tone modifier implies emoji presentation for its
                // base (UTS #51, section 2.4).
                if (cps[0] >= 0x1F3FB and cps[0] <= 0x1F3FF) break :p .emoji;
                break :p null;
            } else emoji: {
                // If we're not a grapheme, our individual char could be
                // an emoji so we want to check if we expect emoji presentation.
                // The font grid indexForCodepoint we use below will do this
                // automatically.
                break :emoji null;
            };

            // If our cursor is on this line then we break the run around the
            // cursor. This means that any row with a cursor has at least
            // three breaks: before, exactly the cursor, and after.
            //
            // We do not break a cell that is exactly the grapheme. If there
            // are cells following that contain joiners, we allow those to
            // break. This creates an effect where hovering over an emoji
            // such as a skin-tone emoji is fine, but hovering over the
            // joiners will show the joiners allowing you to modify the
            // emoji.
            if (!cell.hasGrapheme()) {
                if (self.opts.cursor_x) |cursor_x| {
                    // Exactly: self.i is the cursor and we iterated once. This
                    // means that we started exactly at the cursor and did at
                    // exactly one iteration. Why exactly one? Because we may
                    // start at our cursor but do many if our cursor is exactly
                    // on an emoji.
                    if (self.i == cursor_x and j == self.i + 1) break;

                    // Before: up to and not including the cursor. This means
                    // that we started before the cursor (self.i < cursor_x)
                    // and j is now at the cursor meaning we haven't yet processed
                    // the cursor.
                    if (self.i < cursor_x and j == cursor_x) {
                        assert(j > 0);
                        break;
                    }

                    // After: after the cursor. We don't need to do anything
                    // special, we just let the run complete.
                }
            }

            // We need to find a font that supports this character. If
            // there are additional zero-width codepoints (to form a single
            // grapheme, i.e. combining characters), we need to find a font
            // that supports all of them.
            const font_info: struct {
                idx: font.Collection.Index,
                fallback: ?u32 = null,
            } = font_info: {
                // If we find a font that supports this entire grapheme
                // then we use that.
                const grapheme_idx = try self.indexForCell(
                    alloc,
                    cell,
                    graphemes[j],
                    font_style,
                    presentation,
                );

                // A decomposed Hangul syllable that only a fallback font
                // supports is drawn as its precomposed syllable instead, if
                // a configured font has that. Many Korean fonts have every
                // syllable but not the conjoining jamo, and the same
                // syllable should not change font with how it was encoded.
                if (cell.hasGrapheme() and
                    (grapheme_idx == null or self.opts.grid.isFallback(grapheme_idx.?)))
                syllable: {
                    const syllable = hangulSyllable(
                        cell.codepoint(),
                        graphemes[j],
                    ) orelse break :syllable;
                    const idx = try self.opts.grid.getIndex(
                        alloc,
                        syllable,
                        font_style,
                        presentation,
                    ) orelse break :syllable;
                    if (self.opts.grid.isFallback(idx)) break :syllable;
                    break :font_info .{ .idx = idx, .fallback = syllable };
                }

                if (grapheme_idx) |idx| break :font_info .{ .idx = idx };

                // Otherwise we need a fallback character. Prefer the
                // official replacement character.
                if (try self.opts.grid.getIndex(
                    alloc,
                    0xFFFD, // replacement char
                    font_style,
                    presentation,
                )) |idx| break :font_info .{ .idx = idx, .fallback = 0xFFFD };

                // Fallback to space
                if (try self.opts.grid.getIndex(
                    alloc,
                    ' ',
                    font_style,
                    presentation,
                )) |idx| break :font_info .{ .idx = idx, .fallback = ' ' };

                // We can't render at all. This is a bug, we should always
                // have a font that can render a space.
                unreachable;
            };

            //log.warn("char={x} info={}", .{ cell.char, font_info });
            if (j == self.i) current_font = font_info.idx;

            // If our fonts are not equal, then we're done with our run.
            if (font_info.idx != current_font) break;

            // If we're a fallback character, add that and continue; we
            // don't want to add the entire grapheme.
            if (font_info.fallback) |cp| {
                try self.addCodepoint(&hasher, cp, @intCast(cluster));
                continue;
            }

            // If we're a Kitty unicode placeholder then we add a blank.
            if (cell.codepoint() == terminal.kitty.graphics.unicode.placeholder) {
                try self.addCodepoint(&hasher, ' ', @intCast(cluster));
                continue;
            }

            // Add all the codepoints for our grapheme
            try self.addCodepoint(
                &hasher,
                if (cell.codepoint() == 0) ' ' else cell.codepoint(),
                @intCast(cluster),
            );
            if (cell.hasGrapheme()) {
                for (graphemes[j]) |cp| {
                    // Do not send presentation modifiers
                    if (cp == 0xFE0E or cp == 0xFE0F) continue;
                    try self.addCodepoint(&hasher, cp, @intCast(cluster));
                }
            }
        }

        // Finalize our buffer
        self.hooks.finalize();

        // Add our length to the hash as an additional mechanism to avoid collisions
        autoHash(&hasher, j - self.i);

        // Add our font index
        autoHash(&hasher, current_font);

        // Move our cursor. Must defer since we use self.i below.
        defer self.i = j;

        return .{
            .hash = hasher.final(),
            .offset = @intCast(self.i),
            .cells = @intCast(j - self.i),
            .grid = self.opts.grid,
            .font_index = current_font,
        };
    }

    fn addCodepoint(self: *RunIterator, hasher: anytype, cp: u32, cluster: u32) !void {
        autoHash(hasher, cp);
        autoHash(hasher, cluster);
        try self.hooks.addCodepoint(cp, cluster);
    }

    /// Find a font index that supports the grapheme for the given cell,
    /// or null if no such font exists.
    ///
    /// This is used to find a font that supports the entire grapheme.
    /// We look for fonts that support each individual codepoint and then
    /// find the common font amongst all candidates.
    ///
    /// Emoji presentation implied by a skin tone modifier is only a
    /// preference: if no font supports it, we search again without one.
    fn indexForCell(
        self: *RunIterator,
        alloc: Allocator,
        cell: *const terminal.Cell,
        graphemes: []const u21,
        style: font.Style,
        presentation: ?font.Presentation,
    ) !?font.Collection.Index {
        if (cell.isEmpty() or
            cell.codepoint() == 0 or
            cell.codepoint() == terminal.kitty.graphics.unicode.placeholder)
        {
            return try self.opts.grid.getIndex(
                alloc,
                ' ',
                style,
                presentation,
            );
        }

        // Get the font index for the primary codepoint.
        const primary_cp: u32 = cell.codepoint();
        const primary = try self.opts.grid.getIndex(
            alloc,
            primary_cp,
            style,
            presentation,
        ) orelse return null;

        // Easy, and common: we aren't a multi-codepoint grapheme, so
        // we just return whatever index for the cell codepoint.
        if (!cell.hasGrapheme()) return primary;

        // Try the primary font followed by the font selected for each
        // additional codepoint until one supports the entire grapheme.
        var search_presentation = presentation;
        var search_primary = primary;
        search: while (true) {
            candidate: for (0..graphemes.len + 1) |i| {
                const idx = if (i == 0) search_primary else idx: {
                    const cp = graphemes[i - 1];

                    // Ignore Emoji ZWJs
                    if (cp == 0xFE0E or cp == 0xFE0F or cp == 0x200D) continue :candidate;

                    // We explicitly do not require the additional grapheme components
                    // to support the base presentation, since it is common for emoji
                    // fonts to support the base emoji with emoji presentation but not
                    // certain ZWJ-combined characters like the male and female signs.
                    break :idx try self.opts.grid.getIndex(
                        alloc,
                        cp,
                        style,
                        null,
                    ) orelse return null;
                };

                if (!self.opts.grid.hasCodepoint(idx, primary_cp, search_presentation)) continue;
                for (graphemes) |cp| {
                    // Ignore Emoji ZWJs
                    if (cp == 0xFE0E or cp == 0xFE0F or cp == 0x200D) continue;
                    if (!self.opts.grid.hasCodepoint(idx, cp, null)) continue :candidate;
                }
                return idx;
            }

            // Retry a modifier's implied emoji presentation with no
            // preference. This is a loop, not a second call, so that
            // indexForCell stays inlined into next.
            if (search_presentation != .emoji or graphemes[0] == 0xFE0F) return null;
            search_presentation = null;
            search_primary = try self.opts.grid.getIndex(
                alloc,
                primary_cp,
                style,
                null,
            ) orelse return null;
            continue :search;
        }
    }
};

/// The precomposed Hangul syllable for a grapheme of conjoining jamo, using
/// the composition in section 3.12 of the Unicode Standard: a leading
/// consonant and a vowel, or a syllable without a final consonant, followed
/// by an optional final consonant. Returns null unless the whole grapheme
/// composes to a single syllable.
fn hangulSyllable(cp: u21, rest: []const u21) ?u21 {
    const s_base = 0xAC00;
    const l_base = 0x1100;
    const v_base = 0x1161;
    const t_base = 0x11A7;
    const l_count = 19;
    const v_count = 21;
    const t_count = 28;
    const s_count = l_count * v_count * t_count;

    const lv: u21, const tail: []const u21 = if (cp >= l_base and cp < l_base + l_count) lv: {
        if (rest.len == 0) return null;
        const v = rest[0];
        if (v < v_base or v >= v_base + v_count) return null;
        break :lv .{
            s_base + ((cp - l_base) * v_count + (v - v_base)) * t_count,
            rest[1..],
        };
    } else if (cp >= s_base and cp < s_base + s_count and (cp - s_base) % t_count == 0) lv: {
        // A syllable on its own is already precomposed.
        if (rest.len == 0) return null;
        break :lv .{ cp, rest };
    } else return null;

    return switch (tail.len) {
        0 => lv,
        1 => if (tail[0] > t_base and tail[0] < t_base + t_count)
            lv + (tail[0] - t_base)
        else
            null,
        else => null,
    };
}

test hangulSyllable {
    const testing = std.testing;

    // 한: leading, vowel and final consonant
    try testing.expectEqual(0xD55C, hangulSyllable(0x1112, &.{ 0x1161, 0x11AB }));
    // 하: leading and vowel
    try testing.expectEqual(0xD558, hangulSyllable(0x1112, &.{0x1161}));
    // 하 followed by a final consonant
    try testing.expectEqual(0xD55C, hangulSyllable(0xD558, &.{0x11AB}));
    // The first and last syllables
    try testing.expectEqual(0xAC00, hangulSyllable(0x1100, &.{0x1161}));
    try testing.expectEqual(0xD7A3, hangulSyllable(0x1112, &.{ 0x1175, 0x11C2 }));

    // A syllable on its own is not decomposed
    try testing.expectEqual(null, hangulSyllable(0xD558, &.{}));
    // A leading consonant on its own
    try testing.expectEqual(null, hangulSyllable(0x1112, &.{}));
    // A syllable that already has a final consonant
    try testing.expectEqual(null, hangulSyllable(0xD55C, &.{0x11AB}));
    // Old Hangul jamo have no precomposed syllable
    try testing.expectEqual(null, hangulSyllable(0x1113, &.{0x1161}));
    try testing.expectEqual(null, hangulSyllable(0x1112, &.{0x1176}));
    try testing.expectEqual(null, hangulSyllable(0x1112, &.{ 0x1161, 0x11C3 }));
    // U+11A7 is not a final consonant
    try testing.expectEqual(null, hangulSyllable(0x1112, &.{ 0x1161, 0x11A7 }));
    // Anything more than one syllable
    try testing.expectEqual(null, hangulSyllable(0x1112, &.{ 0x1161, 0x11AB, 0x11AB }));
    try testing.expectEqual(null, hangulSyllable(0x1112, &.{ 0x1161, 0x0301 }));
}

/// Returns a style that when compared must be identical for a run to
/// continue.
fn comparableStyle(style: terminal.Style) terminal.Style {
    var s = style;

    // We allow background colors to differ because we'll just paint the
    // cell background whatever the style is, and wherever the glyph
    // lands on top of it will be the color of the glyph.
    s.bg_color = .none;

    return s;
}

test "run iterator: row erased with background" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try terminal.Terminal.init(io, alloc, .{ .cols = 5, .rows = 3 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("\x1b[48;2;255;0;0m\x1b[2K");

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    // The hooks and grid are only used once there is something to shape.
    const it: RunIterator = .init(undefined, .{
        .grid = undefined,
        .cells = state.row_data.get(0).cells.slice(),
    });
    try testing.expectEqual(0, it.max);
}

test "run iterator: row erased with background before a spacer head" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try terminal.Terminal.init(io, alloc, .{ .cols = 5, .rows = 3 });
    defer t.deinit(alloc);

    // Erase the row with a background, then print a wide character in the
    // last column so it wraps and leaves a spacer head behind.
    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("\x1b[48;2;255;0;0m\x1b[2K\x1b[1;5H橋");

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    const cells = state.row_data.get(0).cells.slice();
    try testing.expectEqual(.spacer_head, cells.items(.raw)[4].wide);

    const it: RunIterator = .init(undefined, .{
        .grid = undefined,
        .cells = cells,
    });
    try testing.expectEqual(0, it.max);
}
