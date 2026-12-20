# docindex (`packages/docindex`)

- **Module**: `@import("kw-docindex")` (`.zon`: `.kw_docindex`, v0.2.0)
- **Layer**: 5 (Dependency-Free Foundations)
- **Build Options**: `.lib` (`bool`, default `all`), `.all` (`bool`, default `false`) — no `.metrics` option
- **Internal Dependencies**: None (zero `.zon` dependencies)

Zero-dependency Zig AST/token doc-comment miner (`std.zig.Ast`) used at generation time by `kw-docgen` and all `docgen-*` backends to attach `///` and `//!` documentation to reflected routes, container types, and `core.schema.Schema(...)` payloads.

---

## Building & Indexing (`src/root.zig`)

- **`docindex.build(io: std.Io, gpa: std.mem.Allocator, source_roots: []const []const u8) !DocIndex`**:
  - Initializes a `DocIndex` backed by `std.heap.ArenaAllocator.init(gpa)` and walks each root relative to `std.Io.Dir.cwd()`.
  - **Directory skipping**: Skips `.zig-cache`, `zig-out`, `.git`, and any dot-prefixed directory (`name.len > 1 and name[0] == '.'` except `".."`). Only `.directory` and `.file` entries are visited (symlinks ignored); **`vendor/` is not skipped**.
  - **File filtering & limits**: Reads `.zig` files up to `1 << 24` bytes (16 MiB). Missing roots (`FileNotFound`/`NotDir`) are ignored silently; other root or per-file read/parse errors log `std.log.warn` and continue rather than failing the build.
- **`docindex.indexSource(gpa: std.mem.Allocator, index: *DocIndex, src: [:0]const u8) !void`**:
  - Parses `src` with `std.zig.Ast.parse(gpa, src, .{ .mode = .zig })` and runs three passes in order:
    1. **Token pass (`scanDecls`)** — populates `index.decls`.
    2. **AST container walk (`walkContainer`)** — populates `index.types` and per-file `MergeCtx`.
    3. **Schema reconstruction (`resolveSchemaMerges`)** — resolves pending `Schema(...)` decls into `index.schemas`.

---

## `DocIndex` API & Lookup Semantics

Exported types: `DocIndex` (fields: `arena`, `decls`, `types`, `schemas`), `FieldDoc` (`{ name, doc }`), `TypeEntry` (`{ doc, field_names, field_docs }`), and `SchemaEntry` (`{ version, doc, field_docs }`). Call **`index.deinit()`** to free the internal arena (owns all indexed strings, maps, and lists).

- **Declarations (`declDoc(name) -> ?[]const u8`)**:
  - Looks up contiguous `///` doc comments (joined with `'\n'`, stripping `///` and at most one leading space) attached to `fn`, `const`, or `var` declarations by exact unquoted name (e.g. `@"GET /api/v1/users @listUsers"` -> `"GET /api/v1/users @listUsers"`). Returns `null` for empty `name`.
  - Linear token scan: `pub` between `///` and `fn`/`const`/`var` is transparent; `//!` is not indexed into `decls`.
- **Container Types & Fields (`typeDoc(name, field_names)`, `fieldDoc(name, field_name, field_names)`)**:
  - Indexed by **bare declaration name** (not file/module path), recursing into nested `const Name = struct/enum/union/opaque { ... }` decls (root file container `""` is skipped).
  - Precedence: `///` on the `const Name = ...` declaration wins over `//!` container doc comments at the top of the container body.
  - Tuple-like container fields are ignored; wholly undocumented types (`doc == null and field_docs.len == 0`) are not registered.
  - **Collision disambiguation (`pickType`)**: Requires an **exact, order-independent field-set match** against `field_names` even when only one candidate exists. Returns `null` if zero or >=2 candidates match (genuine ambiguity never guesses).
- **Wire Schemas (`hasSchema(name, ver)`, `schemaDoc(name, ver)`, `schemaFieldDoc(name, ver, field)`)**:
  - Recognizes `const`/`var` decls initialized by a call whose callee ends in `Schema` (e.g. `Schema(...)` or `schema.Schema(...)`) with >=3 args where arg 0 is a `u32` integer literal (`version`) and arg 1 is a string literal (`wire_name`). Keyed by `(wire_name, version)` so multiple versions of the same wire name resolve independently.
  - Prepends hardcoded `schema_envelope` docs mirroring `core.schema.SchemaUtils`:
    - `schema_version`: `"The version of the schema."`
    - `schema_name`: `"The name of the schema"`
  - Resolves payload arg 2 (`resolveFields`, max depth 16) across:
    - Inline containers (`struct { ... }`) — extracts `///`-documented non-tuple fields.
    - `MergeStructs(A, B)` (callee ending in `MergeStructs`, >=2 args) — recursively concatenates `A` then `B`.
    - Nested `Schema(ver, name, Payload)` (>=3 args) — recurses into `Payload`.
    - Bare single-token local identifiers — follows `const Name = <expr>` recorded anywhere in the same file.

---

## Heuristics & Gotchas

- **Token-pass limitations (`declDoc`)**: `index.decls.put` is **last-write-wins** across all indexed files/scopes. Only `pub` is skipped between `///` and `fn`/`const`/`var` — modifiers like `inline`, `export`, `extern`, or `comptime` drop the doc comment. Conversely, the scan is intentionally over-broad (e.g., local decls or `*const T` after a doc comment can enter `decls`).
- **Quoted identifier unquoting**: `unquoteIdentifier` strips leading `@"` and trailing `"` verbatim without interpreting Zig string escapes.
- **Empty containers drop `//!`**: `containerDoc` scans backwards from `members[0]`, so an empty container with only `//!` comments has no doc.
- **File-local schema resolution only**: `MergeCtx` is scoped per file inside `indexSource`. Cross-file / qualified payload references (e.g., `Schema(1, "x", mod.Payload)` or `MergeStructs(other.Base, ...)`) cannot be followed and silently contribute zero field docs.
- **Literal-only `Schema(...)` metadata & doc**: Non-literal version/name args (e.g. `const` refs or generic helpers returning `Schema(...)`) are skipped. `schemaDoc` only reads `///` on the `Schema(...)` decl itself (does not fall back to the payload struct's doc). Duplicate `(name, version)` entries resolve to the first match.
- **Envelope drift risk**: `schema_envelope` in `src/root.zig` must stay manually synced with `SchemaUtils` in `packages/core`.

---

## File Map (`packages/docindex/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-docindex` module (`src/root.zig`), optional static lib (`-Dlib`/`-Dall`), `check`/`test`/`fmt`/`docs` steps (unit tests run under `check` and `lib`; `fmt` runs under `check` and `install`)
- `src/root.zig` — Directory walker (`build`), 3-pass indexer (`indexSource`), `DocIndex`/`TypeEntry`/`SchemaEntry`/`FieldDoc`, `Schema`/`MergeStructs` reconstruction, and unit tests
- `src/meta_compat.zig` — Private verbatim copy of Zig 0.17 `@typeInfo` reflection compatibility helpers (not re-exported; used only for `comptime { metac.refAllDeclsRecursive(@This()); }` so `kw-docindex` stays free of `kw-core`)

## Related Packages
- [core.md](./core.md) — `Schema` / `SchemaUtils` whose envelope fields are mirrored in `schema_envelope`
- [docgen.md](./docgen.md) — Runs `docindex.build` and passes `*const docindex.DocIndex` to backends
- [docgen-http.md](./docgen-http.md), [docgen-amqp.md](./docgen-amqp.md), [docgen-http-client.md](./docgen-http-client.md), [docgen-cron.md](./docgen-cron.md), [docgen-signal.md](./docgen-signal.md), [docgen-sqlite.md](./docgen-sqlite.md), [docgen-none.md](./docgen-none.md) — `kw-docindex` consumers
