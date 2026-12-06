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

    const WithCompletions = union(enum) {
        a: void,
        b: u8,

        pub fn completions(
            comptime os: std.Target.Os.Tag,
        ) []const [:0]const u8 {
            return if (os == .macos) &.{ "a", "b" } else &.{};
        }
    };

    const Plain = union(enum) {
        a: void,
        b: u8,
    };

    // Values come from the declared completions for the target OS.
    const macos = unionValues(WithCompletions, .macos);
    try testing.expectEqual(2, macos.len);
    try testing.expectEqualStrings("a", macos[0]);
    try testing.expectEqualStrings("b", macos[1]);
    try testing.expectEqual(0, unionValues(WithCompletions, .linux).len);

    // Unions without a completions declaration get no values.
    try testing.expectEqual(0, unionValues(Plain, .macos).len);
}
