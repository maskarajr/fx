//! MinGW does not define the POSIX `kill` or `environ` symbols that Zig's
//! standard library references. Optimized builds drop the references. A debug
//! build keeps them, so `zig build` does not link. This file is imported only
//! on Windows.
const std = @import("std");

const windows = std.os.windows;

extern "kernel32" fn TerminateProcess(process: windows.HANDLE, exit_code: windows.UINT) callconv(.winapi) windows.BOOL;
extern "c" fn _errno() callconv(.c) *c_int;

/// `char **environ`. Nothing on the Windows path reads it; the symbol exists
/// so the debug linker can resolve Zig's libc reference.
export var environ: ?[*:null]?[*:0]u8 = null;

/// Zig's Windows `pid_t` is the process handle. Terminate that process.
/// A null handle is not a process.
export fn kill(pid: ?*anyopaque, sig: u32) callconv(.c) c_int {
    _ = sig;
    const handle = pid orelse {
        setErrno(posixSrch());
        return -1;
    };
    if (@intFromPtr(handle) == 0) {
        setErrno(posixSrch());
        return -1;
    }
    if (@backingInt(TerminateProcess(handle, 1)) == 0) {
        setErrno(posixSrch());
        return -1;
    }
    return 0;
}

fn setErrno(value: c_int) void {
    _errno().* = value;
}

fn posixSrch() c_int {
    // `std.c.E.SRCH` on Windows.
    return 3;
}

fn posixNotty() c_int {
    // `std.c.E.NOTTY` on Windows.
    return 25;
}

/// MinGW has no `tcgetattr`. A Windows console is not a POSIX terminal.
export fn tcgetattr(fd: windows.HANDLE, termios_p: *anyopaque) callconv(.c) c_int {
    _ = fd;
    _ = termios_p;
    setErrno(posixNotty());
    return -1;
}

/// MinGW has no `tcsetattr`.
export fn tcsetattr(fd: windows.HANDLE, optional_action: c_uint, termios_p: *const anyopaque) callconv(.c) c_int {
    _ = fd;
    _ = optional_action;
    _ = termios_p;
    setErrno(posixNotty());
    return -1;
}

/// Windows has no POSIX user id. Callers that still ask get a non-root id.
export fn getuid() callconv(.c) u32 {
    return 1;
}

export fn geteuid() callconv(.c) u32 {
    return 1;
}

/// MinGW has no `sigaction`. Returning success keeps Zig's `posix.sigaction`
/// from treating the call as unreachable. Windows close handling uses the
/// console control path instead.
export fn sigaction(sig: u32, act: ?*const anyopaque, oact: ?*anyopaque) callconv(.c) c_int {
    _ = sig;
    _ = act;
    if (oact) |out| {
        const bytes: [*]u8 = @ptrCast(out);
        @memset(bytes[0 .. @sizeOf(usize) * 4], 0);
    }
    return 0;
}
