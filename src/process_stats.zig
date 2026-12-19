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

//! Process statistics (memory footprint and CPU time) for the shipped server.
//!
//! Implements `core.metrics.ProcessStatsSource`: core's `metrics.snapshot()` asks
//! for the numbers and does not know how they are measured. Register with
//! `install()` at startup.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("zag-core");
const fs = @import("fs.zig");

const ProcessStats = core.metrics.ProcessStats;

/// Register this module as the process-stats source for core.
pub fn install() void {
    core.metrics.setProcessStatsSource(&read);
}

/// task_vm_info struct for getting phys_footprint (what `top` shows as MEM).
/// We only need the first few fields up to phys_footprint.
const TaskVmInfo = extern struct {
    virtual_size: u64,
    region_count: i32,
    page_size: i32,
    resident_size: u64,
    resident_size_peak: u64,
    device: u64,
    device_peak: u64,
    internal: u64,
    internal_peak: u64,
    external: u64,
    external_peak: u64,
    reusable: u64,
    reusable_peak: u64,
    purgeable_volatile_pmap: u64,
    purgeable_volatile_resident: u64,
    purgeable_volatile_virtual: u64,
    compressed: u64,
    compressed_peak: u64,
    compressed_lifetime: u64,
    phys_footprint: u64, // This is what `top` shows as MEM
};

const TASK_VM_INFO: i32 = 22;

/// Get process stats (memory footprint and CPU time) from OS.
/// - macOS: Mach task_info for phys_footprint (like `top` MEM), getrusage for CPU time
/// - Linux: /proc/self/statm for RSS, getrusage for CPU time
/// - Windows: GetProcessTimes + K32GetProcessMemoryInfo
/// - Other POSIX: falls back to getrusage (peak RSS, CPU time)
fn read() ProcessStats {
    if (builtin.os.tag == .macos) {
        const c = std.c;
        var memory_bytes: u64 = 0;

        // Memory: phys_footprint via TASK_VM_INFO (matches `top` MEM column)
        var vm_info: TaskVmInfo = std.mem.zeroes(TaskVmInfo);
        var vm_count: c.mach_msg_type_number_t = @sizeOf(TaskVmInfo) / @sizeOf(u32);
        const vm_result = c.task_info(
            c.mach_task_self(),
            TASK_VM_INFO,
            @ptrCast(&vm_info),
            &vm_count,
        );
        if (vm_result == 0) {
            memory_bytes = vm_info.phys_footprint;
        }

        // CPU time via std.Io Clock.cpu_process — cross-platform, no getrusage needed.
        const cpu_ts = std.Io.Clock.cpu_process.now(core.time.io());
        const cpu_time_us: u64 = @intCast(@max(0, @divTrunc(cpu_ts.nanoseconds, 1000)));

        return .{ .memory_bytes = memory_bytes, .cpu_time_us = cpu_time_us };
    } else if (builtin.os.tag == .linux) {
        // Linux: Read /proc/self/statm for RSS
        var memory_bytes: u64 = 0;
        if (fs.cwd().openFile("/proc/self/statm", .{})) |file| {
            defer file.close();
            var buf: [128]u8 = undefined;
            if (file.readAll(&buf)) |bytes_read| {
                const content = buf[0..bytes_read];
                var iter = std.mem.splitScalar(u8, content, ' ');
                _ = iter.next(); // skip size
                if (iter.next()) |rss_pages_str| {
                    if (std.fmt.parseInt(u64, rss_pages_str, 10)) |rss_pages| {
                        memory_bytes = rss_pages * std.heap.pageSize();
                    } else |_| {}
                }
            } else |_| {}
        } else |_| {}

        // CPU time via std.Io Clock.cpu_process — cross-platform, no getrusage needed.
        const cpu_ts = std.Io.Clock.cpu_process.now(core.time.io());
        const cpu_time_us: u64 = @intCast(@max(0, @divTrunc(cpu_ts.nanoseconds, 1000)));

        return .{ .memory_bytes = memory_bytes, .cpu_time_us = cpu_time_us };
    } else if (builtin.os.tag == .windows) {
        // Windows: K32GetProcessMemoryInfo for working set (memory).
        // CPU time via std.Io Clock.cpu_process — replaces GetProcessTimes.
        const win = struct {
            const ProcessMemoryCounters = extern struct {
                cb: u32,
                page_fault_count: u32,
                peak_working_set_size: usize,
                working_set_size: usize,
                quota_peak_paged_pool_usage: usize,
                quota_paged_pool_usage: usize,
                quota_peak_non_paged_pool_usage: usize,
                quota_non_paged_pool_usage: usize,
                pagefile_usage: usize,
                peak_pagefile_usage: usize,
            };
            extern "kernel32" fn GetCurrentProcess() callconv(.c) std.os.windows.HANDLE;
            extern "kernel32" fn K32GetProcessMemoryInfo(
                process: std.os.windows.HANDLE,
                counters: *ProcessMemoryCounters,
                cb: u32,
            ) callconv(.c) c_int; // BOOL
        };

        var memory_bytes: u64 = 0;
        const handle = win.GetCurrentProcess();

        var pmc: win.ProcessMemoryCounters = std.mem.zeroes(win.ProcessMemoryCounters);
        pmc.cb = @sizeOf(win.ProcessMemoryCounters);
        if (win.K32GetProcessMemoryInfo(handle, &pmc, pmc.cb) != 0) {
            memory_bytes = pmc.working_set_size;
        }

        // CPU time via std.Io Clock.cpu_process — cross-platform, replaces GetProcessTimes.
        const cpu_ts = std.Io.Clock.cpu_process.now(core.time.io());
        const cpu_time_us: u64 = @intCast(@max(0, @divTrunc(cpu_ts.nanoseconds, 1000)));

        return .{ .memory_bytes = memory_bytes, .cpu_time_us = cpu_time_us };
    } else {
        // Other POSIX (FreeBSD, ...): rusage for memory (maxrss). Note maxrss units
        // vary by platform (bytes on FreeBSD, KiB on NetBSD/OpenBSD).
        // CPU time via std.Io Clock.cpu_process — no getrusage needed for CPU.
        var usage: std.posix.rusage = undefined;
        const result = std.posix.system.getrusage(std.posix.system.rusage.SELF, &usage);
        const memory_bytes: u64 = if (result == 0) @intCast(@max(0, usage.maxrss)) else 0;

        const cpu_ts = std.Io.Clock.cpu_process.now(core.time.io());
        const cpu_time_us: u64 = @intCast(@max(0, @divTrunc(cpu_ts.nanoseconds, 1000)));

        return .{ .memory_bytes = memory_bytes, .cpu_time_us = cpu_time_us };
    }
}

// ============================================================================
// Tests
// ============================================================================

test "read reports a plausible memory footprint and CPU time" {
    const stats = read();
    switch (builtin.os.tag) {
        .macos, .linux, .windows => try std.testing.expect(stats.memory_bytes > 1024 * 1024),
        else => {},
    }
    // CPU time is monotonic: a second read is not smaller.
    var spin: u64 = 0;
    for (0..2_000_000) |i| spin +%= i;
    std.mem.doNotOptimizeAway(spin);
    try std.testing.expect(read().cpu_time_us >= stats.cpu_time_us);
}

test "install makes core.metrics.snapshot report real numbers" {
    install();
    defer core.metrics.setProcessStatsSource(null);
    try std.testing.expect(core.metrics.snapshot().memory_bytes > 0);
}
