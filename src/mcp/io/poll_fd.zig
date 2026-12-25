//! Poll descriptors and flags. POSIX uses `std.posix.pollfd`. Windows Zig
//! 0.17 points those names at missing `ws2_32` declarations, so this module
//! owns the Windows layout and the wait. The engine imports only `std` and
//! its own files, so it keeps this copy of `src/core/shared/poll_fd.zig`.
const std = @import("std");
const builtin = @import("builtin");

pub const PollFd = if (builtin.target.os.tag == .windows) extern struct {
    fd: std.posix.fd_t,
    events: i16,
    revents: i16,
} else std.posix.pollfd;

pub const POLL = if (builtin.target.os.tag == .windows) struct {
    pub const IN: i16 = 0x0100;
    pub const OUT: i16 = 0x0010;
    pub const ERR: i16 = 0x0001;
    pub const HUP: i16 = 0x0002;
    pub const NVAL: i16 = 0x0004;
    pub const PRI: i16 = 0x0200;
} else std.posix.POLL;

pub const PollError = if (builtin.target.os.tag == .windows) error{SystemResources} else std.posix.PollError;

/// One poll. Windows waits on the handles; a ready handle reports `POLL.IN`.
pub fn poll(fds: []PollFd, timeout_ms: i32) PollError!usize {
    if (comptime builtin.target.os.tag == .windows) {
        return pollWindows(fds, timeout_ms);
    } else {
        return std.posix.poll(fds, timeout_ms);
    }
}

fn pollWindows(fds: []PollFd, timeout_ms: i32) PollError!usize {
    const kernel = struct {
        extern "kernel32" fn WaitForMultipleObjects(
            count: std.os.windows.DWORD,
            handles: [*]const std.os.windows.HANDLE,
            wait_all: std.os.windows.BOOL,
            ms: std.os.windows.DWORD,
        ) callconv(.winapi) std.os.windows.DWORD;
    };
    if (fds.len == 0) return 0;
    var handles: [64]std.os.windows.HANDLE = undefined;
    var index_of: [64]usize = undefined;
    var count: usize = 0;
    for (fds, 0..) |*entry, index| {
        entry.revents = 0;
        if (@intFromPtr(entry.fd) == std.math.maxInt(usize)) {
            entry.revents = POLL.NVAL;
            continue;
        }
        if (count == handles.len) break;
        handles[count] = entry.fd;
        index_of[count] = index;
        count += 1;
    }
    if (count == 0) return 0;
    const timeout: std.os.windows.DWORD = if (timeout_ms < 0) 0xffffffff else @intCast(timeout_ms);
    const waited = kernel.WaitForMultipleObjects(@intCast(count), &handles, .FALSE, timeout);
    if (waited == 258) return 0;
    if (waited >= count) return error.SystemResources;
    fds[index_of[waited]].revents = POLL.IN;
    return 1;
}
