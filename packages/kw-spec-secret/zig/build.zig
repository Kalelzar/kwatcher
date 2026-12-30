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

//! `zig build test`, here, builds the harness of ../test/live-specs with `dfl`
//! and runs it where there is no secret store (`live_test.zig`).

const std = @import("std");

pub fn build(b: *std.Build) void {
    const run = b.addRunArtifact(b.addExecutable(.{
        .name = "live_test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("live_test.zig"),
            .target = b.standardTargetOptions(.{}),
            .optimize = b.standardOptimizeOption(.{}),
        }),
    }));
    run.addFileArg2(b.findProgramLazy(.{ .names = &.{"dfl"} }), .{ .make_absolute = true });
    run.setCwd(b.path(".."));
    run.has_side_effects = true;
    b.step("test", "Run the harness of test/live-specs without a secret store").dependOn(&run.step);
}
