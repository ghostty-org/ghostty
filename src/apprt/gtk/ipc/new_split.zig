const std = @import("std");
const Allocator = std.mem.Allocator;

const glib = @import("glib");

const apprt = @import("../../../apprt.zig");
const DBus = @import("DBus.zig");

// Use a D-Bus method call to create a new split on GTK.
// See: https://wiki.gnome.org/Projects/GLib/GApplication/DBusAPI
//
// `ghostty +new-split` is equivalent to the following command (on a release build):
//
// ```
// gdbus call --session --dest com.mitchellh.ghostty --object-path /com/mitchellh/ghostty --method org.gtk.Actions.Activate new-split '[<@(tsas) (0, "auto", [])>]' []
// ```
//
// `ghostty +new-split --direction=down -e echo hello` would be equivalent to the following command (on a release build):
//
// ```
// gdbus call --session --dest com.mitchellh.ghostty --object-path /com/mitchellh/ghostty --method org.gtk.Actions.Activate new-split '[<@(tsas) (0, "down", ["-e", "echo", "hello"])>]' []
// ```
pub fn newSplit(alloc: Allocator, target: apprt.ipc.Target, value: apprt.ipc.Action.NewSplit) (Allocator.Error || std.Io.Writer.Error || apprt.ipc.Errors)!bool {
    var dbus = try DBus.init(alloc, target, "new-split");
    defer dbus.deinit(alloc);

    const tsas_variant_type = glib.VariantType.new("(tsas)");
    defer tsas_variant_type.free();

    var parameter: glib.VariantBuilder = undefined;
    parameter.init(tsas_variant_type);
    errdefer parameter.clear();

    {
        // Add the target surface ID to the parameter.
        const t = glib.Variant.newUint64(value.surface_id);
        parameter.addValue(t);
    }

    {
        // Send the direction by name so that the D-Bus interface does not
        // depend on the order of the enum.
        parameter.addValue(DBus.newString(@tagName(value.direction)));
    }

    // If any arguments were specified on the command line, they are sent as an
    // array of strings.
    parameter.addValue(DBus.newArguments(value.arguments));

    dbus.addParameter(parameter.end());

    try dbus.send();

    return true;
}
