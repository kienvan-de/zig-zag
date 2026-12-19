//! Helpers shared by unit tests inside core. Only referenced from `test` blocks.

const std = @import("std");
const config_mod = @import("config.zig");

/// Build a core `Config` from JSON text. The caller owns it (`deinit()`).
pub fn parseConfig(allocator: std.mem.Allocator, json: []const u8) !config_mod.Config {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    return config_mod.Config.parseFromJson(allocator, parsed);
}
