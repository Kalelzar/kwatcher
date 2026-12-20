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
    const test_client = b.option(bool, "test-client", "Make every mount's clients KWSPEC test clients, which talk to a test harness in KWRC v4 records instead of to a broker (src/client/test_client.zig).") orelse false;

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Dependencies:
    // 1st Party:
    const deps: Deps = .{
        .core = kwDependency(b, "kw_core", "kw_core_vendored", "core", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-core"),
        .cache = kwDependency(b, "kw_cache", "kw_cache_vendored", "cache", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-cache"),
        .klib = b.dependency("klib", .{ .target = target, .optimize = optimize }).module("klib"),
        // 3rd Party:
        .zamqp = b.dependency("zamqp", .{ .target = target, .optimize = optimize }).module("zamqp"),
    };
    // kw-cache must build against this package's kw-core. With the
    // workspace marker it already does (its ../core is our vendor/core);
    // without it, it would bring its own vendored kw-core as a second
    // module instance (`file exists in modules 'build_config0' and
    // 'build_config2'`) at an older pin.
    deps.cache.addImport("kw-core", deps.core);

    const kw_amqp = amqpModule(b, b.addModule("kw-amqp", .{
        .root_source_file = b.path("src/amqp.zig"),
        .target = target,
        .optimize = optimize,
    }), include_metrics, test_client, deps);

    // Artifacts:
    const lib = b.addLibrary(.{
        .name = "kw-amqp",
        .root_module = kw_amqp,
        .linkage = .static,
        .use_llvm = true,
    });
    if (build_static_library) {
        b.installArtifact(lib);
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

    // The tests run in both builds, whatever `-Dtest-client` says: each must
    // compile, and each makes its mounts' clients with its own factory.
    const test_step = b.step("test", "Run the unit tests (real and test-client builds).");
    for ([_]bool{ false, true }) |mode| {
        const module = amqpModule(b, b.createModule(.{
            .root_source_file = b.path("src/amqp.zig"),
            .target = target,
            .optimize = optimize,
        }), include_metrics, mode, deps);
        const tests = b.addTest(.{
            .name = if (mode) "test-client" else "test",
            .root_module = module,
            .use_llvm = true,
        });
        const run_tests = b.addRunArtifact(tests);
        test_step.dependOn(&run_tests.step);
        lib.step.dependOn(&run_tests.step);
    }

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

const Deps = struct {
    core: *std.Build.Module,
    cache: *std.Build.Module,
    klib: *std.Build.Module,
    zamqp: *std.Build.Module,
};

/// Wires the module's options and imports. `test_client` selects the
/// clients every mount's pool makes (src/client/base_client.zig); nothing
/// else differs between the builds.
fn amqpModule(b: *std.Build, module: *std.Build.Module, include_metrics: bool, test_client: bool, deps: Deps) *std.Build.Module {
    const o = b.addOptions();
    o.addOption(bool, "enable_metrics", include_metrics);
    // Keep generated option modules distinct when packages share the same flag.
    o.addOption([]const u8, "metrics_package", "amqp");
    module.addOptions("build_config", o);
    // `-Dtest-client` in a module of its own, imported only by
    // src/client/base_client.zig.
    const t = b.addOptions();
    t.addOption(bool, "test_client", test_client);
    t.addOption([]const u8, "package", "amqp");
    module.addOptions("test_client_option", t);

    // Imports:
    // 1st Party:
    module.addImport("kw-core", deps.core);
    module.addImport("kw-cache", deps.cache);
    module.addImport("klib", deps.klib);

    // 3rd Party:
    module.addImport("zamqp", deps.zamqp);
    return module;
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
/// FIXME: This should really be extracted into some global helper (maybe a kw-build?)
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
