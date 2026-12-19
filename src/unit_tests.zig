//! Wrapper unit-test root. Pulls in every wrapper module that has `test` blocks.
//! Run with `zig build test-unit`.

test {
    _ = @import("fs.zig");
    _ = @import("config.zig");
    _ = @import("metrics.zig");
    _ = @import("copilot.zig");
    _ = @import("curl.zig");
    _ = @import("auth_callback.zig");
    _ = @import("process_stats.zig");
    _ = @import("no_file_access_test.zig");
}
