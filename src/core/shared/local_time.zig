//! Local wall-clock readings of timestamps, for text a person reads. fx
//! stores and serializes times in UTC; display reads them in the user's time
//! zone, from the C library's rules for `TZ` or the system default.

const builtin = @import("builtin");
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");

/// 9999-12-31 23:59:59.999 UTC, the last time a four-digit year can show.
pub const max_timestamp_ms: i64 = 253_402_300_799_999;

/// Longest zone abbreviation shown, such as `PDT` or `+0545`.
const max_zone_name_len = 10;

/// A fixed offset from UTC and its abbreviation.
const Zone = struct {
    /// Seconds east of UTC.
    offset_s: i32,
    /// The abbreviation, such as `PDT`.
    name: []const u8,

    pub const utc: Zone = .{ .offset_s = 0, .name = "UTC" };
};

/// The zone test builds read local time in, in place of the machine's, so
/// rendered text is the same wherever tests run. A test that changes it
/// restores `Zone.utc` before it returns.
pub var test_zone: if (builtin.is_test) Zone else void = if (builtin.is_test) Zone.utc else {};

/// A timestamp's calendar date and clock time in one zone.
pub const Reading = struct {
    year: std.time.epoch.Year,
    month: std.time.epoch.Month,
    /// Day of the month, from 1.
    day: u5,
    hour: u5,
    minute: u6,
    second: u6,
    millisecond: u10,
    zone_name_buf: [max_zone_name_len]u8,
    zone_name_len: u8,

    /// The zone's abbreviation, borrowed from this reading.
    pub fn zoneName(self: *const Reading) []const u8 {
        return self.zone_name_buf[0..self.zone_name_len];
    }

    /// `2026-10-16 13:31:49.123 PDT`.
    pub fn format(self: Reading, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try fmt_rt.print(writer, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>3} {s}", .{
            self.year,
            self.month.numeric(),
            self.day,
            self.hour,
            self.minute,
            self.second,
            self.millisecond,
            self.zoneName(),
        });
    }
};

/// Longest text `formatUtc` writes: `9999-12-31T23:59:59.999Z`.
pub const utc_text_max_bytes = 24;

/// `ms` as an ISO 8601 UTC time to the millisecond, such as
/// `2023-11-14T22:13:20.123Z`, written into `buf`.
pub fn formatUtc(buf: []u8, ms: i64) ![]const u8 {
    if (ms < 0 or ms > max_timestamp_ms) return error.TimestampOutOfRange;
    const secs: u64 = @intCast(@divFloor(ms, 1000));
    const ms_part: u64 = @intCast(@mod(ms, 1000));
    const epoch_secs: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const day_seconds = epoch_secs.getDaySeconds();
    const year_day = epoch_secs.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.mem.print(buf, "{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
        ms_part,
    });
}

test "formatUtc refuses a time outside 1970 to 9999 instead of panicking" {
    var buf: [utc_text_max_bytes]u8 = undefined;
    try std.testing.expectError(error.TimestampOutOfRange, formatUtc(&buf, -1));
    try std.testing.expectError(error.TimestampOutOfRange, formatUtc(&buf, std.math.maxInt(i64)));
    try std.testing.expectEqualStrings("9999-12-31T23:59:59.999Z", try formatUtc(&buf, max_timestamp_ms));
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.000Z", try formatUtc(&buf, 0));
}

/// Reads `timestamp_ms` in the local time zone in effect at that moment, so
/// daylight saving time follows each timestamp's own date. Returns null
/// outside 1970 through 9999.
pub fn local(timestamp_ms: i64) ?Reading {
    if (timestamp_ms < 0 or timestamp_ms > max_timestamp_ms) return null;
    return inZone(timestamp_ms, localZoneAt(@divFloor(timestamp_ms, std.time.ms_per_s)));
}

/// Reads `timestamp_ms` in `requested`, or in UTC when that zone's offset is
/// a day or more or the shifted time would leave the supported range.
/// Returns null outside 1970 through 9999.
fn inZone(timestamp_ms: i64, requested: Zone) ?Reading {
    if (timestamp_ms < 0 or timestamp_ms > max_timestamp_ms) return null;
    var zone = requested;
    var local_ms = timestamp_ms + @as(i64, zone.offset_s) * std.time.ms_per_s;
    if (@abs(zone.offset_s) >= std.time.s_per_day or local_ms < 0 or local_ms > max_timestamp_ms) {
        zone = .utc;
        local_ms = timestamp_ms;
    }
    const epoch_seconds: std.time.epoch.EpochSeconds = .{
        .secs = @intCast(@divFloor(local_ms, std.time.ms_per_s)),
    };
    const day = epoch_seconds.getDaySeconds();
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    var reading: Reading = .{
        .year = year_day.year,
        .month = month_day.month,
        .day = month_day.day_index + 1,
        .hour = day.getHoursIntoDay(),
        .minute = day.getMinutesIntoHour(),
        .second = day.getSecondsIntoMinute(),
        .millisecond = @intCast(@mod(local_ms, std.time.ms_per_s)),
        .zone_name_buf = undefined,
        .zone_name_len = 0,
    };
    reading.zone_name_len = @intCast(writeZoneName(zone, &reading.zone_name_buf).len);
    return reading;
}

/// Writes `zone`'s abbreviation into `buf` when it is a short plain token,
/// and otherwise its offset in the `+HHMM` form tzdata uses for zones
/// without a name. `TZ` comes from the environment, so its abbreviation never
/// reaches the terminal unchecked. `zone.offset_s` is under a day.
fn writeZoneName(zone: Zone, buf: *[max_zone_name_len]u8) []const u8 {
    if (isPlainZoneName(zone.name)) {
        @memcpy(buf[0..zone.name.len], zone.name);
        return buf[0..zone.name.len];
    }
    const minutes = @abs(zone.offset_s) / std.time.s_per_min;
    buf[0] = if (zone.offset_s < 0) '-' else '+';
    buf[1..3].* = std.fmt.digits2(@intCast(minutes / 60));
    buf[3..5].* = std.fmt.digits2(@intCast(minutes % 60));
    return buf[0..5];
}

fn isPlainZoneName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_zone_name_len) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '+' and byte != '-') return false;
    }
    return true;
}

/// C `struct tm` as macOS, glibc, and musl lay it out. wasi-libc adds a
/// trailing field, so WASI builds never pass this to the C library.
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

extern "c" fn localtime_r(timer: *const std.c.time_t, result: *Tm) ?*Tm;

/// Windows time-zone conversion. Compiled only for Windows; other targets
/// keep the C library path below and never reference these imports.
const windows_zone = if (builtin.target.os.tag == .windows) struct {
    const DWORD = std.os.windows.DWORD;
    const BOOL = std.os.windows.BOOL;
    const LONG = i32;
    const WORD = u16;
    const invalid_zone: DWORD = 0xffffffff;

    const SystemTime = extern struct {
        year: WORD,
        month: WORD,
        day_of_week: WORD,
        day: WORD,
        hour: WORD,
        minute: WORD,
        second: WORD,
        milliseconds: WORD,
    };

    const FileTime = extern struct {
        low: DWORD,
        high: DWORD,
    };

    const TimeZoneInformation = extern struct {
        bias: LONG,
        standard_name: [32]u16,
        standard_date: SystemTime,
        standard_bias: LONG,
        daylight_name: [32]u16,
        daylight_date: SystemTime,
        daylight_bias: LONG,
    };

    extern "kernel32" fn GetTimeZoneInformation(info: *TimeZoneInformation) callconv(.winapi) DWORD;
    extern "kernel32" fn SystemTimeToFileTime(st: *const SystemTime, ft: *FileTime) callconv(.winapi) BOOL;
    extern "kernel32" fn FileTimeToSystemTime(ft: *const FileTime, st: *SystemTime) callconv(.winapi) BOOL;
    extern "kernel32" fn SystemTimeToTzSpecificLocalTime(
        tzi: *const TimeZoneInformation,
        universal: *const SystemTime,
        local_time: *SystemTime,
    ) callconv(.winapi) BOOL;

    /// 100-nanosecond ticks from 1601-01-01 to the Unix epoch.
    const unix_epoch_ticks: u64 = 11_644_473_600 * 10_000_000;

    fn succeeded(value: BOOL) bool {
        return @backingInt(value) != 0;
    }

    fn fileTimeFromEpoch(epoch_s: i64) ?FileTime {
        if (epoch_s < 0) return null;
        const ticks = unix_epoch_ticks + @as(u64, @intCast(epoch_s)) * 10_000_000;
        return .{
            .low = @truncate(ticks),
            .high = @truncate(ticks >> 32),
        };
    }

    fn epochFromSystemTime(st: SystemTime) ?i64 {
        var ft: FileTime = undefined;
        if (!succeeded(SystemTimeToFileTime(&st, &ft))) return null;
        const ticks = (@as(u64, ft.high) << 32) | ft.low;
        if (ticks < unix_epoch_ticks) return null;
        return @intCast((ticks - unix_epoch_ticks) / 10_000_000);
    }

    /// Offset of the system zone at `epoch_s`. The name stays empty so the
    /// reading prints `+HHMM`; Windows zone names are long localized strings,
    /// not the short abbreviations the C library returns.
    pub fn at(epoch_s: i64) Zone {
        var info: TimeZoneInformation = std.mem.zeroes(TimeZoneInformation);
        if (GetTimeZoneInformation(&info) == invalid_zone) return .utc;
        const utc_ft = fileTimeFromEpoch(epoch_s) orelse return .utc;
        var utc_st: SystemTime = undefined;
        if (!succeeded(FileTimeToSystemTime(&utc_ft, &utc_st))) return .utc;
        var local_st: SystemTime = undefined;
        if (!succeeded(SystemTimeToTzSpecificLocalTime(&info, &utc_st, &local_st))) return .utc;
        const local_epoch = epochFromSystemTime(local_st) orelse return .utc;
        const offset_s = std.math.cast(i32, local_epoch - epoch_s) orelse return .utc;
        return .{ .offset_s = offset_s, .name = "" };
    }
} else struct {
    pub fn at(_: i64) Zone {
        return .utc;
    }
};

/// The local zone in effect at `epoch_s`, or UTC when it cannot be read.
/// WASI has no time zone data, so it reads UTC. macOS and Linux ask the C
/// library, and the name borrows C library storage, so `local` copies it
/// into its reading straight away. Windows asks the system time zone.
fn localZoneAt(epoch_s: i64) Zone {
    if (builtin.is_test) return test_zone;
    if (comptime builtin.target.os.tag == .windows) return windows_zone.at(epoch_s);
    if (!builtin.link_libc or builtin.target.os.tag == .wasi) return .utc;
    const timer = std.math.cast(std.c.time_t, epoch_s) orelse return .utc;
    var tm: Tm = undefined;
    if (localtime_r(&timer, &tm) == null) return .utc;
    const offset_s = std.math.cast(i32, tm.gmtoff) orelse return .utc;
    return .{
        .offset_s = offset_s,
        .name = if (tm.zone) |name| std.mem.span(name) else "",
    };
}

const ist: Zone = .{ .offset_s = 5 * 3600 + 30 * 60, .name = "IST" };

fn expectReading(expected: []const u8, reading: ?Reading) !void {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(expected, try std.mem.print(&buf, "{f}", .{reading.?}));
}

test "local time reads a timestamp in the given zone" {
    try expectReading("2024-01-02 03:04:05.006 UTC", inZone(1_704_164_645_006, .utc));
    // East of UTC rolls the clock forward.
    try expectReading("2024-01-02 08:34:05.006 IST", inZone(1_704_164_645_006, ist));
    // West of UTC crosses back into the previous day and year.
    try expectReading(
        "2023-12-31 22:04:05.006 EST",
        inZone(1_704_078_245_006, .{ .offset_s = -5 * 3600, .name = "EST" }),
    );
}

test "local time falls back to UTC when the zone cannot apply" {
    // Shifting back from the epoch would leave the calendar range.
    try expectReading("1970-01-01 00:00:00.002 UTC", inZone(2, .{ .offset_s = -7 * 3600, .name = "PDT" }));
    try expectReading(
        "2024-01-02 03:04:05.006 UTC",
        inZone(1_704_164_645_006, .{ .offset_s = std.time.s_per_day, .name = "BAD" }),
    );
    try std.testing.expect(inZone(-1, .utc) == null);
    try std.testing.expect(inZone(max_timestamp_ms + 1, .utc) == null);
    try std.testing.expect(local(-1) == null);
    try std.testing.expect(local(max_timestamp_ms + 1) == null);
}

test "windows system zone offset matches the system time zone" {
    if (comptime builtin.target.os.tag != .windows) return;
    const epoch_s: i64 = 1_704_164_645;
    const zone = windows_zone.at(epoch_s);
    try std.testing.expect(zone.offset_s > -std.time.s_per_day);
    try std.testing.expect(zone.offset_s < std.time.s_per_day);
    try std.testing.expectEqualStrings("", zone.name);

    const script = try std.testing.allocator.print(
        "$utc = [datetime]::new(1970,1,1,0,0,0,[datetimekind]::Utc).AddSeconds({d}); [int][TimeZoneInfo]::Local.GetUtcOffset($utc).TotalSeconds",
        .{epoch_s},
    );
    defer std.testing.allocator.free(script);
    const result = try std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "powershell", "-NoProfile", "-Command", script },
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(1024),
    });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    const reported = std.mem.trim(u8, result.stdout, " \t\r\n");
    const expected = try std.fmt.parseInt(i32, reported, 10);
    try std.testing.expectEqual(expected, zone.offset_s);
}

test "local time shows a zone without a plain name as its offset" {
    try expectReading("2024-01-02 08:49:05.006 +0545", inZone(1_704_164_645_006, .{
        .offset_s = 5 * 3600 + 45 * 60,
        .name = "+0545",
    }));
    try expectReading("2024-01-02 08:34:05.006 +0530", inZone(1_704_164_645_006, .{
        .offset_s = ist.offset_s,
        .name = "",
    }));
    try expectReading("2024-01-01 17:34:05.006 -0930", inZone(1_704_164_645_006, .{
        .offset_s = -(9 * 3600 + 30 * 60),
        .name = "\x1b[2J",
    }));
    try expectReading("2024-01-02 03:04:05.006 +0000", inZone(1_704_164_645_006, .{
        .offset_s = 0,
        .name = "ABCDEFGHIJK",
    }));
}

test "local time follows the test zone" {
    try expectReading("2024-01-02 03:04:05.006 UTC", local(1_704_164_645_006));
    test_zone = ist;
    defer test_zone = .utc;
    try expectReading("2024-01-02 08:34:05.006 IST", local(1_704_164_645_006));
}
