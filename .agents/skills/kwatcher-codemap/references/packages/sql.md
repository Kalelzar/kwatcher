# sql (`packages/sql`)

- **Module**: `@import("kw-sql")` (`.zon`: `.kw_sql`, v0.1.0)
- **Build Helper** (`build.zig`): `build_migrations`, for the drivers' own helpers
- **Layer**: 2 (Generators, Protocols & Domain Drivers)
- **Build Options**: `.metrics` (`bool`, default `false`), `.all` (`bool`, default `false`), `.lib` (`bool`, default `all`)
- **Internal Dependencies**: `kw-core` (plus `klib`)

The part that all SQL drivers share: routes, scheduler, `callImmediate`, table and migration carriers, and the type-erased bridge for the introspection UI. Applications use [sqlite.md](./sqlite.md) or [postgres.md](./postgres.md).

---

## `SqlDriver(B)` (`src/driver.zig`)

- `B` declares `kind`, `orm`, `Config`, `Connection` and `rawQuery`; the table at the head of the file says what each has to be.
- **`Plan`** is what a connection does with the tables once it is there: migrate the application's own (as the client name, `runner.applyAs`) or create them if there is no history, then check the `External` ones. `Connection` applies it, because only it knows when it is connected.
- Each route call leases a connection and releases it afterwards. SQLite lends out the same one every time, Postgres one of a pool.
- **`Scheduler.connection()`** is the backend's `Connection`, for what a database can do beside running routes.
- `Driver.tables` and `Driver.schema` hold the own tables, `Driver.external_tables` the others.
- Route syntax, scheduler and bridge are described in [sqlite.md](./sqlite.md) and are the same for every backend.

---

## File Map (`packages/sql/`)

- `src/driver.zig` — `SqlDriver(B)`
- `build_migrations.zig` — `wire(b, app, prefix, migrations_dir)`: the modules `<prefix>--snapshot` and `<prefix>--migrations`

## Related Packages
- [sqlite.md](./sqlite.md), [postgres.md](./postgres.md) — The drivers made with it
- [orm.md](./orm.md) — The ORM underneath
