# Root Application Wiring & Shared Driver Pipeline (Layer 0)

Covers root `build.zig`, `src/main.zig`, `src/schema.ztl`, `migrations/`, and the comptime pipeline shared across all drivers.

---

## 1. Build Graph Pattern (`build.zig`)

1. **Shared `wireApp` helper**: Build the app module once for `target` (installed binary) and once for `gen_target` (`x86_64/host-musl` on Linux so build-time docgen executables avoid system glibc `.sframe` and run without LLVM).
2. **Consistent `.metrics` option**: Pass `.metrics = include_metrics` to every `kw-*` dependency that declares it (`kw_docgen_http_client`, `kw_docindex`, `kw_http_core`, `kw_orm_sqlite`, and `zettel` do not declare a `metrics` option).
3. **SQLite migrations**: Call `@import("kw_sqlite").build_migrations.wire(b, app, "migrations")` on both app copies to expose `"kw-sqlite--snapshot"` and `"kw-sqlite--migrations"` (see [sqlite.md](../packages/sqlite.md)). For Postgres the same with `kw_postgres` ([postgres.md](../packages/postgres.md)).
4. **Templates (`kw-http-template`)**: When `ui` is enabled, call `@import("kw_http_template").build_templates.wire(b, .{ ... })` with `packageSource(dep, prefix, &.{"templates"})` for `core` (`docgen`), `http`, `cron`, `signal`, `sqlite`, then override `"kw-http-template"` on each `kw-introspect*` module (see [kw-http-template.md](../packages/kw-http-template.md)).
5. **Docgen (`kw-docgen`)**: Call `@import("kw_docgen").build_docgen.wire(b, .{ .consumer = app, .entrypoint = entrypoint, .backends = backends, ... })` after all imports are attached. This adds `"kw-gen--docs"` to `app`, installs JSON/SQL/ZON docs to `zig-out/docs`, and returns `docs.docgen_step`, `docs.docgen_path`, and `docs.docgen_tests` (see [docgen.md](../packages/docgen.md)).
6. **Commit migrations step**: Expose `zig build commit-migration -Dmigration-name=<name>` via `kw_docgen_sqlite`'s `"kw-sqlite-commit"` artifact taking `(docs.docgen_path, "migrations", name)` (see [docgen-sqlite.md](../packages/docgen-sqlite.md)).

---

## 2. Application Entrypoint Pattern (`src/main.zig`)

- **`main(init: std.process.Init)`** passes `init.gpa`, `init.io`, `init.environ_map` to `juicyMain`.
- **Allocators**: Create `core.mem.PersistentAllocator.init(io, backing)`, derive `root` (`"kwatcher"`) and `di` suballocators, and register `&allocator_context` (`struct { persistent: *core.mem.PersistentAllocator }`) as `.static(.all, &allocator_context)`.
- **Signals**: Call `signal.blockRouted(signal_routes)` **before** any threads spawn (see [signal.md](../packages/signal.md)).
- **Config**: Load with `core.config.findConfigFile(Config, arena, io, environ, name)` and optionally expand `${ENV}` placeholders via `kw_config.env.expand(...)`.
- **Drivers**: Build each driver with `<pkg>.Driver.new(.key)...build()`, combine in:
  ```zig
  pub const drivers = struct {
      pub const drivers = core.DriverRegistry.new()
          .client(client_info)
          .lifecycle(...)
          .registerHandler(...);
  };
  const Scheduler = drivers.drivers.SchedulerMap();
  ```
  `pub const drivers.drivers` and `pub const client_info` are the entry symbols expected by `kw-docgen` via `@import("entrypoint")`.
- **DI & Server**: Chain `.static(...)` / `.with(...)` on `core.deps.DependencyContainer(Config).new(io, drivers.drivers, allocator)`, then `kwatcher.server.Server(@TypeOf(deps), drivers.drivers).init(io, environ, root, deps, workers)` and `try server.start()`.

---

## 3. Shared Driver Pipeline

Every kwatcher driver follows the same five-step comptime pattern:
1. Declare route handlers (`pub fn`) or route specs (`pub const`, e.g. `http-client`, SQLite tables) inside a container struct.
2. Parse with `<driver>.From(Container[, Context])`.
3. Compose slices (`++` or `core.meta.flatten`) and apply route-list middleware (e.g. `http.middleware.cors`, `auth_oidc.WithAuth`, `kw_http_template.WithTemplates`, `kwatcher.middleware.enable_if`). For HTTP or Action, apply `kwatcher.middleware.latency(routes)` to the routes you want to time before passing them to `.routes(...)`.
4. Build the driver with `<driver>.Driver.new(.key)[.config("path")].listen(bool).jobs(N).routes(...)[.error_handler(...)].build()`.
5. Register with `core.DriverRegistry.registerHandler(...)` and wire DI with `<driver>.defaultFor(...)` or `kwatcher.default.config(...)`.

To scaffold a brand-new driver, see [template.md](../packages/template.md).

## 4. Metrics Wiring (`src/main.zig`)

- Build with `-Dmetrics=true`. Route instrumentation is selected during route composition; see [core.md](../packages/core.md#typed-metrics) for custom route metrics.
- The example owns a `kwatcher.default.Static(Config, client_info)` and registers it with `kwatcher.default.bindDefault(...)`. Before `server.start()`, it calls `server.bindAllocatorMetrics(...)` with the persistent owner named `root` and the default context's request pool named `requests`.
- Use `server.snapshotMetrics(scratch)` for non-destructive collection. The server supplies `client_name`, `client_id`, and `host` for every series. The example uses client registration for the live ID, and does not install a Prometheus endpoint. See [runtime.md](../packages/runtime.md#metrics-capture) for ownership and cleanup rules.

## 5. The KWSPEC System Under Test (`examples/kwspec-sut/`)

A second, minimal app (http, http-client, amqp, cron; no docgen or UI): `zig build install -Dkwspec-sut [-Dtest-client]` installs `kwspec-sut`; the step `kwspec-sut-test` (part of `test`) runs its app tests against the test-client build whatever `-Dtest-client` says. Its `README.md` has the behaviour and the harness's side.

- **Sync `invoke` needs `client.engine.RequestArena` in the caller's scope**: `client.defaultFor` registers it for the client's own mount only, so an `invoke` from another mount logs an error and falls back to the scoped allocator. The app registers it on `.all`.
- **`client.defaultFor` keeps one `Static` per process** and doesn't reset it at teardown: a process that serves an app more than once (tests) needs its own `client.default.Static(...)`, as `serve` has.
