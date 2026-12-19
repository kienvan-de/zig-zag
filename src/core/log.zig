// Copyright 2025 kienvan.de
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Logging Facade
//!
//! Thin interface for structured logging. Core modules call `err`, `warn`,
//! `info`, `debug` without knowing the backend. The wrapper injects a
//! concrete sink via `setSink()` at startup.
//!
//! Default sink writes to stderr — works with zero configuration.
//!
//! Two sink flavours exist: `setSink` receives the fully formatted line only;
//! `setLevelSink` additionally receives the log level, so consumers can map it
//! to their own logging backend without parsing the text.

const std = @import("std");
const time = @import("time.zig");

/// Sink function signature — receives a fully-formatted log line (with trailing newline).
pub const SinkFn = *const fn ([]const u8) void;

/// Sink that also receives the level of the message. The message is the same
/// fully-formatted line (`[timestamp] [level] text\n`) a `SinkFn` gets.
pub const LevelSinkFn = *const fn (level: std.log.Level, msg: []const u8) void;

/// Pluggable sink — set by the wrapper during init.
var sink: SinkFn = &stderrSink;

/// Optional level-aware sink; takes precedence over `sink` when set.
var level_sink: ?LevelSinkFn = null;

/// Current log level filter.
var log_level: std.log.Level = .info;

// ============================================================================
// Configuration
// ============================================================================

/// Register a log sink (called by the wrapper at startup).
/// Replaces any sink registered with `setLevelSink`.
pub fn setSink(s: SinkFn) void {
    sink = s;
    level_sink = null;
}

/// Register a level-aware log sink. Replaces any sink registered with `setSink`.
pub fn setLevelSink(s: LevelSinkFn) void {
    level_sink = s;
}

/// Reset to the default stderr sink.
pub fn resetSink() void {
    sink = &stderrSink;
    level_sink = null;
}

/// Set the minimum log level.
pub fn setLevel(level: std.log.Level) void {
    log_level = level;
}

// ============================================================================
// Public logging functions
// ============================================================================

pub fn err(comptime format: []const u8, args: anytype) void {
    logImpl(.err, .default, format, args);
}

pub fn warn(comptime format: []const u8, args: anytype) void {
    logImpl(.warn, .default, format, args);
}

pub fn info(comptime format: []const u8, args: anytype) void {
    logImpl(.info, .default, format, args);
}

pub fn debug(comptime format: []const u8, args: anytype) void {
    logImpl(.debug, .default, format, args);
}

// ============================================================================
// Scoped logging
// ============================================================================

pub fn scoped(comptime scope: @TypeOf(.enum_literal)) type {
    return struct {
        pub fn err(comptime format: []const u8, args: anytype) void {
            logImpl(.err, scope, format, args);
        }

        pub fn warn(comptime format: []const u8, args: anytype) void {
            logImpl(.warn, scope, format, args);
        }

        pub fn info(comptime format: []const u8, args: anytype) void {
            logImpl(.info, scope, format, args);
        }

        pub fn debug(comptime format: []const u8, args: anytype) void {
            logImpl(.debug, scope, format, args);
        }
    };
}

// ============================================================================
// Internal
// ============================================================================

/// Core logging function — level check, format to stack buffer, call sink.
fn logImpl(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    if (@intFromEnum(level) > @intFromEnum(log_level)) {
        return;
    }

    const level_txt = comptime level.asText();
    const scope_prefix = comptime if (scope == .default) "" else "(" ++ @tagName(scope) ++ ") ";

    var ts_buf: [32]u8 = undefined;
    const timestamp = getTimestamp(&ts_buf);

    var buf: [line_capacity]u8 = undefined;
    const msg = formatLine(&buf, "[{s}] [{s}] {s}" ++ format ++ "\n", .{ timestamp, level_txt, scope_prefix } ++ args);

    if (level_sink) |ls| {
        ls(level, msg);
    } else {
        sink(msg);
    }
}

/// Capacity of the stack buffer a log line is formatted into.
const line_capacity = 4096;

const truncation_marker = "[truncated]\n";

/// Format a log line into `buf`. If it does not fit, the line is cut and ends
/// with `truncation_marker`; the returned slice never exceeds `buf.len` and only
/// covers bytes that were actually written.
fn formatLine(buf: []u8, comptime format: []const u8, args: anytype) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print(format, args) catch {
        // Message too long — keep the prefix that fit, then the marker.
        const kept = @min(w.buffered().len, buf.len - truncation_marker.len);
        @memcpy(buf[kept..][0..truncation_marker.len], truncation_marker);
        return buf[0 .. kept + truncation_marker.len];
    };
    return w.buffered();
}

/// Default sink — write to stderr.
fn stderrSink(msg: []const u8) void {
    const t = @import("time.zig");
    std.Io.File.stderr().writeStreamingAll(t.io(), msg) catch {};
}

/// Get current timestamp as formatted string.
fn getTimestamp(buf: []u8) []const u8 {
    const ts = time.timestamp();
    const epoch_secs: u64 = @intCast(ts);

    const epoch_day = epoch_secs / 86400;
    const day_secs = epoch_secs % 86400;

    const hours = day_secs / 3600;
    const minutes = (day_secs % 3600) / 60;
    const seconds = day_secs % 60;

    var days = epoch_day;
    var year: u32 = 1970;

    while (true) {
        const days_in_year: u64 = if (isLeapYear(year)) 366 else 365;
        if (days < days_in_year) break;
        days -= days_in_year;
        year += 1;
    }

    const is_leap = isLeapYear(year);
    const days_in_months = if (is_leap)
        [_]u8{ 31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
    else
        [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };

    var month: u8 = 1;
    for (days_in_months) |dim| {
        if (days < dim) break;
        days -= dim;
        month += 1;
    }
    const day: u8 = @intCast(days + 1);

    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        year,
        month,
        day,
        hours,
        minutes,
        seconds,
    }) catch "????-??-?? ??:??:??";
}

fn isLeapYear(year: u32) bool {
    return (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
}

// ============================================================================
// Tests
// ============================================================================

const Capture = struct {
    var level: ?std.log.Level = null;
    var buf: [line_capacity + 64]u8 = undefined;
    var len: usize = 0;
    var calls: usize = 0;

    fn levelSink(l: std.log.Level, msg: []const u8) void {
        level = l;
        len = @min(msg.len, buf.len);
        @memcpy(buf[0..len], msg[0..len]);
        calls += 1;
    }

    fn plainSink(msg: []const u8) void {
        level = null;
        len = @min(msg.len, buf.len);
        @memcpy(buf[0..len], msg[0..len]);
        calls += 1;
    }

    fn reset() void {
        level = null;
        len = 0;
        calls = 0;
    }

    fn text() []const u8 {
        return buf[0..len];
    }
};

test "level sink receives the message level" {
    defer resetSink();
    Capture.reset();
    setLevelSink(&Capture.levelSink);

    warn("hello {d}", .{42});

    try std.testing.expectEqual(@as(usize, 1), Capture.calls);
    try std.testing.expectEqual(std.log.Level.warn, Capture.level.?);
    try std.testing.expect(std.mem.endsWith(u8, Capture.text(), "hello 42\n"));
    try std.testing.expect(std.mem.indexOf(u8, Capture.text(), "[warning]") != null);
}

test "level filter applies to the level sink" {
    defer resetSink();
    Capture.reset();
    setLevelSink(&Capture.levelSink);

    debug("filtered out at info level", .{});
    try std.testing.expectEqual(@as(usize, 0), Capture.calls);
}

test "setSink replaces a previously registered level sink" {
    defer resetSink();
    Capture.reset();
    setLevelSink(&Capture.levelSink);
    setSink(&Capture.plainSink);

    err("boom", .{});
    try std.testing.expectEqual(@as(?std.log.Level, null), Capture.level); // plain sink ran
    try std.testing.expectEqual(@as(usize, 1), Capture.calls);
}

test "formatLine returns the full line when it fits" {
    var buf: [64]u8 = undefined;
    const line = formatLine(&buf, "a={d}\n", .{7});
    try std.testing.expectEqualStrings("a=7\n", line);
}

test "formatLine truncates oversize messages to the written prefix plus marker" {
    var buf: [32]u8 = undefined;
    const long: [100]u8 = @splat('x');
    const line = formatLine(&buf, "{s}\n", .{@as([]const u8, &long)});

    try std.testing.expect(line.len <= buf.len);
    try std.testing.expect(std.mem.endsWith(u8, line, truncation_marker));
    // everything before the marker is real message content
    const prefix = line[0 .. line.len - truncation_marker.len];
    try std.testing.expect(prefix.len > 0);
    for (prefix) |ch| try std.testing.expectEqual(@as(u8, 'x'), ch);
}

test "oversize log message reaches the sink truncated, not as the whole buffer" {
    defer resetSink();
    Capture.reset();
    setLevelSink(&Capture.levelSink);

    const long: [line_capacity * 2]u8 = @splat('y');
    info("{s}", .{@as([]const u8, &long)});

    try std.testing.expectEqual(@as(usize, 1), Capture.calls);
    try std.testing.expect(Capture.len <= line_capacity);
    try std.testing.expect(std.mem.endsWith(u8, Capture.text(), truncation_marker));
    // The line starts with the "[timestamp] [info] " header (no undefined bytes).
    try std.testing.expect(Capture.text()[0] == '[');
    try std.testing.expect(std.mem.indexOf(u8, Capture.text(), "[info] yyyy") != null);
}
