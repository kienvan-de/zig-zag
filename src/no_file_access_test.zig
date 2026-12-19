//! Acceptance test: core never touches the filesystem on its own.
//!
//! Lives in the wrapper tests because it needs the wrapper's filesystem helpers
//! (core has none) to prepare and inspect the scratch directory.
//!
//! Runs every persistence-relevant flow — smart-routing rollover and reset,
//! Copilot status/revoke, metrics persist/restore, budget enforcement — with
//! HOME and every other path-bearing environment variable pointing into an
//! empty scratch directory, first with nothing registered, then with in-memory
//! stores (transport, authorizer and process-stats source stay unregistered, so
//! the HAI login and `snapshot()` must degrade gracefully). Afterwards the scratch directory must still be empty.

const std = @import("std");
const testing = std.testing;
const core = @import("zag-core");
const fs = @import("fs.zig");
const env = @import("env.zig");
const time = core.time;
const config_mod = core.config;
const metrics = core.metrics;
const smart_routing = core.smart_routing;
const utils = core.utils;
const token_cache = core.cache;
const copilot_store = core.copilot_store;

const Allocator = std.mem.Allocator;

const config_json =
    \\{"providers":{"copilot":{},"hai":{"api_url":"https://api.test","client_id":"c","auth_domain":"https://idp.test",
    \\  "oidc_config_path":"/.well-known/openid-configuration","redirect_port":8335,"redirect_path":"/cb",
    \\  "models_path":"/models","chat_completions_path":"/chat"}},
    \\ "cost_controls":{"enabled":true,"budget":100.0,"days_duration":30},
    \\ "smart_routing":[{"name":"g","api_key":"alias","main_model":"p/a","alternatives":["p/b"]}]}
;

/// Counters shared by the in-memory stores.
const Calls = struct {
    var routing_saves: usize = 0;
    var metrics_saves: usize = 0;
    var metrics_loads: usize = 0;
    var token_loads: usize = 0;
    var token_deletes: usize = 0;

    fn reset() void {
        routing_saves = 0;
        metrics_saves = 0;
        metrics_loads = 0;
        token_loads = 0;
        token_deletes = 0;
    }

    fn routingSave(_: Allocator, _: []const smart_routing.RoutingState) anyerror!void {
        routing_saves += 1;
    }
    fn metricsLoad(_: Allocator) anyerror!?metrics.State {
        metrics_loads += 1;
        return null;
    }
    fn metricsSave(_: Allocator, _: metrics.State) anyerror!void {
        metrics_saves += 1;
    }
    fn tokenLoad(_: Allocator, _: []const u8) anyerror!?[]u8 {
        token_loads += 1;
        return null;
    }
    fn tokenSave(_: Allocator, _: []const u8, _: []const u8) anyerror!void {}
    fn tokenDelete(_: Allocator, _: []const u8) anyerror!void {
        token_deletes += 1;
    }

    const routing_store = smart_routing.Store{ .save = routingSave };
    const metrics_store = metrics.Store{ .load = metricsLoad, .save = metricsSave };
    const token_store = copilot_store.TokenStore{ .load = tokenLoad, .save = tokenSave, .delete = tokenDelete };
};

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Variables that decide where core *could* put files.
const path_vars = [_][*:0]const u8{
    "HOME", "APPDATA", "LOCALAPPDATA", "XDG_DATA_HOME", "XDG_STATE_HOME", "ZIG_ZAG_CONFIG", "ZIG_ZAG_METRICS",
};

/// Point every path variable at `value`; `restore` puts the originals back.
const EnvOverride = struct {
    saved: [path_vars.len]?[256:0]u8 = @splat(null),

    fn apply(self: *EnvOverride, value: [*:0]const u8) void {
        for (path_vars, 0..) |name, i| {
            if (env.get(name)) |old| {
                var copy: [256:0]u8 = undefined;
                const n = @min(old.len, copy.len - 1);
                @memcpy(copy[0..n], old[0..n]);
                copy[n] = 0;
                self.saved[i] = copy;
            }
            _ = setenv(name, value, 1);
        }
    }

    fn restore(self: *EnvOverride) void {
        for (path_vars, 0..) |name, i| {
            if (self.saved[i]) |*old| {
                _ = setenv(name, old, 1);
            } else {
                _ = unsetenv(name);
            }
        }
    }
};

/// Every flow that used to touch a file.
fn runScenario(allocator: Allocator) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, config_json, .{});
    var cfg = try config_mod.Config.parseFromJson(allocator, parsed);
    defer cfg.deinit();
    config_mod.set(&cfg);
    defer config_mod.clear();

    token_cache.init(allocator);
    defer token_cache.deinit();
    smart_routing.init(allocator, config_json);
    defer smart_routing.deinit();
    metrics.initUsageMap(allocator);
    defer metrics.deinitUsageMap();
    metrics.setPeriodStart(0);

    // Smart routing: rollover, persist, reset
    {
        const handle = smart_routing.acquire().?;
        defer handle.release();
        const group = handle.sr.lookup("alias").?;
        const next = (try handle.sr.rollover(group, allocator)).?;
        defer allocator.free(next);
        try handle.sr.persistState(allocator);
        try handle.sr.resetGroup(group, allocator);
    }

    // Copilot: status check and revoke
    _ = config_mod.checkAuthStatus(allocator, "copilot");
    config_mod.revokeAuth(allocator, "copilot");

    // HAI interactive login with no transport and no authorizer registered: core must
    // fail cleanly (no browser, no listener, no curl) instead of reaching for the OS.
    try testing.expectEqual(config_mod.AuthStatus.unauthenticated, config_mod.checkAuthStatus(allocator, "hai"));
    switch (config_mod.initiateAuth(allocator, "hai")) {
        .err => {},
        else => return error.ExpectedAuthFailure,
    }

    // Process stats without a registered source: zeros, no OS access
    const snap = metrics.snapshot();
    try testing.expectEqual(@as(u64, 0), snap.memory_bytes);
    try testing.expectEqual(@as(u64, 0), snap.cpu_time_us);

    // Metrics: restore usage + period, persist, budget check
    metrics.load();
    metrics.recordUsage("openai", "gpt-4o", 100, 0, 0, 50);
    metrics.setPeriodStart(time.timestamp() - 3600);
    metrics.persist();
    try utils.enforceBudget(&cfg);
    try testing.expectEqual(@as(u64, 100), metrics.getModelUsage("openai", "gpt-4o").?.input);
}

fn resetStores() void {
    smart_routing.setStore(null);
    metrics.setStore(null);
    copilot_store.setTokenStore(null);
}

test "core creates no files, with or without stores registered" {
    var dir_buf: [fs.max_path_bytes]u8 = undefined;
    const dir_slice = try std.fmt.bufPrint(&dir_buf, "/tmp/zag-nofile-{d}", .{std.c.getpid()});
    dir_buf[dir_slice.len] = 0;
    const dir: [:0]const u8 = dir_buf[0..dir_slice.len :0];
    try fs.cwd().makePath(dir);
    defer _ = std.c.rmdir(dir);

    // Point every path source into the scratch directory: if core wrote a file
    // anywhere it would resolve into it (and show up below).
    var env_override = EnvOverride{};
    env_override.apply(dir);
    defer env_override.restore();
    // The test must not be vacuous: core's env view really is the scratch dir.
    try testing.expectEqualStrings(dir, env.get("HOME").?);

    defer resetStores();

    // 1. nothing registered
    resetStores();
    try runScenario(testing.allocator);

    // 2. in-memory stores registered (they must be the only thing that sees the state)
    Calls.reset();
    smart_routing.setStore(&Calls.routing_store);
    metrics.setStore(&Calls.metrics_store);
    copilot_store.setTokenStore(&Calls.token_store);
    try runScenario(testing.allocator);
    try testing.expectEqual(@as(usize, 2), Calls.routing_saves); // rollover + reset
    try testing.expectEqual(@as(usize, 1), Calls.metrics_loads);
    try testing.expectEqual(@as(usize, 1), Calls.metrics_saves);
    try testing.expectEqual(@as(usize, 1), Calls.token_deletes);
    try testing.expect(Calls.token_loads >= 1);

    // 3. the scratch directory is still empty
    var d = try fs.cwd().openDir(dir, .{});
    defer d.close();
    var it = d.iterate();
    try testing.expect((try it.next()) == null);
}
