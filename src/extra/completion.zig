//! Helpers shared by the shell completion generators.
const std = @import("std");

/// The values to complete for a config field of the union type `T` when
/// targeting `os`. A union's tags aren't necessarily valid values on their
/// own, so a union only gets values if it declares a `completions`
/// function returning them.
pub fn unionValues(
    comptime T: type,
    comptime os: std.Target.Os.Tag,
) []const [:0]const u8 {
    if (!@hasDecl(T, "completions")) return &.{};
    return T.completions(os);
}

test "unionValues" {
    const testing = std.testing;
    const Config = @import("../config/Config.zig");

    // The macOS icon only completes values when targeting macOS.
    const macos = unionValues(Config.MacAppIcon, .macos);
    try testing.expectEqualStrings("official", macos[0]);
    try testing.expectEqualStrings("custom-style", macos[macos.len - 1]);
    try testing.expectEqual(0, unionValues(Config.MacAppIcon, .linux).len);

    // Unions without a completions declaration get no values.
    try testing.expectEqual(0, unionValues(Config.TerminalColor, .macos).len);
}
