# cron (`packages/cron`)

- **Module**: `@import("kw-cron")` (`.zon`: `.kw_cron`, v0.2.0)
- **Layer**: 2 (Generators, Protocols & Domain Drivers)
- **Build Options**: `.metrics` (`bool`, default `false`), `.lib` (`bool`, default `all`), `.all` (`bool`, default `false`)
- **Internal Dependencies**: `kw-core` (plus `klib`)
- **Driver Kind**: `.cron` (`shared.DriverBuilder(DriverBuilder, false)` — no config path)

6-field second-precision cron job and dynamic one-shot timer (`once` / `after`) driver. Next-fire timestamps (`run_at`) are computed against UTC wall time (`std.Io.Clock.real`), while the watcher sleeps on relative monotonic timeouts (`std.Io.Clock.awake`).

---

## Cron Grammar & `calcNext` (`src/template.zig`, `src/cron.zig`)

Comptime `Lexer` -> `Parser` -> `VM` compiles expressions into `VMSchedule` (`template.VM.Schedule`) bitfields:

- **Format**: `[name ]<sec> <min> <hour> <dom> <month> <dow>` (ASCII space `' '` delimited; multiple spaces collapsed, trailing spaces ignored).
  - Optional leading identifier (`[a-zA-Z_][a-zA-Z0-9_]*`, no hyphens/dots): **required** for route declarations in `From(Container)` (becomes `R.id`), **optional** for `Scheduler.once`.
- **Field extents & bitfields**:
  - `seconds`: `0..59` (`u60`), `minutes`: `0..59` (`u60`), `hours`: `0..23` (`u24`), `daysOfMonth`: `1..31` (`u31`, 1-based), `months`: `1..12` (`u12`, 1-based), `daysOfWeek`: `0..7` (`u8`).
- **Supported field syntax**: exact number `N`, wildcard `*`, inclusive range `A-B` (compile error if `A > B`), comma lists `a,b,c` (combinable with ranges/steps/wildcards, e.g. `*/6,*/4,0-10/2`), and steps `*/S`, `A-B/S`, `N/S` (steps from `N` to field end; compile error if `S == 0`).
- **Unsupported & gotchas**:
  - No month/weekday names (`JAN`, `MON`), `@daily`-style macros, `?`/`L`/`W`/`#`, tabs, or wrap-around ranges (`22-2`).
  - **`daysOfWeek` is parsed and stored in `VMSchedule.daysOfWeek` but ignored by `calcNext` / `nextOffset`** (unimplemented `TODO`).
  - `calcNext(timestamp, source)` returns `timestamp + delay` for `.delay`, or searches strictly forward from `timestamp + 1` in UTC `EpochSeconds` for `.schedule`. Note that `nextOffset` uses strict `< 59`/`< 23`/`< 11` boundary checks, which can mis-step schedules targeting exact upper-bound values (`59`, `23`, `12`).

---

## Route Declarations & `From(Container)` (`src/cron.zig`)

`cron.From(Container)` iterates `std.meta.declarations(Container)`, skips non-functions, and parses each `pub fn` name into a `RouteBase`:

- **Route ID & metadata**: Required leading name becomes `R.id` (e.g. `pub fn @"heartbeat_tick */5 * * * * *"()` -> `.heartbeat_tick`). Exposes `R.schedule` (`VMSchedule`), `R.meta` (`Meta{ .raw, .expression }`), and `R.name(inj)` (`"cron: <id>"`).
- **Parameters & return type**:
  - `RouteParser` treats the first parameter as `CallContext` if it is a tuple struct (`is_tuple == true`) and resolves all remaining parameters via `inj.require(T)` (named structs are DI dependencies).
  - **Constraint**: `handle()` invokes `try R.call(inj, .{})`, so cron handlers effectively take pure DI parameters (or an empty `struct {}` tuple first param); non-empty tuple call contexts will not compile under `handle()`.
  - Return type must be `void` or `!void` (error unions propagate via `try`; no `!?T` optional-null cancellation unwrap).
- **Route capabilities**: `CapabilityType = enum { name }`. `RouteBase` supports `swap`, `wrap`, `requires(.name)`, `satisfies(...)`, `mod(.{ .name = "..." })`, `query(.name)`.

---

## Driver, Watch Loop & `Scheduler` (`Driver`, `DriverBuilder`)

- **Builder**: `cron.Driver.new(.cron).listen(true).jobs(1).routes(routes).build()`
  - `jobs > 1` is a compile error (at most 1 watch task). `ErrorHandler` is accepted and ignored.
  - Reserves 1 event ID (`EventType = enum(u12) { trigger_job = block_start }` -> global `<key>_trigger_job`, payload `TriggerJobData{ .route: RouteKeys }`).
  - `Dependencies` merges all route dependencies plus `*core.mem.PersistentAllocator` (used to allocate `<kind>:<key>:once` and `<kind>:<key>:after` sub-allocators).
- **Watch loop, clocking & thread safety**:
  - Pending jobs live in a min-heap (`std.PriorityQueue` ordered by `run_at: i64`), pre-populated with all static routes in `init` using `std.Io.Clock.real`.
  - The watcher sleeps via `cond.waitTimeout` using `std.Io.Clock.awake` for `@max(0, head.run_at - now)` seconds, re-checking `Clock.real` on wakeup (wall-clock jumps are noticed after the current wait or next `cond.broadcast`).
  - Due recurring routes are popped, re-scheduled via `calcNext(@max(now, sch.run_at), sch.source)` under `mutex`, then pushed to `queue.?.push(...)` (blocking). `handle()` calls `core.event.stampRoute` before `R.call(inj, .{})`.
  - Thread safety: `mutex: std.Io.Mutex` guards the heap (`lockUncancelable` in `detach`/`cancel`/`deinit`; cancelable `try lock` elsewhere), `cond.broadcast` wakes the watcher on changes and `stop()`, `should_run` is atomic (`.acquire`/`.release`), and sequence counters in `once`/`after` use monotonic `@atomicRmw`.
- **Concrete `Scheduler` (`Yield(ET, EV, client_name).Scheduler`)**:
  - `once(comptime schedule: []const u8, event: E) !Id` — comptime-parsed one-shot cron job (optional name prefix). Returns `Id{ .anonymous = "<event_type>_[<name>_]once_<seq>" }` (borrowed from `Schedule`, freed on fire/cancel).
  - `after(time_s: i64, event: E) !Id` — one-shot delayed event scheduled for `Clock.real + time_s`. Returns `Id{ .anonymous = "<event_type>_after_<seq>" }`. **Gotcha**: `after()` leaves `Schedule.alloc = null`, so its ID string in `after_allocator` is not freed on `Schedule.deinit()` (unlike `once()`).
  - `cancel(target: Id) ?void` / `detach(target: Id) ?Schedule` — `O(n)` lookup and removal of a `.route` or `.anonymous` job (`cancel` deinits the removed `Schedule`; `detach` transfers ownership to the caller).
  - `resurrect(route: RouteKeys) !void` — idempotently re-arms a cancelled static route job (no-op if already scheduled).
  - `query(job: Id, allocator) !?JobInfo` — `O(n)` snapshot (`null` if absent). Caller owns `id` and `on_invoke_action`; `kind` (`"route"` / `"anonymous"`) is static.
  - `list(allocator) ![]JobInfo` — snapshots all pending jobs in **heap order (not fire order)**. Caller must free each `ji.id`, `ji.on_invoke_action`, and the returned slice.
  - `trigger(target: Id, extra: struct { inj: ?*dep.DepCtx = null }) !?void` — fires any scheduled `.route` or `.anonymous` job immediately as an **extra run** without modifying or removing the scheduled entry (`null` if absent). Copies `correlation_id` from `extra.inj` (`core.event.Properties`; logs error if unset) and calls `queue.?.tryPush(io, ev, 100)` (100 ns). **Gotcha**: panics on `error.WouldBlock` (`@panic("Preemptive execution is not implemented!")`) or if `queue == null`.
  - Note: `Id` (`union(enum) { route: RouteKeys, anonymous: []const u8 }`, with `eql`/`deinit`/`dupe`) and `Schedule` are private to `Yield`; pass anonymous enum literals like `.{ .route = .my_job }`.

---

## Type-Erased Shim & DI (`SchedulerShim`, `defaultFor`)

- **`ShimId`**: `union(enum) { route: []const u8, anonymous: []const u8 }` (borrowed strings).
- **`JobInfo`**: `{ oneshot: bool, scheduled_for: i64, kind: []const u8, id: []const u8, on_invoke_action: []const u8, source: TimingSource }` where `TimingSource = union(enum) { schedule: VMSchedule, delay: i64 }`.
- **`SchedulerShim`**: Non-generic vtable exposing `query`, `list`, `cancel`, `resurrect`, and `trigger(id, inj)` (excludes `once`/`after` and `detach` because they reference app-generic `Event`/`Schedule` types). Unknown `.route` names return `null` on `query`/`cancel`/`trigger` and `error.UnknownRoute` on `resurrect`.
- **`SchedulerBridge(RealScheduler)` & `BridgeShimCtx(RealScheduler)`**: Runtime `stringToEnum(RouteKeys, ...)` adapter and lazy DI factory (`shimSchedulerFac(real_sched)` — note lazy `if (self.bridge == null)` initialization is unsynchronized).
- **DI Wiring (`defaultFor(comptime drv: core.DriverRegistry)`)**: Wire with `.with(.<cron_key>, cron.defaultFor(registry), allocator)` (e.g. `cron.defaultFor(drivers.drivers)`). Registers `*BridgeShimCtx` statically under `.all` so every mount—including IntrospectUI—can inject `cron.SchedulerShim`; `category` must match the cron driver key in `drv.DriverKeys()`.

---

## File Map (`packages/cron/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-cron` module (`use_llvm = true` on lib/tests), `check`/`test`/`fmt`/`docs` steps, sibling-or-vendored `kw_core` + `klib` resolution
- `src/cron.zig` — `kind`, `Driver`, `DriverBuilder`, `VMSchedule`, `Meta`, `TimingSource`, `JobInfo`, `ShimId`, `SchedulerShim`, `SchedulerBridge`, `BridgeShimCtx`, `defaultFor`, `CapabilityType`/`Capability`, `From`, `RouteBase`, `RouteParser`, `calcNext`, unit tests
- `src/template.zig` — Internal comptime 6-field cron `Lexer`, `Parser`, and bitfield `VM` (`VM.Schedule`), unit tests

## Related Packages
- [core.md](./core.md) — `shared.DriverBuilder`, `DriverRegistry`, `PersistentAllocator`, `event.stampRoute`, `MPMCQueue`
- [docgen-cron.md](./docgen-cron.md) — IntrospectUI tab consuming `SchedulerShim` (`list`, `trigger`, `cancel`, `resurrect`)
- [protocol.md](./protocol.md), [config.md](./config.md), [auth-oidc.md](./auth-oidc.md), [amqp.md](./amqp.md) — Stitch background timer containers into cron
