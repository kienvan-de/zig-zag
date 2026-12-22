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

//! HAI (Hyperspace AI) Provider Client
//!
//! Client for Hyperspace AI API with OIDC authentication.
//! HAI is OpenAI-compatible, so this client follows the OpenAI client pattern
//! with OIDC auth flow on top.
//!
//! Features:
//! - OIDC discovery and authorization
//! - Token exchange and refresh
//! - OpenAI-compatible API (no transformation needed)
//! - Browser-based authentication flow
//!
//! Usage:
//! ```zig
//! var client = try HaiClient.init(allocator, &provider_config);
//! defer client.deinit();
//!
//! // Authenticate (opens browser if needed)
//! try client.authenticate();
//!
//! // Send request (same as OpenAI)
//! var response = try client.sendRequest(request);
//! ```

const std = @import("std");
const common = @import("../openai/types.zig"); // shared primitives
const Allocator = std.mem.Allocator;
const OpenAIChat = @import("../openai/chat_types.zig");
const OpenAIResponses = @import("../openai/responses_types.zig");
const Anthropic = @import("../anthropic/types.zig");
const Google = @import("../google_ai_studio/types.zig");
const config_mod = @import("../../config.zig");
const http_client = @import("../../client.zig");
const transport = @import("../../transport.zig");
const log = @import("../../log.zig");
const redact = @import("../../redact.zig");
const auth = @import("../../auth/mod.zig");
const app_cache = @import("../../cache/app_cache.zig");
const model_router = @import("../model_router.zig");
const client_headers = @import("../client_headers.zig");

/// Iterator for SSE streaming responses
pub const SSEIterator = http_client.SSEIterator;

pub const AuthStatus = enum { authenticated, unauthenticated };

/// Result of starting a streaming request
pub const StreamingResult = http_client.SSEResult;

/// Return the transformer tag for a HAI model name, falling back to .chat
/// if the required path is not configured in the provider config.
pub fn transformerFor(model: []const u8, provider_config: *const config_mod.ProviderConfig) model_router.TransformerTag {
    return switch (model_router.transformerForModel(model)) {
        .messages => if (provider_config.getString("messages_path")) |p| (if (p.len > 0) .messages else .chat) else .chat,
        .responses => if (provider_config.getString("responses_path")) |p| (if (p.len > 0) .responses else .chat) else .chat,
        .gemini => if (provider_config.getString("gemini_path")) |p| (if (p.len > 0) .gemini else .chat) else .chat,
        .chat => .chat,
    };
}

// ============================================================================
// HAI Client
// ============================================================================

pub const HaiClient = struct {
    allocator: Allocator,
    config: *const config_mod.ProviderConfig,
    client: http_client.HttpClient,
    /// HTTP for the OIDC/OAuth endpoints (TLS client-cert servers the stdlib cannot
    /// talk to) — performed by the consumer-registered transport.
    transport_client: transport.Client,
    oidc: auth.OIDC,
    oauth: auth.OAuth,

    // Config values (extracted for convenience)
    api_url: []const u8,
    redirect_port: u16,
    redirect_path: []const u8,
    models_path: []const u8,
    chat_completions_path: []const u8,
    messages_path: []const u8,
    responses_path: []const u8,
    gemini_path: []const u8,
    app_version: []const u8,

    pub fn init(allocator: Allocator, provider_config: *const config_mod.ProviderConfig) !HaiClient {
        // Extract ALL required config fields (no defaults for HAI-specific values)
        const api_url = provider_config.getString("api_url") orelse {
            log.err("HAI provider config missing 'api_url' field", .{});
            return error.MissingConfig;
        };

        const client_id = provider_config.getString("client_id") orelse {
            log.err("HAI provider config missing 'client_id' field", .{});
            return error.MissingConfig;
        };

        const auth_domain = provider_config.getString("auth_domain") orelse {
            log.err("HAI provider config missing 'auth_domain' field", .{});
            return error.MissingConfig;
        };

        const oidc_config_path = provider_config.getString("oidc_config_path") orelse {
            log.err("HAI provider config missing 'oidc_config_path' field", .{});
            return error.MissingConfig;
        };

        const redirect_port_int = provider_config.getInt("redirect_port") orelse {
            log.err("HAI provider config missing 'redirect_port' field", .{});
            return error.MissingConfig;
        };
        const redirect_port: u16 = @intCast(redirect_port_int);

        const redirect_path = provider_config.getString("redirect_path") orelse {
            log.err("HAI provider config missing 'redirect_path' field", .{});
            return error.MissingConfig;
        };

        const models_path = provider_config.getString("models_path") orelse {
            log.err("HAI provider config missing 'models_path' field", .{});
            return error.MissingConfig;
        };

        const chat_completions_path = provider_config.getString("chat_completions_path") orelse {
            log.err("HAI provider config missing 'chat_completions_path' field", .{});
            return error.MissingConfig;
        };

        const messages_path = provider_config.getString("messages_path") orelse "";
        const responses_path = provider_config.getString("responses_path") orelse "";
        const gemini_path = provider_config.getString("gemini_path") orelse "";
        const app_version = provider_config.getString("app_version") orelse "";

        // Optional timeout settings (these can have defaults as they're not HAI-specific)
        const timeout_ms = provider_config.getInt("timeout_ms") orelse config_mod.defaults.provider_timeout_ms;
        const max_response_size_mb = provider_config.getInt("max_response_size_mb") orelse config_mod.defaults.provider_max_response_size_mb;

        return .{
            .allocator = allocator,
            .config = provider_config,
            .client = http_client.HttpClient.initWithOptions(
                allocator,
                @intCast(timeout_ms),
                @intCast(max_response_size_mb * 1024 * 1024),
                null,
            ),
            .transport_client = transport.Client.init(allocator),
            .oidc = auth.OIDC.init(allocator, auth_domain, oidc_config_path),
            .oauth = auth.OAuth.init(allocator, "hai", client_id),
            .api_url = api_url,
            .redirect_port = redirect_port,
            .redirect_path = redirect_path,
            .models_path = models_path,
            .chat_completions_path = chat_completions_path,
            .messages_path = messages_path,
            .responses_path = responses_path,
            .gemini_path = gemini_path,
            .app_version = app_version,
        };
    }

    pub fn deinit(self: *HaiClient) void {
        self.oidc.deinit();
        self.client.deinit();
        self.transport_client.deinit();
    }

    // ========================================================================
    // Auth Status & Revoke
    // ========================================================================

    /// Check authentication status without making API calls.
    /// - authenticated: valid token in cache
    /// - unauthenticated: no token
    pub fn authStatus(self: *HaiClient) AuthStatus {
        if (self.oauth.getCachedToken()) |token| {
            self.allocator.free(token);
            log.debug("HAI: authStatus: authenticated (token_cache hit)", .{});
            return .authenticated;
        }
        log.debug("HAI: authStatus: unauthenticated", .{});
        return .unauthenticated;
    }

    /// Revoke authentication: clear token cache.
    pub fn revokeAuth(self: *HaiClient) void {
        self.oauth.clearCache();
        log.info("HAI: revokeAuth: cleared token_cache", .{});
    }

    // ========================================================================
    // Authentication
    // ========================================================================

    /// Get valid access token, refreshing if possible.
    /// Returns `error.AuthRequired` when no token exists and refresh fails —
    /// the caller should prompt the user to authenticate via the config auth API.
    /// Returns duplicated token that caller must free.
    pub fn getAccessToken(self: *HaiClient) ![]const u8 {
        // 1. Check if we have a valid cached token
        if (self.oauth.getCachedToken()) |token| {
            log.debug("HAI: Using cached access token", .{});
            return token;
        }

        // 2. Acquire fetch lock to prevent multiple browser sessions
        const lock_handle = try self.oauth.acquireFetchLock();
        defer self.oauth.releaseFetchLock(lock_handle);

        // 3. Check cache again (another thread may have fetched while we waited)
        if (self.oauth.getCachedToken()) |token| {
            log.debug("HAI: Token found in cache after acquiring lock", .{});
            return token;
        }

        // 4. Try to refresh using cached refresh_token
        if (self.tryRefreshToken() catch null) |access_token| {
            log.info("HAI: Token refreshed successfully", .{});
            return access_token;
        }

        // 5. No token and refresh failed — require explicit auth
        log.warn("HAI: No valid token — authenticate via POST /v1/config/hai/auth", .{});
        return error.AuthRequired;
    }

    /// Try to refresh token using cached refresh token
    /// Returns new access_token (caller owns) or null if refresh not possible
    fn tryRefreshToken(self: *HaiClient) !?[]const u8 {
        // Discover OIDC endpoints if not already done (via the transport, for TLS compatibility)
        log.debug("HAI: tryRefreshToken - discovering OIDC endpoints...", .{});
        _ = self.oidc.discover(&self.transport_client) catch |err| {
            log.err("HAI: OIDC discovery failed: {}", .{err});
            return err;
        };
        log.debug("HAI: tryRefreshToken - OIDC discovery successful", .{});

        const oidc_config = self.oidc.config orelse return error.OIDCNotDiscovered;
        log.debug("HAI: tryRefreshToken - token_endpoint: {f}", .{redact.url(oidc_config.token_endpoint)});

        // Try to refresh using oauth member (via the transport, for TLS compatibility)
        log.debug("HAI: tryRefreshToken - attempting token refresh...", .{});
        const result = self.oauth.refreshAndCache(&self.transport_client, oidc_config.token_endpoint) catch |err| {
            log.err("HAI: Token refresh failed with error: {}", .{err});
            return err;
        };
        log.debug("HAI: tryRefreshToken - refresh result: {s}", .{if (result != null) "got token" else "no refresh token"});
        return result;
    }

    /// Interactive OIDC authentication (authorization code + PKCE).
    ///
    /// Core builds the PKCE pair, `state` and authorization URL, then asks the
    /// consumer-registered authorizer to get the user to log in and return the
    /// redirect's `code` and `state` (core does not open links or listen for the
    /// redirect). Core verifies `state`, exchanges the code and caches the tokens.
    /// Returns access_token (caller owns).
    ///
    /// This is called explicitly by the config auth API
    /// (`POST /v1/config/hai/auth`) and by auto re-auth, NOT during normal request flow.
    /// Fails with `error.AuthorizerNotConfigured` when no authorizer is registered.
    pub fn browserAuthFlow(self: *HaiClient) ![]const u8 {
        // 1. Discover OIDC endpoints (via the transport, for TLS compatibility)
        log.debug("HAI: browserAuthFlow - discovering OIDC endpoints...", .{});
        _ = self.oidc.discover(&self.transport_client) catch |err| {
            log.err("HAI: browserAuthFlow - OIDC discovery failed: {}", .{err});
            return err;
        };
        log.debug("HAI: browserAuthFlow - OIDC discovery successful", .{});
        const oidc_config = self.oidc.config orelse return error.OIDCNotDiscovered;

        // 2. Generate PKCE
        var pkce = try auth.pkce.generate(self.allocator);
        defer pkce.deinit(self.allocator);

        // 3. Build redirect URI
        var redirect_uri_buf: [256]u8 = undefined;
        const redirect_uri = try std.fmt.bufPrint(
            &redirect_uri_buf,
            "http://localhost:{d}{s}",
            .{ self.redirect_port, self.redirect_path },
        );

        // 4. Build authorization URL
        var auth_url = try self.oidc.buildAuthorizationUrl(self.allocator, .{
            .client_id = self.oauth.client_id,
            .redirect_uri = redirect_uri,
            .scope = "openid",
            .code_challenge = pkce.code_challenge,
        });
        defer auth_url.deinit(self.allocator);

        // 5. Let the consumer get the user to log in and return code + state
        var callback_result = auth.authorizer.authorize(self.allocator, .{
            .auth_url = auth_url.url,
            .redirect_port = self.redirect_port,
            .redirect_path = self.redirect_path,
            .expected_state = auth_url.state,
            .timeout_ms = 120_000,
        }) catch |err| {
            log.err("HAI: authorization failed: {}", .{err});
            return err;
        };
        defer callback_result.deinit(self.allocator);

        // 6. Verify the state echoed by the identity provider (CSRF protection)
        if (!std.mem.eql(u8, callback_result.state, auth_url.state)) {
            log.err("HAI: state mismatch in authorization response", .{});
            return error.StateMismatch;
        }

        // 7. Exchange code for tokens and cache (via the transport, for TLS compatibility)
        const access_token = try self.oauth.exchangeCodeAndCache(
            &self.transport_client,
            oidc_config.token_endpoint,
            callback_result.code,
            redirect_uri,
            pkce.code_verifier,
        );

        log.info("HAI: Authentication successful", .{});
        return access_token;
    }

    // ========================================================================
    // API Methods (OpenAI-compatible)
    // ========================================================================

    /// Build authorization headers for HAI API
    fn buildHeaders(self: *HaiClient, access_token: []const u8, auth_buffer: []u8, headers_buf: []std.http.Header) ![]std.http.Header {
        const auth_value = try std.fmt.bufPrint(auth_buffer, "Bearer {s}", .{access_token});

        headers_buf[0] = .{ .name = "Authorization", .value = auth_value };
        headers_buf[1] = .{ .name = "Content-Type", .value = "application/json" };
        headers_buf[2] = .{ .name = "X-HAI-App-Version", .value = self.app_version };

        return headers_buf[0..3];
    }

    /// Fetch list of available models from HAI API
    pub fn listModels(self: *HaiClient) !std.json.Parsed(common.ModelsResponse) {
        // Build cache key using provider name from config
        var cache_key_buf: [128]u8 = undefined;
        const cache_key = std.fmt.bufPrint(&cache_key_buf, "models:{s}", .{self.config.name}) catch "models:hai";

        // Check cache
        if (app_cache.get(self.allocator, cache_key)) |cached_body| {
            defer self.allocator.free(cached_body);
            log.debug("[HAI] Models cache hit for '{s}'", .{self.config.name});

            if (std.json.parseFromSlice(
                common.ModelsResponse,
                self.allocator,
                cached_body,
                .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
            )) |parsed| {
                return parsed;
            } else |_| {
                log.warn("[HAI] Failed to parse cached models for '{s}', fetching fresh", .{self.config.name});
            }
        }

        log.debug("[HAI] listModels - getting access token...", .{});
        // Get valid access token
        const access_token = try self.getAccessToken();
        defer self.allocator.free(access_token);
        log.debug("[HAI] listModels - access token obtained", .{});

        // Build URL
        var url_buffer: [512]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buffer, "{s}{s}", .{ self.api_url, self.models_path });
        log.debug("[HAI] listModels - URL: {f}", .{redact.url(url)});

        // Build headers
        var auth_buffer: [4096]u8 = undefined;
        var headers_buf: [3]std.http.Header = undefined;
        const headers = try self.buildHeaders(access_token, &auth_buffer, &headers_buf);

        // Make GET request
        log.debug("[HAI] listModels - sending GET request...", .{});
        var response = self.client.getJson(url, headers) catch |err| {
            log.err("[HAI] listModels - GET request failed: {}", .{err});
            return err;
        };
        defer response.deinit();
        log.debug("[HAI] listModels - response status: {}, body length: {d}", .{ response.status, response.body.len });

        // Check status code
        if (response.status != .ok) {
            log.err("[HAI] listModels failed: HTTP {} | body: <{d} bytes>", .{ response.status, response.body.len });
            log.debug("[HAI] listModels failed body: {s}", .{response.body});
            return error.RequestFailed;
        }

        // Cache the response body (best-effort)
        app_cache.put(cache_key, response.body) catch |err| {
            log.warn("[HAI] Failed to cache models for '{s}': {}", .{ self.config.name, err });
        };

        // Parse response
        return std.json.parseFromSlice(
            common.ModelsResponse,
            self.allocator,
            response.body,
            .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
        ) catch |err| {
            log.err("[HAI] Failed to parse models response: {} | body: <{d} bytes>", .{ err, response.body.len });
            return error.InvalidResponse;
        };
    }

    /// Send a request to HAI Chat Completions API (non-streaming)
    /// Send a non-streaming request to HAI.
    /// Dispatches URL by request type at comptime:
    ///   - OpenAIChat.Request     → chat_completions_path, returns OpenAIChat.Response
    ///   - Anthropic.Request      → messages_path,         returns Anthropic.Response
    ///   - Google.Request         → gemini_path (with {model} substituted), returns Google.Response
    pub fn sendRequest(self: *HaiClient, request: anytype) !http_client.Result(ResponseType(@TypeOf(request)), ErrorType(@TypeOf(request))) {
        const Req = @TypeOf(request);
        const Resp = ResponseType(Req);
        const Err = ErrorType(Req);
        const path = self.pathForRequest(Req);
        const label = comptime requestLabel(Req);

        log.debug("[HAI] [SYNC] " ++ label ++ " - getting access token...", .{});
        const access_token = try self.getAccessToken();
        defer self.allocator.free(access_token);

        var path_buffer: [1024]u8 = undefined;
        const resolved_path = if (Req == Google.Request)
            try resolveGeminiPath(path, request.model, false, &path_buffer)
        else
            path;

        var url_buffer: [1024]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buffer, "{s}{s}", .{ self.api_url, resolved_path });
        log.debug("[HAI] [SYNC] " ++ label ++ " - URL: {f}", .{redact.url(url)});

        var auth_buffer: [4096]u8 = undefined;
        var headers_buf: [3]std.http.Header = undefined;
        const base_headers = try self.buildHeaders(access_token, &auth_buffer, &headers_buf);
        const headers = try client_headers.compose(self.allocator, base_headers, self.config);
        defer client_headers.free(self.allocator, headers);

        log.debug("[HAI] [SYNC] " ++ label ++ " - sending POST request...", .{});
        return self.client.postJsonResult(Resp, Err, url, headers, request) catch |err| {
            log.err("[HAI] [SYNC] " ++ label ++ " failed: {}", .{err});
            return err;
        };
    }

    /// Send a streaming request to HAI.
    /// Dispatches URL by request type at comptime (same as sendRequest).
    pub fn sendStreamingRequest(self: *HaiClient, request: anytype) !http_client.StreamStart(SSEIterator, ErrorType(@TypeOf(request))) {
        const Req = @TypeOf(request);
        const Err = ErrorType(Req);
        const path = self.pathForRequest(Req);
        const label = comptime requestLabel(Req);

        log.debug("[HAI] [STREAM] " ++ label ++ " - getting access token...", .{});
        const access_token = try self.getAccessToken();
        defer self.allocator.free(access_token);

        var path_buffer: [1024]u8 = undefined;
        const resolved_path = if (Req == Google.Request)
            try resolveGeminiPath(path, request.model, true, &path_buffer)
        else
            path;

        var url_buffer: [1024]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buffer, "{s}{s}", .{ self.api_url, resolved_path });
        log.debug("[HAI] [STREAM] " ++ label ++ " - URL: {f}", .{redact.url(url)});

        var auth_buffer: [4096]u8 = undefined;
        var headers_buf: [3]std.http.Header = undefined;
        const base_headers = try self.buildHeaders(access_token, &auth_buffer, &headers_buf);
        // Safe to free after the call: postStreamingResult serializes the headers
        // to the socket during the send (before it returns).
        const headers = try client_headers.compose(self.allocator, base_headers, self.config);
        defer client_headers.free(self.allocator, headers);

        log.debug("[HAI] [STREAM] " ++ label ++ " - sending POST request...", .{});
        return self.client.postStreamingResult(SSEIterator, Err, url, headers, request) catch |err| {
            log.err("[HAI] [STREAM] " ++ label ++ " - POST request failed: {}", .{err});
            return err;
        };
    }

    /// Free a streaming result allocated by sendStreamingRequest
    pub fn freeStreamingResult(self: *HaiClient, result: *StreamingResult) void {
        self.client.freeStreamingResult(SSEIterator, result);
    }

    // ========================================================================
    // Comptime dispatch helpers
    // ========================================================================

    /// Map request type to response type at comptime
    fn ResponseType(comptime Req: type) type {
        if (Req == OpenAIChat.Request) return OpenAIChat.Response;
        if (Req == OpenAIResponses.Request) return OpenAIResponses.Response;
        if (Req == Anthropic.Request) return Anthropic.Response;
        if (Req == Google.Request) return Google.Response;
        @compileError("HaiClient: unsupported request type — expected OpenAIChat.Request, OpenAIResponses.Request, Anthropic.Request, or Google.Request");
    }

    /// Map request type to provider error type at comptime
    fn ErrorType(comptime Req: type) type {
        if (Req == Anthropic.Request) return Anthropic.ErrorResponse;
        if (Req == Google.Request) return Google.ErrorResponse;
        return common.ErrorResponse;
    }

    /// Pick the URL path based on request type
    fn pathForRequest(self: *HaiClient, comptime Req: type) []const u8 {
        if (Req == OpenAIChat.Request) return self.chat_completions_path;
        if (Req == OpenAIResponses.Request) return self.responses_path;
        if (Req == Anthropic.Request) return self.messages_path;
        if (Req == Google.Request) return self.gemini_path;
        @compileError("HaiClient: unsupported request type");
    }

    /// Human-readable label for log messages
    fn requestLabel(comptime Req: type) []const u8 {
        if (Req == OpenAIChat.Request) return "sendRequest(OpenAI)";
        if (Req == OpenAIResponses.Request) return "sendRequest(Responses)";
        if (Req == Anthropic.Request) return "sendRequest(Anthropic)";
        if (Req == Google.Request) return "sendRequest(Gemini)";
        @compileError("HaiClient: unsupported request type");
    }

    /// Build the Gemini request path: `{base}/{model}:{mode}`.
    ///
    /// `base` is the configured `gemini_path` (e.g. "/gemini/v1beta/models");
    /// a trailing '/' is tolerated. The mode depends on the call:
    ///   - non-streaming → `generateContent`
    ///   - streaming     → `streamGenerateContent?alt=sse`
    ///
    /// Example:
    ///   base   = "/gemini/v1beta/models", model = "gemini-4-carbon", streaming = true
    ///   result = "/gemini/v1beta/models/gemini-4-carbon:streamGenerateContent?alt=sse"
    fn resolveGeminiPath(base: []const u8, model: []const u8, streaming: bool, buf: []u8) ![]u8 {
        const trimmed = std.mem.trimEnd(u8, base, "/");
        const mode = if (streaming) "streamGenerateContent?alt=sse" else "generateContent";
        return std.fmt.bufPrint(buf, "{s}/{s}:{s}", .{ trimmed, model, mode });
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

test "resolveGeminiPath: non-streaming uses generateContent" {
    var buf: [256]u8 = undefined;
    const path = try HaiClient.resolveGeminiPath("/gemini/v1beta/models", "gemini-4-carbon", false, &buf);
    try std.testing.expectEqualStrings("/gemini/v1beta/models/gemini-4-carbon:generateContent", path);
}

test "resolveGeminiPath: streaming uses streamGenerateContent with alt=sse" {
    var buf: [256]u8 = undefined;
    const path = try HaiClient.resolveGeminiPath("/gemini/v1beta/models", "gemini-4-carbon", true, &buf);
    try std.testing.expectEqualStrings("/gemini/v1beta/models/gemini-4-carbon:streamGenerateContent?alt=sse", path);
}

test "resolveGeminiPath: trailing slash in base is tolerated" {
    var buf: [256]u8 = undefined;
    const path = try HaiClient.resolveGeminiPath("/gemini/v1beta/models/", "gemini-4-carbon", false, &buf);
    try std.testing.expectEqualStrings("/gemini/v1beta/models/gemini-4-carbon:generateContent", path);
}

// ============================================================================
// Tests — interactive auth through the consumer-supplied authorizer + transport
// ============================================================================

const testing = std.testing;
const token_cache_mod = @import("../../cache/token_cache.zig");

/// Fake identity provider behind the transport (OIDC discovery + token endpoint).
const FakeIdp = struct {
    var discovery_calls: usize = 0;
    var token_calls: usize = 0;
    var last_token_body: [512]u8 = undefined;
    var last_token_body_len: usize = 0;

    fn reset() void {
        discovery_calls = 0;
        token_calls = 0;
        last_token_body_len = 0;
    }

    fn request(allocator: Allocator, req: transport.Request) anyerror!transport.Response {
        const json = if (std.mem.endsWith(u8, req.url, "/.well-known/openid-configuration")) blk: {
            discovery_calls += 1;
            break :blk
            \\{"issuer":"https://idp.test","authorization_endpoint":"https://idp.test/authorize",
            \\ "token_endpoint":"https://idp.test/token","jwks_uri":"https://idp.test/jwks"}
            ;
        } else if (std.mem.eql(u8, req.url, "https://idp.test/token")) blk: {
            token_calls += 1;
            const body = req.body orelse "";
            @memcpy(last_token_body[0..body.len], body);
            last_token_body_len = body.len;
            break :blk
            \\{"access_token":"the-access-token","token_type":"Bearer","expires_in":3600,"refresh_token":"the-refresh-token"}
            ;
        } else return error.UnexpectedUrl;
        return .{ .status = .ok, .body = try allocator.dupe(u8, json), .allocator = allocator };
    }

    fn tokenBody() []const u8 {
        return last_token_body[0..last_token_body_len];
    }

    const transport_impl = transport.Transport{ .request = request };
};

/// Fake consumer authorizer: records the request and answers with a configurable state.
const FakeAuthorizer = struct {
    var calls: usize = 0;
    var auth_url_buf: [1024]u8 = undefined;
    var auth_url_len: usize = 0;
    var port: u16 = 0;
    var path_buf: [64]u8 = undefined;
    var path_len: usize = 0;
    var timeout_ms: u64 = 0;
    var wrong_state = false;
    var fail_with: ?anyerror = null;

    fn reset() void {
        calls = 0;
        auth_url_len = 0;
        wrong_state = false;
        fail_with = null;
    }

    fn authorize(allocator: Allocator, request: auth.AuthorizationRequest) anyerror!auth.AuthorizationResponse {
        calls += 1;
        @memcpy(auth_url_buf[0..request.auth_url.len], request.auth_url);
        auth_url_len = request.auth_url.len;
        port = request.redirect_port;
        @memcpy(path_buf[0..request.redirect_path.len], request.redirect_path);
        path_len = request.redirect_path.len;
        timeout_ms = request.timeout_ms;
        if (fail_with) |e| return e;
        return .{
            .code = try allocator.dupe(u8, "auth-code-123"),
            .state = try allocator.dupe(u8, if (wrong_state) "forged-state" else request.expected_state),
        };
    }

    fn authUrl() []const u8 {
        return auth_url_buf[0..auth_url_len];
    }
};

fn hai_test_config(allocator: Allocator) !std.json.ObjectMap {
    var obj = std.json.ObjectMap{};
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "api_url", .{ .string = "https://api.test" });
    try obj.put(allocator, "client_id", .{ .string = "hai-client" });
    try obj.put(allocator, "auth_domain", .{ .string = "https://idp.test" });
    try obj.put(allocator, "oidc_config_path", .{ .string = "/.well-known/openid-configuration" });
    try obj.put(allocator, "redirect_port", .{ .integer = 8335 });
    try obj.put(allocator, "redirect_path", .{ .string = "/auth-code" });
    try obj.put(allocator, "models_path", .{ .string = "/models" });
    try obj.put(allocator, "chat_completions_path", .{ .string = "/chat" });
    return obj;
}

const HaiFixture = struct {
    obj: std.json.ObjectMap,
    cfg: config_mod.ProviderConfig,

    fn setUp() !HaiFixture {
        app_cache.init(testing.allocator);
        token_cache_mod.init(testing.allocator);
        FakeIdp.reset();
        FakeAuthorizer.reset();
        transport.setTransport(&FakeIdp.transport_impl);
        auth.authorizer.setAuthorizer(&FakeAuthorizer.authorize);

        var f: HaiFixture = undefined;
        f.obj = try hai_test_config(testing.allocator);
        f.cfg = .{ .allocator = testing.allocator, .name = "hai", .raw = .{ .object = f.obj } };
        return f;
    }

    fn tearDown(self: *HaiFixture) void {
        auth.authorizer.setAuthorizer(null);
        transport.setTransport(null);
        self.obj.deinit(testing.allocator);
        token_cache_mod.deinit();
        app_cache.deinit();
    }
};

test "browserAuthFlow: authorizer gets the URL, core verifies state, exchanges and caches the token" {
    var f = try HaiFixture.setUp();
    defer f.tearDown();

    var client = try HaiClient.init(testing.allocator, &f.cfg);
    defer client.deinit();

    const token = try client.browserAuthFlow();
    defer testing.allocator.free(token);
    try testing.expectEqualStrings("the-access-token", token);

    // what the consumer was asked for
    try testing.expectEqual(@as(usize, 1), FakeAuthorizer.calls);
    try testing.expectEqual(@as(u16, 8335), FakeAuthorizer.port);
    try testing.expectEqualStrings("/auth-code", FakeAuthorizer.path_buf[0..FakeAuthorizer.path_len]);
    try testing.expectEqual(@as(u64, 120_000), FakeAuthorizer.timeout_ms);
    const url = FakeAuthorizer.authUrl();
    try testing.expect(std.mem.startsWith(u8, url, "https://idp.test/authorize?response_type=code&client_id=hai-client"));
    try testing.expect(std.mem.indexOf(u8, url, "redirect_uri=http%3A%2F%2Flocalhost%3A8335%2Fauth-code") != null);
    try testing.expect(std.mem.indexOf(u8, url, "code_challenge_method=S256") != null);

    // what core sent to the token endpoint: the code + the PKCE verifier (never given to the consumer)
    try testing.expectEqual(@as(usize, 1), FakeIdp.token_calls);
    const body = FakeIdp.tokenBody();
    try testing.expect(std.mem.indexOf(u8, body, "code=auth-code-123") != null);
    try testing.expect(std.mem.indexOf(u8, body, "code_verifier=") != null);
    try testing.expect(std.mem.indexOf(u8, url, "code_verifier") == null);

    // token is cached -> authenticated
    try testing.expectEqual(AuthStatus.authenticated, client.authStatus());
}

test "browserAuthFlow: a forged state is rejected before any token exchange" {
    var f = try HaiFixture.setUp();
    defer f.tearDown();
    FakeAuthorizer.wrong_state = true;

    var client = try HaiClient.init(testing.allocator, &f.cfg);
    defer client.deinit();

    try testing.expectError(error.StateMismatch, client.browserAuthFlow());
    try testing.expectEqual(@as(usize, 0), FakeIdp.token_calls);
    try testing.expectEqual(AuthStatus.unauthenticated, client.authStatus());
}

test "browserAuthFlow: authorizer errors (timeout, user abort) propagate; nothing is cached" {
    var f = try HaiFixture.setUp();
    defer f.tearDown();
    FakeAuthorizer.fail_with = error.Timeout;

    var client = try HaiClient.init(testing.allocator, &f.cfg);
    defer client.deinit();

    try testing.expectError(error.Timeout, client.browserAuthFlow());
    try testing.expectEqual(@as(usize, 0), FakeIdp.token_calls);
    try testing.expectEqual(AuthStatus.unauthenticated, client.authStatus());
}

test "browserAuthFlow: without an authorizer the login does not start" {
    var f = try HaiFixture.setUp();
    defer f.tearDown();
    auth.authorizer.setAuthorizer(null);

    var client = try HaiClient.init(testing.allocator, &f.cfg);
    defer client.deinit();

    try testing.expectError(error.AuthorizerNotConfigured, client.browserAuthFlow());
    try testing.expectEqual(@as(usize, 0), FakeIdp.token_calls);
}

test "browserAuthFlow: without a transport the failure is explicit" {
    var f = try HaiFixture.setUp();
    defer f.tearDown();
    transport.setTransport(null);

    var client = try HaiClient.init(testing.allocator, &f.cfg);
    defer client.deinit();

    try testing.expectError(error.TransportNotConfigured, client.browserAuthFlow());
    try testing.expectEqual(@as(usize, 0), FakeAuthorizer.calls);
}
