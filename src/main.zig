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
const builtin = @import("builtin");
const build_options = @import("build_options");
const core = @import("zag-core");
const core_config = core.config;
const log = core.log;
const token_cache = core.cache;
const app_cache = core.app_cache;
const log_impl = @import("log.zig");
const metrics = core.metrics;
const utils = core.utils;
const provider = core.provider;
const pricing = core.pricing;
const smart_routing = core.smart_routing;
const app_config = @import("config.zig");
const metrics_file = @import("metrics.zig");
const copilot_file = @import("copilot.zig");
const curl_transport = @import("curl.zig");
const auth_callback = @import("auth_callback.zig");
const process_stats = @import("process_stats.zig");
const server = @import("server.zig");

const version = build_options.version;

pub fn main(init: std.process.Init.Minimal) !void {
    // Handle --version / -v flag
    var args = init.args.iterate();
    _ = args.skip(); // skip program name
    if (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v")) {
            const msg = "zig-zag " ++ version ++ "\n";
            std.Io.File.stdout().writeStreamingAll(core.time.io(), msg) catch {};
            return;
        }
    }

    // Ignore SIGPIPE so writes to sockets closed by the peer return EPIPE
    // instead of terminating the process.
    core.net.ignoreSigpipe();

    // Debug builds use DebugAllocator for leak detection. Release builds use the
    // thread-safe smp_allocator, which returns freed memory to the OS —
    // DebugAllocator retains freed pages in free-lists (never shrinks RSS), so a
    // single large request would pin the process at its peak footprint.
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer if (builtin.mode == .debug) {
        _ = gpa.deinit();
    };
    const allocator = if (builtin.mode == .debug)
        gpa.allocator()
    else
        std.heap.smp_allocator;

    // Initialize Threaded I/O backend first (uses page_allocator internally)
    core.time.init(allocator, @as(?std.process.Environ, init.environ), 0);
    // No defer for deinit() - it's a no-op

    // Initialize caches before config loading
    app_cache.init(allocator);
    defer app_cache.deinit();

    token_cache.init(allocator);
    defer token_cache.deinit();

    // Resolve config file path: env var ZIG_ZAG_CONFIG, or OS default
    const config_path = try app_config.initConfigPath();

    // Register file-backed persistence for core state (core itself never touches files)
    app_config.installRoutingStore();
    metrics_file.install();
    copilot_file.install();
    curl_transport.install();
    auth_callback.install();
    process_stats.install();

    // Load full application config (wrapper + core sections)
    var cfg = try app_config.AppConfig.loadFromFile(allocator, config_path);
    defer cfg.deinit();

    // Apply configured concurrency limit to the Io runtime.
    // http_pool_size drives connection concurrency; io_pool_size was the old
    // background-task pool (kept for config back-compat, now a no-op).
    core.time.setAsyncLimit(@intCast(cfg.server.http_pool_size));

    // Initialize logging (after Io backend for async writes)
    try log_impl.init(cfg.log, allocator);
    defer log_impl.deinit();

    // Load persisted metrics (tokens, costs, period_start) from previous session
    metrics.initUsageMap(allocator);
    defer metrics.deinitUsageMap();
    defer metrics.persist();
    metrics.load();

    // Initialize pricing rates from config
    pricing.init(allocator);
    defer pricing.deinit();
    pricing.loadFromConfig(&cfg.core);

    // If the budget period expired while the proxy was offline, reset now so
    // the macOS app shows correct stats before the first request arrives.
    utils.checkBudgetPeriodOnStartup(&cfg.core);

    // Set global config singleton for core module access
    core_config.set(&cfg.core);

    // Initialize smart routing from config
    {
        const raw = app_config.readRaw(allocator) catch null;
        if (raw) |r| {
            defer allocator.free(r);
            smart_routing.init(allocator, r);
        }
    }

    log.info("zig-zag v{s}", .{version});

    // Log configured providers (auth is lazy, on first request)
    provider.logConfiguredProviders(&cfg.core);

    // Start the HTTP server
    try server.start(allocator, &cfg);
}
