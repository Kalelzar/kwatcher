# Protocols, Secret Config & OIDC Auth

Covers **Layer 1** (`packages/config`), **Layer 2** (`packages/protocol`), and **Layer 3** (`packages/auth-oidc`).

---

## 1. Protocols (`packages/protocol` — `@import("kw-protocol")`)

Provides reusable AMQP/Cron/Lifecycle sub-protocols that apps stitch into their drivers and DI container.

### Available Protocols (`protocol.Kind`)
1. **`.client_registration`** (`src/client-registration/`):
   - Registers the client with a central registry (`publish!:client-announce` on `amq.direct/client.announce`, receives `consume:client-ack` on `amq.direct/client.ack.{client.id}`).
   - Provides the dynamic `core.schema.ClientInfo` factory on `.all` (overrides `kwatcher.default.clientInfo`).
   - Route context field required: `client: protocol.client_registration.registry = .{ .assigned_id = null, .state = .unregistered }`.
   - Config subtree: `protocols.client_registration: protocol.client_registration.Config`.
2. **`.secret`** (`src/secret/v0/`):
   - End-to-end encrypted (`kw.sealed-box.v0`, Ed25519 identity keypair) secret fetching over AMQP (`publish!:secret-register`, `publish!:secret-get`, consumes sealed response on `amq.topic/secret.v0.{client.id}`).
   - **Requires `.client_registration`** (uses `{client.id}` in its consume binding).
   - Route context field required: `secrets: protocol.secret.registry = .{}` (call `defer ctx.secrets.deinit(secrets_allocator)` on shutdown!).
   - Config subtree: `protocols.secret: protocol.secret.Config`.
   - Consumer API on `*protocol.secret.registry`:
     - `get(io, id) ?[]u8` — read cached plaintext (registry-owned; dupe if holding across scheduling).
     - `getOrRequest(io, persistent_alloc, id, @ptrCast(heap_ev), sched, .{ .inj = inj }) !?[]u8` — returns cached plaintext immediately (caller keeps & destroys `heap_ev`), OR returns `null` (registry takes ownership of `heap_ev` and re-enqueues it when the secret arrives).
     - `ensureKeys(io, environ, alloc, key_path)` — lazy keypair load/create.
   - Scheduler shim injectable via DI: `protocol.secret.Scheduler` (e.g. `sched.publish(.{ .@"secret-get" = .{id} }, .{ .inj = inj })`).
3. **`.advisory`** (`src/advisory/v1/`):
   - Stateless publish-only AMQP protocol for issuing/revoking operator advisories (`advisory-create`, `advisory-revoke` on `amq.topic`).
   - Empty `ProtocolContext`.
   - Scheduler shim injectable via DI: `protocol.advisory.Scheduler`.
   - Request structs in `src/advisory/v1/route.zig`: `CreateRequest`, `RevokeRequest`.
   - Build-time contract helper: `protocol.advisory.contract.assertRenderRoute(Module, decl_name)` asserts an HTTP `POST` route accepts `schema.Advisory.Data.V1`.

### Wiring Pattern in `src/main.zig`
```zig
const protocols: []const protocol.Kind = &.{ .client_registration, .secret };
// 1. RouteContext carries the protocol registry fields:
const RouteContext = struct {
    client: protocol.client_registration.registry = .{ .assigned_id = null, .state = .unregistered },
    secrets: protocol.secret.registry = .{},
};
// 2. Splice into amqp, cron, and lifecycle:
//    amqp:      protocol.use(struct { pub const kind = .amqp; }, protocols, RouteContext)
//    cron:      protocol.use(struct { pub const kind = .cron; }, protocols, RouteContext)
//    lifecycle: protocol.use(struct { pub const kind = .internal; }, protocols, RouteContext)
// 3. Register DI (usually under .amqp; client_registration also registers .all ClientInfo):
//    .with(.amqp, protocol.deps(drivers.drivers, RouteContext, protocols), allocator)
```

---

## 2. Secret-Backed & Env Config (`packages/config` — `@import("kw-config")`)

### Secret-Backed Fields (`src/secret_field.zig`, `src/resolver.zig`)
Lets an app config declare fields whose JSON value is an `"@<identifier>"` reference, resolved asynchronously via the `.secret` protocol into a write-once atomic slot.

- **Schema declaration**: `api_token: kw_config.Secret([]const u8)` (no default if mandatory; JSON contains `"api_token": "@my/secret"`). `jsonStringify` emits `"@identifier"` so secrets never leak into dumps.
- **Resolver setup** (comptime):
  ```zig
  const SecretConfig = kw_config.Resolver(Config, .{
      .protocols = protocols,
      .projections = &.{"app"}, // exposes Resolved(AppConfig) as well as Resolved(Config)
      .schedulers = struct {
          pub fn Action() type { return Scheduler(.action); } // lazy to break comptime cycle
      },
  });
  ```
  - Note: Bootstrap-critical prefixes (`"driver.amqp"`, `"server"`, `"protocols"` by default) cannot contain `Secret(T)` fields (enforced at comptime).
- **Wiring**:
  - `cron`: `++ cron.From(SecretConfig.Timers)` (retry/backoff polling loop)
  - `action`: `++ action.From(SecretConfig.Actions)` (low-latency delivery callback; optional if `.schedulers = null`)
  - `lifecycle`: `++ core.lifecycle.From(SecretConfig.Lifecycle)` (kicks resolution on `START`)
  - `DI`: `.with(.all, SecretConfig.Deps, allocator)`
- **Consuming in handlers**: Inject `kw_config.Resolved(AppConfig)` (a generated plain struct where every `Secret(T)` becomes `?T` — `null` until resolved). Also available: `Secretize`, `snapshot`, `bindings`, `isSecret`, `containsSecret`.

### Environment Variable Expansion (`src/env.zig`)
- `try kw_config.env.expand(Config, allocator, environ, &config_slot)` walks any loaded config struct/slice/union/optional (skipping `Secret(T)`) and replaces `${NAME}` using `environ`. Returns `error.MissingEnvVar` if unset. Bare `$NAME` is untouched. Use `expandWith` for custom lookup hooks.

---

## 3. OIDC Bearer Auth (`packages/auth-oidc` — `@import("kw-auth-oidc")`)

An OIDC **resource server** for HTTP routes: validates `Authorization: Bearer <jwt>` against `.well-known` discovery + JWKS, verifies claims (`iss`, `aud`/`azp`, `exp`, `nbf`) & signatures, and injects `auth_oidc.Identity`.

### Key Exports (`src/root.zig`)
- **`WithAuth(routes, Opts)`** (`src/middleware.zig`): Comptime route transform.
  - `Opts`: `{ .scheme = "bearer", .scopes = &.{}, .roles = &.{} }`.
  - Attaches `http.security.SecurityRequirement` metadata (for OpenAPI / IntrospectUI) and enforces JWT + required Keycloak client roles (`resource_access.<audience>.roles` -> 403 if missing).
- **`Identity`** (`src/identity.zig`): Injectable per-request dependency (`identity: auth_oidc.Identity`). Fields: `.claims` (`sub`, `preferred_username`, `email`, ...), `.header`, `.additional_claims`, `.token`, `.roles`. Helper: `identity.hasRole("role:name")`.
- **`Settings`** (`src/settings.zig`): `{ .well_known: []const u8, .audience: []const u8 }`.
- **`extension(config_path)`** (`src/di.zig`): DI hub extension registering `Settings` resolver, `AuthStateCtx`, and scoped `AuthCtx` (`Identity`) under an HTTP driver key: `.with(.public, auth_oidc.extension("auth"), allocator)`.
- **Egress IdP Traffic (`auth_oidc.egress`, `auth_oidc.Timers`, `auth_oidc.Lifecycle`)** (`src/egress.zig`, `src/timers.zig`):
  - Discovery & JWKS fetches ride a dedicated `http-client` driver so they are recorded by `kwev` and correlation-stamped:
    1. Add `oidc: auth_oidc.egress.Context = .{}` to `RouteContext`, and set `ctx.oidc.well_known_path = auth_oidc.egress.pathOf(config.auth.well_known)` at startup.
    2. Register an `http-client` driver (e.g. `.oidc`) with `client.From(auth_oidc.egress.Routes, RouteContext)`.
    3. Register ONE shared `var oidc_store = auth_oidc.DiscoveryStoreCtx{};` (set `oidc_store.store.alloc`) as `.static(.all, &oidc_store)`.
    4. Register `.with(.oidc, auth_oidc.egress.deps(drivers.drivers), allocator)`.
    5. Stitch `cron.From(auth_oidc.Timers)` into cron and `core.lifecycle.From(auth_oidc.Lifecycle)` into lifecycle.
