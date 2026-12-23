# http-client (`packages/http-client`)

- **Module**: `@import("kw-http-client")` (`.zon`: `.kw_http_client`, v0.2.0)
- **Layer**: 3 (Core Consumers & Transport)
- **Build Options**: `.metrics` (`bool`, default `false`, forwarded to `kw-core` & `kw-cache`), `.test-client` (`bool`, default `false`: every mount's base transport is the KWSPEC `TestTransport`; exposed as `@import("test_client_option").test_client`, a module of its own imported **only** by `src/base_transport.zig`, the swap), `.lib`, `.all`
- **Build Steps**: `test` runs the unit tests in **both** builds (real and test-client transports) whatever `-Dtest-client` says; `check` = static lib (gated on both test runs) + `fmt`; `docs`
- **Internal Dependencies**: `kw-core`, `kw-cache`, `kw-http-core` (plus `klib`)
- **Driver Kind**: `.http_client` (`shared.DriverBuilder(DriverBuilder, true)` — requires `.config(...)`, `.listen(true)`, `.jobs(n >= 1)`)

Outbound HTTP egress driver. One driver instance corresponds to one upstream `base_uri` and runs a dedicated `.jobs(N)` worker pool fed by a driver-owned queue so slow upstreams never stall global event workers.

---

## Public Exports (`src/driver.zig`)

- **Driver & Routing**: `kind` (`.http_client`), `From(Container, Context)`, `Driver`, `DriverBuilder`, `RouteBase`, `Meta`, `CapabilityType`, `Capability`
- **Config, Request & Codecs**: `Config`, `Header`, `StreamBody`, `Request`, `Override`, `Json`, `Raw`, `OneOf`, `HeaderView`
- **Transport, DI & Errors**: `Transport`, `StdTransport`, `RecordingTransport`, `TestTransport` / `test_transport` (KWSPEC test client), `recording` (KWRC ops), `Provided`, `defaultFor`, `ErrorPhase` (`error_handler.Phase`), `DefaultErrorHandler`
- **Scheduler Shims**: `ClientSchedulerShim`, `SchedulerBridge`, `BridgeShimCtx`
- **Submodules**: `Route`, `codec`, `routes`, `transport`, `url`, `engine`, `error_handler`, `provide`, `default`

---

## Route Declarations & `From(Container, Context)` (`src/Route.zig`, `src/routes.zig`)

`From(Container, Context)` scans `std.meta.declarations(Container)`, skips helper declarations that fail `Route.looksLikeRoute`, and parses `pub const` route declarations (`pub fn` route declarations are a compile error):

```
[PROVIDE ]VERB[!] /path/{capture}/[param]/[...spread] [@identifier]
```

- **Verbs**: `GET`, `POST`, `PUT`, `PATCH`, `DELETE`, `HEAD`, `OPTIONS` (`CONNECT` and `TRACE` are compile errors).
- **Modifiers**:
  - `PROVIDE`: simple routes only (compile error on operation routes); caches the latest 2xx response.
  - `!` after verb: sets `Meta.norecord = true`: a recording mount (`Config.recording_dir`) leaves the route's calls out of its KWRC recording (`kwev` still records every handled event unconditionally).
- **Path segments**:
  - Static (`/api/v1`), `{capture}` (operation routes only; percent-encoded), `[param]` (resolved at request time via `core.resolver.Resolver(Context)`, percent-encoded), `[...spread]` (resolved via `Resolver(Context)`, must be `[]const u8`, spliced verbatim with slashes intact and **no** percent-encoding; leading `/` trimmed, empty omitted).
  - Wildcard captures (`{*x}`) and compound segments (`player-{id}`) are compile errors.
- **Route ID**: `@identifier`, or falls back to the raw declaration string.

### Two Route Forms

1. **Simple route** (`pub const @"...": Schema = undefined;`):
   - `CallContext` is empty (`struct {}`), `Result` is `Schema`.
   - Rejects `{capture}` segments, streaming types (`*std.Io.Reader`, `StreamBody`), and write-only codecs at comptime.
   - Non-2xx responses return `error.UnexpectedStatus`.
   - With `PROVIDE`: deep-copies each successful response via ZON round-trip into a `PoolAllocator` sub-allocator stored in a single-slot `kw-cache` (`Cache(Provided(Schema))`, `.evict(.none)`, unlimited residency/expiration). Duplicate `PROVIDE` schemas within one driver are a compile error.
   - Consumers inject `client.Provided(T)` (`.value: T`, `.fetched_at: i64` ms, `.allocator: std.mem.Allocator`, `.deinit(pool)`). Before the first successful fetch, injection fails with `error.CacheMiss`.

2. **Operation struct** (`pub const @"..." = struct { ... };`):
   - Must declare `pub fn request(...)` (type anchor; compile error if absent). Non-function declarations (`Ctx`, helper types) are ignored during handler scanning.
   - **Ctx vs. DI parameter rule**: For `request` and every response handler, the first parameter is the ctx struct iff it is a plain non-tuple, non-pointer struct; all remaining parameters are resolved via `inj.require(T)` (generic params rejected).
   - **`request` ctx allowed fields**: `captures` (struct matching path `{captures}` in both directions), `query` (struct), `body`.
   - **`request` return types**: `void`, body `B`, or `client.Request(Ctx, B)` — optionally wrapped in `!` and/or `?`. Returning `null` cancels the request silently (`error.RequestCancelled`).
   - **Response handlers**: named by `std.http.Status` tag (`ok`, `created`, `not_found`, ...), class (`success`, `redirect`, `client_error`, `server_error`), `error` (4xx/5xx), `any`, or `failed` (transport failure). Duplicate direct status handlers are a compile error.
   - **Response handler ctx allowed fields**:
     - HTTP handlers: `body`, `status: std.http.Status`, `headers: client.HeaderView`, `captures` (structurally matching `Ctx.captures`), `query` (structurally matching `Ctx.query`).
     - `failed` handler: `err: anyerror`, `attempts: u32` (currently always `1`).
   - **Precedence**: exact status (`direct`) -> `class` -> `error` (4xx/5xx only) -> `any`.
   - **Unrouted responses**: unrouted 2xx returns `error.UnroutedSuccess` (swallowed silently in async dispatch, returned in `invoke`); unrouted non-2xx returns `error.UnexpectedStatus` (reported as `.unrouted` in async `ErrorHandler`).
   - **Redirect opt-out**: declaring a direct 3xx handler, `redirect` class handler, or `any` handler disables auto-following for those statuses so they arrive raw at the handler.
   - **`Result` type**: tagged union over all non-`failed` response handlers with each handler's peeled return type (`failed` is excluded; transport failures run `failed`, then return the original error in `invoke` or `error.HandledTransportFailure` swallowed in async `dispatch`).
   - **Route capabilities & middleware (`RouteBase`)**: `CapabilityType = enum { name, method, path }`. Supports `swap`, `wrap`, `wrapWith`, `withMeta`, `getMeta`, `requires`, `satisfies`, `mod`, `query`. Both async dispatch and sync `invoke` go through `R.call(inj, bound)`, so middleware wraps intercept both paths.

---

## Codecs, Request Envelope & URL Assembly (`src/codec.zig`, `src/request.zig`, `src/url.zig`)

- **Codec contract** (duck-typed struct): `pub const ContentType: []const u8`, `pub const Value: type`, `value: Value`, plus `write(self: *const @This(), writer: *std.Io.Writer) !void` (request side) and/or `read(reader: *std.Io.Reader, allocator: std.mem.Allocator) !@This()` (response side).
- **Body classification & built-ins**:
  - Plain `T` — sugar for `Json(T)` (`application/json`; encodes with `std.json.fmt`, decodes with `core.json.parseLenient`); handlers see `T` directly.
  - `[]const u8` — raw bytes (`application/octet-stream` on request; accepts any content type on response).
  - `*std.Io.Reader` / `StreamBody` — streamed; `StreamBody` has `.reader`, `.content_type = "application/octet-stream"`, `.content_length: ?u64 = null` (`Content-Length` if set, chunked if `null`). On the response side, streaming passes `ex.reader` directly as `*std.Io.Reader`.
  - `Json(T)`, `Raw(content_type)`, `OneOf(&.{ ... })` (response-only; strips `;params` from `Content-Type`; `.value` is a tagged union keyed by `ContentType` strings; no streams, no duplicates; unmatched/missing returns `error.UnexpectedContentType`).
  - `HeaderView` — arena-copied response headers with case-insensitive `.get(name)` and `.iterator()`.
  - `Accept` header is derived automatically at comptime from declared response body types (deduplicated, declaration order, `*/*` fallback) unless an explicit `Accept` is set in `Config.default_headers` or `Request.headers`.
- **`Request(Ctx, B)` (`src/request.zig`)**: `.body: ?B = null`, `.captures: Override(CapturesOf(Ctx)) = .passthrough`, `.query: Override(QueryOf(Ctx)) = .passthrough`, `.headers: []const Header = &.{}`, `.timeout_ms: ?u64 = null`, `.base_uri: ?[]const u8 = null`. `Override(T)` is `union(enum) { passthrough, value: T }`. Overridden `captures`/`query` apply to both URL assembly and what response handlers observe.
- **URL assembly (`src/url.zig`)**: Trims trailing `/` from `base_uri`; zero-segment routes (`GET /`) append `/` only when `base_uri` has no path component (allowing full endpoint URLs via `Request.base_uri` verbatim). Path/query values accept ints, floats, bools, enums, `[]const u8`, and string literals (RFC 3986 percent-encoded). Query serialization omits `?T = null` optionals and serializes defaulted non-optionals.

---

## Driver, Config, Scheduler, Transport & DI

- **Builder**: `client.Driver.new(.my_client).config("driver.my_client").listen(true).jobs(N).routes(Rts)[.error_handler(EH)].build()`
  - `.listen(false)` is a compile error. Reserves 1 event ID (`<key>_call`).
  - `Dependencies` merges all route deps plus `*PersistentAllocator` and `*Config`.
  - `CallPayload.write` provides field-granular ZON serialization for `kwev` (non-ZON fields become `.unserializable`; sync `invoke` hop records set `invoked = true` and emit only `.route` + `.invoked = true`).
- **`Config` (`src/config.zig`)**:
  - `base_uri: []const u8`, `timeout_ms: u64 = 30_000`, `queue_size: u32 = 256`
  - `keepalive: struct { max_connections: u16 = 4, idle_timeout_ms: u64 = 60_000 }` (`idle_timeout_ms` is unimplemented in v0)
  - `redirects: struct { max: u8 = 10, cross_origin: bool = false }`
  - `default_headers: []const Header = &.{}`, `propagate_correlation: bool = true` (sends `x-correlation-id`)
  - `recording_dir: ?[]const u8 = null` — opt-in KWRC v4 recording of this mount's calls (see Recording below)
  - `tls: struct { ca_bundle_paths: []const []const u8 = &.{}, ca_bundle_dirs: []const []const u8 = &.{} }` (when non-empty, pins exactly those CAs and disables system store scanning)
- **Scheduler (`Scheduler(.my_client)`) (`src/driver.zig`)**:
  - `request(data: CallContext, extra: struct { inj: ?*dep.DepCtx = null }) !void` — copies `correlation_id` from `extra.inj` (logs error if unset) and `tryPush`es (1ms) onto global queue; drops and returns `error.WouldBlock` if full.
  - `requestLater(data: CallContext, extra: struct { inj: ?*dep.DepCtx = null }) !E` — builds the event without queueing (correlation hop happens at dispatch).
  - `invoke(comptime tag, args, extra: struct { inj: *dep.DepCtx }) anyerror!R.Result` — synchronous blocking call on caller's thread (`extra.inj` is required, non-optional). Saves/restores `inj.operation`, locally hops `correlation_id` for the wire header without mutating caller's `EventProperties`, and best-effort relays a redacted `invoked = true` record via `InternalSchedulerShim.recordIndirect` (even on error).
  - **Async pipeline**: global worker's `handle` calls `stampRoute` and pushes `Pending` onto driver-owned `req_queue` (1ms `tryPush`; on `error.WouldBlock`, reports `.queue_full` to `ErrorHandler` and drops). `watch` spawns `jobs` `group.concurrent` workers polling `req_queue` (250ms `tryPop`) and running `dispatchPooled`.
- **Library shims (`src/driver.zig`)**: `ClientSchedulerShim(Routes)`, `SchedulerBridge(Shim, RealScheduler)`, and `BridgeShimCtx(Shim, RealScheduler)` erase the app-chosen driver key for library consumers (wraps `.request` only).
- **Engine & Memory (`src/engine.zig`)**: Allocates URLs/headers from `ScopedAllocator` (~8KiB bump block) and request/response bodies from a lazy scoped `engine.RequestArena` (falling back to `ScopedAllocator` if unregistered). Does **not** perform general request retries.
- **Transport (`src/transport.zig`, `src/std_transport.zig`)**:
  - `Transport` is a `ptr + vtable` (`open(ptr, wire, allocator) anyerror!Exchange`). `Wire` also carries `route` (the route id), `correlation` (the id `x-correlation-id` carries) and `norecord` for recording/test transports; `StdTransport` ignores them.
  - `StdTransport` wraps one shared threadsafe `std.http.Client` per driver; allocates per-exchange `Holder` (~72KiB transfer + flate decompress buffers) on `PersistentAllocator`; advertises `gzip, deflate` (disables `zstd`).
  - Handles redirects manually (`redirect_behavior = .unhandled`): respects route-claimed 3xx, enforces `max` (`error.TooManyRedirects`) and `cross_origin` (`error.CrossOriginRedirect`), rewrites 303 (always) and 301/302 (on POST) to bodyless `GET`; re-sends buffered bodies on redirects, rejects streamed bodies with `error.UnrewindableBody`.
  - Transparently drops dead reused keep-alive connections (`closing = true`) and retries non-streamed requests on a fresh connection.
  - New TLS connections check certificates against the current time: `connectTls` handshakes in a temporary `std.http.Client` with its own `now` and a copy of the CA bundle, then moves the connection to the shared pool. The shared client's `now` only says that the bundle is loaded (null until the first HTTPS request without `ca_bundle_*`).
  - **Gotchas**:
    - Request bodies on bodiless methods (`!method.requestHasBody()`, e.g. `GET`/`HEAD`/`DELETE`) fail with `error.BodyNotAllowedForMethod` rather than asserting in `std.http`.
    - A TLS handshake still unfinished `timeout_ms` after the dial began fails with `error.Timeout` on every platform (`src/deadline_io.zig`, for reads and writes; uses no Io task). DNS and TCP connect are not cut short. After the handshake, socket `timeout_ms` (`SO_RCVTIMEO`/`SO_SNDTIMEO`) is POSIX-only (no-op on Windows).
- **Recording (`src/recording.zig`, `src/recording_transport.zig`)**: KWRC v4, driver name `http-client`, ops `request` (method, URL, headers, body `str?`, route), `response` (answering span, status, headers, body), `error` (answering span, kind `refused | timeout | other`); `recording.write`/`recording.next`/`recording.readHeader` encode/decode them (op table in kw-core `src/utils/KWRC.md`). `RecordingTransport.create(io, allocator, inner, dir, mount)` wraps any `Transport` and writes `<dir>/<mount>_<secs>_<nonce>.kwrc` (flushed per record, best-effort, stops after a failed write). Skips `norecord` routes; `Header.secret = true` values are recorded as KWEV's `redact` fingerprint (`.{.len=N,.blake3="..."}`). Gotchas: recording doesn't change the call — bodies are copied as they pass (`Tee`): a streamed request body still goes out streamed (307/308 still `UnrewindableBody`) and is recorded after the call; the route reads the response body from the transport as unrecorded, and `release` drains the rest and writes the `response` record (or `error` `other` if the body couldn't be read whole, even when a status-only handler ran).
- **Test client (`src/test_transport.zig`, `-Dtest-client`)**: `TestTransport` sends each call to a KWSPEC harness as a KWRC v4 `request` record and blocks for the `response`/`error` naming its span (another fd). Fds from the environment: `KW_TEST_CLIENT_<KEY>=<read>,<write>` (driver key upper-cased; decimal fds, Windows handle values; missing -> `error.TestClientFdsMissing` at `transportFac`). A reader task (`io.concurrent`, cancelled at `deinit`) pairs answers with waiting calls by correlation id and span (spans of different traces can collide; FIFO within one id); `error` kinds -> `ConnectionRefused`/`Timeout`/`ConnectionResetByPeer` (`recording.ErrorKind.toError`); no answer within `timeout_ms` -> `error.Timeout`; harness EOF -> every call `error.TestHarnessClosed`. Headers go unredacted (the harness is the upstream); redirects are not followed. `TestHarness`/`testPipe` are the harness side for tests (Windows: `SYNCHRONOUS_NONALERT` pipes so the reader's blocking read is cancelable).
- **DI Wiring (`src/default.zig`, `src/provide.zig`)**:
  - `.with(.my_client, client.defaultFor(drivers.drivers, RouteContext), allocator)` registers in `.my_client`: `Static` (`ourConfig` -> `*Config`, lazy mutex-guarded `transportFac(io, persistent, config, environ: *const std.process.Environ.Map)` -> `Transport` (a `RecordingTransport` over the base transport when `recording_dir` is set), `context: RouteContext = .{}`) and scoped `engine.RequestArena`. The base transport comes from this build's constructor, `base_transport.forMount`, a function of its own whose body calls `std_transport.forMount`, or `test_transport.forMount` under `-Dtest-client` (so the wiring gets the same function pointer in both builds and can't compare it with a transport's to learn the build): `forMount(io, allocator, config, .{ .key, .environ }) anyerror!transport.Owned` (type `transport.ForMount`; `Owned` = `{ transport, destroy, allocator }`, heap-allocated, `deinit()`), held as `base: ?Owned`, the same type in both builds. `StaticOver(forMount, ...)` picks one explicitly (tests).
  - A top-level `comptime` block asserts the test build differs only in the transport: `&base_transport.forMount` is neither transport's own `forMount` (the choice is made inside its body), `wiringDifference(StaticOver(std_transport.forMount..), StaticOver(test_transport.forMount..))` (fields, pub decls, signatures with the receiver normalised), a scan (`@embedFile` of every file in `build_config.sources`, listed by `build.zig`) that no file but `base_transport.zig` names `test_client` (this file included), `swapDifference`: `base_transport.zig`'s code (comment lines dropped, whitespace collapsed) is exactly the `forMount` function that chooses in its body, and `namesTransport`: no file but `std_transport.zig`, `test_transport.zig` and `base_transport.zig` names `StdTransport`/`TestTransport`/`std_transport`/`test_transport` in code (comments, top-level `test`/`comptime` blocks and `[pub ]const <name> = @import("<file>")[.<name>];` re-exports under the same name are skipped; relies on `zig fmt` layout, a top-level block ends at the first column-0 `}`). Gotchas: don't write the option's identifier anywhere else in `src/`, not even in a comment; keep `base_transport.zig` to the swap; non-test code outside the transports must not name a transport (put test helpers that need `TestHarness` inside the `test` block).
  - `PROVIDE` caches and `Provided(T)` facades are registered separately via the driver's `DependencyContext` (`provide.ProvideAll`), auto-applied at `.all` by `DepHub`.
- **Error Handler (`src/error_handler.zig`)**: Async-path only (sync `invoke` propagates errors). Duck-typed `pub fn onError(route_id: []const u8, phase: ErrorPhase, err: anyerror, inj: *dep.DepCtx) void`. `ErrorPhase` = `queue_full | build | transport | decode | handler | unrouted`. `phaseOf` swallows `RequestCancelled`, `HandledTransportFailure`, and `UnroutedSuccess`, and heuristically maps remaining errors by name (`DefaultErrorHandler` logs with `std.log.scoped(.http_client)`).

---

## File Map (`packages/http-client/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-http-client` module, `build_config` options, `check`/`test`/`fmt`/`docs` steps, sibling-or-vendored `kw_core`/`kw_cache`/`kw_http_core` resolution
- `src/driver.zig` — Public module entrypoint, `From`, `Driver`/`DriverBuilder`, `Scheduler`, `CallPayload`, `ClientSchedulerShim`/`SchedulerBridge`/`BridgeShimCtx`
- `src/Route.zig` — Egress route-string parser/flattener built on `kw-http-core.grammar`
- `src/routes.zig` — Comptime route model (`SimpleRoute`, `OperationRoute`, `RouteBase`, `Bound`, `Meta`, handler routing table, `ResultUnion`)
- `src/request.zig` — `Header` (`name`, `value`, `secret = false`: recorded as a fingerprint), `StreamBody`, `Override`, `Request(Ctx, B)`
- `src/url.zig` — `base_uri` + segment/capture/`[param]`/`[...spread]` + typed query URL builder
- `src/codec.zig` — Codec contract, `Json`, `Raw`, `OneOf`, `HeaderView`, `deriveAccept`, `decodeAs`/`encode`
- `src/engine.zig` — Shared async/sync request execution engine (`perform`, `Mode`, `RequestArena`)
- `src/transport.zig` — `Transport` vtable, `Wire`, `Exchange`, `BodyPlan`, `RedirectPolicy`, `Mount`, `Owned`/`ForMount` (a mount's constructed base transport)
- `src/std_transport.zig` — `StdTransport` (`std.http.Client` keep-alive pool, TLS pinning, manual redirects, stale-connection retry, POSIX socket timeouts)
- `src/deadline_io.zig` — `DeadlineIo`: wraps an `Io` so that its stream reads and writes end at a deadline, waiting on the calling thread (Windows: AFD poll; elsewhere: `Io.Batch`, and `MSG_DONTWAIT` sends)
- `src/tls_test_server.zig` — minimal TLS 1.3 HTTPS upstream for `std_transport.zig`'s tests (its certificate is valid in 2030 only; the tests set the clock)
- `src/recording.zig` — KWRC v4 ops (`Ops`, `Record`, `write`, `next`, `readHeader`, `fromWire` secret-header redaction)
- `src/recording_transport.zig` — `RecordingTransport` (records each call it passes to an inner `Transport` into a `.kwrc` file)
- `src/test_transport.zig` — `TestTransport` (KWSPEC test client over a KWRC v4 fd pair), the `KW_TEST_CLIENT_<KEY>` fd convention, `RecordStream`, `TestHarness` (tests)
- `src/provide.zig` — `Provided(T)`, ZON deep-copy `store`, `ProvideAll` (`kw-cache` containers + injection facades)
- `src/config.zig` — `Config` struct and defaults
- `src/default.zig` — `defaultFor`, `Static`/`StaticOver` DI wiring (`ourConfig`, `transportFac`, `RouteContext`, `RequestArena`), `base_transport.forMount` (from `src/base_transport.zig`, the only reader of `-Dtest-client`) and the comptime "only the transport differs" assertion
- `src/error_handler.zig` — `Phase` (`ErrorPhase`), `phaseOf`, `DefaultErrorHandler`

## Related Packages
- [http-core.md](./http-core.md) — Shared HTTP route-string grammar
- [core.md](./core.md) — `shared.DriverBuilder`, `Resolver`, `InternalSchedulerShim`, `PoolAllocator`, `core.json.parseLenient`
- [cache.md](./cache.md) — In-memory `kw-cache` containers backing `PROVIDE` routes
- [docgen-http-client.md](./docgen-http-client.md) — Structural OpenAPI client docgen backend
- [auth-oidc.md](./auth-oidc.md) — Uses a dedicated `http-client` driver for OIDC discovery & JWKS
