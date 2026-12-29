# sqlite (`packages/sqlite`)

- **Module**: `@import("kw-sqlite")` (`.zon`: `.kw_sqlite`, v0.2.0, Zig >= 0.17.0)
- **Build Helper** (`build.zig`): `pub const build_migrations = @import("build_migrations.zig");`
- **Layer**: 2 (Generators, Protocols & Domain Drivers)
- **Build Options**: `.metrics` (`bool`, default `false`), `.all` (`bool`, default `false`), `.lib` (`bool`, default `build_all`)
- **Internal Dependencies**: `kw-core`, `kw-orm-sqlite`, `kw-sql` ([sql.md](./sql.md): everything below but the connection and `rawQuery` is in `packages/sql/src/driver.zig`); `kw-orm-sqlite` attaches `zqlite` and the vendored `sqlite3` static library at module level
- **Driver Kind**: `.sqlite` (`shared.DriverBuilder(DriverBuilder, true)` — config-taking)

Non-listening, config-taking SQLite driver (`.listen(false).jobs(0)`) fronting `kw-orm-sqlite` (re-exported as `sqlite.orm` and `sqlite.Db = orm.Db`). Opens a single `THREADSAFE=1` (serialized) connection at init, collects ORM table definitions from route containers, and runs either committed + candidate migrations or transactional auto-migration.

---

## Route, Table & Migration Containers (`src/driver.zig`)

- **`From(Container)`**: Iterates `std.meta.declarations(Container)`:
  - `pub` type declarations with `orm.model.markerKind(T) == .table` are wrapped in `TableCarrier(T)` (`__kw_sql_table`, `TableDef`). Other `pub` types are skipped.
  - `pub fn` declarations are parsed via `RouteParser`; other non-function declarations are skipped.
- **Route signature rules**:
  - **Call context**: First parameter is `CallContext` **only if it is a tuple struct** (`@typeInfo(T).@"struct".is_tuple == true`, e.g. `struct { i64, []const u8 }`). Otherwise `CallContext` defaults to `struct {}`.
  - **Mandatory `*sqlite.Db`**: Must be the **second** parameter (when a tuple `CallContext` is present) or the **first** parameter (when none is present) — compile error otherwise. Threaded via `CallCtx(T) = struct { db: *Db, ctx: T }`, **not** DI (deliberately excluded from `Dependencies`).
  - **DI & `anytype`**: All parameters after `*sqlite.Db` are resolved via `inj.require(T)`. `anytype` parameters fail at comptime.
  - **Return type**: Any type `T` or error union `!T` (including `void`/`!void`). `RouteBase.Result` is `klib.meta.Result(f)` (error union stripped). Queued execution discards the result; `callImmediate` returns it.
  ```zig
  const Routes = struct {
      pub const Visit = sqlite.orm.Table(.visit, struct {
          id: sqlite.orm.PK(u64),
          path: []const u8,
      });

      pub fn count(db: *sqlite.Db) !i64 { ... }                                       // CallContext = struct {}, Result = i64
      pub fn insert(ctx: struct { i64 }, db: *sqlite.Db) !void { ... }                // tuple ctx + *Db
      pub fn withDI(ctx: struct { i64 }, db: *sqlite.Db, svc: *MySvc) void { ... }    // tuple ctx + *Db + DI
  };
  ```
- **Capabilities & `Meta`**: `CapabilityType = enum { name }`, `Capability = union(CapabilityType) { name: []const u8 }`. Supports `swap`, `wrap`, `requires(.name)`, `satisfies(...)`, `mod(.{ .name = "..." })`, `query(.name)`. `Meta = struct { raw: []const u8 }` preserves the original function name across renames for doc-index keying. `RouteBase.name(inj)` formats `"sqlite: <fnname>"`.
- **Migrations carrier**: `Migrations(snapshot: orm.ir.Schema, Embedded: type) []const type` returns `&.{MigrationSource(snapshot, Embedded)}` (`__kw_sql_migrations`, `committed_snapshot`, `EmbeddedMigrations`) to concatenate onto `.routes(...)`:
  ```zig
  .routes(sqlite.From(Routes) ++ sqlite.Migrations(snapshot, embedded))
  ```
  - **Gotcha**: At most **one** `MigrationSource` may be wired per sqlite driver (`@compileError` if duplicated).

---

## Driver, Lifecycle & Scheduler (`Driver`, `DriverBuilder`, `Scheduler`)

- **Config & Builder**: `sqlite.Config = struct { path: []const u8 = "kwatcher.db" }` (`":memory:"` allowed).
  ```zig
  sqlite.Driver.new(.sqlite).config("driver.sqlite").listen(false).jobs(0).routes(...).build()
  ```
  - `listen` and `ErrorHandler` are accepted and ignored (`watch` and `stop` are no-ops).
  - Reserves 1 event ID (`EventType = enum(u12) { call = block_start }` -> global `<key>_call`).
  - `Dependencies` merges all route dependencies plus `*core.mem.PersistentAllocator`.
- **Published Comptime Surface (`SqliteHandler`)**:
  - `tables` (table types from `TableCarrier`s, order preserved), `schema` (`orm.SchemaIr(tables)` — published here so `docgen-sqlite` avoids importing a second `kw-orm-sqlite` instance with incompatible marker identity), `schema_sql` (concatenated `orm.TableGen(T) ++ ";\n"`).
  - `migration_source` (`?type`), `committed_migrations` (`[]const orm.runner.Committed`), `candidate_up` / `candidate_down` (rendered diff from `committed_snapshot` — or empty schema if no `MigrationSource` — to `schema`).
  - `Routes` (real routes with carriers stripped, order preserved = `RouteKeys` enum order = dispatch index), `RouteKeys`, `CallContext`, `Dependencies`, `map`.
- **Init / Deinit**:
  - Dupes `conf.path` as sentinel-terminated, calls `Db.open(path_z)`. **Gotcha**: Single shared `THREADSAFE=1` connection — long-running route transactions serialize all sqlite routes.
  - With `MigrationSource`: calls `orm.runner.apply(io, &db, committed_migrations, candidate_or_null, allocator)` (runner owns its transaction; applies committed history then non-empty candidate).
  - Without `MigrationSource`: runs an all-or-nothing transaction (`transaction()` / `errdefer rollback()` / `commit()`) executing `comptime orm.TableGen(T)` (`CREATE TABLE IF NOT EXISTS`) for every table.
  - `deinit` closes `self.db`.
- **Scheduler (`Scheduler(.sqlite)`)**:
  - **`call(data: CallContext, extra: struct { inj: ?*dep.DepCtx = null }) !void`**:
    - Copies `correlation_id` from `extra.inj` (`EventProperties`; logs an error if unset), calls `queue.?.tryPush(io, ev, 1ms)`, discards route return values on dispatch.
    - **Gotcha**: Panics on `error.WouldBlock` (`@panic("Preemptive execution is not implemented!")`); returns other queue errors.
  - **`callLater(data: CallContext, extra: struct { inj: ?*dep.DepCtx = null }) !E`**:
    - Builds the `<key>_call` `Event(ET, EV)` (copying `correlation_id` if `extra.inj` is passed) without queueing.
  - **`callImmediate(comptime tag: std.meta.Tag(CallContext), args: @FieldType(CallContext, @tagName(tag)), inj: *dep.DepCtx) anyerror!Routes[@backingInt(tag)].Result`**:
    - Runs synchronously on the caller's thread and returns `anyerror!Result` directly (comptime `tag` lets the payload type flow through; uses `@FieldType` rather than `std.meta.TagPayload` to avoid comptime eval-branch quota blowup).
    - Runs as its own correlation hop: saves/restores `*EventProperties`, calls `server.event.stampRoute` before running `R.call`, allocates `E` via `TaggedAllocator.allocatorFor("callImmediate")`, and relays it to `core.scheduler.InternalSchedulerShim.recordIndirect` **even when `R.call` returns an error** (returning the route's result/error afterward). Supports `core.Redacted(T)` arguments (`{len, blake3}` in recorded payloads).

---

## Introspection & Type-Erased Bridge (`rawQuery`, `DbShim`, `defaultFor`)

- **`rawQuery(db: *Db, sql: []const u8, arena: std.mem.Allocator) !QueryResult`**:
  - Executes only the **first** SQL statement in `sql` (sqlite `prepare` ignores text after the first `;`).
  - Caps output at `max_console_rows = 500` (`QueryResult.truncated = true` when hit).
  - Stringifies cells: `.null` -> `"NULL"`, `.int`/`.float` -> `"{d}"`, `.text` -> duped, `.blob` -> `"<blob N B>"`, `.unknown` -> `"?"`.
  - Sets `affected: ?i64` from `db.conn.changes()` only when `rows.len == 0` and the first keyword (ignoring leading whitespace and `(`) is not `SELECT`, `WITH`, `VALUES`, `PRAGMA`, or `EXPLAIN`.
  - SQL prepare/step errors return in `QueryResult.err`; Zig error returns are allocation failures only.
- **`DbShim`, `DbBridge(RealScheduler)`, `BridgeShimCtx(RealScheduler)`**:
  - Type-erased vtable (`_queryFn`, `_runNamedFn`, `_ctx`) decoupling framework packages (IntrospectUI) from app-specific event unions:
    - **`query(sql, arena) !QueryResult`**: Delegates to `rawQuery`.
    - **`runNamed(route, args: []const []const u8, inj: *dep.DepCtx, arena) !RunResult`**: Maps `route` to `RouteKeys` via `stringToEnum` (returns hard `error.UnknownRoute` if missing), converts each string arg, and runs `callImmediate` using the **caller's `inj`** (missing mount deps fail resolution).
      - **Arg conversion (`convertArg`)**: trimmed base-10 ints/floats; bools (`true`/`1`, `false`/`0`, case-insensitive); enums (`stringToEnum`); optionals (`""` -> `null`, else child); `[]const u8` (non-sentinel slice, duped verbatim); all other types (structs, arrays, unions, non-`u8` slices) parsed as JSON (`std.json.parseFromSliceLeaky`).
      - Arg-count mismatch, conversion failure, or route error returns in `RunResult.err` (not as a Zig error). Non-`void` results serialize as pretty-printed JSON (`whitespace = .indent_2`) in `RunResult.output`; `void` results yield `""`.
- **DI Wiring**:
  - `.with(.sqlite, kwatcher.default.config(sqlite.Config, "driver.sqlite"), allocator)`
  - `.with(.sqlite, sqlite.defaultFor(drivers.drivers), allocator)` — registers a static `BridgeShimCtx` under `.all` (visible to every mount, including the private IntrospectUI) that lazily builds `DbBridge` from the driver's concrete `Scheduler`.

---

## Build-Time Migrations Helper (`build_migrations.zig`)

Call `@import("kw_sqlite").build_migrations.wire(b, app, "migrations")` in root `build.zig` on **every copy** of the app module (both the installed target and the host docgen entrypoint) to add two anonymous imports:

- **`"kw-sqlite--snapshot"`**: `<migrations_dir>/schema.zon` if present, otherwise a synthesized empty schema `.{ .version = 1, .tables = .{} }\n` (so on first run the full schema becomes the candidate).
- **`"kw-sqlite--migrations"`**: Generated Zig module (`kw_sqlite_migrations.zig`) exposing `pub const Migration = struct { version: []const u8, up: []const u8, down: []const u8 };` and `pub const all = [_]Migration{ ... };`.
- **Discovery & naming rules**:
  - Calls `b.dependOnDirectoryContents(b.path(migrations_dir))` so adding/removing files invalidates the configure cache.
  - Missing `migrations_dir` is tolerated (produces empty `all`).
  - Collects regular files ending in `.up.sql` (convention: `NNNN.<name>.up.sql`), sorts lexicographically by filename (`std.mem.order`), strips `.up.sql` for `version`, and reads the matching `<version>.down.sql`.
  - **Gotcha**: Panics at build-configure time if a `.up.sql` lacks a matching `.down.sql` or if any migration file exceeds 1 MiB.

---

## File Map (`packages/sqlite/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-sqlite` module and `pub const build_migrations`, `check`/`test`/`fmt`/`docs` steps (`.use_llvm = true` on `lib`/`tests`; `lib` depends on `run_tests`), path dependencies on `kw_core` and `kw_orm_sqlite`
- `build_migrations.zig` — `wire(b, app, migrations_dir)` snapshot & embedded migration generator
- `src/driver.zig` — `orm`, `Db`, `kind`, `CallCtx`, `Config`, `Driver`, `DriverBuilder`, `TableCarrier`, `MigrationSource`, `Migrations`, `From`, `CapabilityType`/`Capability`, `Meta`, `RouteBase`, `RouteParser`, `QueryResult`, `RunResult`, `rawQuery`, `DbShim`, `DbBridge`, `BridgeShimCtx`, `defaultFor`, unit tests

## Related Packages
- [orm-sqlite.md](./orm-sqlite.md) — Table markers, typestate `Query` builder, `SchemaIr`, `diff`, `runner`
- [docgen-sqlite.md](./docgen-sqlite.md) — Emits candidate SQL/ZON diffs, IntrospectUI SQL console & `kw-sqlite-commit`
- [app-wiring.md](../guides/app-wiring.md) — Wiring `build_migrations` and `commit-migration` in root `build.zig`
