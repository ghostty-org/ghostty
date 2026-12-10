//! This file contains all the logic for building a Windows key record
//! (KEY_EVENT_RECORD) for win32-input-mode. The encoder from this to
//! vt bytes is in key_encode.zig.
//!
//! Spec: https://github.com/microsoft/terminal/blob/main/doc/specs/%234999%20-%20Improved%20keyboard%20handling%20in%20Conpty.md
//!
//! All values in this file were sourced from the real values produced
//! in a Windows 11 console window on a US layout and from Windows' own
//! documented tables for that layout (MapVirtualKeyEx and ToUnicodeEx).
//! The choices for other layouts in `charVirtualKey` and `ctrlChar` come
//! from the same tables for every layout that ships with Windows 11.
//!
//! Note that this doesn't make our encoding layout-unaware. The caller
//! can provide a win32 key event which is layout-aware and we'll use those
//! values. We fall back to our extracted layout tables only when this isn't
//! specified.

const std = @import("std");
const builtin = @import("builtin");
const key = @import("key.zig");
const keycodes = @import("keycodes.zig");
const OptionAsAlt = @import("config.zig").OptionAsAlt;

/// A key record, without its repeat count, which is always 1.
pub const Record = struct {
    /// wVirtualKeyCode
    vk: u8,

    /// wVirtualScanCode, without the 0xE0 prefix of an extended key.
    /// That prefix is the enhanced bit in `state`.
    sc: u8,

    /// The character, as a codepoint. A record carries one UTF-16 code
    /// unit, so the encoder splits a character outside the Basic
    /// Multilingual Plane into two records.
    char: u21,

    down: bool,

    state: ControlKeyState,

    /// The `dwControlKeyState` bits of a key record.
    pub const ControlKeyState = packed struct(u16) {
        right_alt: bool = false,
        left_alt: bool = false,
        right_ctrl: bool = false,
        left_ctrl: bool = false,
        shift: bool = false,
        num_lock: bool = false,
        scroll_lock: bool = false,
        caps_lock: bool = false,
        enhanced: bool = false,
        _padding: u7 = 0,

        pub fn int(self: ControlKeyState) u16 {
            return @bitCast(self);
        }
    };

    /// Build the key record for a key event. Returns null for a key that
    /// has no virtual key code.
    ///
    /// The virtual key code, scan code and character come from
    /// `event.win32` when it has them. Windows applies Num Lock and
    /// Ctrl+Break to the virtual key codes it reports, so a code from
    /// `event.win32` is used unchanged.
    ///
    /// `option_as_alt` is the macOS option-as-alt setting. It is ignored on
    /// other platforms.
    pub fn fromEvent(event: key.KeyEvent, option_as_alt: OptionAsAlt) ?Record {
        const mods = event.mods;
        const down = event.action != .release;
        const given_vk = givenCode(event.win32.virtual_key);
        const given_sc = givenCode(event.win32.scan_code);

        // Ghostty has separate keys for the keypad's navigation functions,
        // which Windows reports as the keypad digit keys with Num Lock off.
        const physical: key.Key, const nav_key = switch (event.key) {
            .numpad_insert => .{ .numpad_0, true },
            .numpad_end => .{ .numpad_1, true },
            .numpad_down => .{ .numpad_2, true },
            .numpad_page_down => .{ .numpad_3, true },
            .numpad_left => .{ .numpad_4, true },
            .numpad_begin => .{ .numpad_5, true },
            .numpad_right => .{ .numpad_6, true },
            .numpad_home => .{ .numpad_7, true },
            .numpad_up => .{ .numpad_8, true },
            .numpad_page_up => .{ .numpad_9, true },
            .numpad_delete => .{ .numpad_decimal, true },
            else => .{ event.key, false },
        };

        // A keypad digit key that typed its digit means Num Lock is on, even
        // if the mods don't say so. macOS never reports Num Lock, and a Mac
        // keypad always types digits. Without this we would send an Up arrow
        // that carries an "8", which no Windows keyboard produces.
        const nav_vk = numLockOffVirtualKey(physical);
        const typed_char = nav_vk != null and
            !nav_key and
            typedNumLockChar(event, physical);
        const num_lock = mods.num_lock or typed_char;

        // Every record carries the side of each held modifier and the lock
        // state, as a real keyboard's records do. WezTerm and xterm.js never
        // set the lock bits, and Contour never sets the side bits.
        var state: ControlKeyState = .{
            .shift = mods.shift,
            .left_ctrl = mods.ctrl and mods.sides.ctrl == .left,
            .right_ctrl = mods.ctrl and mods.sides.ctrl == .right,
            .caps_lock = mods.caps_lock,
            .num_lock = num_lock,
        };

        // A modifier key's own bit is set while it is down and clear in its
        // release, whatever the platform put in the event's mods.
        switch (physical) {
            .shift_left, .shift_right => state.shift = down,
            .control_left, .control_right => {
                state.left_ctrl = down and physical == .control_left;
                state.right_ctrl = down and physical == .control_right;
            },
            else => {},
        }

        // Alt comes last because a macOS Option key can also set left Ctrl.
        // Like the modifier keys above, an Alt key's own event uses its own
        // side and whether it is down.
        const alt_down: bool, const alt_right: bool = switch (physical) {
            .alt_left => .{ down, false },
            .alt_right => .{ down, true },
            else => .{ mods.alt, mods.sides.alt == .right },
        };
        if (alt_down) {
            if (optionIsAltGr(alt_right, option_as_alt)) {
                // A macOS Option key that types text, rather than acting as
                // Alt, is reported the way Windows reports AltGr, as right Alt
                // with left Ctrl. A Windows program reads left Alt with a
                // character as an Alt shortcut, so Option+A typing "å" would
                // run PSReadLine's Alt+A binding instead of inserting "å".
                state.right_alt = true;
                state.left_ctrl = true;
            } else if (alt_right) {
                state.right_alt = true;
            } else {
                state.left_alt = true;
            }
        }

        // A keypad digit is a navigation key when Num Lock is off, and also
        // when Shift is held with Num Lock on. In the second case Windows
        // clears the Shift bit in the key's record. It also sends a Shift
        // release before the key and a Shift press after it, which Windows
        // Terminal, WezTerm and Contour pass on. We send only the key's own
        // record, which is all the host and programs need.
        //
        // A virtual key code from Windows already says which it is.
        const is_nav = if (given_vk) |vk|
            nav_vk != null and nav_vk.? == vk
        else
            nav_vk != null and !typed_char and
                (nav_key or !num_lock or mods.shift);
        if (is_nav and num_lock and mods.shift and !nav_key) {
            state.shift = false;
        }

        // Ctrl turns Pause into Break. Windows reports Break as VK_CANCEL
        // with scan code E0 46, in both the press and the release, with or
        // without Alt. The host raises CTRL_BREAK_EVENT only for VK_CANCEL,
        // so the VK_PAUSE record that Windows Terminal and WezTerm send for
        // Ctrl+Pause never breaks anything.
        const ctrl_break = if (given_vk) |vk|
            vk == 0x03
        else
            physical == .pause and mods.ctrl;

        const vk: u8 = given_vk orelse if (ctrl_break)
            0x03
        else if (is_nav)
            nav_vk.?
        else
            virtualKey(physical, event.unshifted_codepoint);
        if (vk == 0) return null;

        // Programs use scan codes. Turbo Vision, for example, decodes keys
        // by scan code. Contour sends 0 for every key. `keycodes.entries`
        // only exists on platforms with native keycodes, so we search the
        // raw table, which every platform has, by the key's W3C code.
        //
        // The 0xE0 prefix marks an extended key, as in the table.
        const scan: u32 = if (given_sc) |sc|
            @as(u32, if (event.win32.extended) 0xE000 else 0) | sc
        else if (ctrl_break) 0xE046 else scan: {
            const code = physical.w3c();
            for (keycodes.raw_entries) |raw| {
                if (std.mem.eql(u8, raw[5], code)) break :scan raw[3];
            }
            break :scan 0;
        };
        state.enhanced = scan >> 8 == 0xE0;

        return .{
            .vk = vk,
            .sc = @truncate(scan),
            .char = givenChar(event) orelse
                recordChar(event, physical, vk, is_nav),
            .down = down,
            .state = state,
        };
    }
};

/// A virtual key code or scan code from `KeyEvent.win32`, or null if it
/// isn't set. Both are 8 bits in a key record. A larger value can't have
/// come from Windows, so it counts as not set.
fn givenCode(v: u16) ?u8 {
    if (v == 0 or v > 0xFF) return null;
    return @intCast(v);
}

/// The record's character from `KeyEvent.win32`, or null if it isn't
/// set.
fn givenChar(event: key.KeyEvent) ?u21 {
    const win = event.win32;
    if (!win.has_unicode_char) return null;

    // A character outside the Basic Multilingual Plane is two UTF-16
    // units, and Windows sends one record for each. `unicode_char` holds
    // only one of them, so the record takes the whole character from the
    // text, and the encoder splits it.
    if (std.unicode.utf16IsHighSurrogate(win.unicode_char) or
        std.unicode.utf16IsLowSurrogate(win.unicode_char))
    {
        if (event.action != .release) {
            if (singleCodepoint(event.utf8)) |cp| {
                if (cp > 0xFFFF) return cp;
            }
        }
    }

    return win.unicode_char;
}

/// Whether the macOS Option key on this side is reported as AltGr,
/// because the option-as-alt setting has it type text instead of acting
/// as Alt. Always false on other platforms.
fn optionIsAltGr(right: bool, option_as_alt: OptionAsAlt) bool {
    if (comptime !builtin.target.os.tag.isDarwin()) return false;
    return switch (option_as_alt) {
        .false => true,
        .true => false,
        .left => right,
        .right => !right,
    };
}

/// Whether the event's text or unshifted codepoint is what this keypad
/// key types with Num Lock on. The decimal key types a comma on some
/// layouts, so a comma counts too.
fn typedNumLockChar(event: key.KeyEvent, physical: key.Key) bool {
    const want = numLockOnChar(physical) orelse return false;
    const typed = [_]u21{
        event.unshifted_codepoint,
        singleCodepoint(event.utf8) orelse 0,
    };
    for (typed) |cp| {
        if (cp == want or (want == '.' and cp == ',')) return true;
    }
    return false;
}

/// The character a keypad digit or decimal key types with Num Lock on.
fn numLockOnChar(k: key.Key) ?u21 {
    return switch (k) {
        .numpad_0,
        .numpad_1,
        .numpad_2,
        .numpad_3,
        .numpad_4,
        .numpad_5,
        .numpad_6,
        .numpad_7,
        .numpad_8,
        .numpad_9,
        => '0' + @as(u21, @intCast(@backingInt(k) - @backingInt(key.Key.numpad_0))),
        .numpad_decimal => '.',
        else => null,
    };
}

/// The codepoint of text that is exactly one codepoint, or null.
fn singleCodepoint(utf8: []const u8) ?u21 {
    const view = std.unicode.Utf8View.init(utf8) catch return null;
    var it = view.iterator();
    const cp = it.nextCodepoint() orelse return null;
    if (it.nextCodepoint() != null) return null;
    return cp;
}

/// Returns true if the event's text is what its key typed, and so
/// belongs in the key record. Text that no single key typed, such as a
/// composed string or input method text confirmed with Enter, is
/// written to the host as it is, as Windows Terminal does.
pub fn isKeyText(event: key.KeyEvent) bool {
    const cp = singleCodepoint(event.utf8) orelse return false;

    // Control characters belong to keys such as Enter and Backspace.
    if (cp < 0x20 or cp == 0x7F) return true;

    // A key with a virtual key code from Windows typed the text, unless
    // an input method used the key. Windows reports that key as
    // VK_PROCESSKEY.
    if (givenCode(event.win32.virtual_key)) |vk| return vk != 0xE5;

    // Everything else must come from a key that types text.
    return isTextKey(event.key);
}

/// The character in a key record for this event.
fn recordChar(
    event: key.KeyEvent,
    physical: key.Key,
    vk: u8,
    is_nav: bool,
) u21 {
    const mods = event.mods;

    // A key released while Alt is held has no character. Windows
    // Terminal, WezTerm, Contour and xterm.js repeat the press's
    // character instead.
    if (event.action == .release and mods.alt) return 0;

    // A navigation key has no character, even if the event has text.
    if (is_nav) return 0;

    // The event's own text, unless Ctrl changed it. Ctrl and Alt that
    // the layout used to type the text, as with AltGr, don't count.
    if (!event.effectiveMods().ctrl and isKeyText(event)) {
        const cp = singleCodepoint(event.utf8).?;
        if (cp >= 0x20 and cp != 0x7F) return cp;
    }

    // Ctrl with Alt types nothing on a layout without AltGr.
    if (mods.ctrl and mods.alt) return 0;
    if (mods.ctrl) return ctrlChar(
        vk,
        usVirtualKey(physical),
        event.unshifted_codepoint,
        mods.shift,
    );

    return switch (physical) {
        .enter, .numpad_enter => '\r',
        .tab => '\t',
        .backspace => 0x08,
        .escape => 0x1B,
        .numpad_multiply => '*',
        .numpad_add => '+',
        .numpad_subtract => '-',
        .numpad_divide => '/',
        else => numLockOnChar(physical) orelse textKeyChar(event, physical),
    };
}

/// The character a text key types without Ctrl. Without the event's
/// text, it comes from the unshifted codepoint, shifted as on a US
/// layout.
fn textKeyChar(event: key.KeyEvent, physical: key.Key) u21 {
    const mods = event.mods;
    const us = usLayoutChars(physical) orelse return 0;
    const letter = std.ascii.isLower(us[0]);
    const shifted = mods.shift != (mods.caps_lock and letter);

    const unshifted = event.unshifted_codepoint;
    if (unshifted != 0 and unshifted != us[0]) {
        // Another layout. Only ASCII letters can be shifted here.
        if (unshifted > 0xFFFF or unshifted < 0x20) return 0;
        if (unshifted < 0x80) {
            const c: u8 = @intCast(unshifted);
            if (std.ascii.isLower(c) and
                mods.shift != mods.caps_lock) return std.ascii.toUpper(c);
        }
        return unshifted;
    }

    return if (shifted) us[1] else us[0];
}

/// The character Ctrl makes with a key, as Windows gives it. Contour uses
/// Kitty's Ctrl table and xterm.js handles only the letters, so both
/// differ from Windows for digits, Enter, Backspace, Space and
/// Ctrl+Shift.
///
/// `vk` is the record's virtual key code, `us_vk` is the code the same
/// key has on a US layout, and `unshifted` is the character the key
/// types with no modifiers held.
///
/// On a US keyboard, Ctrl with "[", "\" and "]" gives 0x1B (ESC), 0x1C
/// and 0x1D. Most other Windows layouts give these characters on the
/// same physical keys, whatever those keys type, so they are chosen by
/// `us_vk` and not by `vk`. On a German keyboard, for example:
///
///   - Ctrl with "ü" gives ESC, because "ü" is where US has "[".
///   - Ctrl with "+" gives 0x1D, because "+" is where US has "]".
///   - Ctrl with "#" gives 0x1C, because "#" is where US has "\".
fn ctrlChar(vk: u8, us_vk: u8, unshifted: u21, shift: bool) u21 {
    if (vk >= 'A' and vk <= 'Z') return vk - 0x40;
    switch (us_vk) {
        0xDB => return if (shift) 0 else 0x1B, // [
        0xDC, 0xE2 => return if (shift) 0 else 0x1C, // \
        0xDD => return if (shift) 0 else 0x1D, // ]
        else => {},
    }
    return switch (vk) {
        0x03 => 0x03, // Break
        '6' => if (shift) 0x1E else 0, // ^
        // On US and German layouts, Ctrl+Shift with the key that types
        // "-" gives 0x1F. Nordic, Swiss, Spanish and Italian layouts give
        // it for Ctrl alone instead. The event doesn't say which layout
        // is in use, so we follow US.
        //
        // A key can have VK_OEM_MINUS only because of its US position
        // while it types something else, such as "'" on Spanish. That key
        // gives nothing. An unknown character (zero) is treated as "-".
        0xBD => if (shift and (unshifted == '-' or unshifted == 0)) 0x1F else 0, // _
        0x20 => if (shift) 0 else 0x20, // Space
        0x0D => if (shift) 0 else 0x0A, // Enter
        0x08 => if (shift) 0 else 0x7F, // Backspace
        0x1B => if (shift) 0 else 0x1B, // Escape
        else => 0,
    };
}

/// Whether a key types text of its own, rather than a function.
fn isTextKey(k: key.Key) bool {
    if (usLayoutChars(k) != null) return true;
    return switch (k) {
        .numpad_0,
        .numpad_1,
        .numpad_2,
        .numpad_3,
        .numpad_4,
        .numpad_5,
        .numpad_6,
        .numpad_7,
        .numpad_8,
        .numpad_9,
        .numpad_decimal,
        .numpad_divide,
        .numpad_multiply,
        .numpad_subtract,
        .numpad_add,
        .numpad_comma,
        .numpad_separator,
        .numpad_equal,
        => true,
        else => false,
    };
}

/// The unshifted and shifted characters of a text key on a US layout.
fn usLayoutChars(k: key.Key) ?[2]u8 {
    return switch (k) {
        .key_a,
        .key_b,
        .key_c,
        .key_d,
        .key_e,
        .key_f,
        .key_g,
        .key_h,
        .key_i,
        .key_j,
        .key_k,
        .key_l,
        .key_m,
        .key_n,
        .key_o,
        .key_p,
        .key_q,
        .key_r,
        .key_s,
        .key_t,
        .key_u,
        .key_v,
        .key_w,
        .key_x,
        .key_y,
        .key_z,
        => letter: {
            const offset: u8 = @intCast(@backingInt(k) - @backingInt(key.Key.key_a));
            break :letter .{ 'a' + offset, 'A' + offset };
        },
        .digit_0 => "0)".*,
        .digit_1 => "1!".*,
        .digit_2 => "2@".*,
        .digit_3 => "3#".*,
        .digit_4 => "4$".*,
        .digit_5 => "5%".*,
        .digit_6 => "6^".*,
        .digit_7 => "7&".*,
        .digit_8 => "8*".*,
        .digit_9 => "9(".*,
        .backquote => "`~".*,
        .minus => "-_".*,
        .equal => "=+".*,
        .bracket_left => "[{".*,
        .bracket_right => "]}".*,
        .backslash, .intl_backslash => "\\|".*,
        .semicolon => ";:".*,
        .quote => "'\"".*,
        .comma => ",<".*,
        .period => ".>".*,
        .slash => "/?".*,
        .space => "  ".*,
        else => null,
    };
}

/// The virtual key code a keypad key types with Num Lock off, or null
/// if Num Lock doesn't change it.
fn numLockOffVirtualKey(k: key.Key) ?u8 {
    return switch (k) {
        .numpad_0 => 0x2D, // VK_INSERT
        .numpad_1 => 0x23, // VK_END
        .numpad_2 => 0x28, // VK_DOWN
        .numpad_3 => 0x22, // VK_NEXT
        .numpad_4 => 0x25, // VK_LEFT
        .numpad_5 => 0x0C, // VK_CLEAR
        .numpad_6 => 0x27, // VK_RIGHT
        .numpad_7 => 0x24, // VK_HOME
        .numpad_8 => 0x26, // VK_UP
        .numpad_9 => 0x21, // VK_PRIOR
        .numpad_decimal => 0x2E, // VK_DELETE
        else => null,
    };
}

/// The virtual key code of a key. Zero if Windows has no virtual key for
/// it. The keyboard layout isn't known, so the code comes from the first
/// of these that applies:
///
///   1. A key that types a letter or digit gets that letter's or digit's
///      code. Windows does this on every layout.
///   2. A key on the digit row gets its digit's code.
///   3. A key that types a character `charVirtualKey` knows gets the
///      code that character has on almost every layout.
///   4. Any other key gets the code its position has on a US layout.
///
/// For example, the German "+" key sits where a US keyboard has "]". It
/// gets VK_OEM_PLUS (0xBB) from step 3, as on a real German keyboard,
/// and not VK_OEM_6 (0xDD), the US code for that position.
fn virtualKey(k: key.Key, unshifted: u21) u8 {
    if (usLayoutChars(k) != null) {
        if (unshifted < 0x80) {
            const c: u8 = @intCast(unshifted);
            if (std.ascii.isLower(c)) return std.ascii.toUpper(c);
            if (std.ascii.isDigit(c)) return c;
        }

        // Windows keeps the digit codes on the digit row even where
        // those keys type something else. The Czech 1 key types "+" and
        // is still VK_1.
        if (!isDigitKey(k)) {
            if (charVirtualKey(k, unshifted)) |vk| return vk;
        }
    }

    return usVirtualKey(k);
}

/// The virtual key code Windows gives the punctuation key that types
/// `unshifted`, or null if the character alone can't decide it. `k` is
/// the key's physical position.
///
/// Windows documents four codes by the character a key types, whatever
/// the layout: VK_OEM_PLUS for "+", VK_OEM_COMMA for ",", VK_OEM_MINUS
/// for "-" and VK_OEM_PERIOD for ".". Each layout assigns the other
/// punctuation codes to keys as it likes. The "#" key, for example, is
/// VK_OEM_2 on a German keyboard and VK_OEM_7 on a UK one. So "#"
/// returns null, and the caller uses the US code for the key's position,
/// which is the guess that is right most often.
///
/// "ß", "å" and "ñ" are exceptions that do decide a code. Every Windows
/// layout that types one of them on a punctuation key gives that key the
/// same code.
///
/// This table was checked against every keyboard layout that ships with
/// Windows 11. The documented four don't hold everywhere. Romanian
/// (Legacy) and Estonian, for example, type "+" on VK_OEM_MINUS. They
/// are still right far more often than the key's position.
fn charVirtualKey(k: key.Key, unshifted: u21) ?u8 {
    return switch (unshifted) {
        '+' => 0xBB, // VK_OEM_PLUS
        ',' => 0xBC, // VK_OEM_COMMA
        '-' => 0xBD, // VK_OEM_MINUS
        // Russian, Ukrainian and similar layouts type "." on the US
        // slash key and keep that key's US code, VK_OEM_2.
        '.' => if (k == .slash) null else 0xBE, // VK_OEM_PERIOD
        'ß' => 0xDB, // VK_OEM_4, German
        'å' => 0xDD, // VK_OEM_6, Nordic
        'ñ' => 0xC0, // VK_OEM_3, Spanish
        else => null,
    };
}

/// Whether a key is one of the 0 to 9 keys above the letters. The
/// numeric keypad doesn't count.
fn isDigitKey(k: key.Key) bool {
    return switch (k) {
        .digit_0,
        .digit_1,
        .digit_2,
        .digit_3,
        .digit_4,
        .digit_5,
        .digit_6,
        .digit_7,
        .digit_8,
        .digit_9,
        => true,
        else => false,
    };
}

/// The virtual key code a key's position has on a US layout. Zero if
/// Windows has no virtual key for it.
fn usVirtualKey(k: key.Key) u8 {
    return switch (k) {
        .key_a,
        .key_b,
        .key_c,
        .key_d,
        .key_e,
        .key_f,
        .key_g,
        .key_h,
        .key_i,
        .key_j,
        .key_k,
        .key_l,
        .key_m,
        .key_n,
        .key_o,
        .key_p,
        .key_q,
        .key_r,
        .key_s,
        .key_t,
        .key_u,
        .key_v,
        .key_w,
        .key_x,
        .key_y,
        .key_z,
        => @intCast('A' + @backingInt(k) - @backingInt(key.Key.key_a)),
        .digit_0,
        .digit_1,
        .digit_2,
        .digit_3,
        .digit_4,
        .digit_5,
        .digit_6,
        .digit_7,
        .digit_8,
        .digit_9,
        => @intCast('0' + @backingInt(k) - @backingInt(key.Key.digit_0)),
        .numpad_0,
        .numpad_1,
        .numpad_2,
        .numpad_3,
        .numpad_4,
        .numpad_5,
        .numpad_6,
        .numpad_7,
        .numpad_8,
        .numpad_9,
        => @intCast(0x60 + @backingInt(k) - @backingInt(key.Key.numpad_0)),
        .f1,
        .f2,
        .f3,
        .f4,
        .f5,
        .f6,
        .f7,
        .f8,
        .f9,
        .f10,
        .f11,
        .f12,
        .f13,
        .f14,
        .f15,
        .f16,
        .f17,
        .f18,
        .f19,
        .f20,
        .f21,
        .f22,
        .f23,
        .f24,
        => @intCast(0x70 + @backingInt(k) - @backingInt(key.Key.f1)),

        .backspace => 0x08,
        .tab => 0x09,
        .enter, .numpad_enter => 0x0D,
        .shift_left, .shift_right => 0x10,
        .control_left, .control_right => 0x11,
        .alt_left, .alt_right => 0x12,
        .pause => 0x13,
        .caps_lock => 0x14,
        .kana_mode => 0x15,
        .convert => 0x1C,
        .non_convert => 0x1D,
        .escape => 0x1B,
        .space => 0x20,
        .page_up => 0x21,
        .page_down => 0x22,
        .end => 0x23,
        .home => 0x24,
        .arrow_left => 0x25,
        .arrow_up => 0x26,
        .arrow_right => 0x27,
        .arrow_down => 0x28,
        .print_screen => 0x2C,
        .insert => 0x2D,
        .delete => 0x2E,
        .help => 0x2F,
        .meta_left => 0x5B,
        .meta_right => 0x5C,
        .context_menu => 0x5D,
        .sleep => 0x5F,
        .numpad_multiply => 0x6A,
        .numpad_add => 0x6B,
        .numpad_separator => 0x6C,
        .numpad_subtract => 0x6D,
        .numpad_decimal => 0x6E,
        .numpad_divide => 0x6F,
        .num_lock => 0x90,
        .scroll_lock => 0x91,
        .numpad_equal => 0x0C, // VK_CLEAR, as Windows maps its scan code
        .browser_back => 0xA6,
        .browser_forward => 0xA7,
        .browser_refresh => 0xA8,
        .browser_stop => 0xA9,
        .browser_search => 0xAA,
        .browser_favorites => 0xAB,
        .browser_home => 0xAC,
        .audio_volume_mute => 0xAD,
        .audio_volume_down => 0xAE,
        .audio_volume_up => 0xAF,
        .media_track_next => 0xB0,
        .media_track_previous => 0xB1,
        .media_stop => 0xB2,
        .media_play_pause => 0xB3,
        .launch_mail => 0xB4,
        .media_select => 0xB5,
        .launch_app_1 => 0xB6,
        .launch_app_2 => 0xB7,
        .semicolon => 0xBA,
        .equal => 0xBB,
        .comma => 0xBC,
        .minus => 0xBD,
        .period => 0xBE,
        .slash => 0xBF,
        .backquote => 0xC0,
        .intl_ro => 0xC1,
        .numpad_comma => 0xC2,
        .bracket_left => 0xDB,
        .backslash, .intl_yen => 0xDC,
        .bracket_right => 0xDD,
        .quote => 0xDE,
        .intl_backslash => 0xE2,
        else => 0,
    };
}
