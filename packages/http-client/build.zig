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
    const test_client = b.option(bool, "test-client", "Send every request to a KWSPEC test harness as KWRC v4 records instead of over HTTP (src/test_transport.zig).") orelse false;

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Dependencies:
    // 1st Party:
    const deps: Deps = .{
        .core = kwDependency(b, "kw_core", "kw_core_vendored", "core", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-core"),
        .cache = kwDependency(b, "kw_cache", "kw_cache_vendored", "cache", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-cache"),
        .http_core = kwDependency(b, "kw_http_core", "kw_http_core_vendored", "http-core", .{ .target = target, .optimize = optimize }).module("kw-http-core"),
        .klib = b.dependency("klib", .{ .target = target, .optimize = optimize }).module("klib"),
    };
    const sources = try sourceFiles(b);

    const kw_http_client = clientModule(b, b.addModule("kw-http-client", .{
        .root_source_file = b.path("src/driver.zig"),
        .target = target,
        .optimize = optimize,
    }), include_metrics, test_client, sources, false, deps);

    // Artifacts:
    const lib = b.addLibrary(.{
        .name = "kw-http-client",
        .root_module = kw_http_client,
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
    // compile, and the comptime check that they differ only in the transport
    // they construct (src/default.zig) runs in each, its source scans
    // included (`check_sources`; see `clientModule`).
    const test_step = b.step("test", "Run the unit tests (real and test-client transports).");
    for ([_]bool{ false, true }) |mode| {
        const module = clientModule(b, b.createModule(.{
            .root_source_file = b.path("src/driver.zig"),
            .target = target,
            .optimize = optimize,
        }), include_metrics, mode, sources, true, deps);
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
    http_core: *std.Build.Module,
    klib: *std.Build.Module,
};

/// Wires the module's options and imports. `test_client` selects the base
/// transport (src/base_transport.zig); nothing else differs between the
/// builds. `check_sources` runs src/default.zig's comptime scans of the
/// package's sources: seconds of comptime per compile, so this package's
/// own tests (both builds) run them, and the module consumers get, which
/// compiles the same sources, doesn't.
fn clientModule(
    b: *std.Build,
    module: *std.Build.Module,
    include_metrics: bool,
    test_client: bool,
    sources: []const []const u8,
    check_sources: bool,
    deps: Deps,
) *std.Build.Module {
    const o = b.addOptions();
    o.addOption(bool, "enable_metrics", include_metrics);
    // Keep generated option modules distinct when packages share the same flag.
    o.addOption([]const u8, "metrics_package", "http-client");
    // For the checks that only src/base_transport.zig reads `-Dtest-client`
    // and names a transport.
    o.addOption([]const []const u8, "sources", sources);
    o.addOption(bool, "check_sources", check_sources);
    module.addOptions("build_config", o);
    // `-Dtest-client` in a module of its own, imported only by
    // src/base_transport.zig (src/default.zig checks that no other file
    // names it).
    const t = b.addOptions();
    t.addOption(bool, "test_client", test_client);
    t.addOption([]const u8, "package", "http-client");
    module.addOptions("test_client_option", t);

    // Imports:
    // 1st Party:
    module.addImport("kw-core", deps.core);
    module.addImport("kw-cache", deps.cache);
    module.addImport("kw-http-core", deps.http_core);
    module.addImport("klib", deps.klib);
    return module;
}

/// The package's Zig sources: paths under `src/`, `/`-separated, sorted.
/// Adding, removing or renaming one reruns the configure phase.
fn sourceFiles(b: *std.Build) ![]const []const u8 {
    const io = b.graph.io;
    b.dependOnDirectoryContents(b.path("src"));
    var dir = try b.root.openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(b.allocator);
    defer walker.deinit();
    var files: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        const path = try b.allocator.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
        if (entry.kind == .directory) b.dependOnDirectoryContents(b.path(b.fmt("src/{s}", .{path})));
        if (entry.kind != .file or !std.mem.endsWith(u8, path, ".zig")) continue;
        try files.append(b.allocator, path);
    }
    std.mem.sort([]const u8, files.items, {}, struct {
        fn lessThan(_: void, l: []const u8, r: []const u8) bool {
            return std.mem.lessThan(u8, l, r);
        }
    }.lessThan);
    return files.items;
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
