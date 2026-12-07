const std = @import("std");
const c = @import("c.zig").c;
const Config = @import("config.zig").Config;
const Error = @import("main.zig").Error;

pub fn init() bool {
    return c.FcInit() == c.FcTrue;
}

pub fn fini() void {
    c.FcFini();
}

pub fn initLoadConfig() *Config {
    return @ptrCast(c.FcInitLoadConfig());
}

pub fn initLoadConfigAndFonts() *Config {
    return @ptrCast(c.FcInitLoadConfigAndFonts());
}

/// Returns a new reference to the process-wide default configuration,
/// loading it and its fonts first if nothing has yet. Other fontconfig
/// users in the process (such as Pango) share this configuration, so
/// it is only loaded once. Release the reference with `Config.destroy`.
/// Fails if the default configuration can't be loaded.
pub fn referenceCurrentConfig() Error!*Config {
    const config: ?*Config = @ptrCast(c.FcConfigReference(null));
    return config orelse Error.FontconfigFailed;
}

pub fn version() u32 {
    return @intCast(c.FcGetVersion());
}

test "version" {
    const testing = std.testing;
    try testing.expect(version() > 0);
}

test "init" {
    try std.testing.expect(init());
    defer fini();
}

test "initLoadConfig" {
    var config = initLoadConfig();
    defer config.destroy();
}

test "initLoadConfigAndFonts" {
    var config = initLoadConfigAndFonts();
    defer config.destroy();
}
