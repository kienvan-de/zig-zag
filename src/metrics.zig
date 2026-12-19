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

//! Metrics persistence — stores usage and the budget period in `metrics.json`.
//!
//! Implements `core.metrics.Store`; core hands over a `State` and does not know
//! this is a file. Register with `install()` at startup, before `metrics.load()`.
//!
//! Location: `$ZIG_ZAG_METRICS`, or `<zig-zag data dir>/metrics.json`
//! (`~/.config/zig-zag/metrics.json` on POSIX).
//!
//! Format (unchanged):
//! `{"period_start": N, "usage": {"provider": {"model": {"input", "cache_write", "cache_read", "output"}}}}`

const std = @import("std");
const core = @import("zag-core");
const core_metrics = core.metrics;
const fs = @import("fs.zig");
const env = @import("env.zig");
const log = core.log;

const Allocator = std.mem.Allocator;
const State = core_metrics.State;
const ProviderUsage = core_metrics.ProviderUsage;
const ModelUsage = core_metrics.ModelUsage;
const TokenUsage = core_metrics.TokenUsage;

const METRICS_FILENAME = "metrics.json";

/// Usage maps with many models can be large.
const max_metrics_bytes = 1024 * 1024; // 1 MB

const store = core_metrics.Store{ .load = loadCallback, .save = saveCallback };

/// Register the metrics file as the persistence target for core metrics.
pub fn install() void {
    core_metrics.setStore(&store);
}

fn metricsPath(buf: []u8) ?[]const u8 {
    if (env.get("ZIG_ZAG_METRICS")) |p| return p;
    return fs.zigZagDataPath(buf, METRICS_FILENAME);
}

fn loadCallback(allocator: Allocator) anyerror!?State {
    var path_buf: [fs.max_path_bytes]u8 = undefined;
    const path = metricsPath(&path_buf) orelse return null;
    return loadFrom(allocator, path);
}

fn saveCallback(allocator: Allocator, state: State) anyerror!void {
    var path_buf: [fs.max_path_bytes]u8 = undefined;
    const path = metricsPath(&path_buf) orelse return;
    return saveTo(allocator, path, state);
}

/// Load the state stored at `path`. Returns null if the file does not exist.
fn loadFrom(allocator: Allocator, path: []const u8) !?State {
    const content = fs.cwd().readFileAlloc(allocator, path, max_metrics_bytes) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(content);
    return try parse(allocator, content);
}

/// Atomically write `state` to `path` (temp file + rename).
fn saveTo(allocator: Allocator, path: []const u8, state: State) !void {
    const json = try serialize(allocator, state);
    defer allocator.free(json);
    try fs.atomicWriteFile(path, json);
}

/// Serialize `state` into the compact `metrics.json` format. Caller frees.
fn serialize(allocator: Allocator, state: State) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    try buf.print(allocator, "{{\"period_start\":{d},\"usage\":{{", .{state.period_start});

    for (state.usage, 0..) |provider, i| {
        if (i > 0) try buf.append(allocator, ',');
        try buf.print(allocator, "{f}:{{", .{std.json.fmt(provider.provider, .{})});

        for (provider.models, 0..) |model, j| {
            if (j > 0) try buf.append(allocator, ',');
            const u = model.usage;
            try buf.print(
                allocator,
                "{f}:{{\"input\":{d},\"cache_write\":{d},\"cache_read\":{d},\"output\":{d}}}",
                .{ std.json.fmt(model.model, .{}), u.input, u.cache_write, u.cache_read, u.output },
            );
        }
        try buf.append(allocator, '}');
    }

    try buf.appendSlice(allocator, "}}");
    return buf.toOwnedSlice(allocator);
}

/// Parse `metrics.json` content. Returns null if it is not a JSON object.
/// The result is laid out like `metrics.snapshotUsageByProvider` so core can
/// release it with `freeUsageSnapshot`.
fn parse(allocator: Allocator, content: []const u8) !?State {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, content, .{});
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return null;

    var period_start: i64 = 0;
    if (root.object.get("period_start")) |v| {
        if (v == .integer) period_start = v.integer;
    }

    var providers = std.ArrayList(ProviderUsage).empty;
    errdefer {
        for (providers.items) |p| freeProvider(allocator, p);
        providers.deinit(allocator);
    }

    if (root.object.get("usage")) |usage_val| {
        if (usage_val == .object) {
            var provider_iter = usage_val.object.iterator();
            while (provider_iter.next()) |provider_entry| {
                if (provider_entry.value_ptr.* != .object) continue;

                const provider_name = try allocator.dupe(u8, provider_entry.key_ptr.*);
                errdefer allocator.free(provider_name);

                var models = std.ArrayList(ModelUsage).empty;
                errdefer {
                    for (models.items) |m| allocator.free(m.model);
                    models.deinit(allocator);
                }

                var model_iter = provider_entry.value_ptr.object.iterator();
                while (model_iter.next()) |model_entry| {
                    if (model_entry.value_ptr.* != .object) continue;
                    const obj = model_entry.value_ptr.object;

                    var usage = TokenUsage{};
                    if (obj.get("input")) |v| {
                        if (v == .integer and v.integer >= 0) usage.input = @intCast(v.integer);
                    }
                    if (obj.get("cache_write")) |v| {
                        if (v == .integer and v.integer >= 0) usage.cache_write = @intCast(v.integer);
                    }
                    if (obj.get("cache_read")) |v| {
                        if (v == .integer and v.integer >= 0) usage.cache_read = @intCast(v.integer);
                    }
                    if (obj.get("output")) |v| {
                        if (v == .integer and v.integer >= 0) usage.output = @intCast(v.integer);
                    }

                    const model_name = try allocator.dupe(u8, model_entry.key_ptr.*);
                    errdefer allocator.free(model_name);
                    try models.append(allocator, .{ .model = model_name, .usage = usage });
                }

                try providers.append(allocator, .{
                    .provider = provider_name,
                    .models = try models.toOwnedSlice(allocator),
                });
            }
        }
    }

    return .{ .period_start = period_start, .usage = try providers.toOwnedSlice(allocator) };
}

fn freeProvider(allocator: Allocator, p: ProviderUsage) void {
    for (p.models) |m| allocator.free(m.model);
    allocator.free(p.models);
    allocator.free(p.provider);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn testPath(buf: []u8, name: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "/tmp/zag-metrics-test-{d}-{s}", .{ std.c.getpid(), name });
}

fn sampleState(allocator: Allocator) !State {
    const models = try allocator.alloc(ModelUsage, 1);
    models[0] = .{
        .model = try allocator.dupe(u8, "gpt-4o"),
        .usage = .{ .input = 100, .cache_write = 5, .cache_read = 7, .output = 42 },
    };
    const usage = try allocator.alloc(ProviderUsage, 1);
    usage[0] = .{ .provider = try allocator.dupe(u8, "openai"), .models = models };
    return .{ .period_start = 1700000000, .usage = usage };
}

test "serialize produces the exact metrics.json format" {
    const state = try sampleState(testing.allocator);
    defer core_metrics.freeUsageSnapshot(testing.allocator, state.usage);

    const json = try serialize(testing.allocator, state);
    defer testing.allocator.free(json);

    try testing.expectEqualStrings(
        "{\"period_start\":1700000000,\"usage\":{\"openai\":{\"gpt-4o\":{\"input\":100,\"cache_write\":5,\"cache_read\":7,\"output\":42}}}}",
        json,
    );
}

test "serialize of empty state" {
    const json = try serialize(testing.allocator, .{ .period_start = 0, .usage = &.{} });
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("{\"period_start\":0,\"usage\":{}}", json);
}

test "parse restores period_start and usage; tolerates junk entries" {
    const state = (try parse(testing.allocator,
        \\{"period_start":123,"usage":{"openai":{"gpt-4o":{"input":1,"cache_write":2,"cache_read":3,"output":4},"bad":7},"junk":5}}
    )).?;
    defer core_metrics.freeUsageSnapshot(testing.allocator, state.usage);

    try testing.expectEqual(@as(i64, 123), state.period_start);
    try testing.expectEqual(@as(usize, 1), state.usage.len);
    try testing.expectEqualStrings("openai", state.usage[0].provider);
    try testing.expectEqual(@as(usize, 1), state.usage[0].models.len);
    try testing.expectEqualStrings("gpt-4o", state.usage[0].models[0].model);
    try testing.expectEqual(TokenUsage{ .input = 1, .cache_write = 2, .cache_read = 3, .output = 4 }, state.usage[0].models[0].usage);
}

test "parse of non-object returns null, of invalid JSON errors" {
    try testing.expect((try parse(testing.allocator, "[1,2]")) == null);
    try testing.expectError(error.SyntaxError, parse(testing.allocator, "{nope"));
}

test "saveTo then loadFrom round-trips; missing file loads as null" {
    var path_buf: [fs.max_path_bytes]u8 = undefined;
    const path = try testPath(&path_buf, "roundtrip.json");
    defer fs.cwd().deleteFile(path) catch {};

    try testing.expect((try loadFrom(testing.allocator, path)) == null);

    const state = try sampleState(testing.allocator);
    defer core_metrics.freeUsageSnapshot(testing.allocator, state.usage);
    try saveTo(testing.allocator, path, state);

    const loaded = (try loadFrom(testing.allocator, path)).?;
    defer core_metrics.freeUsageSnapshot(testing.allocator, loaded.usage);
    try testing.expectEqual(state.period_start, loaded.period_start);
    try testing.expectEqualStrings("openai", loaded.usage[0].provider);
    try testing.expectEqual(state.usage[0].models[0].usage, loaded.usage[0].models[0].usage);
}

test "end-to-end through core.metrics: persist writes the file, load restores it" {
    var path_buf: [fs.max_path_bytes]u8 = undefined;
    const path = try testPath(&path_buf, "e2e.json");
    defer fs.cwd().deleteFile(path) catch {};

    // Route the store at a test file via a custom callback pair.
    const Ctx = struct {
        var file_path: []const u8 = "";
        fn load(a: Allocator) anyerror!?State {
            return loadFrom(a, file_path);
        }
        fn save(a: Allocator, st: State) anyerror!void {
            return saveTo(a, file_path, st);
        }
    };
    Ctx.file_path = path;
    const test_store = core_metrics.Store{ .load = Ctx.load, .save = Ctx.save };
    core_metrics.setStore(&test_store);
    defer core_metrics.setStore(null);

    core_metrics.initUsageMap(testing.allocator);
    core_metrics.recordUsage("openai", "gpt-4o", 10, 1, 2, 20);
    core_metrics.setPeriodStart(555);
    core_metrics.persist();
    core_metrics.deinitUsageMap();
    core_metrics.setPeriodStart(0);

    core_metrics.initUsageMap(testing.allocator);
    defer core_metrics.deinitUsageMap();
    core_metrics.load();

    try testing.expectEqual(@as(i64, 555), core_metrics.getPeriodStart());
    const u = core_metrics.getModelUsage("openai", "gpt-4o").?;
    try testing.expectEqual(TokenUsage{ .input = 10, .cache_write = 1, .cache_read = 2, .output = 20 }, u);
    core_metrics.setPeriodStart(0);
}
