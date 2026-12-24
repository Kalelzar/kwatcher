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
    const kw_core_dep = kwDependency(b, "kw_core", "kw_core_vendored", "core", .{ .metrics = include_metrics, .target = target, .optimize = optimize });
    const kw_core = kw_core_dep.module("kw-core");

    // 3rd Party:
    // Always ReleaseFast: vendored C, never debugged from here, and Debug
    // zstd is unusably slow. No legacy-format decoders (we only read what we
    // write) and no multi-threading (one-shot API only; drops pthreads).
    const zstd = b.dependency("zstd", .{
        .target = target,
        .optimize = std.lang.Optimize.fast,
        .@"legacy-support" = @as(usize, 0),
        .@"multi-thread" = false,
    }).artifact("zstd");

    // Imports:
    // 1st Party:
    kw_kwev.addImport("kw-core", kw_core);

    // Zettel schema codegen: schema/transfer.dfl -> the kw-kwev-schema module,
    // compiled by this DFL package's project compiler against kw-core's
    // schema sources as a foreign import, as kw-protocol's build.zig does (it
    // says why), so that the whole tree shares kw-core's Context.
    const zettel_compile = zettelCompileTool(b, kw_core_dep.namedLazyPath("zettel-compile"));
    const schema_dir = b.addWriteFiles().addCopyDirectory(b.path("schema"), "schema", .{});
    const core_schema_dir = kw_core_dep.namedLazyPath("schema-dir");
    const lock_check = packageLockCheck(b, zettel_compile, b.path("."), "kw-kwev");
    const gen = zettelCompile(b, zettel_compile, b.path("."), lock_check, "kw-kwev-schema");
    gen.addArgs(&.{ "--cache=off", "--root", "kwatcher:kwev:transfer" });
    gen.addDirectoryArg(schema_dir);
    gen.addArg("--import");
    gen.addPrefixedDirectoryArg("kw-core-schema=", core_schema_dir);
    gen.addArg("--zettel:lockfile");
    gen.addFileArg(b.path("zettel.lock"));
    gen.addArg("-o");
    const schema_source = gen.addOutputFileArg("kw-kwev-schema.zig");
    addSchema(b, kw_kwev, kw_core_dep, schema_source, target, optimize);

    // ztl-lock locks new schema versions, ztl-verify is the pre-push check.
    const lock = zettelCompile(b, zettel_compile, b.path("."), lock_check, "kw-kwev ztl-lock");
    lock.has_side_effects = true;
    lock.addArgs(&.{ "--check", "--lock", "--cache=off", "--root", "kwatcher:kwev:transfer" });
    lock.addDirectoryArg(schema_dir);
    lock.addDirectoryArg(core_schema_dir);
    lock.addArg("--zettel:lockfile");
    lock.addFileArg(b.path("zettel.lock"));
    lock.addPassthruArgs();
    b.step("ztl-lock", "Lock new schema versions in zettel.lock (-- --zettel:relock NAME:V republishes one)").dependOn(&lock.step);

    const verify = zettelCompile(b, zettel_compile, b.path("."), lock_check, "kw-kwev ztl-verify");
    verify.addArgs(&.{ "--check", "--cache=off", "--root", "kwatcher:kwev:transfer" });
    verify.addDirectoryArg(schema_dir);
    verify.addDirectoryArg(core_schema_dir);
    verify.addArg("--zettel:lockfile");
    verify.addFileArg(b.path("zettel.lock"));
    verify.addArg("--zettel:check-locks");
    verify.expectExitCode(0);
    b.step("ztl-verify", "Check every schema version is locked in zettel.lock, with its layout and closure").dependOn(&verify.step);

    // Links:
    kw_kwev.linkLibrary(zstd);

    // The kwev tool crunches multi-GB archives (CRC32 over everything,
    // millions of record parses); a Debug build of it pins a core for ages.
    // Zig optimizes per module, so when the requested mode is Debug the exe
    // gets its own ReleaseSafe instance of the module graph — the library
    // and its tests keep honest Debug.
    const tool_optimize: std.lang.Optimize = if (optimize == .debug) .safe else optimize;
    const kw_core_tool_dep = if (tool_optimize == optimize)
        kw_core_dep
    else
        kwDependency(b, "kw_core", "kw_core_vendored", "core", .{ .metrics = include_metrics, .target = target, .optimize = tool_optimize });
    const kw_core_tool = kw_core_tool_dep.module("kw-core");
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
        addSchema(b, m, kw_core_tool_dep, schema_source, target, tool_optimize);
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

/// The generated schema module, over the kw-core its importer uses.
fn addSchema(
    b: *std.Build,
    to: *std.Build.Module,
    kw_core_dep: *std.Build.Dependency,
    source: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) void {
    const m = b.createModule(.{ .root_source_file = source, .target = target, .optimize = optimize });
    m.addImport("kw-core-schema", kw_core_dep.module("kw-core-schema"));
    m.addImport("dfl_host", kw_core_dep.module("dfl_host"));
    to.addImport("kw-kwev-schema", m);
}

/// The tool that runs a DFL package's project compiler (kw-core's
/// tools/zettel_compile.zig).
fn zettelCompileTool(b: *std.Build, source: std.Build.LazyPath) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = "zettel-compile",
        .root_module = b.createModule(.{
            .root_source_file = source,
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
}

/// A run of the project compiler of the DFL package in `package_dir`, the
/// arguments to be added by the caller (as kw-core's build.zig does). dfl
/// is found when the build runs, in `zig build --search-prefix DIR`'s
/// DIR/bin, else on PATH (README.md); its file, the package file,
/// pkgdfl.lock and `lock_check` (which it runs after) are inputs of the
/// run.
fn zettelCompile(
    b: *std.Build,
    tool: *std.Build.Step.Compile,
    package_dir: std.Build.LazyPath,
    lock_check: std.Build.LazyPath,
    name: []const u8,
) *std.Build.Step.Run {
    const run = b.addRunArtifact(tool);
    run.setName(b.fmt("zettel-compile {s}", .{name}));
    addZettelCompileArgs(b, run, package_dir);
    run.addFileInput(package_dir.path(b, "package.dfl"));
    run.addFileInput(package_dir.path(b, "pkgdfl.lock"));
    run.addFileInput(lock_check);
    return run;
}

/// `dfl compiler` in `package_dir`, which fails when pkgdfl.lock disagrees
/// with the package files; gives the file of what it prints, the command of
/// the project compiler, whose path is keyed by Zettel's extension sources.
/// pkgdfl.lock doesn't pin those (Zettel is a lazy dependency) and no
/// zettelCompile run has them as inputs, so a cached one sees them change by
/// this file. The run has side effects: it runs on every build, as `dfl
/// compiler` by hand would.
fn packageLockCheck(
    b: *std.Build,
    tool: *std.Build.Step.Compile,
    package_dir: std.Build.LazyPath,
    name: []const u8,
) std.Build.LazyPath {
    const run = b.addRunArtifact(tool);
    run.setName(b.fmt("dfl compiler {s} (pkgdfl.lock)", .{name}));
    run.has_side_effects = true;
    run.addArg("--command");
    const command = run.addOutputFileArg("compiler-command");
    addZettelCompileArgs(b, run, package_dir);
    return command;
}

fn addZettelCompileArgs(
    b: *std.Build,
    run: *std.Build.Step.Run,
    package_dir: std.Build.LazyPath,
) void {
    run.addFileArg2(b.findProgramLazy(.{ .names = &.{"dfl"} }), .{ .make_absolute = true });
    run.addArg(b.graph.zig_exe);
    run.addDirectoryArg2(package_dir, .{ .make_absolute = true });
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
