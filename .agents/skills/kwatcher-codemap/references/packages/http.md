# http (`packages/http`)

- **Module**: `@import("kw-http")` (`.zon`: `.kw_http`, v0.2.0)
- **Layer**: 3 (Core Consumers & Transport)
- **Build Options**: `.metrics` (`bool`, default `false`), `.lib`, `.all`
- **Internal Dependencies**: `kw-core`, `kw-http-core`, `kw-cache` (plus `klib` and vendored `httpz` at `vendor/httpz`, branch `kw-deferred` with `res.park`/`res.finish`)
- **Driver Kind**: `.http` (`shared.DriverBuilder(DriverBuilder, true)` — requires a config path)

HTTP ingress driver over `httpz` with comptime route parsing and segment-tree routing, typed request/response wrappers, parked/blocking request handoff, pooled `mmap` request memory (`RequestBlocks`), CORS middleware, and comptime OpenAPI security metadata.

---

## Public Surface (`src/http.zig`)

Re-exports `kind` (`.http`), `Driver`, `DriverBuilder`, `Config`, `From`, `RouteParser`, `RouteBase`, `FilterRoutes`, `CapabilityType`, `Capability`, `Request` (`httpz.Request`), `Response` (`httpz.Response`), `HttpMessage` (`*anyopaque`), `parks_requests`, `State`, `RequestBlocks`, `data` (`src/http/response.zig`), `DefaultErrorHandler`, `security` (`src/security.zig`), and `middleware` (`.cors` = `WithCors`, `.Cors` = `middleware/cors.zig`).

---

## Route Declarations, Grammar & Routing (`src/template.zig`, `src/http.zig`, `src/http/router.zig`)

- **`http.From(Container, Context)`**: Iterates `std.meta.declarations(Container)`, skips non-functions, and parses each `pub fn` name via `RouteParser(Context).parse`.
- **`http.RouteParser(Context){ .routes = &.{} }.parseAs(template, handler_fn)`**: Builds routes from `std.fmt.comptimePrint`-computed template strings without needing `@"..."` declaration names.
- **Grammar** (from `kw-http-core`):
  ```
  [provide ]VERB[!] /path/with/{capture}/{*wildcard}/[param]/[...spread] [@identifier]
  ```
  - **Verbs**: `GET`, `POST`, `PUT`, `PATCH`, `DELETE`, `OPTIONS`, `HEAD`, `TRACE`, `CONNECT` (case-insensitive). **Gotcha**: `httpz.Method` has no `TRACE` variant (maps to `.OTHER`), so `TRACE` returns `error.MethodNotAllowed` at runtime.
  - **Modifiers**: `provide` (`modifiers.provider`) and `!` (`modifiers.norecord`) are parsed into `Route.modifiers` by `kw-http-core`/`RouteGen`, but are **not wired at runtime in ingress** (`kw-cache` is imported in `src/http.zig` and `ConstructProviders` is commented out; response caching via `PROVIDE` is implemented in `kw-http-client`, not `kw-http`).
  - **`@identifier`**: Sets `Route.identifier` and `R.id` (defaults to the full raw template string; `Route.raw` always retains the original template except synthetic CORS preflight routes where `raw = ""`).
  - **Captures (`{id}`, `{*rest}`)**: Typed via `Resolver(Head).resolveType("captures." ++ name)` from the handler's first parameter. Runtime extraction in `dispatchRequest` supports `[]const u8`, `[]u8`, integers (`u8`..`u64`, `i8`..`i64`, `usize`, `isize`, base-10; parse failure -> `error.NotFound`), or types with `pub fn deserialize([]const u8) !T` (error -> `error.NotFound`).
  - **Parameters (`[field]`, `[...spread]`)**: Typed via `Resolver(Context).resolveType(field)` (`[...spread]` requires a slice). Routes with any `.parameter` segment (including inside `.compound`) automatically add `*Context` to `R.Dependencies`; routes without parameters do not.
  - **Router (`src/http/router.zig`)**: Per-verb comptime segment tree (`FilterRoutes`). Matches `.static` segments via comptime `StaticStringMap` (`u8`-backed enum, max 255 static siblings per level) before backtracking to non-wildcard `.capture`. Conflicting terminal routes fail at comptime.
    - **Gotcha**: `router.zig` currently only dispatches `.static` and non-wildcard `.capture` segments — `{*wildcard}`, `[param]`/`[...spread]`, and `.compound` segments are skipped (`TODO`) in `groupBySegments`, and `dispatchRequest` only extracts top-level `.capture` segments.
- **Capabilities & `RouteBase` Composition**:
  - `CapabilityType = enum { method, route, response }`; supports `requires`, `satisfies`, `mod`, `query`.
  - Middleware composition: `swap(NextHandler)`, `wrap(NextHandlerFac)`, `wrapWith(NextHandlerFac, meta_entry)` (appends typed comptime metadata), `withMeta(new_md)` (replaces metadata tuple), and `getMeta(T) ?T`.
  - Every route automatically appends `core.mem.ScopedAllocator` and `core.mem.TaggedAllocator` to `Dependencies` (plus `*Context` when `[param]` is used).

---

## Request & Response Types (`http.data` -> `src/http/response.zig`)

### Request Context (1st parameter of route `pub fn`; remaining params resolved via DI)
- `request: *http.Request` and `response: *http.Response` are **mandatory** (`RouteParser` `@compileError`s if missing or not pointer types).
- Helper builders (passing `null` **omits** that field from the struct):
  - `http.data.Request(Body)` -> `request`, `response` [+ `body`]
  - `http.data.Captured(Body, Captures)` -> `request`, `response` [+ `body`], `captures`
  - `http.data.FullRequest(Body, Query)` -> `request`, `response` [+ `body`, `query`]
  - `http.data.RequestWith(Body, Query, Captures)` -> general builder
  - Or any custom struct with `request: *http.Request`, `response: *http.Response`, plus any subset of `body`, `query`, `captures`.
- **Body parsing**: Calls `Body.read(res.arena, req.reader(5000))` if `@hasDecl(Body, "read")`; a Zettel schema version is decoded as its `content-type` says (`core.codec.decodePayload`: ZPack or JSON); otherwise `req.json(Body)`. Parse failure returns `error.InvalidBody`, an empty body `error.NoBody`; the default error handler answers both with 400.
- **Query parsing**: `std.mem.zeroInit(Query, .{})`. Fields without default values are required (`error.BadQuery`); unknown keys return `error.InvalidQueryParameter`. Supports `[]const u8`, `[]u8`, or types with non-failable `pub fn deserialize([]const u8) T` (plain integers are not built-in).

### Return Types (`T`, `!T`, `?T`, `!?T`)
- **Optional cancellation (`?T` / `!?T`)**: Returning `null` converts to `error.Canceled`; `RouteBase.Return` is the unwrapped `T`. Results are allocated in `ScopedAllocator` and returned as `HttpMessage`.
- **Serialization rule**: If `R.Return` is a `struct` with `pub fn write(self: *const @This(), io: std.Io, writer: *std.Io.Writer, res: *http.Response) !void`, calls `typed.write(try inj.require(std.Io), res.writer(), res)`. **Otherwise always serializes as JSON** via `res.json(typed, .{})` (including `[]const u8`).
- **`ProblemDetails`**: RFC 7807 struct (`type: anyerror`, `title`, `details: ?[]const u8 = null`, `instance`, `additional_details`).
- **`ApiResult(Result, Error, statuses)`** (`toStatus`, `Enumize`, `Unionize`): Accepts enum literals (`.ok`), integers (`200`), or strings (`"ok"`, `"404"`). Status-to-payload mapping: `100..203`, `205..299` -> `Result`; `204`, `300..399`, `else` -> `void`; `400..599` -> `Error`.
- **`Json(Result, statuses)`**: `ContentType = "application/json"`, `value: ApiResult(Result, ProblemDetails, statuses)`. Sets `res.content_type = .JSON` and `res.status`; skips body when payload is `void`. `.Extend(new_statuses)` returns a deduplicated `Json` with merged statuses.
- **`Html(Result, statuses)`**: `ContentType = "text/html"`, `value: ApiResult(Result, ProblemDetails, statuses)`. **Marker type only (no `write` method, no `.Extend`)** — requires `kw-http-template` middleware to render (otherwise falls through to `res.json`).
- **`Payload(Schema, statuses)`**: a Zettel schema version as ZPack, or as JSON for a client whose `Accept` prefers it (`core.codec.negotiate`). Sends `Vary: Accept`; `ProblemDetails` are always JSON. Browser scripts have to ask for `application/json`.
- **`Many(T, Formatters)` & `ContentTypes(Formatters)`**: Generic multi-representation wrapper (`value: T`, `to: AllowedTypes`). Does not perform `Accept` negotiation itself (middleware sets `to`); dispatches `Formatters[i]{ .value = self.value }.write(...)` and sets the `content-type` header to `@tagName(self.to)`.
- **`File(ContentType)`**: `{ value: std.fs.File }`. Closes file on `defer`, sets `Content-Type` and `Content-Length`, writes header, and streams via `sendFile` (temporarily toggling `res.conn.blockingMode()` on `WouldBlock` and restoring `nonblockingMode()`).
- **`InternalFile(ContentType)`**, **`etag(comptime bytes)`**, **`fingerprint(comptime bytes)`**: `{ value: []const u8, tag: ?[]const u8 = null }` for `@embedFile` assets; writes straight to `writer`, sets `Content-Type` and optional `ETag` (caller owns `Cache-Control`). `etag` returns a comptime quoted Wyhash hex string; `fingerprint` returns the bare hex hash for URL versioning.
- **`Gzip(Inner)`**: `{ value: @FieldType(Inner, "value") }`. Compresses `Inner{ .value = self.value }.write(...)` via a `threadlocal` `GzipState` allocated from `std.heap.page_allocator` (~294 KiB, retained per thread for process lifetime) and sets `Content-Encoding: gzip` if `!res.written`. **Gotcha**: reconstructs `Inner{ .value = self.value }` only (drops `InternalFile.tag`, and does not compress `File` since `File.write` bypasses `writer`).

---

## Driver, Config, Error Handler, Security & CORS

- **Builder & Events**: `http.Driver.new(.public).config("driver.public").error_handler(http.DefaultErrorHandler).jobs(N).listen(true).routes(routes).build()`.
  - Reserves 1 event ID (`EventType = enum(u12) { recv = block_start }` -> `<key>_recv`).
  - `Dependencies` merges all route deps plus `*PersistentAllocator` and `*Config`. `watch` is a no-op when `!listen or jobs == 0`. `Scheduler` has no public methods (ingress-only).
  - Parses incoming `x-correlation-id`, stamps the route via `core.event.stampRoute`, and echoes `x-correlation-id` on the response.
- **Handoff Modes (`parks_requests = !httpz.blockingMode()`)**:
  - **Parked (POSIX / non-Windows)**: `handleBatch` routes pipelined batches (up to `httpz.MAX_PIPELINE`), parks responses (`res.park()`), and enqueues via `tryPushMany` with `enqueue_timeout_ms` backpressure; consumers call `res.finish()` on `defer`. `stop()` refuses new requests (`handover = .close`, 503) and waits for `in_flight == 0` before calling `server.stop()`. Optionally backs parked request arenas with `RequestBlocks` (`src/http/request_blocks.zig`: `MAP_NORESERVE` `mmap` region + `core.mem.PoolAllocator`, polling every 50µs up to `enqueue_timeout_ns` when full).
  - **Blocking (Windows)**: `handleRequest` pushes one event via `tryPush`, spins `handoff_spin` times, then waits via `futexWaitUncancelable` until consumer signals `.done`. **Gotcha**: wait has no timeout, and `stop()` immediately stops `httpz` (can race with queued in-flight events).
- **`http.Config` Fields & Defaults**:
  - `host: []const u8 = "127.0.0.1"`, `port: u16 = 2000`, `unix_path: ?[]const u8 = null` (absolute path; overrides `host:port`)
  - `workers: ?u16 = null` (`poolThreads()` -> `workers orelse 0` when parked, `@max(workers orelse 8, 1)` when blocking)
  - `io_workers: ?u16 = null` (httpz default 1), `max_pipeline: ?u16 = null` (httpz default 16, capped at `httpz.MAX_PIPELINE`)
  - `enqueue_timeout_ms: u32 = 5000` (backpressure timeout for queue push and `RequestBlocks` lease)
  - `large_buffer_count: ?u16 = null` (16), `large_buffer_size: ?u32 = null` (64 KiB)
  - `handoff_spin: u32 = 0` (blocking mode only)
  - `request_memory: ?usize = 256 * 1024 * 1024` (parked mode only; `null` uses httpz arenas), `request_block_size: u32 = 8 * 1024`
- **`DefaultErrorHandler` (`src/http/default_error_handler.zig`)**:
  - `preQueue`: `NotFound`/`FileNotFound` -> 404, `MethodNotAllowed` -> 405, `QueueFull` -> 503, `else` -> 500 (no-op if `res.written`).
  - `postQueue`: `NotFound`/`FileNotFound` -> 404, `Unauthorized` -> 401, `Forbidden` -> 403 (all return `null`); `else` -> 500 and returns the error for worker logging. All emit `Json(void, .{status})` (`ProblemDetails`). `InvalidBody`/`NoBody` -> 400. **Gotcha**: `BadQuery`/`InvalidQueryParameter`/`Canceled` fall into `else` (500) unless handled by a custom error handler.
- **Security Metadata (`src/security.zig`)**: `http.security.SchemeKind` (`.http_bearer`) and `http.security.SecurityRequirement` (`scheme`, `kind = .http_bearer`, `scopes = &.{}`). Comptime-only metadata attached via `wrapWith` (e.g. `auth_oidc.WithAuth`) and read via `getMeta` (e.g. `docgen-http`).
- **CORS Middleware (`src/middleware/cors.zig`)**: `http.middleware.cors(routes)` (`WithCors`) + `http.middleware.Cors.Config` (`{ allowed_origins: []const []const u8 }`).
  - Wraps each route with `*Cors.Config` DI, adding `Vary: Origin` and `Access-Control-Allow-Origin` on exact origin match.
  - Synthesizes an anonymous (`withMeta(.{})`) `OPTIONS` preflight route (`identifier = "[CORS] " ++ route.identifier`, `raw = ""`) per canonical path lacking an explicit `OPTIONS` route, returning `Json(struct {}, &.{ .no_content, .bad_request })` (400 if `Origin` missing; 204 with `Access-Control-Allow-Origin`, `Access-Control-Allow-Methods`, `Access-Control-Allow-Headers: *`, `Vary: Origin` if allowed; bare 204 otherwise).
  - **Gotchas**: Uses `route.canonic()`, so routes with `[param]` or `.compound` segments fail at comptime under `WithCors`; synthetic preflight handlers omit `pub fn name`.
- **DI Wiring**: `.with(.public, kwatcher.default.config(http.Config, "driver.public"), allocator)` — also provide `http.middleware.Cors.Config` when using `http.middleware.cors`, and `*Context` if any route contains `[param]` segments.

---

## Route Metrics

- `Driver.metrics_catalog` describes the final routes without needing traffic. A mounted handler's `snapshotRouteMetrics()` returns native response counts and any downstream typed route metrics in catalog order, or `null` with metrics disabled.
- `kwatcher_http_route_responses_total` counts by `status_class` after response/error mapping and before transport; unmatched and pre-queue responses are not counted. Middleware and apps use [`core.route_metrics.Attach`](./core.md#typed-metrics) for additional instruments.

---

## File Map (`packages/http/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-http` module, `check`/`test`/`fmt`/`docs` steps, path dependencies on `kw_*`, vendored `httpz`
- `src/http.zig` — Public module entrypoint, `Driver`, `DriverBuilder`, `Config`, `From`, `RouteParser`, `RouteBase`, `FilterRoutes`, `Capability`
- `src/template.zig` — `RouteGen` comptime route generation over `kw-http-core` AST
- `src/security.zig` — `SchemeKind` & `SecurityRequirement` comptime metadata types
- `src/http/router.zig` — Comptime segment-tree route matcher (`route`)
- `src/http/response.zig` — `http.data` request builders (`Request`, `Captured`, `FullRequest`, `RequestWith`), response wrappers (`Json`, `Html`, `Many`, `File`, `InternalFile`, `Gzip`, `ProblemDetails`, `ApiResult`), and `etag`/`fingerprint`
- `src/http/request_blocks.zig` — `RequestBlocks` `MAP_NORESERVE` `mmap` + `PoolAllocator` block source for parked `httpz` requests
- `src/http/default_error_handler.zig` — `DefaultErrorHandler` (`preQueue` / `postQueue`)
- `src/middleware/cors.zig` — `WithCors` (`http.middleware.cors`) & `Cors.Config`

## Related Packages
- [runtime.md](./runtime.md#metrics-capture) — Captures mounted route metrics with shared client identity
- [http-core.md](./http-core.md) — Shared HTTP route-string grammar
- [http-client.md](./http-client.md) — Egress HTTP driver (implements `PROVIDE` response caching)
- [kw-http-template.md](./kw-http-template.md) — `zmpl` HTML rendering & `Many` content negotiation
- [auth-oidc.md](./auth-oidc.md) — `WithAuth` JWT/JWKS route middleware attaching `SecurityRequirement`
- [docgen-http.md](./docgen-http.md) — OpenAPI 3.2.0 docgen & IntrospectUI tab
