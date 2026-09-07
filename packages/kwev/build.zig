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

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const o = b.addOptions();
    o.addOption(bool, "enable_metrics", include_metrics);
    // Keep generated option modules distinct when packages share the same flag.
    o.addOption([]const u8, "metrics_package", "kwev");

    const kw_kwev = b.addModule("kw-kwev", .{
        .root_source_file = b.path("src/kwev.zig"),
        .target = target,
        .optimize = optimize,
    });

    kw_kwev.addOptions("build_config", o);

    // Dependencies:
    // 1st Party:
    const kw_core = kwDependency(b, "kw_core", "kw_core_vendored", "core", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-core");

    // 3rd Party:
    // Always ReleaseFast: vendored C, never debugged from here, and Debug
    // zstd is unusably slow. No legacy-format decoders (we only read what we
    // write) and no multi-threading (one-shot API only; drops pthreads).
    const zstd = b.dependency("zstd", .{
        .target = target,
        .optimize = std.builtin.OptimizeMode.ReleaseFast,
        .@"legacy-support" = @as(usize, 0),
        .@"multi-thread" = false,
    }).artifact("zstd");

    // Imports:
    // 1st Party:
    kw_kwev.addImport("kw-core", kw_core);

    // Links:
    kw_kwev.linkLibrary(zstd);

    // The kwev tool crunches multi-GB archives (CRC32 over everything,
    // millions of record parses); a Debug build of it pins a core for ages.
    // Zig optimizes per module, so when the requested mode is Debug the exe
    // gets its own ReleaseSafe instance of the module graph — the library
    // and its tests keep honest Debug.
    const tool_optimize: std.builtin.OptimizeMode = if (optimize == .Debug) .ReleaseSafe else optimize;
    const kw_core_tool = if (tool_optimize == optimize)
        kw_core
    else
        kwDependency(b, "kw_core", "kw_core_vendored", "core", .{ .metrics = include_metrics, .target = target, .optimize = tool_optimize }).module("kw-core");
    const kw_kwev_tool = if (tool_optimize == optimize) kw_kwev else blk: {
        const m = b.createModule(.{
            .root_source_file = b.path("src/kwev.zig"),
            .target = target,
            .optimize = tool_optimize,
            // ELF-only.
            .dwarf_format = if (target.result.ofmt == .elf) .@"64" else null,
            .link_libc = false,
            .omit_frame_pointer = false,
        });
        m.addOptions("build_config", o);
        m.addImport("kw-core", kw_core_tool);
        m.linkLibrary(zstd);
        break :blk m;
    };

    const kwev_exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = tool_optimize,
        // ELF-only.
        .dwarf_format = if (target.result.ofmt == .elf) .@"64" else null,
        .link_libc = false,
        .omit_frame_pointer = false,
    });
    kwev_exe_mod.addImport("kw-kwev", kw_kwev_tool);
    kwev_exe_mod.addImport("kw-core", kw_core_tool);

    const tests = b.addTest(.{
        .root_module = kw_kwev,
        .use_llvm = true,
    });

    // Artifacts:
    const lib = b.addLibrary(.{
        .name = "kw-kwev",
        .root_module = kw_kwev,
        .linkage = .static,
        .use_llvm = true,
    });
    if (build_static_library) {
        b.installArtifact(lib);
    }

    const kwev_exe = b.addExecutable(.{
        .name = "kwev",
        .root_module = kwev_exe_mod,
        // Always at least ReleaseSafe (see above) — LLVM for the optimizer.
        .use_llvm = true,
    });
    // Unconditional: consumers resolve the tool via
    // `dependency.artifact("kwev")`, which scans the install step.
    b.installArtifact(kwev_exe);

    const run_tests = b.addRunArtifact(tests);

    const install_docs = b.addInstallDirectory(
        .{
            .source_dir = lib.getEmittedDocs(),
            .install_dir = .prefix,
            .install_subdir = "docs",
        },
    );

    const fmt = b.addFmt(.{
        .paths = &.{
            "src/",
            "build.zig",
            "build.zig.zon",
        },
        .check = true,
    });

    // Steps:
    const check = b.step("check", "Build without generating artifacts.");
    check.dependOn(&lib.step);
    check.dependOn(&kwev_exe.step);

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
}

fn kwWorkspace(b: *std.Build) bool {
    b.build_root.handle.access("../../.kw-workspace", .{}) catch return false;
    return true;
}

fn kwAccessible(b: *std.Build, comptime path: []const u8) bool {
    b.build_root.handle.access(path, .{}) catch return false;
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
