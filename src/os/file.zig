const std = @import("std");
const builtin = @import("builtin");
const global = @import("../global.zig");
const posix = std.posix;
const windows = @import("windows.zig");

const log = std.log.scoped(.os);

pub const rlimit = if (@hasDecl(posix.system, "rlimit")) posix.rlimit else struct {};

/// This maximizes the number of file descriptors we can have open. We
/// need to do this because each window consumes at least a handful of fds.
/// This is extracted from the Zig compiler source code.
pub fn fixMaxFiles() ?rlimit {
    if (!@hasDecl(posix.system, "rlimit") or
        posix.system.rlimit == void) return null;

    const old = posix.getrlimit(.NOFILE) catch {
        log.warn("failed to query file handle limit, may limit max windows", .{});
        return null; // Oh well; we tried.
    };

    // If we're already at the max, we're done.
    if (old.cur >= old.max) {
        log.debug("file handle limit already maximized value={}", .{old.cur});
        return old;
    }

    // Do a binary search for the limit.
    var lim = old;
    var min: posix.rlim_t = lim.cur;
    var max: posix.rlim_t = 1 << 20;
    // But if there's a defined upper bound, don't search, just set it.
    if (lim.max != posix.RLIM.INFINITY) {
        min = lim.max;
        max = lim.max;
    }

    while (true) {
        lim.cur = min + @divTrunc(max - min, 2); // on freebsd rlim_t is signed
        if (posix.setrlimit(.NOFILE, lim)) |_| {
            min = lim.cur;
        } else |_| {
            max = lim.cur;
        }
        if (min + 1 >= max) break;
    }

    log.debug("file handle limit raised value={}", .{lim.cur});
    return old;
}

pub fn restoreMaxFiles(lim: rlimit) void {
    if (!@hasDecl(posix.system, "rlimit")) return;
    posix.setrlimit(.NOFILE, lim) catch {};
}

/// Return the recommended path for temporary files. Any trailing
/// path separator is stripped so callers can safely join with their
/// own separator (e.g. `"{tmp}/{name}"`).
///
/// On Windows this calls `GetTempPathW` and allocates a UTF-8 copy
/// (or duplicates a hard-fallback string if the syscall fails). On
/// POSIX this returns `$TMPDIR`/`$TMP` (or `"/tmp"` as a fallback)
/// without allocating. Always pair with `freeTmpDir` to release any
/// allocation.
pub fn allocTmpDir(allocator: std.mem.Allocator, environ: std.process.Environ) std.mem.Allocator.Error![]const u8 {
    if (builtin.target.os.tag == .windows) {
        // GetTempPathW guarantees the result fits in MAX_PATH+1.
        var buf: [windows.MAX_PATH + 1:0]u16 = undefined;
        const len = windows.exp.kernel32.GetTempPathW(buf.len, &buf);
        if (len > 0) {
            // Trim the UTF-16 string before encoding as UT8-8 so that the
            // returned slice's length matches its underlying allocation.
            const trimmed = std.mem.trimEnd(u16, buf[0..len], &.{std.fs.path.sep});
            if (std.unicode.utf16LeToUtf8Alloc(allocator, trimmed)) |utf8| {
                return utf8;
            } else |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => log.warn("failed to convert temp dir path from windows string: {}", .{e}),
            }
        }
        return allocator.dupe(u8, "C:\\Windows\\Temp");
    }
    const tmpdir = environ.getPosix("TMPDIR") orelse environ.getPosix("TMP") orelse return "/tmp";
    return std.mem.trimEnd(u8, tmpdir, &.{std.fs.path.sep});
}

/// Free a path returned by `allocTmpDir` if it allocated memory.
/// This is a no-op on POSIX.
pub fn freeTmpDir(allocator: std.mem.Allocator, dir: []const u8) void {
    if (builtin.target.os.tag != .windows) return;
    allocator.free(dir);
}

const random_basename_bytes = 16;
const b64_encoder = std.base64.url_safe_no_pad.Encoder;

pub const RandomBasenameError = error{BufferTooSmall};

/// Length of the basename produced by `randomBasename`.
pub const random_basename_len = b64_encoder.calcSize(random_basename_bytes);

/// Write a random filesystem-safe base64 basename of length
/// `random_basename_len` into `buf` and return a slice over the
/// written bytes. Returns `error.BufferTooSmall` if `buf` is too
/// short.
pub fn randomBasename(buf: []u8) RandomBasenameError![]const u8 {
    if (buf.len < random_basename_len) return error.BufferTooSmall;
    var rand_buf: [random_basename_bytes]u8 = undefined;
    global.io().random(&rand_buf);
    return b64_encoder.encode(buf[0..random_basename_len], &rand_buf);
}

/// Return a freshly-allocated path of the form `{TMPDIR}/{prefix}{random}`.
/// The caller owns the returned slice and must free it with `allocator`.
///
/// Nothing is created on disk; this only builds the path string. Useful
/// for one-shot temporary file/socket paths where a full `TempDir` is
/// overkill.
pub fn randomTmpPath(
    allocator: std.mem.Allocator,
    prefix: []const u8,
) std.mem.Allocator.Error![]u8 {
    var name_buf: [random_basename_len]u8 = undefined;
    const basename = randomBasename(&name_buf) catch unreachable;
    return allocator.print(
        "{s}{c}{s}{s}",
        .{ global.tmpDirPath(), std.fs.path.sep, prefix, basename },
    );
}

pub const CheckWorkingDirectoryError =
    std.Io.Dir.StatFileError ||
    std.Io.Dir.AccessError ||
    error{NotDir};

/// Check that a process can start with the absolute `path` as its
/// working directory: it must be a directory we have search (execute)
/// permission for, which is what chdir(2) requires. Read permission
/// isn't needed, so this doesn't open the directory: on macOS, opening a
/// directory needs read permission, and a directory with mode 100 or 300
/// would fail even though a shell can start in it.
pub fn checkWorkingDirectory(
    io: std.Io,
    path: []const u8,
) CheckWorkingDirectoryError!void {
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    if (stat.kind != .directory) return error.NotDir;
    try std.Io.Dir.accessAbsolute(io, path, .{ .execute = true });
}

test checkWorkingDirectory {
    // Windows doesn't have POSIX permission bits.
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    const io = testing.io;
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(tmp_path);

    // Search permission is all that's needed, with or without the
    // other bits. This is the case from #15517.
    for ([_]std.posix.mode_t{ 0o100, 0o300, 0o500, 0o700 }) |mode| {
        try tmp.dir.createDir(io, "wd", .fromMode(mode));
        defer tmp.dir.deleteDir(io, "wd") catch {};
        try tmp.dir.setFilePermissions(io, "wd", .fromMode(mode), .{});

        const wd = try std.fs.path.join(alloc, &.{ tmp_path, "wd" });
        defer alloc.free(wd);
        try checkWorkingDirectory(io, wd);
    }

    // Without search permission chdir would fail. Root bypasses the
    // permission check, so only check this as an ordinary user.
    if (std.posix.system.getuid() != 0) {
        try tmp.dir.createDir(io, "noexec", .fromMode(0o600));
        defer tmp.dir.deleteDir(io, "noexec") catch {};
        try tmp.dir.setFilePermissions(io, "noexec", .fromMode(0o600), .{});

        const wd = try std.fs.path.join(alloc, &.{ tmp_path, "noexec" });
        defer alloc.free(wd);
        try testing.expectError(error.AccessDenied, checkWorkingDirectory(io, wd));
    }

    // A file isn't a directory.
    {
        const file = try tmp.dir.createFile(io, "file", .{});
        file.close(io);
        const wd = try std.fs.path.join(alloc, &.{ tmp_path, "file" });
        defer alloc.free(wd);
        try testing.expectError(error.NotDir, checkWorkingDirectory(io, wd));
    }

    // Nor is a path that doesn't exist.
    {
        const wd = try std.fs.path.join(alloc, &.{ tmp_path, "missing" });
        defer alloc.free(wd);
        try testing.expectError(error.FileNotFound, checkWorkingDirectory(io, wd));
    }
}

test randomBasename {
    const testing = std.testing;

    var buf: [random_basename_len]u8 = undefined;
    const name = try randomBasename(&buf);
    try testing.expectEqual(random_basename_len, name.len);
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
        try testing.expect(ok);
    }

    var small: [random_basename_len - 1]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, randomBasename(&small));
}
