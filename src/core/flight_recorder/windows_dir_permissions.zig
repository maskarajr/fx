//! Directory permission bits on Windows. Zig 0.17 `Dir.setPermissions` panics
//! (`dirSetPermissionsWindows`), and a directory handle from `openDir` has no
//! `WRITE_DAC`, so this reopens the folder and writes a protected DACL.
//! POSIX callers keep using `chmod` through `Dir.setPermissions`.

const std = @import("std");
const windows = std.os.windows;

const BOOL = windows.BOOL;
const DWORD = windows.DWORD;
const HANDLE = windows.HANDLE;

const TOKEN_QUERY: DWORD = 0x0008;
const TokenUser = 1;
const SE_FILE_OBJECT: DWORD = 1;
const DACL_SECURITY_INFORMATION: DWORD = 0x00000004;
const PROTECTED_DACL_SECURITY_INFORMATION: DWORD = 0x80000000;
const SET_ACCESS: DWORD = 2;
const TRUSTEE_IS_SID: DWORD = 0;
const TRUSTEE_IS_USER: DWORD = 1;
const TRUSTEE_IS_WELL_KNOWN_GROUP: DWORD = 5;
const SUB_CONTAINERS_AND_OBJECTS_INHERIT: DWORD = 0x3;
const WinWorldSid: DWORD = 1;
const WinAuthenticatedUserSid: DWORD = 17;
const FILE_ALL_ACCESS: DWORD = 0x001F01FF;
const FILE_GENERIC_READ: DWORD = 0x00120089;
const FILE_GENERIC_WRITE: DWORD = 0x00120116;
const FILE_GENERIC_EXECUTE: DWORD = 0x001200A0;
const WRITE_DAC: DWORD = 0x00040000;
const READ_CONTROL: DWORD = 0x00020000;
const FILE_SHARE_ALL: DWORD = 0x00000007;
const OPEN_EXISTING: DWORD = 3;
const FILE_FLAG_BACKUP_SEMANTICS: DWORD = 0x02000000;
const INVALID_HANDLE: HANDLE = @ptrFromInt(std.math.maxInt(usize));

const TrusteeW = extern struct {
    multiple_trustee: ?*anyopaque = null,
    multiple_trustee_operation: DWORD = 0,
    trustee_form: DWORD,
    trustee_type: DWORD,
    name: ?[*]u16,
};

const ExplicitAccessW = extern struct {
    access_permissions: DWORD,
    access_mode: DWORD,
    inheritance: DWORD,
    trustee: TrusteeW,
};

const SidAndAttributes = extern struct {
    sid: *anyopaque,
    attributes: DWORD,
};

const TokenUserInfo = extern struct {
    user: SidAndAttributes,
};

extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn GetFinalPathNameByHandleW(handle: HANDLE, path: [*]u16, len: DWORD, flags: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn CreateFileW(
    name: [*:0]const u16,
    access: DWORD,
    share: DWORD,
    security: ?*anyopaque,
    disposition: DWORD,
    flags: DWORD,
    template: ?HANDLE,
) callconv(.winapi) HANDLE;
extern "kernel32" fn LocalFree(mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "advapi32" fn OpenProcessToken(process: HANDLE, access: DWORD, token: *HANDLE) callconv(.winapi) BOOL;
extern "advapi32" fn GetTokenInformation(
    token: HANDLE,
    class: DWORD,
    info: ?*anyopaque,
    info_len: DWORD,
    ret_len: *DWORD,
) callconv(.winapi) BOOL;
extern "advapi32" fn CreateWellKnownSid(
    kind: DWORD,
    domain: ?*anyopaque,
    sid: *anyopaque,
    sid_len: *DWORD,
) callconv(.winapi) BOOL;
extern "advapi32" fn SetEntriesInAclW(
    count: DWORD,
    entries: [*]ExplicitAccessW,
    old_acl: ?*anyopaque,
    new_acl: *?*anyopaque,
) callconv(.winapi) DWORD;
extern "advapi32" fn SetSecurityInfo(
    handle: HANDLE,
    object_type: DWORD,
    security_info: DWORD,
    owner: ?*anyopaque,
    group: ?*anyopaque,
    dacl: ?*anyopaque,
    sacl: ?*anyopaque,
) callconv(.winapi) DWORD;

fn succeeded(value: BOOL) bool {
    return @backingInt(value) != 0;
}

fn accessFromMode(mode: u32, shift: u5) DWORD {
    var access: DWORD = 0;
    if (mode & (@as(u32, 0o4) << shift) != 0) access |= FILE_GENERIC_READ;
    if (mode & (@as(u32, 0o2) << shift) != 0) access |= FILE_GENERIC_WRITE;
    if (mode & (@as(u32, 0o1) << shift) != 0) access |= FILE_GENERIC_EXECUTE;
    if (mode & (@as(u32, 0o7) << shift) == 0o7) return FILE_ALL_ACCESS;
    return access;
}

fn wellKnownSid(kind: DWORD, buf: []u8) !*anyopaque {
    var len: DWORD = @intCast(buf.len);
    if (!succeeded(CreateWellKnownSid(kind, null, buf.ptr, &len))) return error.AccessDenied;
    return buf.ptr;
}

/// Applies Unix `mode` bits to the directory `handle`. The current user gets
/// the owner bits. Group bits go to Authenticated Users, and other bits go to
/// Everyone. The DACL is protected, so parent ACEs do not widen it.
pub fn setMode(handle: HANDLE, mode: std.posix.mode_t) !void {
    var path: [32768]u16 = undefined;
    const path_len = GetFinalPathNameByHandleW(handle, &path, path.len - 1, 0);
    if (path_len == 0 or path_len >= path.len - 1) return error.AccessDenied;
    path[path_len] = 0;

    const dir = CreateFileW(
        path[0..path_len :0].ptr,
        WRITE_DAC | READ_CONTROL,
        FILE_SHARE_ALL,
        null,
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS,
        null,
    );
    if (dir == INVALID_HANDLE) return error.AccessDenied;
    defer _ = CloseHandle(dir);

    var token: HANDLE = undefined;
    if (!succeeded(OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token))) return error.AccessDenied;
    defer _ = CloseHandle(token);

    var token_buf: [256]u8 align(@alignOf(TokenUserInfo)) = undefined;
    var token_len: DWORD = 0;
    if (!succeeded(GetTokenInformation(token, TokenUser, &token_buf, token_buf.len, &token_len))) return error.AccessDenied;
    const user: *const TokenUserInfo = @ptrCast(&token_buf);

    const bits: u32 = @intCast(mode);
    var entries: [3]ExplicitAccessW = undefined;
    var count: DWORD = 0;
    const owner_access = accessFromMode(bits, 6);
    if (owner_access != 0) {
        entries[count] = .{
            .access_permissions = owner_access,
            .access_mode = SET_ACCESS,
            .inheritance = SUB_CONTAINERS_AND_OBJECTS_INHERIT,
            .trustee = .{
                .trustee_form = TRUSTEE_IS_SID,
                .trustee_type = TRUSTEE_IS_USER,
                .name = @ptrFromInt(@intFromPtr(user.user.sid)),
            },
        };
        count += 1;
    }

    var group_sid: [68]u8 align(4) = undefined;
    const group_access = accessFromMode(bits, 3);
    if (group_access != 0) {
        entries[count] = .{
            .access_permissions = group_access,
            .access_mode = SET_ACCESS,
            .inheritance = SUB_CONTAINERS_AND_OBJECTS_INHERIT,
            .trustee = .{
                .trustee_form = TRUSTEE_IS_SID,
                .trustee_type = TRUSTEE_IS_WELL_KNOWN_GROUP,
                .name = @ptrFromInt(@intFromPtr(try wellKnownSid(WinAuthenticatedUserSid, &group_sid))),
            },
        };
        count += 1;
    }

    var world_sid: [68]u8 align(4) = undefined;
    const world_access = accessFromMode(bits, 0);
    if (world_access != 0) {
        entries[count] = .{
            .access_permissions = world_access,
            .access_mode = SET_ACCESS,
            .inheritance = SUB_CONTAINERS_AND_OBJECTS_INHERIT,
            .trustee = .{
                .trustee_form = TRUSTEE_IS_SID,
                .trustee_type = TRUSTEE_IS_WELL_KNOWN_GROUP,
                .name = @ptrFromInt(@intFromPtr(try wellKnownSid(WinWorldSid, &world_sid))),
            },
        };
        count += 1;
    }

    var acl: ?*anyopaque = null;
    if (SetEntriesInAclW(count, &entries, null, &acl) != 0) return error.AccessDenied;
    defer _ = LocalFree(acl);
    if (SetSecurityInfo(
        dir,
        SE_FILE_OBJECT,
        DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
        null,
        null,
        acl,
        null,
    ) != 0) return error.AccessDenied;
}
