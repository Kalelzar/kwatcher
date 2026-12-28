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
    // Passed on to kw-http-client, so an app and this package share one
    // instance of it in either build.
    const test_client = b.option(bool, "test-client", "Build kw-http-client's KWSPEC test client (kw-http-client's -Dtest-client).") orelse false;
    // Options
    const build_all = b.option(bool, "all", "Build all components. You can still disable individual components") orelse false;
    const build_static_library = b.option(bool, "lib", "Build a static library object") orelse build_all;

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const kw_auth_oidc = b.addModule("kw-auth-oidc", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const tests = b.addTest(.{
        .root_module = kw_auth_oidc,
        .use_llvm = true,
    });

    // Artifacts:
    const lib = b.addLibrary(.{
        .name = "kw-auth-oidc",
        .root_module = kw_auth_oidc,
        .linkage = .static,
        .use_llvm = true,
    });

    if (build_static_library) {
        b.installArtifact(lib);
    }

    const run_tests = b.addRunArtifact(tests);
    // Tests for Windows are compiled anywhere and only run there.
    run_tests.skip_foreign_checks = target.result.os.tag == .windows;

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
    const kw_core = b.dependency("kw_core", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-core");
    const kw_http = b.dependency("kw_http", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-http");
    // Only a test-client build passes the option on: a production build asks
    // for the same kw-http-client as before it existed (and as the app does).
    const kw_http_client = (if (test_client)
        b.dependency("kw_http_client", .{ .metrics = include_metrics, .@"test-client" = true, .target = target, .optimize = optimize })
    else
        b.dependency("kw_http_client", .{ .metrics = include_metrics, .target = target, .optimize = optimize })).module("kw-http-client");
    const klib = b.dependency("klib", .{ .target = target, .optimize = optimize }).module("klib");

    // Imports:
    // 1st Party:
    kw_auth_oidc.addImport("kw-core", kw_core);
    kw_auth_oidc.addImport("kw-http", kw_http);
    kw_auth_oidc.addImport("kw-http-client", kw_http_client);
    kw_auth_oidc.addImport("klib", klib);
}
