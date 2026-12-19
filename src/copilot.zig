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

//! Copilot OAuth-token persistence — stores the GitHub OAuth token in
//! `~/.config/github-copilot/apps.json` (shared with other GitHub Copilot apps).
//!
//! Implements `core.copilot_store.TokenStore`; core only asks for the token of a
//! `client_id` and does not know this is a file. Register with `install()` at
//! startup.
//!
//! File layout (unchanged): an object keyed `"github.com:<client_id>"`, each entry
//! `{"oauth_token": "...", "githubAppId": "<client_id>"}`. Entries of other apps
//! are preserved on save and delete.
//!
//! The file is deliberately rewritten in place (not via temp file + rename) so
//! that its permissions, which belong to the other apps sharing it, are kept.

const std = @import("std");
const core = @import("zag-core");
const copilot_store = core.copilot_store;
const fs = @import("fs.zig");
const log = core.log;

const Allocator = std.mem.Allocator;

const max_apps_bytes = 1024 * 1024; // 1 MB

const store = copilot_store.TokenStore{
    .load = loadCallback,
    .save = saveCallback,
    .delete = deleteCallback,
};

/// Register `apps.json` as the persistence target for the Copilot OAuth token.
pub fn install() void {
    copilot_store.setTokenStore(&store);
}

fn appsPath(buf: []u8) ![]const u8 {
    return fs.vendorConfigPath(buf, "github-copilot", "apps.json") orelse {
        log.err("[Copilot] Could not resolve apps.json path (HOME/APPDATA not set)", .{});
        return error.HomeNotFound;
    };
}

fn loadCallback(allocator: Allocator, client_id: []const u8) anyerror!?[]u8 {
    var path_buf: [fs.max_path_bytes]u8 = undefined;
    return loadAt(allocator, try appsPath(&path_buf), client_id);
}

fn saveCallback(allocator: Allocator, client_id: []const u8, token: []const u8) anyerror!void {
    var path_buf: [fs.max_path_bytes]u8 = undefined;
    return saveAt(allocator, try appsPath(&path_buf), client_id, token);
}

fn deleteCallback(allocator: Allocator, client_id: []const u8) anyerror!void {
    var path_buf: [fs.max_path_bytes]u8 = undefined;
    return deleteAt(allocator, try appsPath(&path_buf), client_id);
}

fn entryKey(buf: []u8, client_id: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "github.com:{s}", .{client_id}) catch error.PathTooLong;
}

/// Read the OAuth token for `client_id` from `apps_path`.
/// Returns null if the file or the entry does not exist.
fn loadAt(allocator: Allocator, apps_path: []const u8, client_id: []const u8) !?[]u8 {
    const content = fs.cwd().readFileAlloc(allocator, apps_path, max_apps_bytes) catch |err| switch (err) {
        error.FileNotFound => {
            log.debug("[Copilot] {s} not found", .{apps_path});
            return null;
        },
        else => {
            log.err("[Copilot] Failed to read {s}: {}", .{ apps_path, err });
            return error.TokenFileReadError;
        },
    };
    defer allocator.free(content);

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, content, .{}) catch |err| {
        log.err("[Copilot] Failed to parse apps.json: {}", .{err});
        return error.InvalidTokenFile;
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        log.err("[Copilot] apps.json is not a JSON object", .{});
        return error.InvalidTokenFile;
    }

    var key_buf: [256]u8 = undefined;
    const lookup_key = try entryKey(&key_buf, client_id);

    const entry = parsed.value.object.get(lookup_key) orelse {
        log.debug("[Copilot] No entry for '{s}' in apps.json", .{lookup_key});
        return null;
    };
    if (entry != .object) {
        log.err("[Copilot] Entry for '{s}' is not an object", .{lookup_key});
        return error.InvalidTokenFile;
    }

    const oauth_token_value = entry.object.get("oauth_token") orelse {
        log.debug("[Copilot] No 'oauth_token' field in entry for '{s}'", .{lookup_key});
        return null;
    };
    if (oauth_token_value != .string) {
        log.err("[Copilot] 'oauth_token' is not a string", .{});
        return error.InvalidTokenFile;
    }

    return try allocator.dupe(u8, oauth_token_value.string);
}

/// Save the OAuth token for `client_id` into `apps_path`.
/// Read-modify-write: preserves other entries in the file. Uses an arena so all
/// temporary JSON work is freed in one shot.
fn saveAt(allocator: Allocator, apps_path: []const u8, client_id: []const u8, access_token: []const u8) !void {
    // Ensure directory exists
    if (std.fs.path.dirname(apps_path)) |dir_path| {
        fs.cwd().makePath(dir_path) catch |err| {
            log.err("[Copilot] Failed to create directory {s}: {}", .{ dir_path, err });
            return error.FileWriteError;
        };
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Read existing file or start with empty object
    var root = std.json.Value{ .object = std.json.ObjectMap{} };

    if (fs.cwd().openFile(apps_path, .{})) |file| {
        defer file.close();
        if (file.readToEndAlloc(alloc, max_apps_bytes)) |content| {
            if (std.json.parseFromSlice(std.json.Value, alloc, content, .{})) |parsed| {
                if (parsed.value == .object) {
                    root = parsed.value;
                }
            } else |_| {}
        } else |_| {}
    } else |_| {}

    var key_buf: [256]u8 = undefined;
    const lookup_key = try entryKey(&key_buf, client_id);

    // Build the entry value as JSON
    const key_dupe = try alloc.dupe(u8, lookup_key);
    var entry_obj = std.json.ObjectMap{};
    try entry_obj.put(alloc, "oauth_token", std.json.Value{ .string = access_token });
    try entry_obj.put(alloc, "githubAppId", std.json.Value{ .string = client_id });
    try root.object.put(alloc, key_dupe, std.json.Value{ .object = entry_obj });

    // Serialize to buffer
    var json_buf = std.ArrayList(u8).empty;
    defer json_buf.deinit(alloc);
    json_buf.print(alloc, "{f}", .{std.json.fmt(root, .{ .whitespace = .indent_2 })}) catch |err| {
        log.err("[Copilot] Failed to serialize apps.json: {}", .{err});
        return error.FileWriteError;
    };

    // Write back (in place — see module docs)
    const out_file = fs.cwd().createFile(apps_path, .{}) catch |err| {
        log.err("[Copilot] Failed to write {s}: {}", .{ apps_path, err });
        return error.FileWriteError;
    };
    defer out_file.close();

    out_file.writeAll(json_buf.items) catch |err| {
        log.err("[Copilot] Failed to write apps.json content: {}", .{err});
        return error.FileWriteError;
    };

    log.info("[Copilot] Saved OAuth token to {s}", .{apps_path});
}

/// Remove the entry of `client_id` from `apps_path`. A missing or unparsable
/// file is not an error (nothing to remove).
fn deleteAt(allocator: Allocator, apps_path: []const u8, client_id: []const u8) !void {
    const content = fs.cwd().readFileAlloc(allocator, apps_path, max_apps_bytes) catch return;
    defer allocator.free(content);

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, content, .{}) catch return;
    defer parsed.deinit();

    if (parsed.value != .object) return;

    var key_buf: [256]u8 = undefined;
    const lookup_key = entryKey(&key_buf, client_id) catch return;

    // Rebuild object without the entry
    var new_obj = std.json.ObjectMap{};
    defer new_obj.deinit(allocator);
    var it = parsed.value.object.iterator();
    while (it.next()) |kv| {
        if (!std.mem.eql(u8, kv.key_ptr.*, lookup_key)) {
            try new_obj.put(allocator, kv.key_ptr.*, kv.value_ptr.*);
        }
    }

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    const new_val = std.json.Value{ .object = new_obj };
    buf.print(allocator, "{f}", .{std.json.fmt(new_val, .{ .whitespace = .indent_2 })}) catch |err| {
        log.err("[Copilot] failed to serialize apps.json: {}", .{err});
        return error.FileWriteError;
    };

    const out = fs.cwd().createFile(apps_path, .{ .truncate = true }) catch |err| {
        log.err("[Copilot] Failed to write {s}: {}", .{ apps_path, err });
        return error.FileWriteError;
    };
    defer out.close();
    try out.writeAll(buf.items);

    log.info("[Copilot] removed apps.json entry for '{s}'", .{lookup_key});
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn testDir(buf: []u8, name: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "/tmp/zag-copilot-test-{d}-{s}", .{ std.c.getpid(), name });
}

fn cleanup(dir: []const u8, file: []const u8) void {
    fs.cwd().deleteFile(file) catch {};
    var z: [fs.max_path_bytes]u8 = undefined;
    if (dir.len < z.len) {
        @memcpy(z[0..dir.len], dir);
        z[dir.len] = 0;
        _ = std.c.rmdir(@ptrCast(&z));
    }
}

test "load of a missing file or entry is null" {
    var dir_buf: [fs.max_path_bytes]u8 = undefined;
    var file_buf: [fs.max_path_bytes]u8 = undefined;
    const dir = try testDir(&dir_buf, "missing");
    const file = try std.fmt.bufPrint(&file_buf, "{s}/apps.json", .{dir});
    defer cleanup(dir, file);

    try testing.expect((try loadAt(testing.allocator, file, "Iv1.abc")) == null);

    try saveAt(testing.allocator, file, "Iv1.other", "tok-other");
    try testing.expect((try loadAt(testing.allocator, file, "Iv1.abc")) == null);
}

test "save then load round-trips and keeps other entries" {
    var dir_buf: [fs.max_path_bytes]u8 = undefined;
    var file_buf: [fs.max_path_bytes]u8 = undefined;
    const dir = try testDir(&dir_buf, "roundtrip");
    const file = try std.fmt.bufPrint(&file_buf, "{s}/apps.json", .{dir});
    defer cleanup(dir, file);

    try saveAt(testing.allocator, file, "Iv1.other", "tok-other");
    try saveAt(testing.allocator, file, "Iv1.abc", "tok-abc");

    const t1 = (try loadAt(testing.allocator, file, "Iv1.abc")).?;
    defer testing.allocator.free(t1);
    try testing.expectEqualStrings("tok-abc", t1);

    const t2 = (try loadAt(testing.allocator, file, "Iv1.other")).?;
    defer testing.allocator.free(t2);
    try testing.expectEqualStrings("tok-other", t2);
}

test "save writes the apps.json layout" {
    var dir_buf: [fs.max_path_bytes]u8 = undefined;
    var file_buf: [fs.max_path_bytes]u8 = undefined;
    const dir = try testDir(&dir_buf, "layout");
    const file = try std.fmt.bufPrint(&file_buf, "{s}/apps.json", .{dir});
    defer cleanup(dir, file);

    try saveAt(testing.allocator, file, "Iv1.abc", "tok-abc");

    const content = try fs.cwd().readFileAlloc(testing.allocator, file, 4096);
    defer testing.allocator.free(content);
    try testing.expectEqualStrings(
        \\{
        \\  "github.com:Iv1.abc": {
        \\    "oauth_token": "tok-abc",
        \\    "githubAppId": "Iv1.abc"
        \\  }
        \\}
    , content);
}

test "delete removes only this client's entry" {
    var dir_buf: [fs.max_path_bytes]u8 = undefined;
    var file_buf: [fs.max_path_bytes]u8 = undefined;
    const dir = try testDir(&dir_buf, "delete");
    const file = try std.fmt.bufPrint(&file_buf, "{s}/apps.json", .{dir});
    defer cleanup(dir, file);

    try saveAt(testing.allocator, file, "Iv1.other", "tok-other");
    try saveAt(testing.allocator, file, "Iv1.abc", "tok-abc");
    try deleteAt(testing.allocator, file, "Iv1.abc");

    try testing.expect((try loadAt(testing.allocator, file, "Iv1.abc")) == null);
    const t = (try loadAt(testing.allocator, file, "Iv1.other")).?;
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("tok-other", t);

    // deleting from a missing file is not an error
    try deleteAt(testing.allocator, "/tmp/zag-copilot-test-no-such-dir/apps.json", "Iv1.abc");
}

test "load of a malformed file is an error" {
    var dir_buf: [fs.max_path_bytes]u8 = undefined;
    var file_buf: [fs.max_path_bytes]u8 = undefined;
    const dir = try testDir(&dir_buf, "malformed");
    const file = try std.fmt.bufPrint(&file_buf, "{s}/apps.json", .{dir});
    defer cleanup(dir, file);

    try fs.cwd().makePath(dir);
    try fs.atomicWriteFile(file, "{not json");
    try testing.expectError(error.InvalidTokenFile, loadAt(testing.allocator, file, "Iv1.abc"));
}
