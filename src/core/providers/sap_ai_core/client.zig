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
const SapAiCore = @import("types.zig");
const config_mod = @import("../../config.zig");
const http_client = @import("../../client.zig");
const auth = @import("../../auth/mod.zig");
const log = @import("../../log.zig");
const redact = @import("../../redact.zig");
const app_cache = @import("../../cache/app_cache.zig");
const client_headers = @import("../client_headers.zig");

/// Iterator for SSE streaming responses
pub const SSEIterator = http_client.SSEIterator;

/// Result of starting a streaming request
pub const StreamingResult = http_client.SSEResult;

pub const AuthStatus = enum { authenticated, unauthenticated };

pub const SapAiCoreClient = struct {
    allocator: std.mem.Allocator,
    api_domain: []const u8,
    deployment_id: []const u8,
    resource_group: []const u8,
    oauth_client_secret: []const u8,
    token_endpoint: []const u8,
    config: *const config_mod.ProviderConfig,
    client: http_client.HttpClient,
    oauth: auth.OAuth,

    // Owned memory for token_endpoint
    token_endpoint_buf: []u8,

    pub fn init(allocator: std.mem.Allocator, provider_config: *const config_mod.ProviderConfig) !SapAiCoreClient {
        const api_domain = provider_config.getString("api_domain") orelse {
            log.err("SAP AI Core provider config missing 'api_domain' field", .{});
            return error.MissingApiDomain;
        };

        const deployment_id = provider_config.getString("deployment_id") orelse {
            log.err("SAP AI Core provider config missing 'deployment_id' field", .{});
            return error.MissingDeploymentId;
        };

        const resource_group = provider_config.getString("resource_group") orelse {
            log.err("SAP AI Core provider config missing 'resource_group' field", .{});
            return error.MissingResourceGroup;
        };

        const oauth_domain = provider_config.getString("oauth_domain") orelse {
            log.err("SAP AI Core provider config missing 'oauth_domain' field", .{});
            return error.MissingOAuthDomain;
        };

        const oauth_client_id = provider_config.getString("oauth_client_id") orelse {
            log.err("SAP AI Core provider config missing 'oauth_client_id' field", .{});
            return error.MissingOAuthClientId;
        };

        const oauth_client_secret = provider_config.getString("oauth_client_secret") orelse {
            log.err("SAP AI Core provider config missing 'oauth_client_secret' field", .{});
            return error.MissingOAuthClientSecret;
        };

        const timeout_ms = provider_config.getInt("timeout_ms") orelse config_mod.defaults.provider_timeout_ms;
        const max_response_size_mb = provider_config.getInt("max_response_size_mb") orelse config_mod.defaults.provider_max_response_size_mb;

        // Build token endpoint URL (owned memory)
        const token_endpoint_buf = try std.fmt.allocPrint(allocator, "{s}/oauth/token", .{oauth_domain});

        return .{
            .allocator = allocator,
            .api_domain = api_domain,
            .deployment_id = deployment_id,
            .resource_group = resource_group,
            .oauth_client_secret = oauth_client_secret,
            .token_endpoint = token_endpoint_buf,
            .token_endpoint_buf = token_endpoint_buf,
            .config = provider_config,
            .client = http_client.HttpClient.initWithOptions(
                allocator,
                @intCast(timeout_ms),
                @intCast(max_response_size_mb * 1024 * 1024),
                null,
            ),
            // Use oauth_domain as cache key (unique per SAP AI Core instance)
            .oauth = auth.OAuth.init(allocator, oauth_domain, oauth_client_id),
        };
    }

    pub fn deinit(self: *SapAiCoreClient) void {
        self.allocator.free(self.token_endpoint_buf);
        self.client.deinit();
    }

    /// Build headers for SAP AI Core API (requires access token).
    /// `auth_value` must be "Bearer <access_token>", heap-allocated by the
    /// caller: XSUAA JWTs are unbounded (8KB+ observed with many scopes), so
    /// a fixed-size stack buffer overflows with error.NoSpaceLeft.
    fn buildHeaders(self: *SapAiCoreClient, auth_value: []const u8, headers_buf: []std.http.Header) ![]std.http.Header {
        headers_buf[0] = .{ .name = "Authorization", .value = auth_value };
        headers_buf[1] = .{ .name = "ai-resource-group", .value = self.resource_group };
        headers_buf[2] = .{ .name = "Content-Type", .value = "application/json" };

        return headers_buf[0..3];
    }

    /// Fetch list of available models from SAP AI Core
    pub fn listModels(self: *SapAiCoreClient) !std.json.Parsed(SapAiCore.SapModelsResponse) {
        // Build cache key using provider name from config
        var cache_key_buf: [128]u8 = undefined;
        const cache_key = std.fmt.bufPrint(&cache_key_buf, "models:{s}", .{self.config.name}) catch "models:sap_ai_core";

        // Check cache
        if (app_cache.get(self.allocator, cache_key)) |cached_body| {
            defer self.allocator.free(cached_body);
            log.debug("Models cache hit for '{s}'", .{self.config.name});

            if (std.json.parseFromSlice(
                SapAiCore.SapModelsResponse,
                self.allocator,
                cached_body,
                .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
            )) |parsed| {
                return parsed;
            } else |_| {
                log.warn("Failed to parse cached models for '{s}', fetching fresh", .{self.config.name});
            }
        }

        // Get access token
        const access_token = try self.getAccessToken();
        defer self.allocator.free(access_token);

        // Build URL
        var url_buffer: [512]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buffer, "{s}/v2/lm/scenarios/foundation-models/models", .{self.api_domain});

        // Build headers. Heap-allocate "Bearer <token>": JWTs are unbounded
        // (8KB+ observed), a fixed buffer overflows with error.NoSpaceLeft.
        const auth_value = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{access_token});
        defer self.allocator.free(auth_value);
        var headers_buf: [3]std.http.Header = undefined;
        const headers = try self.buildHeaders(auth_value, &headers_buf);

        // Make GET request
        var response = try self.client.getJson(url, headers);
        defer response.deinit();

        // Check status code
        if (response.status != .ok) {
            return self.handleErrorResponse(response.status);
        }

        // Cache the response body (best-effort)
        app_cache.put(cache_key, response.body) catch |err| {
            log.warn("Failed to cache models for '{s}': {}", .{ self.config.name, err });
        };

        // Parse response
        return std.json.parseFromSlice(
            SapAiCore.SapModelsResponse,
            self.allocator,
            response.body,
            .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
        ) catch |err| {
            log.err("Failed to parse SAP AI Core models response: {}", .{err});
            return error.InvalidResponse;
        };
    }

    /// Get a valid cached access token.
    /// Returns `error.AuthRequired` when no cached token exists —
    /// the caller should trigger auth via `POST /v1/config/sap_ai_core/auth`.
    /// Returns duplicated token that caller must free.
    pub fn getAccessToken(self: *SapAiCoreClient) ![]const u8 {
        // 1. Check if we have a valid cached token
        if (self.oauth.getCachedToken()) |token| {
            log.debug("SAP AI Core: Using cached access token", .{});
            return token;
        }

        // 2. Acquire fetch lock to prevent thundering herd
        const lock_handle = try self.oauth.acquireFetchLock();
        defer self.oauth.releaseFetchLock(lock_handle);

        // 3. Check cache again (another thread may have fetched while we waited)
        if (self.oauth.getCachedToken()) |token| {
            log.debug("SAP AI Core: Token found in cache after acquiring lock", .{});
            return token;
        }

        // 4. No cached token — require explicit auth
        log.warn("SAP AI Core: No valid token — authenticate via POST /v1/config/sap_ai_core/auth", .{});
        return error.AuthRequired;
    }

    /// Fetch a new token using OAuth client-credentials grant.
    /// Called explicitly by the config auth API (`POST /v1/config/sap_ai_core/auth`).
    /// Returns duplicated access_token (caller must free).
    pub fn fetchToken(self: *SapAiCoreClient) ![]const u8 {
        log.info("SAP AI Core: Fetching new OAuth token via client_credentials", .{});
        var tokens = try auth.oauth.fetchClientCredentials(self.allocator, &self.client, .{
            .token_endpoint = self.token_endpoint,
            .client_id = self.oauth.client_id,
            .client_secret = self.oauth_client_secret,
        });
        defer tokens.deinit();

        // Cache token (no refresh_token for client_credentials)
        try self.oauth.cacheTokens(tokens.access_token, null, tokens.expires_in);

        return self.allocator.dupe(u8, tokens.access_token);
    }

    /// Build the API endpoint URL
    fn buildApiUrl(self: *SapAiCoreClient, buffer: []u8) ![]const u8 {
        return try std.fmt.bufPrint(buffer, "{s}/v2/inference/deployments/{s}/v2/completion", .{
            self.api_domain,
            self.deployment_id,
        });
    }

    /// Send a request to SAP AI Core Orchestration API (non-streaming)
    pub fn sendRequest(
        self: *SapAiCoreClient,
        request: SapAiCore.Request,
    ) !http_client.Result(SapAiCore.Response, SapAiCore.ErrorResponse) {
        return self.sendRequestOnce(request);
    }

    /// Internal method to send a single request without retry logic
    fn sendRequestOnce(
        self: *SapAiCoreClient,
        request: SapAiCore.Request,
    ) !http_client.Result(SapAiCore.Response, SapAiCore.ErrorResponse) {
        // Get access token
        const access_token = try self.getAccessToken();
        defer self.allocator.free(access_token);

        // Build URL
        var url_buffer: [512]u8 = undefined;
        const url = try self.buildApiUrl(&url_buffer);

        // Build headers. Heap-allocate "Bearer <token>": JWTs are unbounded
        // (8KB+ observed), a fixed buffer overflows with error.NoSpaceLeft.
        const auth_value = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{access_token});
        defer self.allocator.free(auth_value);
        var headers_buf: [3]std.http.Header = undefined;
        const base_headers = try self.buildHeaders(auth_value, &headers_buf);
        const headers = try client_headers.compose(self.allocator, base_headers, self.config);
        defer client_headers.free(self.allocator, headers);

        // Serialize request to JSON
        var request_body = std.ArrayList(u8).empty;
        defer request_body.deinit(self.allocator);
        try request_body.print(self.allocator, "{f}", .{std.json.fmt(request, .{})});

        // Log request for debugging
        log.debug("[SAP] [SYNC] Request payload: {s}", .{request_body.items});

        // Make POST request
        var response = try self.client.postForm(url, headers, request_body.items);
        defer response.deinit();

        log.debug("[SAP] [SYNC] Response: status={} body={s}", .{ response.status, response.body });

        if (response.status != .ok) {
            log.err("[SAP] [SYNC] Request failed. Status: {} | URL: {f} | Request: <{d} bytes> | Response: <{d} bytes>", .{ response.status, redact.url(url), request_body.items.len, response.body.len });
            const parsed_err = std.json.parseFromSlice(
                SapAiCore.ErrorResponse,
                self.allocator,
                response.body,
                .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
            ) catch |err| {
                log.err("[SAP] [SYNC] Failed to parse error response: {} | body: <{d} bytes>", .{ err, response.body.len });
                return self.handleErrorResponse(response.status);
            };
            return .{ .err = .{ .status = response.status, .body = parsed_err } };
        }

        // Parse response JSON
        const parsed_ok = std.json.parseFromSlice(
            SapAiCore.Response,
            self.allocator,
            response.body,
            .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
        ) catch |err| {
            log.err("[SAP] [SYNC] Failed to parse response: {} | Body: <{d} bytes>", .{ err, response.body.len });
            return error.InvalidResponse;
        };
        return .{ .ok = parsed_ok };
    }

    const errors_mod = @import("../../errors.zig");

    fn handleErrorResponse(self: *SapAiCoreClient, status: std.http.Status) errors_mod.UpstreamHttpError {
        _ = self;
        return errors_mod.statusToError(status);
    }

    // ========================================================================
    // Auth Status & Revoke
    // ========================================================================

    /// Check authentication status without making API calls.
    /// - authenticated: valid token in cache
    /// - unauthenticated: no token
    pub fn authStatus(self: *SapAiCoreClient) AuthStatus {
        if (self.oauth.getCachedToken()) |token| {
            self.allocator.free(token);
            log.debug("SAP AI Core: authStatus: authenticated (token_cache hit)", .{});
            return .authenticated;
        }
        log.debug("SAP AI Core: authStatus: unauthenticated", .{});
        return .unauthenticated;
    }

    /// Revoke authentication: clear token cache.
    pub fn revokeAuth(self: *SapAiCoreClient) void {
        self.oauth.clearCache();
        log.info("SAP AI Core: revokeAuth: cleared token_cache", .{});
    }

    /// Send a streaming request to SAP AI Core Orchestration API
    pub fn sendStreamingRequest(
        self: *SapAiCoreClient,
        request: SapAiCore.Request,
    ) !http_client.StreamStart(SSEIterator, SapAiCore.ErrorResponse) {
        // Get access token
        const access_token = try self.getAccessToken();
        defer self.allocator.free(access_token);

        // Build URL
        var url_buffer: [512]u8 = undefined;
        const url = try self.buildApiUrl(&url_buffer);
        log.debug("[SAP] [STREAM] Request URL: {f}", .{redact.url(url)});

        // Log request payload for debugging
        var request_body = std.ArrayList(u8).empty;
        defer request_body.deinit(self.allocator);
        request_body.print(self.allocator, "{f}", .{std.json.fmt(request, .{})}) catch {};
        log.debug("[SAP] [STREAM] Request payload: {s}", .{request_body.items});

        // Build headers. Heap-allocate "Bearer <token>": JWTs are unbounded
        // (8KB+ observed), a fixed buffer overflows with error.NoSpaceLeft.
        const auth_value = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{access_token});
        defer self.allocator.free(auth_value);
        var headers_buf: [3]std.http.Header = undefined;
        const base_headers = try self.buildHeaders(auth_value, &headers_buf);
        // Safe to free after the call: postStreamingResult serializes the headers
        // to the socket during the send (before it returns).
        const headers = try client_headers.compose(self.allocator, base_headers, self.config);
        defer client_headers.free(self.allocator, headers);

        return self.client.postStreamingResult(SSEIterator, SapAiCore.ErrorResponse, url, headers, request);
    }

    /// Free a streaming result allocated by sendStreamingRequest
    pub fn freeStreamingResult(self: *SapAiCoreClient, result: *StreamingResult) void {
        self.client.freeStreamingResult(SSEIterator, result);
    }
};
