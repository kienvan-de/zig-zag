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

//! Wrapper-level application configuration.
//!
//! Everything about the `config.json` *file* lives here — core knows nothing
//! about it:
//! - location: `initConfigPath()` (`$ZIG_ZAG_CONFIG` or the OS default)
//! - reading / writing the raw document: `readRaw()` / `writeRaw()`
//! - persisting the smart-routing position into it: `installRoutingStore()`
//!
//! Parses the full `config.json` and splits it into:
//! - `core` — providers, cost controls (passed to `zag-core`)
//! - `log` — logging settings (level, file, rotation, buffering)
//! - `server` — HTTP server settings (host, port, pool sizes, timeouts)
//! - `statistics` — macOS UI display toggles

const std = @import("std");
const core = @import("zag-core");
const core_config = core.config;
const log_facade = core.log;
const env = @import("env.zig");
const fs = @import("fs.zig");
const smart_routing = core.smart_routing;
const log_impl = @import("log.zig");
const LogConfig = log_impl.LogConfig;
const LogOutput = log_impl.LogOutput;

/// Full application configuration — core + wrapper-specific sections.
///
/// Owns the `core.config.Config` which in turn owns the parsed JSON tree.
/// All borrowed slices (server.host, etc.) remain valid until `deinit()`.
///
/// Typical lifecycle:
/// ```
/// var app = try AppConfig.loadFromFile(allocator, path);
/// defer app.deinit();
/// core_config.set(&app.core);
/// ```
pub const AppConfig = struct {
    core: core_config.Config,
    log: LogConfig,
    server: ServerConfig,
    statistics: StatisticsConfig,

    /// Load and parse the full config.json from an explicit file path.
    ///
    /// Reads the file, parses JSON, then splits into core and wrapper sections.
    /// Core sections (providers, cost_controls) are parsed by
    /// `core.config.Config.parseFromJson`.  Wrapper sections (logging, server,
    /// statistics) are parsed here.
    pub fn loadFromFile(allocator: std.mem.Allocator, path: []const u8) !AppConfig {
        const file_content = fs.cwd().readFileAlloc(allocator, path, max_config_bytes) catch |err| {
            log_facade.err("Failed to open config file: {s}", .{path});
            log_facade.err("Error: {}", .{err});
            return err;
        };
        defer allocator.free(file_content);

        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            allocator,
            file_content,
            .{},
        );
        // NOTE: parsed ownership transfers to core Config on success.
        // On error before that point, we must deinit it.
        errdefer parsed.deinit();

        if (parsed.value != .object) {
            log_facade.err("Config must be a JSON object", .{});
            return error.InvalidConfigFormat;
        }

        const root_obj = parsed.value.object;

        // Parse wrapper-specific sections before handing parsed to core
        const log_config = parseLogConfig(root_obj);
        const server_config = parseServerConfig(root_obj);
        const statistics_config = parseStatisticsConfig(root_obj);

        // Core takes ownership of parsed (providers, cost_controls)
        var core_cfg = try core_config.Config.parseFromJson(allocator, parsed);
        errdefer core_cfg.deinit();

        return .{
            .core = core_cfg,
            .log = log_config,
            .server = server_config,
            .statistics = statistics_config,
        };
    }

    pub fn deinit(self: *AppConfig) void {
        self.core.deinit();
    }
};

// ============================================================================
// Config file — location, raw read/write
// ============================================================================

/// Maximum size of `config.json` we are willing to read.
const max_config_bytes = 1024 * 1024; // 1 MB

/// Stored location of the config file (set by `initConfigPath` / `setConfigPath`).
var config_path_buf: [fs.max_path_bytes]u8 = undefined;
var config_path_len: usize = 0;

/// Fallback buffer for the OS-default path.
var default_path_buf: [fs.max_path_bytes]u8 = undefined;

/// Serializes every read-modify-write of the config file: user saves
/// (`writeRaw`) and routing-state saves cannot interleave.
var config_file_mutex: core.sync.Mutex = .{};

/// Resolve the config file path (`$ZIG_ZAG_CONFIG`, or the OS-specific default)
/// without storing it.
fn resolveConfigPath() []const u8 {
    if (env.get("ZIG_ZAG_CONFIG")) |env_path| return env_path;
    return fs.zigZagDataPath(&default_path_buf, "config.json") orelse "config.json";
}

/// Resolve the config file path, remember it for `readRaw` / `writeRaw` and
/// return it. Call once at startup, before `AppConfig.loadFromFile`.
pub fn initConfigPath() error{PathTooLong}![]const u8 {
    const path = resolveConfigPath();
    try setConfigPath(path);
    return configPath().?;
}

/// Remember `path` as the config file location (copied).
pub fn setConfigPath(path: []const u8) error{PathTooLong}!void {
    if (path.len > config_path_buf.len) return error.PathTooLong;
    @memcpy(config_path_buf[0..path.len], path);
    config_path_len = path.len;
}

/// The stored config file path, or null if `initConfigPath` was never called.
pub fn configPath() ?[]const u8 {
    if (config_path_len == 0) return null;
    return config_path_buf[0..config_path_len];
}

/// Read the raw config file as an unprocessed byte slice.
///
/// The caller **owns** the returned slice and must free it with `allocator`.
/// Maximum file size: 1 MB. Fails with `error.ConfigPathNotSet` before
/// `initConfigPath` / `setConfigPath`.
pub fn readRaw(allocator: std.mem.Allocator) ![]const u8 {
    config_file_mutex.lock();
    defer config_file_mutex.unlock();
    return readRawLocked(allocator);
}

/// Atomically write raw JSON bytes to the config file.
///
/// 1. **Validates** that `json` is syntactically valid JSON — refuses to
///    write malformed data (returns `error.InvalidConfigFormat`).
/// 2. Writes to a temporary `.tmp` sibling file and renames it over the config
///    file, so readers never observe a partially-written file, even on crash.
pub fn writeRaw(allocator: std.mem.Allocator, json: []const u8) !void {
    // Validate JSON first — refuse to write garbage
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch {
        return error.InvalidConfigFormat;
    };
    parsed.deinit();

    config_file_mutex.lock();
    defer config_file_mutex.unlock();
    return writeRawLocked(json);
}

fn readRawLocked(allocator: std.mem.Allocator) ![]const u8 {
    const path = configPath() orelse return error.ConfigPathNotSet;
    return fs.cwd().readFileAlloc(allocator, path, max_config_bytes) catch |err| {
        log_facade.err("readRaw: failed to read config file: {s}", .{path});
        return err;
    };
}

fn writeRawLocked(json: []const u8) !void {
    const path = configPath() orelse return error.ConfigPathNotSet;
    fs.atomicWriteFile(path, json) catch |err| {
        log_facade.err("writeRaw: failed to write {s}: {}", .{ path, err });
        return err;
    };
    log_facade.info("Config written to {s} ({d} bytes)", .{ path, json.len });
}

// ============================================================================
// Smart-routing position — persisted inside config.json
// ============================================================================

/// Store handed to core: the routing position lives in the `current_model`
/// field of each `smart_routing` entry of `config.json`.
const routing_store = smart_routing.Store{ .save = saveRoutingState };

/// Register the config file as the persistence target for smart-routing state.
pub fn installRoutingStore() void {
    smart_routing.setStore(&routing_store);
}

/// Read-patch-write `config.json`, updating `current_model` of each group.
fn saveRoutingState(
    allocator: std.mem.Allocator,
    groups: []const smart_routing.RoutingState,
) anyerror!void {
    config_file_mutex.lock();
    defer config_file_mutex.unlock();

    const raw = readRawLocked(allocator) catch |err| {
        log_facade.err("[smart_routing] persist: failed to read config: {}", .{err});
        return err;
    };
    defer allocator.free(raw);

    const patched = patchCurrentModels(allocator, raw, groups) catch |err| {
        log_facade.err("[smart_routing] persist: failed to patch JSON: {}", .{err});
        return err;
    };
    defer allocator.free(patched);

    writeRawLocked(patched) catch |err| {
        log_facade.err("[smart_routing] persist: failed to write config: {}", .{err});
        return err;
    };
}

/// Patch the "current_model" field in each smart_routing array entry.
/// Re-serialises the whole document (2-space indent); entries are matched to
/// `groups` by position. Non-object entries are left untouched.
fn patchCurrentModels(
    allocator: std.mem.Allocator,
    raw_json: []const u8,
    groups: []const smart_routing.RoutingState,
) ![]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw_json, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidConfigFormat;

    const sr_value = parsed.value.object.get("smart_routing") orelse return error.InvalidConfigFormat;
    if (sr_value != .array) return error.InvalidConfigFormat;

    const items = sr_value.array.items;
    const count = @min(items.len, groups.len);
    for (0..count) |i| {
        if (items[i] != .object) continue;
        try items[i].object.put(allocator, "current_model", std.json.Value{ .string = groups[i].current_model });
    }

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try buf.print(allocator, "{f}", .{std.json.fmt(parsed.value, .{ .whitespace = .indent_2 })});
    return buf.toOwnedSlice(allocator);
}

// ============================================================================
// Server config — HTTP wrapper only
// ============================================================================

pub const defaults = struct {
    pub const server_host: []const u8 = "0.0.0.0";
    pub const server_port: u16 = 8080;
    pub const server_http_pool_size: i64 = 3;
    pub const server_io_pool_size: i64 = 1;
    pub const server_max_header_size: i64 = 32 * 1024; // 32 KB
    pub const server_max_body_size: i64 = 10 * 1024 * 1024; // 10 MB
    pub const server_read_timeout_ms: i64 = 30_000; // 30 s
};

/// HTTP server configuration, parsed from the `"server"` section.
pub const ServerConfig = struct {
    port: u16 = defaults.server_port,
    host: []const u8 = defaults.server_host,
    http_pool_size: i64 = defaults.server_http_pool_size,
    io_pool_size: i64 = defaults.server_io_pool_size,
    max_header_size: i64 = defaults.server_max_header_size,
    max_body_size: i64 = defaults.server_max_body_size,
    read_timeout_ms: i64 = defaults.server_read_timeout_ms,
};

/// Statistics display toggles, parsed from the `"statistics"` section.
/// Controls which rows are visible in the macOS menu-bar app.
pub const StatisticsConfig = struct {
    show_performance: bool = true,
    show_llm: bool = true,
    show_cost: bool = true,
};

// ============================================================================
// JSON parsing helpers
// ============================================================================

fn parseLogConfig(root_obj: std.json.ObjectMap) LogConfig {
    var cfg = LogConfig{};
    const log_value = root_obj.get("logging") orelse return cfg;
    if (log_value != .object) return cfg;
    const obj = log_value.object;

    if (obj.get("level")) |v| {
        if (v == .string) cfg.level = log_impl.parseLevel(v.string);
    }
    if (obj.get("path")) |v| {
        if (v == .string) cfg.path = v.string;
    }
    if (obj.get("max_file_size_mb")) |v| {
        if (v == .integer) cfg.max_file_size_mb = v.integer;
    }
    if (obj.get("max_files")) |v| {
        if (v == .integer) cfg.max_files = v.integer;
    }
    if (obj.get("buffer_size")) |v| {
        if (v == .integer) cfg.buffer_size = v.integer;
    }
    if (obj.get("flush_interval_ms")) |v| {
        if (v == .integer) cfg.flush_interval_ms = v.integer;
    }
    if (obj.get("output")) |v| {
        if (v == .string) {
            cfg.output = if (std.mem.eql(u8, v.string, "stderr")) .stderr else .file;
        }
    }

    return cfg;
}

fn parseServerConfig(root_obj: std.json.ObjectMap) ServerConfig {
    var cfg = ServerConfig{};
    const server_value = root_obj.get("server") orelse return cfg;
    if (server_value != .object) return cfg;
    const obj = server_value.object;

    if (obj.get("port")) |v| {
        if (v == .integer) cfg.port = @intCast(v.integer);
    }
    if (obj.get("host")) |v| {
        if (v == .string) cfg.host = v.string;
    }
    if (obj.get("http_pool_size")) |v| {
        if (v == .integer) cfg.http_pool_size = v.integer;
    }
    if (obj.get("io_pool_size")) |v| {
        if (v == .integer) cfg.io_pool_size = v.integer;
    }
    if (obj.get("max_header_size")) |v| {
        if (v == .integer) cfg.max_header_size = v.integer;
    }
    if (obj.get("max_body_size")) |v| {
        if (v == .integer) cfg.max_body_size = v.integer;
    }
    if (obj.get("read_timeout_ms")) |v| {
        if (v == .integer) cfg.read_timeout_ms = v.integer;
    }

    return cfg;
}

fn parseStatisticsConfig(root_obj: std.json.ObjectMap) StatisticsConfig {
    var cfg = StatisticsConfig{};
    const stats_value = root_obj.get("statistics") orelse return cfg;
    if (stats_value != .object) return cfg;
    const obj = stats_value.object;

    if (obj.get("show_performance")) |v| {
        if (v == .bool) cfg.show_performance = v.bool;
    }
    if (obj.get("show_llm")) |v| {
        if (v == .bool) cfg.show_llm = v.bool;
    }
    if (obj.get("show_cost")) |v| {
        if (v == .bool) cfg.show_cost = v.bool;
    }

    return cfg;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn testConfigFile(buf: []u8, name: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "/tmp/zag-config-test-{d}-{s}", .{ std.c.getpid(), name });
}

fn removeTestFiles(path: []const u8) void {
    fs.cwd().deleteFile(path) catch {};
    var tmp_buf: [fs.max_path_bytes]u8 = undefined;
    if (std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{path})) |tmp| fs.cwd().deleteFile(tmp) catch {} else |_| {}
}

fn clearConfigPathForTest() void {
    config_path_len = 0;
}

test "patchCurrentModels adds current_model by position and keeps the rest" {
    const raw =
        \\{"smart_routing":[{"name":"g","main_model":"a"},7,{"name":"h","current_model":"old"}],"other":1}
    ;
    const groups = [_]smart_routing.RoutingState{
        .{ .name = "g", .current_model = "b" },
        .{ .name = "", .current_model = "" },
        .{ .name = "h", .current_model = "new" },
    };
    const out = try patchCurrentModels(testing.allocator, raw, &groups);
    defer testing.allocator.free(out);

    try testing.expectEqualStrings(
        \\{
        \\  "smart_routing": [
        \\    {
        \\      "name": "g",
        \\      "main_model": "a",
        \\      "current_model": "b"
        \\    },
        \\    7,
        \\    {
        \\      "name": "h",
        \\      "current_model": "new"
        \\    }
        \\  ],
        \\  "other": 1
        \\}
    , out);
}

test "patchCurrentModels rejects documents without a smart_routing array" {
    const groups = [_]smart_routing.RoutingState{};
    try testing.expectError(error.InvalidConfigFormat, patchCurrentModels(testing.allocator, "{\"a\":1}", &groups));
    try testing.expectError(error.InvalidConfigFormat, patchCurrentModels(testing.allocator, "[1]", &groups));
}

test "readRaw/writeRaw round-trip, reject invalid JSON, leave no temp file" {
    var path_buf: [fs.max_path_bytes]u8 = undefined;
    const path = try testConfigFile(&path_buf, "raw.json");
    defer removeTestFiles(path);
    defer clearConfigPathForTest();
    try setConfigPath(path);

    try writeRaw(testing.allocator, "{\"providers\":{}}");
    const raw = try readRaw(testing.allocator);
    defer testing.allocator.free(raw);
    try testing.expectEqualStrings("{\"providers\":{}}", raw);

    try testing.expectError(error.InvalidConfigFormat, writeRaw(testing.allocator, "{broken"));
    const again = try readRaw(testing.allocator);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings("{\"providers\":{}}", again); // untouched

    var tmp_buf: [fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{path});
    try testing.expectError(error.FileNotFound, fs.cwd().openFile(tmp, .{}));
}

test "readRaw/writeRaw fail cleanly when no path is set" {
    clearConfigPathForTest();
    try testing.expectError(error.ConfigPathNotSet, readRaw(testing.allocator));
    try testing.expectError(error.ConfigPathNotSet, writeRaw(testing.allocator, "{}"));
}

test "setConfigPath rejects paths longer than the buffer" {
    defer clearConfigPathForTest();
    const too_long: [fs.max_path_bytes + 1]u8 = @splat('a');
    try testing.expectError(error.PathTooLong, setConfigPath(&too_long));
}

test "routing store: rollover is written into config.json, everything else preserved" {
    var path_buf: [fs.max_path_bytes]u8 = undefined;
    const path = try testConfigFile(&path_buf, "routing.json");
    defer removeTestFiles(path);
    defer clearConfigPathForTest();
    try setConfigPath(path);

    const initial =
        \\{"providers":{"openai":{"api_key":"sk-x"}},"smart_routing":[{"name":"fast","api_key":"my-fast","main_model":"p/a","alternatives":["p/b"]}]}
    ;
    try writeRaw(testing.allocator, initial);

    smart_routing.init(testing.allocator, initial);
    defer smart_routing.deinit();
    installRoutingStore();
    defer smart_routing.setStore(null);

    {
        const handle = smart_routing.acquire().?;
        defer handle.release();
        const group = handle.sr.lookup("my-fast").?;
        const next = (try handle.sr.rollover(group, testing.allocator)).?;
        defer testing.allocator.free(next);
        try handle.sr.persistState(testing.allocator);
    }

    const raw = try readRaw(testing.allocator);
    defer testing.allocator.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, raw, .{});
    defer parsed.deinit();

    const group = parsed.value.object.get("smart_routing").?.array.items[0].object;
    try testing.expectEqualStrings("p/b", group.get("current_model").?.string);
    try testing.expectEqualStrings("p/a", group.get("main_model").?.string);
    const key = parsed.value.object.get("providers").?.object.get("openai").?.object.get("api_key").?;
    try testing.expectEqualStrings("sk-x", key.string);

    // resetGroup goes back to main_model and rewrites the file
    {
        const handle = smart_routing.acquire().?;
        defer handle.release();
        const g = handle.sr.lookup("my-fast").?;
        try handle.sr.resetGroup(g, testing.allocator);
    }
    const raw2 = try readRaw(testing.allocator);
    defer testing.allocator.free(raw2);
    try testing.expect(std.mem.indexOf(u8, raw2, "\"current_model\": \"p/a\"") != null);
}

test "routing store: a missing config file surfaces as an error, not a crash" {
    clearConfigPathForTest();
    installRoutingStore();
    defer smart_routing.setStore(null);

    const groups = [_]smart_routing.RoutingState{.{ .name = "g", .current_model = "x" }};
    try testing.expectError(error.ConfigPathNotSet, routing_store.save(testing.allocator, &groups));
}
