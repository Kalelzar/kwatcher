# auth-oidc (`packages/auth-oidc`)

- **Module**: `@import("kw-auth-oidc")` (`.zon`: `.kw_auth_oidc`, v0.2.0, Zig >= 0.17.0)
- **Layer**: 3 (Core Consumers & Transport)
- **Build Options**: `.metrics` (`bool`, default `false`), `.lib` (`bool`, default `all`), `.all` (`bool`, default `false`)
- **Internal Dependencies**: `kw-core`, `kw-http`, `kw-http-client` (plus `klib`)

OIDC **resource server** for HTTP routes (no login/session flow): validates `Authorization: Bearer <jwt>` against cached `.well-known` discovery + JWKS, verifies RSA signatures and claims (`iat`, `exp`, `iss`, `aud`, `azp`), enforces client roles, and injects `auth_oidc.Identity`.

---

## Public Exports (`src/root.zig`)

- **Submodules**: `jwk`, `jwt`, `discovery`, `egress`, `Timers`
- **Middleware**: `WithAuth`, `Opts`, `stripBearer`, `setCookie`, `CookieError`, `resourceRoutes`, `validResource`
- **Types & DI**: `Settings`, `Identity`, `AuthState`, `AuthStateCtx`, `AuthCtx`, `DiscoveryStore`, `DiscoveryStoreCtx`, `Lifecycle`, `extension`, `ResolvedSettings`

---

## Route Auth Middleware (`src/middleware.zig`)

- **`WithAuth(routes, opts: Opts) []const type`**: Comptime HTTP route transform (no-op if `routes.len == 0`).
  - `Opts`: `{ .scheme: []const u8 = "bearer", .scopes: []const []const u8 = &.{}, .roles: []const []const u8 = &.{}, .cookie: ?[]const u8 = null }`.
  - Wraps each route via `R.wrapWith(...)`, attaching `http.security.SecurityRequirement{ .scheme = opts.scheme, .kind = .http_bearer, .scopes = opts.scopes }` for OpenAPI / IntrospectUI.
  - **`scopes` is documentation-only** (never enforced at runtime). **`roles` is enforced with AND semantics** against `resource_access.<audience>.roles`.
  - **`cookie`** names a cookie that may carry the token when there is no `Authorization` header (`<img>`, `<audio>`). GET routes only, a compile error otherwise. A header that is there always wins, also a malformed one.
  - Appends `*Settings`, `*AuthState`, `*AuthCtx`, `*DiscoveryStore` to each route's `Dependencies` (also requires `std.Io`, and best-effort `egress.Scheduler` for refresh kicks).
- **Runtime verification flow (strictly network-free)**:
  1. Reads `authorization` header, or without one the cookie `opts.cookie`; neither -> `WWW-Authenticate: Bearer` + `error.Unauthorized`.
  2. `stripBearer(header)` (case-insensitive `"Bearer "`, trims leading spaces); non-match -> `WWW-Authenticate: Bearer error="invalid_request"` + `error.Unauthorized`.
  3. Initializes a per-request `std.heap.ArenaAllocator` on `auth_ctx.arena` from `state.alloc` (`error.NotInitialized` if unset) because the pooled request allocator is only a 4KiB bump block.
  4. Reads `store.latestKeys(io)`: if `null`, calls debounced `kickKeysRefresh` (30s cooldown via `store.shouldKickRefresh`, enqueues `.oidcJwks` if `egress.Scheduler` is bound) and returns `WWW-Authenticate: Bearer` + `error.Unauthorized`.
  5. Calls `jwt.parse(arena, token, &keyset)`: `error.OutOfMemory` propagates; `error.InvalidKid` triggers `kickKeysRefresh` + `invalid_token`; other errors return `WWW-Authenticate: Bearer error="invalid_token"` + `error.Unauthorized`.
  6. Reads `store.wellKnown(io)` (`null` -> `Bearer` + `error.Unauthorized`) and runs `jwt.validate` (failure -> `invalid_token` + `error.Unauthorized`).
  7. Extracts `roles` via `identity.resourceRoles(arena, parsed.additional_claims, settings.audience)`. Any missing role in `opts.roles` -> `WWW-Authenticate: Bearer error="insufficient_scope"` + `error.Forbidden`.
  8. Populates `auth_ctx.identity` and invokes the inner handler.
- **`setCookie(res, identity, io, name, path) CookieError!void`**: Hands the verified token back as an `HttpOnly; Secure; SameSite=Strict` cookie that ends with the token. `error.TokenTooBig` above 4096 bytes with the name, which a browser would drop silently. Call it from a route wrapped *without* `cookie`.

- **`resourceRoutes(path, Context, opts) []const type`** (`src/resource.zig`): The open route `GET /.well-known/oauth-protected-resource<path> @oauthResource` (RFC 9728), which tells clients such as MCP ones the provider and the scopes to ask for (`opts.scopes`, default `openid`). 404 without `Settings.resource`; `well_known` must end in `/.well-known/openid-configuration`. `validResource(address)` is for checking a config.

---

## Identity, Settings & DI (`src/identity.zig`, `src/settings.zig`, `src/di.zig`, `src/state.zig`)

- **`Identity`**: Injectable as `Identity`, `*Identity`, or `*const Identity`.
  - Fields:
    - `claims: jwt.Claims` (`scope`, `exp: u64`, `iat: u64`, `auth_time`, `iss`, `jti`, `aud: jwt.Audience`, `sub`, `typ`, `azp`, `sid`, `acr`, `@"allowed-origins"`, `name`, `preferred_username`, `given_name`, `family_name`, `email`, `email_verified: bool`).
    - `header: jwt.JWTHeader` (`alg`, `kid`, `typ`).
    - `additional_claims: std.json.Value` (full raw JSON payload for unmodeled claims).
    - `token: []const u8` (compact JWT without `Bearer ` prefix).
    - `roles: []const []const u8` (Keycloak-convention `resource_access.<audience>.roles`).
  - Helper: `identity.hasRole("role:name") bool` (also `identity.resourceRoles(...)` in `src/identity.zig`).
  - **Lifetime**: All slices live in `AuthCtx.arena` and are freed by `AuthCtx.deconstruct` after the response is written; never retain past the request.
- **`Settings`**: `{ well_known: []const u8, audience: []const u8, authorized_parties: ?[]const []const u8 = null, resource: ?[]const u8 = null }`. With `resource`, the public address of the protected routes, every `WWW-Authenticate` also has `resource_metadata="..."`.
- **`extension(config_path)`** (`src/di.zig`): Single-arg `.with(category, auth_oidc.extension("auth"), allocator)` DepHub extension registering under `category`:
  - Static `*ResolvedSettings(Config, config_path)` — comptime-checked `Resolver(Config).resolveType(config_path) == Settings`; lazily provides `*Settings` via `authSettings`.
  - Static `*AuthStateCtx` — sets `state.alloc = allocator.allocatorFor("oidc:" ++ config_path)` (panics on tag error).
  - Scoped `AuthCtx` — holds non-optional `identity: Identity` (registered) and optional `arena: ?ArenaAllocator` (unregistered, torn down in `deconstruct`).
  - Does **not** register `DiscoveryStoreCtx` or UI security registries (owned by the app / `docgen`).

---

## JWT, JWK & Discovery (`src/jwt.zig`, `src/jwk.zig`, `src/discovery.zig`)

- **Crypto / JWK (`jwk.zig`)**:
  - Backed by `std.crypto.Certificate.rsa` + `std.crypto.hash.sha2` (no external crypto deps).
  - `Alg`: **`RS256`, `RS384`, `RS512` only** (PKCS#1 v1.5). `KeyType` defines `EC`, `RSA`, `oct`, `OKP`, but non-RSA keys return `error.Unsupported`.
  - Supported RSA signature/modulus sizes: **2048-bit (256B), 3072-bit (384B), 4096-bit (512B)** only (`error.UnsupportedKeySize` otherwise; exponent <= 32-bit).
  - `RawJWK` requires `kid`, `alg` (`error.MissingAlg`), `n` (`error.NoModulus`), `e` (`error.NoExponent`). `KeySet.findKid(kid)` matches verbatim.
- **JWT Parsing (`jwt.parse(allocator, token, keys)`)**:
  - Expects 3 non-empty base64url (no-pad) segments; allocates via `parseFromSliceLeaky` (arena-oriented).
  - Requires `header.kid` (`error.KidRequired`), supported `header.alg` (`error.UnsupportedAlgorithm`), matching `kid` (`error.InvalidKid`), and `key.alg() == alg` (`error.AlgorithmMismatch`) before verifying `header.claims` signature.
  - `jwt.Audience` parses both JSON string and array-of-strings `aud` claims (`.entries`, `.contains(aud)`).
- **Claim Validation (`jwt.validate(&claims, opts: ValidateOptions)`)**:
  - `ValidateOptions`: `{ now: i64, issuer: []const u8, audience: []const u8, leeway: u64 = 5 }` (negative `now` clamped to `0`).
  - Checks: `iat <= now + leeway` (`TokenNotYetValid`), `exp + leeway >= now` (`TokenExpired`), `iss == issuer` (`IssuerMismatch`), `aud.contains(audience)` (`AudienceMismatch`), and if `azp != null`, `azp == audience` (`AuthorizedPartyMismatch`).
  - **Note**: Does **not** parse or check `nbf`.
- **Standalone Discovery (`discovery.zig`)**:
  - `WellKnown`: `{ issuer, jwks_uri, authorization_endpoint: ?[]const u8 = null, token_endpoint: ?[]const u8 = null }`.
  - `fetchWellKnown` / `fetchKeySet` perform one-shot `std.http.Client` GETs (`status != .ok` -> `error.BadRequest`) for non-driver contexts (e.g. docgen/introspect); never called by runtime middleware.

---

## Egress IdP Sync (`src/egress.zig`, `src/timers.zig`, `src/state.zig`)

Discovery and JWKS fetches ride an app-owned `http-client` driver so outbound IdP traffic is queued, `kwev`-recorded, correlation-stamped, and TLS-pinnable:

1. **RouteContext**: Embed `oidc: auth_oidc.egress.Context = .{}` (exact field name `oidc` required by the spread route template) and set `ctx.oidc.well_known_path = auth_oidc.egress.pathOf(config.auth.well_known)` at startup. Configure the `http-client` driver's `base_uri` to the IdP origin.
2. **Egress driver**: Mount `client.From(auth_oidc.egress.Routes, RouteContext)` on a driver (e.g. `.oidc`):
   - `GET /[...oidc.well_known_path] @oidcDiscovery` — calls `store.installWellKnown`; on cold start (`store.latestKeys(io) == null`), dynamically requires `egress.Scheduler` and chains `.oidcJwks`.
   - `GET / @oidcJwks` — `request(inj)` returns `null` (cancels silently) until `store.wellKnown(io)` is populated, then re-aims via `.{ .base_uri = wk.jwks_uri }`; `ok` calls `store.installKeys`.
3. **Shared store**: Create ONE `var oidc_store = auth_oidc.DiscoveryStoreCtx{};`, assign `oidc_store.store.alloc` to a persistent allocator (otherwise installs fail with `error.NotInitialized`), and register `.static(.all, &oidc_store)`.
   - Thread-safe via `std.Io.Mutex` (`lockUncancelable`). Byte-identical refreshes are no-ops; on real rotations, old `Parsed(WellKnown)` (`retired_well_known`) and `Parsed(KeySet)` (`keysets`) are retained until `deinit()` so concurrent requests keep valid slices.
4. **Scheduler shim**: Register `.with(.oidc, auth_oidc.egress.deps(drivers.drivers), allocator)` (passes the egress driver's category, binds `egress.Scheduler` via `client.BridgeShimCtx`, and registers the static shim at `.all`).
5. **Schedules**:
   - `cron.From(auth_oidc.Timers)` — `@"oidc_refresh 0 */30 * * * *"` (every 30 min) enqueues both `.oidcDiscovery` and `.oidcJwks`.
   - `core.lifecycle.From(auth_oidc.Lifecycle)` — `@"START @oidc-warm"` warms both at startup (cold-start `.oidcJwks` cancels silently and is chained by `@oidcDiscovery.ok`).

---

## Gotchas

- **Cold-start window**: Requests return `401 Unauthorized` until discovery + JWKS have landed; `WithAuth` only kicks `.oidcJwks` (30s debounce) and cannot trigger discovery. Always wire `auth_oidc.Lifecycle` alongside `auth_oidc.Timers`.
- **RSA-only & no `nbf`**: Only `RS256`/`RS384`/`RS512` (2048/3072/4096-bit) are verified, and `iat` (not `nbf`) enforces not-yet-valid.
- **Doc-comment drift in `src/root.zig`**: The top comment shows `auth.extension("auth", "bearer")`, but the real signature is single-arg `auth.extension("auth")`.

---

## File Map (`packages/auth-oidc/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-auth-oidc` module, `check`/`test`/`fmt`/`docs` steps, path dependencies on `kw_*`
- `src/root.zig` — Public module re-exports and comptime instantiation self-checks
- `src/middleware.zig` — `WithAuth`, `Opts`, `stripBearer`, `setCookie`, debounced JWKS refresh kick, role enforcement
- `src/identity.zig` — `Identity`, `hasRole`, `resourceRoles`
- `src/settings.zig` — `Settings`
- `src/resource.zig` — `resourceRoutes`, `validResource` (RFC 9728)
- `src/di.zig` — `extension(config_path)`, `ResolvedSettings`
- `src/state.zig` — `AuthState`, `AuthStateCtx`, `AuthCtx`, `DiscoveryStore`, `DiscoveryStoreCtx`
- `src/discovery.zig` — `WellKnown`, standalone `fetchWellKnown`/`fetchKeySet`
- `src/jwk.zig` — `KeyType`, `Alg`, `RawJWK`, `KeySet`, `JWK`, `VerifyError`, RSA PKCS#1 v1.5 verification
- `src/jwt.zig` — `JWTHeader`, `Audience`, `Claims`, `JWT`, `ParseError`, `ValidationError`, `ValidateOptions`, `parse`, `validate`
- `src/egress.zig` — `Context`, `pathOf`, `Routes`, `Scheduler`, `deps`
- `src/timers.zig` — `Timers` (`oidc_refresh 0 */30 * * * *`), `Lifecycle` (`START @oidc-warm`)
- `src/test_vectors.zig` — Pinned OpenSSL RSA-2048 PKCS#1 v1.5 JWKS/JWT test vectors

## Related Packages
- [mcp.md](./mcp.md) — Its clients sign in by way of `resourceRoutes`
- [http.md](./http.md) — Target routes and `http.security.SecurityRequirement`
- [http-client.md](./http-client.md) — Egress driver, `ClientSchedulerShim`, `BridgeShimCtx`
- [cron.md](./cron.md) — Runs `auth_oidc.Timers`
- [docgen.md](./docgen.md) — Uses `kw-auth-oidc` for IntrospectUI protection and auth scheme templates
