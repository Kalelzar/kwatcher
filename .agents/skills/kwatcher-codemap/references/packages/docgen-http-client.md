# docgen-http-client (`packages/docgen-http-client`)

- **Module**: `@import("kw-docgen--http_client")` (`src/root.zig`) (`.zon`: `.kw_docgen_http_client`, v0.2.0, Zig 0.17.0)
- **Layer**: 1 (Leaf Docgen & Drivers)
- **Build Options**: `.all` (`bool`, default `false`), `.lib` (`bool`, default = `all`) (**no `.metrics` option** and **no `.openapi_version` option** — do not pass `.metrics` in `b.dependency`)
- **Build Steps**: `check` (builds static lib `kw-docgen--http_client` with `use_llvm = true`, runs `test`, checks `fmt`), `test` (runs tests on `kw-docgen--http_client` with `use_llvm = true`), `fmt` (checks `src/`, `build.zig`, `build.zig.zon`; attached to `check` and default install step), `docs` (`zig-out/docs`)
- **Internal Dependencies** (sibling-or-vendored via `kwDependency`): `kw-docindex` only. Deliberately does **not** depend on `kw-http-client`, `kw-core`, or `kw-docgen` (`kw-docschema` / `kw-docexample`).

Build-time egress HTTP docgen backend emitting a compact OpenAPI 3.2.0-shaped client document per upstream `http-client` driver.

---

## Exported API & Output Format (`src/root.zig`)

Sole public export:

```zig
pub fn docgen(
    comptime Driver: type,
    io: std.Io,
    out_dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    doc_index: *const docindex.DocIndex,
    name: []const u8,
    version_str: []const u8,
) !void
```

- **No runtime introspection**: Does **not** export `emitRuntime` and exposes no `kw-introspect--http_client` module (planned follow-up work).
- **On-disk output**: Writes **compact (single-line) JSON** plus trailing `\n` via a 4096-byte buffered `file.writer` to `openapi-client-<name>-<driver_key>-<version>.json` (`<driver_key>` = `@tagName(Driver.key)`), logging an info line and using a function-local `ArenaAllocator` for temporary formatted strings.
- **Document envelope**: Hardcoded OpenAPI `3.2.0` with no `components` / `$ref` deduplication (all schemas are inlined):
  - `"openapi": "3.2.0"`, `"x-kw-document": "egress-client"`
  - `"info": { "title": "<name> egress client: <driver_key>", "version": "<version_str>" }`
  - `"paths": { ... }`
- **Error handling**: Propagates allocation, file creation, and writer/flush errors via `!void`. `writeSchema`/`writeContent` return `anyerror!void` (erased error set for recursion).

---

## Structural Route, Codec & Response Probing (`src/root.zig`)

Matches `kw-http-client`'s route surface purely structurally (note: despite the file header comment mentioning `R.id` / `R.method`, the code only accesses `Driver.key`, `Driver.Routes`, and `R.meta`):

- **Per-route `R.meta` fields read**:
  - `meta.path` (`[]const u8`), `meta.method` (enum, lowercased via `@tagName` into a 16-byte stack buffer), `meta.name` (`operationId`), `meta.raw` (`"x-kw-raw"`), `meta.provide` (`"x-kw-provide"`), `meta.norecord` (`"x-kw-norecord"`).
  - **Doc comments (`kw-docindex`)**: Queries `doc_index.declDoc(meta.raw)` once per route and emits it verbatim as `"description"` when present (no first-sentence `summary` split; struct/field doc comments are not queried).
  - **`meta.Captures` (`?type`)**: Struct fields emitted as `"in": "path"`, `"required": true` parameters.
  - **`meta.Query` (`?type`)**: Struct fields emitted as `"in": "query"`, `"required": @typeInfo(f.type) != .optional and f.default_value_ptr == null` parameters.
  - **`meta.PayloadOut` (`?type`)**: Emitted as `"requestBody": { "content": ... }` (no `"required"` key).
  - **`meta.responses`**: Slice/array of `{ .match, .PayloadIn }` entries, each emitting `"description": ""` and optional `"content"`:
    - **Response keys (`matchKey`)**: `.direct` -> decimal `@backingInt(status)` (`[8]u8` buffer), `.class` -> `"2XX"` (`.success`) / `"3XX"` (`.redirect`) / `"4XX"` (`.client_error`) / `"5XX"` (`.server_error`), `.err` -> `"x-error"`, `.any` -> `"x-any"`, `.failed` -> `"x-failed"`.
    - **Streaming response suppression**: When `resp.PayloadIn` is `*std.Io.Reader`, `"content"` is **omitted** from the response object (whereas `*std.Io.Reader` in `PayloadOut` still emits `"*/*"` binary content).
- **Codec & `OneOf` probing (`writeContent`)** — checked in order:
  1. **`isOneOf(T)`**: `@typeInfo(T) == .@"struct"` and `@hasDecl(T, "__kw_one_of")`. Fans out `T.Codecs` into multiple `"<C.ContentType>": { "schema": writeSchema(C.Value) }` entries under one `content` object.
  2. **`isCodec(T)`**: `@typeInfo(T) == .@"struct"`, `@hasDecl(T, "ContentType")`, `@hasDecl(T, "Value")`, and `@hasField(T, "value")`. Emits `"<T.ContentType>": { "schema": writeSchema(T.Value) }`.
  3. **Raw / stream**: `T == []const u8 or T == *std.Io.Reader` -> `"*/*": { "schema": { "type": "string", "format": "binary" } }`.
  4. **Fallback**: Any other type -> `"application/json": { "schema": writeSchema(T) }`.

---

## Minimal JSON Schema Reflection (`writeSchema`)

Intentionally minimal inline reflection (does not use `kw-docschema`):

| Zig Type | Emitted JSON Schema |
|---|---|
| `.int`, `.comptime_int` | `{"type":"integer"}` |
| `.float`, `.comptime_float` | `{"type":"number"}` |
| `.bool` | `{"type":"boolean"}` |
| `.optional` (`?T`) | Unwraps directly to `writeSchema(T)` (does **not** emit `"null"`) |
| `.@"enum"` | `{"type":"string","enum":["..."]}` (via `metac.enumFieldsOf`) |
| `[]const u8` / `[]u8` (slice of `u8`) | `{"type":"string"}` |
| Other slices `[]T` & arrays `[N]T` | `{"type":"array","items":<writeSchema(T)>}` (note: `[N]u8` becomes integer array, not string) |
| `.@"struct"` | `{"type":"object","properties":{...}[,"required":[...]]}` (`required` omits optionals and defaulted fields; key omitted if none) |
| Single/many/C pointers, unions, `void`, other | `{}` |

---

## Gotchas

- **Duplicate path keys across different methods**: Each route writes its own top-level entry directly inside `"paths": { ... }` without grouping methods sharing a path. Collision disambiguation (`meta.path ++ "#" ++ meta.name`) only triggers when an earlier route has **both** the same `meta.path` **and** the same `meta.method` (e.g., plain + `PROVIDE` fetches of the same endpoint). Two routes with the same `meta.path` and **different** `meta.method` emit duplicate JSON object keys under `"paths"`.
- **Empty non-null `Captures` + `Query`**: If `meta.Captures` is an empty struct (`struct {}`, non-null) while `meta.Query` is non-null, the query loop unconditionally prefixes `",{"`, producing invalid JSON (`"parameters":[,{...}]`). `kw-http-client` uses `null` when there are no captures.
- **No schema cycle guard**: Self-referential structs via slices/optionals (e.g. `children: []const Node`) will recurse infinitely at comptime in `writeSchema`.
- **Fixed method name buffer**: `method_buf: [16]u8` will panic if a custom method enum tag name exceeds 16 bytes.
- **Tests**: `src/root.zig` has no unit tests of its own and imports `meta_compat.zig` privately, so `std.testing.refAllDecls(@This())` does not run `meta_compat.zig`'s test under `zig build test`.

---

## File Map (`packages/docgen-http-client/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-docgen--http_client` module (v0.2.0), `lib`/`all` options (no `metrics`), `check`/`test`/`fmt`/`docs` steps, sibling-or-vendored `kw_docindex` resolution
- `src/root.zig` — `docgen(...)`, structural route/codec/`OneOf` probing, `matchKey`, minimal inline `writeSchema` & OpenAPI 3.2.0 JSON writer
- `src/meta_compat.zig` — Self-contained Zig 0.17 `@typeInfo` struct-of-arrays helper copy (`fields`, `fieldsOf`, `enumFieldsOf`, etc.; no `kw-core` dependency)

## Related Packages
- [http-client.md](./http-client.md) — Target HTTP egress driver (`R.meta`, `Codec`, `OneOf`, response `match` tags)
- [docgen.md](./docgen.md), [docindex.md](./docindex.md) — Orchestrator & `///` comment index
- [docgen-http.md](./docgen-http.md) — Ingress HTTP docgen backend (uses `kw-docschema`, `kw-docexample`, and `kw-introspect--http`)
