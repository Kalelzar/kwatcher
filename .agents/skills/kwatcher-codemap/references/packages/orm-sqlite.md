# orm-sqlite (`packages/orm-sqlite`)

- **Module**: `@import("kw-orm-sqlite")` (`.zon`: `.kw_orm_sqlite`, v0.2.0, Zig 0.17.0+)
- **Layer**: 5 (Dependency-Free Foundations)
- **Build Options**: `.all` (`bool`, default `false`), `.lib` (`bool`, default `all`) — no `.metrics` option
- **Internal Dependencies**: `kw-orm`, whose DSL, queries, IR and runner these are ([orm.md](./orm.md)). Only `src/{sqlite,backend,db,memory}.zig` are in this package; the other files named below are in `packages/orm/src`.
- **External / Vendored Dependencies**:
  - `zqlite` (git dependency `karlseguin/zqlite.zig`, imported internally as `"zsqlite"`) — Zig bindings + sqlite3 C header
  - `sqlite3` (vendored at `vendor/sqlite3`, SQLite 3.50.4 static C library) — compiled with hardening flags including `-DSQLITE_THREADSAFE=1` (serialized), `-DSQLITE_DQS=0`, `-DSQLITE_DEFAULT_FILE_PERMISSIONS=0600`, `-DSQLITE_ENABLE_API_ARMOR=1`, `-DSQLITE_ENABLE_UNLOCK_NOTIFY`, `-DSQLITE_OMIT_LOAD_EXTENSION=1`

Standalone comptime SQLite ORM, typestate query builder, schema IR/DDL generator, comptime schema differ, and transactional migration runner.

---

## Public Exports (`src/sqlite.zig`)

- **Submodules**: `model`, `ir`, `generator`, `migration`, `runner`, `query`, `db`
- **Re-exported symbols**:
  - Schema: `Table`, `PK`, `FK`, `Unique`, `OnDelete`, `OnUpdate`, `Cascade`, `FkAction`, `PrimaryOf`
  - IR: `Affinity`, `FkIr`, `ColumnIr`, `TableIr`, `Schema`, `TableIrOf`, `SchemaIr`
  - DDL: `renderTable`, `TableGen`
  - Migrations: `MigrationOp`, `diff`, `renderMigration` *(access `Direction`, `renderUp`, `renderDown` via `migration.*`, and `Committed`, `Candidate`, `DbMigrations`, `candidate_version`, `apply` via `runner.*`)*
  - Query: `Query`, `Op`, `Dir`
  - Connection: `Db`, `Stmt`

---

## Database Wrapper (`src/db.zig`)

- **`Db`**: Thin owner over public field `conn: zqlite.Conn` (escape hatch for `transaction()`, `commit()`, `rollback()`, `lastError()`).
  - `Db.open(path: [:0]const u8) !Db` — installs SQLite's allocator (`memory.zig`, once per process), opens with `Create | ReadWrite | EXResCode` (`error.OpenFailed`), executes `PRAGMA foreign_keys = ON`, `PRAGMA journal_mode = WAL`, and `PRAGMA synchronous = NORMAL`, then queries `PRAGMA journal_mode` and returns `error.WalUnavailable` unless the mode is `"wal"` or `"memory"` (prevents silent fallback to rollback journal).
  - `db.close()` — closes the underlying connection.
  - `db.exec(sql_text: []const u8) !void` — executes one statement with no bind arguments.
  - `db.execAll(sql_text: []const u8) !void` — splits on `;`, trims whitespace, skips empty segments, executes each via `exec`.
  - `db.scalarInt(sql_text: []const u8) !i64` — runs a no-arg query and returns column 0 as `i64` (or `error.NoRows`).
  - *Note*: `Db` has no `transaction`/`lastError` wrappers of its own (use `db.conn.*`), and `next`/`fetch` live on `Query` stages, not `Db`.
- **Execution helpers (`db.*`)**: `Stmt` (`zqlite.Stmt`), `execDml(db, sql, args)`, `execDmlReturning(RowT, sql, args, db, alloc)` (steps once, materializes row, calls `stepToCompletion()` + `deinitErr()` so deferred constraint/commit errors surface; frees text on error), `execNext(RowT, sql, &stmt_slot, args, db, alloc)` (lazily prepares + binds on first call).
- **Binding & reading conventions**:
  - `u64` is `@bitCast` to/from `i64` so all 64 bits round-trip through SQLite's signed integer storage.
  - Optionals bind/read SQL `NULL` (checked via `stmt.columnType(idx) == .null`).
  - Text columns (`[]const u8` / `[]u8`) are duped with the caller's `allocator` (caller-owned).

---

## Tables, Markers & Type Mapping (`src/model.zig`, `src/ir.zig`)

- **`Table(.table_name, Struct)`** — declares a typed table (`kind = .table`, `name = .table_name`, `data: Struct`).
- **Column markers** (identified by `pub const kind: Kind` where `Kind = enum { table, foreign_key, primary_key, wrapper }`):
  - `PK(T)` — Primary key. Cannot be optional (`?PK(T)` is a compile error). Single-column PK only (`PrimaryOf(Table)` returns the first `PK` field).
  - `FK(TargetTable, T)` — Foreign key (target table & PK type match checked lazily at IR time to permit mutual references). `[]FK(Other, u64)` declares the reverse side of a one-to-many relation and emits **no SQL column** (requires a singular FK back on `Other`; slice on both sides is a compile error — junction tables are unimplemented).
  - `Unique(T)` — Column-level `UNIQUE`.
  - `OnDelete(action, T)`, `OnUpdate(action, T)` — Referential actions using `FkAction = enum { no_action, restrict, set_null, set_default, cascade }`.
  - `Cascade(T)` — Shorthand for `OnDelete(.cascade, T)` (`ON UPDATE` remains `.no_action`).
  - *Not implemented*: No `Default`, `Autoincrement`, or composite `PK` markers. Indexes: [orm.md](./orm.md).
- **Composition rules (important)**:
  - Property wrappers flatten, so `PK(Unique(u64))` == `Unique(PK(u64))` and `Unique(FK(U, u64))` == `FK(U, Unique(u64))`.
  - `PK` and `FK` cannot wrap each other (only plain types or `.wrapper` like `Unique`).
  - `OnDelete` / `OnUpdate` / `Cascade` **must** wrap an existing `.foreign_key` chain (e.g. `Cascade(Unique(FK(U, u64)))`, never `FK(U, Cascade(u64))`). Duplicate `on_delete` or `on_update` in one chain is a compile error.
  - Optionality `?` goes on the outside (`?Unique([]const u8)`, `?OnDelete(.set_null, FK(P, u64))`).
- **Composite `UNIQUE` constraints**: Declare `pub const constraints = .{ .unique = .{ .{ .col_a, .col_b } } };` inside the table struct (`pub` is required — private decls are silently ignored by `@hasDecl`). Only `.unique` is supported; each group needs >= 2 distinct real columns (no relation-only fields, no duplicates).
- **SQLite type mapping (`ir.Affinity = enum { integer, real, text }`)**:
  - `[]const u8`, `[]u8` -> `TEXT` (no `BLOB` affinity)
  - `i8`, `i16`, `i32`, `i64`, `u8`, `u16`, `u32`, `u64`, `bool` -> `INTEGER`
  - `f32`, `f64` -> `REAL`
  - `?T` sets `nullable = true` (omits `NOT NULL`).

---

## Typestate Query Builder (`src/query.zig`)

SQL text is assembled at comptime; bound values travel in a typed `@Tuple`.

- **Operators (`Op`)**: `.equals` (`=`), `.not_equals` (`<>`), `.lt` (`<`), `.lte` (`<=`), `.gt` (`>`), `.gte` (`>=`), `.like` (`LIKE`, no `ESCAPE`).
- **Directions (`Dir`)**: `.asc` (`ASC`), `.desc` (`DESC`).
- **Select**:
  ```zig
  var q = Query.from(.e, Entity)
      .join(.o, Other)                               // inferred FK JOIN (either direction; error if 0 or >1 FKs)
      // or .joinOn(.u, User, .author_id)            // explicit FK disambiguation (either direction)
      .select(.{ .o = .{ .kind = .kind }, .e = .{ .id = .oid } })
      .where(.oid, .equals, @as(u64, 1))             // takes select() output aliases, not raw column names
      .andWhere(.kind, .like, "sensor-%")            // also .orWhere(...) — flat SQL precedence, no parens
      .orderby(.kind, .asc);                         // terminal stage (single sort key; no further where/orderby)
  defer q.deinit(alloc);
  while (try q.next(&db, alloc)) |row| { ... }       // row: @TypeOf(q).Row; caller owns duped text fields
  ```
  - `q.sql()` returns the comptime SQL string at any executable stage (`SelectedQuery`, `WhereQuery`, `OrderedQuery`).
- **Insert / Upsert / Returning**:
  ```zig
  // Plain / OR IGNORE (orIgnore() must precede values(); mutually exclusive with onConflict()):
  try Query.insertInto(Pair).orIgnore().values(.{ .a_id = 1, .b_id = 2, .note = "x" }).exec(&db);

  // Upsert (target must be PK or Unique; single-column only; doUpdate takes a tuple of inserted column literals):
  const row = try Query.insertInto(Keyed)
      .values(.{ .identifier = "k", .payload = "v2", .updated_at = @as(i64, 9) })
      .onConflict(.identifier)                       // ON CONFLICT(identifier)
      .doUpdate(.{.updated_at})                      // DO UPDATE SET updated_at = excluded.updated_at
      .returning(.{ .id, .updated_at })              // bare .id -> ?u64 scalar; tuple -> ?Row struct
      .fetch(&db, alloc);                            // null when OR IGNORE skipped the write
  ```
- **Update / Delete** (DML `where`/`andWhere`/`orWhere` take raw column names; omitting `where` affects every row; no `.returning()`):
  ```zig
  try Query.update(Other).set(.{ .flag = false }).where(.kind, .equals, "probe").exec(&db);
  try Query.delete(Other).where(.kind, .equals, "probe").andWhere(.flag, .equals, false).exec(&db);
  ```
- **Not implemented in `query.zig`**: `LEFT JOIN`, `DISTINCT`, computed/literal projections, aggregates/`GROUP BY`/`HAVING`, SQL functions or column-to-column predicates in `WHERE`, predicate grouping/parens, multi-key `ORDER BY`, `UPDATE`/`DELETE ... RETURNING`, CTEs/`EXISTS`. `Query.raw` takes what is missing for a select.

---

## Schema IR, DDL, Differ & Migration Runner

- **IR (`src/ir.zig`)**: Plain serializable structs (`Schema{ .version = 1, .tables }`, `TableIr{ .name, .columns, .uniques = &.{} }`, `ColumnIr`, `FkIr`) suitable for `schema.zon` round-trips. Built via `TableIrOf(Tbl)` / `SchemaIr(.{ T1, T2 })`.
- **DDL (`src/generator.zig`)**: Pure comptime IR renderers — `renderColumn(col)`, `renderUniqueClauses(t)`, `renderTable(t)` (`CREATE TABLE IF NOT EXISTS ...`), and `TableGen(Tbl)`.
- **Differ (`src/migration.zig`)**: All comptime (`@setEvalBranchQuota(100_000)`).
  - `diff(old, new) []const MigrationOp` produces `.create_table`, `.drop_table`, `.add_column`, `.drop_column`, or `.rebuild`.
  - Cheap `ALTER TABLE ADD/DROP COLUMN` is only emitted for plain data columns (`!pk`, `fk == null`, `!unique`, not in any composite `uniques` group). Adding a `NOT NULL` column appends `DEFAULT 0` / `0.0` / `''`.
  - Any column modification, PK/FK/Unique/composite-member add/drop, or `uniques` change (order-sensitive) emits a **shadow-table rebuild** (`CREATE TABLE _mig_t(...)` -> `INSERT INTO _mig_t ... SELECT ...` with `COALESCE(col, zero)` for nullable->NOT NULL transitions -> `DROP TABLE t` -> `ALTER TABLE _mig_t RENAME TO t`). Column order is ignored; renames diff as lossy drop+add.
  - `renderMigration(ops, .up / .down)` renders full SQL (`.down` runs inverse ops in reverse order). Also exposes `renderUp` / `renderDown`.
- **Runner (`src/runner.zig`)**:
  - Bookkeeping table: `DbMigrations` (`_db_migrations` with `version: PK([]const u8)`, `applied_at: i64`, `crc: u32`, `down_sql: ?[]const u8`). Reserved candidate key: `candidate_version = "_candidate"`.
  - `runner.apply(io: std.Io, db: *Db, committed: []const Committed, candidate: ?Candidate, allocator: std.mem.Allocator) !void`:
    - Toggles `PRAGMA foreign_keys = OFF` **outside** the transaction (deferred re-enable `ON` after), because SQLite ignores `foreign_keys` toggles inside a transaction and rebuilds execute `DROP TABLE`.
    - Inside a single `db.conn.transaction()` (with `errdefer db.conn.rollback()`):
      1. **Candidate reconciliation**: if an unapplied committed migration matches the stored `_candidate`'s `Crc32`, **promotes** the `_candidate` row in place (`UPDATE _db_migrations SET version = ..., down_sql = NULL`) without executing SQL so dev data survives commit. If the incoming candidate has the same CRC, keeps it. Otherwise runs stored `down_sql` and deletes `_candidate`.
      2. **Committed migrations**: runs in order; already-applied entries check `Crc32(m.up)` and return `error.CrcMismatch` on tampering; new ones record `applied_at = std.Io.Clock.real.now(io).toSeconds()`.
      3. **Current candidate**: if `candidate` has non-empty `up` and isn't already applied, runs `up` and records `_candidate` with `down_sql = cnd.down`.
    - Logs under scope `.kw_orm_migrate`.

---

## File Map (`packages/orm-sqlite/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-orm-sqlite` module (`use_llvm = true`), `check`/`test`/`fmt`/`docs` steps (`lib` depends on `run_tests`), links `zqlite` (as `"zsqlite"`) + vendored `sqlite3`
- `src/sqlite.zig` — Public module entrypoint, re-exports, and full unit/integration test suite
- `src/memory.zig` — SQLite's own allocator, installed by the first `Db.open` (`SQLITE_CONFIG_MALLOC`). In static Linux builds libc's `malloc` is Zig's `SmpAllocator`, which scatters SQLite's short-lived blocks over all CPUs' free lists and grows by hundreds of MB
- `src/db.zig` — `Db` connection wrapper (WAL/FK pragmas), `Stmt`, `execDml`/`execDmlReturning`/`execNext`, `u64` bit-cast binding
- `src/model.zig` — `Table`, `PK`, `FK`, `Unique`, `OnDelete`, `OnUpdate`, `Cascade`, `PrimaryOf`, `constraints.unique` validation, marker/FK helpers
- `src/ir.zig` — Serializable `Schema`/`TableIr`/`ColumnIr`/`FkIr` types, `affinityOf`, `TableIrOf`, `SchemaIr`
- `src/generator.zig` — Comptime DDL renderers (`renderColumn`, `renderUniqueClauses`, `renderTable`, `TableGen`)
- `src/query.zig` — Comptime typestate `Query` builder (`SELECT`, `INSERT`/upsert/`RETURNING`, `UPDATE`, `DELETE`)
- `src/migration.zig` — Comptime `diff`, `MigrationOp`, `renderUp`/`renderDown`/`renderMigration`
- `src/runner.zig` — Transactional committed + candidate migration runner (`_db_migrations`)
- `src/meta_compat.zig` — Self-contained Zig 0.17 `@typeInfo` SOA->AOS reflection helpers (`fields`, `enumFields`, `params`, `declNames`, `repeat`, `refAllDeclsRecursive`)
- `MISSING-FEATURES.md` — Historical kalpack-migration gap list *(partially stale: §1 writes, `runner`/`diff`, `Unique`, composite `constraints`, and WAL pragmas are now implemented; §2 read-builder gaps and §3 schema gaps like junction tables/composite PKs/`DEFAULT`/`CREATE INDEX` still apply)*

## Related Packages
- [sqlite.md](./sqlite.md) — Kwatcher driver wrapping `kw-orm-sqlite`
- [docgen-sqlite.md](./docgen-sqlite.md) — Build-time migration diff generation & `kw-sqlite-commit`
