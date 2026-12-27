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
    // Options
    const build_all = b.option(bool, "all", "Build all components. You can still disable individual components") orelse false;
    const build_static_library = b.option(bool, "lib", "Build a static library object") orelse build_all;
    const include_metrics = b.option(bool, "metrics", "Include metrics generation in code.") orelse false;
    const test_client = b.option(bool, "test-client", "KWSPEC test client: never fire by itself, announce dynamic jobs to a test harness (src/harness.zig).") orelse false;

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Dependencies:
    // 1st Party:
    const kw_core = kwDependency(b, "kw_core", "kw_core_vendored", "core", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-core");
    const klib = b.dependency("klib", .{ .target = target, .optimize = optimize }).module("klib");

    const kw_cron = cronModule(b, b.addModule("kw-cron", .{
        .root_source_file = b.path("src/cron.zig"),
        .target = target,
        .optimize = optimize,
    }), include_metrics, test_client, kw_core, klib);

    // Artifacts:
    const lib = b.addLibrary(.{
        .name = "kw-cron",
        .root_module = kw_cron,
        .linkage = .static,
        .use_llvm = true,
    });
    if (build_static_library) {
        b.installArtifact(lib);
    }

    // The unit tests run in both builds, whatever `-Dtest-client` says. The
    // app tests (`src/app_test.zig`) drive a whole `kwatcher` server of the
    // test-client build against a harness, so only they depend on the
    // runtime package, and only in that build.
    const test_step = b.step("test", "Run the unit tests (both builds) and the test-client app tests.");
    for ([_]bool{ false, true }) |mode| {
        const unit_module = if (mode == test_client) kw_cron else cronModule(b, b.createModule(.{
            .root_source_file = b.path("src/cron.zig"),
            .target = target,
            .optimize = optimize,
        }), include_metrics, mode, kw_core, klib);
        const unit_tests = b.addTest(.{
            .name = if (mode) "cron-test-client" else "cron",
            .root_module = unit_module,
            .use_llvm = true,
        });
        const run_unit = b.addRunArtifact(unit_tests);
        test_step.dependOn(&run_unit.step);
        lib.step.dependOn(&run_unit.step);
        // The app tests are this package's own: a package depending on cron
        // neither runs them nor needs the runtime for them.
        if (!mode or !b.isRoot()) continue;

        const kw_runtime = kwDependency(b, "kwatcher", "kwatcher_vendored", "runtime", .{ .metrics = include_metrics, .@"test-client" = true, .target = target, .optimize = optimize }).module("kwatcher");
        const app_tests = b.addTest(.{
            .name = "cron-app-test-client",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/app_test.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "kw-cron", .module = unit_module },
                    .{ .name = "kw-core", .module = kw_core },
                    .{ .name = "kwatcher", .module = kw_runtime },
                },
            }),
            .use_llvm = true,
        });
        test_step.dependOn(&b.addRunArtifact(app_tests).step);
    }

    const install_docs = b.addInstallDirectory(
        .{
            .source_dir = lib.getEmittedDocs(),
            .install_dir = .prefix,
            .install_subdir = "docs",
        },
    );

    const fmt = b.addFmt(.{
        .paths = b.pathList(&.{
            "src/",
            "build.zig",
            "build.zig.zon",
        }),
        .check = true,
    });

    // Steps:
    const check = b.step("check", "Build without generating artifacts.");
    check.dependOn(&lib.step);

    // - fmt
    const fmt_step = b.step("fmt", "Check formatting");
    fmt_step.dependOn(&fmt.step);
    check.dependOn(fmt_step);
    b.getInstallStep().dependOn(fmt_step);

    // - docs
    const docs_step = b.step("docs", "Generate docs");
    docs_step.dependOn(&install_docs.step);
    docs_step.dependOn(&lib.step);
}

/// Wires the cron module's options and imports. `test_client` selects the
/// timers (see `src/harness.zig`); nothing else differs between builds.
fn cronModule(
    b: *std.Build,
    module: *std.Build.Module,
    include_metrics: bool,
    test_client: bool,
    kw_core: *std.Build.Module,
    klib: *std.Build.Module,
) *std.Build.Module {
    const o = b.addOptions();
    o.addOption(bool, "enable_metrics", include_metrics);
    // Keep generated option modules distinct when packages share the same flag.
    o.addOption([]const u8, "metrics_package", "cron");
    o.addOption(bool, "test_client", test_client);
    module.addOptions("build_config", o);
    module.addImport("kw-core", kw_core);
    module.addImport("klib", klib);
    return module;
}

//FIXME: Move elsewhere
fn kwWorkspace(b: *std.Build) bool {
    b.root.access(b.graph.io, "../../.kw-workspace", .{}) catch return false;
    return true;
}

//FIXME: Move elsewhere
fn kwAccessible(b: *std.Build, comptime path: []const u8) bool {
    b.root.access(b.graph.io, path, .{}) catch return false;
    return true;
}

/// Resolve a kw dependency: prefer the sibling checkout (umbrella packages/
/// or another repo's flat vendor/ layout, gated on the ../../.kw-workspace
/// marker) so every consumer shares one module instance; fall back to this
/// package's own vendored submodule for standalone checkouts.
//FIXME: Move elsewhere, could be a kw-build package, could shove it in kw-core.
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
