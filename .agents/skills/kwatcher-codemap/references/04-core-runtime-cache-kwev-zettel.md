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
  - `-Dmetrics=true` enables tagged persistent allocator and scoped pool diagnostics. These are separate from the removed V1 Prometheus registry.
  - `core.json` (`src/utils/json.zig`): `parseLenient(T, alloc, slice)`.
  - `core.InternFmtCache`, `core.arc`, `core.pool`, `core.recorder`, `core.reader`.

---

## 2. Runtime Server & Defaults (`packages/runtime` — `@import("kwatcher")`)

- **`kwatcher.server`** (`src/server.zig`):
  - `Config`: `{ kwev: .{ .base_dir = "." } }` — register via `kwatcher.default.config(kwatcher.server.Config, "server")`.
  - `Server(DepsType, DriversRegistry).init(io, environ, root_tagged_alloc, deps, consumer_threads)` -> `defer server.deinit()` -> `try server.start()`.
  - `server.bindAllocatorMetrics(sources)` binds an explicit list of stable named owner pointers at startup; aliases and duplicate `(type, allocator)` names are rejected. `server.snapshotMetrics(scratch)` returns a server capture with required `labels` (`client_name`, `client_id`, `host`) inherited by **every** series, or `null` when metrics are disabled. Raw driver/allocator snapshots are source inputs, not an export interface. Exporters apply the common labels to every sample; metric definitions cannot override those keys. Keep the server and sources alive through collection, use untracked scratch, and deinit the snapshot with the same scratch allocator.
  - `client_name` is the driver registry name and `host` is the startup hostname. The client-registration protocol supplies a static `core.metric_identity.ClientIdSource` that captures its temporary or assigned ID at collection time. An app without the protocol can provide its own static source. The server resolves it alongside driver initialization, after registering I/O and environment. Until binding completes, captures include only allocator values and use `client_id="unknown"`. Missing ID source or unavailable hostname also uses `unknown` without omitting the label. An ID is copied once per capture, so reassignment affects later captures only.
  - Drivers can expose native non-route values through `snapshotDriverMetrics() ?Snapshot`. The server places these in `snapshot.drivers` in mount order and supplies the `driver` label from the registry key. The value type carries its definitions; the shared capture supplies common client identity. AMQP's `kwatcher_amqp_publish_accepted_total` counts successful `Client.publish` calls (raw, typed, and reply publishes), regardless of whether the client sent, recorded, or intentionally skipped the message. It does not measure broker confirmations.
  - AMQP binds shared state per mount for transport, queue admission, handler outcomes, topology, durable recording, and replay. Broker sends, ACKs, and handler completions are distinct from configured-client publish acceptance. Recording and replay operations use the fixed KWRC operation names; no routing keys or file names are metric labels. Configure separate recording directories for mounts that must not replay one another's files.
  - Allocator snapshots preserve all original `tag` values, including runtime tags, under `allocator` and `type` (`persistent` or `pooled`). Untagged pool samples remain distinct, and free/leased blocks and dropped samples have no tag. Pool usage samples only completed recycle/reset intervals; persistent values are the allocator's existing per-tag counters and signed gauges. The example binds `root` and `requests`; no Prometheus endpoint is installed by this API.
  - Manages the MPMC queue, spawns `consumer_threads` workers, spawns each driver's `watch`, fans out `START` lifecycle routes, runs until shutdown (`stop()` / signal), fans out `END` routes, drains & writes `kwev` recordings.
- **`kwatcher.default`** (`src/default.zig`):
  - `withDefault(&config_slot, client_info)` — registers `PoolAllocator` (`ScopedAllocator`), `UserInfo` (`userInfoFac`), and `routeAllocator` (`TaggedAllocator`).
  - `bindDefault(deps, category, &context)` wires the same dependencies to an explicit `Static(Config, client_info)` context so the application's source list can bind `&context.pool` directly.
  - `config(SubType, "dot.path")` / `configKeyed(key, SubType, "dot.path")` — exposes `*SubType` from root `Config` via `core.resolver.Resolver`.
  - `clientInfo(client_info)` — fallback static `ClientInfo` (`id = "unknown"`) when `protocol.client_registration` is not wired.
- **`kwatcher.middleware`** (`src/root.zig`, `src/middleware/enable.zig`):
  - `kwatcher.middleware.enable_if(comptime_cond, routes)` (`EnableIf`) — conditionally compiles routes in/out.
  - `kwatcher.middleware.latency(routes)` attaches the `kwatcher_route_handler_duration_nanoseconds` histogram. The middleware times the composed handler call (including errors, excluding queue wait and driver work outside the call). HTTP and Action use the generic binding; neither names this metric.
  - `core.route_metrics.Attach(routes, Metric)` appends a typed entry to the final route metadata. A metric provides a definition and state type, and can supply `invoke(state, io, next, args)` to record around the call. Such hooks are for observation only: call `next` once and preserve the result. Typed `Bindings` generate the catalog, per-mount slots, and snapshots from those entries plus the driver's own metrics. New drivers preserve metadata and integrate the generic call once. `-Dmetrics=false` keeps the catalog but compiles out storage and invocation hooks.
  - Built-in state types: `Counter` (unsigned cumulative total), `Gauge` (floating-point value with `set`, `add`, `sub`), `Histogram(bounds)` (fixed buckets), and `Summary` (count and sum, no precomputed quantiles). Use a histogram for percentiles. Gauge and summary use atomic updates in the same bound slots; neither needs a driver hook. The catalog describes instrumentation; it is not a Prometheus or OpenMetrics encoder.

---

## 3. Caching (`packages/cache` — `@import("kw-cache")`)

Comptime-configured hot/cold/tiered caching integrated with DI:
- **Context builders** (`src/context.zig`, `src/memory_cache.zig`, `src/file_cache.zig`, `src/tiered_cache.zig`):
  - `cache.context.memory.Cache(Data, .{KeyTypes...}).key(.name).evict(.none | .lru).residency(.{ .count = N } | .{ .bytes = N } | .{ .unlimited = {} }).expiration(.{ .absolute = ms } | .{ .sliding = ms } | .{ .unlimited = {} })`
  - `cache.context.memory.Container(Built, "tag")` / `cache.context.file.Container(...)` — DI-registrable containers.
- **Hot/Cold `SetBuilder`** (`src/set_builder.zig`): Composes `Cache(Data)` (`.get(invariant)`, `.push(data, invariant)`) backed by `autoCacheWithContexts` / `autoPushWithContexts`.
- **Cache metrics**: Static memory/file owners opt in via a typed `metric_source` declaration. The server binds those owners at startup and publishes their groups in `snapshot.components`, with the same required client identity as other metrics. The cache supplies `cache_key` (declared name, not an entry key), `cache_type` and `cache_owner`; each group also carries its static binding `scope`. Startup rejects distinct owners with the same complete identity. Lazy owners are absent until initialized. Lookups count hit/miss per consulted tier and measure lookup duration (including errors, excluding cold computation and promotion). Size counts resident entries, not writes, and includes expired entries until removal. File handles in the same process share a count per backing directory, initialized when opened and updated on mutations. An incomplete initial scan omits only the size sample. Collection never scans and does not track external directory changes.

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
