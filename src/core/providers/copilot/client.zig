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

//! GitHub Copilot Provider Client
//!
//! Client for GitHub Copilot API with two-layer token management:
//! 1. GitHub OAuth token (long-lived, from the consumer-supplied `TokenStore` or device flow)
//! 2. Copilot API token (short-lived ~30min, exchanged from OAuth token)
//!
//! Copilot API is OpenAI-compatible, so this client follows the HAI pattern:
//! only client.zig needed, reuses OpenAI types and transformer.

const std = @import("std");
const time = @import("../../time.zig");
const Allocator = std.mem.Allocator;
const OpenAIResponses = @import("../openai/responses_types.zig");
const Anthropic = @import("../anthropic/types.zig");
const OpenAIChat = @import("../openai/chat_types.zig");
const openai_common = @import("../openai/types.zig");
const config_mod = @import("../../config.zig");
const http_client = @import("../../client.zig");
const log = @import("../../log.zig");
const redact = @import("../../redact.zig");
const auth = @import("../../auth/mod.zig");
const app_cache = @import("../../cache/app_cache.zig");
const uri_mod = std.Uri;
const model_router = @import("../model_router.zig");
const client_headers = @import("../client_headers.zig");
const token_store = @import("store.zig");

// ============================================================================
// Comptime request routing helpers
// ============================================================================

/// Returns the API path for a given request type.
fn apiPathFor(comptime Request: type) []const u8 {
    if (Request == Anthropic.Request) return "/v1/messages";
    if (Request == OpenAIChat.Request) return "/chat/completions";
    return "/responses";
}

/// Returns the response type to parse for a given request type.
fn ResponseTypeFor(comptime Request: type) type {
    if (Request == Anthropic.Request) return Anthropic.Response;
    if (Request == OpenAIChat.Request) return OpenAIChat.Response;
    return OpenAIResponses.Response;
}

/// Returns the provider error type for a given request type.
fn ErrorTypeFor(comptime Request: type) type {
    if (Request == Anthropic.Request) return Anthropic.ErrorResponse;
    return openai_common.ErrorResponse;
}

/// Iterator for SSE streaming responses
pub const SSEIterator = http_client.SSEIterator;

/// Result of starting a streaming request
pub const StreamingResult = http_client.SSEResult;

// ============================================================================
// Constants
// ============================================================================

const DEFAULT_CLIENT_ID = "Iv1.b507a08c87ecfe98";
const DEFAULT_EDITOR_VERSION = "vscode/1.388.0";
const DEFAULT_EDITOR_PLUGIN_VERSION = "copilot-chat/0.32.5";
const DEFAULT_USER_AGENT = "GitHubCopilotChat/0.32.5";
const DEFAULT_API_VERSION = "2025-08-20";

const TOKEN_ENDPOINT = "https://api.github.com/copilot_internal/v2/token";
const GITHUB_DEVICE_CODE_URL = "https://github.com/login/device/code";
const GITHUB_ACCESS_TOKEN_URL = "https://github.com/login/oauth/access_token";

const TOKEN_EXPIRY_BUFFER_SECONDS = 60;


// ============================================================================
// Public Types
// ============================================================================

/// Return the transformer tag for a Copilot model name.
pub fn transformerFor(model: []const u8) model_router.TransformerTag {
    return model_router.transformerForModel(model);
}

pub const AuthStatus = enum { authenticated, configured, unauthenticated };

pub const StartDeviceFlowResult = struct {
    user_code: []const u8,
    verification_uri: []const u8,
    device_code: []const u8,
    interval: i64,
    expires_in: i64,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *StartDeviceFlowResult) void {
        self.allocator.free(self.user_code);
        self.allocator.free(self.verification_uri);
        self.allocator.free(self.device_code);
    }
};

// ============================================================================
// Copilot Client
// ============================================================================

pub const CopilotClient = struct {
    allocator: Allocator,
    config: *const config_mod.ProviderConfig,
    client: http_client.HttpClient,

    // Config values with defaults
    client_id: []const u8,
    editor_version: []const u8,
    editor_plugin_version: []const u8,
    user_agent: []const u8,
    api_version: []const u8,

    // Token management
    oauth: auth.OAuth, // handles api_token caching via global token_cache
    api_base: ?[]const u8, // restored from app_cache alongside token

    pub fn init(allocator: Allocator, provider_config: *const config_mod.ProviderConfig) !CopilotClient {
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
            .client_id = provider_config.getString("client_id") orelse DEFAULT_CLIENT_ID,
            .editor_version = provider_config.getString("editor_version") orelse DEFAULT_EDITOR_VERSION,
            .editor_plugin_version = provider_config.getString("editor_plugin_version") orelse DEFAULT_EDITOR_PLUGIN_VERSION,
            .user_agent = provider_config.getString("user_agent") orelse DEFAULT_USER_AGENT,
            .api_version = provider_config.getString("api_version") orelse DEFAULT_API_VERSION,
            .oauth = auth.OAuth.init(allocator, "copilot", provider_config.getString("client_id") orelse DEFAULT_CLIENT_ID),
            .api_base = null,
        };
    }

    // ========================================================================
    // Task 1.3: Exchange OAuth Token for Copilot API Token
    // ========================================================================

    /// GET https://api.github.com/copilot_internal/v2/token
    /// Headers: Authorization: token <oauth_token>  (NOT Bearer!)
    /// Response: { token, expires_at, endpoints: { api: "..." } }
    /// Updates self.api_token, self.api_base, self.token_expires_at
    fn fetchCopilotToken(self: *CopilotClient, oauth_token: []const u8) !void {
        log.info("[Copilot] Exchanging OAuth token for Copilot API token...", .{});

        // Build "token <oauth_token>" auth header
        var auth_buf: [4096]u8 = undefined;
        const auth_value = std.fmt.bufPrint(&auth_buf, "token {s}", .{oauth_token}) catch return error.BufferTooSmall;

        // Use getUncompressed: GitHub's token endpoint returns gzip by default.
        // The core HttpClient now decompresses, but identity is still fine here.
        var response = self.client.getUncompressed(TOKEN_ENDPOINT, &[_]std.http.Header{
            .{ .name = "Authorization", .value = auth_value },
            .{ .name = "Accept", .value = "application/json" },
        }) catch |err| {
            log.err("[Copilot] Token exchange request failed: {}", .{err});
            return error.TokenExchangeFailed;
        };
        defer response.deinit();

        if (response.status == .unauthorized) {
            log.err("[Copilot] OAuth token is invalid or expired (401)", .{});
            return error.InvalidOAuthToken;
        }
        if (response.status == .forbidden) {
            log.err("[Copilot] No Copilot subscription (403)", .{});
            return error.NoCopilotSubscription;
        }
        if (response.status != .ok) {
            log.err("[Copilot] Token exchange failed: HTTP {} | body: {f}", .{ response.status, redact.body(response.body) });
            return error.TokenExchangeFailed;
        }

        // Parse response
        const parsed = std.json.parseFromSlice(
            struct {
                token: []const u8,
                expires_at: i64,
                endpoints: struct {
                    api: []const u8,
                },
            },
            self.allocator,
            response.body,
            .{ .ignore_unknown_fields = true },
        ) catch |err| {
            log.err("[Copilot] Failed to parse token response: {} | body: {f}", .{ err, redact.body(response.body) });
            return error.InvalidTokenResponse;
        };
        defer parsed.deinit();

        // Persist api_token to global token_cache (thread-safe, survives across request instances)
        const now = time.timestamp();
        const expires_in = parsed.value.expires_at - now;
        try self.oauth.cacheTokens(parsed.value.token, null, expires_in);

        // Persist api_base to app_cache
        if (self.api_base) |old| self.allocator.free(old);
        self.api_base = try self.allocator.dupe(u8, parsed.value.endpoints.api);
        app_cache.put("copilot:api_base", self.api_base.?) catch |err| {
            log.warn("[Copilot] Failed to persist api_base to app_cache: {}", .{err});
        };

        log.info("[Copilot] Got API token, expires_in={d}s, api_base={s}", .{
            expires_in,
            self.api_base.?,
        });
    }

    // ========================================================================
    // Task 1.2: Read GitHub OAuth Token from the consumer-supplied store
    // ========================================================================

    /// Read the GitHub OAuth token for this client from the registered `TokenStore`.
    /// Returns `error.TokenNotFound` when no store is registered or it has no token.
    /// Returns duplicated token string (caller must free)
    fn readGitHubToken(self: *CopilotClient) ![]const u8 {
        const store = token_store.getTokenStore() orelse {
            log.debug("[Copilot] No token store registered — OAuth token is not persisted", .{});
            return error.TokenNotFound;
        };

        const maybe_token = store.load(self.allocator, self.client_id) catch |err| {
            log.err("[Copilot] Token store failed to load OAuth token: {}", .{err});
            return err;
        };
        const token = maybe_token orelse {
            log.debug("[Copilot] No stored OAuth token for client '{s}'", .{self.client_id});
            return error.TokenNotFound;
        };

        log.debug("[Copilot] Read OAuth token from token store for client '{s}'", .{self.client_id});
        return token;
    }

    // ========================================================================
    // Task 1.5: Device Flow + Save Token
    // ========================================================================

    /// Start GitHub Device Flow — request device code from GitHub.
    /// Returns device code info that the caller can use to show UI
    /// and later call completeDeviceFlow().
    /// Caller owns the result and must call deinit().
    pub fn startDeviceFlow(self: *CopilotClient) !StartDeviceFlowResult {
        log.info("[Copilot] Starting device flow — requesting device code...", .{});

        const params = auth.DeviceFlowParams{
            .device_code_url = GITHUB_DEVICE_CODE_URL,
            .token_url = GITHUB_ACCESS_TOKEN_URL,
            .client_id = self.client_id,
            .scope = "",
        };

        var device_code = try auth.oauth.requestDeviceCode(self.allocator, &self.client, params);
        defer device_code.deinit();

        // Dupe all strings so the result is self-contained
        const user_code = try self.allocator.dupe(u8, device_code.user_code);
        errdefer self.allocator.free(user_code);
        const verification_uri = try self.allocator.dupe(u8, device_code.verification_uri);
        errdefer self.allocator.free(verification_uri);
        const dc = try self.allocator.dupe(u8, device_code.device_code);

        return StartDeviceFlowResult{
            .allocator = self.allocator,
            .user_code = user_code,
            .verification_uri = verification_uri,
            .device_code = dc,
            .interval = device_code.interval,
            .expires_in = device_code.expires_in,
        };
    }

    /// Complete GitHub Device Flow — poll for token, save to the token store, cache.
    /// This is the blocking part that should run in a background thread when
    /// called from the config handler.
    pub fn completeDeviceFlow(
        self: *CopilotClient,
        device_code: []const u8,
        interval: i64,
        expires_in: i64,
    ) !void {
        const params = auth.DeviceFlowParams{
            .device_code_url = GITHUB_DEVICE_CODE_URL,
            .token_url = GITHUB_ACCESS_TOKEN_URL,
            .client_id = self.client_id,
            .scope = "",
        };

        var token_response = try auth.oauth.pollDeviceToken(
            self.allocator,
            &self.client,
            params,
            device_code,
            interval,
            expires_in,
        );
        defer token_response.deinit();

        log.info("[Copilot] Device flow poll completed — got token", .{});

        // Persist via the token store (best-effort)
        self.saveOAuthToken(token_response.access_token) catch |err| {
            log.warn("[Copilot] Failed to save OAuth token: {}", .{err});
        };

        // Cache the token (expires_in from token response, default 8h for Copilot if zero)
        const expires_in_secs: i64 = if (token_response.expires_in > 0) token_response.expires_in else 28800;
        try self.oauth.cacheTokens(token_response.access_token, token_response.refresh_token, expires_in_secs);
    }

    /// Hand the OAuth token to the registered `TokenStore` (no-op without one).
    fn saveOAuthToken(self: *CopilotClient, access_token: []const u8) !void {
        const store = token_store.getTokenStore() orelse {
            log.debug("[Copilot] No token store registered — OAuth token kept in memory only", .{});
            return;
        };
        try store.save(self.allocator, self.client_id, access_token);
        log.info("[Copilot] Saved OAuth token for client '{s}'", .{self.client_id});
    }

    // ========================================================================
    // Task 1.6: getAccessToken with Caching
    // ========================================================================

    /// Get valid Copilot API token, refreshing if expired.
    /// Also restores api_base from app_cache on cache hit.
    /// Flow:
    /// 1. token_cache hit? -> restore api_base, return token
    /// 2. Acquire fetch lock (thundering herd protection)
    /// 3. Double-check token_cache after lock
    /// 4. readGitHubToken() from the token store; if not found -> deviceFlow()
    /// 5. fetchCopilotToken() -> caches token + api_base
    /// 6. Return api_token
    pub fn getAccessToken(self: *CopilotClient) ![]const u8 {
        // 1. Check token_cache (populated by a previous request/instance)
        if (self.oauth.getCachedToken()) |token| {
            log.debug("[Copilot] Using cached API token", .{});
            // Restore api_base alongside the token
            if (self.api_base == null) {
                if (app_cache.get(self.allocator, "copilot:api_base")) |cached_base| {
                    self.api_base = cached_base; // already duped by app_cache.get
                }
            }
            return token;
        }

        // 2. Acquire fetch lock to prevent thundering herd
        const lock_handle = try self.oauth.acquireFetchLock();
        defer self.oauth.releaseFetchLock(lock_handle);

        // 3. Double-check after acquiring lock
        if (self.oauth.getCachedToken()) |token| {
            log.debug("[Copilot] Token found in cache after acquiring lock", .{});
            if (self.api_base == null) {
                if (app_cache.get(self.allocator, "copilot:api_base")) |cached_base| {
                    self.api_base = cached_base;
                }
            }
            return token;
        }

        // 4. Fetch fresh — read GitHub OAuth token from the token store
        const oauth_token = self.readGitHubToken() catch |err| {
            if (err == error.TokenNotFound) {
                log.warn("[Copilot] No saved token — authenticate via POST /v1/config/copilot/auth", .{});
                return error.AuthRequired;
            }
            return err;
        };
        defer self.allocator.free(oauth_token);

        // 5. Exchange GitHub OAuth token for Copilot API token
        self.fetchCopilotToken(oauth_token) catch |err| {
            if (err == error.InvalidOAuthToken) {
                log.warn("[Copilot] OAuth token expired — re-authenticate via POST /v1/config/copilot/auth", .{});
                return error.AuthRequired;
            }
            return err;
        };

        // 6. Return from cache
        return self.oauth.getCachedToken() orelse error.TokenFetchFailed;
    }

    // ========================================================================
    // API Methods (OpenAI-compatible) — Stories 2, 3, 4
    // ========================================================================

    /// Determine X-Initiator value based on the last message role.
    /// - "agent" if last message is from assistant or tool (autonomous follow-up, free)
    /// - "user" otherwise (user-initiated, consumes premium request)
    /// See: https://docs.github.com/en/copilot/concepts/billing/copilot-requests
    fn determineInitiator(request: anytype) []const u8 {
        const Request = @TypeOf(request);
        if (Request == Anthropic.Request) {
            const msgs = request.messages;
            if (msgs.len == 0) return "user";
            const role = msgs[msgs.len - 1].role;
            return if (role == .assistant) "agent" else "user";
        } else if (Request == OpenAIChat.Request) {
            const msgs = request.messages;
            if (msgs.len == 0) return "user";
            const last = msgs[msgs.len - 1];
            return if (last.role == .assistant or last.role == .tool) "agent" else "user";
        } else {
            switch (request.input) {
                .items => |items| {
                    if (items.len == 0) return "user";
                    const last = items[items.len - 1];
                    if (last != .object) return "user";
                    const role_val = last.object.get("role") orelse return "user";
                    if (role_val != .string) return "user";
                    const role = role_val.string;
                    return if (std.mem.eql(u8, role, "assistant") or std.mem.eql(u8, role, "tool")) "agent" else "user";
                },
                .text => return "user",
            }
        }
    }

    /// Build the required Copilot API headers into caller-provided buffers.
    /// - auth_buf: must be >= 512 bytes (holds "Bearer <token>")
    /// - uuid_buf: must be >= 37 bytes (holds "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx")
    /// - headers_buf: must hold at least 10 entries
    /// Returns slice of populated headers.
    fn buildHeaders(
        self: *CopilotClient,
        access_token: []const u8,
        initiator: []const u8,
        auth_buf: []u8,
        uuid_buf: []u8,
        headers_buf: []std.http.Header,
    ) ![]std.http.Header {
        // Authorization: Bearer <copilot_api_token>
        const auth_value = try std.fmt.bufPrint(auth_buf, "Bearer {s}", .{access_token});

        // x-request-id: random UUIDv4
        var uuid_bytes: [16]u8 = undefined;
        time.io().randomSecure(&uuid_bytes) catch {};
        // Set version (4) and variant bits
        uuid_bytes[6] = (uuid_bytes[6] & 0x0f) | 0x40;
        uuid_bytes[8] = (uuid_bytes[8] & 0x3f) | 0x80;
        const request_id = try std.fmt.bufPrint(
            uuid_buf,
            "{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}",
            .{
                uuid_bytes[0],  uuid_bytes[1],  uuid_bytes[2],  uuid_bytes[3],
                uuid_bytes[4],  uuid_bytes[5],  uuid_bytes[6],  uuid_bytes[7],
                uuid_bytes[8],  uuid_bytes[9],  uuid_bytes[10], uuid_bytes[11],
                uuid_bytes[12], uuid_bytes[13], uuid_bytes[14], uuid_bytes[15],
            },
        );

        log.debug("[Copilot] X-Initiator: {s}", .{initiator});

        headers_buf[0] = .{ .name = "Authorization", .value = auth_value };
        headers_buf[1] = .{ .name = "Content-Type", .value = "application/json" };
        headers_buf[2] = .{ .name = "copilot-integration-id", .value = "vscode-chat" };
        headers_buf[3] = .{ .name = "editor-version", .value = self.editor_version };
        headers_buf[4] = .{ .name = "editor-plugin-version", .value = self.editor_plugin_version };
        headers_buf[5] = .{ .name = "User-Agent", .value = self.user_agent };
        headers_buf[6] = .{ .name = "openai-intent", .value = "conversation-panel" };
        headers_buf[7] = .{ .name = "x-github-api-version", .value = self.api_version };
        headers_buf[8] = .{ .name = "x-request-id", .value = request_id };
        headers_buf[9] = .{ .name = "x-initiator", .value = initiator };

        return headers_buf[0..10];
    }

    /// Build GET headers (8 headers — no Content-Type)
    fn buildGetHeaders(
        self: *CopilotClient,
        access_token: []const u8,
        auth_buf: []u8,
        uuid_buf: []u8,
        headers_buf: []std.http.Header,
    ) ![]std.http.Header {
        // Authorization: Bearer <copilot_api_token>
        const auth_value = try std.fmt.bufPrint(auth_buf, "Bearer {s}", .{access_token});

        // x-request-id: random UUIDv4
        var uuid_bytes: [16]u8 = undefined;
        time.io().randomSecure(&uuid_bytes) catch {};
        uuid_bytes[6] = (uuid_bytes[6] & 0x0f) | 0x40;
        uuid_bytes[8] = (uuid_bytes[8] & 0x3f) | 0x80;
        const request_id = try std.fmt.bufPrint(
            uuid_buf,
            "{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}",
            .{
                uuid_bytes[0],  uuid_bytes[1],  uuid_bytes[2],  uuid_bytes[3],
                uuid_bytes[4],  uuid_bytes[5],  uuid_bytes[6],  uuid_bytes[7],
                uuid_bytes[8],  uuid_bytes[9],  uuid_bytes[10], uuid_bytes[11],
                uuid_bytes[12], uuid_bytes[13], uuid_bytes[14], uuid_bytes[15],
            },
        );

        headers_buf[0] = .{ .name = "Authorization", .value = auth_value };
        headers_buf[1] = .{ .name = "copilot-integration-id", .value = "vscode-chat" };
        headers_buf[2] = .{ .name = "editor-version", .value = self.editor_version };
        headers_buf[3] = .{ .name = "editor-plugin-version", .value = self.editor_plugin_version };
        headers_buf[4] = .{ .name = "User-Agent", .value = self.user_agent };
        headers_buf[5] = .{ .name = "openai-intent", .value = "conversation-panel" };
        headers_buf[6] = .{ .name = "x-github-api-version", .value = self.api_version };
        headers_buf[7] = .{ .name = "x-request-id", .value = request_id };

        return headers_buf[0..8];
    }

    /// Send a non-streaming request. Routes to /v1/messages for Anthropic.Request,
    /// /responses for OpenAIResponses.Request.
    pub fn sendRequest(self: *CopilotClient, request: anytype) !http_client.Result(ResponseTypeFor(@TypeOf(request)), ErrorTypeFor(@TypeOf(request))) {
        const Request = @TypeOf(request);
        log.debug("[Copilot] [SYNC] sendRequest - getting access token...", .{});
        const access_token = try self.getAccessToken();
        defer self.allocator.free(access_token);

        const api_base = self.api_base orelse return error.ApiBaseNotSet;

        var url_buf: [512]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "{s}" ++ apiPathFor(Request), .{api_base});
        log.debug("[Copilot] [SYNC] sendRequest - URL: {f}", .{redact.url(url)});

        var auth_buf: [512]u8 = undefined;
        var uuid_buf: [37]u8 = undefined;
        var headers_buf: [10]std.http.Header = undefined;
        const base_headers = try self.buildHeaders(access_token, determineInitiator(request), &auth_buf, &uuid_buf, &headers_buf);
        const headers = try client_headers.compose(self.allocator, base_headers, self.config);
        defer client_headers.free(self.allocator, headers);

        return self.client.postJsonResult(ResponseTypeFor(Request), ErrorTypeFor(Request), url, headers, request) catch |err| {
            log.err("[Copilot] [SYNC] sendRequest failed: {}", .{err});
            return err;
        };
    }

    /// Send a streaming request. Routes to /v1/messages for Anthropic.Request,
    /// /responses for OpenAIResponses.Request.
    pub fn sendStreamingRequest(self: *CopilotClient, request: anytype) !http_client.StreamStart(SSEIterator, ErrorTypeFor(@TypeOf(request))) {
        const Request = @TypeOf(request);
        const Err = ErrorTypeFor(Request);
        log.debug("[Copilot] [STREAM] sendStreamingRequest - getting access token...", .{});
        const access_token = try self.getAccessToken();
        defer self.allocator.free(access_token);

        const api_base = self.api_base orelse return error.ApiBaseNotSet;

        var url_buf: [512]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "{s}" ++ apiPathFor(Request), .{api_base});
        log.debug("[Copilot] [STREAM] sendStreamingRequest - URL: {f}", .{redact.url(url)});

        var auth_buf: [512]u8 = undefined;
        var uuid_buf: [37]u8 = undefined;
        var headers_buf: [10]std.http.Header = undefined;
        const base_headers = try self.buildHeaders(access_token, determineInitiator(request), &auth_buf, &uuid_buf, &headers_buf);
        // Safe to free after the call: postStreamingResult serializes the headers
        // to the socket during the send (before it returns).
        const headers = try client_headers.compose(self.allocator, base_headers, self.config);
        defer client_headers.free(self.allocator, headers);

        log.debug("[Copilot] [STREAM] sendStreamingRequest - sending POST request...", .{});
        return self.client.postStreamingResult(SSEIterator, Err, url, headers, request) catch |err| {
            log.err("[Copilot] [STREAM] sendStreamingRequest - POST request failed: {}", .{err});
            return err;
        };
    }

    /// Free a streaming result allocated by sendStreamingRequest
    pub fn freeStreamingResult(self: *CopilotClient, result: *StreamingResult) void {
        self.client.freeStreamingResult(SSEIterator, result);
    }

    /// Fetch list of available models from Copilot API.
    /// Results are cached via app_cache. Models are prefixed with "copilot/".
    pub fn listModels(self: *CopilotClient) !std.json.Parsed(openai_common.ModelsResponse) {
        // Build cache key
        var cache_key_buf: [128]u8 = undefined;
        const cache_key = std.fmt.bufPrint(&cache_key_buf, "models:{s}", .{self.config.name}) catch "models:copilot";

        // Check cache
        if (app_cache.get(self.allocator, cache_key)) |cached_body| {
            defer self.allocator.free(cached_body);
            log.debug("[Copilot] Models cache hit for '{s}'", .{self.config.name});

            if (std.json.parseFromSlice(
                openai_common.ModelsResponse,
                self.allocator,
                cached_body,
                .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
            )) |parsed| {
                return parsed;
            } else |_| {
                log.warn("[Copilot] Failed to parse cached models for '{s}', fetching fresh", .{self.config.name});
            }
        }

        log.debug("[Copilot] listModels - getting access token...", .{});
        const access_token = try self.getAccessToken();
        defer self.allocator.free(access_token);
        log.debug("[Copilot] listModels - access token obtained", .{});

        const api_base = self.api_base orelse return error.ApiBaseNotSet;

        // Build URL
        var url_buf: [512]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "{s}/models", .{api_base});
        log.debug("[Copilot] listModels - URL: {f}", .{redact.url(url)});

        // Build GET headers (8, no Content-Type)
        var auth_buf: [512]u8 = undefined;
        var uuid_buf: [37]u8 = undefined;
        var headers_buf: [8]std.http.Header = undefined;
        const headers = try self.buildGetHeaders(access_token, &auth_buf, &uuid_buf, &headers_buf);

        // GET request — use getUncompressed (same gzip concern as token endpoint)
        log.debug("[Copilot] listModels - sending GET request...", .{});
        var response = self.client.getUncompressed(url, headers) catch |err| {
            log.err("[Copilot] listModels - GET request failed: {}", .{err});
            return err;
        };
        defer response.deinit();
        log.debug("[Copilot] listModels - response status: {}, body length: {d}", .{ response.status, response.body.len });

        if (response.status != .ok) {
            log.err("[Copilot] listModels failed: HTTP {} | body: {f}", .{ response.status, redact.body(response.body) });
            return error.RequestFailed;
        }

        // Cache the response body (best-effort)
        app_cache.put(cache_key, response.body) catch |err| {
            log.warn("[Copilot] Failed to cache models for '{s}': {}", .{ self.config.name, err });
        };

        // Parse response
        const parsed = std.json.parseFromSlice(
            openai_common.ModelsResponse,
            self.allocator,
            response.body,
            .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
        ) catch |err| {
            log.err("[Copilot] Failed to parse models response: {} | body: {f}", .{ err, redact.body(response.body) });
            return error.InvalidResponse;
        };

        return parsed;
    }

    // ========================================================================
    // Auth Status & Revoke
    // ========================================================================

    /// Check authentication status without making API calls.
    /// - authenticated: valid token in cache
    /// - configured: the token store has an OAuth token (token may need exchange)
    /// - unauthenticated: no cached token and nothing in the token store
    pub fn authStatus(self: *CopilotClient) AuthStatus {
        // 1. In-memory token cache hit → authenticated
        if (self.oauth.getCachedToken()) |token| {
            self.allocator.free(token);
            log.debug("[Copilot] authStatus: authenticated (token_cache hit)", .{});
            return .authenticated;
        }

        // 2. Token store has an OAuth token → configured
        if (self.hasStoredToken()) {
            log.debug("[Copilot] authStatus: configured (stored OAuth token)", .{});
            return .configured;
        }

        // 3. Neither → unauthenticated
        log.debug("[Copilot] authStatus: unauthenticated", .{});
        return .unauthenticated;
    }

    /// Revoke authentication: clear token cache + delete the stored OAuth token.
    pub fn revokeAuth(self: *CopilotClient) void {
        // Clear in-memory token cache
        self.oauth.clearCache();
        log.info("[Copilot] revokeAuth: cleared token_cache", .{});

        // Delete the stored OAuth token (best-effort)
        const store = token_store.getTokenStore() orelse return;
        store.delete(self.allocator, self.client_id) catch |err| {
            log.warn("[Copilot] revokeAuth: failed to delete stored OAuth token: {}", .{err});
            return;
        };
        log.info("[Copilot] revokeAuth: deleted stored OAuth token for client '{s}'", .{self.client_id});
    }

    /// Check whether the token store holds an OAuth token for this client_id.
    fn hasStoredToken(self: *CopilotClient) bool {
        const store = token_store.getTokenStore() orelse return false;
        const token = store.load(self.allocator, self.client_id) catch return false;
        const t = token orelse return false;
        self.allocator.free(t);
        return true;
    }

    pub fn deinit(self: *CopilotClient) void {
        if (self.api_base) |b| self.allocator.free(b);
        self.client.deinit();
    }
};

// ============================================================================
// Tests — token persistence goes through the consumer-supplied TokenStore
// ============================================================================

const testing = std.testing;
const token_cache_mod = @import("../../cache/token_cache.zig");

/// In-memory TokenStore: records every call and holds one token.
const FakeTokenStore = struct {
    var token: [64]u8 = undefined;
    var token_len: ?usize = null;
    var saved_client_id: [64]u8 = undefined;
    var saved_client_id_len: usize = 0;
    var save_calls: usize = 0;
    var delete_calls: usize = 0;
    var fail_all: bool = false;

    fn reset() void {
        token_len = null;
        saved_client_id_len = 0;
        save_calls = 0;
        delete_calls = 0;
        fail_all = false;
    }

    fn load(allocator: Allocator, client_id: []const u8) anyerror!?[]u8 {
        _ = client_id;
        if (fail_all) return error.StoreDown;
        const n = token_len orelse return null;
        return try allocator.dupe(u8, token[0..n]);
    }

    fn save(_: Allocator, client_id: []const u8, t: []const u8) anyerror!void {
        if (fail_all) return error.StoreDown;
        @memcpy(token[0..t.len], t);
        token_len = t.len;
        @memcpy(saved_client_id[0..client_id.len], client_id);
        saved_client_id_len = client_id.len;
        save_calls += 1;
    }

    fn delete(_: Allocator, _: []const u8) anyerror!void {
        if (fail_all) return error.StoreDown;
        token_len = null;
        delete_calls += 1;
    }

    const store = token_store.TokenStore{ .load = load, .save = save, .delete = delete };
};

fn testClient(cfg: *const config_mod.ProviderConfig) !CopilotClient {
    return CopilotClient.init(testing.allocator, cfg);
}

test "without a token store the OAuth token is not persisted" {
    token_cache_mod.init(testing.allocator);
    defer token_cache_mod.deinit();
    token_store.setTokenStore(null);

    const cfg = config_mod.ProviderConfig{
        .allocator = testing.allocator,
        .name = "copilot",
        .raw = .{ .object = std.json.ObjectMap{} },
    };
    var client = try testClient(&cfg);
    defer client.deinit();

    try testing.expectError(error.TokenNotFound, client.readGitHubToken());
    try testing.expectEqual(AuthStatus.unauthenticated, client.authStatus());
    try client.saveOAuthToken("tok"); // no-op, not an error
    client.revokeAuth(); // no-op, must not crash
}

test "OAuth token round-trips through the token store; client_id is the key" {
    token_cache_mod.init(testing.allocator);
    defer token_cache_mod.deinit();
    FakeTokenStore.reset();
    token_store.setTokenStore(&FakeTokenStore.store);
    defer token_store.setTokenStore(null);

    var obj = std.json.ObjectMap{};
    defer obj.deinit(testing.allocator);
    try obj.put(testing.allocator, "client_id", .{ .string = "Iv1.test" });
    const cfg = config_mod.ProviderConfig{
        .allocator = testing.allocator,
        .name = "copilot",
        .raw = .{ .object = obj },
    };
    var client = try testClient(&cfg);
    defer client.deinit();

    try testing.expectEqual(AuthStatus.unauthenticated, client.authStatus());

    try client.saveOAuthToken("gho_secret");
    try testing.expectEqual(@as(usize, 1), FakeTokenStore.save_calls);
    try testing.expectEqualStrings("Iv1.test", FakeTokenStore.saved_client_id[0..FakeTokenStore.saved_client_id_len]);

    try testing.expectEqual(AuthStatus.configured, client.authStatus());
    const t = try client.readGitHubToken();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("gho_secret", t);

    client.revokeAuth();
    try testing.expectEqual(@as(usize, 1), FakeTokenStore.delete_calls);
    try testing.expectEqual(AuthStatus.unauthenticated, client.authStatus());
    try testing.expectError(error.TokenNotFound, client.readGitHubToken());
}

test "a failing token store surfaces on save but never crashes status/revoke" {
    token_cache_mod.init(testing.allocator);
    defer token_cache_mod.deinit();
    FakeTokenStore.reset();
    FakeTokenStore.fail_all = true;
    token_store.setTokenStore(&FakeTokenStore.store);
    defer token_store.setTokenStore(null);

    const cfg = config_mod.ProviderConfig{
        .allocator = testing.allocator,
        .name = "copilot",
        .raw = .{ .object = std.json.ObjectMap{} },
    };
    var client = try testClient(&cfg);
    defer client.deinit();

    try testing.expectError(error.StoreDown, client.saveOAuthToken("tok"));
    try testing.expectEqual(AuthStatus.unauthenticated, client.authStatus());
    client.revokeAuth();
}
