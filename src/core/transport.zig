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

//! Transport — consumer-supplied HTTP for endpoints core cannot reach itself.
//!
//! Some identity providers (e.g. SAP IAS) send a TLS client-certificate request
//! that the Zig standard library cannot answer, so the OIDC/OAuth calls of the HAI
//! provider need a different HTTP implementation. Core does not know which one:
//! it builds a `Request` and asks the registered `Transport` to perform it. The
//! shipped server implements it by running `curl`; an embedder can use its own
//! HTTP stack.
//!
//! `Client` adapts the registered transport to the duck-typed client interface
//! (`get`, `getJson`, `getUncompressed`, `post`, `postForm`, `postFormUncompressed`)
//! that `auth/oidc.zig`, `auth/oauth.zig` and the HAI client use, so they work with
//! either the built-in HTTP client or this one.
//!
//! With no transport registered every call fails with `error.TransportNotConfigured`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const log = @import("log.zig");
const redact = @import("redact.zig");

/// Transport errors — defined in errors.zig
pub const TransportError = @import("errors.zig").TransportError;

/// One HTTP request, as handed to the consumer.
pub const Request = struct {
    /// `"GET"` or `"POST"`.
    method: []const u8,
    url: []const u8,
    headers: []const std.http.Header,
    body: ?[]const u8 = null,
};

/// The consumer's answer. `body` is allocated with the allocator passed to
/// `Transport.request`; ownership moves to core.
pub const Response = struct {
    status: std.http.Status,
    body: []u8,
    allocator: Allocator,

    pub fn deinit(self: *Response) void {
        self.allocator.free(self.body);
        self.* = undefined;
    }
};

/// Consumer-supplied HTTP implementation. Must be safe to call from any thread.
pub const Transport = struct {
    request: *const fn (allocator: Allocator, request: Request) anyerror!Response,
};

/// Active transport. The pointee must outlive its registration (the consumer owns it).
var g_transport: std.atomic.Value(?*const Transport) = std.atomic.Value(?*const Transport).init(null);

/// Register the consumer's transport, or pass `null` to unregister (the default).
pub fn setTransport(transport: ?*const Transport) void {
    g_transport.store(transport, .release);
}

/// Duck-typed HTTP client backed by the registered `Transport`.
/// Interface mirrors `HttpClient` / the former `CurlClient`.
pub const Client = struct {
    allocator: Allocator,

    pub fn init(allocator: Allocator) Client {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Client) void {
        _ = self;
    }

    pub fn get(
        self: *Client,
        url: []const u8,
        extra_headers: []const std.http.Header,
        options: anytype,
    ) TransportError!Response {
        _ = options;
        return self.send("GET", url, null, extra_headers);
    }

    pub fn getJson(self: *Client, url: []const u8, extra_headers: []const std.http.Header) TransportError!Response {
        return self.send("GET", url, null, extra_headers);
    }

    pub fn getUncompressed(self: *Client, url: []const u8, extra_headers: []const std.http.Header) TransportError!Response {
        return self.send("GET", url, null, extra_headers);
    }

    pub fn post(
        self: *Client,
        url: []const u8,
        extra_headers: []const std.http.Header,
        request_body: []const u8,
        options: anytype,
    ) TransportError!Response {
        _ = options;
        return self.send("POST", url, request_body, extra_headers);
    }

    pub fn postForm(
        self: *Client,
        url: []const u8,
        extra_headers: []const std.http.Header,
        request_body: []const u8,
    ) TransportError!Response {
        return self.send("POST", url, request_body, extra_headers);
    }

    pub fn postFormUncompressed(
        self: *Client,
        url: []const u8,
        extra_headers: []const std.http.Header,
        request_body: []const u8,
    ) TransportError!Response {
        return self.send("POST", url, request_body, extra_headers);
    }

    fn send(
        self: *Client,
        method: []const u8,
        url: []const u8,
        body: ?[]const u8,
        headers: []const std.http.Header,
    ) TransportError!Response {
        const transport = g_transport.load(.acquire) orelse return error.TransportNotConfigured;
        return transport.request(self.allocator, .{
            .method = method,
            .url = url,
            .headers = headers,
            .body = body,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.err("transport: {s} {f} failed: {}", .{ method, redact.url(url), err });
                return error.TransportFailed;
            },
        };
    }
};

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

const Fake = struct {
    var calls: usize = 0;
    var method_buf: [8]u8 = undefined;
    var method_len: usize = 0;
    var url_buf: [128]u8 = undefined;
    var url_len: usize = 0;
    var header_count: usize = 0;
    var body_buf: [64]u8 = undefined;
    var body_len: ?usize = null;
    var fail_with: ?anyerror = null;

    fn reset() void {
        calls = 0;
        method_len = 0;
        url_len = 0;
        header_count = 0;
        body_len = null;
        fail_with = null;
    }

    fn request(allocator: Allocator, req: Request) anyerror!Response {
        calls += 1;
        @memcpy(method_buf[0..req.method.len], req.method);
        method_len = req.method.len;
        @memcpy(url_buf[0..req.url.len], req.url);
        url_len = req.url.len;
        header_count = req.headers.len;
        body_len = if (req.body) |b| blk: {
            @memcpy(body_buf[0..b.len], b);
            break :blk b.len;
        } else null;
        if (fail_with) |e| return e;
        return .{ .status = .ok, .body = try allocator.dupe(u8, "{\"ok\":true}"), .allocator = allocator };
    }

    const transport = Transport{ .request = request };
};

test "every Client method maps to a Transport request" {
    Fake.reset();
    setTransport(&Fake.transport);
    defer setTransport(null);

    var client = Client.init(testing.allocator);
    defer client.deinit();
    const headers = [_]std.http.Header{.{ .name = "Accept", .value = "application/json" }};

    {
        var r = try client.getJson("https://idp/a", &headers);
        defer r.deinit();
        try testing.expectEqual(std.http.Status.ok, r.status);
        try testing.expectEqualStrings("{\"ok\":true}", r.body);
        try testing.expectEqualStrings("GET", Fake.method_buf[0..Fake.method_len]);
        try testing.expectEqualStrings("https://idp/a", Fake.url_buf[0..Fake.url_len]);
        try testing.expectEqual(@as(usize, 1), Fake.header_count);
        try testing.expect(Fake.body_len == null);
    }
    {
        var r = try client.getUncompressed("https://idp/b", &.{});
        r.deinit();
        try testing.expectEqualStrings("GET", Fake.method_buf[0..Fake.method_len]);
    }
    {
        var r = try client.get("https://idp/c", &.{}, .{});
        r.deinit();
        try testing.expectEqualStrings("https://idp/c", Fake.url_buf[0..Fake.url_len]);
    }
    {
        var r = try client.postForm("https://idp/t", &headers, "a=1&b=2");
        defer r.deinit();
        try testing.expectEqualStrings("POST", Fake.method_buf[0..Fake.method_len]);
        try testing.expectEqualStrings("a=1&b=2", Fake.body_buf[0..Fake.body_len.?]);
    }
    {
        var r = try client.postFormUncompressed("https://idp/u", &.{}, "x=y");
        r.deinit();
        try testing.expectEqualStrings("x=y", Fake.body_buf[0..Fake.body_len.?]);
    }
    {
        var r = try client.post("https://idp/p", &.{}, "raw", .{});
        r.deinit();
        try testing.expectEqualStrings("raw", Fake.body_buf[0..Fake.body_len.?]);
    }
    try testing.expectEqual(@as(usize, 6), Fake.calls);
}

test "without a transport every call fails with TransportNotConfigured" {
    setTransport(null);
    var client = Client.init(testing.allocator);
    try testing.expectError(error.TransportNotConfigured, client.getJson("https://idp/a", &.{}));
    try testing.expectError(error.TransportNotConfigured, client.postForm("https://idp/a", &.{}, "x"));
}

test "consumer errors become TransportFailed" {
    Fake.reset();
    Fake.fail_with = error.CurlExploded;
    setTransport(&Fake.transport);
    defer setTransport(null);

    var client = Client.init(testing.allocator);
    try testing.expectError(error.TransportFailed, client.getJson("https://idp/a", &.{}));
}

test "out-of-memory from the consumer is passed through" {
    Fake.reset();
    Fake.fail_with = error.OutOfMemory;
    setTransport(&Fake.transport);
    defer setTransport(null);

    var client = Client.init(testing.allocator);
    try testing.expectError(error.OutOfMemory, client.getJson("https://idp/a", &.{}));
}
