# runtime (`packages/runtime`)

- **Module**: `@import("kwatcher")` (`.zon`: `.kwatcher`, v0.2.0, Zig >= 0.17.0)
- **Layer**: 3 (Core Consumers & Transport)
- **Build Options**: `.metrics` (`bool`, default `false`; forwarded to `kw-core` and `kw-kwev`, exposed internally as `build_config.{ enable_metrics, metrics_package = "runtime" }`), `.test-client` (`bool`, default `false`: the KWSPEC control channel, `build_config.test_client`, read only by `src/control.zig`), `.lib` (`bool`, default `all`), `.all` (`bool`, default `false`)
- **Build Steps**: `test` runs the unit tests in **both** builds whatever `-Dtest-client` says
- **Dependencies**: `kw-core`, `kw-kwev` (sibling-or-vendored via `kwDependency`), `klib`

Generic runtime engine assembled by the consumer app (nothing in `packages/` depends on it): event-loop `Server`, default DI helpers, and driver-agnostic route middleware.

---

## Exports (`src/root.zig`)

- `kwatcher.server` (`src/server.zig`) — `Root`, `Config`, `Server`
- `kwatcher.default` (`src/default.zig`) — `Static`, `default`, `withDefault`, `bindDefault`, `PlaceholderClientInfo`, `defaultClientInfo`, `clientInfo`, `ResolvedConfig`, `ResolvedKeyedConfig`, `defaultConfig`, `defaultKeyedConfig`, `config`, `configKeyed`
- `kwatcher.allocator_metrics` (`src/allocator_metrics.zig`) — named allocator sources and snapshots
- `kwatcher.control` (`src/control.zig`) — the KWSPEC control channel (below)
- `kwatcher.middleware`:
  - `latency` (`src/middleware/latency.zig` -> `WithLatency`)
  - `enable_if` (`src/middleware/enable.zig` -> `EnableIf`)

---

## Server (`kwatcher.server` -> `src/server.zig`)

### Configuration (`server.Config`)
- `Config = struct { kwev: struct { base_dir: []const u8 = "." } = .{} };`
- Register via `.with(.all, kwatcher.default.config(kwatcher.server.Config, "server"), allocator)`. When unregistered, falls back to `"."`.
- Resolved during `init()` via a throwaway `.internal` `.scoped` compile using a 64 KiB stack `FixedBufferAllocator` (logs a warning and falls back to `"."` if compile/prepare fails).

### Type & DI Augmentation (`Server(comptime _Deps: type, comptime D: core.driver.Drivers)`)
- Comptime-extends `_Deps` on `.all` (in registration order) with:
  1. `*core.IoCtx` (`std.Io`)
  2. `*core.EnvCtx` (`*const std.process.Environ.Map`)
  3. `*S` for every `S` in `D.SchedulerCtx()`
  4. `*core.scheduler.BridgeShimCtx(InternalScheduler)` (bridging the `.internal` driver's scheduler)
- Runs `Deps.verify()` at comptime.

### Lifecycle, Queue, Workers & `kwev` Recording
- **`init(io, environ, alloc: TaggedAllocator, context: _Deps, consumers: u8) !Self`**:
  - Captures `run_stamp = std.Io.Clock.real.now(io).toMilliseconds()` and ensures `kwev_base_dir` exists (`cwd().createDirPath`).
  - Stages `{kwev_base_dir}/{run_stamp}-static.kwev.part` (512 KiB buffer; 256-byte path buffer), inscribes driver/event metadata via `kwev.inscribe(&f, D)`, finalizes, and atomically renames to `{run_stamp}-static.kwev`.
  - Allocates a fixed **1024-slot** `core.queue.StaticStrict(E)` (16-byte aligned buffer + occupancy array via `alloc.allocatorFor("queue")`) and a `di_allocator = alloc.suballocator("di")`.
- **`deinit()`**:
  - Frees queue buffers, calls `deps.deinit(di_allocator)`, and deinits every driver handler only if `bound == true` (safe on failed startup). Note: schedulers are not yet deinited (`TODO`).
- **`start() !void`**:
  1. **`bind()`**: Registers `&io_ctx` and `&env_ctx`, binds metrics sources when enabled, initializes handlers via `D.initAll` with the augmented dependencies, binds each handler to `&queue`, and registers schedulers plus `&shim_ctx`. A release store to `bound` publishes the finished bindings to collectors.
  2. Pushes `.start` (`.internal.start`) via `pushUncancelable` onto the empty queue (guaranteed first-in-queue, not a barrier against listeners).
  3. Spawns `watch()` as a `std.Io.concurrent` task (each driver gets its own `watch` call in a `std.Io.Group` with suballocator `<kind>:<key>:watch`), runs `begin()` (`consumers` `concurrent` worker tasks in a `std.Io.Group`), and awaits `watch`.
- **Consumer Workers (`run` / `handle` / `drain`)**:
  - Each worker compiles/prepares one `.scoped` `DepCtx` per driver in a stack FBA (`D.drivers.len * 16 * 1024` bytes) and pins a `kwev.recorder.Recorder` (256 KiB buffer, keyed by `std.Thread.getCurrentId()`, linked to `{run_stamp}-static.kwev`).
  - **Special internal events**:
    - `.noop`: debug-logged and ignored.
    - `.shutdown`: runs `dispatchEnd` (executes `internal` handler's `runEnd` on the consumer thread while drivers are still live so `END` routes can publish; logs & swallows errors; records `.shutdown`), then calls `stop()`.
    - `.shutdownImminent`: enters `drain()` (`tryPop` with 5ms timeout until empty; re-pushes any `.shutdownImminent` popped while draining so sibling workers also exit).
    - `.record`: pure transport for relayed events (e.g., `action.callImmediate`); appends `*E` to the recorder and destroys it with `payload.allocator.destroy(ev)`. Runs during drain too.
  - **Driver events (`inline else`)**:
    - Actualizes scoped DI, calls `inj_ctx.clearOperation()`, copies `event.properties` into scoped `*core.event.Properties`, and invokes `H.handle`.
    - `error.Canceled` (including optional route `null` returns) is treated as a normal outcome: debug-logged, recorded with stamped properties, and not propagated.
    - Handler errors still copy back stamped `properties` and record the event before logging `Failure`.
    - If a payload struct declares `release`, `payload.release()` is called in `defer` after dispatch and recording.
- **`stop() void`**:
  - Atomically stores `should_run = false` (`.release`), calls `handler.stop()` on every driver, and pushes `consumers` `.shutdownImminent` poison pills via `pushUncancelable`.
  - **Gotcha**: `Server` has no built-in POSIX signal handling — shutdown is triggered either by a `.shutdown` event (e.g. from `kw-signal` or internal scheduler) or by calling `stop()` directly. Calling `stop()` directly skips `dispatchEnd` (`END` routes only run on `.shutdown`).

---

## Control Channel (`kwatcher.control`, `-Dtest-client`; KWSPEC design §5.4)

- `control.Endpoint` is the swap: `Live` (test client) or `Absent` (production: nothing; the environment is not read). `Server.init` opens it **first**: a test-client build without `KW_TEST_CONTROL=<read>,<write>` fails with `error.TestClientFdsMissing` before writing anything. `start()` serves calls on an `io.concurrent` task of its own once the handlers are bound, canceled when `start` returns; `deinit` closes the fds.
- Framing (tabled in core's `KWRC.md`, "control"): KWRC v4 recordings naming the driver `control`; the harness's `call` (name, `u32` count + `str` arguments; correlation = the RPC's), the SUT's `reply` (answering span `u64`, outcome `str`, `u32` count + `str` values; the call's correlation id), one per call, in order. A new RPC is a new name (no format change); an unknown name answers `unknown-rpc`; a wrong argument count, more than `max_args` (16) or an unset/foreign-width correlation id answers `bad-arguments`.
- `inject DRIVER EVENT` -> **`Server.inject(driver, event, correlation)`**: the mount whose key is DRIVER handles it with its handler's `inject(event, correlation) !void` (cron has one); no such mount, or no `inject`, is `error.UnknownEvent`. Outcomes: `ok`, `unknown-event` (`error.UnknownEvent`), `backpressure` (`error.QueueFull`), `failed` + the error's name.
- `control.Harness` (tests) plays the harness on pipes (`init`, `fdsValue`, `send`, `reply`, `call`, `inject`); unit tests serve a fake target with `control.Channel`.

---

## Metrics Capture

- **`server.snapshotMetrics(scratch) !?MetricsSnapshot`** collects `routes`, `drivers`, `allocators`, and `components` without draining counters, or returns `null` with metrics disabled. Keep the server and owners alive through collection, use scratch outside measured allocators, and call `snapshot.deinit(scratch)` with the same allocator.
- **`snapshot.labels`** supplies `client_name` from the driver registry, `host` from startup hostname detection, and one copied `client_id` for the whole capture. The server resolves optional `core.metric_identity.ClientIdSource` after registering I/O and environment; [client registration](./protocol.md) provides the temporary or assigned ID. Missing values use `unknown`. Before binding completes, only allocator values are collected and `client_id` is `unknown`.
- **Driver metrics**: A handler's `snapshotDriverMetrics()` supplies native non-route values. The server associates each snapshot with the registry mount key as `driver`, including AMQP transport, recordings, and replay. `components` holds captures from opted-in static owners such as memory and file caches.
- **Allocator metrics**: Call `server.bindAllocatorMetrics(sources)` before startup with stable named `PersistentAllocator` or `PoolAllocator` owner pointers. Aliases and duplicate `(type, allocator)` names are rejected. Values carry `allocator` and `type` (`persistent` or `pooled`), plus the full `tag` when attributed. Owner-wide values omit `tag`; pool usage covers completed recycle/reset intervals only.
- **Export boundary**: These are in-process snapshots, not a Prometheus or OpenMetrics encoder or endpoint. Any exporter must apply the shared identity labels to every emitted series.

---

## Default DI Helpers (`kwatcher.default` -> `src/default.zig`)

- **`withDefault(&config, clinfo)`** (and low-level **`default(category, io, dephub, allocator, conf, clinfo)`**):
  - Registers `.Static(category, *Static(Config, clinfo))` (validates `@TypeOf(conf) == *Config` at comptime) and `.Scoped(category, Scoped)`.
  - `Static(Config, clinfo)` exposes `pub const client = clinfo`, `pool: PoolAllocator`, `base_client_info: schema.Client.V1`, `config: Config`, and `userInfoFac` (lazily creates `*schema.UserInfo` under `"kwatcher:static:default"`).
  - `Scoped` leases `mem.ScopedAllocator` from `*PoolAllocator` (returned in `deconstruct`), holds `core.event.Properties`, and provides `routeAllocator(inj, persistent) !mem.TaggedAllocator`:
    - Returns `persistent.suballocator("")` when `enable_metrics == false`.
    - When `enable_metrics == true`, requires `inj.operation` (errors with `error.RouteNotAttributed` if unset); tags `"kwatcher:runtime:<hex id>"` when `operation.name == "runtime"`, else `operation.tag` (`<kind>:<key>:<route>`).
- **`bindDefault(deps, category, &context)`** registers the same default dependencies on an explicit `Static(Config, clinfo)` owner, allowing the app to bind `&context.pool` as an allocator metrics source.
- **`clientInfo(clinfo)`** (`defaultClientInfo`, `PlaceholderClientInfo`):
  - Fallback `schema.ClientInfo` factory returning `.{ .id = "unknown", .name = clinfo.name, .version = clinfo.version }`. Last-one-wins: register before `protocol.client_registration` or any overriding provider.
- **`config(OurConfig, "dot.path")`** (`defaultConfig`, `ResolvedConfig`) & **`configKeyed(key, OurConfig, "dot.path")`** (`defaultKeyedConfig`, `ResolvedKeyedConfig`):
  - Comptime-verifies `core.resolver.Resolver(Config).resolveType(path) == OurConfig` and exposes `*OurConfig` or `core.mem.Keyed(*OurConfig, key)`.
- **Gotcha**: `default`, `defaultClientInfo`, `defaultConfig`, and `defaultKeyedConfig` store their backing instances (and `default`'s `ArenaAllocator(page_allocator)`) in comptime-specialized static locals (`fixme_move_elsewhere_cache`), ignoring the passed `TaggedAllocator`.

---

## Runtime Middleware (`kwatcher.middleware`)

- **`enable_if(comptime cond: bool, comptime routes: []const type) []const type`** (`EnableIf`, `src/middleware/enable.zig`):
  - Returns `routes` if `routes.len == 0 or cond`, else `&.{}`.
- **`latency(comptime routes: []const type) []const type`** (`WithLatency`, `src/middleware/latency.zig`):
  - Attaches `kwatcher_route_handler_duration_nanoseconds` through [typed route metrics](./core.md#typed-metrics) on HTTP and Action routes. It measures the composed handler call (including errors, excluding queue wait and outside driver work) on `std.Io.Clock.awake`. Neither driver needs to know which middleware defines it.

---

## File Map (`packages/runtime/`)

- `build.zig`, `build.zig.zon` — Exposes `kwatcher` module (`v0.2.0`), `check`/`test`/`fmt`/`docs` steps, `build_config` options, sibling-or-vendored `kw_core`/`kw_kwev` + `klib`
- `src/root.zig` — Re-exports `server`, `default`, `allocator_metrics`, `middleware` (`latency`, `enable_if`)
- `src/server.zig` — `Root`, `Config`, `Server` (DI binding, 1024-slot MPMC queue, worker/watch groups, lifecycle/shutdown, `kwev` static + per-worker recording, control channel + `inject`)
- `src/control.zig` — `Endpoint` (`Live`/`Absent`), `Channel`, `Ops`, `Outcome`, `writeCall`/`writeReply`, `Harness`/`Reply` (tests)
- `src/default.zig` — `Static`, `default`/`withDefault`, `PlaceholderClientInfo`/`clientInfo`, `ResolvedConfig`/`config`, `ResolvedKeyedConfig`/`configKeyed`, unit tests
- `src/allocator_metrics.zig` — Named allocator source binding and capture
- `src/middleware/latency.zig` — Typed handler latency instrument and route attachment
- `src/middleware/enable.zig` — `EnableIf` conditional comptime route filter

## Related Packages
- [core.md](./core.md) — `Drivers`, `DependencyContainer`, `BridgeShimCtx`, `StaticStrict` queue, `PoolAllocator`, `TaggedAllocator`, `Resolver`
- [kwev.md](./kwev.md) — `KWEV`, `inscribe`, and per-worker `recorder.Recorder` driven by `Server`
- [signal.md](./signal.md) — Emits `.shutdown` events on POSIX signals (`Server` itself does not install signal handlers)
- [app-wiring.md](../guides/app-wiring.md) — Root `src/main.zig` assembly
