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
    // Passed on to kw-amqp and kw-cron, so the app and this package share
    // one instance of each in either build.
    const test_client = b.option(bool, "test-client", "Build kw-amqp and kw-cron with their KWSPEC test clients (their -Dtest-client).") orelse false;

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
    // `-Dtest-client` goes on to kw-amqp and kw-cron only when set, so a
    // production build asks for the same dependencies as before. Only a
    // dependency that declares the option builds its test client; zig would
    // ignore it on another (an older vendored pin), so that fails here
    // instead.
    const kw_amqp_dep = if (test_client)
        kwDependency(b, "kw_amqp", "kw_amqp_vendored", "amqp", .{ .metrics = include_metrics, .@"test-client" = true, .target = target, .optimize = optimize })
    else
        kwDependency(b, "kw_amqp", "kw_amqp_vendored", "amqp", .{ .metrics = include_metrics, .target = target, .optimize = optimize });
    if (test_client) requireOption(kw_amqp_dep, "kw-amqp", "test-client");
    const kw_amqp = kw_amqp_dep.module("kw-amqp");
    const kw_cron_dep = if (test_client)
        kwDependency(b, "kw_cron", "kw_cron_vendored", "cron", .{ .metrics = include_metrics, .@"test-client" = true, .target = target, .optimize = optimize })
    else
        kwDependency(b, "kw_cron", "kw_cron_vendored", "cron", .{ .metrics = include_metrics, .target = target, .optimize = optimize });
    if (test_client) requireOption(kw_cron_dep, "kw-cron", "test-client");
    const kw_cron = kw_cron_dep.module("kw-cron");
    const klib = b.dependency("klib", .{ .target = target, .optimize = optimize }).module("klib");

    // Imports:
    // 1st Party:
    kw_protocol.addImport("kw-core", kw_core);
    kw_protocol.addImport("kw-amqp", kw_amqp);
    kw_protocol.addImport("kw-cron", kw_cron);
    kw_protocol.addImport("klib", klib);

    // Zettel schema codegen: one generated module per protocol domain,
    // compiled against kw-core's schema sources as a foreign import
    // (--import kw-core-schema=DIR) so foreign names lower to
    // @import("kw-core-schema") and the whole tree shares kw-core's types
    // and one Context/ZettelError. Zettel has no Zig build API any more
    // (zettel docs/migration-notes.md): package.dfl makes this a DFL package,
    // and its project compiler (`dfl compiler`: dfl with Zettel's
    // extension) writes the modules through kw-core's zettel-compile tool,
    // verifying zettel.lock as it does. A package file
    // has no form for a foreign import: `dfl build` compiles kw-core's
    // schemas into this package's library, a second copy of kw-core's
    // types, so build.zig runs the project compiler itself.
    // README.md says how to get dfl.
    //
    // `lazy`: the dependencies package.dfl's step selects in this checkout,
    // by the same tests.
    const lazy: []const []const u8 = &.{
        if (siblingPackage(b, "zettel")) "sibling-zettel" else "zettel",
        if (siblingPackage(b, "core")) "sibling-core" else "kw-core",
    };
    const zettel_compile = zettelCompileTool(b, kw_core_dep.namedLazyPath("zettel-compile"));
    const schema_copy = b.addWriteFiles();
    // `dfl build` of a package that depends on this one reads every .dfl file
    // of this directory, .zig-cache included, but those of another package:
    // the package file keeps it from the copy, which would define each module
    // a second time.
    _ = schema_copy.add("package.dfl", ";;; Not a package: keeps dfl build from the copy of the schemas beside it.\n");
    const schema_dir = schema_copy.addCopyDirectory(b.path("schema"), "schema", .{});
    const core_schema_dir = kw_core_dep.namedLazyPath("schema-dir");
    const core_schema = kw_core_dep.module("kw-core-schema");
    const dfl_host = kw_core_dep.module("dfl_host");
    const lock_check = packageLockCheck(b, zettel_compile, lazy, b.path("."), "kw-protocol");
    for ([_][2][]const u8{
        .{ "kwatcher:protocol:client-registration", "kw-cr-schema" },
        .{ "kwatcher:protocol:secret", "kw-secret-schema" },
        .{ "kwatcher:protocol:advisory", "kw-advisory-schema" },
    }) |domain| {
        const gen = zettelCompile(b, zettel_compile, lazy, b.path("."), lock_check, domain[1]);
        gen.addArgs(&.{ "--cache=off", "--root", domain[0] });
        gen.addDirectoryArg(schema_dir);
        gen.addArg("--import");
        gen.addPrefixedDirectoryArg("kw-core-schema=", core_schema_dir);
        gen.addArg("--zettel:lockfile");
        gen.addFileArg(b.path("zettel.lock"));
        gen.addArg("-o");
        const module = b.createModule(.{
            .root_source_file = gen.addOutputFileArg(b.fmt("{s}.zig", .{domain[1]})),
            .target = target,
            .optimize = optimize,
        });
        module.addImport("kw-core-schema", core_schema);
        module.addImport("dfl_host", dfl_host);
        kw_protocol.addImport(domain[1], module);
    }

    // ZPack layout locking (zettel docs/zpack.md §9) over the whole package:
    // schema/all.dfl requires every domain, and the program holds kw-core's
    // schemas, so one zettel.lock covers both packages' versions. ztl-lock
    // locks new versions (`dfl lock` resolves no lazy dependency, so it has
    // no Zettel and writes pkgdfl.lock only); ztl-verify is the pre-push
    // gate, the strict check.
    const lock = zettelCompile(b, zettel_compile, lazy, b.path("."), lock_check, "kw-protocol ztl-lock");
    lock.has_side_effects = true;
    lock.addArgs(&.{ "--check", "--lock", "--cache=off", "--root", "kwatcher:protocol" });
    lock.addDirectoryArg(schema_dir);
    lock.addDirectoryArg(core_schema_dir);
    lock.addArg("--zettel:lockfile");
    lock.addFileArg(b.path("zettel.lock"));
    lock.addPassthruArgs();
    b.step("ztl-lock", "Lock new schema versions in zettel.lock (-- --zettel:relock NAME:V republishes one)").dependOn(&lock.step);

    const verify = zettelCompile(b, zettel_compile, lazy, b.path("."), lock_check, "kw-protocol ztl-verify");
    verify.addArgs(&.{ "--check", "--cache=off", "--root", "kwatcher:protocol" });
    verify.addDirectoryArg(schema_dir);
    verify.addDirectoryArg(core_schema_dir);
    verify.addArg("--zettel:lockfile");
    verify.addFileArg(b.path("zettel.lock"));
    verify.addArg("--zettel:check-locks");
    verify.expectExitCode(0);
    b.step("ztl-verify", "Check every schema version is locked in zettel.lock, with its layout and closure").dependOn(&verify.step);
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
    lazy: []const []const u8,
    package_dir: std.Build.LazyPath,
    lock_check: std.Build.LazyPath,
    name: []const u8,
) *std.Build.Step.Run {
    const run = b.addRunArtifact(tool);
    run.setName(b.fmt("zettel-compile {s}", .{name}));
    addZettelCompileArgs(b, run, lazy, package_dir);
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
    lazy: []const []const u8,
    package_dir: std.Build.LazyPath,
    name: []const u8,
) std.Build.LazyPath {
    const run = b.addRunArtifact(tool);
    run.setName(b.fmt("dfl compiler {s} (pkgdfl.lock)", .{name}));
    run.has_side_effects = true;
    run.addArg("--command");
    const command = run.addOutputFileArg("compiler-command");
    addZettelCompileArgs(b, run, lazy, package_dir);
    return command;
}

/// `lazy`: the package's lazy dependencies its step selects in this
/// checkout, which `dfl compiler` has to be told (the tool's `--lazy`).
fn addZettelCompileArgs(
    b: *std.Build,
    run: *std.Build.Step.Run,
    lazy: []const []const u8,
    package_dir: std.Build.LazyPath,
) void {
    for (lazy) |name| run.addArgs(&.{ "--lazy", name });
    run.addFileArg2(b.findProgramLazy(.{ .names = &.{"dfl"} }), .{ .make_absolute = true });
    run.addArg(b.graph.zig_exe);
    run.addDirectoryArg2(package_dir, .{ .make_absolute = true });
}

/// Whether `../NAME` is a DFL package, as package.dfl's step tests it. Zig
/// keeps what build.zig decides: the directory whose entries say it is an
/// input, so a sibling checked out or removed later is seen.
fn siblingPackage(b: *std.Build, comptime name: []const u8) bool {
    const io = b.graph.io;
    const there = if (b.root.access(io, "../" ++ name, .{})) |_| true else |_| false;
    b.dependOnDirectoryContents(b.path(if (there) "../" ++ name else ".."));
    b.root.access(io, "../" ++ name ++ "/package.dfl", .{}) catch return false;
    return true;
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
