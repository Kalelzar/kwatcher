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
const docgen = @import("kw_docgen").build_docgen;
const http_template = @import("kw_http_template").build_templates;
const sqlite_migrations = @import("kw_sqlite").build_migrations;

/// `b.dependency(name, ...)` that passes `-Dtest-client` on only when it is
/// set, so a production build asks for the same dependency as before the
/// option existed.
fn testClientDependency(
    b: *std.Build,
    comptime name: []const u8,
    include_metrics: bool,
    test_client: bool,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Dependency {
    return if (test_client)
        b.dependency(name, .{ .metrics = include_metrics, .@"test-client" = true, .target = target, .optimize = optimize })
    else
        b.dependency(name, .{ .metrics = include_metrics, .target = target, .optimize = optimize });
}

/// Build the example application's module graph for a given target/optimize. Called twice:
/// once at the user's requested target to produce the installed `kwatcher-example`, and —
/// for cross-builds — once at the build host to give the build-time docgen generators a
/// host-runnable copy of the app to introspect (see `build` below). Keeping all the import
/// wiring here means both copies stay byte-for-byte identical apart from their target.
fn wireApp(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    openapi_version: []const u8,
    ui: bool,
    include_metrics: bool,
    test_client: bool,
    build_opts_mod: *std.Build.Module,
) *std.Build.Module {
    const app = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        // DWARF64 is an ELF-only debug format; asking for it on COFF/Mach-O
        // targets is rejected by the compiler driver outright
        // ("-gdwarf64 only allowed with ELF platforms"), so let non-ELF
        // targets take the default.
        .dwarf_format = if (target.result.ofmt == .elf) .@"64" else null,
        // Derived from the graph rather than pinned off: kw-sqlite links the
        // vendored sqlite3 static lib, which needs libc.
        .link_libc = null,
        .omit_frame_pointer = false,
    });

    // Committed sqlite schema snapshot + embedded migrations ("kw-sqlite--snapshot" /
    // "kw-sqlite--migrations"). Wired here so the host docgen entrypoint copy gets the
    // identical imports.
    sqlite_migrations.wire(b, app, "migrations");

    // 1st Party:
    const kw_core = b.dependency("kw_core", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-core");
    const kw_http = b.dependency("kw_http", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-http");
    const kw_action = b.dependency("kw_action", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-action");
    const kw_signal = b.dependency("kw_signal", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-signal");
    const kw_sqlite = b.dependency("kw_sqlite", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-sqlite");
    // `-Dtest-client` reaches the packages whose drivers have a KWSPEC test
    // client, and those that depend on them; only a test-client build passes
    // it, so a production build asks for the same dependencies as before.
    const kwatcher = testClientDependency(b, "kwatcher", include_metrics, test_client, target, optimize).module("kwatcher");
    const kw_amqp = testClientDependency(b, "kw_amqp", include_metrics, test_client, target, optimize).module("kw-amqp");
    const kw_protocol = testClientDependency(b, "kw_protocol", include_metrics, test_client, target, optimize).module("kw-protocol");
    const kw_config = testClientDependency(b, "kw_config", include_metrics, test_client, target, optimize).module("kw-config");
    const kw_cron = testClientDependency(b, "kw_cron", include_metrics, test_client, target, optimize).module("kw-cron");
    const kw_auth_oidc = (if (test_client)
        b.dependency("kw_auth_oidc", .{ .metrics = include_metrics, .@"test-client" = true, .target = target, .optimize = optimize })
    else
        b.dependency("kw_auth_oidc", .{ .metrics = include_metrics, .target = target, .optimize = optimize })).module("kw-auth-oidc");
    const kw_http_client = (if (test_client)
        b.dependency("kw_http_client", .{ .metrics = include_metrics, .@"test-client" = true, .target = target, .optimize = optimize })
    else
        b.dependency("kw_http_client", .{ .metrics = include_metrics, .target = target, .optimize = optimize })).module("kw-http-client");

    // The `build_options` module (currently just the `ui` flag) — main.zig gates
    // all introspection wiring on it.
    app.addImport("build_options", build_opts_mod);

    // Runtime-facing introspection UI modules (separate from the build-time codegen backends
    // wired in `build`): the generic core and the HTTP backend, served over the app's HTTP
    // driver. UI builds only — UI-less builds leave these modules (and the whole zmpl
    // template machinery) out of the graph; main.zig's uses are gated on `build_options.ui`.
    if (ui) {
        const kw_docgen_dep = if (test_client)
            b.dependency("kw_docgen", .{ .metrics = include_metrics, .@"test-client" = true, .target = target, .optimize = optimize })
        else
            b.dependency("kw_docgen", .{ .metrics = include_metrics, .target = target, .optimize = optimize });
        const kw_docgen_http_dep = b.dependency("kw_docgen_http", .{
            .metrics = include_metrics,
            .target = target,
            .optimize = optimize,
            .openapi_version = openapi_version,
        });
        const kw_docgen_cron_dep = testClientDependency(b, "kw_docgen_cron", include_metrics, test_client, target, optimize);
        const kw_docgen_signal_dep = b.dependency("kw_docgen_signal", .{
            .metrics = include_metrics,
            .target = target,
            .optimize = optimize,
        });
        const kw_docgen_sqlite_dep = b.dependency("kw_docgen_sqlite", .{
            .metrics = include_metrics,
            .target = target,
            .optimize = optimize,
        });
        const kw_introspect = kw_docgen_dep.module("kw-introspect");
        const kw_introspect_http = kw_docgen_http_dep.module("kw-introspect--http");
        const kw_introspect_cron = kw_docgen_cron_dep.module("kw-introspect--cron");
        const kw_introspect_signal = kw_docgen_signal_dep.module("kw-introspect--signal");
        const kw_introspect_sqlite = kw_docgen_sqlite_dep.module("kw-introspect--sqlite");

        // The template machinery owns its own zmpl dependency; we hand it every contributing
        // template source (each with a prefix namespace) and it returns a module wired to a zmpl
        // instance whose manifest covers them all. The introspection backends ship their `.zmpl`
        // files inside their packages; `packageSource` resolves those dirs to absolute paths. One
        // shared module so every generator's `WithTemplates` lookups (core + http prefixes) resolve.
        const kw_http_template = http_template.wire(b, .{
            .metrics = include_metrics,
            .target = target,
            .optimize = optimize,
            .sources = &.{
                http_template.packageSource(kw_docgen_dep, "core", &.{"templates"}),
                http_template.packageSource(kw_docgen_http_dep, "http", &.{"templates"}),
                http_template.packageSource(kw_docgen_cron_dep, "cron", &.{"templates"}),
                http_template.packageSource(kw_docgen_signal_dep, "signal", &.{"templates"}),
                http_template.packageSource(kw_docgen_sqlite_dep, "sqlite", &.{"templates"}),
            },
        });

        // The introspection modules call `WithTemplates`, which resolves `zmpl` against their own
        // `kw-http-template` import — so override their package default with this wired instance
        // (whose manifest covers the core + http prefixes).
        kw_introspect.addImport("kw-http-template", kw_http_template);
        kw_introspect_http.addImport("kw-http-template", kw_http_template);
        kw_introspect_cron.addImport("kw-http-template", kw_http_template);
        kw_introspect_signal.addImport("kw-http-template", kw_http_template);
        kw_introspect_sqlite.addImport("kw-http-template", kw_http_template);

        app.addImport("kw-introspect", kw_introspect);
        app.addImport("kw-introspect--http", kw_introspect_http);
        app.addImport("kw-introspect--cron", kw_introspect_cron);
        app.addImport("kw-introspect--signal", kw_introspect_signal);
        app.addImport("kw-introspect--sqlite", kw_introspect_sqlite);
    }

    // Imports:
    app.addImport("kw-core", kw_core);
    app.addImport("kwatcher", kwatcher);
    app.addImport("kw-amqp", kw_amqp);
    app.addImport("kw-protocol", kw_protocol);
    app.addImport("kw-config", kw_config);
    app.addImport("kw-http", kw_http);
    app.addImport("kw-cron", kw_cron);
    app.addImport("kw-action", kw_action);
    app.addImport("kw-signal", kw_signal);
    app.addImport("kw-sqlite", kw_sqlite);
    app.addImport("kw-auth-oidc", kw_auth_oidc);
    app.addImport("kw-http-client", kw_http_client);

    return app;
}

/// A module of the KWSPEC spike's system under test (`examples/kwspec-sut`):
/// its app (`main.zig`) or its tests (`app_test.zig`).
fn kwspecSutModule(
    b: *std.Build,
    comptime root: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    include_metrics: bool,
    test_client: bool,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("examples/kwspec-sut/" ++ root),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("kw-core", b.dependency("kw_core", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-core"));
    module.addImport("kw-http", b.dependency("kw_http", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-http"));
    module.addImport("kwatcher", testClientDependency(b, "kwatcher", include_metrics, test_client, target, optimize).module("kwatcher"));
    module.addImport("kw-amqp", testClientDependency(b, "kw_amqp", include_metrics, test_client, target, optimize).module("kw-amqp"));
    module.addImport("kw-cron", testClientDependency(b, "kw_cron", include_metrics, test_client, target, optimize).module("kw-cron"));
    module.addImport("kw-http-client", testClientDependency(b, "kw_http_client", include_metrics, test_client, target, optimize).module("kw-http-client"));
    return module;
}

pub fn build(b: *std.Build) !void {
    const include_metrics = b.option(bool, "metrics", "Include metrics generation in code.") orelse false;
    const test_client = b.option(bool, "test-client", "Build the KWSPEC test clients: drivers talk to a test harness over KWRC v4 instead of the network, cron is fired by the harness, and the runtime serves its control channel (the packages' -Dtest-client: kw-http-client, kw-amqp, kw-cron, kwatcher).") orelse false;
    // Options
    const build_all = b.option(bool, "all", "Build all components. You can still disable individual components") orelse false;
    const build_example = b.option(bool, "example", "Build the example application") orelse build_all;
    const build_kwspec_sut = b.option(bool, "kwspec-sut", "Build the KWSPEC spike's system under test (examples/kwspec-sut)") orelse build_all;
    const build_kwev = b.option(bool, "kwev", "Build the kwev tooling ") orelse build_all;
    const openapi_version = b.option([]const u8, "openapi_version", "Target OpenAPI version for HTTP docgen") orelse "3.2.0";
    const asyncapi_version = b.option([]const u8, "asyncapi_version", "Target AsyncAPI version for AMQP docgen") orelse "3.0.0";

    const target_std = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Dev fast path: retarget the whole app at host-musl so Debug builds can
    // use the self-hosted backend end to end (same reasoning as gen_target
    // below — zig's bundled musl CRT is the only thing the self-hosted linker
    // can process, and libc is unavoidable via sqlite/rabbitmq). Static musl
    // binaries differ subtly at runtime (musl DNS resolver, no dlopen), so
    // this is a dev convenience — release/CI builds stay native glibc + LLVM.
    const dev_musl = b.option(bool, "musl", "Target the app at host-musl for fast self-hosted Debug builds (dev only)") orelse false;
    const target = if (dev_musl and b.graph.host.result.os.tag == .linux)
        b.resolveTargetQuery(.{ .abi = .musl })
    else
        target_std;

    // The private introspection UI (and with it the zmpl template machinery and
    // the non-sqlite docgen backends). Compiling it out roughly halves the
    // example's compile; sqlite docgen always stays — it generates migrations.
    const build_ui = b.option(bool, "ui", "Build the private introspection UI into the example") orelse true;
    // Which std.Io implementation the example's `main` hands to the framework.
    // `threaded` is the default `std.process.Init` instance; `evented` builds an
    // app-owned `std.Io.Evented` (io_uring + fibers on Linux) for comparison.
    const IoBackend = enum { threaded, evented };
    const io_backend = b.option(IoBackend, "io", "std.Io backend for the example: threaded (default) or evented") orelse .threaded;
    const app_opts = b.addOptions();
    app_opts.addOption(bool, "ui", build_ui);
    app_opts.addOption(IoBackend, "io", io_backend);
    const app_opts_mod = app_opts.createModule();

    // The installed application, built for the requested target.
    const kwatcher_example = wireApp(b, target, optimize, openapi_version, build_ui, include_metrics, test_client, app_opts_mod);

    // Artifacts:
    const example = b.addExecutable(.{
        .name = "kwatcher-example",
        .root_module = kwatcher_example,
        // Historically pinned to LLVM for ziglang/zig#24181 (u128 queue
        // atomics) — gone since the queue header went u64. Self-hosted now
        // works for Debug-at-musl (`-Dmusl`); everything else keeps LLVM
        // (glibc CRT .sframe blocks the self-hosted linker, and release
        // builds want LLVM's optimizer).
        .use_llvm = !(target.result.cpu.arch == .x86_64 and target.result.abi == .musl and optimize == .debug),
    });

    if (build_example) {
        b.installArtifact(example);
    }

    // Built and shaped (ReleaseSafe-when-Debug) by the kw-kwev package
    // itself; the umbrella only re-exposes the artifact.
    const kwev = b.dependency("kw_kwev", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).artifact("kwev");
    if (build_kwev) {
        b.installArtifact(kwev);
    }

    // The KWSPEC spike's system under test. Its app tests are of the
    // test-client build, whatever `-Dtest-client` says.
    const sut_use_llvm = !(target.result.cpu.arch == .x86_64 and target.result.abi == .musl and optimize == .debug);
    const kwspec_sut = b.addExecutable(.{
        .name = "kwspec-sut",
        .root_module = kwspecSutModule(b, "main.zig", target, optimize, include_metrics, test_client),
        .use_llvm = sut_use_llvm,
    });
    if (build_kwspec_sut) {
        b.installArtifact(kwspec_sut);
    }
    const kwspec_sut_test_module = kwspecSutModule(b, "app_test.zig", target, optimize, include_metrics, true);
    // Some of the tests spawn the app, and read its KWEV log.
    const kwspec_sut_spawned = b.addExecutable(.{
        .name = "kwspec-sut-test-client",
        .root_module = kwspecSutModule(b, "main.zig", target, optimize, include_metrics, true),
        .use_llvm = sut_use_llvm,
    });
    const kwspec_sut_options = b.addOptions();
    kwspec_sut_options.addOptionPath("exe", kwspec_sut_spawned.getEmittedBin());
    kwspec_sut_options.addOption(bool, "foreign", target.result.cpu.arch != b.graph.host.result.cpu.arch);
    kwspec_sut_test_module.addOptions("sut_options", kwspec_sut_options);
    // What kwspec's harness writes to the app, for a test against kw-amqp.
    kwspec_sut_test_module.addAnonymousImport("kwspec-records", .{
        .root_source_file = b.path("packages/kwspec/host/kwspec/records.zig"),
        .imports = &.{.{ .name = "kw-core", .module = b.dependency("kw_core", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-core") }},
    });
    kwspec_sut_test_module.addImport("kw-kwev", b.dependency("kw_kwev", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-kwev"));
    const kwspec_sut_tests = b.addTest(.{
        .name = "kwspec-sut-test",
        .root_module = kwspec_sut_test_module,
        .use_llvm = sut_use_llvm,
    });
    const kwspec_sut_test_step = b.step("kwspec-sut-test", "Run the app tests of examples/kwspec-sut (test-client build).");
    const run_kwspec_sut_tests = b.addRunArtifact(kwspec_sut_tests);
    // Tests for Windows are compiled anywhere and only run there.
    run_kwspec_sut_tests.skip_foreign_checks = target.result.os.tag == .windows;
    kwspec_sut_test_step.dependOn(&run_kwspec_sut_tests.step);

    const fmt = b.addFmt(.{
        .paths = b.pathList(&.{
            "src/",
            "examples/",
            "build.zig",
            "build.zig.zon",
        }),
        .check = true,
    });

    // Steps:
    const check = b.step("check", "Build without generating artifacts.");
    check.dependOn(&example.step);
    check.dependOn(&kwev.step);
    check.dependOn(&kwspec_sut.step);

    // - fmt
    const fmt_step = b.step("fmt", "Check formatting");
    fmt_step.dependOn(&fmt.step);
    check.dependOn(fmt_step);
    b.getInstallStep().dependOn(fmt_step);

    // Docgen generator graph. The generators (kw-modgen/kw-docgen) are build-time tools that
    // run on the build host and `@import` the application to introspect its drivers — so the
    // app they compile against must be built for a host-runnable target, as must the docgen
    // backends they link. The generators (and everything in their compilations, backends and
    // entrypoint included) target host-musl rather than the host's native
    // glibc: with zig's bundled musl the self-hosted linker never meets the
    // system CRT it can't process (.sframe, GCC-16 glibc), which is what lets
    // the generator exes drop LLVM entirely (see the docgen package's
    // build.zig). Static musl exes run on any linux build host, so this also
    // covers `-Dtarget`/`-Dcpu` cross-builds.
    // On Linux hosts, target host-musl rather than native glibc so the
    // self-hosted linker never meets the system CRT; on non-Linux hosts
    // (Windows/macOS), use the native host target directly.
    const gen_target = if (b.graph.host.result.os.tag == .linux)
        b.resolveTargetQuery(.{ .abi = .musl })
    else
        b.graph.host;

    // In debug whatever the application is built in: they run once, for a moment.
    const kw_docgen_http = b.dependency("kw_docgen_http", .{
        .metrics = include_metrics,
        .target = gen_target,
        .optimize = .debug,
        .openapi_version = openapi_version,
    }).module("kw-docgen--http");

    const kw_docgen_amqp = b.dependency("kw_docgen_amqp", .{
        .metrics = include_metrics,
        .target = gen_target,
        .optimize = .debug,
        .asyncapi_version = asyncapi_version,
    }).module("kw-docgen--amqp");

    const kw_docgen_cron = testClientDependency(b, "kw_docgen_cron", include_metrics, test_client, gen_target, .debug).module("kw-docgen--cron");

    const kw_docgen_signal = b.dependency("kw_docgen_signal", .{
        .metrics = include_metrics,
        .target = gen_target,
        .optimize = .debug,
    }).module("kw-docgen--signal");

    const kw_docgen_sqlite = b.dependency("kw_docgen_sqlite", .{
        .metrics = include_metrics,
        .target = gen_target,
        .optimize = .debug,
    }).module("kw-docgen--sqlite");

    const kw_docgen_http_client = b.dependency("kw_docgen_http_client", .{
        .target = gen_target,
        .optimize = .debug,
    }).module("kw-docgen--http_client");

    // Dedicated copy of the app graph for the generators to introspect, at the
    // generators' own musl target. Always explicit now: the installed app's
    // native modules can't be mixed into a musl compilation, so the old
    // "derive from the consumer" cheap path for native builds no longer
    // applies.
    const entrypoint: ?*std.Build.Module =
        wireApp(b, gen_target, .debug, openapi_version, build_ui, include_metrics, test_client, app_opts_mod);

    // Docgen: wired after the example's imports are in place so the helper can mirror
    // them onto the host-target entrypoint it derives internally. This also adds the
    // generated `kw-gen--docs` module to `kwatcher_example`.
    // Kinds without a backend entry are simply skipped by the generator, so
    // only the ones we actually document are listed — no placeholders.
    // UI-less builds keep just the sqlite backend (it generates the
    // migrations); the OpenAPI/AsyncAPI emitters never compile.
    const backends: []const docgen.Backend = if (build_ui) &.{
        .{ .kind = "http", .module = kw_docgen_http },
        .{ .kind = "cron", .module = kw_docgen_cron },
        .{ .kind = "amqp", .module = kw_docgen_amqp },
        .{ .kind = "sqlite", .module = kw_docgen_sqlite },
        .{ .kind = "signal", .module = kw_docgen_signal },
        .{ .kind = "http_client", .module = kw_docgen_http_client },
    } else &.{
        .{ .kind = "sqlite", .module = kw_docgen_sqlite },
    };

    const docs = docgen.wire(b, .{
        .metrics = include_metrics,
        .target = gen_target,
        .optimize = .debug,
        .consumer = kwatcher_example,
        .entrypoint = entrypoint,
        .backends = backends,
    });

    // Top-level `test` (the CI entry point): the example module's own test
    // block (refAllDecls over the whole framework surface) plus the docgen
    // orchestrator suite exposed by the wire result.
    const example_tests = b.addTest(.{
        .root_module = kwatcher_example,
        // Same self-hosted gate as the example exe: x86_64-only.
        .use_llvm = !(target.result.cpu.arch == .x86_64 and target.result.abi == .musl and optimize == .debug),
    });
    const run_example_tests = b.addRunArtifact(example_tests);
    // Tests for Windows are compiled anywhere and only run there.
    run_example_tests.skip_foreign_checks = target.result.os.tag == .windows;
    const test_step = b.step("test", "Run the test suites over the example app graph.");
    test_step.dependOn(&run_example_tests.step);
    test_step.dependOn(docs.docgen_tests);
    test_step.dependOn(kwspec_sut_test_step);

    // Promote the generated candidate sqlite migration to a committed one:
    // `zig build commit-migration -Dmigration-name=<name>`.
    const migration_name = b.option([]const u8, "migration-name", "Name for the migration committed by `zig build commit-migration`") orelse "migration";
    const commit_tool = b.dependency("kw_docgen_sqlite", .{
        .metrics = include_metrics,
        .target = gen_target,
        .optimize = optimize,
    }).artifact("kw-sqlite-commit");
    const run_commit = b.addRunArtifact(commit_tool);
    run_commit.has_side_effects = true;
    run_commit.addDirectoryArg(docs.docgen_path);
    run_commit.addArg(b.root.joinString(b.allocator, "migrations") catch @panic("OOM"));
    run_commit.addArg(migration_name);
    const commit_step = b.step("commit-migration", "Promote the candidate sqlite migration to a committed migration");
    commit_step.dependOn(&run_commit.step);
}
