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
const config_mod = @import("config.zig");
const log = @import("log.zig");
const metrics = @import("metrics.zig");
const pricing = @import("pricing.zig");
const errors_mod = @import("errors.zig");

/// Result of parsing a `"provider/model-name"` string via `parseModelString`.
///
/// Both fields are heap-allocated copies owned by the caller. Free them with
/// the same `std.mem.Allocator` that was passed to `parseModelString`:
///
/// ```zig
/// const info = try parseModelString("openai/gpt-4", allocator);
/// defer allocator.free(info.provider);
/// defer allocator.free(info.model);
/// ```
pub const ModelInfo = struct {
    /// The provider segment before the first `/` (e.g. `"anthropic"`, `"openai"`).
    /// Heap-allocated — caller must free.
    provider: []const u8,
    /// The model segment after the first `/`. May itself contain slashes
    /// (e.g. `"models/claude"` from `"anthropic/models/claude"`).
    /// Heap-allocated — caller must free.
    model: []const u8,
};

/// Error set for `parseModelString`. Re-exported from `errors.zig`.
///
/// | Variant              | Cause                                                    |
/// |----------------------|----------------------------------------------------------|
/// | `InvalidModelFormat` | Input is empty (after trimming) or contains no `/`       |
/// | `EmptyProvider`      | The segment before the first `/` is empty or whitespace  |
/// | `EmptyModel`         | The segment after the first `/` is empty or whitespace   |
/// | `OutOfMemory`        | Allocator failed to duplicate the provider or model name |
pub const ModelParseError = @import("errors.zig").ModelParseError;

/// Generate an owned Anthropic Messages response ID.
pub fn generateMessagesResponseId(allocator: std.mem.Allocator) ![]u8 {
    var random_bytes: [12]u8 = undefined;
    try time.io().randomSecure(&random_bytes);

    const response_id = try allocator.alloc(u8, 28);
    @memcpy(response_id[0..4], "msg_");
    const hex = "0123456789abcdef";
    for (random_bytes, 0..) |byte, i| {
        response_id[4 + i * 2] = hex[byte >> 4];
        response_id[5 + i * 2] = hex[byte & 0x0f];
    }
    return response_id;
}

/// Parse a model string in the format `"provider/model-name"` into a `ModelInfo`.
///
/// The input is split on the **first** `/` only, so the model segment may
/// itself contain slashes (e.g. `"anthropic/models/claude"`).
///
/// Leading and trailing whitespace on both the full string and each segment
/// is trimmed before validation.
///
/// ## Examples
///
/// ```
/// "anthropic/claude-3-5-sonnet-latest" → { .provider = "anthropic", .model = "claude-3-5-sonnet-latest" }
/// "openai/gpt-4"                       → { .provider = "openai",    .model = "gpt-4" }
/// "anthropic/models/claude"            → { .provider = "anthropic", .model = "models/claude" }
/// ```
///
/// ## Ownership
///
/// Both `provider` and `model` in the returned `ModelInfo` are freshly
/// allocated copies. The **caller** must free them with the same `allocator`:
///
/// ```zig
/// defer allocator.free(info.provider);
/// defer allocator.free(info.model);
/// ```
///
/// ## Errors
///
/// Returns `ModelParseError` — see that type for the full set.
pub fn parseModelString(model_str: []const u8, allocator: std.mem.Allocator) !ModelInfo {
    // Trim whitespace
    const trimmed = std.mem.trim(u8, model_str, " \t\n\r");

    if (trimmed.len == 0) return error.InvalidModelFormat;

    // Find first slash
    const slash_idx = std.mem.indexOfScalar(u8, trimmed, '/') orelse return error.InvalidModelFormat;

    // Extract provider and model parts
    const provider_str = std.mem.trim(u8, trimmed[0..slash_idx], " \t\n\r");
    const model_part = std.mem.trim(u8, trimmed[slash_idx + 1 ..], " \t\n\r");

    if (provider_str.len == 0) return error.EmptyProvider;
    if (model_part.len == 0) return error.EmptyModel;

    // Allocate and copy provider name
    const provider_name = try allocator.dupe(u8, provider_str);

    // Allocate and copy model name
    const model_name = try allocator.dupe(u8, model_part);

    return ModelInfo{
        .provider = provider_name,
        .model = model_name,
    };
}

// ============================================================================
// Budget Enforcement
// ============================================================================

/// Check if the budget period has expired and reset costs + tokens if so.
/// Shared by both startup check and per-request enforcement.
/// No-op when cost_controls is disabled or days_duration == 0 (lifetime budget).
fn checkAndResetBudgetPeriod(config: *const config_mod.Config) void {
    if (!config.cost_controls.enabled) return;
    if (config.cost_controls.days_duration == 0) return; // lifetime budget, never resets

    const ps = metrics.getPeriodStart();
    const now = time.timestamp();
    if (ps == 0) {
        metrics.resetCosts();
        log.info("Budget period initialized (duration: {d} days)", .{config.cost_controls.days_duration});
    } else {
        const elapsed_seconds = now - ps;
        const duration_seconds: i64 = @as(i64, @intCast(config.cost_controls.days_duration)) * 86400;
        if (elapsed_seconds >= duration_seconds) {
            metrics.resetCosts();
            log.info("Budget period expired, costs and tokens reset (duration: {d} days)", .{config.cost_controls.days_duration});
        }
    }
}

/// Check whether the current budget period has expired and, if so, reset
/// accumulated costs **and** token counts so the new period starts fresh.
///
/// Call this **once**, right after `metrics.load()` and before the server
/// begins accepting requests. This covers the case where the proxy was
/// offline when the period rolled over — without this call the stale totals
/// from the previous period would carry over.
///
/// No-op when `cost_controls.enabled` is `false` or `days_duration` is `0`
/// (lifetime budget, which never resets).
///
/// The macOS menu-bar app reads metrics immediately on launch, so calling
/// this early ensures it displays correct (post-reset) statistics.
pub fn checkBudgetPeriodOnStartup(config: *const config_mod.Config) void {
    checkAndResetBudgetPeriod(config);
}

/// Error set returned by `enforceBudget`.  Re-exported from `errors.zig`
/// so callers can reference `utils.BudgetError` without a separate import.
pub const BudgetError = @import("errors.zig").BudgetError;

/// Enforce the configured spending budget on every incoming chat/messages request.
///
/// 1. If `cost_controls.enabled` is `false`, returns immediately (no-op).
/// 2. Checks whether the budget period has expired and resets costs/tokens
///    if necessary (delegates to `checkAndResetBudgetPeriod`).
/// 3. Calls `calculateCosts().total()` and compares against `cost_controls.budget`.
///    If the limit has been reached or exceeded,
///    returns `error.BudgetExceeded` — the caller should respond with
///    HTTP `429 Too Many Requests`.
///
/// This function is intended to be called at the **start** of every
/// `/v1/chat/completions` and `/v1/messages` handler invocation.
pub fn enforceBudget(config: *const config_mod.Config) BudgetError!void {
    if (!config.cost_controls.enabled) return;

    // Check if budget period has expired and reset if needed
    checkAndResetBudgetPeriod(config);

    // Fast-path: zero budget acts as a kill switch regardless of cost
    if (config.cost_controls.budget <= 0.0) {
        log.warn("Budget is zero or negative, rejecting request", .{});
        return error.BudgetExceeded;
    }

    const total = calculateCosts().total();
    if (total >= config.cost_controls.budget) {
        log.warn("Budget exceeded: ${d:.6} >= ${d:.6}, rejecting request", .{ total, config.cost_controls.budget });
        return error.BudgetExceeded;
    }
}

// ============================================================================
// Dispatcher shared helpers
// ============================================================================

/// Attempt automatic re-authentication for sync-auth providers (SAP AI Core, HAI).
/// Returns `true` if auth succeeded and the request should be retried.
/// Returns `false` for async-auth providers (Copilot device flow) or on failure.
pub fn tryAutoReauth(allocator: std.mem.Allocator, provider_name: []const u8) bool {
    log.info("[AUTH] Attempting auto-reauth for provider '{s}'...", .{provider_name});
    const result = config_mod.initiateAuth(allocator, provider_name);
    return switch (result) {
        .authenticated => true,
        .device_flow => false,
        .err => |e| {
            log.err("[AUTH] Auto-reauth failed for '{s}': {s}", .{ provider_name, e.message });
            return false;
        },
    };
}

/// Emit a transformed upstream error to the pipeline's error buffer and return
/// the matching UpstreamHttpError for `status`.
///
/// Centralizes the per-pipeline `.err`-branch contract shared by chat/messages/
/// responses × {sync, streaming}: log the upstream message, reset the shared
/// error buffer, serialize the transformed error into it (best-effort), and
/// translate the upstream status to an `UpstreamHttpError`.
///
/// `transformed_err` is the provider-native error already converted to the
/// client-facing shape (e.g. `transformToOpenAIError(...)`); it must have an
/// `.@"error".message` field — the OpenAI-shape and Anthropic-shape error types
/// differ otherwise, so `anytype` is intentional. `err_writer` is the pipeline's
/// error buffer.
pub fn writeUpstreamError(
    err_writer: anytype,
    log_tag: []const u8,
    provider_name: []const u8,
    transformed_err: anytype,
    status: std.http.Status,
) errors_mod.UpstreamHttpError {
    log.err("{s} Upstream error from '{s}': {s}", .{ log_tag, provider_name, transformed_err.@"error".message });
    err_writer.clearRetainingCapacity();
    err_writer.print("{f}", .{std.json.fmt(transformed_err, .{})}) catch {};
    return errors_mod.statusToError(status);
}

fn recordUsage(input: u64, cache_write: u64, cache_read: u64, output: u64, provider_name: []const u8, model: []const u8) void {
    if (input == 0 and output == 0 and cache_read == 0 and cache_write == 0) return;
    metrics.recordUsage(provider_name, model, input, cache_write, cache_read, output);
}

/// Record token usage from a Messages.Response (Anthropic wire).
/// input_tokens is already non-cached in this type.
pub fn recordMessagesTokenUsage(
    usage: anytype,
    provider_name: []const u8,
    model: []const u8,
) void {
    recordUsage(
        usage.input_tokens,
        usage.cache_creation_input_tokens orelse 0,
        usage.cache_read_input_tokens orelse 0,
        usage.output_tokens,
        provider_name,
        model,
    );
}

/// Record token usage from a Chat.Response (OpenAI Chat wire).
/// prompt_tokens is total — cache subset is in prompt_tokens_details.
pub fn recordChatTokenUsage(
    usage: anytype,
    provider_name: []const u8,
    model: []const u8,
) void {
    const cr: u64 = if (usage.prompt_tokens_details) |d| d.cached_tokens else 0;
    const cw: u64 = if (usage.prompt_tokens_details) |d| d.cache_write_tokens else 0;
    recordUsage(usage.prompt_tokens - cr - cw, cw, cr, usage.completion_tokens, provider_name, model);
}

/// Record token usage from a Responses.Response (OpenAI Responses wire).
/// input_tokens is total — cache subset is in input_tokens_details.
pub fn recordResponsesTokenUsage(
    usage: anytype,
    provider_name: []const u8,
    model: []const u8,
) void {
    const cr: u64 = if (usage.input_tokens_details) |d| d.cached_tokens else 0;
    const cw: u64 = if (usage.input_tokens_details) |d| d.cache_write_tokens else 0;
    recordUsage(usage.input_tokens - cr - cw, cw, cr, usage.output_tokens, provider_name, model);
}

/// Record token usage from a MessagesStreamState.
/// input_tokens is non-cached in MessagesStreamState.
pub fn recordMessagesStreamTokenUsage(
    state: anytype,
    provider_name: []const u8,
    model: []const u8,
) void {
    recordUsage(state.input_tokens, state.cache_write_tokens, state.cache_read_tokens, state.output_tokens, provider_name, model);
}

/// Record token usage from a ChatStreamState or ResponsesStreamState.
/// input_tokens is total — subtract cache to get non-cached.
pub fn recordChatStreamTokenUsage(
    state: anytype,
    provider_name: []const u8,
    model: []const u8,
) void {
    const cr: u64 = state.cache_read_tokens;
    const cw: u64 = state.cache_write_tokens;
    recordUsage(state.input_tokens - cr - cw, cw, cr, state.output_tokens, provider_name, model);
}

// ============================================================================
// Cost calculation
// ============================================================================

/// Cost breakdown for a provider+model pair (or aggregate). USD values.
pub const UnitCosts = struct {
    input: f64 = 0.0,
    cache_write: f64 = 0.0,
    cache_read: f64 = 0.0,
    output: f64 = 0.0,

    pub fn total(self: UnitCosts) f64 {
        return self.input + self.cache_write + self.cache_read + self.output;
    }

    pub fn add(self: UnitCosts, other: UnitCosts) UnitCosts {
        return .{
            .input       = self.input       + other.input,
            .cache_write = self.cache_write + other.cache_write,
            .cache_read  = self.cache_read  + other.cache_read,
            .output      = self.output      + other.output,
        };
    }
};

/// Calculate cost for a single provider+model. No allocation.
/// Returns zeroed UnitCosts if usage or rate is not found.
pub fn calculateModelCost(provider_id: []const u8, model_id: []const u8) UnitCosts {
    const usage = metrics.getModelUsage(provider_id, model_id) orelse return .{};
    const rate = pricing.getRate(provider_id, model_id) orelse return .{};
    return .{
        .input       = @as(f64, @floatFromInt(usage.input))       * rate.input       / 1_000_000.0,
        .cache_write = @as(f64, @floatFromInt(usage.cache_write)) * rate.cache_write / 1_000_000.0,
        .cache_read  = @as(f64, @floatFromInt(usage.cache_read))  * rate.cache_read  / 1_000_000.0,
        .output      = @as(f64, @floatFromInt(usage.output))      * rate.output      / 1_000_000.0,
    };
}

/// Accumulator context for iterateUsage callback.
const CostAccum = struct { costs: UnitCosts = .{} };

fn accumulateCost(ctx: *CostAccum, provider_id: []const u8, model_id: []const u8, usage: metrics.TokenUsage) void {
    const rate = pricing.getRate(provider_id, model_id) orelse return;
    const entry = UnitCosts{
        .input       = @as(f64, @floatFromInt(usage.input))       * rate.input       / 1_000_000.0,
        .cache_write = @as(f64, @floatFromInt(usage.cache_write)) * rate.cache_write / 1_000_000.0,
        .cache_read  = @as(f64, @floatFromInt(usage.cache_read))  * rate.cache_read  / 1_000_000.0,
        .output      = @as(f64, @floatFromInt(usage.output))      * rate.output      / 1_000_000.0,
    };
    ctx.costs = ctx.costs.add(entry);
}

/// Calculate aggregate cost across all providers+models. No allocation.
pub fn calculateCosts() UnitCosts {
    var accum = CostAccum{};
    metrics.iterateUsage(&accum, accumulateCost);
    return accum.costs;
}

// ============================================================================
// Per-model cost JSON serialization
// ============================================================================

/// Context for building per-model cost JSON: {"provider":{"model":{...}}}
/// Serialize per-model costs as JSON object: {"provider":{"model":{input,cache_write,cache_read,output}}}
/// Caller owns the returned slice (allocated with `allocator`).
pub fn serializeAllCosts(allocator: std.mem.Allocator) ![]u8 {
    // Snapshot first so we have a stable, grouped, allocated copy to work from.
    const snapshot = try metrics.snapshotUsageByProvider(allocator);
    defer metrics.freeUsageSnapshot(allocator, snapshot);

    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    try buf.append(allocator, '{');
    var provider_count: usize = 0;
    for (snapshot) |provider_entry| {
        // Check if this provider has any rated models before opening its object
        var has_rates = false;
        for (provider_entry.models) |m| {
            if (pricing.getRate(provider_entry.provider, m.model) != null) { has_rates = true; break; }
        }
        if (!has_rates) continue;

        if (provider_count > 0) try buf.append(allocator, ',');
        provider_count += 1;
        try buf.print(allocator, "{f}:{{", .{std.json.fmt(provider_entry.provider, .{})});
        var model_count: usize = 0;
        for (provider_entry.models) |model_entry| {
            const rate = pricing.getRate(provider_entry.provider, model_entry.model) orelse continue;
            const u = model_entry.usage;
            const c = UnitCosts{
                .input       = @as(f64, @floatFromInt(u.input))       * rate.input       / 1_000_000.0,
                .cache_write = @as(f64, @floatFromInt(u.cache_write)) * rate.cache_write / 1_000_000.0,
                .cache_read  = @as(f64, @floatFromInt(u.cache_read))  * rate.cache_read  / 1_000_000.0,
                .output      = @as(f64, @floatFromInt(u.output))      * rate.output      / 1_000_000.0,
            };
            if (model_count > 0) try buf.append(allocator, ',');
            try buf.print(allocator,
                "{f}:{{\"input\":{d:.6},\"cache_write\":{d:.6},\"cache_read\":{d:.6},\"output\":{d:.6}}}",
                .{ std.json.fmt(model_entry.model, .{}), c.input, c.cache_write, c.cache_read, c.output },
            );
            model_count += 1;
        }
        try buf.append(allocator, '}');
    }
    try buf.append(allocator, '}');

    return buf.toOwnedSlice(allocator);
}

const testing = std.testing;

// ============================================================================
// Tests — budget enforcement with usage restored by an embedder
// ============================================================================

const budget_config =
    \\{"providers":{},"cost_controls":{"enabled":true,"budget":100.0,"days_duration":30}}
;

fn resetBudgetGlobals() void {
    metrics.setStore(null);
    metrics.setPeriodStart(0);
}

test "restored period_start keeps replayed usage through enforceBudget" {
    resetBudgetGlobals();
    defer resetBudgetGlobals();
    var cfg = try @import("test_support.zig").parseConfig(testing.allocator, budget_config);
    defer cfg.deinit();

    metrics.initUsageMap(testing.allocator);
    defer metrics.deinitUsageMap();

    // Embedder restores its own persisted usage...
    metrics.recordUsage("openai", "gpt-4o", 1000, 0, 0, 500);
    // ...and the period it was recorded in (started a day ago).
    metrics.setPeriodStart(time.timestamp() - 86400);

    try enforceBudget(&cfg);

    const usage = metrics.getModelUsage("openai", "gpt-4o").?;
    try testing.expectEqual(@as(u64, 1000), usage.input);
    try testing.expectEqual(@as(u64, 500), usage.output);
}

test "without setPeriodStart the replayed usage is zeroed by the first enforceBudget" {
    resetBudgetGlobals();
    defer resetBudgetGlobals();
    var cfg = try @import("test_support.zig").parseConfig(testing.allocator, budget_config);
    defer cfg.deinit();

    metrics.initUsageMap(testing.allocator);
    defer metrics.deinitUsageMap();

    metrics.recordUsage("openai", "gpt-4o", 1000, 0, 0, 500);
    // period_start == 0 ("never initialised") -> the period is anchored now and counters reset.
    try enforceBudget(&cfg);

    const usage = metrics.getModelUsage("openai", "gpt-4o").?;
    try testing.expectEqual(@as(u64, 0), usage.input);
    try testing.expect(metrics.getPeriodStart() != 0);
}

test "an expired restored period still resets, as designed" {
    resetBudgetGlobals();
    defer resetBudgetGlobals();
    var cfg = try @import("test_support.zig").parseConfig(testing.allocator, budget_config);
    defer cfg.deinit();

    metrics.initUsageMap(testing.allocator);
    defer metrics.deinitUsageMap();

    metrics.recordUsage("openai", "gpt-4o", 1000, 0, 0, 500);
    metrics.setPeriodStart(time.timestamp() - 31 * 86400);

    try enforceBudget(&cfg);
    try testing.expectEqual(@as(u64, 0), metrics.getModelUsage("openai", "gpt-4o").?.input);
}
