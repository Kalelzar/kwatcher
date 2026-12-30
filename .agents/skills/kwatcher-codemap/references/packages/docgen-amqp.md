# docgen-amqp (`packages/docgen-amqp`)

- **Module**: `@import("kw-docgen--amqp")` (`.zon`: `.kw_docgen_amqp`, v0.2.0, `minimum_zig_version = "0.17.0"`)
- **Layer**: 1 (Leaf Docgen & Drivers)
- **Build Options**: `.asyncapi_version` (`[]const u8`, default `"3.0.0"`, exposed via `build_config`), `.metrics` (`bool`, default `false`, forwarded to `kw_docgen`/`kw_asyncapi`), `.lib` (`bool`, default `.all`), `.all` (`bool`, default `false`)
- **Build Steps**: `check` (depends on static `lib` + `fmt`; `lib` depends on `run_tests`), `test` (`use_llvm = true`), `fmt` (attached to `check` and install); no `docs` step
- **Internal Dependencies**: `kw-docindex`, `kw-docschema` (from `kw_docgen`), `kw-asyncapi` (no `kw-core` or `kw-amqp` dependency)

Build-time AsyncAPI docgen backend for AMQP drivers. Mines comptime route metadata into a `kw-asyncapi` document enriched with `kw-docschema` JSON Schemas and `kw-docindex` doc comments.

---

## Entrypoint & Output (`src/root.zig`)

- **Only public export**:
  ```zig
  pub fn docgen(
      comptime Driver: type,
      io: std.Io,
      out_dir: std.Io.Dir,
      allocator: std.mem.Allocator,
      doc_index: *const docindex.DocIndex,
      name: []const u8,
      version: []const u8,
  ) !void
  ```
  - `extract` (`src/extract.zig`) is private and not re-exported.
  - **Runtime IntrospectUI**: None (does not export `emitRuntime` or a `kw-introspect--*` module).
- **Execution flow**:
  1. Validates `build_config.asyncapi_version` via `asyncapi.parseVersion(...)`; on error logs `"docgen-amqp: unsupported asyncapi_version '{s}'. Only 3.0.0 is implemented."` and returns `error.UnsupportedAsyncApiVersion`.
  2. Builds `asyncapi.model.Document` in a local `ArenaAllocator` (`info = .{ .title = name, .version = version }`).
  3. Writes indented AsyncAPI JSON + trailing `'\n'` (4096-byte buffered writer) to **`asyncapi-<name>-<driver_key>-<version>.json`** (`@tagName(Driver.key)`).

---

## Route Extraction & AsyncAPI Mapping (`src/extract.zig`)

`buildDocument(Driver, info, ver, doc_index, arena)` (takes nullable `doc_index: ?*const docindex.DocIndex`) duck-types `Driver` without importing `kw-amqp`: it requires `Driver.Routes` where each route `R` exposes `R.meta` with `raw`, `event`, `exchange`, `routing_key`, `PayloadIn: ?type`, and `PayloadOut: ?type` (matching `amqp.Meta`).

- **Channels & AMQP Bindings**:
  - **Channel ID (`channelId`)**:
    - `exchange.len == 0` (e.g. `unrouted:`) -> `replaceSlash(meta.event)`
    - `routing_key.len == 0` -> `replaceSlash(meta.exchange)`
    - otherwise -> `replaceSlash(meta.exchange ++ "/" ++ meta.routing_key)`
    - `replaceSlash` turns every `'/'` into `'.'` at comptime for JSON-Pointer-safe `#/channels/<id>` refs.
  - Routes with the same `channelId` merge into one `model.Channel`, deduplicating message names (only the first route for that ID sets `address` and `exchange`).
  - **`address`**: `meta.routing_key` (preserving `{param}` placeholders verbatim), or `null` when empty.
  - **`bindings`**: When `meta.exchange.len > 0`, emits `.amqp = .{ .is = .routingKey, .exchange = .{ .name = exchange } }` (inheriting `kw-asyncapi` defaults: `type = .direct`, `durable = true`, `autoDelete = false`, `vhost = "/"`, `bindingVersion = "0.3.0"`). When `exchange` is empty, `bindings` is empty.
- **Operations (`addRoute`, `operationId`)**:
  - Driven strictly by payload presence (not route method enum):
    - `meta.PayloadOut != null` -> emits `.send` operation.
    - `meta.PayloadIn != null` -> emits `.receive` operation.
    - For `reply` routes (both set), `.send` is appended **before** `.receive`, and both attach to the same channel.
  - **Operation ID**:
    - `action == .send` and `meta.PayloadIn != null` -> `<event>.reply`
    - `action == .receive` and `meta.exchange.len == 0` -> `<event>.unrouted`
    - `action == .receive` and `meta.routing_key.len == 0` (`rejected:`) -> `<event>.rejected`
    - otherwise -> `<event>`
- **Messages & Schema Reflection (`addMessage`)**:
  - Reflects `Payload` via `kw-docschema.reflect.schemaFor(Payload, &ctx)`, writing named struct schemas into `components.schemas`.
  - **Message name**: `basename(payload.ref)` (after last `'/'`, e.g. `"Announce"`) for `$ref` schemas, falling back to `meta.event` for inline/anonymous/scalar payloads.
  - **Content type**: `"application/zpack"` if `@typeInfo(Payload) == .@"struct" and @hasDecl(Payload, "pack")`, else `"application/json"` (mirrors `kw-amqp`'s egress codec default).
  - Deduplicated in `components.messages` by message name (first registration wins).
- **Doc Comment Enrichment (`doc`, `firstSentence`)**:
  - Looks up `doc_index.declDoc(meta.raw)` (full Zig declaration name, e.g. `"publish:client-announce amq.direct/client.announce"`).
  - `summary`: first sentence (up to first `'\n'` or first `'.'` at end-of-line / followed by `' '`, right-trimmed of spaces/tabs).
  - `description`: full doc comment text when `d.len > summary.len`, else `null`.
  - Fallback when undocumented or `doc_index == null`: `summary = meta.event`, `description = null`.

### Gotchas & Limitations
- **`meta.queue` is ignored**: Even though `amqp.Meta` carries `queue: ?[]const u8`, no AMQP queue binding is emitted; all routed channels emit `is = .routingKey` with default `direct` exchange metadata.
- **Reply channel semantics**: `reply` routes place both `<event>` (`.receive`) and `<event>.reply` (`.send`) on the incoming channel rather than modeling AsyncAPI 3.0 `reply` / `reply_to` addresses.
- **No operation ID collision check**: `operations` is an `ArrayList`; two routes with the same `event` and non-empty exchanges (e.g. `publish:foo` and `consume:foo`) emit duplicate operation IDs.
- **Inline payload name collisions**: Two non-`$ref` (anonymous/scalar) payloads sharing `meta.event` (e.g. a `reply` route with anonymous `PayloadIn` and `PayloadOut`) collide on message name `meta.event`, and the first registration silently wins.
- **Content type ignores overrides**: Only probes `@hasDecl(Payload, "pack")`; ignores `pub const ContentType` and runtime `ConfigurableMessageOptions.encoding`.
- **Pointer escaping**: `replaceSlash` only replaces `'/'` with `'.'`; `'~'` is not RFC 6901-escaped.

---

## File Map (`packages/docgen-amqp/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-docgen--amqp` module, `build_config` (`asyncapi_version`), optional static lib (`-Dlib`), `check`/`test`/`fmt` steps, path dependencies on `kw_docindex`/`kw_docgen`/`kw_asyncapi`
- `src/root.zig` — Public `docgen(...)` backend entrypoint, version validation, arena lifecycle, and file writer
- `src/extract.zig` — Comptime AMQP `Driver.Routes`/`R.meta` -> `kw-asyncapi` model extractor + 5 synthetic-driver unit tests
- `src/meta_compat.zig` — Self-contained Zig 0.17 `@typeInfo` struct-of-arrays helper copy (used here only for `refAllDeclsRecursive`)

## Related Packages
- [amqp.md](./amqp.md) — Target AMQP driver (`RouteBase.meta` / `amqp.Meta` producer)
- [asyncapi.md](./asyncapi.md) — AsyncAPI document model, AMQP bindings & 3.0.0 serializer
- [docgen.md](./docgen.md) — Build-time orchestrator (`docgen` backend contract) & `kw-docschema` reflection
- [docindex.md](./docindex.md) — Source `///` doc comment index (`declDoc`)
