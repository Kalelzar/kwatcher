# docgen-http (`packages/docgen-http`)

- **Modules**: `@import("kw-docgen--http")` (`src/root.zig`), `@import("kw-introspect--http")` (`src/introspect/root.zig`) (`.zon`: `.kw_docgen_http`, v0.2.0, Zig 0.17.0)
- **Layer**: 1 (Leaf Docgen & Drivers)
- **Build Options**: `.all` (`bool`, default `false`), `.lib` (`bool`, default = `all`), `.metrics` (`bool`, default `false`), `.openapi_version` (`[]const u8`, default `"3.2.0"`)
- **Build Steps**: `check` (builds static lib `kw-docgen--http`, runs unit tests, checks `fmt`), `test` (runs `kw-docgen--http` tests with `use_llvm = true`), `fmt` (attached to default install step), `docs` (`zig-out/docs`). `kw-introspect--http` compiles only inside a consumer graph that wires `kw-http-template` templates and passes `Docs`.
- **Internal Dependencies** (sibling-or-vendored via `kwDependency`):
  - `kw-docgen--http` -> `kw-docindex`, `kw-docschema` & `kw-docexample` (from `kw_docgen`), plus `build_config` options (`enable_metrics`, `metrics_package = "docgen-http"`, `openapi_version`). Deliberately **zero** `kw-core`/`kw-http`/`kw-http-template` imports so the host docgen binary stays decoupled.
  - `kw-introspect--http` -> `kw-core`, `kw-http`, `kw-http-template`. Receives generated `kw-gen--docs` as a comptime `Docs` parameter rather than `@import`ing it (avoids a build cycle).

Build-time OpenAPI 3.2.0 generator + runtime manifest projector (`kw-docgen--http`), and runtime HTTP IntrospectUI plugin (`kw-introspect--http`) providing an operation catalog, examples tab, and browser-side Try-it client.

---

## Build-Time OpenAPI Generator (`kw-docgen--http`)

### Entrypoint & Versioning (`src/root.zig`, `src/version.zig`, `src/openapi.zig`)

- **`docgen(comptime Driver, io, out_dir, allocator, doc_index, name, version_str) !void`**:
  - Parses `build_config.openapi_version` via `version.parse` (`OpenApiVersion = enum { v3_2_0 }`); unsupported versions fail loudly with `error.UnsupportedOpenApiVersion`.
  - Runs `extract.buildDocument(Driver, .{ .title = name, .version = version_str }, ver, doc_index, arena)`.
  - Writes pretty-printed JSON (`.indent_2` + trailing `\n`) to `openapi-<name>-<driver_key>-<version>.json` via `openapi.serialize`.
- **`emitRuntime`**: re-exported from `src/runtime.zig`.

### Neutral Model & Extraction (`src/model.zig`, `src/extract.zig`)

- **Model (`src/model.zig`)**: Re-exports `Schema`, `SchemaKind`, `Property`, `Components`, `SecurityScheme` from `kw-docschema`, and adds HTTP types: `Document`, `Info`, `PathItem`, `Method` (`get`/`head`/`post`/`put`/`delete`/`connect`/`options`/`trace`/`patch`), `Operation`, `SecurityRef`, `ParameterLocation` (`enum { path, query }`), `Parameter`, `RequestBody`, `Content`, `Response`.
- **Structural Route Extraction (`extract.buildDocument`)**: Iterates `Driver.Routes` structurally (no `kw-http` import) and groups operations by templated path in insertion order:
  - **Paths & Path Params**: Renders `R.inner.path` segments (`.static`, `.capture` -> `{name}`, `.parameter` -> `{name}`, `.compound` -> concatenated; empty -> `"/"`). Extracts `.capture`/`.parameter` segments (recursing into `.compound`) as `required = true` path parameters.
  - **Query Params & Body**: Reads `R.CallContext.query` struct fields (if present; `required` iff `default_value_ptr == null` and non-optional) and `R.CallContext.body` (if present; always `required = true`, `content_type = reflect.contentTypeOf(Body)`).
  - **Doc Comments**: Looks up `doc_index.declDoc(R.inner.raw)`. `summary` is the first sentence (up to first `.` followed by space/EOL or first `\n`); `description` holds the full text only when longer than `summary` (else `null`). Falls back to `"<METHOD> <path>"` with `description = null`.
  - **Responses & Content Negotiation**:
    - `findStatusUnion(R.Return)` checks `Return`, `Return.value`, or any union field whose variant names all match `std.http.Status` tags (matches `http.data.Json`/`ApiResult`/`Html` and hand-rolled status unions without importing `kw-http`). Each variant becomes a `Response` (`@backingInt(status)` + `status.phrase() orelse ""`; `void` omits `content`).
    - Non-union returns emit `204 No Content` for `void`, or `200 OK` otherwise.
    - Media types come from `Return.AllowedTypes` enum (used by `kw-http-template` `Many` wrappers) or `reflect.contentTypeOf(Return)`. If a payload declares `pub const ContentType`, it overrides the set with a single entry; otherwise JSON-ending content types (`endsWith("json")`) get the reflected schema and non-JSON types (e.g. `text/html`) get `{ .kind = .string }`.
  - **Security**: Structurally scans `R.metadata` for structs with `scheme`, enum `kind` matching `model.SecurityScheme.Kind` (`.http_bearer`), and `scopes`; populates both `op.security` and `components.security_schemes`.

### OpenAPI 3.2.0 Serializer (`src/emit/v3_2_0.zig`)

- Emits OpenAPI `3.2.0` / JSON Schema 2020-12:
  - Nullability uses type arrays `["<base>", "null"]`; nullable `$ref` wraps in `anyOf: [{ "$ref": ... }, { "type": "null" }]`; nullable `.one_of` appends `{ "type": "null" }`; nullable `.empty` emits `{ "type": "null" }`.
  - Non-nullable `$ref` emits sibling `description`; property doc comments (`prop.description`) override the property schema's `description`.
  - Omits `components` when both `schemas` and `security_schemes` are empty. `.http_bearer` emits `{ "type": "http", "scheme": "bearer", "bearerFormat": "JWT" }`.

---

## Runtime Manifest Projection (`src/runtime.zig`)

Called once for `"http"` by `kw-docgen`: filters `Drivers` to `@tagName(Drv.kind) == "http"`, rebuilds each driver's `model.Document` (`.v3_2_0`), and appends self-contained Zig definitions (no imports) to `manifest.zig`:

- **Generated types**: `HttpExample`, `HttpParam`, `HttpField`, `HttpBody`, `HttpResponse`, `HttpSecurity`, `HttpOperation`, `HttpDocument`, and `pub const http_documents: []const HttpDocument`.
- **Pre-synthesized examples**: Uses `kw-docexample` (`scalarExample` for parameter inputs, `exampleFor` for `request_example` and each response content type with a registered serializer).
- **Body fields**: Resolves top-level `$ref` bodies against `components.schemas` via `refName` (bare component name) and emits flat `HttpField` rows when `.object`.
- **Gotchas**:
  - **Skips all `.options` operations** (`if (op.method == .options) continue`) to hide auto-added CORS preflights whose IDs (`"[CORS] ..."`) aren't URL-safe for fragment routes; user-defined `OPTIONS` routes are therefore also omitted from the runtime UI.
  - **Single security scheme**: `HttpOperation.security: ?HttpSecurity` records only `op.security[0]`.
  - **Display type strings**: `typeString` flattens primitives/arrays (`integer<int64>`, `string[]`), but `.ref` emits the raw `schema.ref` string (`"#/components/schemas/Foo"`) rather than stripping to the bare name.

---

## Runtime IntrospectUI Plugin (`kw-introspect--http`)

### Plugin Contract & Routes (`src/introspect/{root,routes}.zig`)

- **Plugin exports** (`src/introspect/root.zig`): `introspected_kind = "http"`, `icon = @embedFile("assets/http.svg")` (overridable via consumer `static/icons/http/<key>.svg`), and `generate = routes.generate`.
- **`generate(comptime Docs: type) struct { http: []const type }`**: Compiles all routes with `void` route context (so they fold into any HTTP driver regardless of its routing context) and splits them across two `http_template.WithTemplates` prefixes:
  - **`"http"` prefix** (`Browser(Docs)`, templates in `packages/docgen-http/templates/`):
    - `GET _introspect/http/{key}/view @httpView` -> `Json(HttpView, &.{200})` (`Cache-Control: public, max-age=60`): returns `OpStub` list (`id`, `method`, `path`, `summary`, `secured`); unknown `key` returns empty list.
    - `GET _introspect/http/{key}/op/{operationId} @httpOperation` -> `Json(OpInfo, &.{200, 404})` (`Cache-Control: public, max-age=60` on `200`): full `Docs.HttpOperation` or RFC 9457 `ProblemDetails` `404` (`instance` = `correlation_id` fetched from `depctx.require(core.event.Properties)`).
    - `GET _introspect/http/{key}/op/{operationId}/try @httpTryForm` -> `Html(OpInfo, &.{200, 404})`: resolves target mount port via `depctx.require(core.mem.Keyed(*http.Config, D.key))` (comptime scan over `Docs.drivers`) so Try-it targets that mount's port instead of the introspection UI's origin.
  - **`"core"` prefix** (`Examples(Docs)`, template `httpExamples.zmpl` lives in `packages/docgen/templates/` to share `_viewJson`):
    - `GET _introspect/http/{key}/op/{operationId}/examples @httpExamples` -> `Html(OpInfo, &.{200, 404})`.

### Templates & Try-It Client (`templates/*.zmpl`)

- **`_methodBadge.zmpl`**: Color-coded HTTP verb badge partial (`GET`/`POST`/`PUT`/`PATCH`/`DELETE`).
- **`httpView.zmpl` + `httpOperation.zmpl`**: Operation list lazily hydrates each card on scroll via HTMX (`hx-trigger="intersect"`, `hx-swap="outerHTML"`) and opens `/try` into `<aside id="op-panel">` on click.
- **`httpTryForm.zmpl`** (Alpine `kwTryIt(method, path, port, scheme)`):
  - **Direct browser fetch (no server proxy)**: Builds `protocol//hostname:port + path` when `port` is set (cross-origin; target mount must allow CORS with `Access-Control-Allow-Headers: *`), falling back to same-origin when empty.
  - **Validation**: Live block-until-valid checks for required params, integer/number/boolean parsing, non-empty/valid JSON body, and presence of an auth token for secured operations.
  - **Dual-token auth**: Target API request sends `Authorization: Bearer <sessionStorage["kw:auth:token:<scheme>"]>` (from `/_introspect/auth`, decoding JWT claims client-side for the signed-in/expiry banner). JSON responses (`application/json` or `*+json`) are POSTed to `/_introspect/render/application/json` using the separate UI token `sessionStorage["kw:introspect:token"]`; other types fall back to escaped `<pre><code>`.
  - **Trace propagation**: Sends `window.kwCorrelationId()` as `X-Correlation-Id` on both the target API fetch and the render POST.
  - **Gotcha**: Avoid JS backslash escapes in `<script>` blocks inside `.zmpl` templates (`zmpl` mangles them).

---

## File Map (`packages/docgen-http/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-docgen--http` and `kw-introspect--http`, `openapi_version`/`metrics`/`lib`/`all` options, sibling-or-vendored `kwDependency`
- `src/root.zig` — `kw-docgen--http` exports (`docgen`, `emitRuntime`) and package test aggregator
- `src/{extract,model,openapi,version,runtime}.zig` — Structural route extractor, neutral HTTP model, OpenAPI version registry/dispatcher, runtime `manifest.zig` projector
- `src/emit/v3_2_0.zig` — OpenAPI 3.2.0 / JSON Schema 2020-12 JSON serializer
- `src/meta_compat.zig` — Self-contained Zig 0.17 `@typeInfo` struct-of-arrays helper copy (since `kw-docgen--http` cannot depend on `kw-core`)
- `src/introspect/{root,routes}.zig`, `src/introspect/assets/http.svg` — `kw-introspect--http` plugin contract, routes, embedded SVG icon
- `templates/{httpView,httpOperation,httpTryForm,_methodBadge}.zmpl` — `zmpl` HTML fragments (`"http"` template prefix)

## Related Packages
- [http.md](./http.md) — Target HTTP ingress driver, `http.data.{Json,Html,ApiResult,ProblemDetails}`, `http.security`, `http.middleware.cors`
- [docgen.md](./docgen.md) — `kw-docgen` orchestrator, `kw-docschema`, `kw-docexample`, `kw-introspect` (`MountWith`, `_introspect/auth`, `_introspect/render/*`, `httpExamples.zmpl`)
- [docindex.md](./docindex.md) — `///` doc-comment index queried by `extract.zig`
- [kw-http-template.md](./kw-http-template.md) — `WithTemplates("http"|"core", ...)` wrapper & `AllowedTypes` multi-representation support
