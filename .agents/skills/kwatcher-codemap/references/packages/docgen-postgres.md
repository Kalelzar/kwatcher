# docgen-postgres (`packages/docgen-postgres`)

- **Module**: `@import("kw-docgen--postgres")` (`.zon`: `.kw_docgen_postgres`, v0.1.0)
- **Layer**: 1 (Leaf Docgen & Drivers)
- **Build Options**: `.lib` (`bool`, default `.all`), `.all` (`bool`, default `false`) — no `.metrics` option
- **Internal Dependencies**: `kw-docgen--sqlite`

Writes `postgres-schema-*` and `postgres-migration-*` for a Postgres driver. It is the code of [docgen-sqlite.md](./docgen-sqlite.md), which names its files after the driver's kind.

- There is no introspection page for Postgres yet, hence no `emitRuntime`.
- The files are committed with `kw-sqlite-commit <docs_dir> <migrations_dir> <name> postgres`.

---

## File Map (`packages/docgen-postgres/`)

- `src/root.zig` — `docgen` and a test of the file names

## Related Packages
- [postgres.md](./postgres.md), [docgen-sqlite.md](./docgen-sqlite.md)
