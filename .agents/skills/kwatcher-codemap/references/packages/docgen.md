# docgen (`packages/docgen`)

- **Modules**: `@import("kw-docgen")`, `@import("dummy")`, `@import("kw-docschema")`, `@import("kw-docexample")`, `@import("kw-introspect")` (`.zon`: `.kw_docgen`, v0.2.0, Zig 0.17.0)
- **Executable**: `kw-docgen` (root module `kw-docgen` -> `src/root.zig`)
- **Build Helper** (`build.zig`): `pub const build_docgen = @import("build_docgen.zig");` (consumer imports via `@import("kw_docgen").build_docgen`)
- **Layer**: 2 (Generators, Protocols & Domain Drivers)
- **Build Options**: `.metrics` (`bool`, default `false`), `.exe` (`bool`, default = `all`), `.all` (`bool`, default `false`)
- **Build Steps**: `check`, `test`, `test-schema`, `test-example`, `fmt`, `docs` (standalone `check`/`test` run `kw-docschema` + `kw-docexample`; `kw-docgen` exe & tests require `-Dall=true` because they import build-time-injected `entrypoint` and `kw-gen--modules`; `kw-introspect` compiles only inside a consumer graph)
- **Internal Dependencies**:
  - `kw-docgen` -> `kw-core`, `kwatcher` (`../runtime`), `kw-docindex`
  - `kw-docschema` -> `kw-docindex`
  - `kw-docexample` -> `kw-docschema`
  - `kw-introspect` -> `kw-core`, `kwatcher`, `kw-http`, `kw-auth-oidc`, `kw-http-template` (kept separate from `kw-docgen` so the host generator never pulls in HTTP/zmpl)

Build-time documentation orchestrator, protocol-agnostic JSON Schema & example synthesis kernels, and the runtime Introspection UI core.

---

## Build Graph Helper (`build_docgen.zig`)

- **`Backend`**: `struct { kind: []const u8, module: *std.Build.Module }` — maps `@tagName(Driver.kind)` to a `kw-docgen--<kind>` module. Kinds without an entry are skipped with an info log.
- **`Options`**:
  - `metrics: bool = false`, `target: std.Build.ResolvedTarget`, `optimize: std.lang.Optimize = .debug` (the generator's, not the app's; backends and an explicit `entrypoint` must match it)
  - `consumer: *std.Build.Module` — receives the generated `"kw-gen--docs"` import; its own imports must already be wired before calling `wire`.
  - `entrypoint: ?*std.Build.Module = null` — host-target copy of the app to introspect (must NOT import `kw-gen--docs`). When `null`, `deriveEntrypoint` clones `consumer`'s root source, `import_table`, `link_libc`, and `omit_frame_pointer` onto `b.graph.host` with `.optimize = .debug` (and `.dwarf_format = .@"64"` on ELF).
  - `app_source_root: []const u8 = "src"`, `backends: []const Backend`, `docgen_dep_name: []const u8 = "kw_docgen"`.
- **`Result`**:
  - `build_step: *std.Build.Step.Compile` (`kw-docgen` exe), `docgen_step: *std.Build.Step.Run`, `install_docs: *std.Build.Step.InstallDir`, `docgen_path: std.Build.LazyPath`, `docgen_tests: *std.Build.Step` (not gated ahead of codegen; attach to the app's `test` step, not to install).
- **`wire(b, opts)`**:
  1. Instantiates `opts.docgen_dep_name` with `.all = true`.
  2. Attaches `entrypoint` to `kw-docgen`, and injects `dummy` (`isDocgen = true`) as `"kw-gen--docs"` into `entrypoint` to break the self-referential cycle.
  3. Generates `modules.zig` via `b.addWriteFiles()` (`pub const <kind> = @import("kw-docgen--<kind>");`) and attaches it as `"kw-gen--modules"` on `kw-docgen`.
  4. Runs `kw-docgen` with `addOutputDirectoryArg2("kw-docgen", .{})`, `opts.app_source_root`, and every non-empty `build_root` in `@import("root").dependencies.packages`.
  5. Installs `*.json`, `*.sql`, `*.zon` (excluding `manifest.zig`) to `zig-out/docs` on `b.getInstallStep()`.
  6. Adds the step `docgen` (everything, `manifest.zig` included, into `PREFIX/docgen`) and the option `-Dgenerated-docs=DIR`, with which a build takes such a directory instead of running the generator.
  7. Creates a module at `docgen_path.path(b, "manifest.zig")` and attaches it as `"kw-gen--docs"` on `opts.consumer`.

---

## Orchestrator, CLI & Backend Contract (`src/root.zig`, `src/docgen.zig`, `src/dummy.zig`)

- **`src/root.zig`** (`kw-docgen` module & exe entry point):
  - Exports `pub const generator = @import("docgen.zig");`, `juicyMain(allocator, io, process_args)`, and `main(init: std.process.Init)`.
  - CLI args: `kw-docgen <out_dir> [source_root...]` (`error.NoOutput` if `<out_dir>` is omitted).
- **`src/dummy.zig`** (`dummy` module): `pub const isDocgen = true;`.
- **`src/docgen.zig`** (`generate(io, alloc, out_dir, source_roots)`):
  - Reads `user_root.drivers.drivers` from `@import("entrypoint")` and writes `<out_dir>/manifest.zig` header:
    - `pub const isDocgen = false;`
    - `pub const DriverInfo = struct { kind: []const u8, key: []const u8 };`
    - `pub const drivers: []const DriverInfo = &.{ ... };`
  - Reads `.name` (enum literal) and `.version` (string literal) from cwd's `build.zig.zon` via `std.zig.Ast` + `std.zig.ZonGen` (defaults `"app"` / `"0.0.0"`).
  - Builds `docindex.build(io, alloc, source_roots)`.
  - Calls `backend.docgen(...)` for each driver in `D.drivers` whose kind exists in `kw-gen--modules`.
  - Deduplicates drivers by `@tagName(Drv.kind)` (`core.shared.SetUnionEql`) and calls `backend.emitRuntime(...)` once per unique kind whose backend declares it, appending runtime Zig code directly to `manifest.zig`.
- **Backend contract** (implemented by `packages/docgen-*`):
  ```zig
  // Required:
  pub fn docgen(
      comptime Driver: type,
      io: std.Io,
      out_dir: std.Io.Dir,
      allocator: std.mem.Allocator,
      doc_index: *const docindex.DocIndex,
      name: []const u8,
      version: []const u8,
  ) !void

  // Optional (runtime introspection data appended to manifest.zig):
  pub fn emitRuntime(
      comptime drivers: anytype,
      writer: *std.Io.Writer,
      allocator: std.mem.Allocator,
      doc_index: *const docindex.DocIndex,
      name: []const u8,
      version: []const u8,
  ) !void
  ```

---

## JSON Schema Kernel (`kw-docschema`, `src/schema/*.zig`)

- **Model** (`src/schema/schema.zig`, re-exported by `src/schema/root.zig`):
  - `SchemaKind`: `enum { object, array, string, integer, number, boolean, @"enum", one_of, ref, empty }`
  - `Schema`: `kind`, `nullable = false`, `description`, `format`, `properties: []const Property`, `required: []const []const u8`, `items: ?*const Schema`, `max_items: ?u64`, `enum_values: []const []const u8`, `one_of: []const Schema`, `ref: ?[]const u8`, `minimum: ?i64`, `maximum: ?i64`.
  - `Property`: `{ name, schema, description = null }`.
  - `Components`: `{ schemas: std.array_hash_map.String(Schema), security_schemes: std.array_hash_map.String(SecurityScheme) }`.
  - `SecurityScheme`: `{ kind: enum { http_bearer } }`.
- **Reflection** (`reflect` = `src/schema/reflect.zig`):
  - `Ctx`: `{ allocator: std.mem.Allocator, components: *Components, doc_index: ?*const docindex.DocIndex = null }`.
  - `declaredContentType(T) ?[]const u8` reads `pub const ContentType` on struct/union/enum/opaque; `contentTypeOf(T)` defaults to `"application/json"`.
  - `schemaFor(T, ctx)`:
    - Primitives: `bool` -> `.boolean`; `int` -> `.integer` (`format` `"int64"` if `bits > 32` else `"int32"`, `minimum = 0` for unsigned); `float` -> `.number` (`"double"`/`"float"`); `?T` -> inner with `nullable = true`; `enum` -> `.@"enum"`; `error_set` -> `.string`; `[]const u8` / `[N]u8` -> `.string`; other slices/arrays -> `.array` (`max_items` set for arrays); `*T` -> transparent unwrap; `union` -> `.one_of`; `void`/other -> `.empty`.
    - Named structs register in `ctx.components.schemas` (with an upfront `.object` placeholder to guard self-recursion) and return `.ref` (`"#/components/schemas/<name>"`). Anonymous structs (`__struct_`, `__union_`, `__enum_`, `__anon`, `__opaque_`) inline as `.object`.
    - **Gotchas**:
      - `schema.Schema(ver, name, ...)` envelopes (detected by comptime defaults on `schema_name: []const u8` and `schema_version: u32`) resolve docs via `schemaDoc`/`schemaFieldDoc` and register as PascalCased `<Seg>.V<ver>` (e.g. `afk.status-change`/1 -> `Afk.StatusChange.V1`) **only if** `doc_index.hasSchema(name, version)` is true — generic envelopes stay inline to avoid component collisions.
      - Non-envelope structs resolve docs heuristically by `lastSegment(@typeName(T))` (trimming trailing `)] `) + field name set.
      - A field is `required` iff `default_value_ptr == null` and `@typeInfo(f.type) != .optional`.

---

## Example Synthesis (`kw-docexample`, `src/example/*.zig`)

- **Exports** (`src/example/root.zig`): `Value`, `synthesize`, `serialize`, `exampleFor`, `scalarExample`.
- **`Value`** (`value.zig`): tagged union `null | bool | int(i64) | float(f64) | string | array([]const Value) | object([]const Value.Field)`.
- **`synthesize(schema, components, allocator)`** (`synthesize.zig`): resolves `$ref` against `components.schemas`, picks first `enum_values`/`one_of` variant, synthesizes 1-element arrays, uses `minimum orelse 0` for numbers, and refines `.string` via format hints (`date-time`, `date`, `time`, `duration`, `uuid`, `email`, `uri`/`url`, `hostname`, `ipv4`, `ipv6`, `byte`). Cycle guard `max_depth = 16` returns `.null`.
- **`serialize(content_type, value, writer: *std.Io.Writer) !bool`** (`serialize.zig`): currently registers only `JsonSerializer` (`"application/json"`, `.indent_2`); returns `false` (writes nothing) for unregistered content types.
- **`exampleFor(schema, content_type, components, allocator) !?[]const u8`**: `synthesize` + `serialize`, returning `null` if unsupported.
- **`scalarExample(schema, components, allocator) ![]const u8`**: unquoted plain string for scalar values (`""` for non-scalars).

---

## Introspection UI Core (`kw-introspect`, `src/introspect/*.zig`)

- **Exports** (`src/introspect/root.zig`): `Mount`, `MountWith`, `security`, `Assemble`, `Entry`, `Build`, `collect`, `build`.
- **Kind-Agnostic Assembly** (`assemble.zig`):
  - Backend UI plugins expose `introspected_kind: []const u8`, `generate(Docs)` returning a struct whose field names are target driver kinds (`[]const type`), optional `generateFor(Docs, driver_info)`, and optional `icon: []const u8` (SVG).
  - `Assemble(Docs, backends)` merges `routes.coreRoutes` + per-unique-kind `generate(Docs)` + per-driver `generateFor(Docs, d)` into an `AccessFn` (`*const fn (@EnumLiteral()) []const type`; returns `&.{}` when `Docs.isDocgen == true` or for missing kinds).
  - `AssembleBackends(Docs, backends)` returns only backend-contributed routes (used by `MountWith`).
- **Opinionated Private Mount** (`private_mount.zig`):
  - `Mount(docs, backends)` is `MountWith(docs, backends, .{ .auth = null })`.
  - `MountWith(docs, backends, .{ .auth = ?[]const u8 })`:
    - Builds `.private` HTTP driver (`.config("driver.private").listen(true).jobs(1).routes(http.middleware.cors(http_routes)).error_handler(http.DefaultErrorHandler)`).
    - Structural auth split (no route-exemption lists): `open.http ++ wrapped`, where `wrapped = auth_oidc.WithAuth(inner.http ++ backend_assembly(.http), .{ .scheme = scheme })` when `opts.auth` is non-null.
    - `.register(base: core.DriverRegistry)` — no-op when `docs.isDocgen == true`.
    - `.deps` — DepHub extension (`.with(.private, introspection.deps, allocator)`, no-op during docgen) registering: `middleware.cors` (`http.middleware.Cors.Config`), `configKeyed(d.key, http.Config, "driver." ++ d.key)` for every `http` driver in `docs.drivers` except `.private`, and `driver.private` (`http.Config`).
- **Security Registries** (`security.zig`, registered as `.static(.private, ...)` via `*Ctx` carriers so `.find` methods are not scanned as DepHub factories):
  - `AuthSchemesCtx` (`schemes: AuthSchemes` -> `[]const RuntimeScheme { name, well_known }`) — inspected app's schemes for the Auth tab.
  - `LoginClientsCtx` (`clients: LoginClients` -> `[]const LoginClient { scheme, client_id }`) — optional public OIDC PKCE clients for Auth tab login buttons.
  - `UiAuthCtx` (`ui: UiAuth { scheme: RuntimeScheme, client_id: ?[]const u8 = null }`) — UI's own auth scheme + optional PKCE client (kept separate from the Auth tab).
- **Core Routes** (`routes.zig`, `auth.zig`, `login.zig`, all using `void` route context and `"core"` zmpl template prefix excluding `"image/svg+xml"` & `"text/javascript"`):
  - **Open (`openRoutes`)**:
    - Shell: `GET _introspect @introspectIndex`, `GET _introspect/{kind}/{key} @introspectDriver` (embeds `correlation_id`).
    - Auth tab OIDC PKCE (`auth.zig`): `GET _introspect/auth @introspectAuth`, `GET _introspect/auth/{scheme}/login` (raw 302, sets HttpOnly `kw_introspect_pkce` cookie), `GET _introspect/auth/{scheme}/callback @introspectAuthCallback` (stores token in `sessionStorage["kw:auth:token:<scheme>"]`).
    - UI login OIDC PKCE (`login.zig`, mounted only when `opts.auth != null`): `GET _introspect/login @introspectLogin`, `GET _introspect/login/card @introspectLoginCard`, `GET _introspect/login/start` (raw 302, `kw_introspect_ui_pkce` cookie), `GET _introspect/login/callback @introspectLoginCallback` (stores token in `sessionStorage["kw:introspect:token"]`).
    - Static assets: `GET _introspect/{kind}/{key}/{fp}/favicon.svg` (`immutable` + `ETag`, per-backend `icon` or `assets/default.svg`), `GET _introspect/assets/{name}` (pre-gzipped vendored JS bundles `htmx.min.js`, `idiomorph-ext.min.js`, `tailwind-browser.js`, `alpine.min.js` with `Content-Encoding: gzip`, `ETag`, and 304 on `If-None-Match`).
  - **Inner (`innerRoutes`, auth-wrapped when `opts.auth != null`)**:
    - `GET _introspect/{kind}/{key}/icon @driverIcon`, `GET _introspect/drivers @getDrivers` (`Json`), `POST _introspect/render/application/json @renderJson`, `GET _introspect/auth/schemes @introspectAuthSchemes`.
  - **Gotchas**:
    - `AuthSchemes`/`LoginClients`/`UiAuth` are fetched inside route bodies via `depctx.require(...) catch ...` so apps without auth still pass DI validation.
    - OIDC fetches use `TaggedAllocator` (persistent) and dupe results into `response.arena` to avoid overflowing the 4KiB `ScopedAllocator`; callback routes explicitly declare unused Keycloak query params (`session_state`, `iss`) and build plain `http://{host}/...` redirect URIs.

---

## File Map (`packages/docgen/`)

- `build.zig`, `build.zig.zon` — Exposes 5 modules, `kw-docgen` exe, `build_docgen` re-export, standalone schema/example test steps, path dependencies on the packages beside it
- `build_docgen.zig` — `Backend`, `Options`, `Result`, `wire(b, opts)`, `deriveEntrypoint`
- `src/{root,docgen,dummy}.zig` — `kw-docgen` CLI entry point (`root.zig`), manifest/backend orchestrator (`docgen.zig`), cycle-breaking `dummy` (`dummy.zig`)
- `src/schema/{root,schema,reflect,meta_compat}.zig` — `kw-docschema`
- `src/example/{root,value,synthesize,serialize,meta_compat}.zig` — `kw-docexample`
- `src/introspect/{root,assemble,auth,login,private_mount,routes,security}.zig` — `kw-introspect`
- `src/introspect/assets/default.svg`, `src/introspect/assets/vendor/{htmx.min.js,idiomorph-ext.min.js,tailwind-browser.js,alpine.min.js}.gz` — Embedded fallback icon and pre-gzipped frontend bundles
- `templates/*.zmpl` — Core UI shell, partials, login/auth flows, driver index & JSON viewers (`_head.zmpl`, `_viewJson.zmpl`, `introspectIndex.zmpl`, `introspectDriver.zmpl`, `introspectAuth.zmpl`, `introspectAuthSchemes.zmpl`, `introspectAuthCallback.zmpl`, `introspectLogin.zmpl`, `introspectLoginCard.zmpl`, `introspectLoginCallback.zmpl`, `getDrivers.zmpl`, `driverIcon.zmpl`, `httpExamples.zmpl`, `renderJson.zmpl`)

## Related Packages
- [docindex.md](./docindex.md) — Mines `///` doc comments for `kw-docgen` and `kw-docschema`
- [docgen-http.md](./docgen-http.md), [docgen-amqp.md](./docgen-amqp.md), [docgen-http-client.md](./docgen-http-client.md), [docgen-cron.md](./docgen-cron.md), [docgen-signal.md](./docgen-signal.md), [docgen-sqlite.md](./docgen-sqlite.md), [docgen-none.md](./docgen-none.md) — Leaf docgen/introspect backends
- [auth-oidc.md](./auth-oidc.md) — Bearer auth middleware (`WithAuth`) used by `introspect.MountWith`
- [kw-http-template.md](./kw-http-template.md) — `WithTemplates("core", ...)` wrapper for introspection templates
- [app-wiring.md](../guides/app-wiring.md) — Wiring `build_docgen.wire` in root `build.zig`
