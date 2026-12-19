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

//! Global metrics tracking for the zig-zag proxy server.
//!
//! Token usage is tracked in a two-layer map (provider → model → TokenUsage),
//! which is the single source of truth for token counts and cost calculations.
//! Network I/O uses atomic counters; process stats (memory, CPU) are supplied by the
//! consumer through `setProcessStatsSource`.
//!
//! Persistence: core does not know where (or whether) usage is stored. The
//! consumer registers a `Store` via `setStore()`; `load()` / `persist()` then
//! exchange a `State` (period start + per-model usage) with it.

const std = @import("std");
const time = @import("time.zig");
const log = @import("log.zig");

// ============================================================================
// Network I/O Counters (atomics — no per-model breakdown needed)
// ============================================================================

/// Total bytes received from clients
var network_rx_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

/// Total bytes sent to clients
var network_tx_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

/// Budget period start timestamp (seconds since epoch). 0 = not set.
var period_start: std.atomic.Value(i64) = std.atomic.Value(i64).init(0);

// ============================================================================
// Per-provider/model token usage map
// ============================================================================

/// Token usage breakdown for a provider+model pair.
pub const TokenUsage = struct {
    input: u64 = 0,
    cache_write: u64 = 0,
    cache_read: u64 = 0,
    output: u64 = 0,
};

/// Per-provider usage snapshot (for reporting).
pub const ProviderUsage = struct {
    provider: []const u8,
    models: []ModelUsage,
};

/// Per-model usage snapshot entry (model name + counts).
pub const ModelUsage = struct {
    model: []const u8,
    usage: TokenUsage,
};

var usage_map: std.StringHashMap(std.StringHashMap(TokenUsage)) = undefined;
var usage_map_lock: @import("sync.zig").RwLock = .{};
var usage_map_alloc: std.mem.Allocator = undefined;
var usage_map_initialized: bool = false;

// ============================================================================
// Public API - Counters
// ============================================================================

/// Increment the cumulative network receive counter by the given number of bytes.
///
/// Called from the HTTP server layer each time data is read from a client connection.
/// Thread-safe: uses an atomic fetch-add with monotonic ordering.
pub fn addNetworkRx(bytes: u64) void {
    _ = network_rx_bytes.fetchAdd(bytes, .monotonic);
}

/// Increment the cumulative network transmit counter by the given number of bytes.
///
/// Called from the HTTP server layer each time data is written to a client connection.
/// Thread-safe: uses an atomic fetch-add with monotonic ordering.
pub fn addNetworkTx(bytes: u64) void {
    _ = network_tx_bytes.fetchAdd(bytes, .monotonic);
}

/// Reset token counters and the per-model usage map for the new budget period.
///
/// Called by `utils.checkAndResetBudgetPeriod()` when the budget period configured in
/// `cost_controls.days_duration` has expired. Zeroes all `TokenUsage` entries in
/// `usage_map` (values zeroed, keys kept) and advances `period_start`.
///
/// Network I/O counters are **not** affected.
pub fn resetCosts() void {
    // Acquire the usage map write lock first so map zeroing and period_start update
    // are atomic with respect to recordUsage.
    if (usage_map_initialized) {
        usage_map_lock.lock();
        var outer = usage_map.iterator();
        while (outer.next()) |provider_entry| {
            var inner = provider_entry.value_ptr.iterator();
            while (inner.next()) |model_entry| {
                model_entry.value_ptr.* = .{};
            }
        }
        period_start.store(time.timestamp(), .monotonic);
        usage_map_lock.unlock();
    } else {
        period_start.store(time.timestamp(), .monotonic);
    }
}

/// Return the budget period start timestamp as seconds since the Unix epoch.
///
/// A return value of `0` means the period has never been initialised — callers
/// (e.g. `utils.checkAndResetBudgetPeriod`) should treat this as "period starts now"
/// and call `resetCosts()` to anchor the timestamp.
/// Thread-safe: uses an atomic load with monotonic ordering.
pub fn getPeriodStart() i64 {
    return period_start.load(.monotonic);
}

/// Set the budget period start (seconds since the Unix epoch).
///
/// For embedders that restore usage themselves (via `recordUsage`) instead of
/// through a `Store`: call this after replaying usage, so the next
/// `utils.enforceBudget` does not treat the period as "never initialised"
/// (`0`) and zero the replayed counters. Thread-safe (atomic store).
pub fn setPeriodStart(ts: i64) void {
    period_start.store(ts, .monotonic);
}

/// Initialize the per-provider/model usage map. Must be called once at startup.
pub fn initUsageMap(allocator: std.mem.Allocator) void {
    usage_map_alloc = allocator;
    usage_map = std.StringHashMap(std.StringHashMap(TokenUsage)).init(allocator);
    usage_map_initialized = true;
}

/// Deinitialize the usage map, freeing all keys and nested maps.
pub fn deinitUsageMap() void {
    if (!usage_map_initialized) return;
    var outer = usage_map.iterator();
    while (outer.next()) |provider_entry| {
        var inner = provider_entry.value_ptr.iterator();
        while (inner.next()) |model_entry| {
            usage_map_alloc.free(model_entry.key_ptr.*);
        }
        provider_entry.value_ptr.deinit();
        usage_map_alloc.free(provider_entry.key_ptr.*);
    }
    usage_map.deinit();
    usage_map_initialized = false;
}

/// Record token usage for a provider+model pair. Thread-safe.
/// Updates usage_map under write lock.
pub fn recordUsage(
    provider_name: []const u8,
    model: []const u8,
    input: u64,
    cache_write: u64,
    cache_read: u64,
    output: u64,
) void {
    if (!usage_map_initialized) return;

    usage_map_lock.lock();
    defer usage_map_lock.unlock();

    // Get or create the inner map for this provider.
    const provider_result = usage_map.getOrPut(provider_name) catch return;
    if (!provider_result.found_existing) {
        const key = usage_map_alloc.dupe(u8, provider_name) catch {
            _ = usage_map.remove(provider_name);
            return;
        };
        provider_result.key_ptr.* = key;
        provider_result.value_ptr.* = std.StringHashMap(TokenUsage).init(usage_map_alloc);
    }
    const inner = provider_result.value_ptr;

    // Get or create the TokenUsage entry for this model.
    const model_result = inner.getOrPut(model) catch return;
    if (!model_result.found_existing) {
        const key = usage_map_alloc.dupe(u8, model) catch {
            _ = inner.remove(model);
            return;
        };
        model_result.key_ptr.* = key;
        model_result.value_ptr.* = .{};
    }
    const entry = model_result.value_ptr;
    entry.input += input;
    entry.cache_write += cache_write;
    entry.cache_read += cache_read;
    entry.output += output;
}

/// Look up token usage for a single provider+model pair.
/// Returns a copy of the TokenUsage (or null if not found). Thread-safe, no allocation.
pub fn getModelUsage(provider_name: []const u8, model: []const u8) ?TokenUsage {
    if (!usage_map_initialized) return null;
    usage_map_lock.lockShared();
    defer usage_map_lock.unlockShared();
    const inner = usage_map.get(provider_name) orelse return null;
    return inner.get(model);
}

/// Iterate all provider+model usage entries under a shared read lock.
/// The callback receives (ctx, provider, model, usage) and must not block or allocate.
pub fn iterateUsage(ctx: anytype, comptime cb: fn (@TypeOf(ctx), []const u8, []const u8, TokenUsage) void) void {
    if (!usage_map_initialized) return;
    usage_map_lock.lockShared();
    defer usage_map_lock.unlockShared();
    var outer = usage_map.iterator();
    while (outer.next()) |provider_entry| {
        var inner = provider_entry.value_ptr.iterator();
        while (inner.next()) |model_entry| {
            cb(ctx, provider_entry.key_ptr.*, model_entry.key_ptr.*, model_entry.value_ptr.*);
        }
    }
}

/// Snapshot the usage map into an owned slice of ProviderUsage.
/// Caller must free with freeUsageSnapshot.
pub fn snapshotUsageByProvider(allocator: std.mem.Allocator) ![]ProviderUsage {
    if (!usage_map_initialized) return &.{};

    usage_map_lock.lockShared();
    defer usage_map_lock.unlockShared();

    var providers = std.ArrayList(ProviderUsage).empty;
    errdefer {
        for (providers.items) |p| {
            allocator.free(p.models);
            allocator.free(p.provider);
        }
        providers.deinit(allocator);
    }

    var outer = usage_map.iterator();
    while (outer.next()) |provider_entry| {
        const provider_name = try allocator.dupe(u8, provider_entry.key_ptr.*);
        errdefer allocator.free(provider_name);

        var models = std.ArrayList(ModelUsage).empty;
        errdefer {
            for (models.items) |m| allocator.free(m.model);
            models.deinit(allocator);
        }

        var inner = provider_entry.value_ptr.iterator();
        while (inner.next()) |model_entry| {
            try models.append(allocator, .{
                .model = try allocator.dupe(u8, model_entry.key_ptr.*),
                .usage = model_entry.value_ptr.*,
            });
        }

        try providers.append(allocator, .{
            .provider = provider_name,
            .models = try models.toOwnedSlice(allocator),
        });
    }

    return providers.toOwnedSlice(allocator);
}

/// Free a snapshot returned by snapshotUsageByProvider.
pub fn freeUsageSnapshot(allocator: std.mem.Allocator, snapshot_slice: []ProviderUsage) void {
    for (snapshot_slice) |p| {
        for (p.models) |m| allocator.free(m.model);
        allocator.free(p.models);
        allocator.free(p.provider);
    }
    allocator.free(snapshot_slice);
}

// ============================================================================
// Process stats — provided by the consumer
// ============================================================================

/// Memory and CPU usage of the host process. Core does not measure these itself
/// (that needs OS-specific calls and file reads); the consumer supplies them.
pub const ProcessStats = struct {
    /// Memory footprint in bytes (0 = unknown).
    memory_bytes: u64 = 0,
    /// Total CPU time (user + system) in **microseconds** (0 = unknown).
    cpu_time_us: u64 = 0,
};

/// Consumer-supplied source of process stats; called by `snapshot()`.
/// Must be cheap and must not block. May be called from any thread.
pub const ProcessStatsSource = *const fn () ProcessStats;

var g_process_stats_source: std.atomic.Value(?ProcessStatsSource) = std.atomic.Value(?ProcessStatsSource).init(null);

/// Register the process-stats source, or pass `null` to unregister. Without a
/// source `snapshot()` reports zero memory and CPU time.
pub fn setProcessStatsSource(source: ?ProcessStatsSource) void {
    g_process_stats_source.store(source, .release);
}

// ============================================================================
// Snapshot for stats reporting
// ============================================================================

/// A point-in-time capture of every tracked metric.
///
/// Returned by `snapshot()` and consumed by the macOS menu-bar app (via C FFI).
/// Token totals are derived by iterating usage_map under a shared read lock.
/// Network and process stats are read from atomic counters.
pub const Snapshot = struct {
    /// Memory footprint of the process in bytes, as reported by the registered
    /// `ProcessStatsSource` (0 if none is registered).
    memory_bytes: u64,
    /// Total CPU time (user + system) consumed by the process, in **microseconds**
    /// (from the registered `ProcessStatsSource`; 0 if none is registered).
    cpu_time_us: u64,
    /// Cumulative bytes received from downstream clients since the process started.
    network_rx_bytes: u64,
    /// Cumulative bytes sent to downstream clients since the process started.
    network_tx_bytes: u64,
/// Cumulative input (prompt) tokens across all LLM requests in the current budget period.
    input_tokens: u64,
    /// Cumulative output (completion) tokens across all LLM requests in the current budget period.
    output_tokens: u64,
    /// Cumulative cache read tokens in the current budget period.
    cache_read_tokens: u64,
    /// Cumulative cache write tokens in the current budget period.
    cache_write_tokens: u64,
};

/// Capture a point-in-time `Snapshot` of all tracked metrics.
/// Token totals are derived by iterating `usage_map` under a shared read lock.
/// Process stats (RSS, CPU) come from the registered `ProcessStatsSource`.
pub fn snapshot() Snapshot {
    const process_stats = if (g_process_stats_source.load(.acquire)) |source| source() else ProcessStats{};

    var input: u64 = 0;
    var output: u64 = 0;
    var cache_read: u64 = 0;
    var cache_write: u64 = 0;

    if (usage_map_initialized) {
        usage_map_lock.lockShared();
        defer usage_map_lock.unlockShared();
        var outer = usage_map.iterator();
        while (outer.next()) |provider_entry| {
            var inner = provider_entry.value_ptr.iterator();
            while (inner.next()) |model_entry| {
                const u = model_entry.value_ptr.*;
                input       += u.input;
                output      += u.output;
                cache_read  += u.cache_read;
                cache_write += u.cache_write;
            }
        }
    }

    return .{
        .memory_bytes     = process_stats.memory_bytes,
        .cpu_time_us      = process_stats.cpu_time_us,
        .network_rx_bytes = network_rx_bytes.load(.monotonic),
        .network_tx_bytes = network_tx_bytes.load(.monotonic),
        .input_tokens     = input,
        .output_tokens    = output,
        .cache_read_tokens  = cache_read,
        .cache_write_tokens = cache_write,
    };
}

// ============================================================================
// Persistence — delegated to a consumer-supplied Store
// ============================================================================

/// Everything that survives a restart: the budget period start and the
/// per-provider/model token usage.
pub const State = struct {
    /// Budget period start (seconds since epoch). 0 = not set.
    period_start: i64,
    /// Usage per provider and model.
    usage: []ProviderUsage,
};

/// Consumer-supplied storage for metrics.
///
/// - `load` returns the previously saved state, or `null` if there is none.
///   All memory in the returned `State` must be allocated with the given
///   allocator with the same layout as `snapshotUsageByProvider` (provider and
///   model names duplicated, `models` slices allocated); core releases it with
///   `freeUsageSnapshot`.
/// - `save` receives a snapshot that is only valid for the duration of the call;
///   `allocator` is scratch memory for the duration of the call.
///
/// Failures are logged as warnings; they never affect request handling.
pub const Store = struct {
    load: *const fn (allocator: std.mem.Allocator) anyerror!?State,
    save: *const fn (allocator: std.mem.Allocator, state: State) anyerror!void,
};

/// Active store. The pointee must outlive its registration (the consumer owns it).
var g_store: std.atomic.Value(?*const Store) = std.atomic.Value(?*const Store).init(null);

/// Register the consumer's store, or pass `null` to disable persistence
/// (the default: metrics then live in memory only).
pub fn setStore(store: ?*const Store) void {
    g_store.store(store, .release);
}

/// Restore persisted metrics from the registered `Store`.
///
/// Restores `usage_map` (provider → model → TokenUsage) and `period_start`.
/// Must be called after `initUsageMap` and before `checkBudgetPeriodOnStartup`.
/// No-op when no store is registered.
pub fn load() void {
    if (!usage_map_initialized) return;
    const store = g_store.load(.acquire) orelse return;

    const loaded = store.load(usage_map_alloc) catch |err| {
        log.warn("Failed to load persisted metrics: {}", .{err});
        return;
    } orelse {
        log.debug("No persisted metrics, starting fresh", .{});
        return;
    };
    defer freeUsageSnapshot(usage_map_alloc, loaded.usage);

    period_start.store(loaded.period_start, .monotonic);

    var total_input: u64 = 0;
    var total_output: u64 = 0;
    for (loaded.usage) |provider_usage| {
        for (provider_usage.models) |model_usage| {
            // Write lock not needed — called before the server starts.
            const provider_result = usage_map.getOrPut(provider_usage.provider) catch continue;
            if (!provider_result.found_existing) {
                const key = usage_map_alloc.dupe(u8, provider_usage.provider) catch {
                    _ = usage_map.remove(provider_usage.provider);
                    continue;
                };
                provider_result.key_ptr.* = key;
                provider_result.value_ptr.* = std.StringHashMap(TokenUsage).init(usage_map_alloc);
            }
            const inner = provider_result.value_ptr;
            const model_result = inner.getOrPut(model_usage.model) catch continue;
            if (!model_result.found_existing) {
                const key = usage_map_alloc.dupe(u8, model_usage.model) catch {
                    _ = inner.remove(model_usage.model);
                    continue;
                };
                model_result.key_ptr.* = key;
            }
            model_result.value_ptr.* = model_usage.usage;
            total_input += model_usage.usage.input;
            total_output += model_usage.usage.output;
        }
    }

    log.info("Loaded persisted metrics: in_tokens={d}, out_tokens={d}, period_start={d}", .{
        total_input, total_output, period_start.load(.monotonic),
    });
}

/// Hand `usage_map` and `period_start` to the registered `Store`.
/// No-op when no store is registered or the usage map is not initialised.
pub fn persist() void {
    if (!usage_map_initialized) return;
    const store = g_store.load(.acquire) orelse return;

    const usage = snapshotUsageByProvider(usage_map_alloc) catch |err| {
        log.warn("Failed to snapshot metrics for persistence: {}", .{err});
        return;
    };
    defer freeUsageSnapshot(usage_map_alloc, usage);

    store.save(usage_map_alloc, .{
        .period_start = period_start.load(.monotonic),
        .usage = usage,
    }) catch |err| {
        log.warn("Failed to persist metrics: {}", .{err});
    };
}

// ============================================================================
// Tests — persistence goes through the consumer-supplied Store
// ============================================================================

const testing = std.testing;

/// In-memory Store holding one State; records calls.
const FakeStore = struct {
    var saved_period_start: i64 = -1;
    var saved_input: u64 = 0;
    var saved_models: usize = 0;
    var save_calls: usize = 0;
    var load_calls: usize = 0;
    var stored: ?State = null; // returned by load (allocated with testing.allocator)
    var fail: bool = false;

    fn reset() void {
        saved_period_start = -1;
        saved_input = 0;
        saved_models = 0;
        save_calls = 0;
        load_calls = 0;
        stored = null;
        fail = false;
    }

    fn fakeLoad(allocator: std.mem.Allocator) anyerror!?State {
        load_calls += 1;
        if (fail) return error.StoreDown;
        const st = stored orelse return null;
        // hand out a fresh copy, like a real store reading from storage would
        const models = try allocator.alloc(ModelUsage, st.usage[0].models.len);
        for (st.usage[0].models, 0..) |m, i| {
            models[i] = .{ .model = try allocator.dupe(u8, m.model), .usage = m.usage };
        }
        const usage = try allocator.alloc(ProviderUsage, 1);
        usage[0] = .{ .provider = try allocator.dupe(u8, st.usage[0].provider), .models = models };
        return .{ .period_start = st.period_start, .usage = usage };
    }

    fn fakeSave(_: std.mem.Allocator, state: State) anyerror!void {
        save_calls += 1;
        if (fail) return error.StoreDown;
        saved_period_start = state.period_start;
        saved_models = 0;
        saved_input = 0;
        for (state.usage) |p| {
            for (p.models) |m| {
                saved_models += 1;
                saved_input += m.usage.input;
            }
        }
    }

    const store = Store{ .load = fakeLoad, .save = fakeSave };
};

fn resetMetricsGlobals() void {
    setStore(null);
    period_start.store(0, .monotonic);
}

test "persist hands period_start and usage to the store" {
    resetMetricsGlobals();
    FakeStore.reset();
    setStore(&FakeStore.store);
    defer resetMetricsGlobals();

    initUsageMap(testing.allocator);
    defer deinitUsageMap();
    recordUsage("openai", "gpt-4o", 100, 0, 0, 50);
    recordUsage("openai", "gpt-4o-mini", 11, 0, 0, 5);
    setPeriodStart(1234);

    persist();

    try testing.expectEqual(@as(usize, 1), FakeStore.save_calls);
    try testing.expectEqual(@as(i64, 1234), FakeStore.saved_period_start);
    try testing.expectEqual(@as(usize, 2), FakeStore.saved_models);
    try testing.expectEqual(@as(u64, 111), FakeStore.saved_input);
}

test "load restores usage and period_start from the store" {
    resetMetricsGlobals();
    FakeStore.reset();
    setStore(&FakeStore.store);
    defer resetMetricsGlobals();

    var models = [_]ModelUsage{.{ .model = "gpt-4o", .usage = .{ .input = 9, .cache_write = 1, .cache_read = 2, .output = 3 } }};
    var usage = [_]ProviderUsage{.{ .provider = "openai", .models = &models }};
    FakeStore.stored = .{ .period_start = 777, .usage = &usage };

    initUsageMap(testing.allocator);
    defer deinitUsageMap();
    load();

    try testing.expectEqual(@as(i64, 777), getPeriodStart());
    try testing.expectEqual(TokenUsage{ .input = 9, .cache_write = 1, .cache_read = 2, .output = 3 }, getModelUsage("openai", "gpt-4o").?);
}

test "load with nothing stored, a failing store, or no store leaves metrics untouched" {
    resetMetricsGlobals();
    FakeStore.reset();
    defer resetMetricsGlobals();

    initUsageMap(testing.allocator);
    defer deinitUsageMap();

    setStore(&FakeStore.store);
    load(); // load returns null
    try testing.expectEqual(@as(usize, 1), FakeStore.load_calls);
    try testing.expectEqual(@as(i64, 0), getPeriodStart());

    FakeStore.fail = true;
    load(); // failure is logged, not propagated
    persist(); // ditto for save
    try testing.expectEqual(@as(i64, 0), getPeriodStart());

    setStore(null);
    load();
    persist();
    try testing.expect(getModelUsage("openai", "gpt-4o") == null);
}

test "setPeriodStart stores the value atomically" {
    resetMetricsGlobals();
    defer resetMetricsGlobals();
    setPeriodStart(42);
    try testing.expectEqual(@as(i64, 42), getPeriodStart());
}

test "snapshot reports process stats from the registered source, zeros without one" {
    const Source = struct {
        fn stats() ProcessStats {
            return .{ .memory_bytes = 123, .cpu_time_us = 456 };
        }
    };
    defer setProcessStatsSource(null);

    setProcessStatsSource(null);
    const none = snapshot();
    try testing.expectEqual(@as(u64, 0), none.memory_bytes);
    try testing.expectEqual(@as(u64, 0), none.cpu_time_us);

    setProcessStatsSource(&Source.stats);
    const some = snapshot();
    try testing.expectEqual(@as(u64, 123), some.memory_bytes);
    try testing.expectEqual(@as(u64, 456), some.cpu_time_us);
}
