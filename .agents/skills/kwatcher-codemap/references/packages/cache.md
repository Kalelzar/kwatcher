# cache (`packages/cache`)

- **Module**: `@import("kw-cache")` (`.zon`: `.kw_cache`, v0.2.0, `minimum_zig_version = "0.17.0"`)
- **Layer**: 3 (Core Consumers & Transport)
- **Build Options**: `.metrics` (`bool`, default `false` — sets `build_config.enable_metrics` & `metrics_package = "cache"`, propagated to `kw-core`), `.lib` (`bool`, default `all`), `.all` (`bool`, default `false`)
- **Dependencies**: `kw-core` (sibling `../core` when `../../.kw-workspace` exists, else `vendor/core`), `klib`

Comptime-configured memory, file, LRU, TTL, and tiered caching integrated with kwatcher's DI container. Both TTLs (whole seconds) and lookup timings (nanoseconds) use `std.Io.Clock.awake`.

---

## Exports & Runtime Handle (`src/cache.zig`, `src/hotcold.zig`)

Public root exports: `Cache`, `HotCold`, `SetBuilder`, `EvictionStrategy`, `Residency`, `Expiration`, `Tiered` (`tiered_cache.Cache`), `context` (`memory`, `file`, `tiered`), `eviction` (`lru`, `ttl`), `metrics`, `autoCacheWithContexts`, `autoPushWithContexts`. (`byte_serializer.zig` is internal to `file_cache.zig`.)

- **`HotCold(Data)`**: `{ action_name: []const u8, key: []const u8, hot, cold, push }` with `interface(*const @This()) HotCold(Data)`. `SetBuilder.build()` sets `action_name = "cache " ++ key`.
- **`Cache(Data)`**: DI-injected handle `{ config: HotCold(Data), inj: *dep.DepCtx }`:
  - **`get(invariant: anytype) !Data`**: Calls `config.hot`, falling back to `config.cold` if there is no hot callback, else `error.NullCacheCalled`.
  - **`push(data: Data, invariant: anytype) !?Data`**: Calls `config.push`, else `error.ReadOnly`. `autoPushWithContexts` currently always returns `null`.
  - `invariant` is passed type-erased as `*anyopaque` and cast to `*@Tuple(InvList)` inside handlers — callers must pass a tuple matching the declared `Invariant` types (e.g. `.{id}`).
- **`autoCacheWithContexts(Data, Invariant, Contexts)` / `autoPushWithContexts(...)`**:
  - Lookups resolve contexts from the current `DepCtx` and scan them in order. On hit at tier `i`, promotes into hotter tiers `0..i` (calling `Data.dupe(other_ctx.allocator, &r)` if `Data` is a struct with `pub fn dupe`, else copying by value).
  - On miss across all tiers, invokes `config.cold` (or returns `error.CacheMiss`), writes the result to every tier `0..N` (**without** `Data.dupe`), and returns it. `autoPushWithContexts` writes to all tiers (also without `Data.dupe`).
  - **Key hashing (`hashingStrategy`)**: Bit-packs simple invariants totaling `<= 64` bits into `u64` (fast path implemented for `u64`, `usize`, `u32`, `u16`, `u8`, `u1`); falls back to `std.hash.Wyhash` + `autoHashStrat(..., .DeepRecursive)` for oversized/non-simple types.

---

## Builders & Context Backends (`src/set_builder.zig`, `src/context.zig`)

```zig
const Built = cache.context.memory.Cache(Data, .{u64})
    .key(.my_cache)                                          // required (enum literal -> @tagName)
    .cold(coldLoaderFn)                                      // optional cold-path loader
    .evict(.none | .lru)                                     // default: .none
    .residency(.{ .count = N } | .{ .bytes = N } | .{ .unlimited = {} }) // default: .unlimited
    .expiration(.{ .absolute = secs } | .{ .sliding = secs } | .{ .unlimited = {} }); // seconds!
const Static = cache.context.memory.Container(Built, "pkg:my_cache");
```

- **`SetBuilder(Data, Invariant)`** (`src/set_builder.zig`): Supports `.new()`, `.key`, `.hot`, `.hotRaw`, `.cold`, `.push`, `.pushRaw`, `.evict`, `.residency`, `.expiration`, `.find`, `.TypeFor` / `.interface` (-> `HotCold(Data)`), `.build()`. Compile error if `.key(...)` is omitted.
- **`context.memory`** (`src/memory_cache.zig`):
  - `Context(Data)`: `id = "memory"`, `data_ownership = .owned`, `key_type = .raw`. Backed by `std.ArrayHashMapUnmanaged(u64, Data, RawHashContext, false)` (`hash` truncates `u64` to `u32`). Methods: `init(io, allocator, name)`, `get`, `getPtr`, `put`, `putBorrowed` (deprecated alias), `len`, `remove` (`swapRemove`), `ensure`, `deinit`.
  - `Resolver(Data, Eviction, Residency, Expiration)`: Layers `eviction.ttl.Context` (inner) and `eviction.lru.Context` (outer) over `memory.Context`.
  - `Container(config, tag)` / `Dependencies(...)`: DI static container exposing `contextFactory(self, io: std.Io, persistent_owner: *PersistentAllocator) !*ContextType`, `cacheFactory(inj, intf) Cache(Data)`, and `deconstruct(self)`. Allocates the context once from `persistent_owner.allocatorFor(tag)`.
- **`context.file`** (`src/file_cache.zig`, `src/byte_serializer.zig`):
  - `Context(Data)`: `id = "file"`, `data_ownership = .transient`, `key_type = .hash`. `init(io, environ: *const std.process.Environ.Map, allocator, name)` opens/creates `<base>/<name>` under `$XDG_CACHE_HOME` or `$HOME/.cache` (`error.EnvironmentVariableNotFound` if neither set).
  - Keys are sharded by 16-char hex into `<hex[0..2]>/<hex[2..4]>/<hex[4..16]>`. Values are serialized via internal `byte_serializer` (version `1`, magic byte `0x64`, big-endian ints/enums/structs/optionals/slices; deserialized slices allocate from the cache's persistent allocator). `ensure` is a no-op; `getPtr` is not implemented.
  - `Resolver`: Compile-errors on `.absolute` / `.sliding` TTL (`"File cache does not support TTL eviction yet."`).
  - `Container(config, tag)`: `contextFactory` injects `(io, environ, persistent_owner)`.
- **`context.tiered` / `cache.Tiered`** (`src/tiered_cache.zig`):
  - `Cache(Data, Invariant, Tiers)` takes a struct mapping tier names to `Resolver` functions (e.g. `.{ .hot = ..., .cold = ... }`). `.evict`, `.residency`, `.expiration` accept matching per-tier structs; `.key` and `.cold` broadcast to all tiers. `Container(config, index, tag)` builds a DI container per tier index.

---

## Eviction & TTL Wrappers (`src/eviction.zig`, `src/lru.zig`, `src/ttl.zig`)

- **`eviction.ttl.Context(StorageContextType, Exp)`** (`src/ttl.zig`):
  - `id = StorageContext.id ++ ":ttl"`, preserves `data_ownership` and `key_type`. Stores `Node(Data) { data, expires_at: u64 }`.
  - Uses **`std.Io.Clock.awake`** truncated to **whole seconds** (`Expiration.{absolute,sliding}` values are in **seconds**, not ms; `.unlimited` is a compile error).
  - Lazy expiration on `get`/`getPtr` when `v.expires_at < nowSeconds()`; `.sliding` refreshes `expires_at = time + r` on hit.
- **`eviction.lru.Context(StorageContextType, Residency)`** (`src/lru.zig`):
  - Dispatches on `StorageContext.data_ownership`: `.owned` -> `DirectContext` (`id ++ ":lru"`, stores `*Node(Data)` directly in backing map); `.transient` -> `IndexedContext` (`id ++ ":lru_indexed"`, keeps a separate `u64 -> *Node(void)` `MetaTable` in memory).
  - `.unlimited` is a compile error. `.count` sets `max_size = c`; `.bytes` sets `max_size = @divFloor(b, elementSize)` where `elementSize` is `@sizeOf(*Node(Data)) + @sizeOf(Data) + 64` (Direct) or `8 + @sizeOf(Node(void)) + @sizeOf(Data) + 64` (Indexed).
  - Evicts from `prio.back` on `put` when the cache is at capacity, reusing the evicted node allocation. Storage accounts for the removal.

---

## Cache Metrics

- Static memory/file owners opt in through `metric_source`, bound at server startup and captured in `snapshot.components`. Lazy owners appear only after initialization. Groups carry the declared `cache_key` (not an entry key), `cache_type`, `cache_owner` tag, and static binding scope. Distinct owners with identical metric identities are rejected at startup.
- Automatic lookup paths count hits and misses per consulted tier and measure lookup duration (including errors, excluding promotion and cold computation). `kwatcher_cache_lookup_duration_nanoseconds` is distinct from the route latency histogram.
- `kwatcher_cache_size` counts resident entries, not writes. Expired entries count until removed. File handles sharing a directory in a process share its count; an incomplete initial scan omits only the size sample. Collection never scans the disk, and external directory changes are not tracked.
- [Server capture](./runtime.md#metrics-capture) supplies the common client identity for these groups.

---

## Ownership, Thread Safety & Gotchas

- **Thread safety**: Memory, LRU, and TTL cache operations still require external synchronization when shared across workers. Factory locks publish the built-in contexts safely, and file residency accounting serializes file creation/removal for the same directory; neither makes all cache operations thread-safe.
- **`hashingStrategy` limits (`src/cache.zig`)**:
  - Fast path only handles `u64`, `usize`, `u32`, `u16`, `u8`, `u1`; other simple types `<= 64` bits (signed ints, `bool`, floats, enums, packed structs) hit `@compileError("... is missing an invariant hash fast path.")`.
  - The Wyhash fallback calls `std.hash.autoHashStrat(&hasher, in.*, .DeepRecursive)` on tuple value `in` (fails to compile if instantiated).
- **`Data.deinit` coverage**: `memory.Context.deinit()` calls `deinit(allocator)` or `deinit()` on struct `Data` entries at teardown, but **not** on overwrite (`put`), `remove`, TTL expiry, or LRU eviction — and wrapping `Data` in `ttl` (`Node(Data)`) or `lru.DirectContext` (`*Node(Data)`) hides `Data.deinit` from `memory.Context.deinit()` as well.
- **Stale / mismatched signatures**:
  - `tiered_cache.Dependencies.contextFactory` still calls 2-arg `ContextType.init(persistent, key)` (missing 0.17 `io`/`environ`).
  - `file` + `.evict(.lru)` mismatches `lru.IndexedContext.init(io, allocator, name)` against `file.Context.init(io, environ, allocator, name)`.
  - `memory`/`file` `SetBuilder.intern().initContext` still uses a stale 2-arg `(alloc, name)` signature (DI `Container` does not call it).
- **Other latent edge cases**: `lru` with `max_size <= 1` loops infinitely on eviction (`prio.back == null` with 1 item), and re-putting an existing key inserts a duplicate LRU node; `lru.DirectContext.getPtr` passes `**Node(Data)` to `touch(*Node(Data))`; `SetBuilder.push` (`pushHandler`) mutates a `const` tuple; `byte_serializer` tagged-union and array/vector deserialization paths are incomplete.

---

## File Map (`packages/cache/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-cache` module (`v0.2.0`), `check`/`test`/`fmt`/`docs` steps, `metrics`/`lib`/`all` options, sibling-or-vendored `kw-core` + `klib`
- `src/cache.zig` — Public module root, `Cache(Data)`, `autoCacheWithContexts`, `autoPushWithContexts`, `hashingStrategy`
- `src/metrics.zig` — Cache instrument definitions, state, and static source adapter
- `src/hotcold.zig` — `HotCold(Data)` descriptor struct
- `src/set_builder.zig` — `EvictionStrategy`, `Residency`, `Expiration`, `SetOptions`, `SetBuilder`
- `src/context.zig` — Namespace re-exporting `memory`, `file`, `tiered`
- `src/memory_cache.zig` — `memory.Context`, `Resolver`, `SetBuilder`, `Dependencies`, `Container`
- `src/file_cache.zig` — `file.Context` (XDG/HOME sharded disk store), `Resolver`, `SetBuilder`, `Dependencies`, `Container`
- `src/tiered_cache.zig` — Multi-tier `Cache` (`cache.Tiered`), `SetBuilder`, `Dependencies`, `Container`
- `src/eviction.zig` — Namespace re-exporting `lru`, `ttl`
- `src/lru.zig` — `DirectContext` (`.owned`) and `IndexedContext` (`.transient`) LRU wrappers
- `src/ttl.zig` — `ttl.Context` (`std.Io.Clock.awake`, seconds) + unit test
- `src/byte_serializer.zig` — Internal binary codec (`0x64` signature, v1) used by `file_cache.zig`

## Related Packages
- [core.md](./core.md) — `deps.DepCtx`, `mem.PersistentAllocator`, `meta`, typed metric sources
- [amqp.md](./amqp.md) — Uses `context.memory.Container` / `Cache(Provided(R))` in `EnsureProvider`
- [http-client.md](./http-client.md) — Uses `context.memory.Container` / `Cache(Provided(Schema))` for `PROVIDE` response caching
