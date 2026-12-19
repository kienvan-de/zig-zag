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

const std = @import("std");
const core = @import("zag-core");
const fs = @import("fs");
const net = core.net;
const recorder = @import("recorder.zig");

/// Mock upstream server that mimics provider APIs (Anthropic, OpenAI, etc.)
pub const MockUpstream = struct {
    allocator: std.mem.Allocator,
    port: u16,
    provider_name: []const u8,
    case_name: []const u8,
    recorder: *recorder.Recorder,
    should_stop: std.atomic.Value(bool),
    thread: ?std.Thread,

    pub fn init(
        allocator: std.mem.Allocator,
        port: u16,
        provider_name: []const u8,
        case_name: []const u8,
        rec: *recorder.Recorder,
    ) !MockUpstream {
        return MockUpstream{
            .allocator = allocator,
            .port = port,
            .provider_name = provider_name,
            .case_name = case_name,
            .recorder = rec,
            .should_stop = std.atomic.Value(bool).init(false),
            .thread = null,
        };
    }

    pub fn deinit(self: *MockUpstream) void {
        self.should_stop.store(true, .monotonic);
        if (self.thread) |thread| {
            thread.join();
        }
    }

    /// Start the mock server in a background thread
    pub fn start(self: *MockUpstream) !void {
        self.thread = try std.Thread.spawn(.{}, runServer, .{self});
        // Give server time to bind
        core.time.sleep(100 * std.time.ns_per_ms);
    }

    /// Stop the mock server
    pub fn stop(self: *MockUpstream) void {
        self.should_stop.store(true, .monotonic);
    }

    fn runServer(self: *MockUpstream) !void {
        var listener = try net.TcpServer.listen("127.0.0.1", self.port, .{
            .reuse_address = true,
        });
        defer listener.deinit();

        while (!self.should_stop.load(.monotonic)) {
            // Accept with timeout to allow checking should_stop
            const connection = listener.accept() catch |err| {
                if (err == error.WouldBlock) {
                    core.time.sleep(100 * std.time.ns_per_ms);
                    continue;
                }
                return err;
            };

            self.handleConnection(connection) catch |err| {
                std.log.err("[MockUpstream] {s} error handling connection: {}", .{self.provider_name, err});
            };
        }
    }

    fn handleConnection(self: *MockUpstream, connection: net.Connection) !void {
        defer connection.close();

        // Use arena for request handling
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const request_allocator = arena.allocator();

        // Read the full request. A single fixed read truncates large bodies
        // (e.g. conversations with many tool_calls), so accumulate into a
        // growable buffer and keep reading until the Content-Length body is
        // complete (or the peer closes).
        var request_buf: std.ArrayList(u8) = .empty;
        defer request_buf.deinit(request_allocator);
        var chunk: [16384]u8 = undefined;
        while (true) {
            const n = try connection.read(&chunk);
            if (n == 0) break;
            try request_buf.appendSlice(request_allocator, chunk[0..n]);
            if (bodyComplete(request_buf.items)) break;
        }
        if (request_buf.items.len == 0) return;

        const request_data = request_buf.items;

        // Parse HTTP request
        const parsed = try parseHttpRequest(request_allocator, request_data);

        // Handle OAuth token endpoint for SAP AI Core
        if (std.mem.endsWith(u8, parsed.path, "/oauth/token")) {
            try self.sendOAuthTokenResponse(connection, request_allocator);
            return;
        }

        // Handle models endpoint with path-based routing
        if (std.mem.endsWith(u8, parsed.path, "/v1/models") or
            std.mem.endsWith(u8, parsed.path, "/v2/lm/scenarios/foundation-models/models"))
        {
            try self.sendModelsResponse(connection, request_allocator, parsed.path);
            return;
        }

        try recorder.writeCaseFile(
            self.allocator,
            "test/cases",
            self.case_name,
            "upstream_req.json",
            parsed.body,
        );

        // Check if this is a streaming request by looking for upstream_res.txt
        const is_streaming = self.isStreamingCase();

        if (is_streaming) {
            try self.sendStreamingResponse(connection);
        } else {
            try self.sendJsonResponse(connection, request_allocator);
        }
    }

    fn isStreamingCase(self: *MockUpstream) bool {
        // Check if upstream_res.txt exists for this case
        const txt_path = std.fmt.allocPrint(self.allocator, "test/cases/{s}/upstream_res.txt", .{self.case_name}) catch return false;
        defer self.allocator.free(txt_path);

        const file = fs.cwd().openFile(txt_path, .{}) catch return false;
        file.close();
        return true;
    }

    fn sendOAuthTokenResponse(self: *MockUpstream, connection: net.Connection, request_allocator: std.mem.Allocator) !void {
        _ = self;
        const token_response =
            \\{"access_token":"mock-access-token-12345","token_type":"Bearer","expires_in":3600}
        ;

        var response_buf = std.ArrayList(u8).empty;
        defer response_buf.deinit(request_allocator);

        try response_buf.appendSlice(request_allocator, "HTTP/1.1 200 OK\r\n");
        try response_buf.appendSlice(request_allocator, "Content-Type: application/json\r\n");
        try response_buf.print(request_allocator, "Content-Length: {d}\r\n", .{token_response.len});
        try response_buf.appendSlice(request_allocator, "Connection: close\r\n");
        try response_buf.appendSlice(request_allocator, "\r\n");
        try response_buf.appendSlice(request_allocator, token_response);

        _ = try connection.writeAll(response_buf.items);
    }

    fn sendModelsResponse(self: *MockUpstream, connection: net.Connection, request_allocator: std.mem.Allocator, path: []const u8) !void {
        // Determine which provider based on path prefix
        const response_file = self.getModelsResponseFile(path);

        const response_body = recorder.readCaseFile(
            self.allocator,
            "test/cases",
            self.case_name,
            response_file,
            1024 * 1024,
        ) catch |err| {
            std.log.err("[MockUpstream] Failed to read {s}: {}", .{ response_file, err });
            return err;
        };
        defer self.allocator.free(response_body);

        // Send HTTP response
        var response_buf = std.ArrayList(u8).empty;
        defer response_buf.deinit(request_allocator);

        try response_buf.appendSlice(request_allocator, "HTTP/1.1 200 OK\r\n");
        try response_buf.appendSlice(request_allocator, "Content-Type: application/json\r\n");
        try response_buf.print(request_allocator, "Content-Length: {d}\r\n", .{response_body.len});
        try response_buf.appendSlice(request_allocator, "Connection: close\r\n");
        try response_buf.appendSlice(request_allocator, "\r\n");
        try response_buf.appendSlice(request_allocator, response_body);

        _ = try connection.writeAll(response_buf.items);
    }

    fn getModelsResponseFile(self: *MockUpstream, path: []const u8) []const u8 {
        _ = self;
        // Extract provider from path: /openai/v1/models -> openai
        // Path format: /{provider}/v1/models or /{provider}/v2/lm/scenarios/...
        if (path.len > 1) {
            const path_without_leading_slash = path[1..];
            if (std.mem.indexOf(u8, path_without_leading_slash, "/")) |slash_pos| {
                const provider = path_without_leading_slash[0..slash_pos];
                if (std.mem.eql(u8, provider, "openai")) {
                    return "upstream_openai_models_res.json";
                } else if (std.mem.eql(u8, provider, "anthropic")) {
                    return "upstream_anthropic_models_res.json";
                } else if (std.mem.eql(u8, provider, "sap_ai_core")) {
                    return "upstream_sap_models_res.json";
                } else if (std.mem.eql(u8, provider, "groq")) {
                    return "upstream_groq_models_res.json";
                } else if (std.mem.eql(u8, provider, "claude_compatible")) {
                    return "upstream_claude_models_res.json";
                }
            }
        }
        // Fallback to generic upstream_res.json
        return "upstream_res.json";
    }

    fn sendJsonResponse(self: *MockUpstream, connection: net.Connection, request_allocator: std.mem.Allocator) !void {
        // Generate mock response based on provider
        const response_body = try self.generateMockResponse();
        defer self.allocator.free(response_body);

        // Detect if response is an error (contains "error" field at top level)
        const http_status = self.detectHttpStatus(response_body, request_allocator);

        // Send HTTP response
        var response_buf = std.ArrayList(u8).empty;
        defer response_buf.deinit(request_allocator);

        try response_buf.print(request_allocator, "HTTP/1.1 {d} {s}\r\n", .{ http_status.code, http_status.reason });
        try response_buf.appendSlice(request_allocator, "Content-Type: application/json\r\n");
        try response_buf.print(request_allocator, "Content-Length: {d}\r\n", .{response_body.len});
        try response_buf.appendSlice(request_allocator, "Connection: close\r\n");
        try response_buf.appendSlice(request_allocator, "\r\n");
        try response_buf.appendSlice(request_allocator, response_body);

        _ = try connection.writeAll(response_buf.items);
    }

    const HttpStatus = struct {
        code: u16,
        reason: []const u8,
    };

    fn detectHttpStatus(self: *MockUpstream, response_body: []const u8, allocator: std.mem.Allocator) HttpStatus {
        _ = self;
        // Try to parse as JSON and check for "error" field
        const parsed = std.json.parseFromSlice(
            struct { @"error": ?struct { code: ?i64 = null } = null },
            allocator,
            response_body,
            .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
        ) catch return .{ .code = 200, .reason = "OK" };
        defer parsed.deinit();

        if (parsed.value.@"error") |err| {
            // Extract HTTP status code from error.code field
            if (err.code) |code| {
                return switch (code) {
                    400 => .{ .code = 400, .reason = "Bad Request" },
                    401 => .{ .code = 401, .reason = "Unauthorized" },
                    403 => .{ .code = 403, .reason = "Forbidden" },
                    404 => .{ .code = 404, .reason = "Not Found" },
                    429 => .{ .code = 429, .reason = "Too Many Requests" },
                    500 => .{ .code = 500, .reason = "Internal Server Error" },
                    503 => .{ .code = 503, .reason = "Service Unavailable" },
                    else => .{ .code = 400, .reason = "Bad Request" },
                };
            }
            // Has error but no code - default to 400
            return .{ .code = 400, .reason = "Bad Request" };
        }

        return .{ .code = 200, .reason = "OK" };
    }

    fn sendStreamingResponse(self: *MockUpstream, connection: net.Connection) !void {
        // Read SSE data from upstream_res.txt
        const sse_data = try recorder.readCaseFile(
            self.allocator,
            "test/cases",
            self.case_name,
            "upstream_res.txt",
            1024 * 1024,
        );
        defer self.allocator.free(sse_data);

        // Send SSE headers
        const headers =
            "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/event-stream\r\n" ++
            "Cache-Control: no-cache\r\n" ++
            "Connection: keep-alive\r\n" ++
            "\r\n";
        _ = try connection.writeAll(headers);

        // Stream each line with a small delay to simulate real streaming
        var lines = std.mem.splitScalar(u8, sse_data, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trimEnd(u8, line, "\r");
            if (trimmed.len == 0) continue;

            _ = try connection.writeAll(trimmed);
            _ = try connection.writeAll("\n\n");

            // Small delay between chunks to simulate streaming
            core.time.sleep(10 * std.time.ns_per_ms);
        }
    }

    fn generateMockResponse(self: *MockUpstream) ![]u8 {
        return try recorder.readCaseFile(
            self.allocator,
            "test/cases",
            self.case_name,
            "upstream_res.json",
            1024 * 1024,
        );
    }


};

const ParsedRequest = struct {
    method: []const u8,
    path: []const u8,
    headers: []const Header,
    body: []const u8,
};

const Header = struct {
    name: []const u8,
    value: []const u8,
};

/// True once `data` contains the full HTTP message: headers plus a body of at
/// least the Content-Length (if any). Used to stop reading from the socket.
fn bodyComplete(data: []const u8) bool {
    const header_end = std.mem.indexOf(u8, data, "\r\n\r\n") orelse return false;
    const body_start = header_end + 4;
    const headers = data[0..header_end];

    // Find Content-Length (case-insensitive header name).
    var content_length: ?usize = null;
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    _ = lines.next(); // request line
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], &std.ascii.whitespace);
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            const value = std.mem.trim(u8, line[colon + 1 ..], &std.ascii.whitespace);
            content_length = std.fmt.parseInt(usize, value, 10) catch null;
            break;
        }
    }

    const have_body = data.len - body_start;
    return have_body >= (content_length orelse 0);
}

fn parseHttpRequest(allocator: std.mem.Allocator, data: []const u8) !ParsedRequest {
    // Find end of headers
    const header_end = std.mem.indexOf(u8, data, "\r\n\r\n") orelse
        std.mem.indexOf(u8, data, "\n\n") orelse data.len;

    const header_section = data[0..header_end];
    const body = if (header_end + 4 <= data.len) data[header_end + 4 ..] else if (header_end + 2 <= data.len) data[header_end + 2 ..] else "";

    // Parse request line
    const first_line_end = std.mem.indexOf(u8, header_section, "\r\n") orelse
        std.mem.indexOf(u8, header_section, "\n") orelse header_section.len;
    const request_line = header_section[0..first_line_end];

    // Split request line: METHOD PATH HTTP/VERSION
    var parts = std.mem.splitScalar(u8, request_line, ' ');
    const method = parts.next() orelse "GET";
    const path = parts.next() orelse "/";

    // Parse headers (simplified - just collect them)
    var headers: std.ArrayList(Header) = .empty;
    var lines = std.mem.splitSequence(u8, header_section, "\r\n");
    _ = lines.next(); // Skip request line

    while (lines.next()) |line| {
        if (line.len == 0) break;
        if (std.mem.indexOf(u8, line, ":")) |colon_pos| {
            const name = std.mem.trim(u8, line[0..colon_pos], &std.ascii.whitespace);
            const value = std.mem.trim(u8, line[colon_pos + 1 ..], &std.ascii.whitespace);
            try headers.append(allocator, .{ .name = name, .value = value });
        }
    }

    return ParsedRequest{
        .method = method,
        .path = path,
        .headers = try headers.toOwnedSlice(allocator),
        .body = body,
    };
}

test "MockUpstream initialization" {
    const allocator = std.testing.allocator;
    const case_dir = try recorder.resolveCaseDirFor(allocator, "test/cases", "case-1");
    defer allocator.free(case_dir);
    var rec = try recorder.Recorder.init(allocator, case_dir);
    defer rec.deinit();

    var upstream = try MockUpstream.init(allocator, 9001, "test", "case-1", &rec);
    defer upstream.deinit();
}

test "MockUpstream loads case response" {
    const allocator = std.testing.allocator;

    const res_body = try recorder.readCaseFile(
        allocator,
        "test/cases",
        "case-1",
        "upstream_res.json",
        1024 * 1024,
    );
    defer allocator.free(res_body);

    try std.testing.expect(std.mem.indexOf(u8, res_body, "\"choices\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, res_body, "\"message\"") != null);
}

/// Main entry point for standalone mock upstream server
pub fn main(init: std.process.Init.Minimal) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Parse command line arguments
    const args = try init.args.toSlice(allocator);
    defer allocator.free(args);

    if (args.len < 4) {
        std.log.err("Usage: mock-upstream <port> <provider_name> <case_name>", .{});
        std.log.err("  port: Port number to listen on", .{});
        std.log.err("  provider_name: anthropic, openai, or groq", .{});
        std.log.err("  case_name: test case folder name (e.g., case-1)", .{});
        return error.InvalidArguments;
    }

    const port = try std.fmt.parseInt(u16, args[1], 10);
    const provider_name = args[2];
    const case_name = args[3];

    const case_dir = try recorder.resolveCaseDirFor(allocator, "test/cases", case_name);
    defer allocator.free(case_dir);
    var rec = try recorder.Recorder.init(allocator, case_dir);
    defer rec.deinit();

    var upstream = try MockUpstream.init(allocator, port, provider_name, case_name, &rec);
    defer upstream.deinit();

    // Run server directly (not in a thread)
    try upstream.runServer();
}
