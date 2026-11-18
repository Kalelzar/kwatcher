---
name: kwatcher-codemap
description: >-
  Comprehensive codemap and development guide for the kwatcher Zig 0.17 application framework
  and its 30 subpackages under packages/. Use this skill whenever developing with kwatcher,
  adding or modifying routes, drivers, protocols, secrets/configs, SQLite tables/migrations,
  OIDC auth, docgen/introspection UI, kwev recordings, or zettel schemas, so you can locate
  the exact subpackage, module import, and API without crawling the repository.
---

# Kwatcher Framework Codemap & Development Guide

Kwatcher is a **compile-time Zig 0.17 application framework**. There is no runtime reflection or dynamic route registration:
1. **Route containers** are plain Zig structs whose `pub fn` or `pub const` names encode driver-specific syntax (e.g. `@"GET /users/{id} @getUser"`, `@"publish:hb amq.direct/hb"`, `@"tick */5 * * * * *"`).
2. **`driver.From(Container, ...)`** parses containers at comptime into typed route structs.
3. **`driver.Driver.new(.key)...routes(...).build()`** builds a driver factory; **`core.DriverRegistry`** combines them and reserves non-overlapping event ID blocks (`EventList`, `EventValues`, `SchedulerMap()`).
4. **`core.deps.DependencyContainer(Config)`** wires `.static` and `.scoped` dependencies per driver key (or `.all`) and verifies at comptime that every route's parameter types are satisfied.
5. **`kwatcher.server.Server`** runs the shared lock-free MPMC event queue, consumer worker threads, driver `watch` listeners, lifecycle (`START` / `END`), and `kwev` event recording.

## Zig 0.17 Conventions Used Everywhere

- **Entrypoint**: `pub fn main(init: std.process.Init) !void` passes `init.gpa`, `init.io`, `init.environ_map` (no global env/cwd/timestamp).
- **`std.Io` & Environ via DI**: `Server` registers `core.IoCtx` (`std.Io`) and `core.EnvCtx` (`*const std.process.Environ.Map`) on `.all`. Handlers inject `io: std.Io` directly or `try inj.require(std.Io)`.
- **Clocks & Sync**: Use `std.Io.Clock.real` (wall), `.awake` (cron/timeouts), `.boot` (cache TTLs); `std.Io.Mutex` / `core.sync.{FutexSemaphore, RecursiveMutex}` (no `std.Thread.Mutex`).
- **Cancellation**: Blocking ops return `error.Canceled`. Returning `null` from an optional route result (`!?T`) also surfaces as `error.Canceled` for unified cancellation/recording.
- **Comptime reflection**: Use `core.meta` (`fields`, `params`, `enumFields`, `mergeStructs`, `flatten`) instead of raw `@typeInfo` wrappers.
- **Metrics build option**: Pass `.metrics = include_metrics` consistently to every `kw-*` `b.dependency(...)` call or Zig will instantiate duplicate `kw-core` modules.

## Task -> Package Quick Lookup

| What you want to do | Package(s) | `@import` name(s) | Reference |
| :--- | :--- | :--- | :--- |
| Wire app build, docgen, templates, migrations | Root `build.zig`, `packages/docgen`, `packages/kw-http-template`, `packages/sqlite` | `kw_docgen`, `kw_http_template`, `kw_sqlite` (in `build.zig`) | [01-app-wiring-and-docgen.md](./references/01-app-wiring-and-docgen.md) |
| Serve HTTP endpoints, middleware, CORS, OpenAPI | `packages/http`, `packages/http-core`, `packages/docgen-http` | `kw-http`, `kw-http-core`, `kw-docgen--http`, `kw-introspect--http` | [02-drivers-and-routes.md](./references/02-drivers-and-routes.md) |
| Call outbound HTTP APIs, `PROVIDE` response cache | `packages/http-client`, `packages/docgen-http-client` | `kw-http-client`, `kw-docgen--http_client` | [02-drivers-and-routes.md](./references/02-drivers-and-routes.md) |
| Publish/consume AMQP, circuit breakers, replay | `packages/amqp`, `packages/docgen-amqp`, `packages/asyncapi` | `kw-amqp`, `kw-docgen--amqp`, `kw-asyncapi` | [02-drivers-and-routes.md](./references/02-drivers-and-routes.md) |
| Schedule cron jobs or dynamic timers (`after`/`once`) | `packages/cron`, `packages/docgen-cron` | `kw-cron`, `kw-docgen--cron`, `kw-introspect--cron` | [02-drivers-and-routes.md](./references/02-drivers-and-routes.md) |
| Call in-process async actions | `packages/action` | `kw-action` | [02-drivers-and-routes.md](./references/02-drivers-and-routes.md) |
| Handle POSIX signals & graceful shutdown | `packages/signal`, `packages/docgen-signal` | `kw-signal`, `kw-docgen--signal`, `kw-introspect--signal` | [02-drivers-and-routes.md](./references/02-drivers-and-routes.md) |
| Define SQLite tables, typestate queries, migrations | `packages/sqlite`, `packages/orm-sqlite`, `packages/docgen-sqlite` | `kw-sqlite`, `kw-orm-sqlite`, `kw-docgen--sqlite`, `kw-introspect--sqlite` | [02-drivers-and-routes.md](./references/02-drivers-and-routes.md) |
| Create a brand-new driver package | `packages/template` | `kw-placeholder` (copy & rename) | [02-drivers-and-routes.md](./references/02-drivers-and-routes.md) |
| Wire client-registration, secret, or advisory protocols | `packages/protocol` | `kw-protocol` | [03-protocols-config-auth.md](./references/03-protocols-config-auth.md) |
| Use secret-backed config fields or `${ENV}` expansion | `packages/config` | `kw-config` | [03-protocols-config-auth.md](./references/03-protocols-config-auth.md) |
| Protect HTTP routes with OIDC JWT/JWKS bearer auth | `packages/auth-oidc` | `kw-auth-oidc` | [03-protocols-config-auth.md](./references/03-protocols-config-auth.md) |
| DI container, `DriverRegistry`, lifecycle, allocators, queue, metrics | `packages/core` | `kw-core` | [04-core-runtime-cache-kwev-zettel.md](./references/04-core-runtime-cache-kwev-zettel.md) |
| Assemble `Server`, default DI helpers, runtime middleware | `packages/runtime` | `kwatcher` | [04-core-runtime-cache-kwev-zettel.md](./references/04-core-runtime-cache-kwev-zettel.md) |
| Memory/file/LRU/TTL/tiered caches & DI cache containers | `packages/cache` | `kw-cache` | [04-core-runtime-cache-kwev-zettel.md](./references/04-core-runtime-cache-kwev-zettel.md) |
| Record, inspect, graph, or query `.kwev` event traces | `packages/kwev` | `kw-kwev` (exe: `kwev`) | [04-core-runtime-cache-kwev-zettel.md](./references/04-core-runtime-cache-kwev-zettel.md) |
| Compile `.ztl` wire schemas or ZPack lockfiles | `packages/zettel` | `zettel` (exe: `zettel`) | [04-core-runtime-cache-kwev-zettel.md](./references/04-core-runtime-cache-kwev-zettel.md) |

## Build & CLI Cheatsheet

```bash
# Build example app + docs + kwev (use -Dui=false to skip IntrospectUI & non-sqlite docgen)
zig build -Dall=true
zig build -Dexample=true -Dmusl=true      # Fast self-hosted Debug build on x86_64 Linux
zig build -Dexample=true -Dui=false       # Headless / no introspection UI
zig build -Dexample=true -Dmetrics=true   # Enable metrics collection

# Check formatting & run tests
zig build fmt
zig build test

# Promote candidate SQLite schema diff to a committed migration in migrations/
zig build commit-migration -Dmigration-name=<name>
```

> **Note:** In sandboxed/managed environments where `~/.cache/zig` is not writable, pass `--global-cache-dir /tmp/kwatcher-zig-cache`.

## Package Topology (Outermost -> Inward)

- **Layer 0 (App):** Root `src/main.zig`, `src/schema.ztl`, `build.zig`, `migrations/` -> [01-app-wiring-and-docgen.md](./references/01-app-wiring-and-docgen.md)
- **Layer 1 (Leaf Docgen & Drivers):** `docgen-none`, `docgen-http-client`, `docgen-amqp`, `docgen-http`, `docgen-cron`, `docgen-signal`, `docgen-sqlite`, `config`, `template`, `action`, `signal`
- **Layer 2 (Generators, Protocols & Domain Drivers):** `asyncapi`, `docgen`, `protocol`, `sqlite`, `cron`, `amqp`
- **Layer 3 (Core Consumers & Transport):** `kw-http-template`, `auth-oidc`, `runtime`, `http`, `http-client`, `kwev`, `cache`
- **Layer 4 (Framework Kernel):** `core`
- **Layer 5 (Dependency-Free Foundations):** `zettel`, `docindex`, `http-core`, `orm-sqlite`
