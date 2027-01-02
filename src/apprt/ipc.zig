//! Inter-process Communication to a running Ghostty instance from a separate
//! process.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const lib = @import("../lib/main.zig");

pub const Errors = error{
    /// The IPC failed. If a function returns this error, it's expected that
    /// an a more specific error message will have been written to stderr (or
    /// otherwise shown to the user in an appropriate way).
    IPCFailed,
};

pub const Target = union(Key) {
    /// Open up a new window in a custom instance of Ghostty.
    class: [:0]const u8,

    /// Detect which instance to open a new window in.
    detect,

    // Sync with: ghostty_ipc_target_tag_e
    pub const Key = enum(c_int) {
        class,
        detect,

        test "ghostty.h Target.Key" {
            try lib.checkGhosttyHEnum(Key, "GHOSTTY_IPC_TARGET_");
        }
    };

    // Sync with: ghostty_ipc_target_u
    pub const CValue = extern union {
        class: [*:0]const u8,
        detect: void,
    };

    // Sync with: ghostty_ipc_target_s
    pub const C = extern struct {
        key: Key,
        value: CValue,
    };

    /// Convert to ghostty_ipc_target_s.
    pub fn cval(self: Target) C {
        return .{
            .key = @as(Key, self),
            .value = switch (self) {
                .class => |class| .{ .class = class.ptr },
                .detect => .{ .detect = {} },
            },
        };
    }
};

pub const Action = union(enum) {
    // A GUIDE TO ADDING NEW ACTIONS:
    //
    // 1. Add the action to the `Key` enum. The order of the enum matters
    //    because it maps directly to the libghostty C enum. For ABI
    //    compatibility, new actions should be added to the end of the enum.
    //
    // 2. Add the action and optional value to the Action union.
    //
    // 3. If the value type is not void, ensure the value is C ABI
    //    compatible (extern). If it is not, add a `C` decl to the value
    //    and a `cval` function to convert to the C ABI compatible value.
    //
    // 4. Update `include/ghostty.h`: add the new key, value, and union
    //    entry. If the value type is void then only the key needs to be
    //    added. Ensure the order matches exactly with the Zig code.

    /// Create a new window.
    new_window: NewWindow,

    /// Create a new tab.
    new_tab: NewTab,

    /// Toggle the quick terminal.
    toggle_quick_terminal: void,

    /// Create a new split.
    new_split: NewSplit,

    pub const NewWindow = struct {
        /// A list of configuration entries that will override the configuration
        /// of the first surface of the new window. If this is `null` there
        /// are no overrides. Note that not all configuration entries may be
        /// overridden.
        ///
        /// It is an error for this to be non-`null`, but zero length.
        arguments: ?[][:0]const u8,

        pub const C = extern struct {
            /// A list of configuration entries that will override the
            /// configuration of the first surface of the new tab. If this is
            /// `null` there are no overrides. Note that not all configuration
            /// entries may be overridden.
            ///
            /// It is an error for this to be non-`null`, but zero length.
            arguments: ?[*]?[*:0]const u8,

            pub fn deinit(self: *NewWindow.C, alloc: Allocator) void {
                if (self.arguments) |arguments| alloc.free(arguments);
            }
        };

        pub fn cval(self: *NewWindow, alloc: Allocator) Allocator.Error!NewWindow.C {
            var result: NewWindow.C = undefined;

            if (self.arguments) |arguments| {
                result.arguments = try alloc.alloc([*:0]const u8, arguments.len + 1);

                for (arguments, 0..) |argument, i|
                    result.arguments[i] = argument.ptr;

                // add null terminator
                result.arguments[arguments.len] = null;
            } else {
                result.arguments = null;
            }

            return result;
        }
    };

    pub const NewTab = struct {
        /// The unique ID of a surface. If the ID is zero the currently focused
        /// surface is assumed. This will be used to identify the window to add
        /// the tab to.
        surface_id: u64,

        /// A list of configuration entries that will override the configuration
        /// of the first surface of the new tab. If this is `null` there
        /// are no overrides. Note that not all configuration entries may be
        /// overridden.
        ///
        /// It is an error for this to be non-`null`, but zero length.
        arguments: ?[][:0]const u8,

        pub const C = extern struct {
            /// The unique ID of a surface. If the ID is zero the currently
            /// focused surface is assumed. This will be used to identify the
            /// window to add the tab to.
            surface_id: u64,
            /// A list of configuration entries that will override the
            /// configuration of the first surface of the new tab. If this is
            /// `null` there are no overrides. Note that not all configuration
            /// entries may be overridden.
            ///
            /// It is an error for this to be non-`null`, but zero length.
            arguments: ?[*]?[*:0]const u8,

            pub fn deinit(self: *NewWindow.C, alloc: Allocator) void {
                if (self.arguments) |arguments| alloc.free(arguments);
            }
        };

        pub fn cval(self: *NewWindow, alloc: Allocator) Allocator.Error!NewWindow.C {
            var result: NewWindow.C = undefined;

            if (self.arguments) |arguments| {
                result.arguments = try alloc.alloc([*:0]const u8, arguments.len + 1);

                for (arguments, 0..) |argument, i|
                    result.arguments[i] = argument.ptr;

                // add null terminator
                result.arguments[arguments.len] = null;
            } else {
                result.arguments = null;
            }

            return result;
        }
    };

    pub const NewSplit = struct {
        /// The unique ID of a surface. If the ID is zero the currently focused
        /// surface is assumed. This will be used to identify the pane to split.
        surface_id: u64,

        /// Direction of the new split. `auto` lets the runtime choose.
        direction: Direction,

        /// A list of configuration entries that will override the configuration
        /// of the new split. If this is `null` there are no overrides. Note
        /// that not all configuration entries may be overridden.
        ///
        /// It is an error for this to be non-`null`, but zero length.
        arguments: ?[][:0]const u8,

        /// Sync with: ghostty_ipc_new_split_direction_e
        pub const Direction = enum(c_int) {
            right,
            down,
            left,
            up,
            auto,

            test "ghostty.h NewSplit.Direction" {
                try lib.checkGhosttyHEnum(Direction, "GHOSTTY_IPC_NEW_SPLIT_DIRECTION_");
            }
        };

        /// Sync with: ghostty_ipc_action_new_split_s
        pub const C = extern struct {
            /// The unique ID of a surface. If the ID is zero the currently
            /// focused surface is assumed. This will be used to identify the
            /// pane to split.
            surface_id: u64,

            /// Direction of the new split. `auto` lets the runtime choose.
            direction: Direction,

            /// A list of configuration entries that will override the
            /// configuration of the new split. If this is `null` there are no
            /// overrides. Note that not all configuration entries may be
            /// overridden.
            ///
            /// It is an error for this to be non-`null`, but zero length.
            arguments: ?[*:null]?[*:0]const u8,

            pub fn deinit(self: *NewSplit.C, alloc: Allocator) void {
                if (self.arguments) |arguments| alloc.free(std.mem.span(arguments));
            }
        };

        /// Convert to ghostty_ipc_action_new_split_s. The strings are borrowed
        /// from this value, only the list is allocated.
        pub fn cval(self: *const NewSplit, alloc: Allocator) Allocator.Error!NewSplit.C {
            const arguments: ?[*:null]?[*:0]const u8 = if (self.arguments) |arguments| arguments: {
                const list = try alloc.allocSentinel(?[*:0]const u8, arguments.len, null);
                for (arguments, list) |argument, *item| item.* = argument.ptr;
                break :arguments list.ptr;
            } else null;

            return .{
                .surface_id = self.surface_id,
                .direction = self.direction,
                .arguments = arguments,
            };
        }

        test "NewSplit cval" {
            const testing = std.testing;
            const alloc = testing.allocator;

            {
                var arguments = [_][:0]const u8{ "--title=logs", "-e", "top" };
                const value: NewSplit = .{
                    .surface_id = 42,
                    .direction = .down,
                    .arguments = &arguments,
                };
                var c = try value.cval(alloc);
                defer c.deinit(alloc);
                try testing.expectEqual(@as(u64, 42), c.surface_id);
                try testing.expectEqual(Direction.down, c.direction);
                const list = std.mem.span(c.arguments.?);
                try testing.expectEqual(arguments.len, list.len);
                for (arguments, list) |expected, actual| {
                    try testing.expectEqualStrings(expected, std.mem.span(actual.?));
                }
            }
            {
                const value: NewSplit = .{ .surface_id = 0, .direction = .auto, .arguments = null };
                var c = try value.cval(alloc);
                defer c.deinit(alloc);
                try testing.expect(c.arguments == null);
            }
        }
    };

    /// Sync with: ghostty_ipc_action_tag_e
    pub const Key = enum(c_int) {
        new_window,
        new_tab,
        toggle_quick_terminal,
        new_split,

        test "ghostty.h Action.Key" {
            try lib.checkGhosttyHEnum(Key, "GHOSTTY_IPC_ACTION_");
        }
    };

    /// Sync with: ghostty_ipc_action_u
    pub const CValue = cvalue: {
        const key_fields = @typeInfo(Key).@"enum".field_names;

        var names: [key_fields.len][]const u8 = undefined;
        var types: [key_fields.len]type = undefined;
        var attrs: [key_fields.len]std.lang.Type.Union.FieldAttributes = undefined;

        for (key_fields, &names, &types, &attrs) |field, *name, *ty, *attr| {
            const action = @unionInit(Action, field, undefined);
            const Type = t: {
                const Type = @TypeOf(@field(action, field));
                // Types can provide custom types for their CValue.
                if (Type != void and @hasDecl(Type, "C")) break :t Type.C;
                break :t Type;
            };
            name.* = field;
            ty.* = Type;
            attr.* = .{ .@"align" = @alignOf(Type) };
        }

        break :cvalue @Union(.@"extern", null, &names, &types, &attrs);
    };

    /// Sync with: ghostty_ipc_action_s
    pub const C = extern struct {
        key: Key,
        value: CValue,
    };

    comptime {
        // For ABI compatibility, we expect that this is our union size.
        // At the time of writing, we don't promise ABI compatibility
        // so we can change this but I want to be aware of it.
        assert(@sizeOf(CValue) == switch (@sizeOf(usize)) {
            4 => 16,
            8 => 24,
            else => unreachable,
        });
    }

    /// Returns the value type for the given key.
    pub fn Value(comptime key: Key) type {
        inline for (@typeInfo(Action).@"union".field_names, @typeInfo(Action).@"union".field_types) |field_name, field_type| {
            const field_key = @field(Key, field_name);
            if (field_key == key) return field_type;
        }

        unreachable;
    }

    /// Convert to ghostty_ipc_action_s.
    pub fn cval(self: Action, alloc: Allocator) C {
        const value: CValue = switch (self) {
            inline else => |v, tag| @unionInit(
                CValue,
                @tagName(tag),
                if (@TypeOf(v) != void and @hasDecl(@TypeOf(v), "cval")) v.cval(alloc) else v,
            ),
        };

        return .{
            .key = @as(Key, self),
            .value = value,
        };
    }
};
