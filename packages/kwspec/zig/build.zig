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

//! `zig build test -Dsut=PATH`, here, builds the harness with `dfl` and runs
//! the specs against the SUT at PATH (`specs_test.zig`), then the fixtures of
//! the compiler extension (`ext_test.zig`).

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const test_step = b.step("test", "Run the specs against the SUT (-Dsut)");
    const sut = b.option(std.Build.LazyPath, "sut", "kwspec-sut, built with -Dtest-client") orelse {
        test_step.dependOn(&b.addFail("give the SUT: -Dsut=PATH, kwspec-sut built with -Dtest-client (README.md)").step);
        return;
    };
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("specs_test.zig"),
        .target = target,
        .optimize = optimize,
    }) })).step);

    // One after the other: both run `dfl` on the package.
    var before: ?*std.Build.Step = null;
    for ([_][]const u8{ "specs_test", "ext_test" }) |name| {
        const run = b.addRunArtifact(b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
            }),
        }));
        run.addFileArg2(b.findProgramLazy(.{ .names = &.{"dfl"} }), .{ .make_absolute = true });
        run.addFileArg2(sut, .{ .make_absolute = true });
        run.setCwd(b.path(".."));
        run.has_side_effects = true;
        if (before) |step| run.step.dependOn(step);
        before = &run.step;
        test_step.dependOn(&run.step);
    }
}
