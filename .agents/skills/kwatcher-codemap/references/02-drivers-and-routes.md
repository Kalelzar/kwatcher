# Drivers & Route Reference

Every kwatcher driver follows the same comptime pipeline:
1. Declare route handlers/consts inside a container struct.
2. Parse with `<driver>.From(Container[, Context])`.
3. Compose slices (`++` or `core.meta.flatten`) and optional route-list middleware.
4. Build the driver with `<driver>.Driver.new(.key)[.config("path")].listen(bool).jobs(N).routes(...)[.error_handler(...)].build()`.
5. Register with `core.DriverRegistry.registerHandler(...)` and wire DI with `<driver>.defaultFor(...)` or `kwatcher.default.config(...)`.

---

## 1. HTTP Ingress (`packages/http` — `kw-http`, `packages/http-core` — `kw-http-core`)

### Route Syntax (`kw-http-core` grammar, `packages/http/src/template.zig`)
```
[provide ]VERB[!] /path/with/{capture}/{*wildcard}/[param]/[...spread] [@identifier]
```
- **Verbs**: `GET`, `POST`, `PUT`, `PATCH`, `DELETE`, `OPTIONS`, `HEAD`, `TRACE`, `CONNECT` (case-insensitive in grammar; uppercase by convention).
- **Modifiers**: `provide ` (caches response), `!` after verb (`norecord` metadata flag).
- **`@identifier`**: Route enum tag name (also used as template key in `kw-http-template`). Defaults to raw decl name if omitted.
- **Captures**: `{id}` (typed from `ctx.captures.id`), `{*rest}` (wildcard capture).
- **Parameters**: `[field]` or `[...spread]` (resolved from `Context` passed to `http.From(Routes, Context)`).

### Request & Response Types (`http.data` -> `packages/http/src/http/response.zig`)
- **Request context** (first parameter of route `pub fn`):
  - `http.data.Request(BodyTypeOrNull)` -> `{ request: *http.Request, response: *http.Response, body: BodyTypeOrNull }`
  - `http.data.Captured(BodyTypeOrNull, CapturesStruct)`
  - `http.data.FullRequest(BodyTypeOrNull, QueryStruct)`
  - `http.data.RequestWith(BodyTypeOrNull, QueryStruct, CapturesStruct)`
  - Or custom struct with any subset of `{ request: *http.Request, response: *http.Response, body: T, query: Q, captures: C }`.
- **Return types** (or `!ReturnType`, or `!?ReturnType` where `null` cancels as `error.Canceled`):
  - Plain Zig struct / slice / string (auto-serialized as JSON or text).
  - `http.data.Json(Result, &.{ .ok, .bad_request })` — union keyed by HTTP status (`200`/`.ok` -> `Result`; 4xx/5xx -> `http.data.ProblemDetails` RFC 7807). `.Extend(&.{...})` adds statuses.
  - `http.data.Html(Result, statuses)` — `text/html` marker (paired with `kw-http-template`).
  - `http.data.Many(T, &.{ Formatter1, Formatter2 })` — content-negotiated wrapper.
  - `http.data.File(...)` / `http.data.InternalFile(...)` / `http.data.Gzip(...)`.

### Driver, Middleware & DI
- **Config** (`http.Config`): `host` (`"127.0.0.1"`), `port` (`2000`), `unix_path`, `workers`, `io_workers`, `max_pipeline`, `enqueue_timeout_ms` (`5000`), `large_buffer_count`, `large_buffer_size`, `handoff_spin`, `request_block_size`, etc.
- **CORS middleware**: `http.middleware.cors(routes)` + DI `.with(.public, kwatcher.default.config(http.middleware.Cors.Config, "middleware.cors"), allocator)`.
- **Security metadata**: `http.security` (`SecurityRequirement`, wrapped by `auth_oidc.WithAuth`).
- **Error handler**: `.error_handler(http.DefaultErrorHandler)`.
- **DI**: `.with(.public, kwatcher.default.config(http.Config, "driver.public"), allocator)` (remember `Cors.Config` too if using `http.middleware.cors`).
- **Route metrics (prototype)**: `Driver.metrics_catalog` describes the final routes without needing traffic. `snapshotRouteMetrics()` returns the native HTTP response counts and any downstream route contributions in catalog order, or `null` without `-Dmetrics=true`. Response counts are by status class after response/error mapping, before transport; unmatched and pre-queue responses are not counted. No exporter is wired yet.

---

## 2. HTTP Egress Client (`packages/http-client` — `kw-http-client`)

One driver instance = one upstream `base_uri`. Uses a dedicated `.jobs(N)` worker pool so slow upstreams never stall global event consumers.

### Route Syntax (`packages/http-client/src/Route.zig` & `routes.zig`)
Routes are **`pub const` declarations** (NOT `pub fn`):
```
[PROVIDE ]VERB[!] /path/{capture}/[param]/[...spread] [@identifier]
```
Two forms:
1. **Simple route** (`undefined` value): declared type IS the expected 2xx response schema:
   ```zig
   pub const @"GET /health @health": HealthSnapshot = undefined;
   pub const @"PROVIDE GET /health @freshHealth": HealthSnapshot = undefined;
   ```
   `PROVIDE` caches the latest successful value, injectable anywhere as `client.Provided(HealthSnapshot)` (`.value`, `.fetched_at`).
2. **Operation struct**:
   ```zig
   pub const @"POST /api/v1/users @createUser" = struct {
       pub const Ctx = struct { body: CreateUserBody }; // optional: captures, query, body
       pub fn request(ctx: Ctx) CreateUserBody { ... }  // or return client.Request(Ctx, B) for per-req headers/timeout/base_uri
       pub fn ok(rctx: struct { body: UserResp }) void { ... }        // status / class (`success`, `redirect`, `client_error`, `server_error`) / `error` / `any`
       pub fn failed(rctx: struct { err: anyerror, attempts: u32 }) void { ... } // transport failure
   };
   ```
   Handler match precedence: exact status (`not_found`, `ok`, ...) -> class -> `error` -> `any`; `failed` handles transport errors.

### Codecs, Scheduler & DI (`src/codec.zig`, `src/driver.zig`, `src/default.zig`)
- **Codecs**: Plain `T` = `Json(T)`; `[]const u8` = raw bytes; `*std.Io.Reader` / `client.StreamBody` = streamed; `client.Json(T)`, `client.Raw("content/type")`, `client.OneOf(...)`, `client.HeaderView`.
- **Scheduler (`Scheduler(.my_client)`)**:
  - `request(.{ .createUser = ... }, .{ .inj = inj })` — async enqueue (drops with `error.WouldBlock` if queue full).
  - `requestLater(.{ ... }, .{ .inj = inj })` — returns `E` for cron/callback deferral.
  - `invoke(.getUser, .{ .captures = .{ .id = 1 } }, .{ .inj = inj })` — synchronous blocking call on caller's thread returning `R.Result` union, hopping correlation ID and relaying a kwev record.
- **DI**: `.with(.my_client, client.defaultFor(drivers.drivers, RouteContext), allocator)` (provides `Config`, pooled `StdTransport`, `RouteContext`, `ClientSchedulerShim`, and `PROVIDE` caches). Error handler: `client.DefaultErrorHandler`.

---

## 3. AMQP (`packages/amqp` — `kw-amqp`)

### Route Syntax (`packages/amqp/src/template.zig`)
```
publish[!]:<event> <exchange>/<routing_key>
consume[!]:<event> <exchange>/<binding_key>[/<queue_name>]
reply[!]:<event> <exchange>/<binding_key>[/<queue_name>]
provide[!]:<event> <exchange>/<binding_key>[/<queue_name>]
unrouted:<publish_event>
rejected:<consume_event>
```
- `{field.path}` interpolates against `Context` via `core.resolver.Resolver`.
- `!` marks `norecord` metadata.
- **`publish` handler**: `(ctx: struct { ... }, deps...) ReturnType` (returns schema or `core.schema.Message(T)` with `.options` like `reply_to`/`expiration`, or `!?T` returning `null` to cancel).
- **`consume` / `reply` / `provide` handler**: `(msg: SchemaType, deps...) !void` (or reply payload / provided value).

### Scheduler, Clients & Replay
- **Scheduler (`Scheduler(.amqp)`)**:
  - `publish(.{ .event = .{ ... } }, .{ .inj = inj })` — slices in payload must outlive queue dispatch (literals/persistent).
  - `publishOwned(.{ .event = .{ ... } }, .{ .inj = inj })` — deep-dupes request-scoped slices via `core.owned.deepDupe` and releases after recording.
  - `publishRaw(.{ .exchange, .routing_key, .body, .norecord, .encoding }, "pub_key", .{ .inj = inj })` — runtime-addressed publish.
  - `publishLater(...)` — constructs `E` without enqueuing.
  - `replay(.{ .inj = inj })` — triggers durable replay pass.
- **Client stack** (`src/client/`): `AmqpClient` wrapped with `LoggingClient`, `CircuitBreakerClient` (`BreakerRegistry`), and `DurableCacheClient` (records failed publishes to disk when broker is down).
- **Replay wiring**: Stitch `cron.From(amqp.Replay)` into cron and `core.lifecycle.From(amqp.ReplayLifecycle)` into lifecycle to flush durable recordings once circuit breaker closes.
- **DI**: `.with(.amqp, amqp.defaultFor(drivers.drivers, RouteContext), allocator)` (config at `"driver.amqp"`, `core.config.BaseConfig`).

---

## 4. Cron (`packages/cron` — `kw-cron`)

### Route Syntax (`packages/cron/src/template.zig`)
- `"job_name <6-field-cron-expr>"`: `<sec> <min> <hour> <dom> <month> <dow>` (e.g. `@"heartbeat_tick */5 * * * * *"`).
- Handler parameters are 100% dependency-injected (no call context).

### Scheduler & DI
- **Scheduler (`Scheduler(.cron)`)**:
  - `after(delay_s: i64, event: E) !Id` — one-shot delayed event (returns `Id{ .anonymous = ... }`).
  - `once(comptime "schedule_expr", event: E) !Id` — one-shot cron expression.
  - `cancel(id: Id) ?void` / `detach(id: Id) ?Schedule` — cancel `.route` or `.anonymous` job.
  - `resurrect(route: RouteKeys) !void` — re-arm a cancelled named route job.
  - `query(id: Id, alloc) !?JobInfo`.
- **DI**: `.with(.cron, cron.defaultFor(drivers.drivers), allocator)` (registers `cron.SchedulerShim` for IntrospectUI / cross-package callers).

---

## 5. Action (`packages/action` — `kw-action`)

In-process callable route driver (`listen(false).jobs(0)`).
- **Route Syntax**: `pub fn my_action(ctx: struct { Arg1, Arg2 }, deps...) !void` — function name IS the route id verbatim; first param is the call-context tuple/struct; remaining params are DI.
- **Scheduler (`Scheduler(.action)`)**:
  - `call(.{ .my_action = .{ arg1, arg2 } }, .{ .inj = inj })` — async enqueue.
  - `callLater(.{ .my_action = ... }, .{ .inj = inj })` — returns `E` for `cron.after` / `secret.registry.getOrRequest`.
  - `callImmediate(.{ .my_action = ... }, inj)` — synchronous inline execution as a tracked correlation hop.

---

## 6. Signal (`packages/signal` — `kw-signal`)

POSIX (`rt_sigtimedwait`, Linux-only) signal driver (`supported = builtin.os.tag == .linux`).
- **Route Syntax**: `pub fn @"INT @identifier"(info: signal.SignalInfo, deps...) void`. Multiple handlers may target the same signal — all run.
- **Pre-built shutdown**: `signal.default.Shutdown` handles `SIGINT`/`SIGTERM` graceful server shutdown (`signal.From(MyRoutes) ++ signal.From(signal.default.Shutdown)`).
- **Startup requirement**: Call `signal.blockRouted(signal_routes)` in `main` **before** spawning any threads, and gate `.registerHandler(signal_driver)` on `builtin.os.tag == .linux` (or `signal.supported`).

---

## 7. SQLite & ORM (`packages/sqlite` — `kw-sqlite`, `packages/orm-sqlite` — `kw-orm-sqlite`)

Non-listening, config-taking driver (`sqlite.Config{ .path = "kwatcher.db" }`) opening one serialized (`THREADSAFE=1`) `Db` connection at init.

### Route & Table Container (`sqlite.From(Container)`)
- **Tables**: Declare `pub const Visit = sqlite.orm.Table(.visit, struct { id: sqlite.orm.PK(u64), ... });` inside the route container. `sqlite.From` collects tables via `TableCarrier` and auto-migrates (`CREATE TABLE IF NOT EXISTS`) or runs committed + candidate migrations when `sqlite.Migrations(snapshot, embedded)` is concatenated.
- **Route functions**: `pub fn recordVisit(ctx: struct { i64, []const u8 }, db: *sqlite.Db, deps...) !void` — first param is call context, `db: *sqlite.Db` injects the shared connection.
- **Scheduler (`Scheduler(.sqlite)`)**: `call`, `callLater`, and `callImmediate(.routeTag, args, inj)` (sync on caller's thread, returns route's result type!).
- **DI**: `.with(.sqlite, kwatcher.default.config(sqlite.Config, "driver.sqlite"), allocator)` + `.with(.sqlite, sqlite.defaultFor(drivers.drivers), allocator)` (provides `sqlite.DbShim` for IntrospectUI).

### ORM Surface (`kw-orm-sqlite`)
- **Markers** (`src/model.zig`): `Table(.name, Struct)`, `PK(T)`, `FK(TargetTable, T)`, `Unique(T)`, `OnDelete(action, T)`, `OnUpdate(action, T)`, `Cascade(T)` (compose in any order; `[]FK(Other, u64)` declares a reverse one-to-many relation with no column). Composite unique via `pub const constraints = .{ .unique = .{.{ .col_a, .col_b }} };`.
- **Typestate Query Builder** (`src/query.zig`):
  - Select: `Query.from(.alias, Table)[.join(.b, B) | .joinOn(.b, B, .fk_col)].select(.{ .alias = .{ .col = .out_name } })[.where(.out_name, .equals, val)[.andWhere / .orWhere]][.orderby(.out_name, .asc)]` -> `q.next(db, alloc)` / `q.deinit(alloc)`.
  - DML: `Query.insertInto(T)[.orIgnore()].values(.{...})[.onConflict(.col).doUpdate(.{...})][.returning(.id)]` -> `.exec(db)` or `.fetch(db, alloc)`.
  - `Query.update(T).set(.{...}).where(...)`, `Query.delete(T).where(...)`.
- **Migrations & IR** (`src/ir.zig`, `src/migration.zig`, `src/runner.zig`, `src/generator.zig`): `SchemaIr`, `TableGen`, `diff(old, new)`, `renderMigration(ops, .up/.down)`, `runner` (runs committed `NNNN.<name>.up.sql` + candidate diff).

---

## 8. New Driver Scaffold (`packages/template` — `kw-placeholder`)

Copy `packages/template` to `packages/<driver>` and search/replace `placeholder` / `Placeholder` with your driver name (`src/driver.zig` stays named `driver.zig`). Every driver must pass `core.driver.AssertDriver` at comptime (`kind`, `key`, `Dependencies`, `EventType`, `EventValues`, `__block_end`, `Yield(ET, EV, client_name)` -> `Scheduler`, `accepts`, `init`, `deinit`, `bind`, `scheduler`, `watch`, `stop`, `handle`).
