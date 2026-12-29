# docgen-sqlite (`packages/docgen-sqlite`)

- **Modules**: `@import("kw-docgen--sqlite")`, `@import("kw-introspect--sqlite")` (`.zon`: `.kw_docgen_sqlite`, v0.2.0)
- **Executable**: `kw-sqlite-commit` (installed unconditionally)
- **Layer**: 1 (Leaf Docgen & Drivers)
- **Build Options**: `.metrics` (`bool`, default `false`, forwarded to runtime deps only), `.lib` (`bool`, default `.all`), `.all` (`bool`, default `false`)
- **Per-Module Dependencies**:
  - `kw-docgen--sqlite` (`src/root.zig`): `kw-docindex` **only** (deliberately excludes `kw-http`, `kw-http-template`, `kw-sqlite`, and `kw-orm-sqlite` so the host docgen tool stays lightweight and never pulls a second `kw-orm-sqlite` instance that would break comptime marker identity with the app's table types).
  - `kw-introspect--sqlite` (`src/introspect/root.zig`): `kw-core`, `kw-http`, `kw-http-template`, `kw-sqlite`.
  - `kw-sqlite-commit` (`src/commit.zig`): stdlib only.

SQLite schema/migration docgen backend, runtime manifest emitter, migration commit CLI, and IntrospectUI plugin with named-query runner and live SQL console.

---

## Build-Time Docgen (`kw-docgen--sqlite` — `src/root.zig`)

Exports `docgen` and `emitRuntime`. Reads precomputed schema metadata directly off the `Driver` type published by `kw-sqlite` (`Driver.tables`, `Driver.schema`, `Driver.schema_sql`, `Driver.migration_source`, `Driver.candidate_up`, `Driver.candidate_down`, `Driver.key`).

- **`docgen(comptime Driver, io, out_dir, allocator, doc_index, name, version)`**:
  - `doc_index` is unused here (used only in `emitRuntime`).
  - If `Driver.tables.len == 0`, logs info and returns without writing any files.
  - Always writes (when tables exist):
    - `sqlite-schema-<name>-<driver_key>-<version>.sql` — verbatim `Driver.schema_sql` DDL.
    - `sqlite-schema-<name>-<driver_key>-<version>.zon` — `std.zon.stringify.serialize(Driver.schema, .{}, wi)` + `\n`.
  - Candidate migration pair — written **only** when `comptime Driver.migration_source != null` **and** `Driver.candidate_up.len > 0` (omitted for auto-migrating drivers and when schema matches the committed snapshot):
    - `sqlite-migration-<name>-<driver_key>-<version>.up.sql` (`Driver.candidate_up`)
    - `sqlite-migration-<name>-<driver_key>-<version>.down.sql` (`Driver.candidate_down`)

---

## Runtime Manifest Emitter (`src/runtime.zig`)

- **`emitRuntime(comptime Drivers, writer, allocator, doc_index, name, version_str)`**:
  - Filters `Drivers` where `@tagName(Drv.kind)` is `"sqlite"`.
  - Emits self-contained types (no imports) and `pub const sqlite_documents: []const SqliteDocument`:
    - `SqliteColumn`: `{ name, affinity, nullable, pk, unique, fk_table, fk_column, on_delete, on_update }` (`affinity`/`on_delete`/`on_update` as `@tagName(...)`; FK strings are `""` when `col.fk == null`).
    - `SqliteTable`: `{ name, columns: []const SqliteColumn, uniques: []const []const u8 }` (each composite `UNIQUE` group preformatted as `"a, b"`).
    - `SqliteParam`: `{ field, type_name }` (`field` synthesized as `"arg0"`, `"arg1"`, ... from positional `R.CallContext` tuple fields; `type_name` = `@typeName(f.type)`).
    - `SqliteQuery`: `{ id, summary, description, params: []const SqliteParam, result }` (`id` = `R.id`, `result` = `@typeName(R.Result)`). Doc comments are looked up via `doc_index.declDoc(R.meta.raw)` (original fn name, not renamable `R.id`); `summary` is the first sentence/line (`firstSentence`), `description` is the full doc only when longer than `summary` (else `""`). SQL inside query fn bodies is not introspectable.
    - `SqliteMigration`: `{ version }`.
    - `SqliteDocument`: `{ key, title, version, tables, queries, committed, candidate_up, candidate_down }` (`candidate_up`/`candidate_down` are emitted as `""` when `comptime Drv.migration_source == null`).

---

## Migration Commit CLI (`kw-sqlite-commit` — `src/commit.zig`)

- **Usage**: `kw-sqlite-commit <docs_dir> <migrations_dir> <name> [<driver kind>]` (kind: `sqlite` unless given; the names below start with it. Wired in consumers as `zig build commit-migration -Dmigration-name=<name>`).
- **Behavior**:
  - Validates `<name>` characters strictly against `[A-Za-z0-9_-]`.
  - Scans `<docs_dir>` for `sqlite-migration-*.up.sql` and `sqlite-schema-*.zon`, derives the matching `.down.sql` filename (fails if missing).
  - Creates `<migrations_dir>` if missing, scans existing `*.up.sql` files for the highest decimal `u32` prefix before the first `.` (`0` if none), and writes:
    - `{max+1:0>4}.<name>.up.sql` (e.g. `0001.init.up.sql`)
    - `{max+1:0>4}.<name>.down.sql`
    - `schema.zon` (overwritten with the fresh snapshot)
- **Limits**:
  - **Single driver at a time**: fails if `<docs_dir>` contains more than one `sqlite-migration-*.up.sql` or more than one `sqlite-schema-*.zon`.
  - **1 MiB file cap**: reads `.up.sql`, `.down.sql`, and `.zon` with `.limited(1024 * 1024)`.

---

## IntrospectUI Plugin (`kw-introspect--sqlite` — `src/introspect/`)

- **Plugin contract** (`src/introspect/root.zig`):
  - `introspected_kind = "sqlite"`
  - `icon = @embedFile("assets/sqlite.svg")` (overridable via consumer `static/icons/sqlite/<key>.svg`)
  - `generate(comptime Docs: type) struct { http: []const type }` — wraps `http.From(Routes(Docs), void)` with `http_template.WithTemplates("sqlite", ..., &.{})`. Uses `void` routing context so routes fold into any HTTP driver regardless of its context type, and accepts `Docs` as a comptime parameter (not `@import`) to avoid a build cycle.
- **HTTP Routes** (`src/introspect/routes.zig` — all return `http.data.Html(..., &.{200})` with inline error fragments; all except `/view` set `Cache-Control: no-cache`):
  - `GET _introspect/sqlite/{key}/view` (`@sqliteView`) — Tab bar (`Queries`, `Tables`, `Console`, `Migrations`), auto-loading `/queries` via htmx.
  - `GET _introspect/sqlite/{key}/queries` (`@sqliteQueries`) — Splits declared queries into `with_args` and `no_args` lists with `(T0, T1) → Result` signatures and per-arg inputs.
  - `POST _introspect/sqlite/{key}/query/{name}/run` (`@sqliteQueryRun`) — Allowlist-checks `{key}` in `Docs.sqlite_documents` and `{name}` in `doc.queries`, parses JSON array (`["42", "x"]`), `{"args": [...]}`, or empty body (primitives normalized to strings, `null` -> `""`, objects/arrays JSON-encoded), and invokes `sqlite.DbShim.runNamed`. Empty output renders `"✓ completed (no result)"`.
  - `GET _introspect/sqlite/{key}/tables` (`@sqliteTables`) — Renders declared tables, preformatted constraints (`PK · UNIQUE · NULL/NOT NULL`), FK targets (`→ table.col · on delete X · on update Y`), and composite `UNIQUE(...)` lines.
  - `GET _introspect/sqlite/{key}/console` (`@sqliteConsole`) — SQL textarea (persisted in `sessionStorage` as `kw:sqlite:console:<key>`, `Ctrl+Enter` to run).
  - `POST _introspect/sqlite/{key}/console/exec` (`@sqliteConsoleExec`) — Parses `{"sql": "..."}` or bare JSON string, checks `forbiddenConsole`, and runs `sqlite.DbShim.query`. Renders result grid when `columns.len > 0` plus row/affected/truncation summary.
  - `GET _introspect/sqlite/{key}/migrations` (`@sqliteMigrations`) — Shows committed versions and pending candidate `up`/`down` SQL.
- **REST & Auth ergonomics**: Both `POST` endpoints accept plain JSON bodies (no form-data, directly `curl`-able). Template fetch scripts (`sqliteQueries.zmpl`, `sqliteConsole.zmpl`) forward `Authorization: Bearer <sessionStorage["kw:introspect:token"]>` and `X-Correlation-Id` (from `window.kwCorrelationId()`).
- **Console guard (`forbiddenConsole`)**: Trims leading whitespace and `;`, then rejects statements starting with `BEGIN`, `COMMIT`, `ROLLBACK`, `END`, `SAVEPOINT`, `RELEASE`, `ATTACH`, or `DETACH` (case-insensitive, word-boundary checked via `!std.ascii.isAlphanumeric`) because the console shares the application's single SQLite connection.

---

## Gotchas

- **Consumer-only compilation for `kw-introspect--sqlite`**: `zig build test` / `check` inside `packages/docgen-sqlite` only compile `kw-docgen--sqlite` (`kw-introspect--sqlite` requires consumer-wired `kw-http-template` templates and generated `Docs`).
- **Single `sqlite.DbShim` in `DepCtx`**: `query/.../run` and `console/exec` validate `{key}` against `Docs.sqlite_documents`, then resolve one `sqlite.DbShim` via `depctx.require(sqlite.DbShim)`. When unwired, those actions degrade to an inline status message while read-only tabs continue working from `Docs`.
- **`forbiddenConsole` is a first-keyword check**: It blocks leading transaction/attach keywords only — DML/DDL writes are permitted (auth is expected on the outer introspect mount), and leading SQL comments are not stripped before the prefix check.
- **No JS backslashes in `.zmpl` templates**: `zmpl` mangles JavaScript backslash escapes inside inline `<script>` blocks.

---

## File Map (`packages/docgen-sqlite/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-docgen--sqlite`, `kw-introspect--sqlite`, `kw-sqlite-commit`, optional static lib (`-Dlib`/`-Dall`), `check`/`test`/`fmt`/`docs` steps, path dependencies on the packages beside it
- `src/root.zig` — `docgen` on-disk artifact emitter + `emitRuntime` re-export
- `src/runtime.zig` — Self-contained `Sqlite*` manifest types + `sqlite_documents` emitter (`firstSentence` unit test)
- `src/commit.zig` — Standalone `kw-sqlite-commit` CLI executable
- `src/meta_compat.zig` — Self-contained Zig 0.17 comptime reflection helpers (no `kw-core` dep)
- `src/introspect/{root,routes}.zig`, `src/introspect/assets/sqlite.svg` — IntrospectUI plugin contract, 7 HTTP routes, JSON arg/SQL parsers, `forbiddenConsole` guard
- `templates/{sqliteView,sqliteTables,sqliteQueries,sqliteQueryRun,sqliteMigrations,sqliteConsole,sqliteConsoleExec}.zmpl` — `zmpl` HTML/htmx/Alpine fragments

## Related Packages
- [sqlite.md](./sqlite.md) — Target SQLite driver, `DbShim` & `build_migrations`
- [orm-sqlite.md](./orm-sqlite.md) — `SchemaIr`, `diff`, `renderMigration`, `runner`
- [docgen.md](./docgen.md) — `kw-introspect` mount & `build_docgen`
- [app-wiring.md](../guides/app-wiring.md) — Wiring `commit-migration` in root `build.zig`
