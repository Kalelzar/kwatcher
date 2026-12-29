# orm-postgres (`packages/orm-postgres`)

- **Module**: `@import("kw-orm-postgres")` (`.zon`: `.kw_orm_postgres`, v0.1.0)
- **Layer**: 5 (Foundations)
- **Build Options**: `.all` (`bool`, default `false`), `.lib` (`bool`, default `all`) — no `.metrics` option
- **Internal Dependencies**: `kw-orm`
- **External Dependencies**: `pg` (`karlseguin/pg.zig`, pinned commit; no libpq)

[orm.md](./orm.md) on Postgres.

---

## Column Types (`src/types.zig`, `src/backend.zig`)

- **`Uuid`** (`uuid`): `v7(io)`, `parse`, `toString`, `eql`. **`Timestamp`** (`timestamptz`): `.us` since 1970, `now(io)`. **`Json`** (`jsonb`): `.text`.
- **Gotcha:** `Json` comes back with Postgres' own key order and spacing. Compare in SQL, not as text.
- `u64` is stored by its bits in a `BIGINT`, like in SQLite.

## Connection (`src/db.zig`)

- **`Db`** holds a `*pg.Conn` that it doesn't own: `exec`, `execAll`, `scalarInt`, `lastError`, `begin`, `commit`, `rollback`.
- **Gotcha:** one open select per connection. The next statement before the first select is read to its end or closed fails with `error.ConnectionBusy`. SQLite allows it.
- **Gotcha:** after a failed statement a transaction takes nothing but `rollback`. `error.PG` is what the server refused; the SQLSTATE is in `db.conn.err.?.code`, the text in `lastError()`. Other errors mean the connection is broken.
- **`checkTable`**: compares an `External` table's columns and types with the database (`error.ExternalTableMismatch`).

## Tests

`src/tests.zig` needs `KW_POSTGRES_TEST`, a `postgresql://` string of a user who may create schemas. **Without it those tests are skipped**, in CI too.

---

## File Map (`packages/orm-postgres/`)

- `src/postgres.zig` — Entrypoint and re-exports
- `src/backend.zig` — What Postgres does its own way
- `src/db.zig`, `src/types.zig`, `src/tests.zig`

## Related Packages
- [orm.md](./orm.md) — DSL, queries, migrations
- [postgres.md](./postgres.md) — The driver
