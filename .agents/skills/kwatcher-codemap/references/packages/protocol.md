# protocol (`packages/protocol`)

- **Module**: `@import("kw-protocol")` (`.zon`: `.kw_protocol`, v0.2.0, Zig >= 0.17.0)
- **Layer**: 2 (Generators, Protocols & Domain Drivers)
- **Build Options**: `.metrics` (`bool`, default `false`), `.test-client` (`bool`, default `false`; passed on to `kw-amqp` and `kw-cron` only when set; fails the build when a resolved kw-amqp or kw-cron doesn't declare it; the vendored pins do), `.lib` (`bool`, default `all`), `.all` (`bool`, default `false`)
- **Build Steps**: `check` (builds static lib, runs `fmt` and Zettel schema checks), `test`, `fmt`, `docs`, plus Zettel lock steps `ztl-lock` and `ztl-verify` (over `schema/all.dfl` and kw-core's schemas). Needs `dfl`
- **Internal Dependencies**: `kw-core`, `kw-amqp`, `kw-cron` (sibling-or-vendored via `kwDependency` gated on `../../.kw-workspace`), plus `klib`. `package.dfl` has `kw-core` and `zettel` as `:lazy` dependencies: `../core`, `../zettel` when they have a `package.dfl`, else `vendor/core`, `vendor/core/vendor/zettel`
- **Generated Zettel Schema Modules** (imported internally and re-exported as `<proto>.schema`):
  - `kwatcher:protocol:client-registration` -> `kw-cr-schema` (`protocol.client_registration.schema`)
  - `kwatcher:protocol:secret` -> `kw-secret-schema` (`protocol.secret.schema`)
  - `kwatcher:protocol:advisory` -> `kw-advisory-schema` (`protocol.advisory.schema`)
  - Compiled with `--import kw-core-schema` so foreign types share `kw-core`'s schema module. `schema/all.ztl` (`kwatcher:protocol`) is a lock-only umbrella for `zettel.lock`.

Reusable AMQP / Cron / Lifecycle sub-protocols that applications splice into their drivers and DI container.

---

## Public Entrypoint (`src/protocol.zig`)

- **Sub-protocol re-exports**: `client_registration`, `secret`, `advisory`
- **`Kind`**: `enum { client_registration, secret, advisory }`
- **`use(comptime target: anytype, comptime protocols: []const Kind, comptime Context: type) []const type`**:
  - For each protocol in `protocols`, if `protocol.supports(target.kind)`, concatenates `protocol.forKind(Context, target.kind)`.
- **`deps(comptime drv: Drivers, comptime Context: type, comptime protocols: []const Kind) type`**:
  - Returns a DI registrar (`apply(dephub, category, allocator, Config)` / `Return(category, Config, DH)`) that chains `protocol.deps.default(drv, Context)` across `protocols` (must be non-empty).
  - **`category` requirement**: Pass the AMQP driver key (e.g. `.amqp`) to `.with(.amqp, protocol.deps(...), allocator)` — every protocol bridges its `Scheduler` shim onto `drv.Schedulers()[@backingInt(category)]`.

### Wiring Pattern in `src/main.zig`

```zig
const protocols: []const protocol.Kind = &.{ .client_registration, .secret, .advisory };

const RouteContext = struct {
    client: protocol.client_registration.registry = .{ .assigned_id = null, .state = .unregistered },
    secrets: protocol.secret.registry = .{},
};

// Config must expose subtrees for each enabled protocol under `protocols`:
//   protocols.client_registration: protocol.client_registration.Config = .{},
//   protocols.secret: protocol.secret.Config = .{},
//   protocols.advisory: protocol.advisory.Config = .{},

// Splice routes into drivers:
//   amqp:      protocol.use(struct { pub const kind = .amqp; }, protocols, RouteContext)
//   cron:      protocol.use(struct { pub const kind = .cron; }, protocols, RouteContext)
//   lifecycle: protocol.use(struct { pub const kind = .internal; }, protocols, RouteContext)

// Register DI (category = AMQP driver key):
//   .with(.amqp, protocol.deps(drivers.drivers, RouteContext, protocols), allocator)
```

---

## 1. `.client_registration` (`src/client-registration/`)

- **Supported kinds**: `.amqp`, `.cron`, `.internal`
- **Exports**: `schema`, `route`, `timers`, `lifecycle`, `registry`, `deps`, `Config`, `ProtocolContext`, `Scheduler`, `SupportedKinds`, `supports`, `forKind`
- **Required `RouteContext` field**: `client: protocol.client_registration.registry = .{ .assigned_id = null, .state = .unregistered }`
- **Required `Config` subtree**: `protocols.client_registration: protocol.client_registration.Config`
  - `announce_message_expiration: u64 = 5 * 1000`
  - **Gotcha**: `route.zig` computes `.expiration = std.time.ms_per_min * config.announce_message_expiration` (default `60_000 * 5_000 = 300_000_000` ms) on both `client-announce` and `client-reannounce`.

### Routes, Timers & Lifecycle

- **AMQP (`route.zig`)**:
  - `publish!:client-announce amq.direct/client.announce` — sets `reg.state = .announcing`, interns `reply_to = "client.ack.{client_info.id}"` (key `"client_ack_id"`), publishes `schema.Client.Announce.V1`.
  - `consume:client-ack amq.direct/client.ack.{client.id}` — receives `schema.Client.Ack.V1`, replaces the assigned ID through `ClientRegistry.assignId` and sets `reg.state = .registered`.
  - `reply:client-reannounce amq.topic/client.requests.reannounce` — handles `schema.Client.Reannounce.Request.V1`, sets `reg.state = .announcing`, replies with `schema.Client.Announce.V1` (`reply_to = "client.ack.{client_info.id}"`).
  - `publish!:client-heartbeat amq.direct/client.heartbeat` — if `reg.state != .registered`, publishes `client-announce` and returns `null`; else publishes `schema.Client.Heartbeat.V1` (15s TTL).
  - `consume:client-heartbeat-dead kw.grave/client.heartbeat` — consumes dead-lettered heartbeat and re-publishes `client-announce`.
  - `unrouted:client-heartbeat` — logs unroutable heartbeat.
- **Cron (`timers.zig`)**: `client_live */30 * * * * *` — publishes `client-heartbeat` every 30s.
- **Lifecycle (`lifecycle.zig`)**: `START @client-announce` — publishes `client-announce` immediately on startup.

### Registry & DI (`registry.zig`, `deps.zig`)

- The registration DI provider also exposes a `core.metric_identity.ClientIdSource`, which the server resolves when metrics are enabled. It copies the current assigned or temporary ID for each [server capture](./runtime.md#metrics-capture); ID replacement and metrics reads synchronize on the registry.

- **State machine**: `RegistrationState = enum(u8) { unregistered, announcing, registered }`.
- **`ClientRegistry` (`registry`)**:
  - `id(self, client: ClientInfo) []const u8` — returns `assigned_id` or `client.id`.
  - `placeholder(self, io, name) []const u8` — double-checked-locked (`std.atomic.Value(bool)` + `std.Io.Mutex`) lazy generator producing a stable 64-byte (`placeholder_capacity`) unique pre-ack id `"anon_{truncated_name}_{16 hex}"` padded with `'='`, so `reply_to` and `client.ack.{client.id}` agree without colliding across unregistered clients.
  - Note: `ClientRegistry` has no `deinit` (`assigned_id` lives in `persistent` allocator).
- **DI (`deps.zig`)**:
  - On `category` (`.amqp`): `*Config` (`protocols.client_registration`), `*ClientRegistry` (`client`).
  - On `.all`: `Scheduler` shim and `ClientInfoCtx(Context)` (`clientInfoFac` overrides default `core.schema.ClientInfo`, resolving `id = reg.assigned_id orelse reg.placeholder(io, base.name)`). `id` aliases registry-owned memory freed/replaced on re-ack.

---

## 2. `.secret` (`src/secret/v0/`, spec: `src/secret/SECRET.md`)

- **Supported kinds**: `.amqp`, `.cron`, `.internal`
- **Exports**: `schema`, `route`, `timers`, `lifecycle`, `registry`, `crypto`, `deps`, `Config`, `ProtocolContext`, `Scheduler`, `SupportedKinds`, `supports`, `forKind`
- **Requires `.client_registration`**: `ProtocolContext` requires both `client: client_registration.registry` and `secrets: secret.registry = .{}` because `consume:secret-response` binds `amq.topic/secret.v0.{client.id}`.
- **Required `Config` subtree**: `protocols.secret: protocol.secret.Config`
  - `register_message_expiration: u64 = 5 * 1000` (ms)
  - `request_message_expiration: u64 = 30 * 1000` (ms)
  - `key_path: ?[]const u8 = null` — 32-byte raw Ed25519 seed file (default `$XDG_CONFIG_HOME/kwatcher/secret.ed25519`, fallback `$HOME/.config/kwatcher/secret.ed25519`; returns `error.NoKeyLocation` if neither env var is set; created with mode `0o600` on POSIX / `.default_file` on Windows).

### Routes, Timers & Lifecycle

- **AMQP (`route.zig`)**:
  - `publish!:secret-register amq.topic/secret.registration` — calls `ensureKeys`, sets `reg.state = .announced`, broadcasts `schema.Secret.Register.V0` (fire-and-forget, idempotent upsert on `kid`).
  - `publish!:secret-get amq.topic/secret.request` — call context `struct { []const u8 }` (identifier travels by reference — pass literals or long-lived slices); calls `ensureKeys`, lazily publishes `secret-register` if `reg.state == .unannounced`, sets `reply_to = "secret.v0.{client.id}"` (intern key `"secret_response_route"`), publishes `schema.Secret.Get.V0`.
  - `consume:secret-response amq.topic/secret.v0.{client.id}` — validates `scheme == "kw.sealed-box.v0"` and `kid == &reg.kid_hex`, base64-decodes ephemeral key & ciphertext, verifies/opens sealed box with AAD (drops with warning on any validation/auth error; propagates `OutOfMemory`), stores via `reg.put(...)`, then drains waiters via `reg.dispatchPending(...)` strictly after `put`.
  - `consume:secret-reannounce amq.topic/secret.registration.request` — re-publishes `secret-register` on canonical route.
  - `unrouted:secret-register`, `unrouted:secret-get` — log warnings (no secret store bound).
  - Note: `schema/secret.ztl` also defines store-to-store presence-claim schemas (`secret.claim.query` v0, `secret.claim.response` v0) and trait `ref` (`@[^\s@]+`), implemented by store services rather than client routes.
- **Cron (`timers.zig`)**: `secret_announce 0 */5 * * * *` — re-broadcasts `secret-register` every 5 minutes.
- **Lifecycle (`lifecycle.zig`)**: `START @secret-register` — broadcasts `secret-register` at startup.

### Cryptography (`src/secret/v0/crypto.zig`)

- Scheme constant: `scheme_v0 = "kw.sealed-box.v0"` (libsodium-*style*, **not** libsodium-compatible).
- Identity: Ed25519 keypair -> birational map to X25519 (`X25519.publicKeyFromEd25519` / `X25519.KeyPair.fromEd25519`).
- `kid` = lowercase hex of `Blake2b-256(ed25519_pub)` (64 chars); wire `public_key` = standard padded base64 (44 chars).
- Sealed box (`seal` for stores, `open` for clients): fresh ephemeral X25519 keypair per seal; `shared = X25519(eph_sk, recipient_x)`; `key = Blake2b-256("kwatcher.secret.v0.key" || shared || eph_pk || recipient_x)`; `nonce = Blake2b-192(eph_pk || recipient_x)` (24 bytes); `XChaCha20-Poly1305` (ciphertext || 16-byte tag).
- AAD (`buildAad`): `"kwatcher.secret.v0" || 0x00 || kid_hex || 0x00 || secret_identifier`.
- Ephemeral shared secrets and derived keys are zeroized with `std.crypto.secureZero`.
- Exports: `scheme_v0`, `public_key_len`, `public_key_b64_len`, `kid_len`, `kid_hex_len`, `nonce_len`, `tag_len`, `Sealed`, `deriveKid`, `kidHex`, `encodeKey`, `decodeKey`, `buildAad`, `seal`, `open`.

### Registry (`src/secret/v0/registry.zig` — `SecretRegistry`) & DI (`deps.zig`)

- Thread safety: single `mutex: std.Io.Mutex` serializes all map accesses and lazy key loading (`ensureKeys` uses cancelable `lock`; map operations use `lockUncancelable`).
- **Methods**:
  - `ensureKeys(io, environ, allocator, key_path) !*const Ed25519.KeyPair` — lazy load/create persisted 32-byte seed (retries once on `.exclusive = true` race; rejects wrong-size/corrupt file with `error.InvalidKeyFile`), caches `keypair`, `kid_hex`, `public_key_b64`.
  - `put(io, allocator, identifier, plaintext: []u8) !void` — takes ownership of `plaintext`; duplicate delivery zeroizes and frees previous value (last wins).
  - `get(io, identifier) ?[]const u8` — returns registry-owned slice (`null` if absent). **Gotcha**: a concurrent re-delivery frees and zeroizes the old slice — copy if holding across scheduling boundaries.
  - `getOrRequest(io, allocator, identifier, ev: *anyopaque, scheduler: anytype, extra: RequestExtra) !?[]const u8` — cache hit returns slice (caller keeps & destroys `ev`); miss delegates to `request` and returns `null` (registry owns `ev`, which fires on arrival). `RequestExtra = struct { inj: ?*dep.DepCtx = null }`.
  - `request(io, allocator, identifier, ev: *anyopaque, scheduler: anytype, extra: RequestExtra) !void` — bypasses cache, registers `ev` before scheduling `secret-get` (lock released before publish; rolls back pending entry on publish error so caller keeps `ev`).
  - `dispatchPending(io, allocator, identifier, scheduler: InternalSchedulerShim) void` — `fetchRemove` under lock, enqueues each `*anyopaque` via `scheduler.enqueueIndirect` outside the lock.
  - `deinit(allocator) void` — zeroizes and frees cached secrets and pending bookkeeping; **in-flight pending `*anyopaque` events at shutdown intentionally leak** (call `defer ctx.secrets.deinit(allocator)` on shutdown).
- **DI (`deps.zig`)**: Registers BOTH `Static` (`*Config` from `protocols.secret`, `*SecretRegistry` from `secrets`) AND `Scheduler` shim on `.all` (usable from any driver).

---

## 3. `.advisory` (`src/advisory/v1/`)

- **Supported kinds**: `.amqp` only (`supports(.cron)` / `supports(.internal)` return `false`)
- **Exports**: `schema`, `route`, `contract`, `deps`, `Config`, `ProtocolContext`, `Scheduler`, `SupportedKinds`, `supports`, `forKind`
- **Context**: `ProtocolContext = struct {}` (stateless — adds no fields to `RouteContext`).
- **Required `Config` subtree**: `protocols.advisory: protocol.advisory.Config` (required even though `ProtocolContext` is empty!)
  - `create_message_expiration: ?u64 = null` (ms; `null` = no broker TTL)
  - `revoke_message_expiration: ?u64 = null` (ms; `null` = no broker TTL)

### Routes, Request Types & Contract

- **AMQP (`route.zig`)**:
  - `publish:advisory-create amq.topic/advisory.create` — **recorded** (`publish:`, not `publish!:`, because advisories are effectful). Takes `struct { CreateRequest }`, injects `ClientInfo` and `timestamp_ms` (`Clock.real.now(io).toMilliseconds()`), publishes `schema.Advisory.Create.V1`.
  - `publish:advisory-revoke amq.topic/advisory.revoke` — **recorded** (`publish:`). Takes `struct { RevokeRequest }`, injects `ClientInfo` and `timestamp_ms`, publishes `schema.Advisory.Revoke.V1`.
  - `unrouted:advisory-create`, `unrouted:advisory-revoke` — log warnings.
- **Request structs (`route.zig`)** (slices travel by reference through scheduler — pass literals or long-lived slices):
  - `CreateRequest`: `advisory_key`, `metadata`, `title`, `summary: ?[]const u8 = null`, `severity: schema.Severity` (note Zig keyword escape `.error_` serializes as `"error"`), `tags: @FieldType(schema.Advisory.Create.V1, "tags")`, `content: schema.Advisory.Content.V1`, `expiration: schema.Advisory.Expiration.Policy.V1`.
  - `RevokeRequest`: `advisory_key: []const u8`.
- **Render-route contract (`contract.zig`)**:
  - `protocol.advisory.contract.assertRenderRoute(Module, decl_name)` — comptime check that `Module` declares a route function whose name (after stripping leading `"provide "` prefixes) starts with `"POST "`, whose first parameter has a `body` field, and `@FieldType(Ctx, "body") == schema.Advisory.Data.V1`. Uses prefix matching so AMQP-only consumers do not depend on `kw-http-core`.
- **DI (`deps.zig`)**: Registers BOTH `Static` (`*Config` from `protocols.advisory`) AND `Scheduler` shim on `.all`.

---

## File Map (`packages/protocol/`)

- `build.zig`, `build.zig.zon` — `kw-protocol` module, `check`/`test`/`fmt`/`docs` + Zettel schema codegen (`kw-{cr,secret,advisory}-schema`) & lock steps
- `schema/{all,advisory,client-registration,secret}.ztl`, `zettel.lock` — Protocol Zettel wire schemas and ZPack lockfile
- `src/protocol.zig` — Public module entrypoint (`Kind`, `use`, `deps`, protocol re-exports, comptime decl/wiring checks)
- `src/client-registration/{client_registration,config,deps,lifecycle,registry,route,timers}.zig` — Client registration protocol
- `src/secret/SECRET.md`, `src/secret/v0/{secret,config,crypto,deps,lifecycle,registry,route,timers}.zig` — Secret v0 spec & client implementation
- `src/advisory/v1/{advisory,config,contract,deps,route}.zig` — Advisory v1 publish-only protocol & render-route contract

## Related Packages
- [config.md](./config.md) — `Secret(T)` config resolution built on top of `.secret`
- [amqp.md](./amqp.md), [cron.md](./cron.md) — Drivers that host protocol routes & timers
- [core.md](./core.md) — `Drivers`, `DepCtx`, `InternalSchedulerShim`, `InternFmtCache`, `lifecycle`, `ClientInfo`
- [zettel.md](./zettel.md) — Compiles `schema/*.ztl` and manages `zettel.lock`
