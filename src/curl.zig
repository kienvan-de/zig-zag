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

//! curl-backed HTTP transport for the shipped server.
//!
//! Some identity providers (SAP IAS) send a TLS client-certificate request during
//! the handshake that the Zig standard library cannot answer, so the OIDC/OAuth
//! calls of the HAI provider are performed by shelling out to `curl`.
//!
//! Implements `core.transport.Transport`; core only builds a request and asks for
//! the response, it does not know curl exists. Register with `install()` at startup.
//! Also finds the curl executable (`resolveCurl`): the dylib may run with an empty
//! or stripped environment where $PATH lacks /usr/bin, so bare "curl" can fail.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("zag-core");
const fs = @import("fs.zig");
const transport = core.transport;
const log = core.log;
const time = core.time;

const Allocator = std.mem.Allocator;
const posix = std.posix;

pub const CurlError = error{
    ToolNotFound,
    CurlFailed,
    OutOfMemory,
};

const max_output_bytes = 10 * 1024 * 1024;
const max_stderr_bytes = 64 * 1024;

const curl_transport = transport.Transport{ .request = request };

/// Register curl as the transport core uses for TLS-constrained endpoints.
pub fn install() void {
    transport.setTransport(&curl_transport);
}

/// `core.transport.Transport.request` implementation.
fn request(allocator: Allocator, req: transport.Request) anyerror!transport.Response {
    const curl_path = try resolveCurl(allocator);
    defer allocator.free(curl_path);
    return run(allocator, curl_path, req);
}

/// Perform `req` with the curl binary at `curl_path`.
fn run(allocator: Allocator, curl_path: []const u8, req: transport.Request) CurlError!transport.Response {
    // Build curl command
    // -s: silent (no progress)
    // -S: show errors
    // -w '\n%{http_code}': append status code after body
    // -X: method
    var args = std.ArrayList([]const u8).empty;
    defer args.deinit(allocator);

    // Base arguments
    args.appendSlice(allocator, &[_][]const u8{
        curl_path,
        "-s",
        "-S",
        "-w",
        "\n%{http_code}",
        "-X",
        req.method,
    }) catch return error.OutOfMemory;

    // Add headers
    var header_strings = std.ArrayList([]const u8).empty;
    defer {
        for (header_strings.items) |s| allocator.free(s);
        header_strings.deinit(allocator);
    }

    for (req.headers) |header| {
        const header_str = std.fmt.allocPrint(allocator, "{s}: {s}", .{ header.name, header.value }) catch return error.OutOfMemory;
        header_strings.append(allocator, header_str) catch {
            allocator.free(header_str);
            return error.OutOfMemory;
        };
        args.appendSlice(allocator, &[_][]const u8{ "-H", header_str }) catch return error.OutOfMemory;
    }

    // Add body if present
    if (req.body) |b| {
        args.appendSlice(allocator, &[_][]const u8{ "-d", b }) catch return error.OutOfMemory;
    }

    // Add URL last
    args.append(allocator, req.url) catch return error.OutOfMemory;

    log.debug("curl: {s} {f}", .{ req.method, core.redact.url(req.url) });

    // Execute curl
    const io = time.io();
    var child = std.process.spawn(io, .{
        .argv = args.items,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| {
        log.err("Failed to spawn curl: {}", .{err});
        return error.ToolNotFound;
    };

    // Read output
    const output = if (child.stdout) |f| readPipe(allocator, f.handle, max_output_bytes) catch |err| {
        log.err("Failed to read curl output: {}", .{err});
        _ = child.wait(io) catch {};
        return error.CurlFailed;
    } else null;
    errdefer if (output) |o| allocator.free(o);

    const stderr_output = if (child.stderr) |f| readPipe(allocator, f.handle, max_stderr_bytes) catch null else null;
    defer if (stderr_output) |s| allocator.free(s);

    const result = child.wait(io) catch |err| {
        log.err("Failed to wait for curl: {}", .{err});
        return error.CurlFailed;
    };

    switch (result) {
        .exited => |code| {
            if (code != 0) {
                log.err("curl failed with exit code {}: {s}", .{ code, stderr_output orelse "(no stderr)" });
                return error.CurlFailed;
            }
        },
        else => {
            log.err("curl terminated abnormally: {s}", .{stderr_output orelse "(no stderr)"});
            return error.CurlFailed;
        },
    }

    // Parse output: body + newline + status_code
    // Find last newline which separates body from status code
    const output_data = output orelse return error.CurlFailed;
    const last_newline = std.mem.lastIndexOf(u8, output_data, "\n") orelse {
        log.err("Invalid curl output format (no newline)", .{});
        return error.CurlFailed;
    };

    const body_part = output_data[0..last_newline];
    const status_str = output_data[last_newline + 1 ..];

    const status_code = std.fmt.parseInt(u10, status_str, 10) catch {
        log.err("Invalid curl status code: {s}", .{status_str});
        return error.CurlFailed;
    };

    // Duplicate body since we need to free the full output
    const body_copy = allocator.dupe(u8, body_part) catch return error.OutOfMemory;
    allocator.free(output_data);

    return .{
        .allocator = allocator,
        .status = @fromBackingInt(@intCast(status_code)),
        .body = body_copy,
    };
}

/// Read a child-process pipe to EOF (up to `max_bytes`).
fn readPipe(allocator: Allocator, fd: posix.fd_t, max_bytes: usize) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (result.items.len < max_bytes) {
        const n = posix.read(fd, &buf) catch |err| {
            if (err == error.WouldBlock) continue;
            return error.ReadFailed;
        };
        if (n == 0) break;
        try result.appendSlice(allocator, buf[0..n]);
    }
    return result.toOwnedSlice(allocator);
}

// ============================================================================
// Locating the curl executable
// ============================================================================

const CURL_CANDIDATES: []const []const u8 = switch (builtin.os.tag) {
    .windows => &.{
        "C:\\Windows\\System32\\curl.exe", // inbox since Windows 10 1803
        "C:\\Program Files\\Git\\mingw64\\bin\\curl.exe", // Git for Windows
        "C:\\ProgramData\\chocolatey\\bin\\curl.exe",
    },
    else => &.{
        "/usr/bin/curl",
        "/usr/local/bin/curl",
        "/opt/homebrew/bin/curl",
    },
};

/// Allocator-owned path of the curl executable.
pub fn resolveCurl(allocator: Allocator) CurlError![]const u8 {
    return resolveToolPath(allocator, "curl", CURL_CANDIDATES);
}

/// Probe `candidates` in order and return an allocator-owned copy of the first
/// path that exists. Logs all tried paths on failure.
fn resolveToolPath(
    allocator: Allocator,
    name: []const u8,
    candidates: []const []const u8,
) CurlError![]const u8 {
    for (candidates) |path| {
        const f = fs.cwd().openFile(path, .{}) catch continue;
        f.close();
        return allocator.dupe(u8, path) catch return error.OutOfMemory;
    }
    log.warn("{s} not found; tried: {s}", .{ name, candidates[0] });
    for (candidates[1..]) |path| log.warn("  {s}", .{path});
    return error.ToolNotFound;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

extern "c" fn chmod(path: [*:0]const u8, mode: std.c.mode_t) c_int;

/// Write an executable shell script standing in for curl. Returns its path in `buf`.
fn writeFakeCurl(buf: []u8, name: []const u8, script: []const u8) ![:0]const u8 {
    const slice = try std.fmt.bufPrint(buf, "/tmp/zag-fake-curl-{d}-{s}", .{ std.c.getpid(), name });
    if (slice.len >= buf.len) return error.NoSpaceLeft;
    buf[slice.len] = 0;
    const path: [:0]const u8 = buf[0..slice.len :0];
    try fs.atomicWriteFile(path, script);
    if (chmod(path.ptr, 0o755) != 0) return error.ChmodFailed;
    return path;
}

test "run builds the expected curl command line and parses body + status" {
    var path_buf: [fs.max_path_bytes]u8 = undefined;
    // Echo every argument in brackets, then the status code after a newline.
    const path = try writeFakeCurl(&path_buf, "echo",
        \\#!/bin/sh
        \\printf 'args:'
        \\for a in "$@"; do printf '[%s]' "$a"; done
        \\printf '\n201'
        \\
    );
    defer fs.cwd().deleteFile(path) catch {};

    const headers = [_]std.http.Header{
        .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
        .{ .name = "Accept", .value = "application/json" },
    };
    var response = try run(testing.allocator, path, .{
        .method = "POST",
        .url = "https://idp.example/token",
        .headers = &headers,
        .body = "grant_type=authorization_code&code=abc",
    });
    defer response.deinit();

    try testing.expectEqual(std.http.Status.created, response.status);
    try testing.expectEqualStrings(
        "args:[-s][-S][-w][\n%{http_code}][-X][POST]" ++
            "[-H][Content-Type: application/x-www-form-urlencoded][-H][Accept: application/json]" ++
            "[-d][grant_type=authorization_code&code=abc][https://idp.example/token]",
        response.body,
    );
}

test "run without body or headers sends a bare GET" {
    var path_buf: [fs.max_path_bytes]u8 = undefined;
    const path = try writeFakeCurl(&path_buf, "get",
        \\#!/bin/sh
        \\printf 'args:'
        \\for a in "$@"; do printf '[%s]' "$a"; done
        \\printf '\n200'
        \\
    );
    defer fs.cwd().deleteFile(path) catch {};

    var response = try run(testing.allocator, path, .{ .method = "GET", .url = "https://idp.example/.well-known", .headers = &.{} });
    defer response.deinit();
    try testing.expectEqual(std.http.Status.ok, response.status);
    try testing.expectEqualStrings("args:[-s][-S][-w][\n%{http_code}][-X][GET][https://idp.example/.well-known]", response.body);
}

test "a non-zero curl exit is CurlFailed; a missing binary is ToolNotFound" {
    var path_buf: [fs.max_path_bytes]u8 = undefined;
    const path = try writeFakeCurl(&path_buf, "fail",
        \\#!/bin/sh
        \\echo 'curl: (60) SSL certificate problem' >&2
        \\exit 60
        \\
    );
    defer fs.cwd().deleteFile(path) catch {};

    const req = transport.Request{ .method = "GET", .url = "https://idp.example", .headers = &.{} };
    try testing.expectError(error.CurlFailed, run(testing.allocator, path, req));
    try testing.expectError(error.ToolNotFound, run(testing.allocator, "/nonexistent-zag-dir/curl", req));
}

test "garbled curl output (no status line) is CurlFailed" {
    var path_buf: [fs.max_path_bytes]u8 = undefined;
    const path = try writeFakeCurl(&path_buf, "garbled",
        \\#!/bin/sh
        \\printf 'no newline at all'
        \\
    );
    defer fs.cwd().deleteFile(path) catch {};

    const req = transport.Request{ .method = "GET", .url = "https://idp.example", .headers = &.{} };
    try testing.expectError(error.CurlFailed, run(testing.allocator, path, req));
}

test "resolveToolPath returns the first existing candidate, errors when none exist" {
    const found = try resolveToolPath(testing.allocator, "sh", &.{ "/nonexistent-zag-dir/x", "/bin/sh", "/usr/bin/env" });
    defer testing.allocator.free(found);
    try testing.expectEqualStrings("/bin/sh", found);

    try testing.expectError(
        error.ToolNotFound,
        resolveToolPath(testing.allocator, "nothing", &.{ "/nonexistent-zag-dir/a", "/nonexistent-zag-dir/b" }),
    );
}

test "installed curl transport is reachable through core's Client" {
    // No real curl call: only check the registration wiring and the not-found path.
    install();
    defer transport.setTransport(null);
    var client = transport.Client.init(testing.allocator);
    // Whether curl exists on this machine or not, the call must not crash; a request to
    // an invalid URL ends in a TransportFailed (curl error) or a non-ok status.
    var response = client.getJson("http://127.0.0.1:1/", &.{}) catch |err| {
        try testing.expectEqual(error.TransportFailed, err);
        return;
    };
    response.deinit();
}
