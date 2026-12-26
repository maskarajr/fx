//! ConPTY host for Windows e2e terminal tests. Unix tests keep using tmux.
//! The parent writes control lines on stdin: `W <hex>`, `R <cols> <rows>`, `K`.
//! Raw PTY output goes to fd 1. The first stderr line is `pid <n>`.

const std = @import("std");
const windows = std.os.windows;

const HANDLE = windows.HANDLE;
const BOOL = windows.BOOL;
const DWORD = windows.DWORD;
const WORD = windows.WORD;
const HRESULT = i32;

const HPCON = *anyopaque;
const PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE: usize = 0x00020016;
const EXTENDED_STARTUPINFO_PRESENT: DWORD = 0x00080000;
const STARTF_USESTDHANDLES: DWORD = 0x00000100;
const CREATE_UNICODE_ENVIRONMENT: DWORD = 0x00000400;
const INFINITE: DWORD = 0xFFFFFFFF;
const STILL_ACTIVE: DWORD = 259;

const Coord = extern struct { x: i16, y: i16 };

const StartupInfoW = extern struct {
    cb: DWORD,
    lpReserved: ?windows.LPWSTR = null,
    lpDesktop: ?windows.LPWSTR = null,
    lpTitle: ?windows.LPWSTR = null,
    dwX: DWORD = 0,
    dwY: DWORD = 0,
    dwXSize: DWORD = 0,
    dwYSize: DWORD = 0,
    dwXCountChars: DWORD = 0,
    dwYCountChars: DWORD = 0,
    dwFillAttribute: DWORD = 0,
    dwFlags: DWORD = 0,
    wShowWindow: WORD = 0,
    cbReserved2: WORD = 0,
    lpReserved2: ?*u8 = null,
    hStdInput: ?HANDLE = null,
    hStdOutput: ?HANDLE = null,
    hStdError: ?HANDLE = null,
};

const StartupInfoExW = extern struct {
    StartupInfo: StartupInfoW,
    lpAttributeList: ?*anyopaque = null,
};

const ProcessInformation = extern struct {
    hProcess: HANDLE,
    hThread: HANDLE,
    dwProcessId: DWORD,
    dwThreadId: DWORD,
};

extern "kernel32" fn CreatePipe(hRead: *HANDLE, hWrite: *HANDLE, attrs: ?*anyopaque, size: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn CreatePseudoConsole(size: Coord, hInput: HANDLE, hOutput: HANDLE, flags: DWORD, phPC: *HPCON) callconv(.winapi) HRESULT;
extern "kernel32" fn ResizePseudoConsole(hPC: HPCON, size: Coord) callconv(.winapi) HRESULT;
extern "kernel32" fn ClosePseudoConsole(hPC: HPCON) callconv(.winapi) void;
extern "kernel32" fn InitializeProcThreadAttributeList(list: ?*anyopaque, count: DWORD, flags: DWORD, size: *usize) callconv(.winapi) BOOL;
extern "kernel32" fn UpdateProcThreadAttribute(list: *anyopaque, flags: DWORD, attr: usize, value: *anyopaque, size: usize, prev: ?*anyopaque, ret: ?*usize) callconv(.winapi) BOOL;
extern "kernel32" fn DeleteProcThreadAttributeList(list: *anyopaque) callconv(.winapi) void;
extern "kernel32" fn CreateProcessW(
    app: ?windows.LPCWSTR,
    cmd: windows.LPWSTR,
    proc_attrs: ?*anyopaque,
    thread_attrs: ?*anyopaque,
    inherit: BOOL,
    flags: DWORD,
    env: ?*anyopaque,
    cwd: ?windows.LPCWSTR,
    startup: *StartupInfoW,
    info: *ProcessInformation,
) callconv(.winapi) BOOL;
extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, n: DWORD, read: *DWORD, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn WriteFile(h: HANDLE, buf: [*]const u8, n: DWORD, written: *DWORD, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn PeekNamedPipe(h: HANDLE, buf: ?*anyopaque, n: DWORD, read: ?*DWORD, avail: ?*DWORD, left: ?*DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn GetExitCodeProcess(h: HANDLE, code: *DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn TerminateProcess(h: HANDLE, code: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn GetStdHandle(n: DWORD) callconv(.winapi) HANDLE;
extern "kernel32" fn Sleep(ms: DWORD) callconv(.winapi) void;
extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;

const stdin_handle: DWORD = @bitCast(@as(i32, -10));
const stdout_handle: DWORD = @bitCast(@as(i32, -11));
const stderr_handle: DWORD = @bitCast(@as(i32, -12));

fn succeeded(ok: BOOL) bool {
    return ok.toBool();
}

fn writeAll(handle: HANDLE, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        var written: DWORD = 0;
        const chunk: DWORD = @intCast(@min(bytes.len - offset, 1 << 16));
        if (!succeeded(WriteFile(handle, bytes[offset..].ptr, chunk, &written, null))) return error.WriteFailed;
        if (written == 0) return error.WriteFailed;
        offset += written;
    }
}

fn utf16Z(allocator: std.mem.Allocator, utf8: []const u8) ![:0]u16 {
    return std.unicode.utf8ToUtf16LeAllocZ(allocator, utf8);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args.deinit();
    _ = args.next();
    const cols = try std.fmt.parseInt(i16, args.next() orelse return error.MissingCols, 10);
    const rows = try std.fmt.parseInt(i16, args.next() orelse return error.MissingRows, 10);
    const cwd_utf8 = args.next() orelse return error.MissingCwd;
    const cmdline_utf8 = args.next() orelse return error.MissingCmd;

    const stdin = GetStdHandle(stdin_handle);
    const stdout = GetStdHandle(stdout_handle);
    const stderr = GetStdHandle(stderr_handle);

    var pty_input_read: HANDLE = undefined;
    var pty_input_write: HANDLE = undefined;
    var pty_output_read: HANDLE = undefined;
    var pty_output_write: HANDLE = undefined;
    if (!succeeded(CreatePipe(&pty_input_read, &pty_input_write, null, 0))) return error.PipeFailed;
    if (!succeeded(CreatePipe(&pty_output_read, &pty_output_write, null, 0))) return error.PipeFailed;

    var hpc: HPCON = undefined;
    const created = CreatePseudoConsole(.{ .x = cols, .y = rows }, pty_input_read, pty_output_write, 0, &hpc);
    if (created != 0) return error.ConPtyFailed;
    _ = CloseHandle(pty_input_read);
    _ = CloseHandle(pty_output_write);

    var attr_size: usize = 0;
    _ = InitializeProcThreadAttributeList(null, 1, 0, &attr_size);
    const attr_buf = try allocator.alloc(u8, attr_size);
    defer allocator.free(attr_buf);
    const attr_list: *anyopaque = @ptrCast(attr_buf.ptr);
    if (!succeeded(InitializeProcThreadAttributeList(attr_list, 1, 0, &attr_size))) return error.AttrListFailed;
    defer DeleteProcThreadAttributeList(attr_list);
    if (!succeeded(UpdateProcThreadAttribute(attr_list, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, hpc, @sizeOf(HPCON), null, null))) {
        return error.AttrUpdateFailed;
    }

    var startup = StartupInfoExW{
        .StartupInfo = .{
            .cb = @sizeOf(StartupInfoExW),
        },
        .lpAttributeList = attr_list,
    };

    const cwd_w = try utf16Z(allocator, cwd_utf8);
    defer allocator.free(cwd_w);
    const cmd_w = try utf16Z(allocator, cmdline_utf8);
    defer allocator.free(cmd_w);
    var cmd_buf = try allocator.alloc(u16, cmd_w.len + 1);
    defer allocator.free(cmd_buf);
    @memcpy(cmd_buf[0..cmd_w.len], cmd_w);
    cmd_buf[cmd_w.len] = 0;

    var info: ProcessInformation = undefined;
    if (!succeeded(CreateProcessW(
        null,
        @ptrCast(cmd_buf.ptr),
        null,
        null,
        .FALSE,
        EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT,
        null,
        cwd_w.ptr,
        @ptrCast(&startup),
        &info,
    ))) {
        ClosePseudoConsole(hpc);
        return error.SpawnFailed;
    }
    _ = CloseHandle(info.hThread);

    var pid_buf: [64]u8 = undefined;
    const pid_line = try std.mem.print(&pid_buf, "pid {d}\n", .{info.dwProcessId});
    try writeAll(stderr, pid_line);

    var control = std.ArrayList(u8).empty;
    defer control.deinit(allocator);
    var out_buf: [4096]u8 = undefined;
    var in_buf: [4096]u8 = undefined;
    var child_done = false;

    while (true) {
        var avail: DWORD = 0;
        if (succeeded(PeekNamedPipe(pty_output_read, null, 0, null, &avail, null)) and avail > 0) {
            var read_n: DWORD = 0;
            const want: DWORD = @intCast(@min(out_buf.len, avail));
            if (succeeded(ReadFile(pty_output_read, &out_buf, want, &read_n, null)) and read_n > 0) {
                try writeAll(stdout, out_buf[0..read_n]);
            }
        } else if (!child_done) {
            var code: DWORD = 0;
            if (succeeded(GetExitCodeProcess(info.hProcess, &code)) and code != STILL_ACTIVE) {
                child_done = true;
            }
        }

        avail = 0;
        if (succeeded(PeekNamedPipe(stdin, null, 0, null, &avail, null)) and avail > 0) {
            var read_n: DWORD = 0;
            const want: DWORD = @intCast(@min(in_buf.len, avail));
            if (succeeded(ReadFile(stdin, &in_buf, want, &read_n, null)) and read_n > 0) {
                try control.appendSlice(allocator, in_buf[0..read_n]);
                while (std.mem.findScalar(u8, control.items, '\n')) |nl| {
                    const line = control.items[0..nl];
                    try handleControl(line, pty_input_write, hpc, info.hProcess);
                    const rest = control.items[nl + 1 ..];
                    @memmove(control.items[0..rest.len], rest);
                    control.shrinkRetainingCapacity(rest.len);
                }
            }
        }

        if (child_done) {
            avail = 0;
            _ = PeekNamedPipe(pty_output_read, null, 0, null, &avail, null);
            if (avail == 0) break;
        } else {
            Sleep(5);
        }
    }

    var exit_code: DWORD = 1;
    _ = GetExitCodeProcess(info.hProcess, &exit_code);
    var exit_buf: [64]u8 = undefined;
    const exit_line = try std.mem.print(&exit_buf, "exit {d}\n", .{exit_code});
    try writeAll(stderr, exit_line);

    ClosePseudoConsole(hpc);
    _ = CloseHandle(pty_input_write);
    _ = CloseHandle(pty_output_read);
    _ = CloseHandle(info.hProcess);
}

fn handleControl(line: []const u8, input_write: HANDLE, hpc: HPCON, process: HANDLE) !void {
    if (line.len == 0) return;
    if (line[0] == 'K') {
        _ = TerminateProcess(process, 1);
        return;
    }
    if (line[0] == 'R') {
        var parts = std.mem.tokenizeScalar(u8, line[1..], ' ');
        const cols = try std.fmt.parseInt(i16, parts.next() orelse return, 10);
        const rows = try std.fmt.parseInt(i16, parts.next() orelse return, 10);
        _ = ResizePseudoConsole(hpc, .{ .x = cols, .y = rows });
        return;
    }
    if (line[0] == 'W') {
        const hex = std.mem.trim(u8, line[1..], " ");
        if (hex.len % 2 != 0) return error.BadHex;
        var i: usize = 0;
        var bytes: [512]u8 = undefined;
        var n: usize = 0;
        while (i < hex.len) : (i += 2) {
            bytes[n] = try std.fmt.parseInt(u8, hex[i .. i + 2], 16);
            n += 1;
            if (n == bytes.len) {
                try writeAll(input_write, bytes[0..n]);
                n = 0;
            }
        }
        if (n > 0) try writeAll(input_write, bytes[0..n]);
    }
}
