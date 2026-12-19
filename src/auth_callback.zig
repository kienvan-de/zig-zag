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

//! OAuth authorizer for the shipped server — opens the system browser and runs a
//! lightweight local HTTP listener that receives the authorization redirect.
//!
//! Implements `core.auth.authorizer`: core builds the PKCE pair, `state` and
//! authorization URL and asks for the `code`; core knows nothing about browsers
//! or listeners. Register with `install()` at startup.
//!
//! Features:
//! - Configurable port and path (taken from the authorization request)
//! - State validation (CSRF protection; core verifies it again)
//! - Auto-timeout
//! - Success / error HTML pages (`templates/callback_*.html`)
//! - Browser opener utility

const std = @import("std");
const builtin = @import("builtin");
const core = @import("zag-core");
const time = core.time;
const net = core.net;
const log = core.log;
const authorizer = core.auth.authorizer;
const templates = @import("templates/mod.zig");
const Allocator = std.mem.Allocator;

/// Register this module as the consumer-supplied authorizer for core.
pub fn install() void {
    authorizer.setAuthorizer(&authorize);
}

/// `core.auth.authorizer.Authorizer` implementation: open the browser, wait for
/// the redirect, return `code` and `state`.
fn authorize(allocator: Allocator, request: authorizer.AuthorizationRequest) anyerror!authorizer.AuthorizationResponse {
    try openBrowser(request.auth_url);

    const result = try waitForCallback(allocator, .{
        .port = request.redirect_port,
        .path = request.redirect_path,
        .expected_state = request.expected_state,
        .timeout_ms = request.timeout_ms,
        .success_html = templates.callback_success,
        .error_html_template = templates.callback_error,
    });
    // Hand ownership of the duplicated strings to core.
    return .{ .code = result.code, .state = result.state };
}

// ============================================================================
// Types
// ============================================================================

/// Configuration for the callback server
pub const CallbackConfig = struct {
    port: u16,
    path: []const u8,
    expected_state: []const u8,
    timeout_ms: u64 = 120_000, // 2 minutes default
    /// How long to wait for a connected client to send its request. Browsers
    /// often open speculative connections that stay silent; those are dropped
    /// after this long so the listener can serve the real redirect.
    read_timeout_ms: u64 = 5_000,
    /// HTML served on successful callback. Defaults to a minimal inline page.
    success_html: []const u8 = SUCCESS_HTML,
    /// HTML template served on error. Must contain a {s} placeholder for the
    /// error message. Defaults to a minimal inline page.
    error_html_template: []const u8 = ERROR_HTML_TEMPLATE,
};

/// Result from OAuth callback
pub const CallbackResult = struct {
    code: []u8,
    state: []u8,

    pub fn deinit(self: *CallbackResult, allocator: Allocator) void {
        allocator.free(self.code);
        allocator.free(self.state);
        self.* = undefined;
    }
};

// ============================================================================
// Errors
// ============================================================================

/// Callback server errors
pub const CallbackError = error{
    Timeout,
    StateMismatch,
    MissingCode,
    MissingState,
    ListenerError,
    BrowserOpenFailed,
};

// ============================================================================
// Constants
// ============================================================================

const SUCCESS_HTML =
    \\<!DOCTYPE html>
    \\<html>
    \\<head>
    \\  <title>Authentication Successful</title>
    \\  <style>
    \\    body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; text-align: center; padding: 50px; }
    \\    h1 { color: #4CAF50; }
    \\  </style>
    \\</head>
    \\<body>
    \\  <h1>✓ Authentication Successful</h1>
    \\  <p>You can close this window and return to the application.</p>
    \\</body>
    \\</html>
;

const ERROR_HTML_TEMPLATE =
    \\<!DOCTYPE html>
    \\<html>
    \\<head>
    \\  <title>Authentication Failed</title>
    \\  <style>
    \\    body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; text-align: center; padding: 50px; }
    \\    h1 { color: #f44336; }
    \\  </style>
    \\</head>
    \\<body>
    \\  <h1>✗ Authentication Failed</h1>
    \\  <p>{s}</p>
    \\</body>
    \\</html>
;

// ============================================================================
// Public Functions
// ============================================================================

/// Wait for OAuth callback on the specified port/path.
/// Blocks until the callback is received or `config.timeout_ms` has passed
/// (`error.Timeout`). Both waiting for a connection and waiting for a connected
/// client to send its request are time-limited, so a login the user never
/// completes (or a silent connection) cannot block the thread forever.
pub fn waitForCallback(allocator: Allocator, config: CallbackConfig) !CallbackResult {
    log.info("Starting callback server on port {d}, path: {s}", .{ config.port, config.path });

    // Create server address and listen
    var server = net.TcpServer.listen("127.0.0.1", config.port, .{
        .reuse_address = true,
    }) catch return error.ListenerError;
    defer server.deinit();

    // Calculate timeout
    const timeout_ns: i128 = @as(i128, config.timeout_ms) * std.time.ns_per_ms;
    const deadline = time.nanoTimestamp() + timeout_ns;

    log.info("Waiting for OAuth callback (timeout: {d}ms)...", .{config.timeout_ms});

    // Accept loop with timeout
    while (true) {
        // Wait (at most until the deadline) for a client to connect
        const remaining_ms = remainingMs(deadline);
        const connect_ready = pollReadable(server.server.socket.handle, remaining_ms) catch |err| {
            log.err("Callback server poll error: {}", .{err});
            return error.ListenerError;
        };
        if (!connect_ready) {
            log.err("Callback server timed out after {d}ms", .{config.timeout_ms});
            return error.Timeout;
        }

        const conn = server.accept() catch |err| {
            if (err == error.WouldBlock) continue;
            log.err("Server accept error: {}", .{err});
            return error.ListenerError;
        };

        // Handle the connection
        const result = handleConnection(allocator, conn, config);
        conn.close();

        if (result) |callback_result| {
            return callback_result;
        } else |err| {
            // Wrong path, forged state, silent or broken connection: keep waiting.
            // Missing code/state in a request for our path aborts the login.
            if (err != error.MissingCode and err != error.MissingState) {
                continue;
            }
            return err;
        }
    }
}

/// Milliseconds left until `deadline` (nanosecond timestamp), clamped to
/// `[0, maxInt(i32)]` for `poll`.
fn remainingMs(deadline: i128) i32 {
    const left_ns = deadline - time.nanoTimestamp();
    if (left_ns <= 0) return 0;
    const left_ms = @divTrunc(left_ns, std.time.ns_per_ms) + 1;
    return @intCast(@min(left_ms, std.math.maxInt(i32)));
}

/// Wait until `handle` is readable (a connection is pending / data arrived), at
/// most `timeout_ms`. Returns false on timeout.
fn pollReadable(handle: std.posix.fd_t, timeout_ms: i32) !bool {
    var fds = [1]std.posix.pollfd{.{ .fd = handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = try std.posix.poll(&fds, timeout_ms);
    return ready > 0;
}

/// Open URL in default browser using the platform-appropriate command.
pub fn openBrowser(url: []const u8) !void {
    log.info("Opening browser: {f}", .{core.redact.url(url)});

    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "open", url },
        .linux => &.{ "xdg-open", url },
        .windows => &.{ "cmd.exe", "/c", "start", url },
        else => return error.BrowserOpenFailed,
    };

    const io = time.io();
    var child = std.process.spawn(io, .{
        .argv = argv,
    }) catch {
        log.err("Failed to open browser", .{});
        return error.BrowserOpenFailed;
    };

    const result = child.wait(io) catch {
        log.err("Failed to wait for browser open command", .{});
        return error.BrowserOpenFailed;
    };

    switch (result) {
        .exited => |code| {
            if (code != 0) {
                log.err("Browser open command failed with code: {d}", .{code});
                return error.BrowserOpenFailed;
            }
        },
        else => {
            log.err("Browser open command terminated abnormally", .{});
            return error.BrowserOpenFailed;
        },
    }
}

// ============================================================================
// Private Helpers
// ============================================================================

/// Handle incoming HTTP connection
fn handleConnection(
    allocator: Allocator,
    stream: net.Connection,
    config: CallbackConfig,
) !CallbackResult {
    // Don't let a silent client (e.g. a browser's speculative connection) block us:
    // drop it after read_timeout_ms and go back to waiting for the real redirect.
    const readable = pollReadable(stream.handle, @intCast(@min(config.read_timeout_ms, std.math.maxInt(i32)))) catch false;
    if (!readable) {
        log.debug("Callback connection sent nothing within {d}ms, dropping it", .{config.read_timeout_ms});
        return error.ListenerError;
    }

    // Read HTTP request (simple parsing - just need the first line)
    var buf: [4096]u8 = undefined;
    const n = stream.read(&buf) catch |err| {
        log.debug("Failed to read HTTP request: {}", .{err});
        return error.ListenerError;
    };

    if (n == 0) {
        return error.ListenerError;
    }

    const request_data = buf[0..n];

    // Parse first line: "GET /path?query HTTP/1.1"
    const first_line_end = std.mem.indexOf(u8, request_data, "\r\n") orelse std.mem.indexOf(u8, request_data, "\n") orelse {
        try sendResponseRaw(stream, "400 Bad Request", "Bad Request");
        return error.ListenerError;
    };

    const first_line = request_data[0..first_line_end];

    // Extract target (path + query)
    var parts = std.mem.splitScalar(u8, first_line, ' ');
    _ = parts.next(); // Skip method (GET)
    const target = parts.next() orelse {
        try sendResponseRaw(stream, "400 Bad Request", "Bad Request");
        return error.ListenerError;
    };

    // Check if this is the expected path
    if (!std.mem.startsWith(u8, target, config.path)) {
        // Not our callback path, send 404
        try sendResponseRaw(stream, "404 Not Found", "Not Found");
        return error.ListenerError; // Will continue waiting
    }

    // Parse query parameters
    const query_start = std.mem.indexOf(u8, target, "?") orelse {
        try sendErrorResponseRaw(stream, config.error_html_template, "Missing query parameters");
        return error.MissingCode;
    };

    const query = target[query_start + 1 ..];
    var code: ?[]const u8 = null;
    var state: ?[]const u8 = null;

    var iter = std.mem.splitScalar(u8, query, '&');
    while (iter.next()) |param| {
        if (std.mem.startsWith(u8, param, "code=")) {
            code = param[5..];
        } else if (std.mem.startsWith(u8, param, "state=")) {
            state = param[6..];
        }
    }

    // Validate required parameters
    if (code == null) {
        try sendErrorResponseRaw(stream, config.error_html_template, "Missing authorization code");
        return error.MissingCode;
    }

    if (state == null) {
        try sendErrorResponseRaw(stream, config.error_html_template, "Missing state parameter");
        return error.MissingState;
    }

    // Validate state matches
    if (!std.mem.eql(u8, state.?, config.expected_state)) {
        log.err("State mismatch: expected {s}, got {s}", .{ config.expected_state, state.? });
        try sendErrorResponseRaw(stream, config.error_html_template, "Invalid state parameter (possible CSRF attack)");
        return error.StateMismatch;
    }

    // Success! Send success page
    try sendResponseRaw(stream, "200 OK", config.success_html);

    log.info("OAuth callback received successfully", .{});

    // Return duplicated strings (caller owns them)
    return CallbackResult{
        .code = try allocator.dupe(u8, code.?),
        .state = try allocator.dupe(u8, state.?),
    };
}

/// Send HTTP response (raw)
fn sendResponseRaw(stream: net.Connection, status: []const u8, body: []const u8) !void {
    var response_buf: [8192]u8 = undefined;
    const response = std.fmt.bufPrint(&response_buf, "HTTP/1.1 {s}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, body.len, body }) catch {
        log.err("Failed to format response", .{});
        return error.ListenerError;
    };

    _ = stream.writeAll(response) catch |err| {
        log.err("Failed to send response: {}", .{err});
        return error.ListenerError;
    };
}

/// Send error response with HTML (raw)
fn sendErrorResponseRaw(stream: net.Connection, html_template: []const u8, message: []const u8) !void {
    // Build error HTML manually to avoid format string issues
    var html_buf: [4096]u8 = undefined;
    const prefix =
        \\<!DOCTYPE html>
        \\<html>
        \\<head>
        \\  <title>Authentication Failed</title>
        \\  <style>
        \\    body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; text-align: center; padding: 50px; }
        \\    h1 { color: #f44336; }
        \\  </style>
        \\</head>
        \\<body>
        \\  <h1>✗ Authentication Failed</h1>
        \\  <p>
    ;
    const suffix =
        \\</p>
        \\</body>
        \\</html>
    ;

    // Try substituting {{ERROR_MESSAGE}} in the provided template first
    const placeholder = "{{ERROR_MESSAGE}}";
    if (std.mem.indexOf(u8, html_template, placeholder)) |pos| {
        const before = html_template[0..pos];
        const after = html_template[pos + placeholder.len ..];
        var end: usize = 0;
        if (before.len + message.len + after.len <= html_buf.len) {
            @memcpy(html_buf[end..][0..before.len], before);
            end += before.len;
            @memcpy(html_buf[end..][0..message.len], message);
            end += message.len;
            @memcpy(html_buf[end..][0..after.len], after);
            end += after.len;
            return sendResponseRaw(stream, "400 Bad Request", html_buf[0..end]);
        }
    }

    // Fall back to building from the inline prefix/suffix
    var end: usize = 0;
    if (prefix.len + message.len + suffix.len <= html_buf.len) {
        @memcpy(html_buf[end..][0..prefix.len], prefix);
        end += prefix.len;
        @memcpy(html_buf[end..][0..message.len], message);
        end += message.len;
        @memcpy(html_buf[end..][0..suffix.len], suffix);
        end += suffix.len;
    } else {
        return sendResponseRaw(stream, "400 Bad Request", "Error");
    }

    try sendResponseRaw(stream, "400 Bad Request", html_buf[0..end]);
}

// ============================================================================
// Tests
// ============================================================================

test "CallbackResult deinit frees memory" {
    const allocator = std.testing.allocator;

    var result = CallbackResult{
        .code = try allocator.dupe(u8, "test-code"),
        .state = try allocator.dupe(u8, "test-state"),
    };

    result.deinit(allocator);
    // No memory leak = test passes
}

// ---- loopback tests -------------------------------------------------------

const c = std.c;

/// Send one HTTP request line to 127.0.0.1:`port` after `delay_ms` (runs on a thread).
fn sendRequestLater(port: u16, delay_ms: u64, request: []const u8) void {
    time.sleep(delay_ms * std.time.ns_per_ms);
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return;
    defer _ = c.close(fd);

    var addr = std.mem.zeroes(c.sockaddr.in);
    addr.family = c.AF.INET;
    addr.port = std.mem.nativeToBig(u16, port);
    addr.addr = std.mem.nativeToBig(u32, 0x7f000001);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) return;
    _ = c.write(fd, request.ptr, request.len);
    var buf: [1024]u8 = undefined;
    _ = c.read(fd, &buf, buf.len); // wait for the server's answer before closing
}

test "waitForCallback returns code and state from the redirect" {
    const t = try std.Thread.spawn(.{}, sendRequestLater, .{ @as(u16, 18335), @as(u64, 300), "GET /auth-code?code=abc&state=st-1 HTTP/1.1\r\nHost: localhost\r\n\r\n" });
    defer t.join();

    var result = try waitForCallback(std.testing.allocator, .{
        .port = 18335,
        .path = "/auth-code",
        .expected_state = "st-1",
        .timeout_ms = 5000,
    });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("abc", result.code);
    try std.testing.expectEqualStrings("st-1", result.state);
}

/// A stray request, a forged-state redirect, then the real redirect.
fn sendNoiseThenRedirect(port: u16) void {
    sendRequestLater(port, 200, "GET /favicon.ico HTTP/1.1\r\nHost: localhost\r\n\r\n");
    sendRequestLater(port, 100, "GET /auth-code?code=evil&state=forged HTTP/1.1\r\nHost: localhost\r\n\r\n");
    sendRequestLater(port, 100, "GET /auth-code?code=real&state=st-1 HTTP/1.1\r\nHost: localhost\r\n\r\n");
}

test "waitForCallback ignores other paths and forged states, and keeps waiting for the real redirect" {
    const t = try std.Thread.spawn(.{}, sendNoiseThenRedirect, .{@as(u16, 18337)});
    defer t.join();

    var result = try waitForCallback(std.testing.allocator, .{
        .port = 18337,
        .path = "/auth-code",
        .expected_state = "st-1",
        .timeout_ms = 5000,
    });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("real", result.code);
    try std.testing.expectEqualStrings("st-1", result.state);
}

/// Open a connection to 127.0.0.1:`port`, send nothing, hold it for `hold_ms`.
fn holdSilentConnection(port: u16, hold_ms: u64) void {
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return;
    defer _ = c.close(fd);
    var addr = std.mem.zeroes(c.sockaddr.in);
    addr.family = c.AF.INET;
    addr.port = std.mem.nativeToBig(u16, port);
    addr.addr = std.mem.nativeToBig(u32, 0x7f000001);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) return;
    time.sleep(hold_ms * std.time.ns_per_ms);
}

test "waitForCallback times out when nobody connects, and releases the port" {
    const started = time.nanoTimestamp();
    try std.testing.expectError(error.Timeout, waitForCallback(std.testing.allocator, .{
        .port = 18338,
        .path = "/auth-code",
        .expected_state = "st-1",
        .timeout_ms = 600,
    }));
    const elapsed_ms = @divTrunc(time.nanoTimestamp() - started, std.time.ns_per_ms);
    try std.testing.expect(elapsed_ms >= 500);
    try std.testing.expect(elapsed_ms < 3000);

    // The listener is gone: the port can be bound again right away.
    var again = try net.TcpServer.listen("127.0.0.1", 18338, .{ .reuse_address = true });
    again.deinit();
}

/// A client that connects and stays silent for a while, then the real redirect on a new connection.
fn silentThenRedirect(port: u16) void {
    const silent = std.Thread.spawn(.{}, holdSilentConnection, .{ port, @as(u64, 4000) }) catch return;
    defer silent.join();
    sendRequestLater(port, 700, "GET /auth-code?code=real&state=st-1 HTTP/1.1\r\nHost: localhost\r\n\r\n");
}

test "waitForCallback drops silent connections and still serves the real redirect" {
    const t = try std.Thread.spawn(.{}, silentThenRedirect, .{@as(u16, 18340)});
    defer t.join();

    const started = time.nanoTimestamp();
    var result = try waitForCallback(std.testing.allocator, .{
        .port = 18340,
        .path = "/auth-code",
        .expected_state = "st-1",
        .timeout_ms = 10_000,
        .read_timeout_ms = 300,
    });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("real", result.code);
    // served well before the silent client gave up (4 s): the silent one was dropped after ~300 ms
    try std.testing.expect(@divTrunc(time.nanoTimestamp() - started, std.time.ns_per_ms) < 3500);
}
