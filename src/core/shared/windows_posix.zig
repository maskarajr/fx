//! MinGW does not define the POSIX `kill` or `environ` symbols that Zig's
//! standard library references. Optimized builds drop the references. A debug
//! build keeps them, so `zig build` does not link. This file is imported only
//! on Windows.
const std = @import("std");

const windows = std.os.windows;

const PROCESS_TERMINATE: windows.DWORD = 0x0001;

extern "kernel32" fn OpenProcess(
    access: windows.DWORD,
    inherit: windows.BOOL,
    process_id: windows.DWORD,
) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn TerminateProcess(process: windows.HANDLE, exit_code: windows.UINT) callconv(.winapi) windows.BOOL;
extern "c" fn _errno() callconv(.c) *c_int;

/// `char **environ`. Nothing on the Windows path reads it; the symbol exists
/// so the debug linker can resolve Zig's libc reference.
export var environ: ?[*:null]?[*:0]u8 = null;

/// POSIX `kill`. A positive pid is terminated. Process-group ids are not a
/// Windows process tree, so they report `ESRCH` and the caller moves on.
export fn kill(pid: c_int, sig: c_int) callconv(.c) c_int {
    _ = sig;
    if (pid <= 0) {
        setErrno(posixSrch());
        return -1;
    }
    const handle = OpenProcess(PROCESS_TERMINATE, .FALSE, @intCast(pid)) orelse {
        setErrno(posixSrch());
        return -1;
    };
    defer windows.CloseHandle(handle);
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
