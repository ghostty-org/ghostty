//! Global shortcuts backed by the xx-hotkey-v1 Wayland protocol, or by its
//! predecessor vicinae-hotkey-v1 on compositors that only implement that one.
const Hotkeys = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const gdk = @import("gdk");
const wayland = @import("wayland");
const vicinae = wayland.client.vicinae;
const xx = wayland.client.xx;

const Config = @import("../../../../config.zig").Config;
const input = @import("../../../../input.zig");
const Binding = input.Binding;
const i18n = @import("../../../../os/main.zig").i18n;
const key = @import("../../key.zig");
const GlobalShortcuts = @import("../../class/global_shortcuts.zig").GlobalShortcuts;

const log = std.log.scoped(.winproto_wayland_hotkeys);

alloc: Allocator,
entries: std.ArrayList(Entry) = .empty,

/// The compositor interface that hotkeys are requested through.
pub const Manager = union(enum) {
    xx: *xx.HotkeyManagerV1,

    /// Only meant to be used when the compositor doesn't implement
    /// xx-hotkey-v1, which is the case for Hyprland 0.56.
    vicinae: *vicinae.HotkeyManagerV1,
};

const Entry = struct {
    /// Null once the binding was denied or revoked.
    hotkey: ?Hotkey,
    trigger: Binding.Trigger,
    keysym: u32,
    action: Binding.Action,
    shortcuts: *GlobalShortcuts,

    const Hotkey = union(enum) {
        xx: *xx.HotkeyV1,
        vicinae: *vicinae.HotkeyV1,

        fn destroy(self: Hotkey) void {
            switch (self) {
                inline else => |v| v.destroy(),
            }
        }
    };

    fn deinit(self: *Entry) void {
        if (self.hotkey) |hotkey| hotkey.destroy();
    }

    fn bind(
        self: *Entry,
        manager: Manager,
        app_id: [:0]const u8,
    ) !void {
        var desc_buf: [256]u8 = undefined;
        const desc = std.mem.printSentinel(&desc_buf, "{f}", .{self.action}, 0) catch "";

        // In both protocols the compositor answers with
        // either `bound` or `denied`.
        switch (manager) {
            .xx => |v| {
                const hotkey = try v.createHotkey();
                hotkey.setListener(*Entry, xxListener, self);
                hotkey.setDescription(desc.ptr);
                hotkey.setKeyTrigger(self.keysym, protocolMods(
                    xx.HotkeyManagerV1.Modifiers,
                    self.trigger.mods,
                ));
                hotkey.commit();
                self.hotkey = .{ .xx = hotkey };
            },

            .vicinae => |v| {
                const hotkey = try v.bind(
                    self.keysym,
                    protocolMods(
                        vicinae.HotkeyManagerV1.Modifiers,
                        self.trigger.mods,
                    ),
                    null,
                    app_id.ptr,
                    desc.ptr,
                );
                hotkey.setListener(*Entry, vicinaeListener, self);
                self.hotkey = .{ .vicinae = hotkey };
            },
        }
    }

    fn fail(self: *Entry, message: [*:0]const u8, revoked: bool) void {
        log.warn("hotkey {s} action={f} message={s}", .{
            if (revoked) "revoked" else "denied",
            self.action,
            message,
        });

        self.hotkey.?.destroy();
        self.hotkey = null;

        self.shortcuts.emitBindFailed(&.{
            .trigger = self.trigger,
            .action = self.action,
            .message = message,
            .revoked = revoked,
        });
    }
};

pub fn init(alloc: Allocator) Hotkeys {
    return .{ .alloc = alloc };
}

/// Must leave the entries in a valid empty state: clear may still be
/// called after deinit during application teardown.
pub fn deinit(self: *Hotkeys) void {
    for (self.entries.items) |*entry| entry.deinit();
    self.entries.clearAndFree(self.alloc);
}

pub fn clear(self: *Hotkeys) void {
    for (self.entries.items) |*entry| entry.deinit();
    self.entries.clearRetainingCapacity();
}

pub fn bind(
    self: *Hotkeys,
    manager: Manager,
    app_id: [:0]const u8,
    shortcuts: *GlobalShortcuts,
    config: *const Config,
) void {
    self.clear();

    var it = config.keybind.set.bindings.iterator();
    while (it.next()) |entry| {
        const leaf: Binding.Set.GenericLeaf = switch (entry.value_ptr.*) {
            .leader => continue,
            inline .leaf, .leaf_chained => |leaf| leaf.generic(),
        };
        if (!leaf.flags.global) continue;
        // Catch all global keybinds don't really make sense
        if (entry.key_ptr.key == .catch_all) continue;

        // Only single-action global keybinds are supported, as in the
        // portal implementation.
        const actions = leaf.actionsSlice();
        if (actions.len != 1) continue;

        // Not every key has a keysym, and requesting a hotkey
        // without one is a protocol error.
        const keysym = keysymFromTrigger(entry.key_ptr.*) orelse {
            log.warn("no keysym for hotkey trigger={f}", .{entry.key_ptr.*});
            shortcuts.emitBindFailed(&.{
                .trigger = entry.key_ptr.*,
                .action = actions[0],
                .message = i18n._("This key cannot be used as a global keybind."),
                .revoked = false,
            });
            continue;
        };

        self.entries.append(self.alloc, .{
            .hotkey = null,
            .trigger = entry.key_ptr.*,
            .keysym = keysym,
            .action = actions[0],
            .shortcuts = shortcuts,
        }) catch {};
    }

    for (self.entries.items) |*entry| {
        entry.bind(manager, app_id) catch |err| {
            log.warn("failed to request hotkey trigger={f} err={}", .{
                entry.trigger,
                err,
            });
        };
    }
}

/// Returns the keysym to request for the trigger, if it has one.
///
/// The compositor matches a hotkey against the keysym that a key produces
/// at its first shift level. On the numeric keypad, that level holds the
/// navigation keysyms and Num Lock selects the digits on the second one. A
/// digit keysym would therefore bind successfully and then never fire, so
/// we request the first level keysym of the same key instead.
fn keysymFromTrigger(trigger: Binding.Trigger) ?u32 {
    const keysym = key.keysymFromTrigger(trigger) orelse return null;
    return switch (keysym) {
        gdk.KEY_KP_0 => gdk.KEY_KP_Insert,
        gdk.KEY_KP_1 => gdk.KEY_KP_End,
        gdk.KEY_KP_2 => gdk.KEY_KP_Down,
        gdk.KEY_KP_3 => gdk.KEY_KP_Page_Down,
        gdk.KEY_KP_4 => gdk.KEY_KP_Left,
        gdk.KEY_KP_5 => gdk.KEY_KP_Begin,
        gdk.KEY_KP_6 => gdk.KEY_KP_Right,
        gdk.KEY_KP_7 => gdk.KEY_KP_Home,
        gdk.KEY_KP_8 => gdk.KEY_KP_Up,
        gdk.KEY_KP_9 => gdk.KEY_KP_Page_Up,
        gdk.KEY_KP_Decimal => gdk.KEY_KP_Delete,
        else => keysym,
    };
}

fn protocolMods(comptime T: type, mods: input.Mods) T {
    return .{
        .shift = mods.shift,
        .ctrl = mods.ctrl,
        .alt = mods.alt,
        .super = mods.super,
    };
}

fn xxListener(
    _: *xx.HotkeyV1,
    event: xx.HotkeyV1.Event,
    entry: *Entry,
) void {
    switch (event) {
        .bound => log.debug("hotkey bound action={f}", .{entry.action}),
        .denied => |v| entry.fail(v.message, false),
        .revoked => |v| entry.fail(v.message, true),
        .triggered => entry.shortcuts.emitTrigger(&entry.action),
        .released => {},
    }
}

fn vicinaeListener(
    _: *vicinae.HotkeyV1,
    event: vicinae.HotkeyV1.Event,
    entry: *Entry,
) void {
    switch (event) {
        .bound => log.debug("hotkey bound action={f}", .{entry.action}),
        .denied => |v| entry.fail(v.message, false),
        .revoked => |v| entry.fail(v.message, true),
        .pressed => entry.shortcuts.emitTrigger(&entry.action),
        .released => {},
    }
}

test "keysymFromTrigger" {
    const testing = std.testing;

    try testing.expectEqual(@as(?u32, gdk.KEY_F5), keysymFromTrigger(.{
        .key = .{ .physical = .f5 },
    }));
    try testing.expectEqual(@as(?u32, 'g'), keysymFromTrigger(.{
        .key = .{ .unicode = 'g' },
    }));

    // Numeric keypad digits are requested by their first level keysym.
    try testing.expectEqual(@as(?u32, gdk.KEY_KP_Insert), keysymFromTrigger(.{
        .key = .{ .physical = .numpad_0 },
    }));
    try testing.expectEqual(@as(?u32, gdk.KEY_KP_Page_Up), keysymFromTrigger(.{
        .key = .{ .physical = .numpad_9 },
    }));
    try testing.expectEqual(@as(?u32, gdk.KEY_KP_Delete), keysymFromTrigger(.{
        .key = .{ .physical = .numpad_decimal },
    }));
    try testing.expectEqual(@as(?u32, gdk.KEY_KP_Enter), keysymFromTrigger(.{
        .key = .{ .physical = .numpad_enter },
    }));

    // Keys without a keysym can't be requested.
    try testing.expectEqual(@as(?u32, null), keysymFromTrigger(.{
        .key = .{ .physical = .context_menu },
    }));
}
