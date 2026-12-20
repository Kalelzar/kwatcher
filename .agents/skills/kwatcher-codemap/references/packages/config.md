# config (`packages/config`)

- **Module**: `@import("kw-config")` (`.zon`: `.kw_config`, v0.2.0)
- **Layer**: 1 (Leaf Docgen & Drivers)
- **Build Options**: `.metrics` (`bool`, default `false`), `.test-client` (`bool`, default `false`; passed on to `kw-protocol` only when set; fails the build when the resolved kw-protocol doesn't declare it, e.g. a standalone checkout's `vendor/protocol`: workspace only), `.lib` (`bool`, default `.all`), `.all` (`bool`, default `false`)
- **Internal Dependencies**: `kw-core`, `kw-protocol` (sibling-or-vendored via `kwDependency`)

Provides secret-backed configuration fields (`Secret(T)`) resolved asynchronously via the `.secret` protocol, driver config secretization/materialization (`Secretize` + `Resolver.Provide`), and `${ENV}` environment-variable expansion over loaded config structs.

---

## Public Exports (`src/root.zig`)

- **Secret fields (`src/secret_field.zig`)**: `Secret`, `Secretize`, `Resolved`, `snapshot`, `bindings`, `Binding`, `isSecret`, `containsSecret`
- **Resolution (`src/resolver.zig`)**: `Resolver`, `Options`, `parseValue`
- **Env expansion (`src/env.zig`)**: `env` (`expand`, `expandWith`, `expandString`, `EnvironLookup`, `Lookup`, `Error`)

*(Path helpers `FieldAt`, `fieldAt`, and `fieldAtConst` are `pub` in `src/secret_field.zig` but not re-exported from `src/root.zig`.)*

---

## Secret-Backed Fields & Type Machinery (`src/secret_field.zig`)

A config schema declares secret-backed fields as `Secret(T)`. The JSON file carries only `"@<identifier>"`; the schema type is the runtime type, so standard `std.json` loading works unchanged.

- **`Secret(comptime T: type)`**:
  - **Fields & sentinels**: `kw_config_secret = {}`, `Value = T`, `State = enum(u8) { empty, writing, ready }`, `identifier: []const u8 = ""`, `state: std.atomic.Value(u8)`, `value: T = undefined`.
  - **Reference validation (`fromRef(ref) -> error{InvalidSecretReference}!Self`)**: Requires `ref.len >= 2`, leading `'@'`, no `'@@'` (reserved for future escape), and identifier bytes `>= 0x20` excluding `'"'` and `'\\'`. Strips leading `'@'` into `identifier`.
  - **JSON hooks**: `jsonParse` parses a string and validates via `fromRef`, logging a `warn` (`.kw_config`) and returning `error.UnexpectedToken` on invalid references. `jsonStringify` emits `"@<identifier>"` verbatim so plaintext never leaks into dumps/docgen.
  - **Thread-safe write-once slot**: `set(v: T) bool` does a `cmpxchgStrong` (`empty -> writing`, `.acq_rel`/`.acquire`), stores `value`, and publishes `ready` (`.release`). Returns `false` if already claimed (caller retains ownership of `v`). `get() ?T` and `isResolved() bool` read `state` with `.acquire`.
- **`bindings(Config) -> []const Binding`** (`Binding = struct { path: []const u8, Value: type }`):
  - Walks `Config` in declaration order (dotted paths like `"app.api_token"`).
  - **Structural rules (enforced at comptime)**: `Config` must be a struct; `Secret(T)` may only appear on plain `.auto` struct paths — compile errors if inside tuples, `packed`/`extern` structs, structs declaring custom `jsonParse`, or under optionals, slices, pointers, arrays, or unions.
- **`isSecret(T)` / `containsSecret(T)`**: Direct sentinel check vs. recursive comptime walk across structs, optionals, arrays, pointers, and unions (`@setEvalBranchQuota(1_000_000)`).
- **`Resolved(T)` & `snapshot(T, *const T) -> Resolved(T)`**:
  - Collapses every `Secret(U)` to `?U` (default `null`) and returns secret-free types unchanged (`Resolved(T) == T`, preserving their decls and defaults). Rebuilt parent structs lose defaults.
  - `snapshot` copies the current resolution state point-in-time; safe to hold permanently because resolved slots are write-once and persistent-allocated.
- **`Secretize(T, paths: []const []const u8) -> type`**:
  - Rebuilds a driver's plain `.auto` non-tuple config struct, replacing each dotted path's `U` with `Secret(U)` (`paths.len == 0` returns `T` unchanged).
  - Comptime-rejects missing paths or a path that is both a leaf and a prefix. Secretized fields and their ancestor structs lose default values so the `"@ref"` must come from JSON.

---

## Resolution Driver & DI Wiring (`src/resolver.zig`)

`kw_config.Resolver(Config, options)` binds a config type to `kw-protocol`'s `.secret` registry (`protocol.secret.registry`) and generates cron, action, lifecycle, and DI surfaces:

```zig
const SecretConfig = kw_config.Resolver(Config, .{
    .protocols = protocols,
    .projections = &.{"app"}, // exposes Resolved(AppConfig) in addition to Resolved(Config)
    .schedulers = struct {
        pub fn Action() type { return Scheduler(.action); } // lazy to break comptime cycle
    },
});
```

- **`Options` & defaults**:
  - `protocols: []const protocol.Kind` (required) — if `bindings.len > 0`, comptime-requires both `.secret` and `.client_registration`.
  - `schedulers: ?type = null` — lazy action scheduler accessor; when `null`, drops the callback path and resolves via cron polling only. When set, comptime-verifies `ASched.callLater` includes `kw_config_apply`.
  - `projections: []const []const u8 = &.{}` — extra dotted config paths to expose as `Resolved(SubType)` via `Deps`.
  - `backoff_initial_s: u64 = 30`, `backoff_max_s: u64 = 600` — doubling retry backoff bounds.
  - `forbidden_prefixes: []const []const u8 = &.{ "driver.amqp", "server", "protocols" }` — comptime-forbids `Secret(T)` under bootstrap-critical paths (segment-boundary match: exact path or `prefix ++ "."`).
- **Generated surfaces**:
  - `bindings`: Comptime `[]const Binding` for `Config`.
  - `Timers`: `pub fn @"kw_config_secret_resolve */10 * * * * *"(inj: *dep.DepCtx) !void` calling `tick(inj)` — stitch via `++ cron.From(SecretConfig.Timers)` (or call `SecretConfig.tick(inj)` from an app-owned timer for a custom cadence).
  - `Lifecycle`: `pub fn @"START @kw-config-resolve"(inj: *dep.DepCtx) !void` calling `tick(inj)` — stitch via `.lifecycle(core.lifecycle.From(SecretConfig.Lifecycle))` to kick off resolution immediately at startup.
  - `Actions`: `pub fn kw_config_apply(ctx: struct { usize }, inj: *dep.DepCtx) !void` — stitch via `++ action.From(SecretConfig.Actions)` (required when `.schedulers != null`).
  - `Deps`: Wire via `.with(.all, SecretConfig.Deps, allocator)`. Registers per-require snapshot factories (`Resolved(Config)` + each `options.projections` path). Comptime-checks container `Config` matches.
  - `Provide(comptime path: []const u8, comptime Plain: type)`: Completing DI factory for a `Secretize`d driver config subtree — register at the driver's category in place of `default.config(Plain, path)`. `Context.completedFac(conf: *Config) !*Plain` returns `error.SecretUnresolved` until all slots in `path` resolve, then atomically (`empty -> writing -> ready` CAS, concurrent callers spin-wait) materializes and caches a single `*Plain` (preserving `Plain`'s decls).
- **Resolution mechanics & `parseValue`**:
  - `tick` requires `*Config`, `*protocol.secret.registry`, `*PersistentAllocator` (tag `"kwatcher:protocol:secret:tick"`), `std.Io` (`Clock.real`), and `protocol.secret.Scheduler`. Checks registry cache first, then arms `reg.getOrRequest` with a `callLater(.{ .kw_config_apply = .{i} })` heap event (or publishes `secret-get` directly when polling-only). Unanswered requests warn and re-publish `secret-get` forever on a doubling backoff without re-arming callbacks.
  - `applyIndex` (tag `"kwatcher:protocol:secret:apply"`) reads the registry cache and calls `applySlot`.
  - **`parseValue(T, allocator, plaintext) !T`**: Raw `allocator.dupe(u8, plaintext)` for `[]const u8`/`[]u8`; `std.json.parseFromSliceLeaky(T, allocator, plaintext, .{ .allocate = .alloc_always })` for all other types. Parse errors log `err` and keep the slot unresolved so a corrected delivery can still succeed.
- **Gotchas**:
  - `Provide` cannot be used for configs consumed eagerly during driver init (init runs before AMQP/secret resolution can execute).
  - `Deps` always registers its static projection contexts on `.all`, ignoring the `category` passed to `.with(...)`.
  - Per-binding retry state (`states`) and `Provide` caches live in comptime-scoped static `var`s per `Resolver` / `Provide` instantiation.
  - On a write-once `slot.set` race loss, `[]const u8`/`[]u8` values are freed, while interior allocations of JSON-parsed composite values leak (bounded to at most one loser per binding).

---

## Environment Variable Expansion (`src/env.zig`)

- **`Error`**: `error{ MissingEnvVar, UnterminatedEnvRef } || std.mem.Allocator.Error`
- **`expand(T, allocator, environ: *const std.process.Environ.Map, value: *T) Error!void`**: Walks `value` using `EnvironLookup` (dupes values from `environ`, since Zig 0.17 has no global env) and rewrites strings containing `${NAME}` in `allocator` (typically the config arena).
- **`expandWith(T, allocator, value: *T, lookup: anytype) Error!void`**: Same walk with a custom lookup — accepts either a `Lookup` function (`*const fn (Allocator, []const u8) Allocator.Error!?[]u8`) or any struct/value exposing a `.lookup(allocator, name)` method.
- **`expandString(allocator, text, lookup) Error!?[]u8`**: Returns `null` (no allocation) if `text` has no `"${"`. Replaces every `${NAME}` (including empty values); leaves bare `$NAME` untouched. Logs `warn` and returns `error.UnterminatedEnvRef` on missing `}` or `error.MissingEnvVar` when lookup returns `null`.
- **Traversal & gotchas**:
  - Recurses into structs (skipping `is_comptime` fields), tagged unions (active tag), optionals (non-null), arrays, `[]u8`/`[]const u8` slices, and slices of compound types (`pointer`, `optional`, `array`, `struct`, `union`).
  - Skips `Secret(T)` slots, non-slice pointers, and untagged unions (`tag_type == null`).
  - **Mutability gotcha**: Recursing into `[]const Elem` slices uses `@constCast(item)` assuming arena/mutable storage (as produced by JSON parsing); slices pointing to comptime/rodata literals containing `${...}` will fault if expanded.

---

## File Map (`packages/config/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-config` module (`v0.2.0`), static lib (`use_llvm = true`), `check`/`test`/`fmt` steps, sibling-or-vendored `kw_core`/`kw_protocol` resolution
- `src/root.zig` — Public module re-exports
- `src/secret_field.zig` — `Secret(T)`, `isSecret`, `containsSecret`, `Binding`, `bindings`, `FieldAt`/`fieldAt`/`fieldAtConst`, `Resolved`, `snapshot`, `Secretize`, unit tests
- `src/resolver.zig` — `Options`, `Resolver` (`bindings`, `Timers`, `Lifecycle`, `Actions`, `tick`, `Deps`, `Provide`), `parseValue`, unit tests
- `src/env.zig` — `Error`, `EnvironLookup`, `Lookup`, `expand`, `expandWith`, `expandString`, unit tests

## Related Packages
- [core.md](./core.md) — `core.meta`, `core.deps`, `core.lifecycle`, `PersistentAllocator`/`TaggedAllocator`
- [protocol.md](./protocol.md) — `.secret` / `.client_registration` protocols and `protocol.secret.registry`
- [action.md](./action.md), [cron.md](./cron.md) — Host `SecretConfig.Actions` and `SecretConfig.Timers`
