# Core, Runtime, Cache, KWEV & Zettel

Covers **Layer 3** (`runtime`, `kwev`, `cache`), **Layer 4** (`core`), and **Layer 5** (`zettel`).

---

## 1. Framework Kernel (`packages/core` — `@import("kw-core")`)

Foundation layer (no dependency on runtime or any driver). Exported from `src/root.zig`:

- **Driver Registry & Lifecycle**:
  - `core.DriverRegistry` (`src/driver.zig`): Comptime registry. `.new()`, `.client(client_info)` (required for operation-ID hashing), `.lifecycle(core.lifecycle.From(...))`, `.registerHandler(driver)`. Derives `EventList()`, `EventValues()`, `SchedulerMap()`, `Handlers(...)`, `get(.key)`. `AssertDriver` enforces the driver contract.
  - `core.lifecycle` (`src/lifecycle.zig`): Internal driver routes (`"START @id"`, `"END @id"`). `From(Container)`, `ForPhase(.start / .end, routes)`.
  - `core.scheduler` (`src/scheduler.zig`): Internal driver + `InternalSchedulerShim` / `BridgeShimCtx` (used by `callImmediate` / `invoke` hop recording).
- **Dependency Injection (`core.deps` -> `src/dep.zig`, `src/dep/`)**:
  - `DependencyContainer(Config).new(io, drivers, tagged_allocator)`:
    - `.static(category, &ptr)` — application-lifetime singleton; public methods on `*T` act as factories (e.g. `pub fn fooFac(self: *@This(), dep1: ...) !Foo`).
    - `.scoped(category, ScopedStruct)` — constructed per event (`construct(...)` / `deconstruct()`), public methods act as scoped factories.
    - `.with(category, extension, tagged_allocator)` — applies a hub extension (`extension.apply` / `extension.Return`).
    - Category is `.all` or any registered driver key (`.http`, `.amqp`, `.public`, etc.).
  - `DepCtx` (`src/dep/ctx.zig`): Passed into routes (`inj: *core.deps.DepCtx`). Methods: `try inj.require(T)`, `inj.contains(T)`, `inj.call_first(...)`.
  - `core.IoCtx` (`std.Io`) & `core.EnvCtx` (`*const std.process.Environ.Map`) (`src/io_ctx.zig`): Auto-registered on `.all` by `Server`.
- **Events & Correlation**:
  - `core.event` (`src/event.zig`): `Event(ET, EV)`, `Properties`, `ExtendedProperties`, `stampRoute`, `stampOp`, `attributeOperation`, `genAccepts`.
  - `core.correlation.CorrelationID` (`src/correlation.zig`): 256-bit packed trace/span ID (`opHash(client, key, route_id)`, `hop(io, op_id)`, `isUnset()`).
- **Schemas (`core.schema` -> `src/schema_companion.zig` + `schema/core.ztl`)**:
  - Zettel-generated wire schemas: `User`, `Client` (`Client.V1`, `ClientInfo`), `ZettelError`.
  - Transport helpers: `Schema(ver, "name", Payload)` (or zettel-generated), `Message(T)` (`.schema`, `.options` with `reply_to`/`expiration`), `Encoding` (`.json`, `.zpack`), `ConfigurableMessageOptions`.
- **Memory & Allocators (`core.mem` -> `src/mem/`)**:
  - `PersistentAllocator` (thread-safe tagged suballocators for long-lived state), `TaggedAllocator` (route-scoped persistent handle via `routeAllocator`, or `.allocator()`), `PoolAllocator` (`ScopedAllocator` — per-event resettable arena).
- **Concurrency & Data Structures**:
  - `core.queue` (`src/utils/queue.zig`): Bounded lock-free Vyukov MPMC ring (`StaticStrict(T)`, `StaticStrictWith(T, StrictOptions)`). `push`, `pushUncancelable`, `tryPush`, `pop`, `tryPop`.
  - `core.sync` (`src/utils/sync.zig`): `FutexSemaphore` / `Semaphore(opts)`, `RecursiveMutex`.
- **Config, Resolver, Owned, Redact, Meta, Metrics**:
  - `core.config` (`src/utils/config.zig`): `BaseConfig` (AMQP server + credentials), `findConfigFile(Config, alloc, io, environ, name)`.
  - `core.resolver.Resolver(T)` (`src/utils/resolver.zig`): Path resolver (`"a.b.c"`) used by drivers for `.config("...")` and `{param}` templates.
  - `core.owned` (`src/utils/owned.zig`): `deepDupe(alloc, val)` / `deepFree(alloc, val)` — comptime-checked recursive slice/struct/union copier for queue-owned payloads.
  - `core.Redacted(T)` (`src/utils/redact.zig`): Wraps sensitive route arguments so `kwev` logs `{ .len, .blake3 }` instead of plaintext and sets `.redacted=true`.
  - `core.meta` (`src/utils/meta.zig`, `meta_compat.zig`): `flatten`, `fields`, `params`, `enumFields`, `Bare`, `refAllDeclsRecursive`.
  - `core.shared` (`src/utils/shared.zig`): `DriverBuilder`, `EnumerateRoutes`, `UniteCallContext`, `MergeDeps`, `RouteMap`, `SetUnionEql`.
  - `core.metrics` (`src/utils/metrics.zig` / `metrics_noop.zig`): `initialize(alloc, io, ...)`, `deinitialize()`, `latency(...)`, etc. (no-op unless `-Dmetrics=true`).
  - `core.json` (`src/utils/json.zig`): `parseLenient(T, alloc, slice)`.
  - `core.InternFmtCache`, `core.arc`, `core.pool`, `core.recorder`, `core.reader`.

---

## 2. Runtime Server & Defaults (`packages/runtime` — `@import("kwatcher")`)

- **`kwatcher.server`** (`src/server.zig`):
  - `Config`: `{ kwev: .{ .base_dir = "." } }` — register via `kwatcher.default.config(kwatcher.server.Config, "server")`.
  - `Server(DepsType, DriversRegistry).init(io, environ, root_tagged_alloc, deps, consumer_threads)` -> `defer server.deinit()` -> `try server.start()`.
  - Manages the MPMC queue, spawns `consumer_threads` workers, spawns each driver's `watch`, fans out `START` lifecycle routes, runs until shutdown (`stop()` / signal), fans out `END` routes, drains & writes `kwev` recordings.
- **`kwatcher.default`** (`src/default.zig`):
  - `withDefault(&config_slot, client_info)` — registers `PoolAllocator` (`ScopedAllocator`), `UserInfo` (`userInfoFac`), and `routeAllocator` (`TaggedAllocator`).
  - `config(SubType, "dot.path")` / `configKeyed(key, SubType, "dot.path")` — exposes `*SubType` from root `Config` via `core.resolver.Resolver`.
  - `clientInfo(client_info)` — fallback static `ClientInfo` (`id = "unknown"`) when `protocol.client_registration` is not wired.
- **`kwatcher.middleware`** (`src/root.zig`, `src/latency.zig`, `src/middleware/enable.zig`):
  - `kwatcher.middleware.latency(routes)` (`WithLatency`) — wraps routes to measure handler execution.
  - `kwatcher.middleware.enable_if(comptime_cond, routes)` (`EnableIf`) — conditionally compiles routes in/out.

---

## 3. Caching (`packages/cache` — `@import("kw-cache")`)

Comptime-configured hot/cold/tiered caching integrated with DI:
- **Context builders** (`src/context.zig`, `src/memory_cache.zig`, `src/file_cache.zig`, `src/tiered_cache.zig`):
  - `cache.context.memory.Cache(Data, .{KeyTypes...}).key(.name).evict(.none | .lru).residency(.{ .count = N } | .{ .bytes = N } | .{ .unlimited = {} }).expiration(.{ .absolute = ms } | .{ .sliding = ms } | .{ .unlimited = {} })`
  - `cache.context.memory.Container(Built, "tag")` / `cache.context.file.Container(...)` — DI-registrable containers.
- **Hot/Cold `SetBuilder`** (`src/set_builder.zig`): Composes `Cache(Data)` (`.get(invariant)`, `.push(data, invariant)`) backed by `autoCacheWithContexts` / `autoPushWithContexts`.

---

## 4. Event Recording & Tracing (`packages/kwev` — `@import("kw-kwev")`, exe `kwev`)

Binary/ZON event trace format (`*-static.kwev` definitions linked to rolling `SEVT` event logs).
- **Library (`kw-kwev`, `src/kwev.zig`)**:
  - `KWEV`, `Writer`, `Reader`, `StreamingWriter`, `StreamingReader`, `MappedFile`, `recorder`, `inscribe`, `next`, `append`, `compress`, `structures`.
  - `kwev.tools` (`src/tools.zig`): Headless APIs with shared `tools.Ctx`: `inspection`, `dump`, `consolidate`, `train` (zstd dictionary), `query`, `graph`, `archive`, `render`, `Diagnostics`.
- **CLI (`kwev` binary, `src/main.zig`)**:
  - Subcommands: `kwev dump`, `kwev inspect`, `kwev consolidate`, `kwev train`, `kwev graph`, `kwev query`.

---

## 5. Zettel Schema Language (`packages/zettel` — `@import("zettel")`, exe `zettel`)

First-party `.ztl` wire schema compiler, typechecker, Zig codegen, ZPack binary codec, and schema evolution/lockfile verifier.
- **Build helpers** (`packages/zettel/build.zig`):
  - `zettel.schemaModule(b, zettel_dep, .{ .source_dir, .root_module, .out_basename, .imports, .target, .optimize, .expose_as, .check_step })` — compiles `.ztl` files into a Zig module of versioned structs + JSON/ZPack serializers.
  - `zettel.addLockSteps(b, zettel_dep, .{ .source_dir, .root_module, .imports, .lockfile })` — adds `zig build ztl-lock-all`, `zig build ztl-lock -Dschema=name:version`, and `zig build ztl-verify` (CI compatibility/migration check).
- **Library exports** (`src/root.zig`): `Tokenizer`, `Parser`, `Resolver`, `Typecheck`, `IntervalSet`, `ComptimeEval`, `CodegenZig`, `ZPack`, `Regex`, `Lockfile`, `MigrationTest`.
- **Standard library** (`packages/zettel/std/`): `traits/string.ztl`, `traits/url.ztl`, `units/time.ztl`.
