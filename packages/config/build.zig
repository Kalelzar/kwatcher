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

pub fn build(b: *std.Build) !void {
    const include_metrics = b.option(bool, "metrics", "Include metrics generation in code.") orelse false;
    // Passed on to kw-protocol (and through it kw-amqp and kw-cron), so the
    // app and this package share one instance of each in either build.
    const test_client = b.option(bool, "test-client", "Build kw-protocol's kw-amqp and kw-cron with their KWSPEC test clients (kw-protocol's -Dtest-client).") orelse false;
    const build_all = b.option(bool, "all", "Build all components. You can still disable individual components") orelse false;
    const build_static_library = b.option(bool, "lib", "Build a static library object") orelse build_all;

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const kw_config = b.addModule("kw-config", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const kw_core = kwDependency(b, "kw_core", "kw_core_vendored", "core", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-core");
    kw_config.addImport("kw-core", kw_core);
    // `-Dtest-client` goes on to kw-protocol only when set, so a production
    // build asks for the same dependency as before. Only a kw-protocol that
    // declares the option passes it on (to kw-amqp and kw-cron); zig would
    // ignore it on another (an older vendored pin), so that fails here
    // instead.
    const kw_protocol_dep = if (test_client)
        kwDependency(b, "kw_protocol", "kw_protocol_vendored", "protocol", .{ .metrics = include_metrics, .@"test-client" = true, .target = target, .optimize = optimize })
    else
        kwDependency(b, "kw_protocol", "kw_protocol_vendored", "protocol", .{ .metrics = include_metrics, .target = target, .optimize = optimize });
    if (test_client) requireOption(kw_protocol_dep, "kw-protocol", "test-client");
    const kw_protocol = kw_protocol_dep.module("kw-protocol");
    kw_config.addImport("kw-protocol", kw_protocol);

    const tests = b.addTest(.{
        .root_module = kw_config,
        .use_llvm = true,
    });

    const lib = b.addLibrary(.{
        .name = "kw-config",
        .root_module = kw_config,
        .linkage = .static,
        .use_llvm = true,
    });
    if (build_static_library) {
        b.installArtifact(lib);
    }

    const run_tests = b.addRunArtifact(tests);

    const fmt = b.addFmt(.{
        .paths = b.pathList(&.{
            "src/",
            "build.zig",
            "build.zig.zon",
        }),
        .check = true,
    });

    const check = b.step("check", "Build without generating artifacts.");
    check.dependOn(&lib.step);

    const test_step = b.step("test", "Run the unit tests.");
    test_step.dependOn(&run_tests.step);
    lib.step.dependOn(&run_tests.step);

    const fmt_step = b.step("fmt", "Check formatting");
    fmt_step.dependOn(&fmt.step);
    check.dependOn(fmt_step);
    b.getInstallStep().dependOn(fmt_step);
}

fn kwWorkspace(b: *std.Build) bool {
    b.root.access(b.graph.io, "../../.kw-workspace", .{}) catch return false;
    return true;
}

fn kwAccessible(b: *std.Build, comptime path: []const u8) bool {
    b.root.access(b.graph.io, path, .{}) catch return false;
    return true;
}

/// Resolve a kw dependency: prefer the sibling checkout (umbrella packages/
/// or another repo's flat vendor/ layout, gated on the ../../.kw-workspace
/// marker) so every consumer shares one module instance; fall back to this
/// package's own vendored submodule for standalone checkouts.
fn kwDependency(
    b: *std.Build,
    comptime sibling_dep: []const u8,
    comptime vendored_dep: []const u8,
    comptime dir_name: []const u8,
    args: anytype,
) *std.Build.Dependency {
    if (kwWorkspace(b) and kwAccessible(b, "../" ++ dir_name ++ "/build.zig.zon"))
        return b.dependency(sibling_dep, args);
    if (kwAccessible(b, "vendor/" ++ dir_name ++ "/build.zig.zon"))
        return b.dependency(vendored_dep, args);
    std.process.fatal(
        "kw dependency '{s}': neither ../{s} nor vendor/{s} is a valid checkout;" ++
            " run `git submodule update --init --recursive`",
        .{ sibling_dep, dir_name, dir_name },
    );
}

/// Fails the build when `dep` (the dependency `what`) doesn't declare the
/// option `name` it was given: zig would build it without the option.
fn requireOption(dep: *std.Build.Dependency, comptime what: []const u8, comptime name: []const u8) void {
    if (dep.builder.available_options_map.contains(name)) return;
    std.process.fatal(
        "-D" ++ name ++ ": the " ++ what ++ " this build resolves ({f}) has no such option;" ++
            " build in the kwatcher workspace, whose packages/ checkouts have it",
        .{dep.builder.root},
    );
}
