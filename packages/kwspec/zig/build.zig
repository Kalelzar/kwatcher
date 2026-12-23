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

//! kw-core and kw-kwev for the host files, as one instance of each.
//!
//! pkgdfl gives a host file the module of a `zig` dependency with
//! `b.dependency(NAME, .{})`. kw-kwev asks for kw-core with its own
//! arguments (`metrics`, `target`, `optimize`), and zig makes another
//! instance for other arguments, so a package that named both would get
//! kw-core twice: "file exists in modules 'kw-core' and 'kw-core0'". Here
//! both are asked for with the arguments kw-kwev uses, so its kw-core is
//! ours. `docs/spike-findings.md` ("Friction") has the gap.
//!
//! `zig build test -Dsut=PATH`, here, builds the harness with `dfl` and runs
//! the specs against the SUT at PATH (`specs_test.zig`).

const std = @import("std");

pub fn build(b: *std.Build) void {
    const args = .{
        .metrics = false,
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    };
    const core = kwDependency(b, "kw_core", "kw_core_vendored", "core", args);
    const kwev = kwDependency(b, "kw_kwev", "kw_kwev_vendored", "kwev", args);
    b.modules.put(b.allocator, "kw-core", core.module("kw-core")) catch @panic("OOM");
    b.modules.put(b.allocator, "kw-kwev", kwev.module("kw-kwev")) catch @panic("OOM");

    const test_step = b.step("test", "Run the specs against the SUT (-Dsut)");
    const sut = b.option(std.Build.LazyPath, "sut", "kwspec-sut, built with -Dtest-client") orelse {
        test_step.dependOn(&b.addFail("give the SUT: -Dsut=PATH, kwspec-sut built with -Dtest-client (README.md)").step);
        return;
    };
    const specs_test = b.addRunArtifact(b.addExecutable(.{
        .name = "specs_test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("specs_test.zig"),
            .target = args.target,
            .optimize = args.optimize,
        }),
    }));
    specs_test.addFileArg2(b.findProgramLazy(.{ .names = &.{"dfl"} }), .{ .make_absolute = true });
    specs_test.addFileArg2(sut, .{ .make_absolute = true });
    specs_test.setCwd(b.path(".."));
    specs_test.has_side_effects = true;
    test_step.dependOn(&specs_test.step);
}

/// The sibling checkout in a kw workspace (the umbrella's `packages/`), else
/// this package's `vendor/` copy: the choice kw-kwev makes for its kw-core.
fn kwDependency(
    b: *std.Build,
    comptime sibling_dep: []const u8,
    comptime vendored_dep: []const u8,
    comptime dir_name: []const u8,
    args: anytype,
) *std.Build.Dependency {
    if (accessible(b, "../../../.kw-workspace") and accessible(b, "../../" ++ dir_name ++ "/build.zig.zon"))
        return b.dependency(sibling_dep, args);
    if (accessible(b, "../vendor/" ++ dir_name ++ "/build.zig.zon"))
        return b.dependency(vendored_dep, args);
    std.process.fatal(
        "kw dependency '{s}': neither ../{s} nor vendor/{s} is a valid checkout; run `git submodule update --init vendor/{s}`",
        .{ sibling_dep, dir_name, dir_name, dir_name },
    );
}

fn accessible(b: *std.Build, comptime path: []const u8) bool {
    b.root.access(b.graph.io, path, .{}) catch return false;
    return true;
}
