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
    o.addOption([]const u8, "metrics_package", "protocol");

    const kw_protocol = b.addModule("kw-protocol", .{
        .root_source_file = b.path("src/protocol.zig"),
        .target = target,
        .optimize = optimize,
    });

    kw_protocol.addOptions("build_config", o);

    const tests = b.addTest(.{
        .root_module = kw_protocol,
        .use_llvm = true,
    });

    // Artifacts:
    const lib = b.addLibrary(.{
        .name = "kw-protocol",
        .root_module = kw_protocol,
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
    const kw_core_dep = kwDependency(b, "kw_core", "kw_core_vendored", "core", .{ .metrics = include_metrics, .target = target, .optimize = optimize });
    const kw_core = kw_core_dep.module("kw-core");
    const kw_amqp = kwDependency(b, "kw_amqp", "kw_amqp_vendored", "amqp", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-amqp");
    const kw_cron = kwDependency(b, "kw_cron", "kw_cron_vendored", "cron", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-cron");
    const klib = b.dependency("klib", .{ .target = target, .optimize = optimize }).module("klib");

    // Imports:
    // 1st Party:
    kw_protocol.addImport("kw-core", kw_core);
    kw_protocol.addImport("kw-amqp", kw_amqp);
    kw_protocol.addImport("kw-cron", kw_cron);
    kw_protocol.addImport("klib", klib);

    // zettel schema codegen: one generated module per protocol domain,
    // compiled against kw-core's schema sources via --import so foreign
    // names lower to @import("kw-core-schema") and the whole tree shares
    // one Context/ZettelError.
    // Debug for build speed — must stay in lockstep with kw-core's zettel
    // dependency so the two instantiations dedup into one.
    const zettel_dep = kwDependency(b, "zettel_sibling", "zettel", "zettel", .{ .optimize = .debug });
    const core_schema = zettel.SchemaImport{
        .name = "kw-core-schema",
        .dir = kw_core_dep.namedLazyPath("schema-dir"),
        .module = kw_core_dep.module("kw-core-schema"),
    };
    for ([_][2][]const u8{
        .{ "kwatcher:protocol:client-registration", "kw-cr-schema" },
        .{ "kwatcher:protocol:secret", "kw-secret-schema" },
        .{ "kwatcher:protocol:advisory", "kw-advisory-schema" },
    }) |domain| {
        kw_protocol.addImport(domain[1], zettel.schemaModule(b, zettel_dep, .{
            .source_dir = b.path("schema"),
            .root_module = domain[0],
            .imports = &.{core_schema},
            .check_step = check,
            .target = target,
            .optimize = optimize,
        }));
    }

    // ZPack layout locking (zettel's ZPACK.md §9) over the whole package:
    // schema/all.ztl requires every domain, so one zettel.lock covers both.
    // kw-core's schemas are foreign here and stay kw-core's to lock.
    // ztl-verify is the pre-push gate.
    zettel.addLockSteps(b, zettel_dep, .{
        .source_dir = b.path("schema"),
        .root_module = "kwatcher:protocol",
        .imports = &.{core_schema},
    });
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
