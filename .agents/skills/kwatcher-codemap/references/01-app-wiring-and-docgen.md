# Application Wiring, Docgen, Introspection UI & Templates

Covers **Layer 0** (Root Application), **Layer 1** (`docgen-none`, `docgen-http-client`, `docgen-amqp`, `docgen-http`, `docgen-cron`, `docgen-signal`, `docgen-sqlite`), **Layer 2** (`docgen`, `asyncapi`), **Layer 3** (`kw-http-template`), and **Layer 5** (`docindex`).

---

## 1. Root Application Assembly (`build.zig` & `src/main.zig`)

### Build Graph Pattern (`build.zig`)
1. **Shared `wireApp` helper**: Build the app module once for `target` (installed binary) and once for `gen_target` (`x86_64/host-musl` on Linux so build-time docgen executables avoid system glibc `.sframe` and run without LLVM).
2. **Consistent `.metrics` option**: Pass `.metrics = include_metrics` to every `kw-*` dependency that declares it (`kw_docgen_http_client` is the one exception without a `metrics` option).
3. **SQLite migrations**: Call `@import("kw_sqlite").build_migrations.wire(b, app, "migrations")` on both app copies to expose `"kw-sqlite--snapshot"` and `"kw-sqlite--migrations"`.
4. **Templates (`kw-http-template`)**: When `ui` is enabled, call `@import("kw_http_template").build_templates.wire(b, .{ ... })` with `packageSource(dep, prefix, &.{"templates"})` for `core`, `http`, `cron`, `signal`, `sqlite`, then override `"kw-http-template"` on each `kw-introspect*` module.
5. **Docgen (`kw-docgen`)**: Call `@import("kw_docgen").build_docgen.wire(b, .{ .consumer = app, .entrypoint = entrypoint, .backends = backends, ... })` after all imports are attached. This adds `"kw-gen--docs"` to `app`, installs JSON/SQL/ZON docs to `zig-out/docs`, and returns `docs.docgen_step`, `docs.docgen_path`, and `docs.docgen_tests`.
6. **Commit migrations step**: Expose `zig build commit-migration -Dmigration-name=<name>` via `kw_docgen_sqlite`'s `"kw-sqlite-commit"` artifact taking `(docs.docgen_path, "migrations", name)`.

### Application Entrypoint Pattern (`src/main.zig`)
- **`main(init: std.process.Init)`** passes `init.gpa`, `init.io`, `init.environ_map` to `juicyMain`.
- **Allocators**: Create `core.mem.PersistentAllocator.init(io, backing)`, derive `root` (`"kwatcher"`) and `di` suballocators, and register `&allocator_context` (`struct { persistent: *core.mem.PersistentAllocator }`) as `.static(.all, &allocator_context)`.
- **Signals**: Call `signal.blockRouted(signal_routes)` **before** any threads spawn.
- **Config**: `core.config.findConfigFile(Config, arena, io, environ, name)`.
- **Drivers**: Build each driver with `<pkg>.Driver.new(.key)...build()`, combine in `pub const drivers = struct { pub const drivers = core.DriverRegistry.new().client(client_info).lifecycle(...).registerHandler(...)...; };`, then derive `const Scheduler = drivers.drivers.SchedulerMap();`.
  - `pub const drivers.drivers` and `pub const client_info` are the entry symbols expected by `kw-docgen` via `@import("entrypoint")`.
- **DI & Server**: Chain `.static(...)` / `.with(...)` on `core.deps.DependencyContainer(Config).new(io, drivers.drivers, allocator)`, then `kwatcher.server.Server(@TypeOf(deps), drivers.drivers).init(io, environ, root, deps, workers)` and `try server.start()`.

---

## 2. Build-Time Docgen Pipeline (`packages/docgen` — `kw-docgen`)

- **Modules & Artifacts**:
  - `kw-docgen` (library + exe `kw-docgen`) — orchestrator that `@import`s `"entrypoint"`, walks `docindex`, calls `backend.docgen(...)` per driver, and calls `backend.emitRuntime(...)` per unique kind to emit `manifest.zig`.
  - `dummy` (`src/dummy.zig`) — stub `"kw-gen--docs"` (`pub const isDocgen = true;`) injected into `entrypoint` so docgen breaks the self-referential cycle cleanly.
  - `kw-docschema` (`src/schema/root.zig`) — protocol-agnostic JSON Schema model (`Schema`, `SchemaKind`, `Property`, `Components`, `SecurityScheme`) + Zig-type reflection (`reflect.schemaFor`, `reflect.Ctx`, `reflect.contentTypeOf`).
  - `kw-docexample` (`src/example/root.zig`) — build-time sample synthesis & serialization (`exampleFor`, `scalarExample`, `Value`, `synthesize`, `serialize`).
  - `kw-introspect` (`src/introspect/root.zig`) — runtime UI core (`Mount`, `MountWith`, `Assemble`, `security.*`).
- **Build helper**: `@import("kw_docgen").build_docgen` (`build_docgen.zig`): `Backend`, `Options`, `Result`, `wire(b, opts)`.

### Introspection UI (`kw-introspect`)
- **`introspect.MountWith(docs, backends_tuple, .{ .auth = "scheme" })`** (in `src/introspect/private_mount.zig`):
  - Assembles a `.private` HTTP driver serving open shell/login/static routes + auth-wrapped fragments/actions (`auth_oidc.WithAuth`) + backend tabs (`introspect_http`, `introspect_cron`, `introspect_signal`, `introspect_sqlite`).
  - Exposes `.register(base_registry)` (no-op during `docs.isDocgen`) and `.deps` (registered via `.with(.private, introspection.deps, allocator)`).
  - Security registries owned by app & registered as `.static(.private, ...)`: `introspect.security.AuthSchemesCtx`, `LoginClientsCtx`, `UiAuthCtx`.

---

## 3. Leaf Docgen Backends (`packages/docgen-*`)

All backends implement `pub fn docgen(comptime Driver: type, io: std.Io, out_dir: std.Io.Dir, allocator: std.mem.Allocator, doc_index: *const docindex.DocIndex, name: []const u8, version: []const u8) !void`. UI-capable backends also export `pub const emitRuntime` and a `kw-introspect--<kind>` module + `templates/*.zmpl`.

| Package | Modules Exported | On-Disk Output | Runtime UI Module & Features |
| :--- | :--- | :--- | :--- |
| `packages/docgen-none` | `kw-docgen--none` | None (logs skip) | None |
| `packages/docgen-http` | `kw-docgen--http`, `kw-introspect--http` | `openapi-<name>-<key>-<ver>.json` (OpenAPI 3.2.0, `-Dopenapi_version`) | `kw-introspect--http`: HTTP operation list + Try-it form (`templates/*.zmpl`) |
| `packages/docgen-amqp` | `kw-docgen--amqp` | `asyncapi-<name>-<key>-<ver>.json` (AsyncAPI 3.0.0, `-Dasyncapi_version`) | None |
| `packages/docgen-http-client` | `kw-docgen--http_client` | `openapi-client-<name>-<key>-<ver>.json` (structural probe; no `kw-http-client` dep) | None (planned) |
| `packages/docgen-cron` | `kw-docgen--cron`, `kw-introspect--cron` | None (no-op) | `kw-introspect--cron`: Cron timers list, run-now, cancel, resurrect (`templates/*.zmpl`) |
| `packages/docgen-signal` | `kw-docgen--signal`, `kw-introspect--signal` | None (no-op) | `kw-introspect--signal`: Signal handler list + Send signal action (`templates/*.zmpl`) |
| `packages/docgen-sqlite` | `kw-docgen--sqlite`, `kw-introspect--sqlite`, exe `kw-sqlite-commit` | `sqlite-schema-*.sql`, `sqlite-schema-*.zon`, `sqlite-migration-*.{up,down}.sql` | `kw-introspect--sqlite`: Tables, queries, migrations list + live SQL console (`templates/*.zmpl`) |

---

## 4. Supporting Documentation & Template Packages

### `packages/asyncapi` (`kw-asyncapi`)
- Version-neutral AsyncAPI model (`Document`, `Info`, `Channel`, `Operation`, `Message`, `Components`, `Action`), protocol bindings (`bindings.zig`), version parser (`parseVersion`, `AsyncApiVersion`), and `serialize(doc, writer)` (`emit/v3_0_0.zig`).

### `packages/docindex` (`kw-docindex`)
- AST/token doc-comment miner (`std.zig.Ast`) used at build time by `kw-docgen`.
- `docindex.build(io, gpa, source_roots)` walks `.zig` files and builds `DocIndex`:
  - `declDoc(name)` — matches `///` on `fn`/`const`/`var` (including `@"quoted"` route names).
  - `typeDoc(name, field_names)` / `fieldDoc(name, field_name, field_names)` — disambiguates type collisions by exact field set.
  - `hasSchema(name, ver)` / `schemaDoc(name, ver)` / `schemaFieldDoc(name, ver, field)` — reconstructs `core.schema.Schema(ver, name, Payload)` and `MergeStructs` types.

### `packages/kw-http-template` (`kw-http-template`)
- Wraps `zmpl` for HTTP responses with content negotiation.
- **Build helper** (`build_templates.zig`): `wire(b, .{ .target, .optimize, .metrics, .sources })` + `packageSource(dep, prefix, &.{"templates"})`.
- **Runtime API** (`src/root.zig`, `src/template.zig`, `src/value.zig`):
  - `WithTemplates(prefix, routes, exclude_content_types)`: transforms HTTP routes so `http.data.Html` routes render via `TemplateOnlyHandler`, and other routes become content-negotiated (`Accept` header -> `text/html` via zmpl or original formatter e.g. JSON). Templates are resolved by `zmpl.findPrefixed(prefix, R.id)`.
