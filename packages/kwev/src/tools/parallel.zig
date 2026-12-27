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

//! Fan-out of independent CPU-bound tasks over the `std.Io` instance.
//!
//! Tasks are spawned with `Io.Group.async`: under `Io.Threaded` that spreads
//! them over the pool up to its `async_limit` and runs the rest inline on the
//! caller, which is exactly the old transient-pool behaviour (a single task
//! always ran inline).
const std = @import("std");
const metac = @import("kw-core").meta;

pub fn forEach(
    io: std.Io,
    comptime T: type,
    tasks: []T,
    comptime func: fn (*T) void,
) !void {
    if (tasks.len == 0) return;
    if (tasks.len == 1) return func(&tasks[0]);
    var group: std.Io.Group = .init;
    errdefer group.cancel(io);
    for (tasks) |*t| group.async(io, func, .{t});
    try group.await(io);
}

const TestTask = struct {
    in: usize,
    out: usize = 0,
};

fn testDouble(t: *TestTask) void {
    t.out = t.in * 2;
}

test "forEach runs every task inline and fanned out" {
    const io = std.testing.io;
    // Single task: inline path.
    var one = [_]TestTask{.{ .in = 21 }};
    try forEach(io, TestTask, &one, testDouble);
    try std.testing.expectEqual(@as(usize, 42), one[0].out);

    // Several tasks: group path.
    var many: [8]TestTask = undefined;
    for (&many, 0..) |*t, i| t.* = .{ .in = i };
    try forEach(io, TestTask, &many, testDouble);
    for (many, 0..) |t, i| try std.testing.expectEqual(i * 2, t.out);
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
