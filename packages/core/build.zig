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
const zettel = @import("zettel");

pub fn build(b: *std.Build) !void {
    // Options
    const build_all = b.option(bool, "all", "Build all components. You can still disable individual components") orelse false;
    const build_static_library = b.option(bool, "lib", "Build a static library object") orelse build_all;
    const include_metrics = b.option(bool, "metrics", "Include metrics generation in code.") orelse false;

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const o = b.addOptions();
    o.addOption(bool, "enable_metrics", include_metrics);
    // Keep generated option modules distinct when packages share the same flag.
    o.addOption([]const u8, "metrics_package", "core");

    const kw_core = b.addModule("kw-core", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    kw_core.addOptions("build_config", o);

    const tests = b.addTest(.{
        .root_module = kw_core,
        .use_llvm = true,
    });

    // Artifacts:
    const lib = b.addLibrary(.{
        .name = "kw-core",
        .root_module = kw_core,
        .linkage = .static,
        .use_llvm = true,
    });
    if (build_static_library) {
        b.installArtifact(lib);
    }

    const run_tests = b.addRunArtifact(tests);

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

    const test_step = b.step("test", "Run the unit tests.");
    test_step.dependOn(&run_tests.step);
    lib.step.dependOn(&run_tests.step);

    // ThreadSanitizer over the std-only lock-free primitives. Not part of
    // `test`: TSan is glibc-flavored (no musl/alpine CI), and zig's bundled
    // libtsan fails against some native header sets — hence the pinned
    // -gnu target. Run locally: `zig build test-tsan`. TSan is a dynamic
    // detector: it only flags an unsynchronized pair it actually observes,
    // so treat a clean run as absence of evidence, not proof — the arm CI
    // stress runs remain the authority for weak-memory bugs.
    const tsan_target = b.resolveTargetQuery(.{ .os_tag = .linux, .abi = .gnu });
    const tsan_mod = b.createModule(.{
        .root_source_file = b.path("src/utils/queue.zig"),
        .target = tsan_target,
        .optimize = optimize,
        .sanitize_thread = true,
    });
    const tsan_tests = b.addTest(.{ .root_module = tsan_mod });
    const run_tsan_tests = b.addRunArtifact(tsan_tests);
    const tsan_step = b.step("test-tsan", "Run concurrency tests under ThreadSanitizer (glibc hosts).");
    tsan_step.dependOn(&run_tsan_tests.step);
    // PoolAllocator's lock-free free list. Needs `build_config`, so it gets
    // its own module rooted at src/ (its `../` imports must stay in-module).
    const tsan_pool_mod = b.createModule(.{
        .root_source_file = b.path("src/tsan_pool.zig"),
        .target = tsan_target,
        .optimize = optimize,
        .sanitize_thread = true,
    });
    tsan_pool_mod.addOptions("build_config", o);
    const tsan_pool_tests = b.addTest(.{ .root_module = tsan_pool_mod });
    tsan_step.dependOn(&b.addRunArtifact(tsan_pool_tests).step);

    // - fmt
    const fmt_step = b.step("fmt", "Check formatting");
    fmt_step.dependOn(&fmt.step);
    check.dependOn(fmt_step);
    b.getInstallStep().dependOn(fmt_step);

    // - docs
    const docs_step = b.step("docs", "Generate docs");
    docs_step.dependOn(&install_docs.step);
    docs_step.dependOn(&lib.step);

    // Dependencies:
    // 1st Party:
    const klib = b.dependency("klib", .{ .target = target, .optimize = optimize }).module("klib");

    // 3rd Party:
    const metrics = b.dependency("metrics", .{ .target = target, .optimize = optimize }).module("metrics");

    // Imports:
    // 3rd Party:
    kw_core.addImport("klib", klib);
    kw_core.addImport("metrics", metrics);

    // zettel schema codegen: schema/*.ztl -> the kw-core-schema module.
    // Nothing generated is checked in; dependents re-run zettel over the
    // same sources through the exported "schema-dir" named path.
    // Debug, deliberately: the schema compiler runs in ~50ms on these inputs,
    // while a ReleaseSafe build of it costs ~50s of LLVM at the head of the
    // build graph. Debug also skips LLVM entirely (self-hosted backend).
    const zettel_dep = kwDependency(b, "zettel_sibling", "zettel", "zettel", .{ .optimize = .debug });
    const kw_core_schema = zettel.schemaModule(b, zettel_dep, .{
        .source_dir = b.path("schema"),
        .root_module = "kwatcher:core",
        .check_step = check,
        .expose_as = "kw-core-schema",
        .target = target,
        .optimize = optimize,
    });
    kw_core.addImport("kw-core-schema", kw_core_schema);
    b.addNamedLazyPath("schema-dir", b.path("schema"));

    // ZPack layout locking (zettel's ZPACK.md §9): ztl-lock-all / ztl-lock
    // -Dschema=name:version / ztl-verify. The last is the pre-push gate —
    // it fails when a locked schema's wire layout drifts from zettel.lock
    // or a schema version is unlocked.
    zettel.addLockSteps(b, zettel_dep, .{
        .source_dir = b.path("schema"),
        .root_module = "kwatcher:core",
    });
}

// FIXME: This should be reused from somewhere
fn kwWorkspace(b: *std.Build) bool {
    b.root.access(b.graph.io, "../../.kw-workspace", .{}) catch return false;
    return true;
}

// FIXME: This should be reused from somewhere
fn kwAccessible(b: *std.Build, comptime path: []const u8) bool {
    b.root.access(b.graph.io, path, .{}) catch return false;
    return true;
}

/// Resolve a kw dependency: prefer the sibling checkout (umbrella packages/
/// or another repo's flat vendor/ layout, gated on the ../../.kw-workspace
/// marker) so every consumer shares one module instance; fall back to this
/// package's own vendored submodule for standalone checkouts.
// FIXME: This should be reused from somewhere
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
