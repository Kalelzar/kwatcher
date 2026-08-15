// This file is part of the kwatcher project.
//
// Copyright (C) 2025-2026 Borislav Atanasov
//
// This program is free software: you can redistribute it and/or modify it
// under the terms of the GNU General Public License as published by the Free
// Software Foundation, version 3 of the License only.
//
// This program is distributed in the hope that it will be useful, but WITHOUT
// ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
// FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
// more details.
//
// You should have received a copy of the GNU General Public License along
// with this program. If not, see <https://www.gnu.org/licenses/>.

//! Shared task fan-out for the tools: one place that knows whether work runs
//! on a caller-owned pool (a daemon reusing one pool across jobs) or on a
//! transient full-width pool (the CLI's one-shot commands).

const std = @import("std");

/// Run `func(&tasks[i])` for every task. A provided pool is used as-is; with
/// `pool == null`, more than one task fans out on a transient pool sized to
/// the CPU count and a single task runs inline. Workers must not touch a
/// shared arena; they report failure through their task's `err`/result field.
/// `init_allocator` is only used to initialize a transient pool.
pub fn forEach(
    init_allocator: std.mem.Allocator,
    pool: ?*std.Thread.Pool,
    comptime T: type,
    tasks: []T,
    comptime func: fn (*T) void,
) !void {
    if (tasks.len == 0) return;
    if (pool) |p| {
        var wg = std.Thread.WaitGroup{};
        for (tasks) |*t| p.spawnWg(&wg, func, .{t});
        p.waitAndWork(&wg);
        return;
    }
    if (tasks.len == 1) return func(&tasks[0]);
    var transient: std.Thread.Pool = undefined;
    try transient.init(.{
        .allocator = init_allocator,
        .n_jobs = @min(tasks.len, std.Thread.getCpuCount() catch 1),
    });
    defer transient.deinit();
    var wg = std.Thread.WaitGroup{};
    for (tasks) |*t| transient.spawnWg(&wg, func, .{t});
    transient.waitAndWork(&wg);
}

const TestTask = struct {
    in: usize,
    out: usize = 0,
};

fn testDouble(t: *TestTask) void {
    t.out = t.in * 2;
}

test "forEach runs every task inline, on a transient pool, and on a provided pool" {
    // Single task: inline path.
    var one = [_]TestTask{.{ .in = 21 }};
    try forEach(std.testing.allocator, null, TestTask, &one, testDouble);
    try std.testing.expectEqual(@as(usize, 42), one[0].out);

    // Several tasks: transient pool path.
    var many: [8]TestTask = undefined;
    for (&many, 0..) |*t, i| t.* = .{ .in = i };
    try forEach(std.testing.allocator, null, TestTask, &many, testDouble);
    for (many, 0..) |t, i| try std.testing.expectEqual(i * 2, t.out);

    // Caller-owned pool path.
    var pool: std.Thread.Pool = undefined;
    try pool.init(.{ .allocator = std.testing.allocator, .n_jobs = 2 });
    defer pool.deinit();
    for (&many, 0..) |*t, i| t.* = .{ .in = i + 1 };
    try forEach(std.testing.allocator, &pool, TestTask, &many, testDouble);
    for (many, 0..) |t, i| try std.testing.expectEqual((i + 1) * 2, t.out);
}

comptime {
    std.testing.refAllDeclsRecursive(@This());
}
