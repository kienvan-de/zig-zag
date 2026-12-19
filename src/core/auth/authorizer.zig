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

//! Authorizer — the consumer-supplied step of an interactive OAuth/OIDC login.
//!
//! Core runs the security-sensitive parts of the authorization-code flow itself
//! (PKCE pair, `state`, authorization URL, code exchange). The one step that needs
//! the outside world — getting the user to log in and receiving the redirect — is
//! delegated: core hands the consumer an `AuthorizationRequest` and gets back the
//! `code` and `state` the identity provider redirected with.
//!
//! How that happens (open a browser, show a QR code, drive a headless client,
//! listen on a local port or reuse an existing web server) is the consumer's
//! business; core does not open links or run a listener.
//!
//! With no authorizer registered, `authorize()` fails with
//! `error.AuthorizerNotConfigured` and the interactive login does not start.
//!
//! The authorizer is called from the thread that triggered the login and may
//! block until the user finishes or `timeout_ms` passes.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Everything the consumer needs to complete the interactive step.
pub const AuthorizationRequest = struct {
    /// Fully built authorization URL (client id, redirect URI, PKCE challenge and
    /// `state` included). Open this for the user.
    auth_url: []const u8,
    /// Where the identity provider will redirect: `http://localhost:<port><path>`.
    redirect_port: u16,
    redirect_path: []const u8,
    /// The `state` embedded in `auth_url`. A consumer may validate it early (to
    /// show an error page); core verifies it again on the response.
    expected_state: []const u8,
    /// Give up after this many milliseconds.
    timeout_ms: u64,
};

/// What the identity provider redirected with. Both slices are allocated with the
/// allocator passed to the authorizer; core frees them via `deinit`.
pub const AuthorizationResponse = struct {
    code: []u8,
    state: []u8,

    pub fn deinit(self: *AuthorizationResponse, allocator: Allocator) void {
        allocator.free(self.code);
        allocator.free(self.state);
        self.* = undefined;
    }
};

/// Obtain the authorization `code` for `request`. Errors are the consumer's;
/// core logs them and reports the login as failed.
pub const Authorizer = *const fn (allocator: Allocator, request: AuthorizationRequest) anyerror!AuthorizationResponse;

pub const AuthorizerError = error{
    /// No authorizer is registered — core cannot start an interactive login.
    AuthorizerNotConfigured,
    /// The `state` in the response does not match the one core generated (possible CSRF).
    StateMismatch,
};

var g_authorizer: std.atomic.Value(?Authorizer) = std.atomic.Value(?Authorizer).init(null);

/// Register the consumer's authorizer, or pass `null` to unregister (the default).
pub fn setAuthorizer(authorizer: ?Authorizer) void {
    g_authorizer.store(authorizer, .release);
}

/// Ask the registered authorizer for an authorization code.
pub fn authorize(allocator: Allocator, request: AuthorizationRequest) !AuthorizationResponse {
    const authorizer = g_authorizer.load(.acquire) orelse return error.AuthorizerNotConfigured;
    return authorizer(allocator, request);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

const Fake = struct {
    var calls: usize = 0;
    var last_port: u16 = 0;
    var fail = false;

    fn authorizer(allocator: Allocator, request: AuthorizationRequest) anyerror!AuthorizationResponse {
        calls += 1;
        last_port = request.redirect_port;
        if (fail) return error.Timeout;
        return .{
            .code = try allocator.dupe(u8, "the-code"),
            .state = try allocator.dupe(u8, request.expected_state),
        };
    }
};

const sample_request = AuthorizationRequest{
    .auth_url = "https://idp/authorize?x=1",
    .redirect_port = 8335,
    .redirect_path = "/cb",
    .expected_state = "st",
    .timeout_ms = 1000,
};

test "authorize calls the registered authorizer and returns its response" {
    defer setAuthorizer(null);
    Fake.calls = 0;
    Fake.fail = false;
    setAuthorizer(&Fake.authorizer);

    var response = try authorize(testing.allocator, sample_request);
    defer response.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), Fake.calls);
    try testing.expectEqual(@as(u16, 8335), Fake.last_port);
    try testing.expectEqualStrings("the-code", response.code);
    try testing.expectEqualStrings("st", response.state);
}

test "authorize without an authorizer fails explicitly" {
    setAuthorizer(null);
    try testing.expectError(error.AuthorizerNotConfigured, authorize(testing.allocator, sample_request));
}

test "authorizer errors propagate" {
    defer setAuthorizer(null);
    Fake.fail = true;
    defer Fake.fail = false;
    setAuthorizer(&Fake.authorizer);
    try testing.expectError(error.Timeout, authorize(testing.allocator, sample_request));
}
