# asyncapi (`packages/asyncapi`)

- **Module**: `@import("kw-asyncapi")` (`.zon`: `.kw_asyncapi`, v0.2.0, `minimum_zig_version = "0.17.0"`)
- **Layer**: 2 (Generators, Protocols & Domain Drivers)
- **Build Options**: `.metrics` (`bool`, default `false`; forwarded to `kw_docgen`), `.lib` (`bool`, default `.all`), `.all` (`bool`, default `false`)
- **Internal Dependencies**: `kw-docgen` (sibling `../docgen` or vendored `vendor/docgen`; imports only `kw-docschema`, no `kw-core` dependency)

Version-neutral AsyncAPI document model, typed protocol bindings, version parser, and AsyncAPI 3.0.0 JSON serializer used by event-driven docgen backends (currently `kw-docgen--amqp`).

---

## Root Exports (`src/root.zig`)

- **Submodules**: `model`, `bindings`, `version` (`src/asyncapi.zig`, `src/emit/v3_0_0.zig`, and `src/meta_compat.zig` are private).
- **Types**: `Document`, `Info`, `Channel`, `Operation`, `Message`, `Components`, `Action`, `Bindings`, `AsyncApiVersion`.
  - Note: `model.Schema` (`docschema.Schema`), `version.ParseError`, and AMQP binding structs (`bindings.Amqp`, `bindings.Exchange`, `bindings.ExchangeType`, `bindings.Queue`, `bindings.ChannelIs`) are accessed through their submodules rather than the root namespace.
- **Functions**: `parseVersion` (`version.parse`), `serialize` (`asyncapi.serialize`).

---

## Neutral Document Model (`src/model.zig`)

All slices, strings, and maps are owned by the caller's allocator (typically an arena); nodes have no `deinit`.

- **`Document`**: `{ asyncapi_version: AsyncApiVersion, info: Info, channels: []const Channel, operations: []const Operation, components: Components }`
- **`Info`**: `{ title: []const u8, version: []const u8 }`
- **`Channel`**: `{ id: []const u8, address: ?[]const u8, description: ?[]const u8 = null, messages: []const []const u8 = &.{}, bindings: Bindings = .{} }`
  - `address` has no default; `null` represents a dynamic/unknown address and serializes as JSON `null`.
  - `messages` lists message names keyed into `Components.messages`.
- **`Action`**: `enum { send, receive }` (`send` = app publishes, `receive` = app consumes).
- **`Operation`**: `{ id: []const u8, action: Action, channel_id: []const u8, summary: []const u8, description: ?[]const u8 = null, messages: []const []const u8 = &.{}, bindings: Bindings = .{} }`
- **`Message`**: `{ name: []const u8, content_type: []const u8 = "application/json", payload: Schema, bindings: Bindings = .{} }`
- **`Components`**:
  - `messages: std.array_hash_map.String(Message) = .empty` -> referenced as `#/components/messages/<name>`.
  - `schemas: docschema.Components = .{}` -> referenced as `#/components/schemas/<name>`. Backends point `kw-docschema` `reflect.Ctx.components` directly at `&doc.components.schemas`.
- **Scope note**: `servers`, `tags`, `externalDocs`, `headers`, `correlationId`, and `reply` are not modeled.

---

## Protocol Bindings (`src/bindings.zig`)

- **`Bindings`**: `{ amqp: ?Amqp = null }` with `isEmpty(self) bool` (`self.amqp == null`). Attached to `Channel`, `Operation`, and `Message`.
- **AMQP 0-9-1 (`Amqp`, emitted with `bindingVersion: "0.3.0"`)**:
  - `Amqp`: `{ is: ?ChannelIs = null, exchange: ?Exchange = null, queue: ?Queue = null }`
  - `ChannelIs`: `enum { routingKey, queue }`
  - `ExchangeType`: `enum { topic, direct, fanout, default, headers }`
  - `Exchange`: `{ name: []const u8, type: ExchangeType = .direct, durable: bool = true, auto_delete: bool = false, vhost: []const u8 = "/" }`
  - `Queue`: `{ name: []const u8, durable: bool = true, exclusive: bool = false, auto_delete: bool = false, vhost: []const u8 = "/" }`
  - Only the channel-scoped AMQP subset is modeled today; operation-/message-scoped AMQP fields and other protocols (MQTT/Kafka) are not yet defined.

---

## Versioning & AsyncAPI 3.0.0 Emission (`src/version.zig`, `src/asyncapi.zig`, `src/emit/v3_0_0.zig`)

- **`AsyncApiVersion`**: `enum { v3_0_0 }` with `toString() []const u8` (`"3.0.0"`).
- **`ParseError`**: `error{UnsupportedAsyncApiVersion}`.
- **`parseVersion(text: []const u8) ParseError!AsyncApiVersion`**: Matches `text` against every enum tag's `toString()`; fails loudly on unsupported versions (e.g. `"2.6.0"`).
- **`serialize(doc: Document, writer: *std.Io.Writer) !void`**: Dispatches on `doc.asyncapi_version` to `emit/v3_0_0.serialize`.
- **3.0.0 emitter behavior**:
  - Formats indented JSON (`std.json.Stringify`, `.whitespace = .indent_2`).
  - Always emits `asyncapi`, `info`, `channels`, `operations`; omits `components` entirely when both `messages` and `schemas` are empty (and omits whichever sub-map is empty).
  - Emits channel `messages` as `{ "<name>": { "$ref": "#/components/messages/<name>" } }`, operation `channel` as `{ "$ref": "#/channels/<channel_id>" }`, and operation `messages` as an array of `{ "$ref": "#/channels/<channel_id>/messages/<name>" }`.
  - Projects `auto_delete` -> `"autoDelete"` and `content_type` -> `"contentType"`, and always appends `"bindingVersion": "0.3.0"` inside non-null `bindings.amqp`.
  - Emits `kw-docschema.Schema` in JSON Schema 2020-12 dialect: nullable scalars/objects/arrays/enums use `"type": ["<base>", "null"]`; nullable `.ref` wraps in `anyOf: [{ "$ref": ... }, { "type": "null" }]` (non-nullable `.ref` allows sibling `"description"`); nullable `.one_of` appends `{ "type": "null" }`; object `prop.description` overrides `prop.schema.description`.
- **Gotchas**:
  - **`$ref` length limit**: `beginRef` formats `$ref` strings into a fixed `[1024]u8` stack buffer and returns `error.NoSpaceLeft` if exceeded.
  - **No RFC 6901 JSON Pointer escaping**: `op.channel_id` and message names are interpolated verbatim into `$ref` (e.g. `amq.direct/client.announce` becomes `#/channels/amq.direct/client.announce`).
  - **Null `.ref` fallback**: A `.ref` schema with `schema.ref == null` silently emits `"$ref": ""`.

---

## File Map (`packages/asyncapi/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-asyncapi` module and optional static lib (`-Dlib=true`), `check`/`test`/`fmt` steps (no `docs` step), sibling-or-vendored `kw_docgen` resolution
- `src/root.zig` — Public module entrypoint and top-level re-exports
- `src/asyncapi.zig` — Private version-switching `serialize(doc, writer)` dispatcher
- `src/model.zig` — Version-neutral AsyncAPI AST (`Document`, `Info`, `Channel`, `Operation`, `Message`, `Components`, `Action`, `Schema`)
- `src/bindings.zig` — Typed protocol bindings (`Bindings`, AMQP 0-9-1 `Amqp`, `ChannelIs`, `Exchange`, `ExchangeType`, `Queue`)
- `src/version.zig` — `AsyncApiVersion`, `ParseError`, `parse` + unit tests
- `src/emit/v3_0_0.zig` — AsyncAPI 3.0.0 & JSON Schema 2020-12 serializer + round-trip JSON test
- `src/meta_compat.zig` — Self-contained Zig 0.17 `@typeInfo` struct-of-arrays adapter (`fields`, `enumFields`, `params`, `declNames`, `repeat`, `refAllDeclsRecursive`)

## Related Packages
- [docgen-amqp.md](./docgen-amqp.md) — Extracts AMQP driver metadata into `kw-asyncapi` documents
- [docgen.md](./docgen.md) — Provides `kw-docschema` (`Schema`, `Components`) JSON Schema kernel
