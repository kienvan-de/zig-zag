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

//! Smart Routing — ordered model fallback groups with stable API key aliases.
//!
//! Each group has an `api_key` (e.g. "my-claude") that clients use as the model ID.
//! Requests arriving for a known api_key are transparently routed to `current_model`,
//! with automatic rollover to alternatives on retryable errors.
//!
//! Groups without an api_key are ignored for routing (and excluded from /v1/models).
//!
//! Thread-safety: each RouteGroup has its own mutex guarding `current_model`.
//! The global singleton is guarded by `g_mutex` for init/reload only.
//!
//! Persistence: core does not know where (or whether) the current model of each
//! group is stored. The consumer registers a `Store` via `setStore()`; core calls
//! `Store.save` after every rollover and reset. Restoring state is done by the
//! consumer through the `current_model` field of the JSON passed to `init()`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sync = @import("sync.zig");
const log = @import("log.zig");
const openai_common = @import("providers/openai/types.zig");

// ============================================================================
// Persistence hook (implemented by the consumer)
// ============================================================================

/// The routing position of one group, as handed to `Store.save`.
pub const RoutingState = struct {
    /// Group name as configured (empty for malformed placeholder entries).
    name: []const u8,
    /// Model the group currently routes to.
    current_model: []const u8,
};

/// Consumer-supplied storage for smart-routing state.
///
/// `save` receives **all** groups in configuration order (including empty
/// placeholders for malformed entries, so the position of an entry matches its
/// position in the config array). Slices are only valid for the duration of the
/// call; `allocator` is scratch memory for the duration of the call. `save` may
/// be called from any request thread, but calls are serialized by core, so a
/// stale snapshot can never overwrite a newer one.
///
/// A failing `save` is logged as a warning and never fails the request.
pub const Store = struct {
    save: *const fn (allocator: Allocator, groups: []const RoutingState) anyerror!void,
};

/// Active store. The pointee must outlive its registration (the consumer owns it).
var g_store: std.atomic.Value(?*const Store) = std.atomic.Value(?*const Store).init(null);
/// Serializes `Store.save` calls so snapshots reach the consumer in order.
var g_store_mutex: sync.Mutex = .{};

/// Register the consumer's store, or pass `null` to disable persistence
/// (the default: routing state then lives in memory only).
pub fn setStore(store: ?*const Store) void {
    g_store.store(store, .release);
}

// ============================================================================
// Data structures
// ============================================================================

pub const RouteGroup = struct {
    name: []const u8, // borrowed from _parsed JSON tree
    api_key: []const u8, // borrowed from _parsed; empty = excluded from routing
    enabled: bool,
    main_model: []const u8, // borrowed from _parsed JSON tree
    alternatives: []const []const u8, // heap-alloc'd slice; strings borrowed from _parsed
    current_model: []u8, // heap-allocated mutable copy; freed by deinit
    mutex: sync.Mutex = .{},

    fn deinit(self: *RouteGroup, allocator: Allocator) void {
        allocator.free(self.current_model);
        allocator.free(self.alternatives);
    }
};

pub const SmartRouting = struct {
    allocator: Allocator,
    groups: []RouteGroup,
    index: std.StringHashMap(*RouteGroup), // api_key -> *RouteGroup (only groups with non-empty api_key)
    _parsed: std.json.Parsed(std.json.Value), // owns all borrowed strings

    /// Parse `smart_routing` from a raw JSON config string.
    /// Returns null if the key is absent. Caller must call deinit().
    pub fn parse(allocator: Allocator, raw_json: []const u8) !?SmartRouting {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw_json, .{});
        errdefer parsed.deinit();

        if (parsed.value != .object) return null;
        const root_obj = parsed.value.object;

        const sr_value = root_obj.get("smart_routing") orelse {
            parsed.deinit();
            return null;
        };
        if (sr_value != .array) {
            parsed.deinit();
            return null;
        }

        const items = sr_value.array.items;
        const groups = try allocator.alloc(RouteGroup, items.len);
        var groups_init: usize = 0;
        errdefer {
            for (groups[0..groups_init]) |*g| g.deinit(allocator);
            allocator.free(groups);
        }

        for (items, 0..) |item, i| {
            if (item != .object) {
                log.warn("[smart_routing] group[{d}] is not an object, skipping", .{i});
                groups[groups_init] = .{
                    .name = "",
                    .api_key = "",
                    .enabled = false,
                    .main_model = "",
                    .alternatives = &.{},
                    .current_model = try allocator.dupe(u8, ""),
                };
                groups_init += 1;
                continue;
            }
            const obj = item.object;

            const name = if (obj.get("name")) |v| (if (v == .string) v.string else "") else "";
            const api_key = if (obj.get("api_key")) |v| (if (v == .string) v.string else "") else "";
            const enabled = if (obj.get("enabled")) |v| (if (v == .bool) v.bool else true) else true;
            const main_model = if (obj.get("main_model")) |v| (if (v == .string) v.string else "") else "";
            const current_model_str = if (obj.get("current_model")) |v| (if (v == .string) v.string else main_model) else main_model;

            // Parse alternatives array
            var alts: []const []const u8 = &.{};
            errdefer if (alts.len > 0) allocator.free(alts);
            if (obj.get("alternatives")) |alts_val| {
                if (alts_val == .array) {
                    const alt_items = alts_val.array.items;
                    const alt_slice = try allocator.alloc([]const u8, alt_items.len);
                    errdefer allocator.free(alt_slice); // Bug #2 fix: free on any error below
                    var alt_count: usize = 0;
                    for (alt_items) |alt_item| {
                        if (alt_item == .string) {
                            alt_slice[alt_count] = alt_item.string;
                            alt_count += 1;
                        }
                    }
                    alts = alt_slice[0..alt_count];
                    if (alt_count < alt_items.len) {
                        // Shrink to only valid entries — reallocate to exact size
                        const trimmed = try allocator.alloc([]const u8, alt_count);
                        @memcpy(trimmed, alts);
                        allocator.free(alt_slice);
                        alts = trimmed;
                    }
                }
            }

            groups[groups_init] = .{
                .name = name,
                .api_key = api_key,
                .enabled = enabled,
                .main_model = main_model,
                .alternatives = alts,
                .current_model = try allocator.dupe(u8, current_model_str),
            };
            groups_init += 1;
            alts = &.{}; // transferred to group — disarm outer errdefer
        }

        // Build lookup index: api_key -> *RouteGroup (skip groups with empty api_key)
        var index = std.StringHashMap(*RouteGroup).init(allocator);
        errdefer index.deinit();
        for (groups[0..groups_init]) |*g| {
            if (g.api_key.len > 0) {
                try index.put(g.api_key, g);
            }
        }

        return SmartRouting{
            .allocator = allocator,
            .groups = groups[0..groups_init],
            .index = index,
            ._parsed = parsed,
        };
    }

    pub fn deinit(self: *SmartRouting) void {
        for (self.groups) |*g| g.deinit(self.allocator);
        self.allocator.free(self.groups);
        self.index.deinit();
        self._parsed.deinit();
    }

    /// Look up a group by api_key. Returns null if not found or disabled.
    pub fn lookup(self: *SmartRouting, model: []const u8) ?*RouteGroup {
        const g = self.index.get(model) orelse return null;
        if (!g.enabled) return null;
        return g;
    }

    /// Return a slice of Model entries for all groups that have a non-empty api_key.
    /// Caller owns the returned slice and must free it with freeGroupModels().
    pub fn listGroupModels(self: *SmartRouting, allocator: Allocator) ![]openai_common.Model {
        var list = std.ArrayList(openai_common.Model).empty;
        defer list.deinit(allocator);
        for (self.groups) |*g| {
            if (g.api_key.len == 0) continue;
            try list.append(allocator, openai_common.Model{
                .id = g.api_key,
                .object = "model",
                .created = 0,
                .owned_by = "zig-zag",
            });
        }
        return list.toOwnedSlice(allocator);
    }

    /// Free the slice returned by listGroupModels.
    pub fn freeGroupModels(allocator: Allocator, models: []openai_common.Model) void {
        allocator.free(models);
    }

    /// Return a heap-allocated copy of the group's current_model. Caller frees.
    pub fn getCurrentModel(self: *SmartRouting, group: *RouteGroup, allocator: Allocator) ![]u8 {
        _ = self;
        group.mutex.lock();
        defer group.mutex.unlock();
        return allocator.dupe(u8, group.current_model);
    }

    /// Advance current_model to the next alternative.
    /// Returns a heap-allocated copy of the new model string (caller frees with
    /// the passed `allocator`), or null if all alternatives are exhausted.
    ///
    /// The copy STORED into `group.current_model` is allocated with the stable
    /// `self.allocator` (not the caller's `allocator`), because the group outlives
    /// the request: storing a per-request-arena slice into the long-lived group
    /// leaves a dangling pointer once the request arena is freed, which the next
    /// request's getCurrentModel would dereference.
    pub fn rollover(self: *SmartRouting, group: *RouteGroup, allocator: Allocator) !?[]u8 {
        group.mutex.lock();
        defer group.mutex.unlock();

        const cur = group.current_model;

        // Find position of current_model in the full chain [main_model, alt0, alt1, ...]
        // If current == main_model, next is alternatives[0]
        // If current == alternatives[i], next is alternatives[i+1]
        if (std.mem.eql(u8, cur, group.main_model)) {
            if (group.alternatives.len == 0) return null;
            return try self.advanceTo(group, group.alternatives[0], allocator);
        }

        for (group.alternatives, 0..) |alt, i| {
            if (std.mem.eql(u8, cur, alt)) {
                const next_idx = i + 1;
                if (next_idx >= group.alternatives.len) return null; // exhausted
                return try self.advanceTo(group, group.alternatives[next_idx], allocator);
            }
        }

        // current_model not found in chain (stale state after config rename) — reset to main_model
        if (group.main_model.len == 0) return null;
        return try self.advanceTo(group, group.main_model, allocator);
    }

    /// Set `group.current_model` to a stable-allocator copy of `next` and return
    /// a caller-owned copy on `allocator`. Assumes `group.mutex` is held.
    /// On OOM of the returned copy, the stored copy is rolled back so the group
    /// is never left owning memory the caller can't account for.
    fn advanceTo(self: *SmartRouting, group: *RouteGroup, next: []const u8, allocator: Allocator) !?[]u8 {
        const new_cur = try self.allocator.dupe(u8, next);
        const ret = allocator.dupe(u8, next) catch |e| {
            self.allocator.free(new_cur);
            return e;
        };
        self.allocator.free(group.current_model);
        group.current_model = new_cur;
        return @as(?[]u8, ret);
    }

    /// Reset a group's current_model back to main_model and persist it via the store.
    /// The stored copy uses the stable `self.allocator` (see `rollover`); the
    /// passed `allocator` is used only for the transient snapshot in `persistState`.
    pub fn resetGroup(self: *SmartRouting, group: *RouteGroup, allocator: Allocator) !void {
        {
            // Allocate before locking so OOM never holds the mutex.
            const new_model = try self.allocator.dupe(u8, group.main_model);
            group.mutex.lock();
            defer group.mutex.unlock();
            self.allocator.free(group.current_model);
            group.current_model = new_model;
        }
        try self.persistState(allocator);
    }

    /// Hand the current model of every group to the consumer's `Store`.
    /// No-op when no store is registered.
    pub fn persistState(self: *SmartRouting, allocator: Allocator) !void {
        const store = g_store.load(.acquire) orelse {
            log.debug("[smart_routing] persistState: no store registered, state kept in memory only", .{});
            return;
        };

        // Snapshot *inside* the store mutex: whichever call saves last also took
        // the newest snapshot, so a stale state can never overwrite a newer one.
        g_store_mutex.lock();
        defer g_store_mutex.unlock();

        const states = try self.snapshotState(allocator);
        defer freeSnapshot(allocator, states);

        store.save(allocator, states) catch |err| {
            log.err("[smart_routing] persistState: store failed: {}", .{err});
            return err;
        };

        log.info("[smart_routing] Persisted current_model for {d} group(s)", .{states.len});
    }

    /// Copy the routing position of all groups. `current_model` is duplicated
    /// under the per-group mutex (race-free against concurrent rollover/reset).
    /// Free with `freeSnapshot`.
    fn snapshotState(self: *SmartRouting, allocator: Allocator) ![]RoutingState {
        const states = try allocator.alloc(RoutingState, self.groups.len);
        var copied: usize = 0;
        errdefer {
            for (states[0..copied]) |st| allocator.free(st.current_model);
            allocator.free(states);
        }
        for (self.groups, 0..) |*g, i| {
            g.mutex.lock();
            defer g.mutex.unlock();
            states[i] = .{
                .name = g.name,
                .current_model = try allocator.dupe(u8, g.current_model),
            };
            copied += 1;
        }
        return states;
    }

    fn freeSnapshot(allocator: Allocator, states: []RoutingState) void {
        for (states) |st| allocator.free(st.current_model);
        allocator.free(states);
    }
};

// ============================================================================
// API key derivation
// ============================================================================

// ============================================================================
// Global singleton
// ============================================================================

var g_routing: ?SmartRouting = null;
// RwLock: shared (read) for callers of acquire(); exclusive (write) for init/reload.
// This prevents use-after-free: reload() blocks until all in-flight handles release.
var g_rwlock: sync.RwLock = .{};
// Stored once at init() time; reload() always uses this stable allocator so
// deinit() of the previous SmartRouting never touches a freed arena.
// Read and written only while holding g_rwlock exclusive.
var g_allocator: ?Allocator = null;

/// RAII guard returned by acquire(). Holds the shared read-lock for its lifetime.
/// Call release() (or defer handle.release()) when done with the SmartRouting pointer.
pub const SmartRoutingHandle = struct {
    sr: *SmartRouting,

    pub fn release(self: SmartRoutingHandle) void {
        _ = self;
        g_rwlock.unlockShared();
    }
};

/// Initialise the global smart routing state from raw config JSON.
/// Called once at server startup. Safe to call again (replaces state).
pub fn init(allocator: Allocator, raw_json: []const u8) void {
    g_rwlock.lock();
    defer g_rwlock.unlock();
    initLocked(allocator, raw_json);
}

/// Reload after a config save. Always uses the allocator from the initial
/// init() call so the previous SmartRouting is freed with the correct allocator,
/// not the per-request arena that triggered the save.
pub fn reload(raw_json: []const u8) void {
    g_rwlock.lock();
    defer g_rwlock.unlock();
    const allocator = g_allocator orelse {
        log.warn("[smart_routing] reload: skipped (not yet initialised)", .{});
        return;
    };
    initLocked(allocator, raw_json);
}

/// Must be called with g_rwlock held exclusively.
fn initLocked(allocator: Allocator, raw_json: []const u8) void {
    // g_allocator written under exclusive lock — no TOCTOU.
    g_allocator = allocator;

    const maybe_new = SmartRouting.parse(allocator, raw_json) catch |err| {
        log.err("[smart_routing] init: parse failed: {}", .{err});
        if (g_routing) |*old| old.deinit();
        g_routing = null;
        return;
    };

    // Preserve in-memory current_model values across reloads so a stale UI save
    // (with pre-failover current_model in its body) does not revert failover state.
    if (maybe_new) |*new_sr| {
        if (g_routing) |*old_sr| {
            for (new_sr.groups) |*new_g| {
                if (new_g.api_key.len == 0) continue;
                const old_g = old_sr.index.get(new_g.api_key) orelse continue;
                old_g.mutex.lock();
                const preserved = allocator.dupe(u8, old_g.current_model) catch {
                    old_g.mutex.unlock();
                    continue;
                };
                old_g.mutex.unlock();
                allocator.free(new_g.current_model);
                new_g.current_model = preserved;
            }
        }
    }

    if (g_routing) |*old| old.deinit();
    g_routing = maybe_new;

    if (g_routing) |sr| {
        log.info("[smart_routing] Loaded {d} group(s), {d} routable", .{ sr.groups.len, sr.index.count() });
    }
}

/// Release all smart routing state. Must be called before the allocator passed
/// to init() is destroyed. After this call, g_routing and g_allocator are null.
pub fn deinit() void {
    g_rwlock.lock();
    defer g_rwlock.unlock();
    if (g_routing) |*old| old.deinit();
    g_routing = null;
    g_allocator = null;
}

/// Acquire a read-lock on the global SmartRouting and return a RAII handle.
/// Returns null if smart routing is not initialised or has no groups configured.
/// The caller MUST call handle.release() (typically via defer) when done.
/// The handle prevents concurrent reload() from freeing the SmartRouting.
pub fn acquire() ?SmartRoutingHandle {
    g_rwlock.lockShared();
    if (g_routing) |*sr| {
        return SmartRoutingHandle{ .sr = sr };
    }
    g_rwlock.unlockShared();
    return null;
}

// ============================================================================
// Tests — persistence goes through the consumer-supplied Store
// ============================================================================

const testing = std.testing;

const test_config =
    \\{"smart_routing":[
    \\  {"name":"fast","api_key":"my-fast","main_model":"p/a","alternatives":["p/b","p/c"]},
    \\  5,
    \\  {"name":"cheap","api_key":"my-cheap","main_model":"q/x","current_model":"q/y","alternatives":["q/y"]}
    \\]}
;

/// In-memory Store: remembers the last snapshot it was given.
const FakeStore = struct {
    var calls: usize = 0;
    var names: [8][32]u8 = undefined;
    var name_lens: [8]usize = undefined;
    var models: [8][32]u8 = undefined;
    var model_lens: [8]usize = undefined;
    var group_count: usize = 0;
    var fail: bool = false;

    fn reset() void {
        calls = 0;
        group_count = 0;
        fail = false;
    }

    fn save(_: Allocator, groups: []const RoutingState) anyerror!void {
        if (fail) return error.StoreDown;
        calls += 1;
        group_count = groups.len;
        for (groups, 0..) |g, i| {
            @memcpy(names[i][0..g.name.len], g.name);
            name_lens[i] = g.name.len;
            @memcpy(models[i][0..g.current_model.len], g.current_model);
            model_lens[i] = g.current_model.len;
        }
    }

    fn name(i: usize) []const u8 {
        return names[i][0..name_lens[i]];
    }

    fn model(i: usize) []const u8 {
        return models[i][0..model_lens[i]];
    }

    const store = Store{ .save = save };
};

test "rollover state is delivered to the store, all groups in config order" {
    FakeStore.reset();
    setStore(&FakeStore.store);
    defer setStore(null);

    var sr = (try SmartRouting.parse(testing.allocator, test_config)).?;
    defer sr.deinit();

    const group = sr.lookup("my-fast").?;
    const next = (try sr.rollover(group, testing.allocator)).?;
    defer testing.allocator.free(next);
    try testing.expectEqualStrings("p/b", next);

    try sr.persistState(testing.allocator);

    try testing.expectEqual(@as(usize, 1), FakeStore.calls);
    try testing.expectEqual(@as(usize, 3), FakeStore.group_count);
    try testing.expectEqualStrings("fast", FakeStore.name(0));
    try testing.expectEqualStrings("p/b", FakeStore.model(0));
    // malformed entry keeps its slot as an empty placeholder
    try testing.expectEqualStrings("", FakeStore.name(1));
    try testing.expectEqualStrings("cheap", FakeStore.name(2));
    try testing.expectEqualStrings("q/y", FakeStore.model(2));
}

test "resetGroup restores main_model and persists it" {
    FakeStore.reset();
    setStore(&FakeStore.store);
    defer setStore(null);

    var sr = (try SmartRouting.parse(testing.allocator, test_config)).?;
    defer sr.deinit();

    const group = sr.lookup("my-cheap").?;
    try sr.resetGroup(group, testing.allocator);

    try testing.expectEqual(@as(usize, 1), FakeStore.calls);
    try testing.expectEqualStrings("q/x", FakeStore.model(2));
}

test "a failing store reports the error but leaves in-memory state intact" {
    FakeStore.reset();
    FakeStore.fail = true;
    setStore(&FakeStore.store);
    defer setStore(null);

    var sr = (try SmartRouting.parse(testing.allocator, test_config)).?;
    defer sr.deinit();

    const group = sr.lookup("my-fast").?;
    const next = (try sr.rollover(group, testing.allocator)).?;
    defer testing.allocator.free(next);

    try testing.expectError(error.StoreDown, sr.persistState(testing.allocator));

    const cur = try sr.getCurrentModel(group, testing.allocator);
    defer testing.allocator.free(cur);
    try testing.expectEqualStrings("p/b", cur);
}

test "without a store persistState is a no-op" {
    setStore(null);
    var sr = (try SmartRouting.parse(testing.allocator, test_config)).?;
    defer sr.deinit();
    try sr.persistState(testing.allocator);
}
