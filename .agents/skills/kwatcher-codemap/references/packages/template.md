# template (`packages/template`)

- **Module**: `@import("kw-placeholder")` (`.zon`: `.kw_placeholder`, v0.2.0, Zig 0.17.0+)
- **Layer**: 1 (Leaf Docgen & Drivers)
- **Build Options**: `.metrics` (`bool`, default `false` — emits `build_config` with `enable_metrics` and `metrics_package = "template"`), `.lib` (`bool`, default `all`), `.all` (`bool`, default `false`)
- **Build Steps**: `check` (builds static lib + runs `test` & `fmt`), `test`, `fmt` (also hooked into `check` and `install`), `docs`
- **Internal Dependencies**: `kw-core`, plus `klib`
- **Driver Kind**: `.placeholder` (`shared.DriverBuilder(DriverBuilder, false)` — no config path)

Starter scaffold for creating a brand-new kwatcher driver package, mirroring `packages/action` (non-listening, `jobs(0)`, no config).

---

## Copy-and-Rename Checklist & Gotchas

1. Copy `packages/template` to `packages/<driver>`.
2. Replace `placeholder` -> `<driver>` and `Placeholder` -> `<Driver>` across `build.zig`, `build.zig.zon`, and `src/driver.zig`. `src/driver.zig` intentionally stays named `driver.zig` so content-only `sed` never needs to rename files.
3. **Manual fixups missed by `placeholder`/`Placeholder` replacement**:
   - **`src/driver.zig` (`RouteBase.requires`)**: Update the ALL-CAPS `"PLACEHOLDER"` in `"Required capability '...' is not supported by PLACEHOLDER routes."`.
   - **`build.zig`**: Change `o.addOption([]const u8, "metrics_package", "template")` from `"template"` to `"<driver>"` so generated option modules do not collide when packages share `-Dmetrics`.
   - **`build.zig.zon`**: `.fingerprint = 0x5575c4c6bfde77d` encodes `.name`; run `zig build` once after renaming and paste the fingerprint Zig prints.
4. **Adding config or a background listener**:
   - Switch `shared.DriverBuilder(DriverBuilder, false)` to `true` and expose `pub const ConfigType = ...` on the builder (see `packages/amqp` or `packages/http`).
   - Implement `watch` / `stop` and use `ErrorHandler` / `listen` instead of discarding them.
   - Handler `init(...)` parameters are DI-injected at `.static` lifetime by `core.driver.Drivers.initAll`; take `core.mem.TaggedAllocator`, never raw `std.mem.Allocator`.

---

## Scaffolded Surface (`src/driver.zig`)

Top-level exports: `kind`, `Driver`, `DriverBuilder`, `From`, `CapabilityType`, `Capability`, `RouteBase`, `RouteParser`.

### `DriverBuilder` -> `PlaceholderHandler(block_start: u12)`
- Accepts `(driver_key, listen, _jobs, Routes, ErrorHandler)`; ignores `listen` and `ErrorHandler`.
- Declares `jobs`, `key`, `kind`, `RouteKeys` (`shared.EnumerateRoutes`), `CallContext` (`shared.UniteCallContext`), `Dependencies` (`shared.MergeDeps(Routes, &.{*PersistentAllocator})`), `map` (`shared.RouteMap`).
- Reserves 1 event ID: `EventType = enum(u12) { call = block_start }` (global `<key>_call`), `EventValues = union(EventType) { call: CallContext }`, `__block_end() -> block_start + meta.count(EventType)`.
- **`Yield(ET, EV, client_name)`**:
  - State: `queue: ?*MPMCQueue(E) = null` (`core.queue.StaticStrict`), `io: std.Io`; `accepts = server.genAccepts(ET, EventType)`.
  - **`Scheduler`**:
    - `call(data, .{ .inj = null }) !void`: Copies `correlation_id` from `extra.inj` (`EventProperties`), pushes to `queue` with 1ms timeout; panics on `error.WouldBlock` (`@panic("Preemptive execution is not implemented!")`).
    - `callLater(data, .{ .inj = null }) !E`: Builds `E` with `@field(ET, @tagName(key) ++ "_call")` without enqueuing.
    - `callImmediate(data, inj) anyerror!void`: Saves/restores `*EventProperties`, runs `dispatch(data, inj, true)` synchronously, heap-allocates `E` via `TaggedAllocator.allocatorFor("callImmediate")`, and relays to `core.scheduler.InternalSchedulerShim.recordIndirect`.
  - **Lifecycle & dispatch**: `init(io)`, `deinit`, `bind(queue)`, `scheduler()`, `watch(...)` (no-op), `stop()` (no-op), `handle(ehint, event, inj)` -> `dispatch` (calls `server.event.stampRoute` then `R.call(inj, rctx)`).

### `From(Container)`, `RouteBase`, `RouteParser`
- `From(Container)` iterates `std.meta.declarations(Container)`, skips non-functions, and parses each `pub fn` via `RouteParser().parse`.
- **Call context vs. DI**: First parameter becomes `CallContext` **only if it is a tuple struct** (`@typeInfo(T).@"struct".is_tuple`); otherwise `CallContext = struct {}` and all parameters are DI-resolved via `inj.require`.
- **`CapabilityType = enum { name }`**, **`Capability = union(CapabilityType) { name: []const u8 }`**.
- **`RouteBase(HandlerFac, parsed_id)`**: Exposes `Handler`, `id`, `CallContext`, `Dependencies`, `call`, `name` (formats `"placeholder: {s}"` via `TaggedAllocator`), `swap`, `wrap`, `requires`, `satisfies`, `mod`, `query`.
- **Gotchas / drift vs. `packages/action`**:
  - `RouteParser.parse` does **not** check for `void`/`!void` return payload or reject `anytype` parameters at comptime (unlike `packages/action`).
  - `const log = std.log.scoped(.placeholder)` is declared but unused; `call` / `callLater` log unset correlation IDs via `std.log.err`.

### Built-In Self-Checks & Tests
- `comptime` `core.driver.AssertDriver(Drv, .placeholder)` check on an empty `.routes(&.{})` driver.
- `comptime` ref-all-decls block covering 5 route signatures (`simple`, `emptyParams`, `params`, `withDI`, `onlyDI`), capability helpers, and `core.driver.Drivers` registration.
- Two unit tests (`call`, `callLater`) verifying the `<key>_call` global event enum lookup on `TestRegistry.Handlers(TestET, TestEV)[1]` (index 1, after the seeded `Internal` driver).

---

## Required Driver Contract (`core.driver.AssertDriver`)

- **Checked at comptime by `core.driver.AssertDriver(Drv, expected_key)`**:
  - `Drv` is `*const fn (comptime u12) type` accepting `block_start: u12`.
  - **Builder**: `__block_end`, `EventType` (`enum`), `EventValues` (`union`), `key == expected_key`, `jobs`, `Yield`, and optional `ConfigType` (must be `struct` if declared).
  - **Handler (`Yield(EventType, EventValues, "test")`)**: `Scheduler` (`type`), `accepts`, `init`, `deinit`, `bind`, `scheduler`, `watch`, `stop`, `handle`.
- **Also required by `Drivers` / `Server` (not checked by `AssertDriver`)**: `kind` (allocator tags & route stamping), `Dependencies` (DI verification), and optional `DependencyContext` (auto-applied by `DependencyContainer.new`).

---

## File Map (`packages/template/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-placeholder` module & static lib (`use_llvm = true`), `build_config` metrics options, `check`/`test`/`fmt`/`docs` steps, path dependencies on `kw_core`, `klib` dependency
- `src/driver.zig` — Skeleton non-listening driver satisfying `core.driver.AssertDriver`, with comptime ref-all-decls checks and scheduler unit tests

## Related Packages
- [core.md](./core.md) — `core.driver.AssertDriver`, `core.DriverRegistry` (`core.driver.Drivers`), `core.shared.DriverBuilder`
- [action.md](./action.md) — Reference non-listening driver that `template` mirrors
- [amqp.md](./amqp.md), [http.md](./http.md) — Reference listening / config-bearing drivers
- [app-wiring.md](../guides/app-wiring.md) — Shared 5-step driver pipeline
