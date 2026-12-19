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

//! Redaction helpers for log output.
//!
//! Credentials must never reach a log line. Two places they sneak in: URLs
//! (Google AI Studio authenticates with `?key=<api key>`; some endpoints carry
//! `user:password@` or tokens in the query string) and response bodies logged on
//! failure (a token response that fails to parse is still a token response).
//!
//! Both helpers are zero-allocation `{f}` formatters:
//!
//! ```zig
//! log.debug("HTTP GET: {f}", .{redact.url(url)});
//! log.err("token exchange failed: {f}", .{redact.body(response.body)});
//! ```

const std = @import("std");

const mask = "***";

/// Query-parameter names (compared case-insensitively) whose values are masked in URLs.
const sensitive_params = [_][]const u8{
    "key",           "api_key",  "api-key",         "apikey",               "access_token",
    "refresh_token", "id_token", "token",           "auth",                 "authorization",
    "client_secret", "secret",   "password",        "passwd",               "pwd",
    "signature",     "sig",      "x-amz-signature", "x-amz-security-token",
};

/// JSON object keys (compared case-insensitively) whose string values are masked in bodies.
const sensitive_keys = [_][]const u8{
    "access_token",  "refresh_token", "id_token",    "token",         "device_code",
    "client_secret", "secret",        "api_key",     "apikey",        "password",
    "authorization", "key",           "private_key", "session_token",
};

fn isSensitive(name: []const u8, list: []const []const u8) bool {
    for (list) |s| if (std.ascii.eqlIgnoreCase(name, s)) return true;
    return false;
}

/// A URL that prints with credentials masked: the password of `user:password@host`
/// and the values of sensitive query parameters (`key`, `api_key`, `token`, ...).
pub const Url = struct {
    raw: []const u8,

    pub fn format(self: Url, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var rest = self.raw;

        // scheme://authority — mask a password in the userinfo part
        if (std.mem.indexOf(u8, rest, "://")) |scheme_end| {
            const after = scheme_end + 3;
            try w.writeAll(rest[0..after]);
            rest = rest[after..];
            const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
            const authority = rest[0..authority_end];
            if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
                const userinfo = authority[0..at];
                if (std.mem.indexOfScalar(u8, userinfo, ':')) |colon| {
                    try w.writeAll(userinfo[0 .. colon + 1]);
                    try w.writeAll(mask);
                } else {
                    try w.writeAll(userinfo);
                }
                try w.writeAll(authority[at..]);
            } else {
                try w.writeAll(authority);
            }
            rest = rest[authority_end..];
        }

        // path
        const query_start = std.mem.indexOfScalar(u8, rest, '?');
        const fragment_start = std.mem.indexOfScalar(u8, rest, '#');
        const path_end = @min(query_start orelse rest.len, fragment_start orelse rest.len);
        try w.writeAll(rest[0..path_end]);
        rest = rest[path_end..];

        // query
        if (rest.len > 0 and rest[0] == '?') {
            const query_end = std.mem.indexOfScalar(u8, rest, '#') orelse rest.len;
            try w.writeByte('?');
            var params = std.mem.splitScalar(u8, rest[1..query_end], '&');
            var first = true;
            while (params.next()) |param| {
                if (!first) try w.writeByte('&');
                first = false;
                if (std.mem.indexOfScalar(u8, param, '=')) |eq| {
                    try w.writeAll(param[0 .. eq + 1]);
                    if (isSensitive(param[0..eq], &sensitive_params)) {
                        try w.writeAll(mask);
                    } else {
                        try w.writeAll(param[eq + 1 ..]);
                    }
                } else {
                    try w.writeAll(param);
                }
            }
            rest = rest[query_end..];
        }

        // fragment
        try w.writeAll(rest);
    }
};

/// Format `raw` as a URL with credentials masked. Use with the `{f}` specifier.
pub fn url(raw: []const u8) Url {
    return .{ .raw = raw };
}

/// A text body (typically JSON) that prints with the string values of sensitive
/// keys (`access_token`, `refresh_token`, `client_secret`, ...) masked. Works on
/// the raw text, so it also covers bodies that failed to parse.
pub const Body = struct {
    raw: []const u8,

    pub fn format(self: Body, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const s = self.raw;
        var i: usize = 0;
        var copied: usize = 0; // everything before this index has been written
        while (i < s.len) {
            if (s[i] != '"') {
                i += 1;
                continue;
            }
            const key_end = stringEnd(s, i) orelse break;
            // is this string a key? "..." <ws> ':'
            var k = key_end + 1;
            while (k < s.len and std.ascii.isWhitespace(s[k])) k += 1;
            if (k < s.len and s[k] == ':' and isSensitive(s[i + 1 .. key_end], &sensitive_keys)) {
                var v = k + 1;
                while (v < s.len and std.ascii.isWhitespace(s[v])) v += 1;
                if (v < s.len and s[v] == '"') {
                    const value_end = stringEnd(s, v) orelse break;
                    try w.writeAll(s[copied .. v + 1]);
                    try w.writeAll(mask);
                    try w.writeByte('"');
                    copied = value_end + 1;
                    i = value_end + 1;
                    continue;
                }
            }
            i = key_end + 1;
        }
        try w.writeAll(s[copied..]);
    }
};

/// Index of the closing quote of the JSON string starting at `start`, or null if unterminated.
fn stringEnd(s: []const u8, start: usize) ?usize {
    var i = start + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') {
            i += 1;
            continue;
        }
        if (s[i] == '"') return i;
    }
    return null;
}

/// Format `raw` with sensitive JSON string values masked. Use with the `{f}` specifier.
pub fn body(raw: []const u8) Body {
    return .{ .raw = raw };
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn redactedUrl(raw: []const u8) ![]u8 {
    return std.fmt.allocPrint(testing.allocator, "{f}", .{url(raw)});
}

fn redactedBody(raw: []const u8) ![]u8 {
    return std.fmt.allocPrint(testing.allocator, "{f}", .{body(raw)});
}

fn expectUrl(expected: []const u8, raw: []const u8) !void {
    const out = try redactedUrl(raw);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(expected, out);
}

fn expectBody(expected: []const u8, raw: []const u8) !void {
    const out = try redactedBody(raw);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(expected, out);
}

test "url: Google AI Studio style ?key= is masked (the leak that motivated this)" {
    try expectUrl(
        "https://generativelanguage.googleapis.com/v1beta/models?key=***",
        "https://generativelanguage.googleapis.com/v1beta/models?key=AIzaFAKE-test-key-0123456789",
    );
    try expectUrl(
        "https://g.example/v1beta/models/gemini:streamGenerateContent?alt=sse&key=***",
        "https://g.example/v1beta/models/gemini:streamGenerateContent?alt=sse&key=SECRET",
    );
}

test "url: sensitive names are case-insensitive, other parameters are kept" {
    try expectUrl("https://x/y?API_KEY=***&limit=10&Token=***&q=a=b", "https://x/y?API_KEY=s1&limit=10&Token=s2&q=a=b");
    try expectUrl("https://x/y?state=abc&code_challenge=xyz", "https://x/y?state=abc&code_challenge=xyz");
}

test "url: password in userinfo is masked, user name and host are kept" {
    try expectUrl("https://alice:***@host.example:8443/p?x=1", "https://alice:hunter2@host.example:8443/p?x=1");
    try expectUrl("https://alice@host.example/p", "https://alice@host.example/p");
}

test "url: urls without query, scheme or with fragments pass through" {
    try expectUrl("https://api.example/v1/models", "https://api.example/v1/models");
    try expectUrl("/v1/models?key=***", "/v1/models?key=abc");
    try expectUrl("https://x/y?key=***#frag", "https://x/y?key=abc#frag");
    try expectUrl("https://x/y#key=abc", "https://x/y#key=abc"); // fragment is not a query
    try expectUrl("", "");
    try expectUrl("https://x/y?flag&key=***", "https://x/y?flag&key=abc");
    try expectUrl("https://x/y?key=***&", "https://x/y?key=abc&");
}

test "body: sensitive JSON string values are masked, the rest is untouched" {
    try expectBody(
        "{\"access_token\":\"***\",\"token_type\":\"Bearer\",\"expires_in\":3600,\"refresh_token\":\"***\"}",
        "{\"access_token\":\"eyJabc.def\",\"token_type\":\"Bearer\",\"expires_in\":3600,\"refresh_token\":\"r-123\"}",
    );
    try expectBody(
        "{ \"token\" : \"***\", \"endpoints\": {\"api\": \"https://api.example\"} }",
        "{ \"token\" : \"tid=1;exp=2\", \"endpoints\": {\"api\": \"https://api.example\"} }",
    );
}

test "body: nested objects, arrays, escapes and non-key strings" {
    try expectBody(
        "{\"a\":[{\"client_secret\":\"***\"}],\"msg\":\"the word token and \\\"api_key\\\" in text\"}",
        "{\"a\":[{\"client_secret\":\"s\\\"3cr3t\"}],\"msg\":\"the word token and \\\"api_key\\\" in text\"}",
    );
    // a *value* equal to a sensitive key name is not a key and stays visible
    try expectBody("{\"type\":\"token\",\"x\":\"api_key\"}", "{\"type\":\"token\",\"x\":\"api_key\"}");
    // non-string value of a sensitive key is left alone (nothing to mask safely)
    try expectBody("{\"token\":null,\"password\":12}", "{\"token\":null,\"password\":12}");
}

test "body: truncated or non-JSON text never panics and still masks what it can" {
    try expectBody("{\"access_token\":\"***\"", "{\"access_token\":\"abc\"");
    try expectBody("{\"access_token\":\"abc", "{\"access_token\":\"abc"); // unterminated: left as is, no crash
    try expectBody("plain text, no json", "plain text, no json");
    try expectBody("", "");
}

test "log lines built with the helpers contain no secret" {
    const log = @import("log.zig");
    const Capture = struct {
        var buf: [1024]u8 = undefined;
        var len: usize = 0;
        fn sink(_: std.log.Level, msg: []const u8) void {
            len = @min(msg.len, buf.len);
            @memcpy(buf[0..len], msg[0..len]);
        }
    };
    defer log.resetSink();
    log.setLevelSink(&Capture.sink);
    log.setLevel(.debug);
    defer log.setLevel(.info);

    log.debug("HTTP GET: {f}", .{url("https://g.example/v1beta/models?key=SUPERSECRET")});
    try testing.expect(std.mem.indexOf(u8, Capture.buf[0..Capture.len], "SUPERSECRET") == null);
    try testing.expect(std.mem.indexOf(u8, Capture.buf[0..Capture.len], "key=***") != null);

    log.err("bad response: {f}", .{body("{\"access_token\":\"SUPERSECRET\"}")});
    try testing.expect(std.mem.indexOf(u8, Capture.buf[0..Capture.len], "SUPERSECRET") == null);
}
