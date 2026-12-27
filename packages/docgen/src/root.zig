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

const std = @import("std");
const builtin = @import("builtin");
const build_config = @import("build_config");

pub const generator = @import("docgen.zig");

pub fn juicyMain(allocator: std.mem.Allocator, io: std.Io, process_args: std.process.Args) !void {
    // `iterate()` is POSIX-only; the allocating form works on Windows too.
    var args = try process_args.iterateAllocator(allocator);
    defer args.deinit();
    _ = args.next();

    const out_dir = args.next() orelse return error.NoOutput;
    var roots: std.ArrayList([]const u8) = .empty;
    defer roots.deinit(allocator);
    while (args.next()) |arg| try roots.append(allocator, arg);

    try generator.generate(io, allocator, out_dir, roots.items);
}

pub fn main(init: std.process.Init) !void {
    // `init.gpa` leak-checks in Debug; `init.io` serves every file operation.
    juicyMain(init.gpa, init.io, init.minimal.args) catch |e| {
        std.log.err("Application error: {}", .{e});
        return e;
    };
}

comptime {
    std.testing.refAllDecls(@This());
}
