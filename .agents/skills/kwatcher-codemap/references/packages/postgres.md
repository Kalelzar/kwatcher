# postgres (`packages/postgres`)

- **Module**: `@import("kw-postgres")` (`.zon`: `.kw_postgres`, v0.1.0)
- **Build Helper** (`build.zig`): `pub const build_migrations`
- **Layer**: 2 (Generators, Protocols & Domain Drivers)
- **Build Options**: `.metrics` (`bool`, default `false`), `.all` (`bool`, default `false`), `.lib` (`bool`, default `all`)
- **Internal Dependencies**: `kw-core`, `kw-orm-postgres`, `kw-sql`
- **Driver Kind**: `.postgres` (config-taking, never listens)

The Postgres driver: [sql.md](./sql.md) with a connection pool. For data that several services read; an application's own data belongs in SQLite.

---

## Config and Connecting (`src/driver.zig`)

- **`Config`**: `url: ?[]const u8 = null`, `pool_size: u16 = 5`, `timeout_ms: u32 = 5000`. Special characters in the string are percent-encoded.
- Without `url` the driver starts unconnected and every route fails with `error.NotConnected`, until the application calls `(try inj.require(Scheduler(.postgres))).connection().connect(url)`. That is how a string from kw-secret gets in. `connected()` says whether it has.
- `connect` migrates and checks the tables before a route sees the pool. If it fails, nothing changes: a pool that works stays. With a new string it replaces the pool, and running routes finish on the old one.
- **Gotcha:** with a `url` in the config, a server that isn't there stops the program's start.
- **Gotcha:** after an outage every idle connection fails once, for example with `error.EndOfStream`, before the pool replaces it. Treat that like `NotConnected`, not as a mistake in the query.

## Routes

- As in [sqlite.md](./sqlite.md), with `*postgres.Db`. Each call has its connection to itself, so routes run side by side and may use `db.begin()`, `db.commit()`, `db.rollback()`. A connection that comes back with a transaction open is closed.
- `callImmediate` waits up to `timeout_ms` for a free connection. Give the server enough consumers for `pool_size`.
- `build_migrations.wire(b, app, "migrations")` adds `kw-postgres--snapshot` and `kw-postgres--migrations`; `postgres.Migrations(snapshot, embedded)` puts them in the routes. `commit-migration` passes `postgres` as the last argument of `kw-sqlite-commit`.

## Shared Databases

One application owns a table (`orm.Table`) and migrates it under its client name. The others declare `orm.External` and get `error.ExternalTableMismatch` at the connect if a column isn't as declared.

---

## File Map (`packages/postgres/`)

- `src/driver.zig` — `Config`, `Connection`, `rawQuery`, the re-exports of `SqlDriver`
- `src/tests.zig` — Against `KW_POSTGRES_TEST`, skipped without it
- `build_migrations.zig` — `wire`

## Related Packages
- [sql.md](./sql.md), [orm-postgres.md](./orm-postgres.md)
- [docgen-postgres.md](./docgen-postgres.md) — Schema and candidate migration as files
