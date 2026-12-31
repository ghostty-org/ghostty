const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const KittyFlags = @import("../terminal/kitty/key.zig").Flags;
const OptionAsAlt = @import("config.zig").OptionAsAlt;
const Terminal = @import("../terminal/Terminal.zig");
const function_keys = @import("function_keys.zig");
const key = @import("key.zig");
const KittyEntry = @import("kitty.zig").Entry;
const kitty_entries = @import("kitty.zig").entries;
const win32_input = @import("win32.zig");

/// Options that affect key encoding behavior. This is a mix of behavior
/// from terminal state as well as application configuration.
pub const Options = struct {
    /// Terminal DEC mode 1
    cursor_key_application: bool = false,

    /// Terminal DEC mode 66
    keypad_key_application: bool = false,

    // DEC Backarrow Key Mode (DECBKM)
    // See https://vt100.net/dec/ek-vt3xx-tp-002.pdf page 170
    // If `false` (the default), `backspace` emits 0x7f
    // If `true`, `backspace` emits 0x08
    backarrow_key_mode: bool = false,

    /// Terminal DEC mode 1035
    ignore_keypad_with_numlock: bool = false,

    /// Terminal DEC mode 1036
    alt_esc_prefix: bool = false,

    /// xterm "modifyOtherKeys mode 2". Details here:
    /// https://invisible-island.net/xterm/modified-keys.html
    modify_other_keys_state_2: bool = false,

    /// Kitty keyboard protocol flags.
    kitty_flags: KittyFlags = .disabled,

    /// Determines whether the "option" key on macOS is treated
    /// as "alt" or not. See the Ghostty `macos_option-as-alt` config
    /// docs for a more detailed description of why this is needed.
    macos_option_as_alt: OptionAsAlt = .false,

    /// Encode every key event as a win32-input-mode key record,
    /// `CSI Vk ; Sc ; Uc ; Kd ; Cs ; Rc _`.
    ///
    /// Nonzero `kitty_flags` take precedence matching Windows Terminal.
    /// ConPTY keeps mode 9001 set for the life of the console so otherwise a
    /// program could never use the Kitty protocol.
    ///
    /// fromTerminal doesn't set this, because mode 9001 is set unconditionally
    /// on Windows consoles and erroneously unconditionally by some programs
    /// (such as Turbo Vision). On Windows, a program could set
    /// ENABLE_VIRTUAL_TERMINAL_INPUT on a console to request raw bytes
    /// and get higher fidelity keyboard input and pty modes alone don't
    /// tell us enough. The caller should read the console flags on Windows
    /// and set this manually.
    win32_input: bool = false,

    pub const default: Options = .{
        .cursor_key_application = false,
        .keypad_key_application = false,
        .ignore_keypad_with_numlock = false,
        .alt_esc_prefix = false,
        .modify_other_keys_state_2 = false,
        .kitty_flags = .disabled,
        .macos_option_as_alt = .false,
        .win32_input = false,
    };

    /// Initialize our options from the terminal state.
    ///
    /// Note that `macos_option_as_alt` cannot be determined from
    /// terminal state so it must be set manually after this call.
    pub fn fromTerminal(t: *const Terminal) Options {
        return .{
            .alt_esc_prefix = t.modes.get(.alt_esc_prefix),
            .cursor_key_application = t.modes.get(.cursor_keys),
            .keypad_key_application = t.modes.get(.keypad_keys),
            .backarrow_key_mode = t.modes.get(.backarrow_key_mode),
            .ignore_keypad_with_numlock = t.modes.get(.ignore_keypad_with_numlock),
            .modify_other_keys_state_2 = t.flags.modify_other_keys_2,
            .kitty_flags = t.screens.active.kitty_keyboard.current(),

            // These can't be known from the terminal state.
            .macos_option_as_alt = .false,
            .win32_input = false,
        };
    }
};

/// Encode the key event to the writer in the proper format given
/// the options. For example, this will properly encode a key press
/// such as "ctrl+A" to Kitty format if Kitty encoding is enabled.
///
/// Not all key events will result in output. It is up to the caller
/// to use a writer that can track whether any output was written if
/// they care about that.
pub fn encode(
    writer: *std.Io.Writer,
    event: key.KeyEvent,
    opts: Options,
) std.Io.Writer.Error!void {
    //std.log.warn("KEYENCODER event={} opts={}", .{ event, opts });

    // Kitty being enabled always wins.
    if (opts.kitty_flags.int() != 0) return try kitty(
        writer,
        event,
        opts,
    );

    // If win32 mode was requested, encode according to that spec
    if (opts.win32_input) return try win32(
        writer,
        event,
        opts,
    );

    return try legacy(writer, event, opts);
}

/// Perform Kitty keyboard protocol encoding of the key event.
fn kitty(
    writer: *std.Io.Writer,
    event: key.KeyEvent,
    opts: Options,
) std.Io.Writer.Error!void {
    // This should never happen but we'll check anyway.
    if (opts.kitty_flags.int() == 0) return try legacy(
        writer,
        event,
        opts,
    );

    // We only processed "press" events unless report events is active
    if (event.action == .release) {
        if (!opts.kitty_flags.report_events) return;

        // Enter, backspace, and tab do not report release events unless "report
        // all" is set
        if (!opts.kitty_flags.report_all) {
            switch (event.key) {
                .enter, .backspace, .tab => return,
                else => {},
            }
        }
    }

    const all_mods = event.mods;
    const effective_mods = event.effectiveMods();
    const binding_mods = effective_mods.binding();

    // Find the entry for this key in the kitty table.
    const entry_: ?KittyEntry = entry: {
        // Functional or predefined keys
        for (kitty_entries) |entry| {
            if (entry.key == event.key) break :entry entry;
        }

        // Otherwise, we use our unicode codepoint from UTF8. We
        // always use the unshifted value.
        if (event.unshifted_codepoint > 0) {
            break :entry .{
                .key = event.key,
                .code = event.unshifted_codepoint,
                .final = 'u',
                .modifier = false,
            };
        }

        break :entry null;
    };

    preprocessing: {
        // When composing, the only keys sent are plain modifiers.
        if (event.composing) {
            if (entry_) |entry| {
                if (entry.modifier) break :preprocessing;
            }

            return;
        }

        // IME confirmation still sends an enter key so if we have enter
        // and UTF8 text we just send it directly since we assume that is
        // what's happening. See legacy()'s similar logic for more details
        // on how to verify this.
        if (event.utf8.len > 0) utf8: {
            switch (event.key) {
                else => {},
                inline .enter, .backspace => |tag| {
                    // See legacy for why we handle this way.
                    if (isControlUtf8(event.utf8)) break :utf8;
                    if (comptime tag == .backspace) return;
                    return try writer.writeAll(event.utf8);
                },
            }
        }

        // If we're reporting all then we always send CSI sequences.
        if (!opts.kitty_flags.report_all) {
            // Quote:
            // The only exceptions are the Enter, Tab and Backspace keys which
            // still generate the same bytes as in legacy mode this is to allow the
            // user to type and execute commands in the shell such as reset after a
            // program that sets this mode crashes without clearing it.
            //
            // Quote ("report all" mode):
            // Note that all keys are reported as escape codes, including Enter,
            // Tab, Backspace etc.
            if (binding_mods.empty()) {
                switch (event.key) {
                    .enter => return try writer.writeByte('\r'),
                    .tab => return try writer.writeByte('\t'),
                    .backspace => return try writer.writeByte(0x7F),
                    else => {},
                }
            }

            // Send plain-text non-modified text directly to the terminal.
            // We don't send release events because those are specially encoded.
            if (event.utf8.len > 0 and
                binding_mods.empty() and
                event.action != .release)
            plain_text: {
                // We only do this for printable characters. We should
                // inspect the real unicode codepoint properties here but
                // the real world issue is usually control characters.
                const view = std.unicode.Utf8View.init(event.utf8) catch {
                    // Invalid UTF-8 so let's fallback to encoding the
                    // key press as if it didn't produce UTF-8 text. I'm
                    // not sure what should happen here according to the spec,
                    // since it doesn't specify this behavior. Presumably
                    // this is a caller bug.
                    break :plain_text;
                };
                var it = view.iterator();
                while (it.nextCodepoint()) |cp| {
                    if (isControl(cp)) break :plain_text;
                }

                return try writer.writeAll(event.utf8);
            }
        }
    }

    const entry = entry_ orelse {
        // No entry found. If we have UTF-8 text this is a pure text event
        // (e.g. composed/IME text), so send it as-is so programs can
        // still receive it. Release events never insert text, same as the
        // plain-text path above.
        if (event.action == .release) return;
        if (event.utf8.len == 0) return;
        return try writer.writeAll(event.utf8);
    };

    // If this is just a modifier we require "report all" to send the sequence.
    if (entry.modifier and !opts.kitty_flags.report_all) return;

    const seq: KittySequence = seq: {
        var seq: KittySequence = .{
            .key = entry.code,
            .final = entry.final,
            .mods = .fromInput(
                event.action,
                event.key,
                all_mods,
            ),
        };

        if (opts.kitty_flags.report_events) {
            seq.event = switch (event.action) {
                .press => .press,
                .release => .release,
                .repeat => .repeat,
            };
        }

        if (opts.kitty_flags.report_alternates) alternates: {
            // Break early if this is a control key
            if (isControl(seq.key)) break :alternates;

            // Text can include transformations from Option/AltGr. Prefer the
            // layout's Shift-only codepoint, including on textless releases.
            if (seq.mods.shift) {
                if (event.shifted_codepoint) |cp| {
                    if (cp != seq.key and !isControl(cp)) seq.alternates[0] = cp;
                }
            }

            const view = std.unicode.Utf8View.init(event.utf8) catch {
                // Assume invalid UTF-8 means no UTF-8.
                break :alternates;
            };
            var it = view.iterator();

            // Frontends without a shifted codepoint retain the text fallback.
            if (it.nextCodepoint()) |cp1| {
                if (event.shifted_codepoint == null and
                    cp1 != seq.key and seq.mods.shift)
                {
                    seq.alternates[0] = cp1;
                }

                // We want to know if there are additional codepoints because
                // our logic below depends on the utf8 being a single codepoint.
                const has_cp2 = it.nextCodepoint() != null;

                // Set the base layout key. We only report this if this codepoint
                // differs from our pressed key.
                if (event.key.codepoint()) |base| {
                    if (base != seq.key and
                        (cp1 != base and !has_cp2))
                    {
                        seq.alternates[1] = base;
                    }
                }
            } else {
                // No UTF-8, but we can still report a base layout key.
                if (event.key.codepoint()) |base| {
                    if (base != seq.key) seq.alternates[1] = base;
                }
            }
        }

        if (opts.kitty_flags.report_associated and
            seq.event != .release)
        associated: {
            // Determine if the Alt modifier should be treated as an actual
            // modifier (in which case it prevents associated text) or as
            // the macOS Option key, which does not prevent associated text.
            const alt_prevents_text = if (comptime builtin.target.os.tag == .macos)
                switch (opts.macos_option_as_alt) {
                    .left => all_mods.sides.alt == .left,
                    .right => all_mods.sides.alt == .right,
                    .true => true,
                    .false => false,
                }
            else
                true;

            if (seq.mods.preventsText(alt_prevents_text)) break :associated;

            seq.text = event.utf8;
        }

        break :seq seq;
    };

    return try seq.encode(writer);
}

/// Perform win32-input-mode encoding of the key event. Each press, repeat
/// and release becomes one key record, `CSI Vk ; Sc ; Uc ; Kd ; Cs ; Rc _`.
/// Releases are encoded too because the console host doesn't create
/// them on its own.
fn win32(
    writer: *std.Io.Writer,
    event: key.KeyEvent,
    opts: Options,
) std.Io.Writer.Error!void {
    // Keys pressed while composing belong to the input method.
    if (event.composing) return;

    // Composed text and function keys send text directly, no key event.
    if (event.action != .release and
        event.utf8.len > 0 and
        !win32_input.isKeyText(event))
    {
        return try writer.writeAll(event.utf8);
    }

    // A key with no virtual key code, such as an unidentified key, has no
    // record. Any text it typed is written as plain text.
    const rec = win32_input.Record.fromEvent(
        event,
        opts.macos_option_as_alt,
    ) orelse {
        if (event.action != .release) try writer.writeAll(event.utf8);
        return;
    };

    // A record carries one UTF-16 code unit, so a character outside the
    // Basic Multilingual Plane is written as two press records, one per
    // surrogate. This matches how Windows natively delivers the event, too.
    // Its release has no character.
    var units_buf: [2]u16 = undefined;
    const units: []const u16 = if (rec.char <= 0xFFFF) units: {
        units_buf[0] = @intCast(rec.char);
        break :units units_buf[0..1];
    } else if (rec.down) units: {
        const v = rec.char - 0x10000;
        units_buf = .{
            @intCast(0xD800 + (v >> 10)),
            @intCast(0xDC00 + (v & 0x3FF)),
        };
        break :units &units_buf;
    } else &.{0};

    for (units) |unit| try writer.print(
        "\x1b[{};{};{};{};{};1_",
        .{
            rec.vk,
            rec.sc,
            unit,
            @intFromBool(rec.down),
            rec.state.int(),
        },
    );
}

/// Perform legacy encoding of the key event. "Legacy" in this case
/// is referring to the behavior of traditional terminals, plus
/// xterm's `modifyOtherKeys`, plus Paul Evans's "fixterms" spec.
/// These together combine the legacy protocol because they're all
/// meant to be extensions that do not change any existing behavior
/// and therefore safe to combine.
fn legacy(
    writer: *std.Io.Writer,
    event: key.KeyEvent,
    opts: Options,
) std.Io.Writer.Error!void {
    const all_mods = event.mods;
    const effective_mods = event.effectiveMods();
    const binding_mods = effective_mods.binding();

    // Legacy encoding only does press/repeat
    if (event.action != .press and event.action != .repeat) return;

    // If we're in a dead key state then we never emit a sequence.
    if (event.composing) return;

    // If we match a PC style function key then that is our result.
    if (pcStyleFunctionKey(
        event.key,
        all_mods,
        opts.cursor_key_application,
        opts.keypad_key_application,
        opts.ignore_keypad_with_numlock,
        opts.modify_other_keys_state_2,
        opts.backarrow_key_mode,
    )) |sequence| pc_style: {
        // If we have UTF-8 text, then we never emit PC style function
        // keys. Many function keys (escape, enter, backspace) have
        // a specific meaning when dead keys are active and so we don't
        // want to send that to the terminal. Examples:
        //
        //   - Japanese: escape clears the dead key state
        //   - Korean: escape commits the dead key state
        //   - Korean: backspace should delete a single preedit char
        //
        if (event.utf8.len > 0) utf8: {
            switch (event.key) {
                else => {},
                inline .backspace, .enter, .escape => |tag| {
                    // We want to ignore control characters. This is because
                    // some apprts (macOS) will send control characters as
                    // UTF-8 encodings and we handle that manually.
                    if (isControlUtf8(event.utf8)) break :utf8;

                    // Backspace encodes nothing because we modified IME.
                    // Enter/escape don't encode the PC-style encoding
                    // because we want to encode committed text.
                    if (comptime tag == .backspace) return;
                    break :pc_style;
                },
            }
        }

        return try writer.writeAll(sequence);
    }

    // In modify other keys state 2, we send the CSI 27 sequence
    // for any char with a modifier. This must happen before converting
    // Ctrl+<char> to a C0 byte because mode 2 encodes those keys, too.
    const utf8 = event.utf8;
    if (opts.modify_other_keys_state_2) modify_other: {
        const view = std.unicode.Utf8View.init(utf8) catch {
            // Assume invalid UTF-8 means we no UTF-8.
            break :modify_other;
        };
        var it = view.iterator();
        const codepoint = it.nextCodepoint() orelse break :modify_other;

        // We only do this if we have a single codepoint. There shouldn't
        // ever be a multi-codepoint sequence that triggers this.
        if (it.nextCodepoint() != null) break :modify_other;

        // The mods we encode for this are just the binding mods (shift, ctrl,
        // super, alt unless it is actually option).
        const mods = mods: {
            var mods_binding = event.mods.binding();
            if (comptime builtin.target.os.tag.isDarwin()) alt: {
                switch (opts.macos_option_as_alt) {
                    .false => {},
                    .true => break :alt,
                    .left => if (event.mods.sides.alt == .left) break :alt,
                    .right => if (event.mods.sides.alt == .right) break :alt,
                }
                mods_binding.alt = false;
            }
            break :mods mods_binding;
        };

        // This copies xterm's `ModifyOtherKeys` function that returns
        // whether modify other keys should be encoded for the given
        // input.
        const should_modify = should_modify: {
            // xterm IsControlInput
            if (codepoint >= 0x40 and codepoint <= 0x7F)
                break :should_modify true;

            // If we have anything other than shift pressed, encode.
            var mods_no_shift = mods;
            mods_no_shift.shift = false;
            if (!mods_no_shift.empty()) break :should_modify true;

            // We only have shift pressed. We only allow space.
            if (codepoint == ' ') break :should_modify true;

            // This logic isn't complete but I don't fully understand
            // the rest so I'm going to wait until we can have a
            // reasonable test scenario.
            break :should_modify false;
        };

        if (should_modify) {
            for (function_keys.modifiers, 2..) |modset, code| {
                if (!mods.equal(modset)) continue;
                return try writer.print(
                    "\x1B[27;{};{}~",
                    .{ code, codepoint },
                );
            }
        }
    }

    // If we match a control sequence, we output that directly. For
    // ctrlSeq we have to use all mods because we want it to only
    // match ctrl+<char>.
    if (ctrlSeq(
        event.key,
        event.utf8,
        event.unshifted_codepoint,
        all_mods,
    )) |char| {
        // C0 sequences support alt-as-esc prefixing.
        if (binding_mods.alt) {
            try writer.writeByte(0x1B);
            try writer.writeByte(char);
            return;
        }

        try writer.writeByte(char);
        return;
    }

    // If we have no UTF8 text then the only possibility is the
    // alt-prefix handling of unshifted codepoints... so we process that.
    if (utf8.len == 0) {
        _ = try legacyAltPrefix(
            writer,
            event,
            binding_mods,
            all_mods,
            opts,
        );
        return;
    }

    // Let's see if we should apply fixterms to this codepoint.
    // At this stage of key processing, we only need to apply fixterms
    // to unicode codepoints if we have ctrl set.
    if (event.mods.ctrl) csiu: {
        // Important: we want to use the original mods here, not the
        // effective mods. The fixterms spec states the shifted chars
        // should be sent uppercase but Kitty changes that behavior
        // so we'll send all the mods.
        const csi_u_mods, const char = mods: {
            var mods = CsiUMods.fromInput(event.mods);

            // Get our codepoint. If we have more than one codepoint this
            // can't be valid CSIu.
            const view = std.unicode.Utf8View.init(event.utf8) catch break :csiu;
            var it = view.iterator();
            var char = it.nextCodepoint() orelse break :csiu;
            if (it.nextCodepoint() != null) break :csiu;

            // If our character is A to Z and we have shift set, then
            // we lowercase it. This is a Kitty-specific behavior that
            // we choose to follow and diverge from the fixterms spec.
            // This makes it easier for programs to detect shifted letters
            // for keybindings and is not just theoretical but used by
            // real programs.
            if (char >= 'A' and char <= 'Z' and mods.shift) {
                // We want to rely on apprt to send us the correct
                // unshifted codepoint...
                char = @intCast(std.ascii.toLower(@intCast(char)));
            }

            // If our unshifted codepoint is identical to the shifted
            // then we consider shift. Otherwise, we do not because the
            // shift key was used to obtain the character. This is specified
            // by fixterms.
            if (event.unshifted_codepoint != char) {
                mods.shift = false;
            }

            break :mods .{ mods, char };
        };
        return try writer.print(
            "\x1B[{};{}u",
            .{ char, csi_u_mods.seqInt() },
        );
    }

    // If we have alt-pressed and alt-esc-prefix is enabled, then
    // we need to prefix the utf8 sequence with an esc.
    if (try legacyAltPrefix(
        writer,
        event,
        binding_mods,
        all_mods,
        opts,
    )) return;

    // If we are on macOS, command+keys do not encode text. It isn't
    // typical for command+keys on macOS to ever encode text. They
    // don't in native text inputs (i.e. TextEdit) and they also don't
    // in other native terminals (Terminal.app officially but also
    // iTerm2).
    //
    // For Linux, we continue to encode text because it is typical.
    // For example on Gnome Console Super+b will encode a "b" character
    // with legacy encoding.
    if ((comptime builtin.target.os.tag == .macos) and all_mods.super) {
        return;
    }

    return try writer.writeAll(utf8);
}

fn legacyAltPrefix(
    writer: *std.Io.Writer,
    event: key.KeyEvent,
    binding_mods: key.Mods,
    mods: key.Mods,
    opts: Options,
) std.Io.Writer.Error!bool {
    // This only takes effect with alt pressed
    if (!binding_mods.alt or !opts.alt_esc_prefix) return false;

    // On macOS, we only handle option like alt in certain
    // circumstances. Otherwise, macOS does a unicode translation
    // and we allow that to happen.
    if (comptime builtin.target.os.tag == .macos) {
        switch (opts.macos_option_as_alt) {
            .false => return false,
            .left => if (mods.sides.alt == .right) return false,
            .right => if (mods.sides.alt == .left) return false,
            .true => {},
        }
    }

    // A single byte is already the exact text we want to prefix. In
    // particular, this preserves shifted ASCII punctuation.
    const utf8 = event.utf8;
    if (utf8.len == 1) {
        try writer.writeByte(0x1B);
        try writer.writeAll(utf8);
        return true;
    }

    var unshifted_buf: [4]u8 = undefined;
    const value: []const u8 = value: {
        // On macOS, Option may translate the text into a different Unicode
        // value. When Option is configured as Alt, use the physical key's
        // unshifted codepoint just as the single-byte implementation did.
        if (comptime builtin.target.os.tag == .macos) {
            if (event.unshifted_codepoint > 0) {
                const len = std.unicode.utf8Encode(
                    event.unshifted_codepoint,
                    &unshifted_buf,
                ) catch return false;
                break :value unshifted_buf[0..len];
            }
        }

        // Outside of the macOS translation case, prefix the complete UTF-8
        // text rather than truncating it to a single byte.
        if (utf8.len > 0) break :value utf8;

        // Frontends may omit UTF-8 while still supplying the physical key's
        // unshifted codepoint. Encode the complete scalar in that case.
        if (event.unshifted_codepoint > 0) {
            const len = std.unicode.utf8Encode(
                event.unshifted_codepoint,
                &unshifted_buf,
            ) catch return false;
            break :value unshifted_buf[0..len];
        }

        return false;
    };

    try writer.writeByte(0x1B);
    try writer.writeAll(value);
    return true;
}

/// A helper to memcpy a src value to a buffer and return the result.
fn copyToBuf(buf: []u8, src: []const u8) ![]const u8 {
    if (src.len > buf.len) return error.OutOfMemory;
    const result = buf[0..src.len];
    @memcpy(result, src);
    return result;
}

/// Determines whether the key should be encoded in the xterm
/// "PC-style Function Key" syntax (roughly). This is a hardcoded
/// table of keys and modifiers that result in a specific sequence.
fn pcStyleFunctionKey(
    keyval: key.Key,
    mods: key.Mods,
    cursor_key_application: bool,
    keypad_key_application_req: bool,
    ignore_keypad_with_numlock: bool,
    modify_other_keys: bool, // True if state 2
    backarrow_key_mode: bool,
) ?[]const u8 {
    // We only want binding-sensitive mods because lock keys
    // and directional modifiers (left/right) don't matter for
    // pc-style function keys.
    const mods_int = mods.binding().int();

    // Keypad application keymode isn't super straightforward.
    // On xterm, in VT220 mode, numlock alone is enough to trigger
    // application mode. But in more modern modes, numlock is
    // ignored by default via mode 1035 (default true). If mode
    // 1035 is on, we always are in numerical keypad mode. If
    // mode 1035 is off, we are in application mode if the
    // proper numlock state is pressed. The numlock state is implicitly
    // determined based on the keycode sent (i.e. 1 with numlock
    // on will be kp_end).
    const keypad_key_application = keypad: {
        // If we're ignoring keypad then this is always false.
        // In other words, we're always in numerical keypad mode.
        if (ignore_keypad_with_numlock) break :keypad false;

        // If we're not ignoring then we enable the desired state.
        break :keypad keypad_key_application_req;
    };

    for (function_keys.keys.get(keyval)) |entry| {
        switch (entry.cursor) {
            .any => {},
            .normal => if (cursor_key_application) continue,
            .application => if (!cursor_key_application) continue,
        }

        switch (entry.keypad) {
            .any => {},
            .normal => if (keypad_key_application) continue,
            .application => if (!keypad_key_application) continue,
        }

        switch (entry.modify_other_keys) {
            .any => {},
            .set => if (modify_other_keys) continue,
            .set_other => if (!modify_other_keys) continue,
        }

        const entry_mods_int = entry.mods.int();
        if (entry_mods_int == 0) {
            if (mods_int != 0 and !entry.mods_empty_is_any) continue;
            // mods are either empty, or empty means any so we allow it.
        } else if (entry_mods_int != mods_int) {
            // any set mods require an exact match
            continue;
        }

        if (backarrow_key_mode)
            if (entry.sequence_decbkm) |sequence|
                return sequence;

        return entry.sequence;
    }

    return null;
}

/// Returns the C0 byte for the key event if it should be used.
/// This converts a key event into the expected terminal behavior
/// such as Ctrl+C turning into 0x03, amongst many other translations.
///
/// This will return null if the key event should not be converted
/// into a C0 byte. There are many cases for this and you should read
/// the source code to understand them.
fn ctrlSeq(
    logical_key: key.Key,
    utf8: []const u8,
    unshifted_codepoint: u21,
    mods: key.Mods,
) ?u8 {
    const ctrl_only = comptime (key.Mods{ .ctrl = true }).int();

    // If ctrl is not pressed then we never do anything.
    if (!mods.ctrl) return null;

    const char, const unset_mods = unset_mods: {
        // We need to only get binding modifiers so we strip lock
        // keys, sides, etc.
        var unset_mods = mods.binding();

        // Remove alt from our modifiers because it does not impact whether
        // we are generating a ctrl sequence and we handle the ESC-prefix
        // logic separately.
        unset_mods.alt = false;

        var char: u8 = char: {
            // If we have exactly one UTF8 byte, we assume that is the
            // character we want to convert to a C0 byte.
            if (utf8.len == 1) break :char utf8[0];

            // If we have a logical key that maps to a single byte
            // printable character, we use that. History to explain this:
            // this was added to support cyrillic keyboard layouts such
            // as Russian and Mongolian. These layouts have a `c` key that
            // maps to U+0441 (cyrillic small letter "c") but every
            // terminal I've tested encodes this as ctrl+c.
            if (logical_key.codepoint()) |cp| {
                if (std.math.cast(u8, cp)) |byte| {
                    // For this specific case, we only map to the key if
                    // we have exactly ctrl pressed. This is because shift
                    // would modify the key and we don't know how to do that
                    // properly here (don't have the layout). And we want
                    // to encode shift as CSIu.
                    if (unset_mods.int() != ctrl_only) return null;
                    break :char byte;
                }
            }

            // Otherwise we don't have a character to convert that
            // we can reliably map to a C0 byte.
            return null;
        };

        // Remove shift if we have something outside of the US letter
        // range. This is so that characters such as `ctrl+shift+-`
        // generate the correct ctrl-seq (used by emacs).
        if (unset_mods.shift and (char < 'A' or char > 'Z')) shift: {
            // Special case for fixterms awkward case as specified.
            if (char == '@') break :shift;
            unset_mods.shift = false;
        }

        // If the character is uppercase, we convert it to lowercase. We
        // rely on the unshifted codepoint to do this. This handles
        // the scenario where we have caps lock pressed. Note that
        // shifted characters are handled above, if we are just pressing
        // shift then the ctrl-only check will fail later and we won't
        // ctrl-seq encode.
        if (char >= 'A' and char <= 'Z' and unshifted_codepoint > 0) {
            if (std.math.cast(u8, unshifted_codepoint)) |byte| {
                char = byte;
            }
        }

        // An additional note on caps lock and shift interaction.
        // If we have caps lock set and an ASCII letter is pressed,
        // we lowercase it (above). If we have only control pressed,
        // we process it as a ctrl seq. For example ctrl+M with caps
        // lock but no shift will encode as 0x0D.
        //
        // But, if you press ctrl+shift+m, this will not encode as a
        // ctrl-seq and falls through to CSIu encoding. This lets programs
        // detect the difference between ctrl+M and ctrl+shift+M. This
        // diverges from the fixterms "spec" and most terminals. This
        // only matches Kitty in behavior. But I believe this is a
        // justified divergence because it's a useful distinction.

        break :unset_mods .{ char, unset_mods };
    };

    // After unsetting, we only continue if we have ONLY control set.
    if (unset_mods.int() != ctrl_only) return null;

    // From Kitty's key encoding logic. I tried to discern the exact
    // behavior across different terminals but it's not clear, so I'm
    // just going to repeat what Kitty does.
    return switch (char) {
        ' ' => 0,
        '/' => 31,
        '0' => 48,
        '1' => 49,
        '2' => 0,
        '3' => 27,
        '4' => 28,
        '5' => 29,
        '6' => 30,
        '7' => 31,
        '8' => 127,
        '9' => 57,
        '?' => 127,
        '@' => 0,
        '\\' => 28,
        ']' => 29,
        '^' => 30,
        '_' => 31,
        'a' => 1,
        'b' => 2,
        'c' => 3,
        'd' => 4,
        'e' => 5,
        'f' => 6,
        'g' => 7,
        'h' => 8,
        'j' => 10,
        'k' => 11,
        'l' => 12,
        'n' => 14,
        'o' => 15,
        'p' => 16,
        'q' => 17,
        'r' => 18,
        's' => 19,
        't' => 20,
        'u' => 21,
        'v' => 22,
        'w' => 23,
        'x' => 24,
        'y' => 25,
        'z' => 26,
        '~' => 30,

        // These are purposely NOT handled here because of the fixterms
        // specification: https://www.leonerd.org.uk/hacks/fixterms/
        // These are processed as CSI u.
        // 'i' => 0x09,
        // 'm' => 0x0D,
        // '[' => 0x1B,

        else => null,
    };
}

/// Returns true if this is an ASCII control character, matches libc implementation.
fn isControl(cp: u21) bool {
    return cp < 0x20 or cp == 0x7F;
}

/// Returns true if this string is comprised of a single
/// control character. This returns false for multi-byte strings.
fn isControlUtf8(str: []const u8) bool {
    return str.len == 1 and isControl(@intCast(str[0]));
}

/// This is the bitmask for fixterm CSI u modifiers.
const CsiUMods = packed struct(u3) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,

    /// Convert an input mods value into the CSI u mods value.
    pub fn fromInput(mods: key.Mods) CsiUMods {
        return .{
            .shift = mods.shift,
            .alt = mods.alt,
            .ctrl = mods.ctrl,
        };
    }

    /// Returns the raw int value of this packed struct.
    pub fn int(self: CsiUMods) u3 {
        return @bitCast(self);
    }

    /// Returns the integer value sent as part of the CSI u sequence.
    /// This adds 1 to the bitmask value as described in the spec.
    pub fn seqInt(self: CsiUMods) u4 {
        const raw: u4 = @intCast(self.int());
        return raw + 1;
    }

    test "modifier sequence values" {
        // This is all sort of trivially seen by looking at the code but
        // we want to make sure we never regress this.
        var mods: CsiUMods = .{};
        try testing.expectEqual(@as(u4, 1), mods.seqInt());

        mods = .{ .shift = true };
        try testing.expectEqual(@as(u4, 2), mods.seqInt());

        mods = .{ .alt = true };
        try testing.expectEqual(@as(u4, 3), mods.seqInt());

        mods = .{ .ctrl = true };
        try testing.expectEqual(@as(u4, 5), mods.seqInt());

        mods = .{ .alt = true, .shift = true };
        try testing.expectEqual(@as(u4, 4), mods.seqInt());

        mods = .{ .ctrl = true, .shift = true };
        try testing.expectEqual(@as(u4, 6), mods.seqInt());

        mods = .{ .alt = true, .ctrl = true };
        try testing.expectEqual(@as(u4, 7), mods.seqInt());

        mods = .{ .alt = true, .ctrl = true, .shift = true };
        try testing.expectEqual(@as(u4, 8), mods.seqInt());
    }
};

/// This is the bitfields for Kitty modifiers.
const KittyMods = packed struct(u8) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,
    hyper: bool = false,
    meta: bool = false,
    caps_lock: bool = false,
    num_lock: bool = false,

    /// Convert an input mods value into the CSI u mods value.
    pub fn fromInput(
        action: key.Action,
        k: key.Key,
        mods: key.Mods,
    ) KittyMods {
        _ = action;
        _ = k;
        return .{
            .shift = mods.shift,
            .alt = mods.alt,
            .ctrl = mods.ctrl,
            .super = mods.super,
            .caps_lock = mods.caps_lock,
            .num_lock = mods.num_lock,
        };
    }

    /// Returns true if the modifiers prevent printable text.
    ///
    /// The alt_prevents_text parameter determines whether or not the Alt
    /// modifier prevents printable text. On Linux, this is always true. On
    /// macOS, this is only true if macos-option-as-alt is set.
    pub fn preventsText(self: KittyMods, alt_prevents_text: bool) bool {
        return (self.alt and alt_prevents_text) or
            self.ctrl or
            self.super or
            self.hyper or
            self.meta;
    }

    /// Returns the raw int value of this packed struct.
    pub fn int(self: KittyMods) u8 {
        return @bitCast(self);
    }

    /// Returns the integer value sent as part of the Kitty sequence.
    /// This adds 1 to the bitmask value as described in the spec.
    pub fn seqInt(self: KittyMods) u9 {
        const raw: u9 = @intCast(self.int());
        return raw + 1;
    }

    test "modifier sequence values" {
        // This is all sort of trivially seen by looking at the code but
        // we want to make sure we never regress this.
        var mods: KittyMods = .{};
        try testing.expectEqual(@as(u9, 1), mods.seqInt());

        mods = .{ .shift = true };
        try testing.expectEqual(@as(u9, 2), mods.seqInt());

        mods = .{ .alt = true };
        try testing.expectEqual(@as(u9, 3), mods.seqInt());

        mods = .{ .ctrl = true };
        try testing.expectEqual(@as(u9, 5), mods.seqInt());

        mods = .{ .alt = true, .shift = true };
        try testing.expectEqual(@as(u9, 4), mods.seqInt());

        mods = .{ .ctrl = true, .shift = true };
        try testing.expectEqual(@as(u9, 6), mods.seqInt());

        mods = .{ .alt = true, .ctrl = true };
        try testing.expectEqual(@as(u9, 7), mods.seqInt());

        mods = .{ .alt = true, .ctrl = true, .shift = true };
        try testing.expectEqual(@as(u9, 8), mods.seqInt());
    }
};

/// Represents a kitty key sequence and has helpers for encoding it.
/// The sequence from the Kitty specification:
///
/// CSI unicode-key-code:alternate-key-codes ; modifiers:event-type ; text-as-codepoints u
const KittySequence = struct {
    key: u21,
    final: u8,
    mods: KittyMods = .{},
    event: Event = .none,
    alternates: [2]?u21 = .{ null, null },
    text: []const u8 = "",

    /// Values for the event code (see "event-type" in above comment).
    /// Note that Kitty omits the ":1" for the press event but other
    /// terminals include it. We'll include it.
    const Event = enum(u2) {
        none = 0,
        press = 1,
        repeat = 2,
        release = 3,
    };

    pub fn encode(
        self: KittySequence,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        if (self.final == 'u' or self.final == '~') return try self.encodeFull(writer);
        return try self.encodeSpecial(writer);
    }

    fn encodeFull(
        self: KittySequence,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        // Key section
        try writer.print("\x1B[{d}", .{self.key});
        // Write our alternates
        if (self.alternates[0]) |shifted| try writer.print(":{d}", .{shifted});
        if (self.alternates[1]) |base| {
            if (self.alternates[0] == null) {
                try writer.print("::{d}", .{base});
            } else {
                try writer.print(":{d}", .{base});
            }
        }

        // Mods and events section
        const mods = self.mods.seqInt();
        var emit_prior = false;
        if (self.event != .none and self.event != .press) {
            try writer.print(
                ";{d}:{d}",
                .{ mods, @backingInt(self.event) },
            );
            emit_prior = true;
        } else if (mods > 1) {
            try writer.print(";{d}", .{mods});
            emit_prior = true;
        }

        // Text section
        if (self.text.len > 0) text: {
            const view = std.unicode.Utf8View.init(self.text) catch {
                // Assume invalid UTF-8 means we have no text.
                break :text;
            };
            var it = view.iterator();
            var count: usize = 0;
            while (it.nextCodepoint()) |cp| {
                // If the codepoint is non-printable ASCII character, skip.
                if (isControl(cp)) continue;

                // We need to add our ";". We need to add two if we didn't emit
                // the modifier section. We only do this initially.
                if (count == 0) {
                    if (!emit_prior) try writer.writeByte(';');
                    try writer.writeByte(';');
                } else {
                    try writer.writeByte(':');
                }

                try writer.print("{d}", .{cp});
                count += 1;
            }
        }

        try writer.print("{c}", .{self.final});
    }

    fn encodeSpecial(
        self: KittySequence,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        const mods = self.mods.seqInt();
        if (self.event != .none) {
            return try writer.print("\x1B[1;{d}:{d}{c}", .{
                mods,
                @backingInt(self.event),
                self.final,
            });
        }

        if (mods > 1) {
            return try writer.print("\x1B[1;{d}{c}", .{
                mods,
                self.final,
            });
        }

        return try writer.print("\x1B[{c}", .{self.final});
    }
};

test "KittySequence: backspace" {
    var buf: [128]u8 = undefined;

    // Plain
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{ .key = 127, .final = 'u' };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1B[127u", writer.buffered());
    }

    // Release event
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{ .key = 127, .final = 'u', .event = .release };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1B[127;1:3u", writer.buffered());
    }

    // Shift
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{
            .key = 127,
            .final = 'u',
            .mods = .{ .shift = true },
        };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1B[127;2u", writer.buffered());
    }
}

test "KittySequence: text" {
    var buf: [128]u8 = undefined;

    // Plain
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{
            .key = 127,
            .final = 'u',
            .text = "A",
        };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1B[127;;65u", writer.buffered());
    }

    // Release
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{
            .key = 127,
            .final = 'u',
            .event = .release,
            .text = "A",
        };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1B[127;1:3;65u", writer.buffered());
    }

    // Shift
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{
            .key = 127,
            .final = 'u',
            .mods = .{ .shift = true },
            .text = "A",
        };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1B[127;2;65u", writer.buffered());
    }
}
//
test "KittySequence: text with control characters" {
    var buf: [128]u8 = undefined;

    // By itself
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{
            .key = 127,
            .final = 'u',
            .text = "\n",
        };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1b[127u", writer.buffered());
    }

    // With other printables
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{
            .key = 127,
            .final = 'u',
            .text = "A\n",
        };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1b[127;;65u", writer.buffered());
    }
}
//
test "KittySequence: special no mods" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    var seq: KittySequence = .{ .key = 1, .final = 'A' };
    try seq.encode(&writer);
    try testing.expectEqualStrings("\x1B[A", writer.buffered());
}

test "KittySequence: special mods only" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    var seq: KittySequence = .{ .key = 1, .final = 'A', .mods = .{ .shift = true } };
    try seq.encode(&writer);
    try testing.expectEqualStrings("\x1B[1;2A", writer.buffered());
}

test "KittySequence: special mods and event" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    var seq: KittySequence = .{
        .key = 1,
        .final = 'A',
        .event = .release,
        .mods = .{ .shift = true },
    };
    try seq.encode(&writer);
    try testing.expectEqualStrings("\x1B[1;2:3A", writer.buffered());
}

test "kitty: plain text" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_a,
        .mods = .{},
        .utf8 = "abcd",
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("abcd", writer.buffered());
}

test "kitty: repeat with just disambiguate" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_a,
        .action = .repeat,
        .mods = .{},
        .utf8 = "a",
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("a", writer.buffered());
}
//
test "kitty: enter, backspace, tab" {
    var buf: [128]u8 = undefined;
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .key = .enter, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{ .disambiguate = true },
        });
        try testing.expectEqualStrings("\r", writer.buffered());
    }
    {
        // DECBKM reset
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .key = .backspace, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{ .disambiguate = true },
            .backarrow_key_mode = false,
        });
        try testing.expectEqualStrings("\x7f", writer.buffered());
    }
    {
        // DECBKM set (Kitty does not support DECBKM so there should be no change)
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .key = .backspace, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{ .disambiguate = true },
            .backarrow_key_mode = true,
        });
        try testing.expectEqualStrings("\x7f", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .key = .tab, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{ .disambiguate = true },
        });
        try testing.expectEqualStrings("\t", writer.buffered());
    }

    // No release events if "report_all" is not set
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .action = .release, .key = .enter, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{ .disambiguate = true, .report_events = true },
        });
        try testing.expectEqualStrings("", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .action = .release, .key = .backspace, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{ .disambiguate = true, .report_events = true },
        });
        try testing.expectEqualStrings("", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .action = .release, .key = .tab, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{ .disambiguate = true, .report_events = true },
        });
        try testing.expectEqualStrings("", writer.buffered());
    }

    // Release events if "report_all" is set
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .action = .release, .key = .enter, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{
                .disambiguate = true,
                .report_events = true,
                .report_all = true,
            },
        });
        try testing.expectEqualStrings("\x1b[13;1:3u", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .action = .release, .key = .backspace, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{
                .disambiguate = true,
                .report_events = true,
                .report_all = true,
            },
        });
        try testing.expectEqualStrings("\x1b[127;1:3u", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .action = .release, .key = .tab, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{
                .disambiguate = true,
                .report_events = true,
                .report_all = true,
            },
        });
        try testing.expectEqualStrings("\x1b[9;1:3u", writer.buffered());
    }
}

test "kitty: shift+backspace emits CSI u" {
    // Backspace with shift modifier should emit CSI u sequence, not raw 0x7F.
    // This is important for programs that want to distinguish shift+backspace.
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .backspace,
        .mods = .{ .shift = true },
        .utf8 = "",
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("\x1b[127;2u", writer.buffered());
}

test "kitty: alt+backspace emits CSI u" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .backspace,
        .mods = .{ .alt = true },
        // macOS may mark Option as consumed while translating the key. With
        // no attached control text, all modifiers must remain effective.
        .consumed_mods = .{ .alt = true },
        .utf8 = "",
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("\x1b[127;3u", writer.buffered());
}

test "kitty: shift+enter emits CSI u" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .enter,
        .mods = .{ .shift = true },
        .utf8 = "",
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("\x1b[13;2u", writer.buffered());
}

test "kitty: shift+tab emits CSI u" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .tab,
        .mods = .{ .shift = true },
        .utf8 = "",
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("\x1b[9;2u", writer.buffered());
}

test "kitty: enter with all flags" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{ .key = .enter, .mods = .{}, .utf8 = "" }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
    });
    const actual = writer.buffered();
    try testing.expectEqualStrings("[13u", actual[1..]);
}
//
test "kitty: ctrl with all flags" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{ .key = .control_left, .mods = .{ .ctrl = true }, .utf8 = "" }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
    });
    const actual = writer.buffered();
    try testing.expectEqualStrings("[57442;5u", actual[1..]);
}

test "kitty: ctrl release with ctrl mod set" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .action = .release,
        .key = .control_left,
        .mods = .{ .ctrl = true },
        .utf8 = "",
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
    });
    const actual = writer.buffered();
    try testing.expectEqualStrings("[57442;5:3u", actual[1..]);
}

test "kitty: delete" {
    var buf: [128]u8 = undefined;
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .key = .delete, .mods = .{}, .utf8 = "\x7F" }, .{
            .kitty_flags = .{ .disambiguate = true },
        });
        try testing.expectEqualStrings("\x1b[3~", writer.buffered());
    }
}

test "kitty: composing with no modifier" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_a,
        .mods = .{ .shift = true },
        .composing = true,
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("", writer.buffered());
}

test "kitty: composing with modifier" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .shift_left,
        .mods = .{ .shift = true },
        .composing = true,
    }, .{
        .kitty_flags = .{ .disambiguate = true, .report_all = true },
    });
    try testing.expectEqualStrings("\x1b[57441;2u", writer.buffered());
}

test "kitty: composed text with report all" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .unidentified,
        .mods = .{},
        .utf8 = "\xc3\xbb", // û
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\xc3\xbb", writer.buffered());
}

// A key whose base (unshifted) keysym is a dead key has no unshifted
// codepoint, so it has no kitty entry and falls back to writing the text
// directly. That must not happen on release or the text is inserted twice.
test "kitty: text fallback on release" {
    for ([_]bool{ false, true }) |report_all| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{
            .action = .release,
            .key = .unidentified,
            .mods = .{ .shift = true },
            .utf8 = "!",
        }, .{
            .kitty_flags = .{
                .disambiguate = true,
                .report_events = true,
                .report_alternates = true,
                .report_all = report_all,
                .report_associated = true,
            },
        });
        try testing.expectEqualStrings("", writer.buffered());
    }
}

test "kitty: text fallback on repeat" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .action = .repeat,
        .key = .unidentified,
        .mods = .{ .shift = true },
        .utf8 = "!",
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("!", writer.buffered());
}

test "kitty: shifted layout codepoint independent of Option text" {
    // Captured Finnish macOS Option+Shift input. Keep associated text and
    // Shift-only identity separate on press, repeat, and release.
    const cases = .{
        .{ key.Key.digit_8, '8', '(', "{", .{
            "\x1b[56:40;4;123u", "\x1b[56:40;4:2;123u", "\x1b[56:40;4:3u",
        }, .{
            "\x1b[56:40;4u", "\x1b[56:40;4:2u", "\x1b[56:40;4:3u",
        } },
        .{ key.Key.digit_9, '9', ')', "}", .{
            "\x1b[57:41;4;125u", "\x1b[57:41;4:2;125u", "\x1b[57:41;4:3u",
        }, .{
            "\x1b[57:41;4u", "\x1b[57:41;4:2u", "\x1b[57:41;4:3u",
        } },
        .{ key.Key.digit_7, '7', '/', "\\", .{
            "\x1b[55:47;4;92u", "\x1b[55:47;4:2;92u", "\x1b[55:47;4:3u",
        }, .{
            "\x1b[55:47;4u", "\x1b[55:47;4:2u", "\x1b[55:47;4:3u",
        } },
    };
    inline for (cases) |case| {
        inline for (.{ key.Action.press, key.Action.repeat, key.Action.release }, 0..) |action, i| {
            var buf: [128]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&buf);
            try kitty(&writer, .{
                .action = action,
                .key = case[0],
                .unshifted_codepoint = case[1],
                .shifted_codepoint = case[2],
                .utf8 = if (action == .release) "" else case[3],
                .mods = .{ .shift = true, .alt = true },
            }, .{
                .kitty_flags = .{
                    .report_all = true,
                    .report_events = true,
                    .report_alternates = true,
                    .report_associated = true,
                },
            });
            // Both expect the same shifted key. Only macOS includes the Option-generated text.
            const expected = if (builtin.target.os.tag == .macos) case[4][i] else case[5][i];
            try testing.expectEqualStrings(expected, writer.buffered());
        }
    }
}

test "kitty: shifted layout codepoint controls" {
    const Case = struct {
        event: key.KeyEvent,
        expected: []const u8,
    };
    const cases: []const Case = &.{
        // Shift+8 produces '(' in the Finnish layout.
        .{ .event = .{
            .key = .digit_8,
            .unshifted_codepoint = '8',
            .shifted_codepoint = '(',
            .utf8 = "(",
            .mods = .{ .shift = true },
        }, .expected = "\x1b[56:40;2;40u" },
        // Shift+8 produces '*' in the US layout.
        .{ .event = .{
            .key = .digit_8,
            .unshifted_codepoint = '8',
            .shifted_codepoint = '*',
            .utf8 = "*",
            .mods = .{ .shift = true },
        }, .expected = "\x1b[56:42;2;42u" },
        // A textless shortcut still has a shifted identity.
        .{ .event = .{
            .key = .key_a,
            .unshifted_codepoint = 'a',
            .shifted_codepoint = 'A',
            .mods = .{ .ctrl = true, .shift = true },
        }, .expected = "\x1b[97:65;6u" },
        // Alt+! (Alt+Shift+1 on Finnish) remains a textless shortcut.
        .{ .event = .{
            .key = .digit_1,
            .unshifted_codepoint = '1',
            .shifted_codepoint = '!',
            .mods = .{ .alt = true, .shift = true },
        }, .expected = "\x1b[49:33;4u" },
        // Do not report Shift alternates unless Shift is held.
        .{ .event = .{
            .key = .digit_8,
            .unshifted_codepoint = '8',
            .shifted_codepoint = '(',
            .utf8 = "8",
        }, .expected = "\x1b[56;;56u" },
        // An explicit matching codepoint must not fall back to generated text.
        .{ .event = .{
            .key = .key_a,
            .unshifted_codepoint = 'a',
            .shifted_codepoint = 'a',
            .utf8 = "A",
            .mods = .{ .shift = true },
        }, .expected = "\x1b[97;2;65u" },
        // An explicitly unavailable shifted codepoint does not fall back to text.
        .{ .event = .{
            .key = .key_a,
            .unshifted_codepoint = 'a',
            .shifted_codepoint = 0,
            .utf8 = "A",
            .mods = .{ .shift = true },
        }, .expected = "\x1b[97;2;65u" },
        // The unshifted key is lowercase 'a'. With no shifted codepoint supplied,
        // the encoder uses the uppercase 'A' from the event text as the shifted key.
        .{ .event = .{
            .key = .key_a,
            .unshifted_codepoint = 'a',
            .utf8 = "A",
            .mods = .{ .shift = true },
        }, .expected = "\x1b[97:65;2;65u" },
        // Non-ASCII layout keys preserve both alternates.
        .{ .event = .{
            .key = .quote,
            .unshifted_codepoint = 'ä',
            .shifted_codepoint = 'Ä',
            .utf8 = "Ä",
            .mods = .{ .shift = true },
        }, .expected = "\x1b[228:196:39;2;196u" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, case.event, .{
            .kitty_flags = .{
                .report_all = true,
                .report_alternates = true,
                .report_associated = true,
            },
        });
        try testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "kitty: shift+a on US keyboard" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_a,
        .mods = .{ .shift = true },
        .utf8 = "A",
        .unshifted_codepoint = 97, // lowercase A
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_alternates = true,
        },
    });
    try testing.expectEqualStrings("\x1b[97:65;2u", writer.buffered());
}

test "kitty: matching unshifted codepoint" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_a,
        .mods = .{ .shift = true },
        .utf8 = "A",
        .unshifted_codepoint = 65,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_alternates = true,
        },
    });
    // WARNING: This is not a valid encoding. This is a hypothetical encoding
    // just to test that our logic is correct around matching unshifted
    // codepoints. We get an alternate here because the unshifted_codepoint does
    // not match the base key
    try testing.expectEqualStrings("\x1b[65::97;2u", writer.buffered());
}

test "kitty: report alternates with caps" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_j,
        .mods = .{ .caps_lock = true },
        .utf8 = "J",
        .unshifted_codepoint = 106,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\x1b[106;65;74u", writer.buffered());
}

test "kitty: report alternates colon (shift+';')" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .semicolon,
        .mods = .{ .shift = true },
        .utf8 = ":",
        .unshifted_codepoint = ';',
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\x1b[59:58;2;58u", writer.buffered());
}

test "kitty: report alternates with ru layout" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .semicolon,
        .mods = .{},
        .utf8 = "ч",
        .unshifted_codepoint = 1095,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\x1b[1095::59;;1095u", writer.buffered());
}

test "kitty: report alternates with ru layout shifted" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .semicolon,
        .mods = .{ .shift = true },
        .utf8 = "Ч",
        .unshifted_codepoint = 1095,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\x1b[1095:1063:59;2;1063u", writer.buffered());
}

test "kitty: report alternates with ru layout caps lock" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .semicolon,
        .mods = .{ .caps_lock = true },
        .utf8 = "Ч",
        .unshifted_codepoint = 1095,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\x1b[1095::59;65;1063u", writer.buffered());
}

test "kitty: report alternates with hu layout release" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .action = .release,
        .key = .bracket_left,
        .mods = .{ .ctrl = true },
        .utf8 = "",
        .unshifted_codepoint = 337,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
            .report_events = true,
        },
    });
    const actual = writer.buffered();
    try testing.expectEqualStrings("[337::91;5:3u", actual[1..]);
}

// macOS generates utf8 text for arrow keys.
test "kitty: up arrow with utf8" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .arrow_up,
        .mods = .{},
        .utf8 = &.{30},
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("\x1b[A", writer.buffered());
}

test "kitty: shift+tab" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .tab,
        .mods = .{ .shift = true },
        .utf8 = "", // tab
    }, .{
        .kitty_flags = .{ .disambiguate = true, .report_alternates = true },
    });
    try testing.expectEqualStrings("\x1b[9;2u", writer.buffered());
}

test "kitty: left shift" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .shift_left,
        .mods = .{},
        .utf8 = "",
    }, .{
        .kitty_flags = .{ .disambiguate = true, .report_alternates = true },
    });
    try testing.expectEqualStrings("", writer.buffered());
}

test "kitty: left shift with report all" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .shift_left,
        .mods = .{},
        .utf8 = "",
    }, .{
        .kitty_flags = .{ .disambiguate = true, .report_all = true },
    });
    try testing.expectEqualStrings("\x1b[57441u", writer.buffered());
}

test "kitty: report associated with alt text on macOS with option" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_w,
        .mods = .{ .alt = true },
        .utf8 = "∑",
        .unshifted_codepoint = 119,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
        .macos_option_as_alt = .false,
    });
    try testing.expectEqualStrings("\x1b[119;3;8721u", writer.buffered());
}

test "kitty: report associated with alt text on macOS with alt" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;

    {
        // With Alt modifier
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{
            .key = .key_w,
            .mods = .{ .alt = true },
            .utf8 = "∑",
            .unshifted_codepoint = 119,
        }, .{
            .kitty_flags = .{
                .disambiguate = true,
                .report_all = true,
                .report_alternates = true,
                .report_associated = true,
            },
            .macos_option_as_alt = .true,
        });
        try testing.expectEqualStrings("\x1b[119;3u", writer.buffered());
    }

    {
        // Without Alt modifier
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{
            .key = .key_w,
            .mods = .{},
            .utf8 = "∑",
            .unshifted_codepoint = 119,
        }, .{
            .kitty_flags = .{
                .disambiguate = true,
                .report_all = true,
                .report_alternates = true,
                .report_associated = true,
            },
            .macos_option_as_alt = .true,
        });
        try testing.expectEqualStrings("\x1b[119;;8721u", writer.buffered());
    }
}

test "kitty: report associated with modifiers" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_j,
        .mods = .{ .ctrl = true },
        .utf8 = "j",
        .unshifted_codepoint = 106,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\x1b[106;5u", writer.buffered());
}

test "kitty: report associated" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_j,
        .mods = .{ .shift = true },
        .utf8 = "J",
        .unshifted_codepoint = 106,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\x1b[106:74;2;74u", writer.buffered());
}

test "kitty: report associated on release" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .action = .release,
        .key = .key_j,
        .mods = .{ .shift = true },
        .utf8 = "J",
        .unshifted_codepoint = 106,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
            .report_events = true,
        },
    });
    const actual = writer.buffered();
    try testing.expectEqualStrings("[106:74;2:3u", actual[1..]);
}

test "kitty: alternates omit control characters" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .delete,
        .mods = .{},
        .utf8 = &.{0x7F},
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_alternates = true,
            .report_all = true,
        },
    });
    try testing.expectEqualStrings("\x1b[3~", writer.buffered());
}

test "kitty: enter with utf8 (dead key state)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .enter,
        .utf8 = "A",
        .unshifted_codepoint = 0x0D,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_alternates = true,
            .report_all = true,
        },
    });
    try testing.expectEqualStrings("A", writer.buffered());
}

test "kitty: keypad number" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .numpad_1,
        .mods = .{},
        .utf8 = "1",
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
    });
    const actual = writer.buffered();
    try testing.expectEqualStrings("[57400;;49u", actual[1..]);
}

test "kitty: backspace with utf8 (dead key state)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .backspace,
        .utf8 = "A",
        .unshifted_codepoint = 0x0D,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("", writer.buffered());
}

test "legacy: backspace with utf8 (dead key state)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .utf8 = "A",
        .unshifted_codepoint = 0x0D,
    }, .{});
    try testing.expectEqualStrings("", writer.buffered());
}

test "kitty: backspace (DECBKM reset) (report_all: true)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .backspace,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
        .backarrow_key_mode = false,
    });
    try testing.expectEqualStrings("\x1b[127u", writer.buffered());
}

test "kitty: backspace (DECBKM set) (report_all: true)" {
    // Kitty does not support DECBKM so there should be no difference.
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .backspace,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
        .backarrow_key_mode = true,
    });
    try testing.expectEqualStrings("\x1b[127u", writer.buffered());
}

test "legacy: enter with utf8 (dead key state)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .enter,
        .utf8 = "A",
        .unshifted_codepoint = 0x0D,
    }, .{});
    try testing.expectEqualStrings("A", writer.buffered());
}

test "legacy: esc with utf8 (dead key state)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .escape,
        .utf8 = "A",
        .unshifted_codepoint = 0x0D,
    }, .{});
    try testing.expectEqualStrings("A", writer.buffered());
}

test "legacy: alt+escape with modify other state 2" {
    var buf: [128]u8 = undefined;

    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .escape,
            .mods = .{ .alt = true },
        }, .{});
        try testing.expectEqualStrings("\x1b\x1b", writer.buffered());
    }

    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .escape,
            .mods = .{ .alt = true },
        }, .{ .modify_other_keys_state_2 = true });
        try testing.expectEqualStrings("\x1b[27;3;27~", writer.buffered());
    }
}

test "legacy: ctrl+shift+minus (underscore on US)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .minus,
        .mods = .{ .ctrl = true, .shift = true },
        .utf8 = "_",
    }, .{});
    try testing.expectEqualStrings("\x1F", writer.buffered());
}

test "legacy: ctrl+alt+c" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_c,
        .mods = .{ .ctrl = true, .alt = true },
        .utf8 = "c",
    }, .{});
    try testing.expectEqualStrings("\x1b\x03", writer.buffered());
}

test "legacy: alt+c" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_c,
        .utf8 = "c",
        .mods = .{ .alt = true },
    }, .{
        .alt_esc_prefix = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1Bc", writer.buffered());
}

test "legacy: alt+e only unshifted" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_e,
        .unshifted_codepoint = 'e',
        .mods = .{ .alt = true },
    }, .{
        .alt_esc_prefix = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1Be", writer.buffered());
}

test "legacy: alt+unicode" {
    const Case = struct {
        text: []const u8,
        codepoint: u21,
        expected: []const u8,
    };
    const cases = [_]Case{
        .{ .text = "é", .codepoint = 'é', .expected = "\x1B" ++ "é" },
        .{ .text = "ő", .codepoint = 'ő', .expected = "\x1B" ++ "ő" },
        .{ .text = "界", .codepoint = '界', .expected = "\x1B" ++ "界" },
        .{ .text = "😀", .codepoint = '😀', .expected = "\x1B" ++ "😀" },
    };

    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .unidentified,
            .utf8 = case.text,
            .unshifted_codepoint = case.codepoint,
            .mods = .{ .alt = true },
        }, .{
            .alt_esc_prefix = true,
            .macos_option_as_alt = .true,
        });
        try testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "legacy: alt+unicode only unshifted" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .unidentified,
        .unshifted_codepoint = '界',
        .mods = .{ .alt = true },
    }, .{
        .alt_esc_prefix = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1B" ++ "界", writer.buffered());
}

test "legacy: alt+unicode without unshifted" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .unidentified,
        .utf8 = "😀",
        .mods = .{ .alt = true },
    }, .{
        .alt_esc_prefix = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1B" ++ "😀", writer.buffered());
}

test "legacy: alt+x macos" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_c,
        .utf8 = "≈",
        .unshifted_codepoint = 'c',
        .mods = .{ .alt = true },
    }, .{
        .alt_esc_prefix = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1Bc", writer.buffered());
}

test "legacy: shift+alt+. macos" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .period,
        .utf8 = ">",
        .unshifted_codepoint = '.',
        .mods = .{ .alt = true, .shift = true },
    }, .{
        .alt_esc_prefix = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1B>", writer.buffered());
}

test "legacy: alt+ф" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_f,
        .utf8 = "ф",
        .mods = .{ .alt = true },
    }, .{
        .alt_esc_prefix = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1B" ++ "ф", writer.buffered());
}

test "legacy: ctrl+c" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_c,
        .mods = .{ .ctrl = true },
        .utf8 = "c",
    }, .{});
    try testing.expectEqualStrings("\x03", writer.buffered());
}

test "legacy: ctrl+space" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .space,
        .mods = .{ .ctrl = true },
        .utf8 = " ",
    }, .{});
    try testing.expectEqualStrings("\x00", writer.buffered());
}

test "legacy: ctrl+shift+backspace" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .mods = .{ .ctrl = true, .shift = true },
    }, .{});
    try testing.expectEqualStrings("\x08", writer.buffered());
}

test "legacy: ctrl+alt+shift+backspace" {
    const event: key.KeyEvent = .{
        .key = .backspace,
        .mods = .{ .ctrl = true, .alt = true, .shift = true },
    };

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, event, .{});
    try testing.expectEqualStrings("\x1b\x08", writer.buffered());

    writer = .fixed(&buf);
    try legacy(&writer, event, .{ .modify_other_keys_state_2 = true });
    try testing.expectEqualStrings("\x1b[27;8;127~", writer.buffered());
}

test "legacy: backspace (DECBKM reset)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .mods = .{},
    }, .{ .backarrow_key_mode = false });
    try testing.expectEqualStrings("\x7f", writer.buffered());
}

test "legacy: backspace (DECBKM reset, with ctrl)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .mods = .{
            .ctrl = true,
        },
    }, .{ .backarrow_key_mode = false });
    try testing.expectEqualStrings("\x08", writer.buffered());
}

test "legacy: backspace (DECBKM set)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .mods = .{},
    }, .{ .backarrow_key_mode = true });
    try testing.expectEqualStrings("\x08", writer.buffered());
}

test "legacy: backspace (DECBKM set, with ctrl)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .mods = .{
            .ctrl = true,
        },
    }, .{ .backarrow_key_mode = true });
    try testing.expectEqualStrings("\x7f", writer.buffered());
}

test "legacy: ctrl+shift+char with modify other state 2" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_h,
        .mods = .{ .ctrl = true, .shift = true },
        .utf8 = "H",
    }, .{
        .modify_other_keys_state_2 = true,
    });
    try testing.expectEqualStrings("\x1b[27;6;72~", writer.buffered());
}

test "legacy: ctrl+char with modify other state 2" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_p,
        .mods = .{ .ctrl = true },
        .utf8 = "p",
    }, .{
        .modify_other_keys_state_2 = true,
    });
    try testing.expectEqualStrings("\x1b[27;5;112~", writer.buffered());
}

test "legacy: ctrl+char without modify other state 2" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_p,
        .mods = .{ .ctrl = true },
        .utf8 = "p",
    }, .{});
    try testing.expectEqualStrings("\x10", writer.buffered());
}

test "legacy: ctrl+shift+char with modify other state 2 and consumed mods" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_h,
        .mods = .{ .ctrl = true, .shift = true },
        .consumed_mods = .{ .shift = true },
        .utf8 = "H",
    }, .{
        .modify_other_keys_state_2 = true,
    });
    try testing.expectEqualStrings("\x1b[27;6;72~", writer.buffered());
}

test "legacy: alt+digit with modify other state 2" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .digit_8,
        .mods = .{ .alt = true },
        .consumed_mods = .{},
        .utf8 = "8",
    }, .{
        .modify_other_keys_state_2 = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1b[27;3;56~", writer.buffered());
}

test "legacy: alt+digit with modify other state 2 and macos-option-as-alt = false" {
    if (comptime builtin.target.os.tag != .macos) return error.SkipZigTest;
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .digit_8,
        .mods = .{ .alt = true },
        .consumed_mods = .{ .alt = true },
        .utf8 = "[", // common translation of option+8 with European keyboard layouts
    }, .{
        .modify_other_keys_state_2 = true,
        .macos_option_as_alt = .false,
    });
    try testing.expectEqualStrings("[", writer.buffered());
}

test "legacy: fixterm awkward letters" {
    var buf: [128]u8 = undefined;
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .key_i,
            .mods = .{ .ctrl = true },
            .utf8 = "i",
        }, .{});
        try testing.expectEqualStrings("\x1b[105;5u", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .key_m,
            .mods = .{ .ctrl = true },
            .utf8 = "m",
        }, .{});
        try testing.expectEqualStrings("\x1b[109;5u", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .bracket_left,
            .mods = .{ .ctrl = true },
            .utf8 = "[",
        }, .{});
        try testing.expectEqualStrings("\x1b[91;5u", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .digit_2,
            .mods = .{ .ctrl = true, .shift = true },
            .utf8 = "@",
            .unshifted_codepoint = '2',
        }, .{});
        try testing.expectEqualStrings("\x1b[64;5u", writer.buffered());
    }
}

// These tests apply Kitty's behavior to CSIu where ctrl+shift+letter
// is sent as the unshifted letter with the shift modifier present.
test "legacy: ctrl+shift+letter ascii" {
    var buf: [128]u8 = undefined;
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .key_m,
            .mods = .{ .ctrl = true, .shift = true },
            .utf8 = "M",
            .unshifted_codepoint = 'm',
        }, .{});
        try testing.expectEqualStrings("\x1b[109;6u", writer.buffered());
    }
}

test "legacy: shift+function key should use all mods" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .arrow_up,
        .mods = .{ .shift = true },
        .consumed_mods = .{ .shift = true },
    }, .{});
    try testing.expectEqualStrings("\x1b[1;2A", writer.buffered());
}

test "legacy: keypad enter" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .numpad_enter,
        .mods = .{},
        .consumed_mods = .{},
    }, .{});
    try testing.expectEqualStrings("\r", writer.buffered());
}

test "legacy: keypad 1" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .numpad_1,
        .mods = .{},
        .consumed_mods = .{},
        .utf8 = "1",
    }, .{});
    try testing.expectEqualStrings("1", writer.buffered());
}

test "legacy: keypad 1 with modify other state 2" {
    var buf: [128]u8 = undefined;

    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .numpad_1,
            .mods = .{ .ctrl = true },
            .utf8 = "1",
        }, .{
            .modify_other_keys_state_2 = true,
        });
        try testing.expectEqualStrings("1", writer.buffered());
    }

    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .numpad_1,
            .mods = .{ .ctrl = true },
            .utf8 = "1",
        }, .{
            .keypad_key_application = true,
            .modify_other_keys_state_2 = true,
        });
        try testing.expectEqualStrings("\x1bO5q", writer.buffered());
    }
}

test "legacy: keypad 1 with application keypad" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .numpad_1,
        .mods = .{},
        .consumed_mods = .{},
        .utf8 = "1",
    }, .{
        .keypad_key_application = true,
    });
    try testing.expectEqualStrings("\x1bOq", writer.buffered());
}

test "legacy: keypad 1 with application keypad and numlock" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .numpad_1,
        .mods = .{ .num_lock = true },
        .consumed_mods = .{},
        .utf8 = "1",
    }, .{
        .keypad_key_application = true,
    });
    try testing.expectEqualStrings("\x1bOq", writer.buffered());
}

test "legacy: keypad 1 with application keypad and numlock ignore" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .numpad_1,
        .mods = .{ .num_lock = false },
        .consumed_mods = .{},
        .utf8 = "1",
    }, .{
        .keypad_key_application = true,
        .ignore_keypad_with_numlock = true,
    });
    try testing.expectEqualStrings("1", writer.buffered());
}

test "legacy: f1" {
    var buf: [128]u8 = undefined;

    // F1
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .f1,
            .mods = .{ .ctrl = true },
            .consumed_mods = .{},
        }, .{});
        try testing.expectEqualStrings("\x1b[1;5P", writer.buffered());
    }

    // F2
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .f2,
            .mods = .{ .ctrl = true },
            .consumed_mods = .{},
        }, .{});
        try testing.expectEqualStrings("\x1b[1;5Q", writer.buffered());
    }

    // F3
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .f3,
            .mods = .{ .ctrl = true },
            .consumed_mods = .{},
        }, .{});
        try testing.expectEqualStrings("\x1b[13;5~", writer.buffered());
    }

    // F4
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .f4,
            .mods = .{ .ctrl = true },
            .consumed_mods = .{},
        }, .{});
        try testing.expectEqualStrings("\x1b[1;5S", writer.buffered());
    }

    // F5 uses new encoding
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .f5,
            .mods = .{ .ctrl = true },
            .consumed_mods = .{},
        }, .{});
        try testing.expectEqualStrings("\x1b[15;5~", writer.buffered());
    }
}

test "legacy: f13 through f25" {
    const Case = struct { key: key.Key, code: u8 };
    const cases = [_]Case{
        .{ .key = .f13, .code = 25 },
        .{ .key = .f14, .code = 26 },
        .{ .key = .f15, .code = 28 },
        .{ .key = .f16, .code = 29 },
        .{ .key = .f17, .code = 31 },
        .{ .key = .f18, .code = 32 },
        .{ .key = .f19, .code = 33 },
        .{ .key = .f20, .code = 34 },
        .{ .key = .f21, .code = 42 },
        .{ .key = .f22, .code = 43 },
        .{ .key = .f23, .code = 44 },
        .{ .key = .f24, .code = 45 },
        .{ .key = .f25, .code = 46 },
    };

    var buf: [128]u8 = undefined;
    var expected_buf: [32]u8 = undefined;
    for (cases) |case| {
        {
            var writer: std.Io.Writer = .fixed(&buf);
            try legacy(&writer, .{ .key = case.key }, .{});
            const expected = try std.mem.print(
                &expected_buf,
                "\x1b[{}~",
                .{case.code},
            );
            try testing.expectEqualStrings(expected, writer.buffered());
        }

        {
            var writer: std.Io.Writer = .fixed(&buf);
            try legacy(&writer, .{
                .key = case.key,
                .mods = .{ .ctrl = true },
            }, .{ .modify_other_keys_state_2 = true });
            const expected = try std.mem.print(
                &expected_buf,
                "\x1b[{};5~",
                .{case.code},
            );
            try testing.expectEqualStrings(expected, writer.buffered());
        }
    }
}

test "legacy: help and context menu" {
    const Case = struct { key: key.Key, code: u8 };
    const cases = [_]Case{
        .{ .key = .help, .code = 28 },
        .{ .key = .context_menu, .code = 29 },
    };

    var buf: [128]u8 = undefined;
    var expected_buf: [32]u8 = undefined;
    for (cases) |case| {
        {
            var writer: std.Io.Writer = .fixed(&buf);
            try legacy(&writer, .{ .key = case.key }, .{});
            const expected = try std.mem.print(
                &expected_buf,
                "\x1b[{}~",
                .{case.code},
            );
            try testing.expectEqualStrings(expected, writer.buffered());
        }

        {
            var writer: std.Io.Writer = .fixed(&buf);
            try legacy(&writer, .{
                .key = case.key,
                .mods = .{ .ctrl = true },
            }, .{ .modify_other_keys_state_2 = true });
            const expected = try std.mem.print(
                &expected_buf,
                "\x1b[{};5~",
                .{case.code},
            );
            try testing.expectEqualStrings(expected, writer.buffered());
        }
    }
}

test "legacy: left_shift+tab" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .tab,
        .mods = .{
            .shift = true,
            .sides = .{ .shift = .left },
        },
    }, .{});
    try testing.expectEqualStrings("\x1b[Z", writer.buffered());
}

test "legacy: right_shift+tab" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .tab,
        .mods = .{
            .shift = true,
            .sides = .{ .shift = .right },
        },
    }, .{});
    try testing.expectEqualStrings("\x1b[Z", writer.buffered());
}

test "legacy: hu layout ctrl+ő sends proper codepoint" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .bracket_left,
        .mods = .{ .ctrl = true },
        .utf8 = "ő",
        .unshifted_codepoint = 337,
    }, .{});
    const actual = writer.buffered();
    try testing.expectEqualStrings("[337;5u", actual[1..]);
}

test "legacy: super-only on macOS with text" {
    if (comptime builtin.target.os.tag != .macos) return error.SkipZigTest;

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_b,
        .utf8 = "b",
        .mods = .{ .super = true },
    }, .{});
    try testing.expectEqualStrings("", writer.buffered());
}

test "legacy: super and other mods on macOS with text" {
    if (comptime builtin.target.os.tag != .macos) return error.SkipZigTest;

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_b,
        .utf8 = "B",
        .mods = .{ .super = true, .shift = true },
    }, .{});
    try testing.expectEqualStrings("", writer.buffered());
}

test "legacy: backspace with DEL utf8 (DECBKM reset)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .utf8 = &.{0x7F},
        .unshifted_codepoint = 0x08,
    }, .{ .backarrow_key_mode = false });
    try testing.expectEqualStrings("\x7F", writer.buffered());
}

test "legacy: backspace with DEL utf8 (DECBKM set)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .utf8 = &.{0x7F},
        .unshifted_codepoint = 0x08,
    }, .{ .backarrow_key_mode = true });
    try testing.expectEqualStrings("\x08", writer.buffered());
}

test "ctrlseq: normal ctrl c" {
    const seq = ctrlSeq(.unidentified, "c", 'c', .{ .ctrl = true });
    try testing.expectEqual(@as(u8, 0x03), seq.?);
}

test "ctrlseq: normal ctrl c, right control" {
    const seq = ctrlSeq(.unidentified, "c", 'c', .{ .ctrl = true, .sides = .{ .ctrl = .right } });
    try testing.expectEqual(@as(u8, 0x03), seq.?);
}

test "ctrlseq: alt should be allowed" {
    const seq = ctrlSeq(.unidentified, "c", 'c', .{ .alt = true, .ctrl = true });
    try testing.expectEqual(@as(u8, 0x03), seq.?);
}

test "ctrlseq: no ctrl does nothing" {
    try testing.expect(ctrlSeq(.unidentified, "c", 'c', .{}) == null);
}

test "ctrlseq: shifted non-character" {
    const seq = ctrlSeq(.unidentified, "_", '-', .{ .ctrl = true, .shift = true });
    try testing.expectEqual(@as(u8, 0x1F), seq.?);
}

test "ctrlseq: caps ascii letter" {
    const seq = ctrlSeq(.unidentified, "C", 'c', .{ .ctrl = true, .caps_lock = true });
    try testing.expectEqual(@as(u8, 0x03), seq.?);
}

test "ctrlseq: shift does not generate ctrl seq" {
    try testing.expect(ctrlSeq(.unidentified, "C", 'c', .{ .shift = true }) == null);
    try testing.expect(ctrlSeq(.unidentified, "C", 'c', .{ .shift = true, .ctrl = true }) == null);
}

test "ctrlseq: russian ctrl c" {
    const seq = ctrlSeq(.key_c, "с", 0x0441, .{ .ctrl = true });
    try testing.expectEqual(@as(u8, 0x03), seq.?);
}

test "ctrlseq: russian shifted ctrl c" {
    const seq = ctrlSeq(.key_c, "с", 0x0441, .{ .ctrl = true, .shift = true });
    try testing.expect(seq == null);
}

test "ctrlseq: russian alt ctrl c" {
    const seq = ctrlSeq(.key_c, "с", 0x0441, .{ .ctrl = true, .alt = true });
    try testing.expectEqual(@as(u8, 0x03), seq.?);
}

test "ctrlseq: right ctrl c" {
    const seq = ctrlSeq(.key_c, "с", 'c', .{
        .ctrl = true,
        .sides = .{ .ctrl = .right },
    });
    try testing.expectEqual(@as(u8, 0x03), seq.?);
}

// win32-input-mode test vectors. Unless a comment says otherwise, each
// expected record is one that a real keyboard produced in a Windows 11
// console window (conhost) on a US layout, with Num Lock off.
//
// These options treat Alt as Alt, as on Windows. On macOS, an Option key
// that types text is reported as AltGr instead. The "win32: macOS Option"
// test covers that.
const win32_test_opts: Options = .{
    .win32_input = true,
    .macos_option_as_alt = .true,
};

test "win32: letters with modifiers" {
    const cases = [_]struct { key.KeyEvent, []const u8 }{
        .{ .{ .key = .key_a, .utf8 = "a", .unshifted_codepoint = 'a' }, "\x1b[65;30;97;1;0;1_" },
        .{ .{ .action = .release, .key = .key_a, .unshifted_codepoint = 'a' }, "\x1b[65;30;97;0;0;1_" },
        .{ .{ .key = .key_z, .utf8 = "z", .unshifted_codepoint = 'z' }, "\x1b[90;44;122;1;0;1_" },
        .{ .{ .key = .key_a, .mods = .{ .shift = true }, .consumed_mods = .{ .shift = true }, .utf8 = "A", .unshifted_codepoint = 'a' }, "\x1b[65;30;65;1;16;1_" },
        .{ .{ .action = .release, .key = .key_a, .mods = .{ .shift = true }, .unshifted_codepoint = 'a' }, "\x1b[65;30;65;0;16;1_" },
        .{ .{ .key = .key_a, .mods = .{ .ctrl = true }, .unshifted_codepoint = 'a' }, "\x1b[65;30;1;1;8;1_" },
        .{ .{ .key = .key_a, .mods = .{ .ctrl = true }, .utf8 = "\x01", .unshifted_codepoint = 'a' }, "\x1b[65;30;1;1;8;1_" },
        .{ .{ .action = .release, .key = .key_a, .mods = .{ .ctrl = true }, .unshifted_codepoint = 'a' }, "\x1b[65;30;1;0;8;1_" },
        .{ .{ .key = .key_a, .mods = .{ .ctrl = true, .shift = true }, .unshifted_codepoint = 'a' }, "\x1b[65;30;1;1;24;1_" },
        .{ .{ .key = .key_a, .mods = .{ .ctrl = true, .sides = .{ .ctrl = .right } }, .unshifted_codepoint = 'a' }, "\x1b[65;30;1;1;4;1_" },
        .{ .{ .key = .key_a, .mods = .{ .alt = true }, .utf8 = "a", .unshifted_codepoint = 'a' }, "\x1b[65;30;97;1;2;1_" },
        // A key released with Alt held carries no character.
        .{ .{ .action = .release, .key = .key_a, .mods = .{ .alt = true }, .unshifted_codepoint = 'a' }, "\x1b[65;30;0;0;2;1_" },
        .{ .{ .key = .key_a, .mods = .{ .alt = true, .shift = true }, .consumed_mods = .{ .shift = true }, .utf8 = "A", .unshifted_codepoint = 'a' }, "\x1b[65;30;65;1;18;1_" },
        .{ .{ .action = .release, .key = .key_a, .mods = .{ .alt = true, .shift = true }, .unshifted_codepoint = 'a' }, "\x1b[65;30;0;0;18;1_" },
        .{ .{ .key = .key_a, .mods = .{ .alt = true, .sides = .{ .alt = .right } }, .utf8 = "a", .unshifted_codepoint = 'a' }, "\x1b[65;30;97;1;1;1_" },
        .{ .{ .action = .release, .key = .key_a, .mods = .{ .alt = true, .sides = .{ .alt = .right } }, .unshifted_codepoint = 'a' }, "\x1b[65;30;0;0;1;1_" },
        .{ .{ .key = .key_a, .mods = .{ .ctrl = true, .alt = true }, .unshifted_codepoint = 'a' }, "\x1b[65;30;0;1;10;1_" },
        .{ .{ .action = .release, .key = .key_a, .mods = .{ .ctrl = true, .alt = true }, .unshifted_codepoint = 'a' }, "\x1b[65;30;0;0;10;1_" },
        .{ .{ .key = .key_a, .mods = .{ .caps_lock = true }, .utf8 = "A", .unshifted_codepoint = 'a' }, "\x1b[65;30;65;1;128;1_" },
        .{ .{ .action = .release, .key = .key_a, .mods = .{ .caps_lock = true }, .unshifted_codepoint = 'a' }, "\x1b[65;30;65;0;128;1_" },
        .{ .{ .key = .key_a, .mods = .{ .caps_lock = true, .shift = true }, .consumed_mods = .{ .shift = true }, .utf8 = "a", .unshifted_codepoint = 'a' }, "\x1b[65;30;97;1;144;1_" },
        .{ .{ .action = .release, .key = .key_a, .mods = .{ .caps_lock = true, .shift = true }, .unshifted_codepoint = 'a' }, "\x1b[65;30;97;0;144;1_" },
        .{ .{ .key = .key_a, .mods = .{ .num_lock = true }, .utf8 = "a", .unshifted_codepoint = 'a' }, "\x1b[65;30;97;1;32;1_" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, case[0], win32_test_opts);
        try testing.expectEqualStrings(case[1], writer.buffered());
    }
}

test "win32: digits and punctuation" {
    const cases = [_]struct { key.KeyEvent, []const u8 }{
        .{ .{ .key = .digit_1, .utf8 = "1", .unshifted_codepoint = '1' }, "\x1b[49;2;49;1;0;1_" },
        .{ .{ .key = .digit_1, .mods = .{ .shift = true }, .consumed_mods = .{ .shift = true }, .utf8 = "!", .unshifted_codepoint = '1' }, "\x1b[49;2;33;1;16;1_" },
        .{ .{ .action = .release, .key = .digit_1, .mods = .{ .shift = true }, .unshifted_codepoint = '1' }, "\x1b[49;2;33;0;16;1_" },
        .{ .{ .key = .digit_1, .mods = .{ .caps_lock = true }, .utf8 = "1", .unshifted_codepoint = '1' }, "\x1b[49;2;49;1;128;1_" },
        .{ .{ .key = .digit_1, .mods = .{ .ctrl = true }, .unshifted_codepoint = '1' }, "\x1b[49;2;0;1;8;1_" },
        .{ .{ .key = .digit_1, .mods = .{ .alt = true }, .utf8 = "1", .unshifted_codepoint = '1' }, "\x1b[49;2;49;1;2;1_" },
        .{ .{ .action = .release, .key = .digit_1, .mods = .{ .alt = true }, .unshifted_codepoint = '1' }, "\x1b[49;2;0;0;2;1_" },
        .{ .{ .key = .digit_2, .mods = .{ .ctrl = true }, .unshifted_codepoint = '2' }, "\x1b[50;3;0;1;8;1_" },
        .{ .{ .key = .digit_2, .mods = .{ .ctrl = true, .shift = true }, .unshifted_codepoint = '2' }, "\x1b[50;3;0;1;24;1_" },
        .{ .{ .key = .digit_6, .mods = .{ .ctrl = true, .shift = true }, .unshifted_codepoint = '6' }, "\x1b[54;7;30;1;24;1_" },
        .{ .{ .key = .minus, .utf8 = "-", .unshifted_codepoint = '-' }, "\x1b[189;12;45;1;0;1_" },
        .{ .{ .key = .minus, .mods = .{ .ctrl = true }, .unshifted_codepoint = '-' }, "\x1b[189;12;0;1;8;1_" },
        .{ .{ .key = .minus, .mods = .{ .ctrl = true, .shift = true }, .unshifted_codepoint = '-' }, "\x1b[189;12;31;1;24;1_" },
        .{ .{ .key = .bracket_left, .utf8 = "[", .unshifted_codepoint = '[' }, "\x1b[219;26;91;1;0;1_" },
        .{ .{ .key = .bracket_left, .mods = .{ .ctrl = true }, .unshifted_codepoint = '[' }, "\x1b[219;26;27;1;8;1_" },
        .{ .{ .key = .bracket_left, .mods = .{ .alt = true }, .utf8 = "[", .unshifted_codepoint = '[' }, "\x1b[219;26;91;1;2;1_" },
        .{ .{ .key = .backslash, .mods = .{ .ctrl = true }, .unshifted_codepoint = '\\' }, "\x1b[220;43;28;1;8;1_" },
        .{ .{ .key = .bracket_right, .mods = .{ .ctrl = true }, .unshifted_codepoint = ']' }, "\x1b[221;27;29;1;8;1_" },
        .{ .{ .key = .quote, .utf8 = "'", .unshifted_codepoint = '\'' }, "\x1b[222;40;39;1;0;1_" },
        .{ .{ .key = .quote, .mods = .{ .shift = true }, .consumed_mods = .{ .shift = true }, .utf8 = "\"", .unshifted_codepoint = '\'' }, "\x1b[222;40;34;1;16;1_" },
        .{ .{ .key = .backquote, .utf8 = "`", .unshifted_codepoint = '`' }, "\x1b[192;41;96;1;0;1_" },
        .{ .{ .key = .semicolon, .utf8 = ";", .unshifted_codepoint = ';' }, "\x1b[186;39;59;1;0;1_" },
        .{ .{ .key = .slash, .utf8 = "/", .unshifted_codepoint = '/' }, "\x1b[191;53;47;1;0;1_" },
        .{ .{ .key = .comma, .utf8 = ",", .unshifted_codepoint = ',' }, "\x1b[188;51;44;1;0;1_" },
        .{ .{ .key = .period, .utf8 = ".", .unshifted_codepoint = '.' }, "\x1b[190;52;46;1;0;1_" },
        .{ .{ .key = .equal, .utf8 = "=", .unshifted_codepoint = '=' }, "\x1b[187;13;61;1;0;1_" },
        .{ .{ .key = .intl_backslash, .utf8 = "\\", .unshifted_codepoint = '\\' }, "\x1b[226;86;92;1;0;1_" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, case[0], win32_test_opts);
        try testing.expectEqualStrings(case[1], writer.buffered());
    }
}

test "win32: enter, tab, escape, backspace and space" {
    const cases = [_]struct { key.KeyEvent, []const u8 }{
        .{ .{ .key = .enter, .utf8 = "\r" }, "\x1b[13;28;13;1;0;1_" },
        .{ .{ .action = .release, .key = .enter }, "\x1b[13;28;13;0;0;1_" },
        .{ .{ .key = .enter, .mods = .{ .ctrl = true } }, "\x1b[13;28;10;1;8;1_" },
        .{ .{ .key = .enter, .mods = .{ .ctrl = true, .sides = .{ .ctrl = .right } } }, "\x1b[13;28;10;1;4;1_" },
        .{ .{ .key = .enter, .mods = .{ .shift = true } }, "\x1b[13;28;13;1;16;1_" },
        .{ .{ .key = .enter, .mods = .{ .ctrl = true, .shift = true } }, "\x1b[13;28;0;1;24;1_" },
        .{ .{ .key = .enter, .mods = .{ .ctrl = true, .alt = true } }, "\x1b[13;28;0;1;10;1_" },
        .{ .{ .key = .enter, .mods = .{ .ctrl = true, .alt = true, .shift = true } }, "\x1b[13;28;0;1;26;1_" },
        .{ .{ .key = .enter, .mods = .{ .caps_lock = true } }, "\x1b[13;28;13;1;128;1_" },
        .{ .{ .key = .enter, .mods = .{ .caps_lock = true, .shift = true } }, "\x1b[13;28;13;1;144;1_" },
        .{ .{ .key = .numpad_enter }, "\x1b[13;28;13;1;256;1_" },
        .{ .{ .key = .numpad_enter, .mods = .{ .ctrl = true } }, "\x1b[13;28;10;1;264;1_" },
        .{ .{ .key = .numpad_enter, .mods = .{ .shift = true } }, "\x1b[13;28;13;1;272;1_" },
        .{ .{ .key = .numpad_enter, .mods = .{ .ctrl = true, .shift = true } }, "\x1b[13;28;0;1;280;1_" },
        .{ .{ .key = .numpad_enter, .mods = .{ .ctrl = true, .alt = true } }, "\x1b[13;28;0;1;266;1_" },
        .{ .{ .key = .tab, .utf8 = "\t" }, "\x1b[9;15;9;1;0;1_" },
        .{ .{ .key = .tab, .mods = .{ .shift = true } }, "\x1b[9;15;9;1;16;1_" },
        .{ .{ .key = .tab, .mods = .{ .ctrl = true } }, "\x1b[9;15;0;1;8;1_" },
        .{ .{ .key = .tab, .mods = .{ .ctrl = true, .shift = true } }, "\x1b[9;15;0;1;24;1_" },
        .{ .{ .key = .escape, .utf8 = "\x1b" }, "\x1b[27;1;27;1;0;1_" },
        .{ .{ .action = .release, .key = .escape }, "\x1b[27;1;27;0;0;1_" },
        .{ .{ .key = .escape, .mods = .{ .shift = true } }, "\x1b[27;1;27;1;16;1_" },
        .{ .{ .key = .backspace, .utf8 = "\x7f" }, "\x1b[8;14;8;1;0;1_" },
        .{ .{ .key = .backspace, .mods = .{ .shift = true } }, "\x1b[8;14;8;1;16;1_" },
        .{ .{ .key = .backspace, .mods = .{ .ctrl = true } }, "\x1b[8;14;127;1;8;1_" },
        .{ .{ .key = .backspace, .mods = .{ .ctrl = true, .shift = true } }, "\x1b[8;14;0;1;24;1_" },
        .{ .{ .key = .backspace, .mods = .{ .alt = true } }, "\x1b[8;14;8;1;2;1_" },
        .{ .{ .action = .release, .key = .backspace, .mods = .{ .alt = true } }, "\x1b[8;14;0;0;2;1_" },
        .{ .{ .key = .backspace, .mods = .{ .alt = true, .shift = true } }, "\x1b[8;14;8;1;18;1_" },
        .{ .{ .key = .backspace, .mods = .{ .ctrl = true, .alt = true } }, "\x1b[8;14;0;1;10;1_" },
        .{ .{ .key = .space, .utf8 = " ", .unshifted_codepoint = ' ' }, "\x1b[32;57;32;1;0;1_" },
        .{ .{ .key = .space, .mods = .{ .shift = true }, .utf8 = " ", .unshifted_codepoint = ' ' }, "\x1b[32;57;32;1;16;1_" },
        .{ .{ .key = .space, .mods = .{ .ctrl = true }, .unshifted_codepoint = ' ' }, "\x1b[32;57;32;1;8;1_" },
        .{ .{ .key = .space, .mods = .{ .ctrl = true, .shift = true }, .unshifted_codepoint = ' ' }, "\x1b[32;57;0;1;24;1_" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, case[0], win32_test_opts);
        try testing.expectEqualStrings(case[1], writer.buffered());
    }
}

test "win32: arrow, editing and function keys" {
    const cases = [_]struct { key.KeyEvent, []const u8 }{
        .{ .{ .key = .arrow_up }, "\x1b[38;72;0;1;256;1_" },
        .{ .{ .action = .release, .key = .arrow_up }, "\x1b[38;72;0;0;256;1_" },
        .{ .{ .key = .arrow_down }, "\x1b[40;80;0;1;256;1_" },
        .{ .{ .key = .arrow_left }, "\x1b[37;75;0;1;256;1_" },
        .{ .{ .key = .arrow_right }, "\x1b[39;77;0;1;256;1_" },
        .{ .{ .key = .arrow_up, .mods = .{ .ctrl = true } }, "\x1b[38;72;0;1;264;1_" },
        .{ .{ .key = .arrow_left, .mods = .{ .shift = true } }, "\x1b[37;75;0;1;272;1_" },
        .{ .{ .key = .arrow_right, .mods = .{ .alt = true } }, "\x1b[39;77;0;1;258;1_" },
        .{ .{ .action = .release, .key = .arrow_right, .mods = .{ .alt = true } }, "\x1b[39;77;0;0;258;1_" },
        .{ .{ .key = .insert }, "\x1b[45;82;0;1;256;1_" },
        .{ .{ .key = .delete }, "\x1b[46;83;0;1;256;1_" },
        .{ .{ .key = .home }, "\x1b[36;71;0;1;256;1_" },
        .{ .{ .key = .end }, "\x1b[35;79;0;1;256;1_" },
        .{ .{ .key = .page_up }, "\x1b[33;73;0;1;256;1_" },
        .{ .{ .key = .page_down }, "\x1b[34;81;0;1;256;1_" },
        .{ .{ .key = .delete, .mods = .{ .ctrl = true } }, "\x1b[46;83;0;1;264;1_" },
        .{ .{ .key = .delete, .mods = .{ .shift = true } }, "\x1b[46;83;0;1;272;1_" },
        .{ .{ .key = .context_menu }, "\x1b[93;93;0;1;256;1_" },
        .{ .{ .key = .f1 }, "\x1b[112;59;0;1;0;1_" },
        .{ .{ .key = .f2 }, "\x1b[113;60;0;1;0;1_" },
        .{ .{ .key = .f5 }, "\x1b[116;63;0;1;0;1_" },
        .{ .{ .key = .f10 }, "\x1b[121;68;0;1;0;1_" },
        .{ .{ .key = .f12 }, "\x1b[123;88;0;1;0;1_" },
        .{ .{ .key = .f13 }, "\x1b[124;100;0;1;0;1_" },
        .{ .{ .key = .f1, .mods = .{ .shift = true } }, "\x1b[112;59;0;1;16;1_" },
        .{ .{ .key = .f5, .mods = .{ .ctrl = true } }, "\x1b[116;63;0;1;8;1_" },
        // Not captured.
        .{ .{ .key = .pause }, "\x1b[19;69;0;1;0;1_" },
        // Ctrl+Pause is Break. These were captured by sending the
        // keyboard's scan codes (Ctrl, then E0 46) with SendInput, which
        // Windows maps the same way as a real keyboard. The console never
        // showed the press because the host raised CTRL_BREAK_EVENT for
        // it and dropped it.
        .{ .{ .key = .pause, .mods = .{ .ctrl = true } }, "\x1b[3;70;3;1;264;1_" },
        .{ .{ .action = .release, .key = .pause, .mods = .{ .ctrl = true } }, "\x1b[3;70;3;0;264;1_" },
        .{ .{ .action = .release, .key = .pause, .mods = .{ .ctrl = true, .sides = .{ .ctrl = .right } } }, "\x1b[3;70;3;0;260;1_" },
        .{ .{ .key = .pause, .mods = .{ .ctrl = true, .alt = true } }, "\x1b[3;70;0;1;266;1_" },
        .{ .{ .action = .release, .key = .pause, .mods = .{ .ctrl = true, .alt = true } }, "\x1b[3;70;0;0;266;1_" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, case[0], win32_test_opts);
        try testing.expectEqualStrings(case[1], writer.buffered());
    }
}

test "win32: keypad" {
    const num: key.Mods = .{ .num_lock = true };
    const cases = [_]struct { key.KeyEvent, []const u8 }{
        // With Num Lock off, the digits are navigation keys.
        .{ .{ .key = .numpad_0 }, "\x1b[45;82;0;1;0;1_" },
        .{ .{ .key = .numpad_1 }, "\x1b[35;79;0;1;0;1_" },
        .{ .{ .key = .numpad_5 }, "\x1b[12;76;0;1;0;1_" },
        .{ .{ .key = .numpad_8 }, "\x1b[38;72;0;1;0;1_" },
        .{ .{ .key = .numpad_decimal }, "\x1b[46;83;0;1;0;1_" },
        .{ .{ .key = .numpad_add, .utf8 = "+" }, "\x1b[107;78;43;1;0;1_" },
        .{ .{ .key = .numpad_subtract, .utf8 = "-" }, "\x1b[109;74;45;1;0;1_" },
        .{ .{ .key = .numpad_multiply, .utf8 = "*" }, "\x1b[106;55;42;1;0;1_" },
        .{ .{ .key = .numpad_divide, .utf8 = "/" }, "\x1b[111;53;47;1;256;1_" },
        .{ .{ .key = .numpad_equal }, "\x1b[12;89;0;1;0;1_" },
        // Ghostty's own keypad navigation keys, which Windows reports
        // as the digit keys with Num Lock off. Not captured.
        .{ .{ .key = .numpad_up }, "\x1b[38;72;0;1;0;1_" },
        .{ .{ .key = .numpad_insert, .mods = num }, "\x1b[45;82;0;1;32;1_" },

        // Num Lock on.
        .{ .{ .key = .numpad_0, .mods = num, .utf8 = "0" }, "\x1b[96;82;48;1;32;1_" },
        .{ .{ .action = .release, .key = .numpad_0, .mods = num }, "\x1b[96;82;48;0;32;1_" },
        .{ .{ .key = .numpad_1, .mods = num, .utf8 = "1" }, "\x1b[97;79;49;1;32;1_" },
        .{ .{ .key = .numpad_5, .mods = num, .utf8 = "5" }, "\x1b[101;76;53;1;32;1_" },
        .{ .{ .key = .numpad_8, .mods = num, .utf8 = "8" }, "\x1b[104;72;56;1;32;1_" },
        .{ .{ .key = .numpad_decimal, .mods = num, .utf8 = "." }, "\x1b[110;83;46;1;32;1_" },
        .{ .{ .key = .numpad_add, .mods = num, .utf8 = "+" }, "\x1b[107;78;43;1;32;1_" },
        .{ .{ .key = .numpad_divide, .mods = num, .utf8 = "/" }, "\x1b[111;53;47;1;288;1_" },
        .{ .{ .key = .numpad_enter, .mods = num }, "\x1b[13;28;13;1;288;1_" },
        .{ .{ .key = .arrow_up, .mods = num }, "\x1b[38;72;0;1;288;1_" },
        // Shift with Num Lock on types the navigation key, and Windows
        // clears the Shift bit in its record.
        .{ .{ .key = .numpad_8, .mods = .{ .num_lock = true, .shift = true } }, "\x1b[38;72;0;1;32;1_" },
        .{ .{ .key = .numpad_8, .mods = .{ .num_lock = true, .ctrl = true } }, "\x1b[104;72;0;1;40;1_" },

        // A keypad digit key whose text or unshifted codepoint is its
        // digit means Num Lock is on, even if the mods don't say so.
        // macOS never reports Num Lock. Not captured.
        .{ .{ .key = .numpad_8, .utf8 = "8", .unshifted_codepoint = '8' }, "\x1b[104;72;56;1;32;1_" },
        .{ .{ .action = .release, .key = .numpad_8, .unshifted_codepoint = '8' }, "\x1b[104;72;56;0;32;1_" },
        .{ .{ .key = .numpad_8, .mods = .{ .shift = true }, .utf8 = "8", .unshifted_codepoint = '8' }, "\x1b[104;72;56;1;48;1_" },
        .{ .{ .key = .numpad_decimal, .utf8 = ",", .unshifted_codepoint = ',' }, "\x1b[110;83;44;1;32;1_" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, case[0], win32_test_opts);
        try testing.expectEqualStrings(case[1], writer.buffered());
    }
}

test "win32: modifier and lock keys alone" {
    const cases = [_]struct { key.KeyEvent, []const u8 }{
        .{ .{ .key = .shift_left, .mods = .{ .shift = true } }, "\x1b[16;42;0;1;16;1_" },
        .{ .{ .action = .release, .key = .shift_left }, "\x1b[16;42;0;0;0;1_" },
        // A platform that still reports the modifier in its release.
        .{ .{ .action = .release, .key = .shift_left, .mods = .{ .shift = true } }, "\x1b[16;42;0;0;0;1_" },
        .{ .{ .key = .shift_right, .mods = .{ .shift = true, .sides = .{ .shift = .right } } }, "\x1b[16;54;0;1;16;1_" },
        .{ .{ .key = .control_left, .mods = .{ .ctrl = true } }, "\x1b[17;29;0;1;8;1_" },
        .{ .{ .action = .release, .key = .control_left }, "\x1b[17;29;0;0;0;1_" },
        // A platform that doesn't report sides.
        .{ .{ .key = .control_right, .mods = .{ .ctrl = true } }, "\x1b[17;29;0;1;260;1_" },
        .{ .{ .action = .release, .key = .control_right, .mods = .{ .ctrl = true } }, "\x1b[17;29;0;0;256;1_" },
        .{ .{ .key = .alt_left, .mods = .{ .alt = true } }, "\x1b[18;56;0;1;2;1_" },
        .{ .{ .action = .release, .key = .alt_left }, "\x1b[18;56;0;0;0;1_" },
        .{ .{ .key = .alt_right, .mods = .{ .alt = true, .sides = .{ .alt = .right } } }, "\x1b[18;56;0;1;257;1_" },
        .{ .{ .action = .release, .key = .alt_right }, "\x1b[18;56;0;0;256;1_" },
        // Shift pressed and released while Ctrl is held.
        .{ .{ .key = .shift_left, .mods = .{ .ctrl = true, .shift = true } }, "\x1b[16;42;0;1;24;1_" },
        .{ .{ .action = .release, .key = .shift_left, .mods = .{ .ctrl = true } }, "\x1b[16;42;0;0;8;1_" },
        .{ .{ .key = .meta_left, .mods = .{ .super = true } }, "\x1b[91;91;0;1;256;1_" },
        // Not captured, because the release opened the Start menu.
        .{ .{ .action = .release, .key = .meta_left }, "\x1b[91;91;0;0;256;1_" },
        // A lock key's record carries the state it leaves behind.
        .{ .{ .key = .caps_lock, .mods = .{ .caps_lock = true } }, "\x1b[20;58;0;1;128;1_" },
        .{ .{ .key = .caps_lock }, "\x1b[20;58;0;1;0;1_" },
        .{ .{ .key = .num_lock, .mods = .{ .num_lock = true } }, "\x1b[144;69;0;1;288;1_" },
        .{ .{ .key = .num_lock }, "\x1b[144;69;0;1;256;1_" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, case[0], win32_test_opts);
        try testing.expectEqualStrings(case[1], writer.buffered());
    }
}

test "win32: repeat" {
    // Windows reports a held key as more press records, each with a
    // repeat count of 1.
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try encode(&writer, .{
        .action = .repeat,
        .key = .key_b,
        .utf8 = "b",
        .unshifted_codepoint = 'b',
    }, win32_test_opts);
    try testing.expectEqualStrings("\x1b[66;48;98;1;0;1_", writer.buffered());
}

test "win32: other layouts" {
    // Not captured. These follow Windows' rule that a letter or digit
    // takes its virtual key from the layout, and every other key from
    // its position, with the character from the event.
    const cases = [_]struct { key.KeyEvent, []const u8 }{
        // German: Z is where Y is on a US keyboard.
        .{ .{ .key = .key_y, .utf8 = "z", .unshifted_codepoint = 'z' }, "\x1b[90;21;122;1;0;1_" },
        // French: the 1 key types &.
        .{ .{ .key = .digit_1, .utf8 = "&", .unshifted_codepoint = '&' }, "\x1b[49;2;38;1;0;1_" },
        .{ .{ .action = .release, .key = .digit_1, .unshifted_codepoint = '&' }, "\x1b[49;2;38;0;0;1_" },
        // French: A is where Q is on a US keyboard, shifted on release.
        .{ .{ .action = .release, .key = .key_q, .mods = .{ .shift = true }, .unshifted_codepoint = 'a' }, "\x1b[65;16;65;0;16;1_" },
        // Russian: the F key types а. Ctrl uses the virtual key.
        .{ .{ .key = .key_f, .utf8 = "а", .unshifted_codepoint = 0x0430 }, "\x1b[70;33;1072;1;0;1_" },
        .{ .{ .key = .key_f, .mods = .{ .ctrl = true }, .unshifted_codepoint = 0x0430 }, "\x1b[70;33;6;1;8;1_" },
        // German AltGr+Q types @. Windows reports AltGr as right Alt with
        // left Ctrl, both used by the layout.
        .{ .{
            .key = .key_q,
            .mods = .{ .ctrl = true, .alt = true, .sides = .{ .alt = .right } },
            .consumed_mods = .{ .ctrl = true, .alt = true },
            .utf8 = "@",
            .unshifted_codepoint = 'q',
        }, "\x1b[81;16;64;1;9;1_" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, case[0], win32_test_opts);
        try testing.expectEqualStrings(case[1], writer.buffered());
    }
}

test "win32: punctuation on other layouts" {
    // These records weren't captured in a console. They come from
    // Windows 11's own layout tables (MapVirtualKeyEx and ToUnicodeEx).
    // A comment marks each record that is known to be wrong.
    const cases = [_]struct { key.KeyEvent, []const u8 }{
        // German: the "+" key is where "]" is on a US keyboard. Its code
        // comes from the character it types, and its Ctrl character from
        // its position.
        .{ .{ .key = .bracket_right, .utf8 = "+", .unshifted_codepoint = '+' }, "\x1b[187;27;43;1;0;1_" },
        .{ .{ .key = .bracket_right, .mods = .{ .ctrl = true }, .unshifted_codepoint = '+' }, "\x1b[187;27;29;1;8;1_" },
        .{ .{
            .key = .bracket_right,
            .mods = .{ .ctrl = true, .alt = true, .sides = .{ .alt = .right } },
            .consumed_mods = .{ .ctrl = true, .alt = true },
            .utf8 = "~",
            .unshifted_codepoint = '+',
        }, "\x1b[187;27;126;1;9;1_" },
        // German: "-" is on the US slash key, and Ctrl+Shift with it is
        // 0x1F.
        .{ .{ .key = .slash, .utf8 = "-", .unshifted_codepoint = '-' }, "\x1b[189;53;45;1;0;1_" },
        .{ .{ .key = .slash, .mods = .{ .ctrl = true }, .unshifted_codepoint = '-' }, "\x1b[189;53;0;1;8;1_" },
        .{ .{ .key = .slash, .mods = .{ .ctrl = true, .shift = true }, .unshifted_codepoint = '-' }, "\x1b[189;53;31;1;24;1_" },
        // German: "ß" is on the US minus key.
        .{ .{ .key = .minus, .utf8 = "ß", .unshifted_codepoint = 'ß' }, "\x1b[219;12;223;1;0;1_" },
        .{ .{ .key = .minus, .mods = .{ .ctrl = true, .shift = true }, .unshifted_codepoint = 'ß' }, "\x1b[219;12;0;1;24;1_" },
        // German: wrong codes, right control characters. A German
        // keyboard gives "ü" VK_OEM_1 (186) and "#" VK_OEM_2 (191). A UK
        // keyboard gives "#" VK_OEM_7 (222), so the character can't
        // decide.
        .{ .{ .key = .bracket_left, .mods = .{ .ctrl = true }, .unshifted_codepoint = 'ü' }, "\x1b[219;26;27;1;8;1_" },
        .{ .{ .key = .backslash, .mods = .{ .ctrl = true }, .unshifted_codepoint = '#' }, "\x1b[220;43;28;1;8;1_" },
        // German: "z" is where "y" is on a US keyboard. Letters follow
        // the character, for the code and for Ctrl.
        .{ .{ .key = .key_y, .mods = .{ .ctrl = true }, .unshifted_codepoint = 'z' }, "\x1b[90;21;26;1;8;1_" },

        // Swedish: "+" is on the US minus key and "å" on the US "[" key.
        .{ .{ .key = .minus, .utf8 = "+", .unshifted_codepoint = '+' }, "\x1b[187;12;43;1;0;1_" },
        .{ .{ .key = .minus, .mods = .{ .ctrl = true, .shift = true }, .unshifted_codepoint = '+' }, "\x1b[187;12;0;1;24;1_" },
        .{ .{ .key = .bracket_left, .utf8 = "å", .unshifted_codepoint = 'å' }, "\x1b[221;26;229;1;0;1_" },
        .{ .{ .key = .bracket_left, .mods = .{ .ctrl = true }, .unshifted_codepoint = 'å' }, "\x1b[221;26;27;1;8;1_" },
        // Swedish: wrong character. Swedish gives 0x1F for Ctrl with "-"
        // and nothing with Ctrl+Shift, the reverse of US and German.
        .{ .{ .key = .slash, .mods = .{ .ctrl = true }, .unshifted_codepoint = '-' }, "\x1b[189;53;0;1;8;1_" },

        // Spanish: "'" is on the US minus key. Its code is wrong, as
        // Spanish gives it VK_OEM_4 (219), but Ctrl+Shift with it is
        // rightly nothing.
        .{ .{ .key = .minus, .mods = .{ .ctrl = true, .shift = true }, .unshifted_codepoint = '\'' }, "\x1b[189;12;0;1;24;1_" },
        // Spanish: "ñ" is on the US semicolon key.
        .{ .{ .key = .semicolon, .utf8 = "ñ", .unshifted_codepoint = 'ñ' }, "\x1b[192;39;241;1;0;1_" },
        // French (Standard, AZERTY): "." is on the US M key.
        .{ .{ .key = .key_m, .utf8 = ".", .unshifted_codepoint = '.' }, "\x1b[190;50;46;1;0;1_" },
        // Russian: "." is on the US slash key, which keeps VK_OEM_2.
        .{ .{ .key = .slash, .utf8 = ".", .unshifted_codepoint = '.' }, "\x1b[191;53;46;1;0;1_" },
        // Dvorak: "-" is on the US quote key.
        .{ .{ .key = .quote, .utf8 = "-", .unshifted_codepoint = '-' }, "\x1b[189;40;45;1;0;1_" },
        .{ .{ .key = .quote, .mods = .{ .ctrl = true, .shift = true }, .unshifted_codepoint = '-' }, "\x1b[189;40;31;1;24;1_" },
        // Czech: the 1 key types "+" and keeps its digit's code.
        .{ .{ .key = .digit_1, .utf8 = "+", .unshifted_codepoint = '+' }, "\x1b[49;2;43;1;0;1_" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, case[0], win32_test_opts);
        try testing.expectEqualStrings(case[1], writer.buffered());
    }
}

test "win32: Windows key data" {
    // Keys that carry the values Windows reported for them, which the
    // record uses unchanged. The layout records come from Windows 11's
    // layout tables, read with MapVirtualKeyEx and ToUnicodeEx. The
    // Japanese ones are for the 106/109-key keyboard and come from
    // kbd106.dll's tables. The keypad and Break records at the end repeat
    // ones from the tests above.
    const ctrl: key.Mods = .{ .ctrl = true };
    const ctrl_shift: key.Mods = .{ .ctrl = true, .shift = true };
    const cases = [_]struct { key.KeyEvent, []const u8 }{
        // German "ü", where US has "[". Without the key data its code is
        // VK_OEM_4 (219).
        .{ .{ .key = .bracket_left, .utf8 = "ü", .unshifted_codepoint = 'ü', .win32 = .{ .virtual_key = 0xBA, .scan_code = 0x1A, .has_unicode_char = true, .unicode_char = 'ü' } }, "\x1b[186;26;252;1;0;1_" },
        .{ .{ .key = .bracket_left, .mods = ctrl, .unshifted_codepoint = 'ü', .win32 = .{ .virtual_key = 0xBA, .scan_code = 0x1A, .has_unicode_char = true, .unicode_char = 0x1B } }, "\x1b[186;26;27;1;8;1_" },
        // German "#", where US has "\". Without the key data its code is
        // VK_OEM_5 (220).
        .{ .{ .key = .backslash, .utf8 = "#", .unshifted_codepoint = '#', .win32 = .{ .virtual_key = 0xBF, .scan_code = 0x2B, .has_unicode_char = true, .unicode_char = '#' } }, "\x1b[191;43;35;1;0;1_" },
        .{ .{ .key = .backslash, .mods = ctrl, .unshifted_codepoint = '#', .win32 = .{ .virtual_key = 0xBF, .scan_code = 0x2B, .has_unicode_char = true, .unicode_char = 0x1C } }, "\x1b[191;43;28;1;8;1_" },
        // German Ctrl with "<" gives nothing. Without the key data it is
        // 0x1C.
        .{ .{ .key = .intl_backslash, .mods = ctrl, .unshifted_codepoint = '<', .win32 = .{ .virtual_key = 0xE2, .scan_code = 0x56, .has_unicode_char = true } }, "\x1b[226;86;0;1;8;1_" },
        // Spanish "'", where US has "-". Without the key data its code is
        // VK_OEM_MINUS (189).
        .{ .{ .key = .minus, .utf8 = "'", .unshifted_codepoint = '\'', .win32 = .{ .virtual_key = 0xDB, .scan_code = 0x0C, .has_unicode_char = true, .unicode_char = '\'' } }, "\x1b[219;12;39;1;0;1_" },
        .{ .{ .key = .minus, .mods = ctrl_shift, .unshifted_codepoint = '\'', .win32 = .{ .virtual_key = 0xDB, .scan_code = 0x0C, .has_unicode_char = true } }, "\x1b[219;12;0;1;24;1_" },
        // Swedish Ctrl with "-" gives 0x1F and Ctrl+Shift gives nothing,
        // the reverse of US. Without the key data both follow US.
        .{ .{ .key = .slash, .mods = ctrl, .unshifted_codepoint = '-', .win32 = .{ .virtual_key = 0xBD, .scan_code = 0x35, .has_unicode_char = true, .unicode_char = 0x1F } }, "\x1b[189;53;31;1;8;1_" },
        .{ .{ .key = .slash, .mods = ctrl_shift, .unshifted_codepoint = '-', .win32 = .{ .virtual_key = 0xBD, .scan_code = 0x35, .has_unicode_char = true } }, "\x1b[189;53;0;1;24;1_" },
        // Japanese "@", where US has "[". Its code is VK_OEM_3 and Ctrl
        // with it gives nothing. Without the key data they are VK_OEM_4
        // (219) and ESC.
        .{ .{ .key = .bracket_left, .utf8 = "@", .unshifted_codepoint = '@', .win32 = .{ .virtual_key = 0xC0, .scan_code = 0x1A, .has_unicode_char = true, .unicode_char = '@' } }, "\x1b[192;26;64;1;0;1_" },
        .{ .{ .key = .bracket_left, .mods = ctrl, .unshifted_codepoint = '@', .win32 = .{ .virtual_key = 0xC0, .scan_code = 0x1A, .has_unicode_char = true } }, "\x1b[192;26;0;1;8;1_" },
        // Japanese "[", where US has "]". Ctrl with it gives ESC. Without
        // the key data it gives 0x1D.
        .{ .{ .key = .bracket_right, .mods = ctrl, .unshifted_codepoint = '[', .win32 = .{ .virtual_key = 0xDB, .scan_code = 0x1B, .has_unicode_char = true, .unicode_char = 0x1B } }, "\x1b[219;27;27;1;8;1_" },
        // Japanese ":", where US has "'", and the Ro key, which has no US
        // counterpart.
        .{ .{ .key = .quote, .utf8 = ":", .unshifted_codepoint = ':', .win32 = .{ .virtual_key = 0xBA, .scan_code = 0x28, .has_unicode_char = true, .unicode_char = ':' } }, "\x1b[186;40;58;1;0;1_" },
        .{ .{ .key = .intl_ro, .utf8 = "\\", .unshifted_codepoint = '\\', .win32 = .{ .virtual_key = 0xE2, .scan_code = 0x73, .has_unicode_char = true, .unicode_char = '\\' } }, "\x1b[226;115;92;1;0;1_" },

        // Only a virtual key code. The encoder works out the scan code and
        // the character, and uses the given code for Ctrl's character.
        // Without it, the German Z key with no unshifted codepoint would
        // be VK_Y with 0x19.
        .{ .{ .key = .bracket_left, .utf8 = "ü", .unshifted_codepoint = 'ü', .win32 = .{ .virtual_key = 0xBA } }, "\x1b[186;26;252;1;0;1_" },
        .{ .{ .key = .key_y, .mods = ctrl, .win32 = .{ .virtual_key = 0x5A } }, "\x1b[90;21;26;1;8;1_" },
        // Only a scan code. A French keyboard's A key, named from its
        // virtual key code, is where US has Q.
        .{ .{ .key = .key_a, .utf8 = "a", .unshifted_codepoint = 'a', .win32 = .{ .scan_code = 0x10 } }, "\x1b[65;16;97;1;0;1_" },
        // Only a character, the Swedish Ctrl with "-".
        .{ .{ .key = .slash, .mods = ctrl, .unshifted_codepoint = '-', .win32 = .{ .has_unicode_char = true, .unicode_char = 0x1F } }, "\x1b[189;53;31;1;8;1_" },
        // The extended flag without a scan code is ignored.
        .{ .{ .key = .key_a, .utf8 = "a", .unshifted_codepoint = 'a', .win32 = .{ .extended = true } }, "\x1b[65;30;97;1;0;1_" },
        // A code above 0xFF can't be from Windows, so the encoder works
        // it out.
        .{ .{ .key = .key_a, .utf8 = "a", .unshifted_codepoint = 'a', .win32 = .{ .virtual_key = 0x141, .scan_code = 0x11E } }, "\x1b[65;30;97;1;0;1_" },

        // German Y is where US has Z. A program that names keys from
        // virtual key codes calls it the Y key, whose US scan code is
        // 0x15. With the real scan code the record is right.
        .{ .{ .key = .key_y, .utf8 = "y", .unshifted_codepoint = 'y', .win32 = .{ .scan_code = 0x2C } }, "\x1b[89;44;121;1;0;1_" },
        .{ .{ .key = .key_z, .utf8 = "y", .unshifted_codepoint = 'y' }, "\x1b[89;44;121;1;0;1_" },

        // A release with no character gets the one the encoder works out,
        // here from the unshifted codepoint.
        .{ .{ .action = .release, .key = .bracket_left, .unshifted_codepoint = 'ü', .win32 = .{ .virtual_key = 0xBA, .scan_code = 0x1A } }, "\x1b[186;26;252;0;0;1_" },

        // A key the encoder has no code for gets a record with one, and
        // its text goes in it.
        .{ .{ .utf8 = "a", .win32 = .{ .virtual_key = 0x41, .scan_code = 0x1E, .has_unicode_char = true, .unicode_char = 'a' } }, "\x1b[65;30;97;1;0;1_" },
        .{ .{ .action = .release, .win32 = .{ .virtual_key = 0x41, .scan_code = 0x1E, .has_unicode_char = true, .unicode_char = 'a' } }, "\x1b[65;30;97;0;0;1_" },
        // Text from an input method is written as plain text.
        .{ .{ .key = .key_a, .utf8 = "あ", .unshifted_codepoint = 'a', .win32 = .{ .virtual_key = 0xE5, .scan_code = 0x1E } }, "あ" },

        // A character outside the Basic Multilingual Plane comes from the
        // text, as two records. A lone surrogate is written as it is.
        .{ .{ .key = .key_a, .utf8 = "😀", .unshifted_codepoint = 'a', .win32 = .{ .virtual_key = 0x41, .scan_code = 0x1E, .has_unicode_char = true, .unicode_char = 0xD83D } }, "\x1b[65;30;55357;1;0;1_\x1b[65;30;56832;1;0;1_" },
        .{ .{ .key = .key_a, .unshifted_codepoint = 'a', .win32 = .{ .virtual_key = 0x41, .scan_code = 0x1E, .has_unicode_char = true, .unicode_char = 0xDE00 } }, "\x1b[65;30;56832;1;0;1_" },

        // The keypad and Break, with the values Windows reports for them.
        // The encoder keeps the given codes, and still clears the Shift
        // bit for a keypad key that Shift made a navigation key.
        .{ .{ .key = .numpad_8, .win32 = .{ .virtual_key = 0x26, .scan_code = 0x48, .has_unicode_char = true } }, "\x1b[38;72;0;1;0;1_" },
        .{ .{ .key = .numpad_8, .mods = .{ .num_lock = true, .shift = true }, .win32 = .{ .virtual_key = 0x26, .scan_code = 0x48, .has_unicode_char = true } }, "\x1b[38;72;0;1;32;1_" },
        .{ .{ .key = .numpad_8, .mods = .{ .num_lock = true }, .utf8 = "8", .win32 = .{ .virtual_key = 0x68, .scan_code = 0x48, .has_unicode_char = true, .unicode_char = '8' } }, "\x1b[104;72;56;1;32;1_" },
        .{ .{ .key = .numpad_8, .mods = .{ .num_lock = true, .ctrl = true }, .win32 = .{ .virtual_key = 0x68, .scan_code = 0x48, .has_unicode_char = true } }, "\x1b[104;72;0;1;40;1_" },
        .{ .{ .key = .numpad_up, .win32 = .{ .virtual_key = 0x26 } }, "\x1b[38;72;0;1;0;1_" },
        .{ .{ .key = .numpad_8, .win32 = .{ .virtual_key = 0x26 } }, "\x1b[38;72;0;1;0;1_" },
        .{ .{ .key = .pause, .mods = ctrl, .win32 = .{ .virtual_key = 0x03, .scan_code = 0x46, .extended = true, .has_unicode_char = true, .unicode_char = 0x03 } }, "\x1b[3;70;3;1;264;1_" },
        .{ .{ .key = .pause, .mods = .{ .ctrl = true, .alt = true }, .win32 = .{ .virtual_key = 0x03, .scan_code = 0x46, .extended = true, .has_unicode_char = true } }, "\x1b[3;70;0;1;266;1_" },
        .{ .{ .key = .pause, .mods = ctrl, .win32 = .{ .virtual_key = 0x03 } }, "\x1b[3;70;3;1;264;1_" },
        // The enhanced bit comes from the extended flag.
        .{ .{ .key = .numpad_enter, .win32 = .{ .virtual_key = 0x0D, .scan_code = 0x1C, .extended = true, .has_unicode_char = true, .unicode_char = '\r' } }, "\x1b[13;28;13;1;256;1_" },
        .{ .{ .key = .control_right, .mods = .{ .ctrl = true, .sides = .{ .ctrl = .right } }, .win32 = .{ .virtual_key = 0x11, .scan_code = 0x1D, .extended = true, .has_unicode_char = true } }, "\x1b[17;29;0;1;260;1_" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, case[0], win32_test_opts);
        try testing.expectEqualStrings(case[1], writer.buffered());
    }
}

test "win32: text that no single key typed" {
    const cases = [_]struct { key.KeyEvent, []const u8 }{
        // Input method text arrives without a key and is written as
        // plain text.
        .{ .{ .utf8 = "日本語" }, "日本語" },
        .{ .{ .key = .enter, .utf8 = "あ" }, "あ" },
        .{ .{ .key = .key_e, .utf8 = "e\u{301}", .unshifted_codepoint = 'e' }, "e\u{301}" },
        // Nothing while composing, and nothing for a key with no code.
        .{ .{ .key = .key_a, .composing = true, .utf8 = "a", .unshifted_codepoint = 'a' }, "" },
        .{ .{ .key = .shift_left, .composing = true, .mods = .{ .shift = true } }, "" },
        .{ .{}, "" },
        .{ .{ .action = .release, .utf8 = "日" }, "" },
        // A key with no virtual key code writes its text, even a
        // control character.
        .{ .{ .utf8 = "\r" }, "\r" },
        .{ .{ .key = .@"fn" }, "" },
        // One key that types a character outside the Basic Multilingual
        // Plane writes two press records, one per surrogate, as
        // Windows Terminal does. The release carries no character.
        .{ .{ .key = .key_a, .utf8 = "😀", .unshifted_codepoint = 0x1F600 }, "\x1b[65;30;55357;1;0;1_\x1b[65;30;56832;1;0;1_" },
        .{ .{ .action = .release, .key = .key_a, .unshifted_codepoint = 0x1F600 }, "\x1b[65;30;0;0;0;1_" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, case[0], win32_test_opts);
        try testing.expectEqualStrings(case[1], writer.buffered());
    }
}

test "win32: macOS Option" {
    // A macOS Option key that types text is reported as AltGr, which is
    // right Alt with left Ctrl. On other platforms Alt is always Alt.
    // Not captured.
    const mac = comptime builtin.target.os.tag.isDarwin();
    const option_a: key.KeyEvent = .{
        .key = .key_a,
        .mods = .{ .alt = true },
        .consumed_mods = .{ .alt = true },
        .utf8 = "å",
        .unshifted_codepoint = 'a',
    };
    const cases = [_]struct { key.KeyEvent, OptionAsAlt, []const u8 }{
        .{ option_a, .false, if (mac) "\x1b[65;30;229;1;9;1_" else "\x1b[65;30;229;1;2;1_" },
        .{ option_a, .right, if (mac) "\x1b[65;30;229;1;9;1_" else "\x1b[65;30;229;1;2;1_" },
        .{ .{ .action = .release, .key = .key_a, .mods = .{ .alt = true }, .unshifted_codepoint = 'a' }, .false, if (mac) "\x1b[65;30;0;0;9;1_" else "\x1b[65;30;0;0;2;1_" },
        .{ .{ .key = .key_a, .mods = .{ .alt = true }, .utf8 = "a", .unshifted_codepoint = 'a' }, .true, "\x1b[65;30;97;1;2;1_" },
        .{ .{ .key = .key_a, .mods = .{ .alt = true }, .utf8 = "a", .unshifted_codepoint = 'a' }, .left, "\x1b[65;30;97;1;2;1_" },
        // The Option keys themselves.
        .{ .{ .key = .alt_left, .mods = .{ .alt = true } }, .false, if (mac) "\x1b[18;56;0;1;9;1_" else "\x1b[18;56;0;1;2;1_" },
        .{ .{ .action = .release, .key = .alt_left }, .false, "\x1b[18;56;0;0;0;1_" },
        .{ .{ .action = .release, .key = .alt_left, .mods = .{ .ctrl = true } }, .false, "\x1b[18;56;0;0;8;1_" },
        .{ .{ .key = .alt_right, .mods = .{ .alt = true, .sides = .{ .alt = .right } } }, .left, if (mac) "\x1b[18;56;0;1;265;1_" else "\x1b[18;56;0;1;257;1_" },
        .{ .{ .key = .alt_left, .mods = .{ .alt = true } }, .left, "\x1b[18;56;0;1;2;1_" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, case[0], .{ .win32_input = true, .macos_option_as_alt = case[1] });
        try testing.expectEqualStrings(case[2], writer.buffered());
    }
}

test "win32: kitty flags take precedence" {
    // With any Kitty flag set, the option changes nothing, as in Windows
    // Terminal, which ignores win32-input-mode while a program uses the
    // Kitty keyboard protocol.
    const flags: KittyFlags = .{ .disambiguate = true, .report_events = true };
    var buf: [128]u8 = undefined;
    var win32_buf: [128]u8 = undefined;
    for (std.enums.values(key.Key)) |k| {
        for ([_]key.Action{ .press, .repeat, .release }) |action| {
            for ([_]key.Mods{ .{}, .{ .ctrl = true }, .{ .shift = true, .alt = true } }) |mods| {
                const event: key.KeyEvent = .{
                    .action = action,
                    .key = k,
                    .mods = mods,
                    .unshifted_codepoint = k.codepoint() orelse 0,
                };
                var writer: std.Io.Writer = .fixed(&buf);
                try encode(&writer, event, .{ .kitty_flags = flags });
                var win32_writer: std.Io.Writer = .fixed(&win32_buf);
                try encode(&win32_writer, event, .{ .kitty_flags = flags, .win32_input = true });
                try testing.expectEqualStrings(writer.buffered(), win32_writer.buffered());
            }
        }
    }
}
