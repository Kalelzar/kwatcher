# action (`packages/action`)

- **Module**: `@import("kw-action")` (`.zon`: `.kw_action`, v0.2.0)
- **Layer**: 1 (Leaf Docgen & Drivers)
- **Build Options**: `.metrics` (`bool`, default `false`), `.lib`, `.all`
- **Internal Dependencies**: `kw-core` (plus `klib`)
- **Driver Kind**: `.action` (`shared.DriverBuilder(DriverBuilder, false)` — no config path)

In-process callable route driver (`.listen(false).jobs(0)`) for decoupled async queue dispatch, deferred event construction, and correlation-tracked synchronous execution.

---

## Route Declarations & `From(Container)` (`src/action.zig`)

`action.From(Container)` iterates `std.meta.declarations(Container)`, skips non-function declarations, and parses each `pub fn` into a `RouteBase`:

- **Route ID**: Function name verbatim (`R.id == fnname`, e.g. `pub fn ping(...)` -> `.ping`).
- **Return type**: Must be `void` or `!void` (compile error for non-`void` payloads).
- **Parameters**: `anytype` parameters are rejected at comptime.
- **Call context vs. DI (important)**:
  - The first parameter is treated as `CallContext` **only if it is a tuple struct** (`@typeInfo(T).@"struct".is_tuple == true`, which includes `struct {}` and `struct { i64, u64 }`).
  - A **named (non-tuple) struct** as the first parameter is treated as a **DI dependency**, not call context (`CallContext` defaults to `struct {}`).
  - All remaining parameters are resolved via `inj.require(T)`.
  ```zig
  const Routes = struct {
      pub fn simple() void {}                                       // CallContext = struct {}
      pub fn onlyDI(dep: i64) void { ... }                          // CallContext = struct {}
      pub fn params(ctx: struct { i64, u64 }) !void { ... }         // CallContext = struct { i64, u64 }
      pub fn withDI(ctx: struct { i64 }, dep: *MySvc) !void { ... } // tuple ctx + DI
  };
  ```
- **Route capabilities**: `CapabilityType = enum { name }`. Supports `swap`, `wrap`, `requires(.name)`, `satisfies(...)`, `mod(.{ .name = "..." })`, `query(.name)`.

---

## Driver & Scheduler (`Driver`, `DriverBuilder`, `Scheduler`)

- **Builder**: `action.Driver.new(.action).listen(false).jobs(0).routes(routes).build()`
  - `listen` and `ErrorHandler` are accepted by `DriverBuilder` but ignored (`watch` is a no-op).
  - Reserves 1 event ID (`EventType = enum(u12) { call = block_start }` -> global `<key>_call`).
  - `Dependencies` merges all route dependencies plus `*core.mem.PersistentAllocator`.
- **Scheduler (`Scheduler(.action)`)**:
  - **`call(data: CallContext, extra: struct { inj: ?*dep.DepCtx = null }) !void`**:
    - Copies `correlation_id` from `extra.inj` (`EventProperties`; logs an error if unset) and calls `queue.tryPush(io, ev, 1ms)`.
    - **Gotcha**: Panics on `error.WouldBlock` (`@panic("Preemptive execution is not implemented!")`).
  - **`callLater(data: CallContext, extra: struct { inj: ?*dep.DepCtx = null }) !E`**:
    - Builds the `Event(ET, EV)` without pushing to the queue (for `cron.after` or `secret.registry.getOrRequest`).
  - **`callImmediate(data: CallContext, inj: *dep.DepCtx) anyerror!void`**:
    - Runs synchronously on the caller's thread as its own correlation hop: saves/restores `*EventProperties`, stamps the route inside `dispatch`, heap-allocates `E` via `TaggedAllocator.allocatorFor("callImmediate")`, and relays it to `core.scheduler.InternalSchedulerShim.recordIndirect` (even when the route returns an error).

---

## Route Metrics

- The mounted driver's `metrics_catalog` is derived from the final routes; `snapshotRouteMetrics()` reads the live per-route slots when metrics are enabled.
- Attach custom metrics with [`core.route_metrics.Attach`](./core.md#typed-metrics) or opt in to [`kwatcher.middleware.latency`](./runtime.md#runtime-middleware-kwatchermiddleware) before building the driver. Action does not know which middleware defines a metric.

---

## File Map (`packages/action/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-action` module, `check`/`test`/`fmt`/`docs` steps, sibling-or-vendored `kw_core` resolution
- `src/action.zig` — Full driver implementation (`kind`, `Driver`, `DriverBuilder`, `From`, `RouteBase`, `RouteParser`, `CapabilityType`/`Capability`, unit tests)

## Related Packages
- [core.md](./core.md) — `shared.DriverBuilder`, `InternalSchedulerShim`, `event.stampRoute`, `MPMCQueue`
- [config.md](./config.md) — Uses `action` routes for low-latency secret delivery callbacks
- [protocol.md](./protocol.md) — Uses `callLater` events with `secret.registry.getOrRequest`
