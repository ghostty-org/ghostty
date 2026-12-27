//! Global shortcuts backed by the xx-hotkey-v1 Wayland protocol.
const Hotkeys = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const wayland = @import("wayland");
const xx = wayland.client.xx;

const Config = @import("../../../../config.zig").Config;
const input = @import("../../../../input.zig");
const Binding = input.Binding;
const key = @import("../../key.zig");
const GlobalShortcuts = @import("../../class/global_shortcuts.zig").GlobalShortcuts;

const log = std.log.scoped(.winproto_wayland_hotkeys);

alloc: Allocator,
entries: std.ArrayList(Entry) = .empty,

const Entry = struct {
    /// Null once the binding was denied or revoked.
    hotkey: ?*xx.HotkeyV1,
    trigger: Binding.Trigger,
    action: Binding.Action,
    shortcuts: *GlobalShortcuts,

    fn deinit(self: *Entry) void {
        if (self.hotkey) |hotkey| hotkey.destroy();
    }

    fn bind(self: *Entry, manager: *xx.HotkeyManagerV1) !void {
        // Not every trigger can be described to the compositor. We must
        // check before creating the hotkey: committing one without a
        // trigger is a protocol error.
        const trigger: union(enum) { keysym: u32, button: u32 } = switch (self.trigger.key) {
            .mouse => |button| .{
                .button = buttonCode(button) orelse return error.UnsupportedTrigger,
            },
            else => .{
                .keysym = key.keysymFromTrigger(self.trigger) orelse
                    return error.UnsupportedTrigger,
            },
        };
        const mods: xx.HotkeyManagerV1.Modifiers = .{
            .shift = self.trigger.mods.shift,
            .ctrl = self.trigger.mods.ctrl,
            .alt = self.trigger.mods.alt,
            .super = self.trigger.mods.super,
        };

        var desc_buf: [256]u8 = undefined;
        const desc = std.mem.printSentinel(&desc_buf, "{f}", .{self.action}, 0) catch "";

        const hotkey = try manager.createHotkey();
        errdefer hotkey.destroy();
        hotkey.setListener(*Entry, hotkeyListener, self);
        hotkey.setDescription(desc.ptr);
        switch (trigger) {
            .keysym => |v| hotkey.setKeyTrigger(v, mods),
            .button => |v| hotkey.setButtonTrigger(v, mods),
        }

        // The compositor answers with either `bound` or `denied`.
        hotkey.commit();
        self.hotkey = hotkey;
    }

    fn fail(self: *Entry, message: [*:0]const u8, revoked: bool) void {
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
    manager: *xx.HotkeyManagerV1,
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

        self.entries.append(self.alloc, .{
            .hotkey = null,
            .trigger = entry.key_ptr.*,
            .action = actions[0],
            .shortcuts = shortcuts,
        }) catch {};
    }

    for (self.entries.items) |*entry| {
        entry.bind(manager) catch |err| {
            log.warn("failed to request hotkey trigger={f} err={}", .{
                entry.trigger,
                err,
            });
        };
    }
}

/// Returns the button code of a mouse button as used by wl_pointer.button,
/// which is a Linux input event code (see linux/input-event-codes.h).
fn buttonCode(button: input.MouseButton) ?u32 {
    return switch (button) {
        .left => 0x110, // BTN_LEFT
        .right => 0x111, // BTN_RIGHT
        .middle => 0x112, // BTN_MIDDLE

        // Additional buttons are numbered by GTK from 8 onwards, in
        // the order of their button code and starting with BTN_SIDE.
        .eight => 0x113, // BTN_SIDE
        .nine => 0x114, // BTN_EXTRA
        .ten => 0x115, // BTN_FORWARD
        .eleven => 0x116, // BTN_BACK

        // These are historically the scroll wheel and have no button code.
        .unknown, .four, .five, .six, .seven => null,
    };
}

fn hotkeyListener(
    _: *xx.HotkeyV1,
    event: xx.HotkeyV1.Event,
    entry: *Entry,
) void {
    switch (event) {
        .bound => log.debug("hotkey bound action={f}", .{entry.action}),

        .denied => |v| {
            log.warn("hotkey denied action={f} reason={} message={s}", .{
                entry.action,
                v.reason,
                v.message,
            });
            entry.fail(v.message, false);
        },

        .revoked => |v| {
            log.warn("hotkey revoked action={f} message={s}", .{
                entry.action,
                v.message,
            });
            entry.fail(v.message, true);
        },

        .triggered => entry.shortcuts.emitTrigger(&entry.action),
        .released => {},
    }
}
