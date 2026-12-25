//! Permission bits for the flight recorder. The lab executable is its own
//! module, so these helpers stay in this folder instead of importing
//! `shared/io.zig`. POSIX passes the mode through. Windows maps the
//! read-only attribute the same way `io.permissionsFromMode` does.

const std = @import("std");
const builtin = @import("builtin");

/// Unix `mode` as `std.Io.File.Permissions`. POSIX passes the mode through.
/// Windows stores the read-only attribute (`0o222` clear) or `FILE_ATTRIBUTE_NORMAL`.
pub fn fromMode(mode: std.posix.mode_t) std.Io.File.Permissions {
    if (comptime builtin.target.os.tag == .windows) {
        const bits: u32 = @intCast(mode);
        const value: u32 = if (bits & 0o222 == 0) 0x1 else 0x80;
        return @fromBackingInt(@intCast(value));
    }
    return .fromMode(mode);
}

/// Mode bits Zig stored on `permissions`. POSIX returns `toMode()`. Windows
/// reports only the read-only attribute, as `0o444` or `0o666`.
pub fn toMode(permissions: std.Io.File.Permissions) std.posix.mode_t {
    if (comptime builtin.target.os.tag == .windows) {
        const bits: u32 = @intCast(@backingInt(permissions));
        return if (bits & 0x1 != 0) 0o444 else 0o666;
    }
    return permissions.toMode();
}

/// `Dir.setPermissions` panics on Windows in Zig 0.17. POSIX still chmods.
pub fn setDirectory(dir: std.Io.Dir, io: std.Io, mode: std.posix.mode_t) !void {
    if (comptime builtin.target.os.tag == .windows) {
        try @import("windows_dir_permissions.zig").setMode(dir.handle, mode);
        return;
    }
    try dir.setPermissions(io, fromMode(mode));
}
