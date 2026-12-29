# orm (`packages/orm`)

- **Module**: `@import("kw-orm")` (`.zon`: `.kw_orm`, v0.1.0)
- **Layer**: 5 (Dependency-Free Foundations)
- **Build Options**: `.all` (`bool`, default `false`), `.lib` (`bool`, default `all`) — no `.metrics` option
- **Internal Dependencies**: None

Tables, queries, schema IR and migrations declared in Zig, generic over a database backend. Applications don't import it: they get it as `sqlite.orm` or `postgres.orm`.

---

## Backends

- **`Orm(B)`** gives `model`, `ir`, `generator`, `migration`, `runner`, `query` for the backend `B`. `model.zig` and `meta_compat.zig` don't depend on `B`.
- The table at the head of `src/orm.zig` lists what `B` declares (column types, quoting, `finish`, insert-ignore, DDL without a common form, `Db`/`Stmt`, the runner's transaction).
- SQL is built with `?` as the parameter; `B.finish(sql)` turns the complete statement into what the database takes.
- **Gotcha:** a second instance of the module has other marker types. Whoever needs the schema of an app's tables reads it from the driver (`Driver.schema`), not from an ORM import of their own.

---

## What the DSL has beyond [orm-sqlite.md](./orm-sqlite.md)'s description

- **`External(.name, struct {...})`**: a table that another application owns. Names only the columns that are used, never takes part in migrations; the driver checks it when it connects.
- **Indexes**: `pub const indexes = .{ .name = .{ .on = .{ .a, .{ .desc = .b } } } };` in the table struct. `generator.IndexGen(Tbl)` renders them, and they are part of the snapshot (`TableIr.indexes`).
- **`limit(n)`**, then `offset(n)`, after `select`, `where` or `orderby`. **`first(db, alloc)`** on a limited query reads one row and closes the select.
- **`Query.raw(Row, text, args)`**: a select that the builder has no words for. `?` is a parameter, `args` a tuple of typed values, and the columns fill `Row`'s fields in their order.
- **`onConflict(.{ .a, .b })`** takes several columns, if they are one of the table's unique groups.
- **`runner.applyAs(io, db, owner, committed, candidate, alloc)`** keeps versions as `<owner>/<version>`, so that several applications can migrate their own tables in one database. `apply` is for a database of one's own. The bookkeeping table is `_db_migrations`.

---

## File Map (`packages/orm/`)

- `src/orm.zig` — `Orm(B)` and the backend's contract
- `src/model.zig` — `Table`, `External`, key and constraint markers, index declarations
- `src/ir.zig`, `src/generator.zig` — Serializable schema and DDL
- `src/migration.zig`, `src/runner.zig` — Differ and transactional runner
- `src/query.zig` — Typestate query builder
- `src/meta_compat.zig` — `@typeInfo` helpers

## Related Packages
- [orm-sqlite.md](./orm-sqlite.md), [orm-postgres.md](./orm-postgres.md) — The backends
- [sql.md](./sql.md) — The driver on top of it
