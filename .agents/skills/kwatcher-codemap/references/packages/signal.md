# signal (`packages/signal`)

- **Module**: `@import("kw-signal")` (`.zon`: `.kw_signal`, v0.2.0, `minimum_zig_version = "0.17.0"`)
- **Layer**: 1 (Leaf Docgen & Drivers)
- **Build Options**: `.metrics` (`bool`, default `false`, forwarded to `kw_core` and exposed via `build_config` with `metrics_package = "signal"`), `.lib` (`bool`, default `.all`), `.all` (`bool`, default `false`)
- **Build Steps**: `check` (`lib` + `fmt`), `test` (`run_tests`; `lib` also depends on `run_tests`), `fmt` (checks `src/`, `build.zig`, `build.zig.zon`; wired into `check` and install), `docs` (`docs/`)
- **Internal Dependencies**: `kw-core` (sibling-or-vendored via `kwDependency`, gated on `../../.kw-workspace`) plus `klib`
- **Driver Kind**: `.signal` (`shared.DriverBuilder(DriverBuilder, false)` — no config path)

Linux-only (`supported = builtin.os.tag == .linux`) POSIX signal driver using a raw `rt_sigtimedwait` listener loop for OS signal handling and graceful server shutdown.

---

## Signals, Masking & Startup Rules (`src/signal.zig`)

- **`Signal = enum(u32)`**: 31 standard Linux signals backed by `@backingInt(std.os.linux.SIG.<NAME>)`: `HUP`, `INT`, `QUIT`, `ILL`, `TRAP`, `ABRT`, `FPE`, `KILL`, `BUS`, `SEGV`, `SYS`, `PIPE`, `ALRM`, `TERM`, `USR1`, `USR2`, `CHLD`, `PWR`, `STKFLT`, `CONT`, `STOP`, `TSTP`, `TTIN`, `TTOU`, `URG`, `XCPU`, `XFSZ`, `VTALRM`, `PROF`, `WINCH`, `POLL` (real-time signals are not included). `toSig(s: Signal) std.os.linux.SIG` converts to the kernel enum.
- **`SignalInfo`**: Alias for `std.os.linux.siginfo_t` (defined on all targets so route containers compile cross-platform).
- **`routedSigset(comptime Rs: []const type) std.posix.sigset_t`**: Builds a signal mask containing every `R.signum` in `Rs`, **silently excluding `.KILL` and `.STOP`** (unblockable/uncatchable).
- **`blockRouted(comptime Rs: []const type) void`**: Blocks `routedSigset(Rs)` process-wide via `std.posix.sigprocmask(SIG.BLOCK, &mask, null)` on Linux; **comptime no-op on non-Linux**.
- **Startup requirements**:
  1. Call `signal.blockRouted(signal_routes)` in `main` **before** spawning any threads so worker threads inherit the blocked signal mask.
  2. Gate `.registerHandler(signal_driver)` on `signal.supported` (or `builtin.os.tag == .linux`) — instantiating `SignalHandler(block_start)` on non-Linux is a `@compileError`.

---

## Route Declarations & `From(Container)` (`src/signal.zig`)

`signal.From(Container)` iterates `std.meta.declarations(Container)`, skips non-function declarations, and parses each `pub fn` into a `RouteBase`:

- **Function name syntax**: Strictly two space-separated tokens: `"<SIG> @<identifier>"` (e.g. `pub fn @"INT @shutdown-int"(...)`).
  - `<SIG>` must match a field of `Signal` (no `SIG` prefix). Missing identifier, extra tokens, unknown signal name, missing `@`, or empty identifier (`"@"`) are compile errors.
  - `R.id` is the stripped identifier (`"shutdown-int"`), `R.signum` is the `Signal` tag, and `R.meta` is `Meta{ .raw = fnname }`.
  - **Gotcha (`KILL`/`STOP`)**: `Signal` contains `.KILL` and `.STOP`, so `From` currently accepts routes declaring them without a compile error, but `routedSigset` excludes them so they are never blocked or delivered.
- **Parameters & return type**:
  - `anytype` parameters are rejected at comptime.
  - The **first parameter is mandatory and must be `signal.SignalInfo`** (`CallContext = SignalInfo`).
  - All remaining parameters (`fargs[1..]`) are resolved via `inj.require(T)`.
  - Return type: `void` or `!void` (checked via `klib.meta.Return(f)`: `.error_union` is `try`-unwrapped; non-error-union return values are ignored).
- **Route helpers & capabilities**:
  - `ForSignal(comptime signum: Signal, comptime Rs: []const type) []const type` filters routes matching a signal at comptime.
  - `CapabilityType = enum { name, signal }`, `Capability = union(CapabilityType) { name: []const u8, signal: Signal }`.
  - Supports `swap`, `wrap`, `requires(.name | .signal)`, `satisfies(...)`, `mod(.{ .name = "..." })`, `mod(.{ .signal = .HUP })`, `query(.name | .signal)` (preserving `meta.raw`). `Route.name(inj)` allocates `"signal: {raw}"` via `TaggedAllocator`.

---

## Pre-Built Shutdown Routes (`src/default.zig`)

`signal.default.Shutdown` provides two routes that require `kw-core`'s `InternalSchedulerShim` and call `try scheduler.shutdown(.{ .inj = inj })`:
- `pub fn @"INT @shutdown-int"(_: SignalInfo, inj: *dep.DepCtx) !void`
- `pub fn @"TERM @shutdown-term"(_: SignalInfo, inj: *dep.DepCtx) !void`

```zig
const signal_routes = signal.From(MyRoutes) ++ signal.From(signal.default.Shutdown);
```

---

## Driver, Listener & Fan-Out Dispatch (`Driver`, `DriverBuilder`)

- **Builder**: `signal.Driver.new(.signal).listen(true).jobs(1).routes(signal_routes).build()`
  - Enforces `.listen(true)` and `.jobs(1)` at comptime (`@compileError` otherwise).
  - `ErrorHandler` is accepted by `DriverBuilder` and ignored.
  - Reserves 1 event ID (`EventType = enum(u12) { signal = block_start }` -> global `<key>_signal`) with payload `SignalData { signal_info: SignalInfo, signum: Signal }` (implements `write` formatting `.{.signame = "...", .signum = N}`).
  - `Dependencies` merges all route dependencies plus `*core.mem.PersistentAllocator`.
  - `Scheduler` is an empty handle (`struct { parent: *Self }`) with no scheduling methods.
- **Listener (`watch` / `watch_inner` / `stop`)**:
  - `watch` spawns `watch_inner` via `group.concurrent(io, watch_inner, .{self})`.
  - `watch_inner` loops while `@atomicLoad(bool, &self.should_run, .acquire)`, calling raw Linux `syscall4(.rt_sigtimedwait, ..., @sizeOf(std.os.linux.sigset_t))` on `routedSigset(Routes)` with a **2-second** timeout (`timespec{ .sec = 2, .nsec = 0 }`).
  - Only routed signals are dequeued; unrelated standard and real-time signals remain pending untouched.
  - `EINTR` (`error.Interrupted`) and `EAGAIN` (`error.WouldBlock`) continue the loop; `EINVAL` panics; unexpected errnos are `unreachable`.
  - Received signals push `<key>_signal` onto `queue` with `.correlation_id = .unset` (`error.Canceled` exits the loop).
  - `stop()` stores `should_run = false` (`.release`); shutdown latency is up to the 2s `rt_sigtimedwait` timeout.
- **Multi-handler fan-out & tracing (`handle` / `dispatch`)**:
  - Multiple routes may target the same signal — all routes returned by `ForSignal(signum, Routes)` run in declaration order.
  - Before each route, `props.correlation_id` is restored to its pre-dispatch `origin` and `core.event.stampRoute` stamps the route so siblings get independent traces rather than chaining.
  - Because `kw-core` records the main queue event once with the **last** route's properties, every earlier sibling (`ri != R.len - 1`) heap-allocates a copy of `E` via `TaggedAllocator.allocatorFor("signal")` with its stamped `props.*` and relays it through `InternalSchedulerShim.recordIndirect`.
  - **Gotcha**: `try Route.call(...)` short-circuits; if an earlier handler for a signal returns an error, subsequent sibling handlers for that same signal do not run.

---

## File Map (`packages/signal/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-signal` module, optional static lib (`-Dlib`), `check`/`test`/`fmt`/`docs` steps, sibling-or-vendored `kw_core` + `klib` resolution
- `src/signal.zig` — Full driver implementation (`kind`, `Driver`, `DriverBuilder`, `supported`, `Signal`, `toSig`, `SignalInfo`, `default`, `ForSignal`, `routedSigset`, `blockRouted`, `From`, `CapabilityType`/`Capability`, `Meta`, `RouteBase`, `RouteParser`, comptime `AssertDriver` check, 2 unit tests)
- `src/default.zig` — `signal.default.Shutdown` (`INT @shutdown-int` and `TERM @shutdown-term` graceful shutdown routes)

## Related Packages
- [core.md](./core.md) — `shared.DriverBuilder`, `InternalSchedulerShim`, `event.stampRoute`, `MPMCQueue`
- [docgen-signal.md](./docgen-signal.md) — Build-time signal manifest projection & IntrospectUI tab (list handlers & send allowlisted signals)
- [app-wiring.md](../guides/app-wiring.md) — Blocking signals early in `src/main.zig`
