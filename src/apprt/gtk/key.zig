const std = @import("std");

const gdk = @import("gdk");
const glib = @import("glib");
const gtk = @import("gtk");

const input = @import("../../input.zig");
const winproto = @import("winproto.zig");

/// Returns a GTK accelerator string from a trigger.
pub fn accelFromTrigger(
    buf: []u8,
    trigger: input.Binding.Trigger,
) error{WriteFailed}!?[:0]const u8 {
    var writer: std.Io.Writer = .fixed(buf);

    // Modifiers
    if (trigger.mods.shift) try writer.writeAll("<Shift>");
    if (trigger.mods.ctrl) try writer.writeAll("<Ctrl>");
    if (trigger.mods.alt) try writer.writeAll("<Alt>");
    if (trigger.mods.super) try writer.writeAll("<Super>");

    // Write our key
    if (!try writeTriggerKey(&writer, trigger)) return null;

    // We need to make the string null terminated.
    try writer.writeByte(0);
    const slice = writer.buffered();
    return slice[0 .. slice.len - 1 :0];
}

/// Returns a XDG-compliant shortcuts string from a trigger.
/// Spec: https://specifications.freedesktop.org/shortcuts-spec/latest/
pub fn xdgShortcutFromTrigger(
    buf: []u8,
    trigger: input.Binding.Trigger,
) error{WriteFailed}!?[:0]const u8 {
    var writer: std.Io.Writer = .fixed(buf);

    // Modifiers
    if (trigger.mods.shift) try writer.writeAll("SHIFT+");
    if (trigger.mods.ctrl) try writer.writeAll("CTRL+");
    if (trigger.mods.alt) try writer.writeAll("ALT+");
    if (trigger.mods.super) try writer.writeAll("LOGO+");

    // Write our key
    // NOTE: While the spec specifies that only libxkbcommon keysyms are
    // expected, using GTK's keysyms should still work as they are identical
    // to *X11's* keysyms (which I assume is a subset of libxkbcommon's).
    // I haven't been able to any evidence to back up that assumption but
    // this works for now
    if (!try writeTriggerKey(&writer, trigger)) return null;

    // We need to make the string null terminated.
    try writer.writeByte(0);
    const slice = writer.buffered();
    return slice[0 .. slice.len - 1 :0];
}

/// Returns the keysym (identical to a GDK keyval) for a trigger key,
/// or null if the trigger has no keysym representation.
pub fn keysymFromTrigger(trigger: input.Binding.Trigger) ?c_uint {
    return switch (trigger.key) {
        .physical => |k| keyvalFromKey(k),
        .unicode => |cp| gdk.unicodeToKeyval(cp),
        .catch_all => null,
    };
}

fn writeTriggerKey(
    writer: *std.Io.Writer,
    trigger: input.Binding.Trigger,
) error{WriteFailed}!bool {
    switch (trigger.key) {
        .physical => |k| {
            const keyval = keyvalFromKey(k) orelse return false;
            try writer.writeAll(std.mem.span(gdk.keyvalName(keyval) orelse return false));
        },

        .unicode => |cp| {
            if (gdk.keyvalName(cp)) |name| {
                try writer.writeAll(std.mem.span(name));
            } else {
                try writer.print("{u}", .{cp});
            }
        },

        .catch_all => return false,
    }

    return true;
}

pub fn translateMods(state: gdk.ModifierType) input.Mods {
    return .{
        .shift = state.shift_mask,
        .ctrl = state.control_mask,
        .alt = state.alt_mask,
        .super = state.super_mask,
        // Lock is dependent on the X settings but we just assume caps lock.
        .caps_lock = state.lock_mask,
    };
}

// Get the unshifted (level 0) keyval for the keycode in the event's
// layout, or zero if there is none.
pub fn keyvalUnshifted(
    widget: *gtk.Widget,
    event: *gdk.KeyEvent,
    keycode: u32,
) c_uint {
    const display = widget.getDisplay();

    // We need to get the currently active keyboard layout so we know
    // what group to look at.
    const layout = event.getLayout();

    // Get all the possible keyboard mappings for this keycode. A keycode is the
    // physical key pressed.
    var keys: [*]gdk.KeymapKey = undefined;
    var keyvals: [*]c_uint = undefined;
    var n_entries: c_int = 0;
    if (display.mapKeycode(keycode, &keys, &keyvals, &n_entries) == 0) return 0;

    defer glib.free(keys);
    defer glib.free(keyvals);

    // debugging:
    // std.log.debug("layout={}", .{layout});
    // for (0..@intCast(n_entries)) |i| {
    //     std.log.debug("keymap key={} codepoint={x}", .{
    //         keys[i],
    //         gdk.keyvalToUnicode(keyvals[i]),
    //     });
    // }

    for (0..@intCast(n_entries)) |i| {
        if (keys[i].f_group == layout and
            keys[i].f_level == 0)
        {
            return keyvals[i];
        }
    }

    return 0;
}

/// Returns the mods to use a key event from a GTK event.
/// This requires a lot of context because the GdkEvent
/// doesn't contain enough on its own.
pub fn eventMods(
    event: *gdk.Event,
    physical_key: input.Key,
    gtk_mods: gdk.ModifierType,
    action: input.Action,
    app_winproto: *winproto.App,
) input.Mods {
    const device = event.getDevice();

    var mods = app_winproto.eventMods(device, gtk_mods);
    mods.num_lock = if (device) |d| d.getNumLockState() != 0 else false;

    // We use the physical key to determine sided modifiers. As
    // far as I can tell there's no other way to reliably determine
    // this.
    //
    // We also set the main modifier to true if either side is true,
    // since on both X11/Wayland, GTK doesn't set the main modifier
    // if only the modifier key is pressed, but our core logic
    // relies on it.
    switch (physical_key) {
        .shift_left => {
            mods.shift = action != .release;
            mods.sides.shift = .left;
        },

        .shift_right => {
            mods.shift = action != .release;
            mods.sides.shift = .right;
        },

        .control_left => {
            mods.ctrl = action != .release;
            mods.sides.ctrl = .left;
        },

        .control_right => {
            mods.ctrl = action != .release;
            mods.sides.ctrl = .right;
        },

        .alt_left => {
            mods.alt = action != .release;
            mods.sides.alt = .left;
        },

        .alt_right => {
            mods.alt = action != .release;
            mods.sides.alt = .right;
        },

        .meta_left => {
            mods.super = action != .release;
            mods.sides.super = .left;
        },

        .meta_right => {
            mods.super = action != .release;
            mods.sides.super = .right;
        },

        else => {},
    }

    return mods;
}

/// Returns an input key from a keyval or null if we don't have a mapping.
pub fn keyFromKeyval(keyval: c_uint) ?input.Key {
    for (keymap) |entry| {
        if (entry[0] == keyval) return entry[1];
    }

    return null;
}

/// Returns the logical key after applying any eligible XKB remapping.
///
/// Modifier keyvals that Ghostty doesn't represent must not fall back to the
/// physical key. XKB can turn any physical key into a modifier, and using the
/// original key in that case would encode an unrelated key press.
pub fn remapKey(
    physical_key: input.Key,
    keyval: c_uint,
    keyval_unshifted: c_uint,
    is_modifier: bool,
) input.Key {
    if (keyFromKeyval(keyval)) |remapped| {
        if (physical_key.shouldBeRemappable() or remapped.shouldBeRemappable())
            return remapped;
    }

    if (is_modifier or isModifierKeyval(keyval)) return .unidentified;

    // Our keymap only has unshifted keyvals for most keys, so a key that XKB
    // remapped (e.g. right control to slash) isn't found above when a level
    // modifier is held. Identify it by its unshifted keyval instead so that
    // it is the same key at every level.
    //
    // This doesn't apply to text on a key that isn't a text key when unshifted.
    // For example, some layouts have a decimal separator that isn't in our
    // keymap above KP_Delete, and typing it must not delete.
    const is_text = isTextKeyval(keyval);
    if (!is_text or isTextKeyval(keyval_unshifted)) unshifted: {
        const remapped = keyFromKeyval(keyval_unshifted) orelse break :unshifted;
        if (physical_key.shouldBeRemappable() or remapped.shouldBeRemappable())
            return remapped;
    }

    // A key that produces text isn't acting as a modifier no matter
    // what is printed on it.
    if (is_text and physical_key.modifier()) return .unidentified;

    return physical_key;
}

/// Returns whether a keyval produces printable text.
fn isTextKeyval(keyval: c_uint) bool {
    const cp = gdk.keyvalToUnicode(keyval);
    return cp >= 0x20 and cp != 0x7F;
}

/// Returns whether a keyval has modifier semantics that GDK may not expose
/// through `gdk_key_event_is_modifier`.
///
/// In particular, XKB can report ISO level and group modifiers as keyvals
/// such as `Mode_switch` while GDK reports that the event is not a modifier.
fn isModifierKeyval(keyval: c_uint) bool {
    return switch (keyval) {
        gdk.KEY_Shift_L,
        gdk.KEY_Shift_R,
        gdk.KEY_Shift_Lock,
        gdk.KEY_Control_L,
        gdk.KEY_Control_R,
        gdk.KEY_Caps_Lock,
        gdk.KEY_Meta_L,
        gdk.KEY_Meta_R,
        gdk.KEY_Alt_L,
        gdk.KEY_Alt_R,
        gdk.KEY_Super_L,
        gdk.KEY_Super_R,
        gdk.KEY_Hyper_L,
        gdk.KEY_Hyper_R,
        gdk.KEY_Num_Lock,
        gdk.KEY_Mode_switch,
        gdk.KEY_ISO_Lock,
        gdk.KEY_ISO_Level2_Latch,
        gdk.KEY_ISO_Level3_Shift,
        gdk.KEY_ISO_Level3_Latch,
        gdk.KEY_ISO_Level3_Lock,
        gdk.KEY_ISO_Level5_Shift,
        gdk.KEY_ISO_Level5_Latch,
        gdk.KEY_ISO_Level5_Lock,
        gdk.KEY_ISO_Group_Latch,
        gdk.KEY_ISO_Group_Lock,
        => true,

        else => false,
    };
}

test "remap key" {
    const testing = std.testing;

    // XKB remaps between non-writing-system keys are honored.
    try testing.expectEqual(
        input.Key.escape,
        remapKey(.caps_lock, gdk.KEY_Escape, gdk.KEY_Escape, false),
    );

    // They are also honored when shift changes the keyval.
    try testing.expectEqual(
        input.Key.tab,
        remapKey(.caps_lock, gdk.KEY_ISO_Left_Tab, gdk.KEY_Tab, false),
    );

    // Writing-system keys retain their physical identity.
    try testing.expectEqual(
        input.Key.key_a,
        remapKey(.key_a, gdk.KEY_b, gdk.KEY_b, false),
    );

    // GDK doesn't identify Mode_switch as a modifier, but it must not fall
    // back to the physical key.
    try testing.expectEqual(
        input.Key.unidentified,
        remapKey(.delete, gdk.KEY_Mode_switch, gdk.KEY_Mode_switch, false),
    );

    // GDK's modifier flag also covers custom modifier actions whose keyval
    // Ghostty doesn't represent.
    try testing.expectEqual(
        input.Key.unidentified,
        remapKey(.delete, gdk.KEY_VoidSymbol, gdk.KEY_VoidSymbol, true),
    );

    // The br(thinkpad) layout has slash/question on right control. It must
    // be the same key at every level and never act as control.
    for ([_]c_uint{
        gdk.KEY_slash,
        gdk.KEY_question,
        gdk.KEY_degree,
    }) |keyval| try testing.expectEqual(
        input.Key.slash,
        remapKey(.control_right, keyval, gdk.KEY_slash, false),
    );

    // Text that we have no key for isn't a modifier either.
    try testing.expectEqual(
        input.Key.unidentified,
        remapKey(.control_right, gdk.KEY_ccedilla, gdk.KEY_ccedilla, false),
    );

    // Text above a function key isn't that function key. This is the Arabic
    // decimal separator above KP_Delete from the kpdl(momayyezoss) layout.
    try testing.expectEqual(
        input.Key.numpad_decimal,
        remapKey(.numpad_decimal, 0x100066B, gdk.KEY_KP_Delete, false),
    );

    // An unmodified modifier key is still itself.
    try testing.expectEqual(
        input.Key.control_right,
        remapKey(.control_right, gdk.KEY_Control_R, gdk.KEY_Control_R, true),
    );
}

/// Returns a keyval from an input key or null if we don't have a mapping.
pub fn keyvalFromKey(key: input.Key) ?c_uint {
    switch (key) {
        inline else => |key_comptime| {
            return comptime value: {
                @setEvalBranchQuota(50_000);
                for (keymap) |entry| {
                    if (entry[1] == key_comptime) break :value entry[0];
                }

                break :value null;
            };
        },
    }
}

/// Converts a trigger to a human-readable label for display in UI.
///
/// Uses GTK accelerator-style formatting (e.g., "Ctrl+Shift+A").
/// Returns false if the trigger cannot be formatted (e.g., catch_all).
pub fn labelFromTrigger(
    writer: *std.Io.Writer,
    trigger: input.Binding.Trigger,
) std.Io.Writer.Error!bool {
    // Modifiers first, using human-readable format
    if (trigger.mods.super) try writer.writeAll("Super+");
    if (trigger.mods.ctrl) try writer.writeAll("Ctrl+");
    if (trigger.mods.alt) try writer.writeAll("Alt+");
    if (trigger.mods.shift) try writer.writeAll("Shift+");

    // Write the key
    return writeTriggerKeyLabel(writer, trigger);
}

/// Writes the key portion of a trigger in human-readable format.
fn writeTriggerKeyLabel(
    writer: *std.Io.Writer,
    trigger: input.Binding.Trigger,
) error{WriteFailed}!bool {
    switch (trigger.key) {
        .physical => |k| {
            const keyval = keyvalFromKey(k) orelse return false;
            const name = gdk.keyvalName(keyval) orelse return false;
            // Capitalize the first letter for nicer display
            const span = std.mem.span(name);
            if (span.len > 0) {
                if (span[0] >= 'a' and span[0] <= 'z') {
                    try writer.writeByte(span[0] - 'a' + 'A');
                    if (span.len > 1) try writer.writeAll(span[1..]);
                } else {
                    try writer.writeAll(span);
                }
            }
        },

        .unicode => |cp| {
            // Try to get a nice name from GDK first
            if (gdk.keyvalName(cp)) |name| {
                const span = std.mem.span(name);
                if (span.len > 0) {
                    // Capitalize the first letter for nicer display
                    if (span[0] >= 'a' and span[0] <= 'z') {
                        try writer.writeByte(span[0] - 'a' + 'A');
                        if (span.len > 1) try writer.writeAll(span[1..]);
                    } else {
                        try writer.writeAll(span);
                    }
                }
            } else {
                // Fall back to printing the character
                try writer.print("{u}", .{cp});
            }
        },

        .catch_all => return false,
    }

    return true;
}

test "accelFromTrigger" {
    const testing = std.testing;
    var buf: [256]u8 = undefined;

    try testing.expectEqualStrings("<Super>q", (try accelFromTrigger(&buf, .{
        .mods = .{ .super = true },
        .key = .{ .unicode = 'q' },
    })).?);

    try testing.expectEqualStrings("<Shift><Ctrl><Alt><Super>backslash", (try accelFromTrigger(&buf, .{
        .mods = .{ .ctrl = true, .alt = true, .super = true, .shift = true },
        .key = .{ .unicode = 92 },
    })).?);
}

test "xdgShortcutFromTrigger" {
    const testing = std.testing;
    var buf: [256]u8 = undefined;

    try testing.expectEqualStrings("LOGO+q", (try xdgShortcutFromTrigger(&buf, .{
        .mods = .{ .super = true },
        .key = .{ .unicode = 'q' },
    })).?);

    try testing.expectEqualStrings("SHIFT+CTRL+ALT+LOGO+backslash", (try xdgShortcutFromTrigger(&buf, .{
        .mods = .{ .ctrl = true, .alt = true, .super = true, .shift = true },
        .key = .{ .unicode = 92 },
    })).?);
}

test "keysymFromTrigger" {
    const testing = std.testing;

    // Unicode keys use the keysym numbering (latin-1 maps directly).
    try testing.expectEqual(@as(?c_uint, 'q'), keysymFromTrigger(.{
        .mods = .{ .super = true },
        .key = .{ .unicode = 'q' },
    }));

    // Physical keys map through our keymap.
    try testing.expectEqual(@as(?c_uint, gdk.KEY_a), keysymFromTrigger(.{
        .mods = .{},
        .key = .{ .physical = .key_a },
    }));

    // catch_all has no keysym representation.
    try testing.expectEqual(@as(?c_uint, null), keysymFromTrigger(.{
        .mods = .{},
        .key = .catch_all,
    }));
}

test "labelFromTrigger" {
    const testing = std.testing;

    // Simple unicode key with modifier
    {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        try testing.expect(try labelFromTrigger(&buf.writer, .{
            .mods = .{ .super = true },
            .key = .{ .unicode = 'q' },
        }));
        try testing.expectEqualStrings("Super+Q", buf.written());
    }

    // Multiple modifiers
    {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        try testing.expect(try labelFromTrigger(&buf.writer, .{
            .mods = .{ .ctrl = true, .alt = true, .super = true, .shift = true },
            .key = .{ .unicode = 92 },
        }));
        try testing.expectEqualStrings("Super+Ctrl+Alt+Shift+Backslash", buf.written());
    }

    // Physical key
    {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        try testing.expect(try labelFromTrigger(&buf.writer, .{
            .mods = .{ .ctrl = true },
            .key = .{ .physical = .key_a },
        }));
        try testing.expectEqualStrings("Ctrl+A", buf.written());
    }

    // No modifiers
    {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        try testing.expect(try labelFromTrigger(&buf.writer, .{
            .mods = .{},
            .key = .{ .physical = .escape },
        }));
        try testing.expectEqualStrings("Escape", buf.written());
    }

    // catch_all returns false
    {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        try testing.expect(!try labelFromTrigger(&buf.writer, .{
            .mods = .{},
            .key = .catch_all,
        }));
    }
}

/// A raw entry in the keymap. Our keymap contains mappings between
/// GDK keys and our own key enum.
const RawEntry = struct { c_uint, input.Key };

const keymap: []const RawEntry = &.{
    .{ gdk.KEY_a, .key_a },
    .{ gdk.KEY_b, .key_b },
    .{ gdk.KEY_c, .key_c },
    .{ gdk.KEY_d, .key_d },
    .{ gdk.KEY_e, .key_e },
    .{ gdk.KEY_f, .key_f },
    .{ gdk.KEY_g, .key_g },
    .{ gdk.KEY_h, .key_h },
    .{ gdk.KEY_i, .key_i },
    .{ gdk.KEY_j, .key_j },
    .{ gdk.KEY_k, .key_k },
    .{ gdk.KEY_l, .key_l },
    .{ gdk.KEY_m, .key_m },
    .{ gdk.KEY_n, .key_n },
    .{ gdk.KEY_o, .key_o },
    .{ gdk.KEY_p, .key_p },
    .{ gdk.KEY_q, .key_q },
    .{ gdk.KEY_r, .key_r },
    .{ gdk.KEY_s, .key_s },
    .{ gdk.KEY_t, .key_t },
    .{ gdk.KEY_u, .key_u },
    .{ gdk.KEY_v, .key_v },
    .{ gdk.KEY_w, .key_w },
    .{ gdk.KEY_x, .key_x },
    .{ gdk.KEY_y, .key_y },
    .{ gdk.KEY_z, .key_z },

    .{ gdk.KEY_0, .digit_0 },
    .{ gdk.KEY_1, .digit_1 },
    .{ gdk.KEY_2, .digit_2 },
    .{ gdk.KEY_3, .digit_3 },
    .{ gdk.KEY_4, .digit_4 },
    .{ gdk.KEY_5, .digit_5 },
    .{ gdk.KEY_6, .digit_6 },
    .{ gdk.KEY_7, .digit_7 },
    .{ gdk.KEY_8, .digit_8 },
    .{ gdk.KEY_9, .digit_9 },

    .{ gdk.KEY_semicolon, .semicolon },
    .{ gdk.KEY_space, .space },
    .{ gdk.KEY_apostrophe, .quote },
    .{ gdk.KEY_comma, .comma },
    .{ gdk.KEY_grave, .backquote },
    .{ gdk.KEY_period, .period },
    .{ gdk.KEY_slash, .slash },
    .{ gdk.KEY_minus, .minus },
    .{ gdk.KEY_equal, .equal },
    .{ gdk.KEY_bracketleft, .bracket_left },
    .{ gdk.KEY_bracketright, .bracket_right },
    .{ gdk.KEY_backslash, .backslash },

    .{ gdk.KEY_Up, .arrow_up },
    .{ gdk.KEY_Down, .arrow_down },
    .{ gdk.KEY_Right, .arrow_right },
    .{ gdk.KEY_Left, .arrow_left },
    .{ gdk.KEY_Home, .home },
    .{ gdk.KEY_End, .end },
    .{ gdk.KEY_Insert, .insert },
    .{ gdk.KEY_Delete, .delete },
    .{ gdk.KEY_Caps_Lock, .caps_lock },
    .{ gdk.KEY_Scroll_Lock, .scroll_lock },
    .{ gdk.KEY_Num_Lock, .num_lock },
    .{ gdk.KEY_Page_Up, .page_up },
    .{ gdk.KEY_Page_Down, .page_down },
    .{ gdk.KEY_Escape, .escape },
    .{ gdk.KEY_Return, .enter },
    .{ gdk.KEY_Tab, .tab },
    .{ gdk.KEY_BackSpace, .backspace },
    .{ gdk.KEY_Print, .print_screen },
    .{ gdk.KEY_Pause, .pause },

    .{ gdk.KEY_F1, .f1 },
    .{ gdk.KEY_F2, .f2 },
    .{ gdk.KEY_F3, .f3 },
    .{ gdk.KEY_F4, .f4 },
    .{ gdk.KEY_F5, .f5 },
    .{ gdk.KEY_F6, .f6 },
    .{ gdk.KEY_F7, .f7 },
    .{ gdk.KEY_F8, .f8 },
    .{ gdk.KEY_F9, .f9 },
    .{ gdk.KEY_F10, .f10 },
    .{ gdk.KEY_F11, .f11 },
    .{ gdk.KEY_F12, .f12 },
    .{ gdk.KEY_F13, .f13 },
    .{ gdk.KEY_F14, .f14 },
    .{ gdk.KEY_F15, .f15 },
    .{ gdk.KEY_F16, .f16 },
    .{ gdk.KEY_F17, .f17 },
    .{ gdk.KEY_F18, .f18 },
    .{ gdk.KEY_F19, .f19 },
    .{ gdk.KEY_F20, .f20 },
    .{ gdk.KEY_F21, .f21 },
    .{ gdk.KEY_F22, .f22 },
    .{ gdk.KEY_F23, .f23 },
    .{ gdk.KEY_F24, .f24 },
    .{ gdk.KEY_F25, .f25 },

    .{ gdk.KEY_KP_0, .numpad_0 },
    .{ gdk.KEY_KP_1, .numpad_1 },
    .{ gdk.KEY_KP_2, .numpad_2 },
    .{ gdk.KEY_KP_3, .numpad_3 },
    .{ gdk.KEY_KP_4, .numpad_4 },
    .{ gdk.KEY_KP_5, .numpad_5 },
    .{ gdk.KEY_KP_6, .numpad_6 },
    .{ gdk.KEY_KP_7, .numpad_7 },
    .{ gdk.KEY_KP_8, .numpad_8 },
    .{ gdk.KEY_KP_9, .numpad_9 },
    .{ gdk.KEY_KP_Decimal, .numpad_decimal },
    .{ gdk.KEY_KP_Divide, .numpad_divide },
    .{ gdk.KEY_KP_Multiply, .numpad_multiply },
    .{ gdk.KEY_KP_Subtract, .numpad_subtract },
    .{ gdk.KEY_KP_Add, .numpad_add },
    .{ gdk.KEY_KP_Enter, .numpad_enter },
    .{ gdk.KEY_KP_Equal, .numpad_equal },

    .{ gdk.KEY_KP_Separator, .numpad_separator },
    .{ gdk.KEY_KP_Left, .numpad_left },
    .{ gdk.KEY_KP_Right, .numpad_right },
    .{ gdk.KEY_KP_Up, .numpad_up },
    .{ gdk.KEY_KP_Down, .numpad_down },
    .{ gdk.KEY_KP_Page_Up, .numpad_page_up },
    .{ gdk.KEY_KP_Page_Down, .numpad_page_down },
    .{ gdk.KEY_KP_Home, .numpad_home },
    .{ gdk.KEY_KP_End, .numpad_end },
    .{ gdk.KEY_KP_Insert, .numpad_insert },
    .{ gdk.KEY_KP_Delete, .numpad_delete },
    .{ gdk.KEY_KP_Begin, .numpad_begin },

    .{ gdk.KEY_Copy, .copy },
    .{ gdk.KEY_Cut, .cut },
    .{ gdk.KEY_Paste, .paste },

    .{ gdk.KEY_Shift_L, .shift_left },
    .{ gdk.KEY_Control_L, .control_left },
    .{ gdk.KEY_Alt_L, .alt_left },
    .{ gdk.KEY_Super_L, .meta_left },
    .{ gdk.KEY_Shift_R, .shift_right },
    .{ gdk.KEY_Control_R, .control_right },
    .{ gdk.KEY_Alt_R, .alt_right },
    .{ gdk.KEY_Super_R, .meta_right },

    // TODO: media keys
};
