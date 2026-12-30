# core (`packages/core`)

- **Module**: `@import("kw-core")` (`.zon`: `.kw_core`, v0.2.0, Zig 0.17.0+)
- **Additional Exports**: `kw-core-schema` module (Zettel-compiled `kwatcher:core`), `"schema-dir"` named lazy path (`schema/`)
- **Layer**: 4 (Framework Kernel)
- **Build Options**: `.metrics` (`bool`, default `false` — enables live metric state and allocator telemetry), `.lib` (`bool`, default `all`), `.all` (`bool`, default `false`)
- **Build Steps**: `check`, `test`, `test-tsan` (TSan on `queue.zig` & `tsan_pool.zig`, pinned `linux-gnu`), `fmt`, `docs`, `ztl-lock` (locks new schema versions; `-- --zettel:relock NAME:V` republishes one), `ztl-verify`. Needs `dfl` (`--search-prefix`, README "Getting `dfl`")
- **Dependencies**: `zettel` (`../zettel`, a `:lazy` DFL dependency in `package.dfl`), `klib` (1st-party git)

Foundation layer of the framework (DI, driver registry, event/tracing model, allocators, lock-free primitives, wire schemas, comptime utilities). Has no dependency on `runtime` or any driver.

---

## Top-Level Exports (`src/root.zig`)

`schema`, `event`, `correlation`, `deps`, `driver`, `DriverRegistry` (`driver.Drivers`), `scheduler`, `lifecycle`, `mem`, `config`, `route_metrics`, `metric_identity`, `Origin`, `metric_sources`, `InternFmtCache`, `recorder`, `reader`, `test_client`, `json`, `meta`, `shared`, `queue`, `sync`, `IoCtx`, `EnvCtx`, `resolver`, `arc`, `pool`, `redact`, `Redacted` (`redact.Redacted`), `owned`, `genAccepts` (`event.genAccepts`).

---

## Driver Registry, Lifecycle & Internal Scheduler

### `core.DriverRegistry` / `core.driver` (`src/driver.zig`)
- **`Drivers`** (aliased as `core.DriverRegistry`): Comptime-only registry combining drivers and reserving non-overlapping `u12` event ID blocks (slots `0..99` reserved for framework; `block_start = 100`).
  - **`Drivers.new()`**: Seeds index 0 with `scheduler.Internal`.
  - **`.client(clinfo)`**: Sets `client_name = clinfo.name` (accepts anything with `.name`, e.g. `schema.Client.V1`). **Required** before `Handlers(...)` can be evaluated (used in `CorrelationID.opHash`).
  - **`.lifecycle(routes)`**: Accumulates lifecycle route slices into `InternalDriver` (callable multiple times anywhere in the chain).
  - **`.registerHandler(HT)`**: Instantiates `HT(self.block_start)` and advances `block_start` to `T.__block_end()`.
  - **Derivations**: `get(.key)`, `last()`, `DriverKeys()`, `EventValueKeys()`, `EventList()` (non-internal events auto-prefixed `<key>_<event>`), `EventValues()`, `DriverConfig()` (struct of `D.ConfigType` for drivers that declare it), `Handlers(ET, EV)`, `Schedulers()`, `SchedulerMap()` (returns `*const fn (comptime DriverKeys()) type`), `SchedulerCtx()`.
  - **`initAll(allocator, deps, ET, EV)`**: DI-enabled `.static` initialization of every handler's `init(...)`. **Gotcha**: Rejects `std.mem.Allocator` parameters at comptime; drivers must take `core.mem.TaggedAllocator` (injected as `<kind>:<key>:init`).
- **`AssertDriver(Drv, expected_key)`**: Comptime contract check verifying `Drv` is `fn (comptime u12) type` yielding `__block_end`, `EventType` (enum), `EventValues` (union), `key == expected_key`, `jobs`, `Yield`, optional `ConfigType` (struct), and `Yield(ET, EV, client)` declaring `Scheduler` (type), `accepts`, `init`, `deinit`, `bind`, `scheduler`, `watch`, `stop`, `handle`.

### `core.lifecycle` (`src/lifecycle.zig`)
- Lifecycle routes attached to the internal driver: `Phase = enum { start, end }`, `CapabilityType = enum { name, phase }`, `Capability`, `Meta = struct { raw: []const u8 }`.
- **`From(Container)`**: Parses `pub fn` declarations named `"START @identifier"` or `"END @identifier"` (malformed names/missing `@`/extra tokens are compile errors). No per-event payload (`CallContext = struct {}`); every parameter is DI-resolved (zero-arg routes allowed).
- **`ForPhase(phase, Rs)`**: Comptime-filters route slice by `.start` or `.end`.
- **`RouteBase` / `RouteParser`**: Standard route capability surface (`swap`, `wrap`, `requires`, `satisfies`, `mod`, `query`).

### `core.scheduler` (`src/scheduler.zig`)
- **`InternalDriver(Routes)`** & **`Internal = InternalDriver(&.{})`**: Always-registered internal driver (`key = .internal`, `kind = .internal`, `jobs = 0`, `EventType = event.Base`, `EventValues = event.BaseValues`).
  - `accepts(e)` returns `true` **only** for `.start` (`.noop`, `.shutdown`, `.shutdownImminent`, `.record` are handled directly by `runtime`'s server loop).
  - `handle` fans out `.start` routes; `runEnd(ev, inj)` is server-invoked for `.end` routes before teardown.
  - **Fan-out semantics**: Restores `origin` `correlation_id` before each route (independent traces, never chained), logs and continues on route error, and relays non-final stamps via `.record` so every span gets a backing record.
  - **`Scheduler`**: `shutdown(.{ .inj = ?*DepCtx })` (CAS-guarded, uses `pushUncancelable`), `enqueue(ev)` (1ms `tryPush` -> `error.WouldBlock`), `enqueueIndirect(ptr, .{ .allocator })` (unconditionally frees `ptr` even if dropped), `record(ev, .{ .allocator })`, `recordIndirect(ptr, .{ .allocator })` (wraps heap event in `.record` transport; frees on drop).
- **Type-erased bridge**: `InternalSchedulerShim` (`shutdown`, `enqueueIndirect`, `recordIndirect`), `SchedulerBridge(RealScheduler)` (`toShim()`), `BridgeShimCtx(RealScheduler)` (DI factory `shimSchedulerFac` for library/driver code that cannot name the concrete event type).

---

## Dependency Injection (`core.deps` -> `src/dep.zig`, `src/dep/*.zig`)

- **`DependencyLifetimes = enum { static, scoped }`** (`dep/container.zig`).
- **`DependencyContainer(Config)`** -> `DepHub(DepMap(&.{}, DependencyLifetimes).cat(.all), .{}, Config)`:
  - **`new(io, drivers, tagged_allocator)`**: Pre-allocates `max_statics` (255) slots and auto-applies `D.DependencyContext` on `.all` for every registered driver that declares it.
  - **`newBlank(io, drivers, tagged_allocator)`**: Skips driver `DependencyContext` extensions (initial capacity 16; used in tests).
  - **`.static(category, &ptr)`**: Registers application-lifetime pointer (`T` must be a pointer; `category` is `.all` or any driver key). Optional `deconstruct(self, ...)` runs in reverse registration order during `hub.deinit(tagged)`. Also `staticAssumeRegistered(category, &ptr)`.
  - **`.scoped(category, ScopedStruct)`**: Per-event context struct. Allocated by `prepare`, zero-initialized via `std.mem.zeroInit` in `actualize`, optional `construct(self, ...)` / `deconstruct(self, ...)` (failure-atomic `errdefer` deconstructs already-constructed contexts in reverse).
  - **`.with(category, extension, tagged_allocator)`**: Applies a hub extension (`extension.apply(self, category, allocator, Config)` / `extension.Return(category, Config, Self)`).
  - **`.verify()`**: Runs comptime `DepMap.makeGraph()` -> `Analyser.analyseInto` + Tarjan SCC cycle detection (`detectCycles`) + `blame()` (max 255 nodes per graph, max clone depth 20).
  - **Provider struct rules** (`dep/analyser.zig`, `dep/hub.zig`):
    - Registers `*Ctx` and `*DepCtx` automatically.
    - Non-optional value fields register `T`, `*T`, and `*const T`; pointer fields register `T` only; **optional fields are skipped**.
    - Public functions returning non-`void` act as factories (parameters resolved via `DepCtx.require`). Reserved names skipped as factories: `init`, `deinit`, `construct`, `deconstruct`.
  - **Runtime lifecycle**: `compile(cat, life, alloc)` -> `prepare(&ctx, cat, life, alloc)` -> `actualize(cat, life, &ctx)` -> `deactualize(&ctx, cat, life)` -> `reset(&ctx, cat, life, alloc)`.
- **`Scope(Hub, key)` / `scope(hub, key, alloc)`** (`dep/scope.zig`): RAII wrapper running `compile`/`prepare`/`actualize` on `init` (with leak-safe `errdefer`s) and `deactualize`/`reset` on `deinit`.
- **`DepCtx`** (`dep/ctx.zig`): Passed to routes (`*core.deps.DepCtx`).
  - `require(T) !T`: Returns `self` for `*DepCtx`; walks `parent` chain; logs an error and returns `error.DependencyNotFound` if missing.
  - `contains(T) bool`: Non-logging optional probe (walks `parent`).
  - `call_first(fun, extra_args)`: Passes `extra_args` tuple as leading parameters and resolves trailing parameters via `require`.
  - `call(fun, extra_args)`: Trailing-args variant (note: `call_first` is the standard helper).
  - `clearOperation()`: Resets `operation` attribution (zero-sized `void` unless `-Dmetrics=true`).
  - Also exports `StaticBinder`, `Resolved`, `Cache`, `TidHashContext`, `TidArrayHashContext`, `Analyser`, `DCategory`, `DepMap`, `DepHub`.
- **`core.IoCtx` & `core.EnvCtx`** (`src/io_ctx.zig`): Static DI providers (`ioFac() -> std.Io`, `environFac() -> *const std.process.Environ.Map`), auto-registered on `.all` by `runtime`'s `Server`.

---

## Events, Correlation & Wire Schemas

### `core.event` (`src/event.zig`)
- **`Base = enum(u12) { noop, shutdown, shutdownImminent, start, record }`**, **`BaseValues`**, **`RecordPayload`** (`{ ptr: *anyopaque, allocator: Allocator }` with no-op `write`).
- **`Event(ET, EV)`**: Composed event struct `{ event_type: ET, event_data: EV, properties: Properties = .{} }` with `pub const ET`, `pub const EV`.
- **`Properties`**: `{ attempts: u8 = 0, correlation_id: CorrelationID = .unset }`.
- **`ExtendedProperties`**: Merges `Properties` + `{ type: []const u8, driver: []const u8 }` (for middleware).
- **Tracing & attribution**:
  - `stampRoute(inj, client, kind, driver_key, route_id) !Properties`: Comptime `opHash` + `attributeOperation` + `newRoot` (if unset, hashing `UserInfo.id` if present else `0`) or `hop`.
  - `stampOp(inj, op_id) !Properties`: Runtime-known `op_id` variant.
  - `attributeOperation(inj, operation)` / `currentOperation(inj)`: Binds `PoolAllocator.Operation` onto `DepCtx` and scoped pool lease (no-op when `-Dmetrics=false`).
- **`genAccepts(ET, T)`** (also `core.genAccepts`): Builds `*const fn (ET) bool` checking `T`'s min..max backing int bounds.

### `core.correlation` (`src/correlation.zig`)
- **`CorrelationID`** (`packed struct(u256)` — 32 bytes):
  - Immutable 22-byte trace identity: `timestamp: u64`, `version: u8` (`0x01`), `root_op_id: u32`, `user_id: u32`, `flags: u8`, `entropy: u32`.
  - Mutable 10-byte hop identity: `parent_span_id: u24`, `current_op_id: u32`, `span_id: u24`.
  - Constants/methods: `unset` (all zeroes), `isUnset()`, `hash(op)` (comptime/runtime FNV-1a-32), `opHash(client, driver_key, route_id)` (`hash("client:driver:route")`), `newRoot(io, user_id, op_id)`, `hop(io, op_id)`, `toBytes()` / `fromBytes(bytes)` (big-endian, time-sortable), `traceId() [22]u8`, `sameTrace(other)`, `format(writer)` (64 lowercase hex chars), `parse(text) ?CorrelationID`.

### `core.schema` (`src/schema_companion.zig` + `schema/core.ztl`)
- **Zettel-generated (`kwatcher:core`)**: `Context`, `ZettelError`, `User` (`User.V1`), `Client` (`Client.V1`, `Client.V2`, with `client:v1` <-> `client:v2` migration using `client-id-p` non-empty trait), `ClientInfo` (`v1`/`v2`/`fromV1`/`fromV2`).
- **Allocator-owning native model**: `UserInfo` (`init(alloc, id_override)` defaulting `id` to `"{username}@{hostname}"` via `klib.host`, `deinit()`, `v1()`, `fromV1(alloc, &v1)`).
- **Native generic schemas**: `Heartbeat.V1(Props)`.
- **Transport helpers**:
  - `Encoding = enum { json, zpack }`, `content_type_json = "application/json"`, `content_type_zpack = "application/zpack"`.
  - `Schema(version, name, T)`: Merges `{ schema_version: u32 = version, schema_name: []const u8 = name }` with `T`.
  - `ConfigurableMessageOptions`: `{ reply_to: ?[]const u8 = null, correlation_id: ?[]const u8 = null, expiration: ?u64 = null, encoding: ?Encoding = null }`.
  - `MessageOptions`: Merges `ConfigurableMessageOptions` + `{ routing_key, exchange, norecord, publisher_key, content_type = content_type_json }`.
  - `Message(SchemaT)`: `{ schema, options }` with `prepare(alloc) !SendMessage` (JSON-serializes body).

---

## Memory (`core.mem` -> `src/mem/`)

- **`mem.zig`**: Re-exports `PersistentAllocator`, `TaggedAllocator`, `PoolAllocator`, plus `Keyed(Data, key)`, `ScopedAllocator = Keyed(std.mem.Allocator, .scoped)`, and deprecated `InternalArena` (`klib.mem.InstrumentedArena`).
- **`PersistentAllocator` & `TaggedAllocator`** (`mem/persistent_allocator.zig`):
  - `PersistentAllocator.init(io, backing)`: Thread-safe tagged proxies for long-lived allocations. Must stay at a stable address after first use.
  - `suballocator(tag) !TaggedAllocator`, `allocatorFor(tag) !std.mem.Allocator`. Child tags join with `':'` (`tagged.suballocator(suffix)` / `tagged.allocatorFor(suffix)`).
  - `TaggedAllocator`: Copyable non-owning handle forwarding the full `std.mem.Allocator` API (`allocator()`, `alloc`, `create`, `destroy`, `free`, `dupe`, `dupeSentinel`, `realloc`, `resize`, `remap`, etc.).
  - **Zero-overhead when `-Dmetrics=false`**: `state` is `void`, proxies directly wrap `backing` with zero metadata allocation.
  - **`deinit()`**: Prints per-tag stats (when enabled) and frees tag bookkeeping only — never frees user allocations or deinits `backing`.
  - **`snapshotMetrics(scratch)`** copies per-tag counters and signed gauges without resetting them. Tags retain their full original text.
- **`PoolAllocator`** (`mem/pool_allocator.zig`):
  - Lock-free ABA-tagged (`Head = packed struct(u64) { index: u32, tag: u32 }`) free-list stack over append-only segments of bump-allocated blocks (`2 * page_size_max` default via `suballocator()`, or `suballocatorCustom(size)` — caveat: custom-sized blocks share the free list).
  - `recycle(alloc) !Allocator` rewinds `block.len = 0` while keeping the lease; `reset(alloc) !void` returns the block to the free list (CAS-guarded; foreign/double-reset returns `error.InvalidAllocator`).
  - `leasedCount()`, `freeCount()`, `identify(alloc, Operation)` (first owner wins until `reset`; `metrics_enabled` gates `Operation`/`Usage` bookkeeping).
  - **Shutdown warning**: `deinit()` frees pages immediately without waiting for active leases.
  - **`snapshotMetrics(scratch)`** copies usage sampled at completed `recycle`/`reset` boundaries, plus owner-wide free/leased block and dropped-sample counts. It does not sample active blocks. Use scratch outside the allocators being measured.

---

## Typed Metrics

- **`core.route_metrics.Attach(routes, Metric)`** adds a typed entry to supported routes' final metadata. Supply a `definition` and an initializable `State` with `Value` and `snapshot`. An optional `invoke(state, io, next, args)` hook runs in metadata order, calls `next` once, and preserves its result. A metric without a hook can be updated via its bound slot.
- **`Bindings(routes, driver_key, native)`** derives the catalog, per-mount slots, and snapshots from the final routes and native driver metrics. HTTP and Action support this seam. Catalogs remain available with `-Dmetrics=false`; live cells and hooks compile out.
- **Instruments**: `Counter` (cumulative unsigned count), `Gauge` (floating-point value with `set`, `add`, `sub`), `Histogram(bounds)` (fixed buckets), and `Summary` (count and sum, no quantiles). The catalog is not an exporter.
- **`core.metric_sources`** defines the `Source`, `Identity`, `Group`, and `Sample` capture types. Static owners with a typed `metric_source` declaration are bound by `DepHub.bindMetricSources`; capture reads live owner state into scratch without running DI or I/O. Fixed identities can be checked for duplicates at binding.
- **`core.metric_identity`** defines common `Labels` and `ClientIdSource`. Route metric declarations cannot redefine `client_name`, `client_id`, or `host`. See [runtime.md](./runtime.md#metrics-capture) for when the server binds and copies them. The old global V1 metrics registry is gone.

---

## Concurrency & Utilities (`src/utils/`)

- **`core.queue`** (`utils/queue.zig`):
  - **`StaticStrictWith(T, StrictOptions)`** / **`StaticStrict(T)`** / **`StaticStrictHeader(T, Header)`** (compat alias): Cache-line-padded, bounded lock-free Vyukov MPMC ring over caller-owned `buffer: []T` and `occupancy: []u32` (`Occupancy = u32`). Requires power-of-two `buffer.len <= 2^31`.
    - `StrictOptions`: `{ consumer_spin: u32 = 32, producer_spin: u32 = 0, lazy_wake: bool = true }`.
    - Methods: `init`, `push` (cancelable -> `!*T`), `pushUncancelable` (`*T`), `tryPush(io, data, timeout_ns)` (`error.WouldBlock` / `error.Canceled`), `tryPushMany(io, items, timeout_ns)` (all-or-nothing batch push), `pop`, `tryPop(io, timeout_ns) ?T`, `empty()`, `peek()`, `skip(io)`.
  - **`StaticLenient(T)`**: Mutex-locked ring buffer whose `push` evicts/returns oldest element `?T` when full; also `pushNoClobber` (`error.WouldBlock`), `pop`, `drain`, `peek`, `peekEnd`, `peekPtr`, `peekEndPtr`, `empty`, `skip`.
- **`core.sync`** (`utils/sync.zig`):
  - **`Semaphore(SemaphoreOptions)`** (`{ lazy_wake: bool = true, spin: u32 = 0, padded: bool = true }`): Futex-backed counting semaphore (`init`, `tryWait`, `tryWaitN`, `wait`, `waitUncancelable`, `waitTimeout`, `waitNTimeout`, `waitTimeoutNs`, `post`, `postN`, `WaitTimeoutError`).
  - **`FutexSemaphore`**: Unpadded, eager-wake `Semaphore(.{ .lazy_wake = false, .spin = 0, .padded = false })`.
  - **`RecursiveMutex`**: Re-entrant `Io.Mutex` (`init`, `lock`, `lockUncancelable`, `unlock`).
- **`core.config`** (`utils/config.zig`):
  - `BaseConfig`: Legacy AMQP-era base config (`server`, `credentials`, `user.id`, `config.{debug, recording_dir, recording_max_bytes, heartbeat_interval, polling_interval, timeout.toTimeval()}`).
  - `findConfigFile(ConfigType, alloc, io, environ, config_name) !?ConfigType`, `findConfigFileWithDefaults`, `_BaseNullable`, plus deprecated `Config(Extension)` and `findConfigToUpdate`.
- **`core.resolver`** (`utils/resolver.zig`):
  - `Resolver(Container)`: Dotted path resolver (`"a.b.c"`) supporting nested fields and DI-injected methods via `resolve(inj, path, container)`, `resolveRef(inj, path, container)`, `resolveType(path)`, `specifier(path)` (`"{}"`/`"{d}"`/`"{s}"`).
- **`core.owned`** (`utils/owned.zig`):
  - `deepDupe(alloc, val)`, `deepFree(alloc, val)`, `isOwnable(T)`: Comptime-checked, OOM-atomic recursive deep copier for queue-owned payloads. Rejects non-slice pointers, untagged unions, `std.json.Value`, and `std.mem.Allocator`.
- **`core.redact` & `core.Redacted`** (`utils/redact.zig`):
  - `Redacted(T)`: `{ value: T }`, comptime marker `kwev_redacted = true`, `Inner = T`, `init(v)`, `digest() Digest` (raw Blake3 for byte types; canonical ZON Blake3 otherwise), `kwevSerialize(s)` (writes `.{ .len = ..., .blake3 = "<64-hex>" }`; intentionally fails ZON roundtrip parse into `T`).
  - `Digest { len, blake3, hex() }`, `containsRedacted(T)`, `serialize(val, opts, w)`, `value(s, val, opts)` (also invokes custom `kwevSerialize` hooks on any container type).
- **`core.meta`** (`utils/meta.zig` + `utils/meta_compat.zig`):
  - Zig 0.17 `@typeInfo` SoA->AoS compat (`Field`, `fields`, `fieldsOf`, `EnumField`, `enumFields`, `enumFieldsOf`, `isExhaustive`, `Param`, `params`, `paramsOf`, `declNames`, `repeat`, `refAllDeclsRecursive`) plus `reverse`, `flatten`, `UIntShrink`, `shrinkInt`, `shrinkEnum`, `tagOf`, `firstOf`, `lastOf`, `count`, `EnumLiteral`/`enumLiteral`, `hasKey`, `arrayFromEnum`, `Bare`.
- **`core.shared`** (`utils/shared.zig`):
  - `DriverOptions`, `DriverBuilder(Driver, requires_config)` (enforces `key`, config presence, and `listen` <-> `jobs > 0` consistency).
  - `EmptyRoutes`, `EnumerateRoutes`, `UniteCallContext`, `RouteMap`, `MergeDeps`, `Mod`, `SetUnion`, `SetUnionEql`.
  - Dynamic templates (used by AMQP): `FreeTemplate`, `LinkedTemplate`, `DependantTemplate` (backed by `ArcSwap`, returns `*DTValue`), `ComptimeTemplate`.
- **`core.json`** (`utils/json.zig`):
  - `parseLenient(T, alloc, slice)`: Leaky strict-then-lenient JSON parse (retries with `ignore_unknown_fields = true`, `duplicate_field_behavior = .use_last` after logging a warning; expects an arena/scoped allocator).
- **`core.InternFmtCache`** (`utils/intern_fmt_cache.zig`): Keyed format-string interner (`init`, `deinit`, `intern`, `internFmt`, `internFmtWithLease` -> `Lease`, `willReintern`) hashing args via FNV-1a-64.
- **`core.arc`** (`utils/arc.zig`): `Arc(Data)`, `ArcCtx(Data, Ctx)`, and `ArcSwap(Data, Ctx)` (grace-ring value swapper over `StaticLenient`, requires `grace > 2`).
- **`core.pool`** (`utils/pool.zig`): `BicyclicBuffer(T, Ctx)` and `Pool(T, Ctx)` (semaphore-throttled resource pool with `initBuffer`, `initPreheated`, `lease`, `release`, `cancel`, `deinit`).
- **`core.recorder` & `core.reader`** (`utils/recorder.zig`, `utils/reader.zig`; format in `utils/KWRC.md`): Binary `"KWRC"` recordings. `Recorder(Ops)` writes only v4 (header with driver name; framed little-endian records: `u32` length, `u16` op, length-prefixed correlation id, fields, CRC-32C) via `init(io, alloc, writer, driver)`, `begin(op, correlation)`/`str`/`strOpt`/`int`/`intOpt`/`end`, `deinit`. `Reader(Ops)` reads v1-v4 (`header` picks the encoding; `next()` returns `{ op, correlation }` or null, skips unknown v4 ops by length, checks CRCs), bounds-checked `ReadError = error{ TruncatedRecording, InvalidRecording }`, `checkpoint`/`restore`, `str`/`strOpt`/`int`/`intOpt`.
- **`core.test_client`** (`utils/test_client.zig`): what KWSPEC test-client builds share (KWRC.md "Test clients"). `env_prefix` (`KW_TEST_CLIENT_`), `control_env` (`KW_TEST_CONTROL`), `envName(buf, key)`, `fromEnviron(environ, name)` / `parseFds("<read>,<write>")` -> `[2]File` (`error.TestClientFdsMissing` / `InvalidTestClientFds`), `handleValue`/`fdsValue`, `FrameStream` (`init(io, file)`, `header(driver)` -> `UnexpectedDriver`/`EndOfStream`, `next(alloc)` -> one whole v4 frame, null at a clean end, `TruncatedRecording` mid-record), `frameReader(Ops, frame, alloc)` (a v4 `Reader` over one frame), `testPipe()` (blocking pipe pair; Windows `SYNCHRONOUS_NONALERT`, cancelable reads; tests only).

---

## File Map (`packages/core/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-core` & `kw-core-schema` modules, `"schema-dir"` lazy path, `check`/`test`/`test-tsan`/`fmt`/`docs`/`ztl-*` steps
- `schema/core.ztl`, `zettel.lock` — Core Zettel schemas (`user`, `client` v1/v2) and wire-layout lockfile
- `src/root.zig` — Public module re-exports
- `src/codec.zig` — `core.codec`: ZPack/JSON encoding, decoding by content type, `negotiate` for an `Accept` header ([amqp.md](./amqp.md) § Payload Codec)
- `src/driver.zig`, `src/lifecycle.zig`, `src/scheduler.zig` — `Drivers` registry, `AssertDriver`, lifecycle routes, `InternalDriver` & `InternalSchedulerShim`
- `src/event.zig`, `src/correlation.zig`, `src/io_ctx.zig`, `src/schema_companion.zig` — Event model, 256-bit `CorrelationID`, `IoCtx`/`EnvCtx`, transport & schema companions
- `src/dep.zig`, `src/dep/{analyser,container,ctx,hub,map,scope}.zig` — Comptime-verified DI system and `Scope` RAII helper
- `src/mem/{mem,persistent_allocator,pool_allocator}.zig` — `PersistentAllocator`/`TaggedAllocator`, lock-free `PoolAllocator`, `ScopedAllocator`
- `src/{route_metric_bindings,metric_identity,metric_sources}.zig` — Typed instruments, route bindings, and capture contracts
- `src/utils/{arc,config,intern_fmt_cache,json,meta,meta_compat,owned,pool,queue,reader,recorder,redact,resolver,shared,sync,test_client}.zig` — Core runtime/comptime utilities
- `src/queue_bench.zig`, `src/tsan_pool.zig` — Queue benchmark executable and `PoolAllocator` TSan test root

## Related Packages
- [runtime.md](./runtime.md) — `Server` loop and default DI helpers built on `kw-core`
- [zettel.md](./zettel.md) — Compiles `schema/core.ztl` into `kw-core-schema`
- [template.md](./template.md) — Implements the `AssertDriver` contract
