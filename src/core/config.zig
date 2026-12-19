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
const time = @import("time.zig");
const sync = @import("sync.zig");
const app_cache = @import("cache/app_cache.zig");
const Allocator = std.mem.Allocator;
const provider_mod = @import("provider.zig");
const log_mod = @import("log.zig");

// Provider clients — used by auth functions
const CopilotClient = @import("providers/copilot/client.zig").CopilotClient;
const SapAiCoreClient = @import("providers/sap_ai_core/client.zig").SapAiCoreClient;
const HaiClient = @import("providers/hai/client.zig").HaiClient;

// ============================================================================
// Global config singleton — set by wrapper, accessed by core
// ============================================================================

/// One immutable configuration generation, shared by reference counting.
///
/// A request borrows the `Config` for its whole lifetime (provider clients hold
/// pointers into its parsed JSON), and a streaming request can run for minutes —
/// so a reload must never free a config that is still in use. Instead every user
/// takes a `Lease` (refcount + 1) and the generation is freed when the last lease
/// is released after it was replaced.
const Snapshot = struct {
    /// Allocator that created this snapshot (and the owned config, if any). Kept
    /// here so freeing never has to read through `cfg`.
    allocator: Allocator,
    /// The configuration of this generation.
    cfg: *const Config,
    /// Set when core owns `cfg` (a reloaded generation): freed together with the
    /// snapshot. Null when `cfg` is borrowed from the consumer (`set`).
    owned: ?*Config,
    /// The current-generation reference plus one per outstanding lease. Guarded by `g_mutex`.
    refs: usize,
};

/// The current generation (null before `set` / after `clear`). Guarded by `g_mutex`.
var g_current: ?*Snapshot = null;
var g_mutex: sync.Mutex = .{};

/// A counted reference to one configuration generation. Obtain with `acquire()`
/// and give back with `release()`. The `*const Config` from `config()` — and
/// everything borrowed from it, such as `ProviderConfig` pointers — stays valid
/// until `release()`, even if the configuration is reloaded meanwhile.
pub const Lease = struct {
    snapshot: *Snapshot,

    pub fn config(self: Lease) *const Config {
        return self.snapshot.cfg;
    }

    /// Another lease on the same generation (for work that outlives the caller,
    /// e.g. a background task).
    pub fn retain(self: Lease) Lease {
        g_mutex.lock();
        defer g_mutex.unlock();
        self.snapshot.refs += 1;
        return self;
    }

    pub fn release(self: Lease) void {
        dropRef(self.snapshot);
    }
};

/// Drop one reference; frees the snapshot (and its owned config) at zero.
fn dropRef(snapshot: *Snapshot) void {
    g_mutex.lock();
    snapshot.refs -= 1;
    const last = snapshot.refs == 0;
    g_mutex.unlock();
    if (!last) return;

    const allocator = snapshot.allocator;
    if (snapshot.owned) |owned| {
        owned.deinit();
        allocator.destroy(owned);
    }
    allocator.destroy(snapshot);
}

/// Install `snapshot` as the current generation and drop the reference held on the previous one.
fn swapCurrent(snapshot: ?*Snapshot) void {
    g_mutex.lock();
    const old = g_current;
    g_current = snapshot;
    g_mutex.unlock();
    if (old) |o| dropRef(o);
}

/// Set the global config singleton reference.
///
/// Must be called **exactly once** by the wrapper (e.g. `main.zig` or `lib.zig`)
/// after `Config.parseFromJson()` completes successfully. `cfg` stays owned by the
/// caller and must outlive its use (call `clear()` before destroying it).
/// All core modules obtain configuration via `config.acquire()`, so the proxy will
/// panic on the first access if this function was never called.
///
/// Core has no notion of where the configuration document lives (a file, a
/// database, memory, ...): loading and saving it is the consumer's job. Core only
/// receives the parsed `Config` — at startup through this function, and later
/// changes through `stage()` + `Staged.commit()`.
///
/// **Example (wrapper startup)**:
/// ```zig
/// var cfg = try Config.parseFromJson(allocator, parsed);
/// config.set(&cfg);
/// ```
pub fn set(cfg: *const Config) void {
    const snapshot = cfg.allocator.create(Snapshot) catch @panic("out of memory creating config snapshot");
    snapshot.* = .{ .allocator = cfg.allocator, .cfg = cfg, .owned = null, .refs = 1 };
    swapCurrent(snapshot);
}

/// Clear the global config singleton.
/// Must be called before the Config passed to set() is destroyed
/// (e.g. in lib.zig's serverThreadFn defer chain, before the GPA tears down).
/// Any call to acquire() after clear() and before the next set() will
/// panic — that is intentional and preferable to a silent use-after-free.
pub fn clear() void {
    swapCurrent(null);
}

/// Take a lease on the current configuration. Use it for the whole unit of work
/// (a request, an auth flow) and `release()` it afterwards:
///
/// ```zig
/// const lease = config.acquire();
/// defer lease.release();
/// const cfg = lease.config();
/// ```
///
/// This is the primary entry point used by core and handler code to read
/// configuration at runtime. Safe to call from any thread, also while the
/// configuration is being reloaded.
///
/// **Panics** if `set()` has not been called yet.
pub fn acquire() Lease {
    g_mutex.lock();
    defer g_mutex.unlock();
    const snapshot = g_current orelse @panic("config not set — call config.set() first");
    snapshot.refs += 1;
    return .{ .snapshot = snapshot };
}

/// A parsed, not yet active configuration generation (see `stage`).
/// Either `commit()` it or `discard()` it.
pub const Staged = struct {
    snapshot: *Snapshot,

    /// Make this generation current. Requests already running keep the old one
    /// until they finish. Cached model lists of providers whose configuration
    /// changed (or that were added/removed) are dropped.
    pub fn commit(self: Staged) void {
        g_mutex.lock();
        const previous = g_current;
        g_mutex.unlock();
        if (previous) |prev| invalidateChangedProviderCaches(prev.cfg, self.snapshot.cfg);
        swapCurrent(self.snapshot);
    }

    /// Throw this generation away without activating it.
    pub fn discard(self: Staged) void {
        dropRef(self.snapshot);
    }
};

/// Parse `raw_json` (a full `config.json`) into a new configuration generation
/// without activating it, so the caller can persist the document first and only
/// then `commit()` — an unusable document is rejected before anything is written.
///
/// Uses the allocator of the current configuration, which must outlive reloads.
/// Fails with `error.InvalidJson` (not parseable), `error.InvalidConfigFormat`
/// (no usable `providers` object) or other parse errors; the current configuration
/// is untouched on failure.
pub fn stage(raw_json: []const u8) !Staged {
    const lease = acquire();
    defer lease.release();
    const allocator = lease.config().allocator;

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_json, .{ .ignore_unknown_fields = true }) catch {
        return error.InvalidJson;
    };
    // On success `parsed` belongs to the Config; on failure we must free it here.
    var cfg = Config.parseFromJson(allocator, parsed) catch |err| {
        parsed.deinit();
        return err;
    };
    errdefer cfg.deinit();

    const owned = try allocator.create(Config);
    errdefer allocator.destroy(owned);
    owned.* = cfg;

    const snapshot = try allocator.create(Snapshot);
    snapshot.* = .{ .allocator = allocator, .cfg = owned, .owned = owned, .refs = 1 };
    return .{ .snapshot = snapshot };
}

/// Parse and activate `raw_json` in one step (`stage` + `commit`).
pub fn reload(raw_json: []const u8) !void {
    const staged = try stage(raw_json);
    staged.commit();
}

/// Drop cached model lists of providers that differ between `old` and `new`.
/// Tokens are deliberately kept: dropping them would force an interactive login
/// just because an unrelated option changed; users can revoke through the auth API.
fn invalidateChangedProviderCaches(old: *const Config, new: *const Config) void {
    var it = old.providers.iterator();
    while (it.next()) |entry| {
        const changed = if (new.providers.getPtr(entry.key_ptr.*)) |n|
            !jsonEql(entry.value_ptr.raw, n.raw)
        else
            true; // removed
        if (changed) removeModelsCache(entry.key_ptr.*);
    }
    var nit = new.providers.iterator();
    while (nit.next()) |entry| {
        if (!old.providers.contains(entry.key_ptr.*)) removeModelsCache(entry.key_ptr.*); // added
    }
}

fn removeModelsCache(provider_name: []const u8) void {
    var buf: [192]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "models:{s}", .{provider_name}) catch return;
    app_cache.remove(key);
}

/// Deep equality of two JSON values (object key order is irrelevant).
fn jsonEql(a: std.json.Value, b: std.json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |v| v == b.bool,
        .integer => |v| v == b.integer,
        .float => |v| v == b.float,
        .number_string => |v| std.mem.eql(u8, v, b.number_string),
        .string => |v| std.mem.eql(u8, v, b.string),
        .array => |v| blk: {
            if (v.items.len != b.array.items.len) break :blk false;
            for (v.items, b.array.items) |x, y| if (!jsonEql(x, y)) break :blk false;
            break :blk true;
        },
        .object => |v| blk: {
            if (v.count() != b.object.count()) break :blk false;
            var it = v.iterator();
            while (it.next()) |e| {
                const other = b.object.get(e.key_ptr.*) orelse break :blk false;
                if (!jsonEql(e.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
    };
}

/// Provider-specific configuration backed by a raw JSON object.
///
/// Each key inside the top-level `"providers"` object in `config.json` is
/// parsed into a `ProviderConfig`.  The struct does **not** copy data — it
/// holds a reference into the root `std.json.Parsed` tree owned by `Config`,
/// so it remains valid for the lifetime of the parent `Config`.
///
/// Type-safe accessors (`getString`, `getInt`, `getFloat`, `getBool`) let
/// provider client code read values without touching raw JSON directly.
pub const ProviderConfig = struct {
    allocator: std.mem.Allocator,
    /// Provider name taken from the config key (e.g. `"openai"`, `"groq"`, `"anthropic"`).
    name: []const u8,
    /// The raw JSON object for this provider — a reference into the root parsed tree.
    raw: std.json.Value,

    /// Look up a string value by `key` in this provider's JSON object.
    ///
    /// Returns `null` when the key is missing or the value is not a JSON string.
    pub fn getString(self: *const ProviderConfig, key: []const u8) ?[]const u8 {
        const obj = self.raw.object;
        const value = obj.get(key) orelse return null;
        return switch (value) {
            .string => |s| s,
            else => null,
        };
    }

    /// Look up an integer value by `key` in this provider's JSON object.
    ///
    /// Returns `null` when the key is missing or the value is not a JSON integer.
    pub fn getInt(self: *const ProviderConfig, key: []const u8) ?i64 {
        const obj = self.raw.object;
        const value = obj.get(key) orelse return null;
        return switch (value) {
            .integer => |i| i,
            else => null,
        };
    }

    /// Look up a floating-point value by `key` in this provider's JSON object.
    ///
    /// JSON integers are transparently promoted to `f64`, so a config entry
    /// like `"timeout": 30` is returned as `30.0`.
    /// Returns `null` when the key is missing or the value is neither float nor integer.
    pub fn getFloat(self: *const ProviderConfig, key: []const u8) ?f64 {
        const obj = self.raw.object;
        const value = obj.get(key) orelse return null;
        return switch (value) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => null,
        };
    }

    /// Look up a boolean value by `key` in this provider's JSON object.
    ///
    /// Returns `null` when the key is missing or the value is not a JSON boolean.
    pub fn getBool(self: *const ProviderConfig, key: []const u8) ?bool {
        const obj = self.raw.object;
        const value = obj.get(key) orelse return null;
        return switch (value) {
            .bool => |b| b,
            else => null,
        };
    }

    /// Iterate the optional `"headers"` object as (name, value) string pairs.
    ///
    /// Returns an empty iterator when `headers` is absent or not a JSON object,
    /// so callers work uniformly whether or not custom headers are configured.
    /// Non-string values are skipped. Yielded slices are borrowed from the root
    /// parsed tree (stable for the request lifetime; do not free).
    pub fn headerIterator(self: *const ProviderConfig) CustomHeaderIterator {
        const headers_val = self.raw.object.get("headers") orelse return .{ .it = null };
        if (headers_val != .object) return .{ .it = null };
        return .{ .it = headers_val.object.iterator() };
    }

    pub const CustomHeaderIterator = struct {
        it: ?std.json.ObjectMap.Iterator,

        pub const Pair = struct { name: []const u8, value: []const u8 };

        /// Next (name, value) pair whose value is a JSON string; skips others.
        pub fn next(self: *CustomHeaderIterator) ?Pair {
            if (self.it == null) return null;
            while (self.it.?.next()) |entry| {
                switch (entry.value_ptr.*) {
                    .string => |s| return .{ .name = entry.key_ptr.*, .value = s },
                    else => continue, // non-string header value — skip
                }
            }
            return null;
        }
    };

    /// Release resources owned by this provider config.
    ///
    /// Currently a no-op because all data is borrowed from the root parsed
    /// tree (freed by `Config.deinit()`).  Retained for API compatibility so
    /// callers that iterate and deinit individual providers keep compiling.
    pub fn deinit(self: *ProviderConfig) void {
        _ = self;
    }
};

// ============================================================================
// Default Values (single source of truth)
// ============================================================================

/// Compile-time default values for core settings.
///
/// This namespace is the **single source of truth** for defaults used by
/// core modules.  Wrapper-specific defaults (server, statistics, logging)
/// live in the wrapper's own config module.
pub const defaults = struct {
    // ── Provider (shared across all providers) ──────────────────────────
    /// Upstream request timeout in milliseconds (5 min).
    pub const provider_timeout_ms: i64 = 300_000; // 5 min
    /// Maximum upstream response body size in megabytes.
    pub const provider_max_response_size_mb: i64 = 10;
};

/// Token rate for a single provider/model. All values are USD per million tokens.
pub const ModelRate = struct {
    input: f64 = 0.0,
    cache_write: f64 = 0.0,
    cache_read: f64 = 0.0,
    output: f64 = 0.0,
};

/// Cost / budget controls, parsed from the `"cost_controls"` section of `config.json`.
///
/// When `enabled` is `true` the proxy enforces a spending limit:
/// - Requests are rejected with **429 Too Many Requests** once the budget is exhausted.
/// - On startup, if the budget period has expired, both costs **and** token counts
///   are reset before any request is served (see `utils.checkBudgetPeriodOnStartup`).
pub const CostControlsConfig = struct {
    /// Master switch — `false` disables all budget enforcement.
    enabled: bool = false,
    /// Spending limit in USD for the current period.
    budget: f64 = 0.0,
    /// Budget reset period in days.  `0` = lifetime (never resets),
    /// `1` = daily, `30` = monthly, etc.
    days_duration: u32 = 0,
};

/// Core configuration — providers, logging, and cost controls.
///
/// This struct contains only the settings needed by the core library.
/// Wrapper-specific settings (server, statistics) are managed by the
/// wrapper's own config type.
///
/// Owns the root `std.json.Parsed` tree and a hash-map of `ProviderConfig`
/// entries.  All string slices inside nested structs are **borrowed** from
/// the parsed tree, so they remain valid until `deinit()` is called.
///
/// Typical lifecycle:
/// ```
/// var cfg = try Config.parseFromJson(allocator, parsed);
/// defer cfg.deinit();
/// config.set(&cfg);
/// ```
pub const Config = struct {
    allocator: Allocator,
    /// Map of provider name → `ProviderConfig` (e.g. `"openai"` → config object).
    providers: std.StringHashMap(ProviderConfig),
    cost_controls: CostControlsConfig,
    /// Map of `"provider/model"` → `ModelRate`. Keys are heap-allocated; owned by Config.
    rates: std.StringHashMap(ModelRate),
    /// The root parsed JSON tree.  Kept alive so that all borrowed slices
    /// in `ProviderConfig` and other structs remain valid.
    _parsed: std.json.Parsed(std.json.Value),

    /// Parse core configuration from an already-parsed JSON tree.
    ///
    /// The caller provides an `std.json.Parsed(std.json.Value)` obtained by
    /// parsing the config file.  **Ownership of `parsed` transfers to the
    /// returned `Config`** — the caller must NOT deinit it separately.
    ///
    /// The root value must be a JSON object with at least a `"providers"` key.
    /// Optional key `"cost_controls"` is merged with defaults.
    pub fn parseFromJson(allocator: Allocator, parsed: std.json.Parsed(std.json.Value)) !Config {
        // Validate it's an object
        if (parsed.value != .object) {
            log_mod.err("Config must be a JSON object", .{});
            return error.InvalidConfigFormat;
        }

        const root_obj = parsed.value.object;

        // Parse cost controls config (optional, with defaults)
        var cost_controls_config = CostControlsConfig{};
        if (root_obj.get("cost_controls")) |cost_value| {
            if (cost_value == .object) {
                const cost_obj = cost_value.object;
                if (cost_obj.get("enabled")) |v| {
                    if (v == .bool) cost_controls_config.enabled = v.bool;
                }
                if (cost_obj.get("budget")) |v| {
                    if (v == .float) {
                        cost_controls_config.budget = v.float;
                    } else if (v == .integer) {
                        cost_controls_config.budget = @floatFromInt(v.integer);
                    }
                }
                if (cost_obj.get("days_duration")) |v| {
                    if (v == .integer and v.integer >= 0) {
                        cost_controls_config.days_duration = @intCast(v.integer);
                    }
                }
            }
        }

        // Parse rates map (optional): "rates": { "provider/model": { "input": f, ... } }
        var rates = std.StringHashMap(ModelRate).init(allocator);
        errdefer {
            var kit = rates.keyIterator();
            while (kit.next()) |k| allocator.free(k.*);
            rates.deinit();
        }
        if (root_obj.get("rates")) |rates_value| {
            if (rates_value == .object) {
                var rit = rates_value.object.iterator();
                while (rit.next()) |entry| {
                    const key = entry.key_ptr.*;
                    if (entry.value_ptr.* != .object) continue;
                    const obj = entry.value_ptr.*.object;
                    var rate = ModelRate{};
                    if (obj.get("input")) |v| {
                        if (v == .float) rate.input = v.float else if (v == .integer) rate.input = @floatFromInt(v.integer);
                    }
                    if (obj.get("cache_write")) |v| {
                        if (v == .float) rate.cache_write = v.float else if (v == .integer) rate.cache_write = @floatFromInt(v.integer);
                    }
                    if (obj.get("cache_read")) |v| {
                        if (v == .float) rate.cache_read = v.float else if (v == .integer) rate.cache_read = @floatFromInt(v.integer);
                    }
                    if (obj.get("output")) |v| {
                        if (v == .float) rate.output = v.float else if (v == .integer) rate.output = @floatFromInt(v.integer);
                    }
                    const duped_key = try allocator.dupe(u8, key);
                    errdefer allocator.free(duped_key);
                    try rates.put(duped_key, rate);
                }
            }
        }

        // Get providers object
        const providers_value = root_obj.get("providers") orelse {
            log_mod.err("Config must contain 'providers' object", .{});
            return error.InvalidConfigFormat;
        };

        if (providers_value != .object) {
            log_mod.err("'providers' must be a JSON object", .{});
            return error.InvalidConfigFormat;
        }

        // Create provider map
        var providers = std.StringHashMap(ProviderConfig).init(allocator);
        errdefer {
            var it = providers.valueIterator();
            while (it.next()) |prov_config| {
                prov_config.deinit();
            }
            providers.deinit();
        }

        // Iterate over providers and reference their values directly
        var iter = providers_value.object.iterator();
        while (iter.next()) |entry| {
            const provider_name = entry.key_ptr.*;
            const provider_value_ptr = entry.value_ptr;

            if (provider_value_ptr.* != .object) {
                log_mod.err("Provider config must be an object: {s}", .{provider_name});
                return error.InvalidProviderConfig;
            }

            const provider_config = ProviderConfig{
                .allocator = allocator,
                .name = provider_name,
                .raw = provider_value_ptr.*,
            };

            try providers.put(provider_name, provider_config);
        }

        return Config{
            .allocator = allocator,
            .providers = providers,
            .cost_controls = cost_controls_config,
            .rates = rates,
            ._parsed = parsed,
        };
    }

    /// Return a pointer to the `ProviderConfig` for the given `provider`, or
    /// `null` if that provider is not present in the config file.
    pub fn getProviderConfig(self: *const Config, provider: provider_mod.Provider) ?*const ProviderConfig {
        const provider_name = @tagName(provider);
        return self.providers.getPtr(provider_name);
    }

    /// Return `true` if the given `provider` has an entry in the `"providers"`
    /// section of the config file.
    pub fn hasProvider(self: *const Config, provider: provider_mod.Provider) bool {
        const provider_name = @tagName(provider);
        return self.providers.contains(provider_name);
    }

    /// Release all resources owned by this configuration.
    ///
    /// Deinitialises every `ProviderConfig`, the provider hash-map, and the
    /// root parsed JSON tree.  After this call **all** borrowed slices
    /// (provider names, string config values, etc.) become invalid.
    pub fn deinit(self: *Config) void {
        var it = self.providers.valueIterator();
        while (it.next()) |prov_config| {
            prov_config.deinit();
        }
        self.providers.deinit();
        var kit = self.rates.keyIterator();
        while (kit.next()) |k| self.allocator.free(k.*);
        self.rates.deinit();
        self._parsed.deinit();
    }
};

/// Configuration error set, re-exported from `errors.zig`.
///
/// Includes errors such as `InvalidConfigFormat`, `InvalidProviderConfig`,
/// and `HomeNotFound` that can be returned during config loading and
/// validation.
pub const ConfigError = @import("errors.zig").ConfigError;

// ============================================================================
// Provider Auth API
// ============================================================================

/// Unified auth status across all providers.
///
/// - `authenticated` — a valid cached token exists; the provider is ready.
/// - `configured`    — credentials are stored but no token is cached yet
///                     (Copilot-specific: the token store has an OAuth token).
/// - `unauthenticated` — no credentials and no cached token.
pub const AuthStatus = enum {
    authenticated,
    configured,
    unauthenticated,
};

/// Result of `initiateAuth`.
///
/// - `authenticated` — the provider authenticated synchronously (SAP AI Core,
///   HAI).  The caller can report success immediately.
/// - `device_flow`  — a device-flow was started (Copilot).  The caller should
///   show `user_code` + `verification_uri` to the user.  A background poll
///   thread has already been spawned; subsequent calls to `checkAuthStatus`
///   will eventually return `.authenticated`.
/// - `err` — the auth attempt failed.  `message` describes what went wrong.
pub const AuthResult = union(enum) {
    authenticated,
    device_flow: struct {
        user_code: []const u8,
        verification_uri: []const u8,
    },
    err: struct {
        message: []const u8,
    },
};

/// Check authentication status for a provider.
///
/// Returns immediately without blocking or performing network I/O — it only
/// inspects cached tokens and local credential files.
///
/// Unknown or unconfigured provider names return `.unauthenticated`.
pub fn checkAuthStatus(allocator: Allocator, provider_name: []const u8) AuthStatus {
    const lease = acquire();
    defer lease.release();
    const cfg = lease.config();
    const eql = std.mem.eql;

    if (eql(u8, provider_name, "copilot")) {
        // Check device flow state first — if a poll is active or just succeeded
        const df_status = device_flow_state.status.load(.acquire);
        if (df_status == .authenticated) return .authenticated;
        if (df_status == .pending) return .configured;

        const provider_config = cfg.providers.getPtr(provider_name) orelse return .unauthenticated;
        var client = CopilotClient.init(allocator, provider_config) catch return .unauthenticated;
        defer client.deinit();
        return switch (client.authStatus()) {
            .authenticated => .authenticated,
            .configured => .configured,
            .unauthenticated => .unauthenticated,
        };
    }

    if (eql(u8, provider_name, "sap_ai_core")) {
        const provider_config = cfg.providers.getPtr(provider_name) orelse return .unauthenticated;
        var client = SapAiCoreClient.init(allocator, provider_config) catch return .unauthenticated;
        defer client.deinit();
        return switch (client.authStatus()) {
            .authenticated => .authenticated,
            .unauthenticated => .unauthenticated,
        };
    }

    if (eql(u8, provider_name, "hai")) {
        const provider_config = cfg.providers.getPtr(provider_name) orelse return .unauthenticated;
        var client = HaiClient.init(allocator, provider_config) catch return .unauthenticated;
        defer client.deinit();
        return switch (client.authStatus()) {
            .authenticated => .authenticated,
            .unauthenticated => .unauthenticated,
        };
    }

    return .unauthenticated;
}

/// Start authentication for a provider.
///
/// **Copilot:** Returns `.device_flow` with user code and verification URI.
/// A background thread polls GitHub until the user authorises the device;
/// subsequent `checkAuthStatus("copilot")` calls track progress.
/// If a device flow is already pending, returns the in-progress codes.
///
/// **SAP AI Core / HAI:** Blocks until the auth flow completes (client-
/// credentials grant or interactive OIDC login via the consumer-registered
/// authorizer, respectively).  Returns
/// `.authenticated` on success or `.err` on failure.
///
/// Unknown or unconfigured providers return `.err`.
pub fn initiateAuth(allocator: Allocator, provider_name: []const u8) AuthResult {
    const lease = acquire();
    defer lease.release();
    const cfg = lease.config();
    const eql = std.mem.eql;

    if (eql(u8, provider_name, "copilot")) {
        return initiateCopilotAuth(allocator, lease, provider_name);
    }

    if (eql(u8, provider_name, "sap_ai_core")) {
        return initiateSapAiCoreAuth(allocator, cfg, provider_name);
    }

    if (eql(u8, provider_name, "hai")) {
        return initiateHaiAuth(allocator, cfg, provider_name);
    }

    return .{ .err = .{ .message = "Unknown provider" } };
}

/// Revoke cached tokens for a provider.
///
/// Clears the in-memory token cache (and, for Copilot, the stored OAuth
/// token via the token store).  Resets any in-progress device flow state.
///
/// No-op for unknown or unconfigured providers.
pub fn revokeAuth(allocator: Allocator, provider_name: []const u8) void {
    const lease = acquire();
    defer lease.release();
    const cfg = lease.config();
    const eql = std.mem.eql;

    if (eql(u8, provider_name, "copilot")) {
        const provider_config = cfg.providers.getPtr(provider_name) orelse return;
        var client = CopilotClient.init(allocator, provider_config) catch return;
        defer client.deinit();
        client.revokeAuth();
        device_flow_state.status.store(.idle, .release);
        return;
    }

    if (eql(u8, provider_name, "sap_ai_core")) {
        const provider_config = cfg.providers.getPtr(provider_name) orelse return;
        var client = SapAiCoreClient.init(allocator, provider_config) catch return;
        defer client.deinit();
        client.revokeAuth();
        return;
    }

    if (eql(u8, provider_name, "hai")) {
        const provider_config = cfg.providers.getPtr(provider_name) orelse return;
        var client = HaiClient.init(allocator, provider_config) catch return;
        defer client.deinit();
        client.revokeAuth();
        return;
    }
}

// ============================================================================
// Auth internals — Copilot device flow
// ============================================================================

const DeviceFlowStatus = enum(u8) { idle, pending, authenticated, failed };

const DeviceFlowState = struct {
    status: std.atomic.Value(DeviceFlowStatus),
    user_code: [32]u8,
    user_code_len: usize,
    verification_uri: [256]u8,
    verification_uri_len: usize,
};

var device_flow_state: DeviceFlowState = .{
    .status = std.atomic.Value(DeviceFlowStatus).init(.idle),
    .user_code = @splat(0),
    .user_code_len = 0,
    .verification_uri = @splat(0),
    .verification_uri_len = 0,
};

/// Thread args for the background device-flow poll task.
/// Uses fixed-size buffers so it can be allocated with page_allocator
/// (survives after the request's arena allocator is freed).
const DeviceFlowThreadArgs = struct {
    /// Keeps the configuration generation that `provider_config` points into alive
    /// for as long as the detached task runs (released by the task).
    lease: Lease,
    provider_config: *const ProviderConfig,
    device_code: [256]u8,
    device_code_len: usize,
    interval: i64,
    expires_in: i64,
};

fn deviceFlowPollTask(args_ptr: *DeviceFlowThreadArgs) std.Io.Cancelable!void {
    const args = args_ptr.*;
    defer std.heap.page_allocator.destroy(args_ptr);
    defer args.lease.release();

    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const thread_allocator = gpa.allocator();

    var client = CopilotClient.init(thread_allocator, args.provider_config) catch |err| {
        log_mod.err("[auth/copilot] poll thread: failed to init client: {}", .{err});
        device_flow_state.status.store(.failed, .release);
        return;
    };
    defer client.deinit();

    const device_code = args.device_code[0..args.device_code_len];
    client.completeDeviceFlow(device_code, args.interval, args.expires_in) catch |err| {
        log_mod.err("[auth/copilot] device flow poll failed: {}", .{err});
        device_flow_state.status.store(.failed, .release);
        return;
    };

    device_flow_state.status.store(.authenticated, .release);
    log_mod.info("[auth/copilot] device flow completed — authenticated", .{});
}

fn initiateCopilotAuth(allocator: Allocator, lease: Lease, provider_name: []const u8) AuthResult {
    const cfg = lease.config();
    // If a flow is already pending, return the in-progress codes
    const current = device_flow_state.status.load(.acquire);
    if (current == .pending) {
        return .{ .device_flow = .{
            .user_code = device_flow_state.user_code[0..device_flow_state.user_code_len],
            .verification_uri = device_flow_state.verification_uri[0..device_flow_state.verification_uri_len],
        } };
    }

    const provider_config = cfg.providers.getPtr(provider_name) orelse {
        return .{ .err = .{ .message = "Provider not configured" } };
    };

    var client = CopilotClient.init(allocator, provider_config) catch {
        return .{ .err = .{ .message = "Failed to initialize client" } };
    };
    defer client.deinit();

    var result = client.startDeviceFlow() catch {
        return .{ .err = .{ .message = "Failed to start device flow" } };
    };
    defer result.deinit();

    // Store codes in module-level state for subsequent status polls
    const uc_len = @min(result.user_code.len, device_flow_state.user_code.len);
    @memcpy(device_flow_state.user_code[0..uc_len], result.user_code[0..uc_len]);
    device_flow_state.user_code_len = uc_len;

    const uri_len = @min(result.verification_uri.len, device_flow_state.verification_uri.len);
    @memcpy(device_flow_state.verification_uri[0..uri_len], result.verification_uri[0..uri_len]);
    device_flow_state.verification_uri_len = uri_len;

    device_flow_state.status.store(.pending, .release);

    // Spawn background poll thread
    const thread_args = std.heap.page_allocator.create(DeviceFlowThreadArgs) catch {
        device_flow_state.status.store(.failed, .release);
        return .{ .err = .{ .message = "Failed to allocate thread args" } };
    };

    const dc_len = @min(result.device_code.len, thread_args.device_code.len);
    @memcpy(thread_args.device_code[0..dc_len], result.device_code[0..dc_len]);
    thread_args.* = .{
        .lease = lease.retain(),
        .provider_config = provider_config,
        .device_code = thread_args.device_code,
        .device_code_len = dc_len,
        .interval = result.interval,
        .expires_in = result.expires_in,
    };

    // Spawn background poll task via Io.Group.async — true fire-and-forget.
    // Group.async (unlike io.async + await) dispatches the task without
    // blocking the caller. The group is never awaited here; the task runs
    // to completion independently. On dispatch failure the Io backend runs
    // the task inline before returning, so the function always executes.
    const io = time.io();
    var poll_group: std.Io.Group = .init;
    poll_group.@"async"(io, deviceFlowPollTask, .{thread_args});
    // Note: poll_group is intentionally not awaited — the task is detached.
    // Group.async on Threaded always schedules or runs inline, never drops.

    return .{ .device_flow = .{
        .user_code = device_flow_state.user_code[0..device_flow_state.user_code_len],
        .verification_uri = device_flow_state.verification_uri[0..device_flow_state.verification_uri_len],
    } };
}

// ============================================================================
// Auth internals — SAP AI Core (client-credentials, fully automated)
// ============================================================================

fn initiateSapAiCoreAuth(allocator: Allocator, cfg: *const Config, provider_name: []const u8) AuthResult {
    const provider_config = cfg.providers.getPtr(provider_name) orelse {
        return .{ .err = .{ .message = "Provider not configured" } };
    };

    var client = SapAiCoreClient.init(allocator, provider_config) catch {
        return .{ .err = .{ .message = "Failed to initialize client" } };
    };
    defer client.deinit();

    // SAP AI Core uses client-credentials grant — fetch and cache token
    const access_token = client.fetchToken() catch {
        return .{ .err = .{ .message = "Authentication failed" } };
    };
    allocator.free(access_token);

    log_mod.info("[auth/sap_ai_core] auth successful", .{});
    return .authenticated;
}

// ============================================================================
// Auth internals — HAI (browser-based OIDC)
// ============================================================================

/// Global guard preventing concurrent HAI browser auth flows.
/// Only one browserAuthFlow() can run at a time; subsequent callers
/// spin-wait for it to complete, then check the token cache.
var hai_auth_in_progress: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn initiateHaiAuth(allocator: Allocator, cfg: *const Config, provider_name: []const u8) AuthResult {
    const provider_config = cfg.providers.getPtr(provider_name) orelse {
        return .{ .err = .{ .message = "Provider not configured" } };
    };

    // Try to acquire the global HAI auth lock
    if (hai_auth_in_progress.cmpxchgStrong(false, true, .acq_rel, .acquire)) |_| {
        // Another thread is already running browserAuthFlow — wait for it
        log_mod.info("[auth/hai] auth already in progress, waiting...", .{});
        while (hai_auth_in_progress.load(.acquire)) {
            time.sleep(100 * std.time.ns_per_ms);
        }
        // The other thread finished — check if it succeeded by verifying cache
        var check_client = HaiClient.init(allocator, provider_config) catch {
            return .{ .err = .{ .message = "Failed to initialize client" } };
        };
        defer check_client.deinit();
        if (check_client.authStatus() == .authenticated) {
            return .authenticated;
        }
        return .{ .err = .{ .message = "Concurrent auth flow failed" } };
    }
    defer hai_auth_in_progress.store(false, .release);

    var client = HaiClient.init(allocator, provider_config) catch {
        return .{ .err = .{ .message = "Failed to initialize client" } };
    };
    defer client.deinit();

    // HAI requires an interactive OIDC login — this blocks until the consumer's
    // authorizer returns the authorization code (up to 120s timeout).
    const access_token = client.browserAuthFlow() catch |err| {
        if (err == error.AuthorizerNotConfigured) {
            return .{ .err = .{ .message = "No authorizer configured" } };
        }
        return .{ .err = .{ .message = "Authentication failed" } };
    };
    allocator.free(access_token);

    log_mod.info("[auth/hai] auth successful", .{});
    return .authenticated;
}

// ============================================================================
// Unit Tests
// ============================================================================

const testing = std.testing;
const test_support = @import("test_support.zig");

const cfg_v1 =
    \\{"providers":{"openai":{"api_key":"k1"},"gone":{"api_key":"x"},"groq":{"api_key":"g1","compatible":"openai"}}}
;
const cfg_v2 =
    \\{"providers":{"openai":{"api_key":"k1"},"groq":{"compatible":"openai","api_key":"g2"},"fresh":{"api_key":"f","compatible":"openai"}}}
;

fn apiKeyOf(cfg: *const Config, provider: []const u8) ?[]const u8 {
    const p = cfg.providers.getPtr(provider) orelse return null;
    return p.getString("api_key");
}

test "acquire returns the config given to set; clear drops it" {
    var cfg = try test_support.parseConfig(testing.allocator, cfg_v1);
    defer cfg.deinit();
    set(&cfg);
    defer clear();

    const lease = acquire();
    defer lease.release();
    try testing.expect(lease.config() == &cfg);
    try testing.expectEqualStrings("k1", apiKeyOf(lease.config(), "openai").?);
}

test "reload activates the new generation; leases keep the one they were taken on" {
    var base = try test_support.parseConfig(testing.allocator, cfg_v1);
    defer base.deinit();
    set(&base);
    defer clear();

    const old_lease = acquire(); // e.g. a long streaming request
    try reload(cfg_v2);
    const new_lease = acquire();

    // the running request still sees the old providers (and they are still valid memory)
    try testing.expectEqual(@as(u32, 3), old_lease.config().providers.count());
    try testing.expectEqualStrings("g1", apiKeyOf(old_lease.config(), "groq").?);
    try testing.expect(apiKeyOf(old_lease.config(), "fresh") == null);

    // new requests see the reloaded ones
    try testing.expectEqual(@as(u32, 3), new_lease.config().providers.count());
    try testing.expectEqualStrings("g2", apiKeyOf(new_lease.config(), "groq").?);
    try testing.expectEqualStrings("f", apiKeyOf(new_lease.config(), "fresh").?);
    try testing.expect(apiKeyOf(new_lease.config(), "gone") == null);

    old_lease.release(); // last reference of the replaced generation: freed here (leak-checked)
    new_lease.release();
}

test "a retained lease keeps a replaced generation alive for background work" {
    var base = try test_support.parseConfig(testing.allocator, cfg_v1);
    defer base.deinit();
    set(&base);
    defer clear();

    try reload(cfg_v2); // owned generation A becomes current
    const request = acquire();
    const background = request.retain(); // e.g. the Copilot device-flow task
    try reload(cfg_v1); // A is replaced
    request.release(); // the request ends, the background task is still running

    try testing.expectEqualStrings("g2", apiKeyOf(background.config(), "groq").?);
    background.release(); // now A is freed
}

test "stage rejects unusable documents and leaves the current config untouched" {
    var base = try test_support.parseConfig(testing.allocator, cfg_v1);
    defer base.deinit();
    set(&base);
    defer clear();

    try testing.expectError(error.InvalidJson, stage("{not json"));
    try testing.expectError(error.InvalidConfigFormat, stage("{\"nope\":1}"));
    try testing.expectError(error.InvalidConfigFormat, stage("[1,2]"));
    try testing.expectError(error.InvalidConfigFormat, reload("{\"providers\":[]}"));

    const lease = acquire();
    defer lease.release();
    try testing.expect(lease.config() == &base);
}

test "a discarded staged config is never activated and is freed" {
    var base = try test_support.parseConfig(testing.allocator, cfg_v1);
    defer base.deinit();
    set(&base);
    defer clear();

    const staged = try stage(cfg_v2);
    staged.discard();

    const lease = acquire();
    defer lease.release();
    try testing.expect(lease.config() == &base);
}

test "commit drops cached model lists of changed, added and removed providers only" {
    app_cache.init(testing.allocator);
    defer app_cache.deinit();
    try app_cache.put("models:openai", "[]"); // unchanged (only key order differs in v2? no: identical)
    try app_cache.put("models:groq", "[]"); // api_key changed
    try app_cache.put("models:gone", "[]"); // removed
    try app_cache.put("models:fresh", "[]"); // added

    var base = try test_support.parseConfig(testing.allocator, cfg_v1);
    defer base.deinit();
    set(&base);
    defer clear();

    try reload(cfg_v2);

    try testing.expect(app_cache.contains("models:openai"));
    try testing.expect(!app_cache.contains("models:groq"));
    try testing.expect(!app_cache.contains("models:gone"));
    try testing.expect(!app_cache.contains("models:fresh"));
}

test "jsonEql ignores object key order but not values" {
    const alloc = testing.allocator;
    const a = try std.json.parseFromSlice(std.json.Value, alloc, "{\"x\":1,\"y\":[true,null,\"s\"],\"z\":{\"k\":1.5}}", .{});
    defer a.deinit();
    const b = try std.json.parseFromSlice(std.json.Value, alloc, "{\"z\":{\"k\":1.5},\"y\":[true,null,\"s\"],\"x\":1}", .{});
    defer b.deinit();
    const c = try std.json.parseFromSlice(std.json.Value, alloc, "{\"z\":{\"k\":1.5},\"y\":[true,null,\"t\"],\"x\":1}", .{});
    defer c.deinit();
    try testing.expect(jsonEql(a.value, b.value));
    try testing.expect(!jsonEql(a.value, c.value));
}

test "reloading while many threads hold and use leases is safe" {
    var base = try test_support.parseConfig(testing.allocator, cfg_v1);
    defer base.deinit();
    set(&base);
    defer clear();

    const Worker = struct {
        var stop = std.atomic.Value(bool).init(false);
        var reads = std.atomic.Value(usize).init(0);

        fn run() void {
            while (!stop.load(.acquire)) {
                const lease = acquire();
                defer lease.release();
                // touch provider data the way a request does, then hold the lease a bit
                const key = apiKeyOf(lease.config(), "openai") orelse "";
                std.mem.doNotOptimizeAway(key.len);
                _ = reads.fetchAdd(1, .monotonic);
                time.sleep(100 * std.time.ns_per_us);
            }
        }
    };
    Worker.stop.store(false, .release);
    Worker.reads.store(0, .release);

    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{});

    for (0..60) |i| {
        try reload(if (i % 2 == 0) cfg_v2 else cfg_v1);
        time.sleep(1 * std.time.ns_per_ms);
    }
    Worker.stop.store(true, .release);
    for (threads) |t| t.join();

    try testing.expect(Worker.reads.load(.acquire) > 0);
}
