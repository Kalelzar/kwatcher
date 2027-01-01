---
name: kwatcher-codemap
description: >-
  Comprehensive codemap and development guide for the kwatcher Zig 0.17 application framework
  and its 35 subpackages under packages/. Use this skill whenever developing with kwatcher,
  adding or modifying routes, drivers, protocols, secrets/configs, SQLite/Postgres tables/migrations,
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
- **Clocks & Sync**: Use `std.Io.Clock.real` for UTC wall time and cron next-fire timestamps; use `std.Io.Clock.awake` for elapsed metrics timings, monotonic timeouts, cron sleep, and cache TTLs. Use `std.Io.Mutex` / `core.sync.{FutexSemaphore, RecursiveMutex}` (no `std.Thread.Mutex`).
- **Cancellation**: Blocking ops return `error.Canceled`. Returning `null` from an optional route result (`!?T`) also surfaces as `error.Canceled` for unified cancellation/recording.
- **Comptime reflection**: Use `core.meta` (`fields`, `params`, `enumFields`, `mergeStructs`, `flatten`) instead of raw `@typeInfo` wrappers.
- **Metrics build option**: Pass `.metrics = include_metrics` consistently to every `kw-*` `b.dependency(...)` call that declares it, or Zig will instantiate duplicate `kw-core` modules.

## Cross-Cutting Guides

- **Root App Wiring (Layer 0)**: `build.zig`, `src/main.zig`, `migrations/`, docgen/template wiring, and the shared driver pipeline -> [app-wiring.md](./references/guides/app-wiring.md)
- **Maintaining This Codemap**: Template, formatting rules, and checklist for updating package docs or adding new packages -> [maintaining-codemap.md](./references/guides/maintaining-codemap.md)

## Keeping This Codemap Current

If while working in this repository you **change a public API or behavior**, **discover a non-obvious gotcha/trap**, or **add, rename, or remove a package under `packages/`**, update the corresponding `references/packages/<name>.md` (or [app-wiring.md](./references/guides/app-wiring.md) for Layer 0 wiring, plus the index table below for new/removed packages). Follow the structure and source-verification rules in [maintaining-codemap.md](./references/guides/maintaining-codemap.md) so the codemap stays accurate and concise.

## Package Reference Index (Strict 1:1)

Each subpackage under `packages/<name>` has a dedicated reference at `./references/packages/<name>.md`:

| Package | Layer | `@import` / Artifact | Responsibility | Reference |
| :--- | :---: | :--- | :--- | :--- |
| `action` | 1 | `kw-action` | In-process async/sync callable route driver | [action.md](./references/packages/action.md) |
| `amqp` | 2 | `kw-amqp` | AMQP pub/sub driver, circuit breaker, durable replay | [amqp.md](./references/packages/amqp.md) |
| `asyncapi` | 2 | `kw-asyncapi` | Version-neutral AsyncAPI model & 3.0.0 emitter | [asyncapi.md](./references/packages/asyncapi.md) |
| `auth-oidc` | 3 | `kw-auth-oidc` | OIDC JWT/JWKS bearer auth middleware & egress sync | [auth-oidc.md](./references/packages/auth-oidc.md) |
| `cache` | 3 | `kw-cache` | Memory/file/LRU/TTL/tiered caches & DI containers | [cache.md](./references/packages/cache.md) |
| `config` | 1 | `kw-config` | Secret-backed `Secret(T)` config fields & `${ENV}` expansion | [config.md](./references/packages/config.md) |
| `core` | 4 | `kw-core` | Framework kernel: DI, `DriverRegistry`, lifecycle, allocators, queue, metrics | [core.md](./references/packages/core.md) |
| `cron` | 2 | `kw-cron` | 6-field cron jobs & dynamic one-shot timers (`after`/`once`) | [cron.md](./references/packages/cron.md) |
| `docgen` | 2 | `kw-docgen`, `dummy`, `kw-docschema`, `kw-docexample`, `kw-introspect` | Build-time docgen orchestrator, schema/example synthesis & IntrospectUI core | [docgen.md](./references/packages/docgen.md) |
| `docgen-amqp` | 1 | `kw-docgen--amqp` | AsyncAPI docgen backend for AMQP drivers | [docgen-amqp.md](./references/packages/docgen-amqp.md) |
| `docgen-cron` | 1 | `kw-docgen--cron`, `kw-introspect--cron` | Cron IntrospectUI backend & templates | [docgen-cron.md](./references/packages/docgen-cron.md) |
| `docgen-http` | 1 | `kw-docgen--http`, `kw-introspect--http` | OpenAPI 3.2.0 docgen & HTTP IntrospectUI tab | [docgen-http.md](./references/packages/docgen-http.md) |
| `docgen-http-client` | 1 | `kw-docgen--http_client` | Structural OpenAPI client docgen backend | [docgen-http-client.md](./references/packages/docgen-http-client.md) |
| `docgen-none` | 1 | `kw-docgen--none` | No-op docgen backend for undocumented drivers | [docgen-none.md](./references/packages/docgen-none.md) |
| `docgen-postgres` | 1 | `kw-docgen--postgres` | Postgres schema/migration docgen, as `docgen-sqlite` does it | [docgen-postgres.md](./references/packages/docgen-postgres.md) |
| `docgen-signal` | 1 | `kw-docgen--signal`, `kw-introspect--signal` | Signal IntrospectUI backend & templates | [docgen-signal.md](./references/packages/docgen-signal.md) |
| `docgen-sqlite` | 1 | `kw-docgen--sqlite`, `kw-introspect--sqlite`, exe `kw-sqlite-commit` | SQLite schema/migration docgen, IntrospectUI SQL console & commit CLI | [docgen-sqlite.md](./references/packages/docgen-sqlite.md) |
| `docindex` | 5 | `kw-docindex` | Dependency-free Zig AST `///` doc-comment miner | [docindex.md](./references/packages/docindex.md) |
| `http` | 3 | `kw-http` | HTTP ingress driver, response formatters, CORS & security metadata | [http.md](./references/packages/http.md) |
| `http-client` | 3 | `kw-http-client` | Outbound HTTP egress driver, codecs & `PROVIDE` response cache | [http-client.md](./references/packages/http-client.md) |
| `http-core` | 5 | `kw-http-core` | Dependency-free shared HTTP route-string grammar & AST | [http-core.md](./references/packages/http-core.md) |
| `kw-http-template` | 3 | `kw-http-template` | `zmpl` HTML template rendering & content negotiation for HTTP routes | [kw-http-template.md](./references/packages/kw-http-template.md) |
| `kwev` | 3 | `kw-kwev`, exe `kwev` | Binary/ZON event trace format, recorder & inspection CLI | [kwev.md](./references/packages/kwev.md) |
| `mcp` | 2 | `kw-mcp` | Tools for AI agents (Model Context Protocol) as HTTP routes | [mcp.md](./references/packages/mcp.md) |
| `orm` | 5 | `kw-orm` | ORM markers, typestate queries & migration IR/runner for any SQL backend | [orm.md](./references/packages/orm.md) |
| `orm-postgres` | 5 | `kw-orm-postgres` | `kw-orm` on Postgres (pg.zig) | [orm-postgres.md](./references/packages/orm-postgres.md) |
| `orm-sqlite` | 5 | `kw-orm-sqlite` | `kw-orm` on SQLite | [orm-sqlite.md](./references/packages/orm-sqlite.md) |
| `postgres` | 2 | `kw-postgres` | Postgres driver: pool, late connection string, tables shared between applications | [postgres.md](./references/packages/postgres.md) |
| `protocol` | 2 | `kw-protocol` | Reusable AMQP/Cron/Lifecycle protocols (`client_registration`, `secret`, `advisory`) | [protocol.md](./references/packages/protocol.md) |
| `runtime` | 3 | `kwatcher` | `Server` event loop, default DI helpers & runtime route middleware | [runtime.md](./references/packages/runtime.md) |
| `signal` | 1 | `kw-signal` | Linux POSIX signal driver & graceful shutdown routes | [signal.md](./references/packages/signal.md) |
| `sql` | 2 | `kw-sql` | What the SQL drivers share: routes, scheduler, migrations, introspection bridge | [sql.md](./references/packages/sql.md) |
| `sqlite` | 2 | `kw-sqlite` | SQLite driver, table/migration route stitching & `build_migrations` helper | [sqlite.md](./references/packages/sqlite.md) |
| `stream` | 1 | `kw-stream`, `kw-jsonrpc` | fd stream driver: messages over an fd pair, per-mount framing, KWRC v4 test client; JSON-RPC 2.0 middleware over messages | [stream.md](./references/packages/stream.md) |
| `template` | 1 | `kw-placeholder` | Copy-and-rename starter scaffold for creating new driver packages | [template.md](./references/packages/template.md) |
| `zettel` | 5 | `zettel`, exe `zettel` | `.ztl` wire schema compiler, ZPack codec & lockfile/migration verifier | [zettel.md](./references/packages/zettel.md) |

## Repo Layout & CI

- One repo: a change across packages is one commit, and nothing has to be relocked after it. A package names another as `../<name>` in its `build.zig.zon` (and in `package.dfl`).
- Submodules are third-party code only (`packages/amqp/vendor/zamqp`, `packages/http/vendor/httpz`, `packages/kwev/vendor/zstd`, `packages/orm-sqlite/vendor/sqlite3`) and `packages/zettel`: `git submodule update --init --recursive`. When one moves, update its input in `flake.nix`/`flake.lock` too; `nix/scripts/check-pins.sh` compares them.
- A new package needs a folder and its entry in the index above. Nix and CI find it, and what it depends on, by themselves.
- CI (`.forgejo/workflows/build.yml`) runs `nix flake check`'s checks, one per package with only what it depends on. Run one: `nix build .#checks.x86_64-linux.<package> -L`.
- Applications have this repo as the submodule `vendor/kwatcher` and as one flake input: [nix/README.md](../../../nix/README.md).

## Build & CLI Cheatsheet

```bash
# Build example app + docs + kwev (use -Dui=false to skip IntrospectUI & non-sqlite docgen)
zig build -Dall=true
zig build -Dexample=true -Dmusl=true      # Fast self-hosted Debug build on x86_64 Linux
zig build -Dexample=true -Dui=false       # Headless / no introspection UI
zig build -Dkwspec-sut [-Dtest-client]    # KWSPEC spike's system under test (examples/kwspec-sut)
zig build -Dexample=true -Dmetrics=true   # Enable metrics collection

# Check formatting & run tests
zig build fmt
zig build test

# Promote candidate SQLite schema diff to a committed migration in migrations/
zig build commit-migration -Dmigration-name=<name>
```

> **Note:** In sandboxed/managed environments where `~/.cache/zig` is not writable, pass `--global-cache-dir /tmp/kwatcher-zig-cache`.
