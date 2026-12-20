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
    const test_client = b.option(bool, "test-client", "Speak KWRC v4 records to a test harness on the fds instead of raw bytes (KWSPEC test client).") orelse false;

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Dependencies:
    // 1st Party:
    const kw_core = kwDependency(b, "kw_core", "kw_core_vendored", "core", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-core");
    const klib = b.dependency("klib", .{ .target = target, .optimize = optimize }).module("klib");

    // JSON-RPC 2.0 over messages: std-only, its own module so that another
    // message source (a WebSocket driver) can use it without this driver.
    // `kw-stream` re-exports it as `stream.jsonrpc`.
    const kw_jsonrpc = b.addModule("kw-jsonrpc", .{
        .root_source_file = b.path("src/jsonrpc.zig"),
        .target = target,
        .optimize = optimize,
    });

    const kw_stream = streamModule(b, b.addModule("kw-stream", .{
        .root_source_file = b.path("src/stream.zig"),
        .target = target,
        .optimize = optimize,
    }), include_metrics, test_client, kw_core, klib, kw_jsonrpc);

    // Artifacts:
    const lib = b.addLibrary(.{
        .name = "kw-stream",
        .root_module = kw_stream,
        .linkage = .static,
        .use_llvm = true,
    });
    if (build_static_library) {
        b.installArtifact(lib);
    }

    // Tests run in both transport modes, whatever `-Dtest-client` says: the
    // production build reads and writes raw bytes, the test-client build
    // KWRC v4 records. The app tests (`src/app_test.zig`) drive a whole
    // `kwatcher` server, so only they depend on the runtime package.
    const kw_runtime = kwDependency(b, "kwatcher", "kwatcher_vendored", "runtime", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kwatcher");
    const kw_kwev = kwDependency(b, "kw_kwev", "kw_kwev_vendored", "kwev", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-kwev");
    const test_step = b.step("test", "Run the unit and app tests (raw and test-client transports).");
    for ([_]bool{ false, true }) |mode| {
        const unit_module = if (mode == test_client) kw_stream else streamModule(b, b.createModule(.{
            .root_source_file = b.path("src/stream.zig"),
            .target = target,
            .optimize = optimize,
        }), include_metrics, mode, kw_core, klib, kw_jsonrpc);
        const unit_tests = b.addTest(.{
            .name = if (mode) "stream-test-client" else "stream",
            .root_module = unit_module,
            .use_llvm = true,
        });
        const app_tests = b.addTest(.{
            .name = if (mode) "stream-app-test-client" else "stream-app",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/app_test.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "kw-stream", .module = unit_module },
                    .{ .name = "kw-core", .module = kw_core },
                    .{ .name = "kw-kwev", .module = kw_kwev },
                    .{ .name = "kwatcher", .module = kw_runtime },
                },
            }),
            .use_llvm = true,
        });
        const run_unit = b.addRunArtifact(unit_tests);
        const run_app = b.addRunArtifact(app_tests);
        test_step.dependOn(&run_unit.step);
        test_step.dependOn(&run_app.step);
        if (mode == test_client) lib.step.dependOn(&run_unit.step);
    }
    // The JSON-RPC unit tests, with a test as the message source (the app
    // tests above drive it through the driver).
    const jsonrpc_tests = b.addTest(.{
        .name = "jsonrpc",
        .root_module = kw_jsonrpc,
        .use_llvm = true,
    });
    const run_jsonrpc = b.addRunArtifact(jsonrpc_tests);
    test_step.dependOn(&run_jsonrpc.step);
    lib.step.dependOn(&run_jsonrpc.step);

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

/// Wires the stream module's options and imports. `test_client` selects the
/// transport (see `src/transport.zig`); nothing else differs between modes.
fn streamModule(
    b: *std.Build,
    module: *std.Build.Module,
    include_metrics: bool,
    test_client: bool,
    kw_core: *std.Build.Module,
    klib: *std.Build.Module,
    kw_jsonrpc: *std.Build.Module,
) *std.Build.Module {
    const o = b.addOptions();
    o.addOption(bool, "enable_metrics", include_metrics);
    // Keep generated option modules distinct when packages share the same flag.
    o.addOption([]const u8, "metrics_package", "stream");
    o.addOption(bool, "test_client", test_client);
    module.addOptions("build_config", o);
    module.addImport("kw-core", kw_core);
    module.addImport("klib", klib);
    module.addImport("kw-jsonrpc", kw_jsonrpc);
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
