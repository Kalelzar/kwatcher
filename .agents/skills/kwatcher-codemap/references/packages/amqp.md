# amqp (`packages/amqp`)

- **Module**: `@import("kw-amqp")` (`.zon`: `.kw_amqp`, v0.2.0)
- **Layer**: 2 (Generators, Protocols & Domain Drivers)
- **Build Options**: `.metrics` (`bool`, default `false` — emits `build_config` with `enable_metrics`, `metrics_package = "amqp"`), `.test-client` (`bool`, default `false` — the `test_client_option` module, read only by `src/client/base_client.zig`: every mount's pool makes KWSPEC test clients), `.lib`, `.all`. `zig build test` runs the unit tests in both builds (`test` and `test-client`) whatever `-Dtest-client` says.
- **Internal Dependencies**: `kw-core`, `kw-cache` (plus `klib` and vendored `zamqp` / `rabbitmq-c`)
- **Driver Kind**: `.amqp` (`shared.DriverBuilder(DriverBuilder, true)` — **requires** `.config("<path>")`; `ConfigType = core.config.BaseConfig`)

AMQP 0-9-1 pub/sub driver with comptime exchange/routing-key interpolation, ZPack/JSON payload negotiation, circuit-breaker failover, and disk-backed durable publish recording & replay.

---

## Route Syntax & Handlers (`src/template.zig`, `src/amqp.zig`)

`amqp.From(Container, Context)` iterates `std.meta.declarations(Container)`, skips non-function decls, and parses each `pub fn` name. Use `amqp.RouteParser(Context).parseAs(template, handler_fn)` when constructing routes from `comptimePrint`-computed strings.

```
publish[!]:<event> <exchange>/<routing_key>
consume:<event> <exchange>/<binding_key>[/<queue_name>]
reply:<event> <exchange>/<binding_key>[/<queue_name>]
provide:<event> <exchange>/<binding_key>[/<queue_name>]
unrouted:<publish_event>
rejected:<publish_event>
```

- **Modifiers & parser gotchas**:
  - `!` (`norecord`) is **only accepted on `publish`** (`parseConsume` used by `consume`/`reply`/`provide` rejects `!` at comptime).
  - Optional `/<queue_name>` is parsed and stored in `RouteBase.meta.queue`, **but `watch_inner` currently always passes `null` to `client.bind`** (creating an ephemeral exclusive auto-delete queue).
  - `{field.path}` interpolates against `Context` via `core.resolver.Resolver` (disallowed in `<event>`). `publish` uses `shared.FreeTemplate` (adds `*InternFmtCache, Context` to route `Dependencies`); `consume`/`reply`/`provide` use `shared.DependantTemplate` (adds `mem.TaggedAllocator, Context` and dynamically unbinds/rebinds when `DTValue` invariant changes).
  - **Scanner gotcha**: Method keywords (`publish`, `consume`, `reply`, `provide`, `unrouted`, `rejected`, case-insensitive) are matched without word-boundary checks, so identifiers cannot start with them.
- **Handler signatures**:
  - **`publish`**: First param is `CallContext` **only if it is a tuple struct** (`@typeInfo(T).@"struct".is_tuple == true`, else `CallContext = struct {}` and first param is DI); remaining params resolved via `inj.require(T)` (`anytype` rejected). Returns `T`, `!T`, `?T`, or `!?T`, where `T` is a bare payload or `Message(S)` (struct with `schema` and `options: core.schema.ConfigurableMessageOptions` supporting `reply_to`, `correlation_id`, `expiration`, `encoding`). Returning `null` yields `error.Canceled` (propagated out of `handle`). Implicitly adds `mem.ScopedAllocator` to route `Dependencies`.
  - **`consume`**: Must take `>= 1` param; first param is the decoded incoming schema (**must have `schema_name` and `schema_version` fields**), remaining params are DI. Returns `void` or `!void`.
  - **`reply`**: Same schema first-param constraint + DI; returns `T`, `!T`, `?T`, or `!?T` (bare or `Message(S)`). **Returning `null` (`error.Canceled`) is caught in `dispatchConsume` and treated as a silent decline** (no reply sent, no error). Replies route to incoming `basic_properties.reply_to` (falling back to incoming `routing_key`), preserve `correlation_id` if unset, and publish with `norecord = false`.
  - **`provide`**: Same schema first-param constraint + DI; returns an invariant tuple `I` (or `!I`; non-tuples fail at comptime). Clones the incoming message via ZON (into a **4096-byte stack buffer** — larger payloads fail) into `*core.mem.PoolAllocator`, and caches `amqp.Provided(CallContext)` in `cache.Cache(Provided(CallContext))` keyed by `I`. Driver exposes `ProviderRoutes`, `Provides`, and `DependencyContext` (registers static memory caches with key `.todo`).
  - **`unrouted`**: Matches broker-returned (`BASIC_RETURN`) messages whose `x-publisher-key` header equals `<publish_event>` (works for `publish` routes and `publishRaw`). Same schema first-param constraint + DI; returns `void` or `!void`.
  - **`rejected`**: Consumes the mount's own dead letters (expired, or their handler failed) of `<publish_event>`, matched by the broker on the `x-origin` and `x-publisher-key` headers. Built by `withConsumer` like `consume` (same params, `Delivery` too; `recv` event), but `R.id` and the consumer tag are `<event>.rejected`, `meta.exchange` is `"kw.grave"` and `meta.routing_key` is empty. Only the first job binds it. Only ephemeral queues dead-letter. A plain `consume:... kw.grave/...` still gets every application's.
- **Capabilities & Metadata**: `CapabilityType = enum { method, routing_key, exchange }`. `RouteBase` supports `swap`, `wrap`, `requires`, `satisfies`, `mod`, `query`, and exposes `meta: amqp.Meta` (used by `docgen-amqp`).

---

## Payload Codec (`packages/core/src/codec.zig`, `core.codec`, also exported as `amqp.codec`)

- **`encodePayload(value, alloc, override: ?schema.Encoding) !EncodedPayload`**: Structurally probes `@hasDecl(T, "pack")` (no `zettel` dependency). Defaults to `.zpack` (`application/zpack`) when supported, else `.json` (`application/json`). Requesting `.zpack` on a non-zpack type warns and degrades to JSON.
- **`decodePayload(T, gpa, body, content_type: ?[]const u8) !Decoded(T)`**: Strips `;...` parameters. Dispatches `application/json` -> `core.json.parseLenient`, `application/zpack` -> `T.unpackCompatBytes` (preferred) or `T.unpackBytes` (or `error.UnsupportedContentType` if `T` has neither). Missing/unknown content types sniff `"ZPCK"` magic if `T` is zpack-decodable, else fall back to lenient JSON. Caller must `decoded.deinit()`.

---

## Driver, Builder & Scheduler (`src/amqp.zig`)

- **Builder**: `amqp.Driver.new(.amqp).config("driver.amqp").listen(true).jobs(N).routes(routes).build()`
  - `.config(...)` is required (`has_config = true`); `listen(true)` requires `jobs >= 1`, `listen(false)` requires `jobs == 0`. `ErrorHandler` is accepted by `DriverBuilder` but ignored.
  - Reserves **6 event IDs** (`EventType = enum(u12)`): `send` (`= block_start`), `recv`, `unrouted`, `replay`, `raw`, `send_owned` -> global `<key>_send`, `<key>_recv`, `<key>_unrouted`, `<key>_replay`, `<key>_raw`, `<key>_send_owned`.
  - `RouteKeys` enumerates `ConsRoutes ++ PubRoutes ++ .{ ReplayRoute, RawRoute }` (`"replay"` and `"raw"` are internal pseudo-routes excluded from `Routes`/docgen).
  - `Dependencies` merges `Routes ++ .{ReplayRoute}` plus `Client` and `*core.mem.PersistentAllocator`. (`ReplayRoute` requires `Client`, `*BreakerRegistry`, `*core.config.BaseConfig`, `mem.TaggedAllocator`.)
  - **Consumer loop (`watch` / `watch_inner`)**: Spawns `jobs` concurrent loops via `group.concurrent`. Retries DI scope actualization every 500 ms (`stop()` broadcasts `cond`). Polls `client.consume(1s)`; rejects with `requeue = true` if queue push fails, settles a message after its handler (`src/settlement.zig`): ack when it returns, reject when it fails, back to the queue for anybody with `error.Requeue`, and panics on unknown `consumer_tag`. After `publish`/`publishRawEvent`, `handleReturns` polls `client.getReturns(0)` and pushes `_unrouted` (`catch unreachable` on full queue).
- **Scheduler (`Scheduler(.amqp)`)**:
  - **`publish(data: PublishData, extra: struct { inj: ?*dep.DepCtx = null }) !void`**: Enqueues `<key>_send` (1 ms timeout). Slices in `data` must outlive dispatch. **Panics on `error.WouldBlock`** (`@panic("Preemptive execution is not implemented!")`).
  - **`publishLater(data: PublishData, extra: struct { inj: ?*dep.DepCtx = null }) !E`**: Constructs `<key>_send` without enqueueing.
  - **`publishOwned(data: PublishData, extra: struct { inj: *dep.DepCtx }) !void`**: `inj` is **required**. Deep-copies `data` via `core.owned.deepDupe` using persistent allocator tagged `"amqp:<key>:owned"` (all publish routes' `CallContext` must satisfy `core.owned.isOwnable`), enqueues `<key>_send_owned`; runtime calls `OwnedPublishData.release()` after recording. Returns **`error.QueueFull`** (no panic) on full queue and frees copies.
  - **`publishRaw(args: RawArgs, comptime publisher_key: []const u8, extra: struct { inj: *dep.DepCtx }) !void`**: `inj` is **required**. `RawArgs = .{ .exchange, .routing_key, .body, .norecord = false, .encoding = .json }`. Rejects names `> 255` bytes with `error.NameTooLong`; copies slices into `"amqp:<key>:raw"`; returns **`error.QueueFull`** on full queue; runtime releases after recording. `RawData.write` logs metadata + `body_len` only (never `body`).
  - **`replay(extra: struct { inj: ?*dep.DepCtx = null }) !void`**: Enqueues `<key>_replay`; drops with a warning on `error.WouldBlock`.
- **Library Shims**: `AmqpSchedulerShim(Routes)`, `SchedulerBridge(Shim, RealScheduler)`, `BridgeShimCtx(Shim, RealScheduler)` erase the full app scheduler type for reusable libraries (`protocol`).

---

## Client Stack, Pool & DI (`src/client/`, `src/amqp/`)

- **`Client` (`src/client/client.zig`, exported as `amqp.Client` / `amqp.clients`)**: VTable interface (`id`, `connect`, `disconnect`, `openChannel`, `closeChannel`, `declareEphemeralQueue`, `declareDurableQueue`, `bind`, `unbind`, `consume`, `getReturns`, `publish`, `ack`, `reject`, `reset`), plus `Response` (`.incoming: MessageResponse`, `.returned: ReturnedMessage`), `Properties`, `ChannelOpts`, `BindOpts`. Re-exports `Amqp`, `Logging`, `DurableCache`, `CircuitBreaker`, `BreakerRegistry`, `factory`, `Test`.
- **Client factories (`src/client/{factory,base_client}.zig`)**: A pool's clients come from a `factory.Factory` (`make(name) !Member`, `deinit`); a `Member` is `{ client, connected(ptr) bool, destroy(ptr) }`, so nothing above the factory knows the concrete client. `factory.Mount = { key, configuration: *BaseConfig, environ, origin, metrics }` (`origin`: the app's `core.Origin` or null for a random one, shared by the mount's clients); `ForMount = fn (io, allocator, Mount) anyerror!Factory`. `base_client.forMount` is the swap: inside its body it picks `test_client.forMount` (`-Dtest-client`) or `amqp_client.forMount`, so the wiring gets the same constructor in both builds.
- **Test client (`src/client/test_client.zig`, `amqp.Client.Test`)**: KWSPEC's AMQP test client (design §8.1, §8.5, §9.3), below the breaker and the durable fallback. One `Peer` per mount on the fds of `KW_TEST_CLIENT_<KEY>=<read>,<write>` (missing: `error.TestClientFdsMissing` from `forMount`), shared by the pool's `TestClient`s; KWRC v4 records both ways (`src/recording/test_records.zig`: `Record`, `write`, `next`, `RecordStream`, `Received`). Broker RPCs (`open_channel`..`publish`; connecting writes `open_channel` for `__rpc`/`__publish`/`__consume`) wait for the harness's `ack` (tag = the record's span), `error` or, for a publish, `return` (queued for the publishing client's `getReturns`/`consume` before the publish returns; a `return` answering no waiting call is dropped); `ack`/`nack` (consumer settle) don't wait and carry the `deliver`'s correlation id. `error` refused/timeout and no answer within `config.timeout` → `error.Disconnected` + disconnected (the breaker counts it); `other` → `error.ChannelClosed`; harness stream ended → `error.TestHarnessClosed`. `deliver` goes to a client that bound its consumer tag. A message from a `deliver`/`return` carries the record's correlation id as `trace` (`Client.MessageResponse.trace`/`ReturnedMessage.trace`, unset from the real client); the driver admits it with `eventProperties()`, which puts it over the AMQP `correlation_id` property. Test helpers: `TestHarness` (`init`, `factory(timeout_ns)`, `fdsValue`, `next`/`expect(op)`, `ack`, `fail`, `returnPublish`, `send`, `acceptConnect`), `testPipe`. Test-client builds don't count the real client's broker metrics.
- **`AmqpClient` (`src/client/amqp_client.zig`)**: AMQP 0-9-1 client via `zamqp`. Connects to vhost `"/"` (SASL PLAIN, `heartbeat = 0`), opens channels `__rpc`, `__publish`, `__consume` (`basic_qos` prefetch `200`), and declares durable headers exchange `"kw.grave"` (set as `x-dead-letter-exchange` on ephemeral queues). Publishes with `delivery_mode = 2`, `mandatory = true`, `x-publisher-key` and `x-origin` headers. `bind` with `BindOpts.own` matches both (`x-match: all-with-x`, as RabbitMQ ignores `x-` arguments otherwise; needs 3.10). Maps transport/socket/timeout errors to `error.Disconnected` and tears down the connection. **Gotcha**: `dupeProperties` returns `error.UnsupportedAmqpHeader` for non-bytes header values.
- **`CircuitBreakingClient` & `BreakerRegistry` (`src/client/{circuit_breaker_client,breaker_registry}.zig`)**: States `.closed` -> `.open` -> `.half_open` (hardcoded defaults: `failure_threshold = 3`, `recovery_timeout_ms = 30000`, `half_open_max_calls = 3`). Only `error.Disconnected` trips the breaker and retries the op on `fallback_client` (logged as a warning; other errors are logged as errors and passed on). The fallback is connected only when the breaker opens or a main `connect` fails, so a failed op before that fails with the fallback's `error.InvalidState`. `BreakerRegistry` tracks one persistent breaker per `primary.id()` and exposes `breakerOf(client)`.
- **`DurableCacheClient` (`src/client/durable_cache_client.zig`)**: Fallback `Client` recording AMQP ops as KWRC v4 via `core.recorder.Recorder(Ops)`, each record carrying its causing correlation id (`ChannelOpts`/`BindOpts.correlation`, set by the driver's publishes; calls without one get a new root id), to `<recording_dir>/<unix_ts>_<dcc_id>.rcd.part`, flushing every op, rotating at `config.recording_max_bytes`, and renaming `.part` -> `.rcd` on `disconnect`/rotation. Skips publishes with `norecord = true` and binds with `own = true`. `DurableCacheClient.Registry` keys instances by `primary_id`.
- **`LoggingClient` (`src/client/logging_client.zig`)**: Standalone mock/test `Client` writing operation traces to `*std.Io.Writer` (not part of the production client stack).
- **`Pool` (`src/amqp/pool.zig`, exported as `amqp.Pool`)**: Preheated `core.pool.Pool(Client, AmqpClientContext)` over the `[]Member` its `Factory` made (`"amqp-0"`, ...; `init(io, allocator, factory, size, timeout_ns)` takes over the factory, freeing it and the clients made so far on failure). `isConnected(client)` asks the member; `lease()` pre-connects; `leaseNow()` does not; `release()` calls `c.reset()`.
- **DI (`src/amqp/default.zig`, exported as `amqp.default`, `amqp.defaultFor`)**:
  - `.with(.amqp, amqp.defaultFor(drivers.drivers, RouteContext), allocator)` reads `config_path` from the registered driver, registers `Static` on the driver category (`*OurConfig`, `*Pool` with hardcoded size `4` / `1ms` lease timeout, its factory from `base_client.forMount` with the mount's key, config, `*const std.process.Environ.Map` (DI: the runtime's `EnvCtx`) and metrics, `*BreakerRegistry`, `*DurableCacheClient.Registry`, `*InternFmtCache`, and `Context` calling `deinit` if present), registers `Scoped` on the driver category (leases via `pool.leaseNow()`, wraps with `breakers.wrap(lease, caches.get(lease.id(), conf.*))`, connects through the breaker if `!pool.isConnected(lease)`, releases on `deconstruct`), and registers `*ReplayShimCtx` on `.all` to provide `ReplayShim` globally.

---

## Durable Recording & Replay (`src/recording/`, `src/replay/`)

- **`Ops` (`src/recording/ops.zig`)**: `unknown`, `open_channel`, `close_channel`, `declare_ephemeral_queue`, `declare_durable_queue`, `bind`, `unbind`, `publish` (the durable cache's), then the test client's `ack`, `nack`, `deliver`, `return`, `error` (replay refuses those as `UnsupportedOp`).
- **`ReplayManager` & `Player` (`src/recording/replay.zig`, exported as `amqp.replay`)**: Replays `*.rcd` files in `recording_dir` oldest-first (ignoring `.part`, `.bad`, `.checkpoint`, `.lock`). Claims files with exclusive `<name>.lock` (breaks stale locks `>= 5 min`). Supports v1, v2 (default `application/json`), v3 and v4 recordings (v4 must name driver `amqp`; each bind, unbind and publish record's correlation id is handed back as `BindOpts`/`ChannelOpts.correlation`; the other client calls take no id); remaps ephemeral queue / consumer-tag anchors. On `error.Disconnected`, writes an 8-byte byte offset to `<name>.checkpoint` for at-least-once resumption (corrupt checkpoints are dropped and replayed from 0). Corrupt recordings (`TruncatedRecording`, `InvalidRecording`, `InvalidCheckpoint`, `UnsupportedOp`) are quarantined to `<name>.bad`; completed recordings and checkpoints are deleted.
- **Timers & Shims (`src/replay/{shim,timers}.zig`)**:
  - Stitch `cron.From(amqp.Replay)` (`"amqp_replay 0 */15 * * * *"`) and `core.lifecycle.From(amqp.ReplayLifecycle)` (`"START @amqp-replay"`).
  - Both pull `ReplayShim` (auto-registered on `.all` by `defaultFor`) to trigger a `replay` event. `ReplayRoute` checks `breakers.breakerOf(client)` and skips unless `.closed`, then replays directly via `breaker.main_client`.

---

## Driver Metrics (`src/driver_metrics.zig`)

- `snapshotDriverMetrics()` reads a shared live source per mount. [Runtime capture](./runtime.md#metrics-capture) supplies `driver` from the registry mount key for all AMQP series, including recorder and replay values. Routing keys and file names are not metric labels.
- `kwatcher_amqp_publish_accepted_total` means the configured `Client.publish` returned success (raw, typed, or reply route). This is not a broker confirmation or proof of recording: a fallback may skip a `norecord` message. Broker sends, returns, delivery admission, acknowledgements, and consumer outcomes are counted separately.
- Topology counters describe successful broker operations. Durable recording and replay count fixed KWRC operation names and track failures, active recording bytes, resumptions, and replay duration. Use distinct `recording_dir` paths for mounts that must not replay one another's files.

---

## File Map (`packages/amqp/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-amqp` module, `check`/`test`/`fmt`/`docs` steps, path dependencies on `kw_core`/`kw_cache`, `klib` & vendored `zamqp`
- `src/amqp.zig` — Public module entrypoint: `kind`, `Driver`, `DriverBuilder`, `Method`, `From`, `RouteParser`, `RouteBase`, `Meta`, `CapabilityType`/`Capability`, `Provided`, `AmqpSchedulerShim`/`SchedulerBridge`/`BridgeShimCtx`, re-exports (`Client`/`clients`, `codec`, `default`, `defaultFor`, `Pool`, `replay`, `Replay*`)
- `src/template.zig` — Comptime route scanner & parser (`scan`, `Template`, `ValueExpr`, `{Publish,Consume,Reply,Provide,Rejected,Unrouted}Expr`)
- `src/amqp/default.zig` — `Static`, `Scoped`, `default`, `defaultFor` DI fixtures
- `src/amqp/pool.zig` — `ClientPool`, `AmqpClientContext`
- `src/client/client.zig` — `Client` vtable interface, `Response`, `MessageResponse`, `ReturnedMessage`, `Properties`, `ChannelOpts`, `BindOpts`
- `src/client/factory.zig`, `src/client/base_client.zig` — `Factory`/`Member`/`Mount`/`ForMount`; the `-Dtest-client` swap
- `src/client/amqp_client.zig` — Concrete `zamqp` / `rabbitmq-c` AMQP 0-9-1 client and its `forMount` factory
- `src/client/test_client.zig` — KWSPEC test client (`forMount`, `TestHarness`, `testPipe`)
- `src/client/circuit_breaker_client.zig`, `src/client/breaker_registry.zig` — `CircuitBreakingClient` & persistent per-client `BreakerRegistry`
- `src/client/durable_cache_client.zig` — Disk-recording fallback client & `Registry`
- `src/client/logging_client.zig` — Mock/test writer-backed `Client`
- `src/recording/ops.zig`, `src/recording/replay.zig` — `Ops` enum, `ReplayManager`, `Player`
- `src/recording/test_records.zig` — The test client's KWRC v4 records (both directions) and `RecordStream`
- `src/replay/shim.zig`, `src/replay/timers.zig` — `ReplayShim`/`ReplayBridge`/`ReplayShimCtx`, `Replay` (cron), `ReplayLifecycle` (lifecycle)
- `docs/{configuration,dependencies,driver,routes}.org` — Package documentation notes

## Related Packages
- [core.md](./core.md) — `shared.DriverBuilder`, `FreeTemplate`/`DependantTemplate`/`LinkedTemplate`, `core.owned`, `core.recorder`/`core.reader`, `core.schema`, `core.config.BaseConfig`
- [cache.md](./cache.md) — Backs `provide` route `DependencyContext` memory caches
- [protocol.md](./protocol.md) — Reusable AMQP protocols (`client_registration`, `secret`, `advisory`) using `AmqpSchedulerShim`
- [docgen-amqp.md](./docgen-amqp.md) — AsyncAPI 3.0.0 docgen backend reading `RouteBase.meta`
- [cron.md](./cron.md) — Drives periodic `amqp.Replay` flushes
