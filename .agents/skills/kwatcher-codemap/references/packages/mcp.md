# mcp (`packages/mcp`)

- **Module**: `@import("kw-mcp")` (`.zon`: `.kw_mcp`, v0.1.0)
- **Layer**: 2 (Drivers & Protocols)
- **Build Options**: `.metrics` (`bool`, default `false`), `.lib` (`bool`, default `all`), `.all` (`bool`, default `false`)
- **Internal Dependencies**: `kw-core`, `kw-http`, `kw-jsonrpc` (from `stream`), plus `klib`

Tools for AI agents (Model Context Protocol, Streamable HTTP) as two HTTP routes. Not a driver: the application puts the routes on an HTTP driver, usually one of its own.

---

## API (`src/mcp.zig`)

- **`tool(name, description, hints: Hints, f) type`**: `f`'s first parameter must be `Args(T)`, a compile error otherwise; the others are injected. Returns `Result` or `!Result`.
- **`Args(T)`**: `.value: T`. `T`'s fields are `bool`, integers, floats, `[]const u8`, enums or optionals of these, and each needs a line in `T.docs`, a compile error otherwise. Fields without a default are required.
- **`Hints`**: `{ .read_only = true, .idempotent = true }`, sent as the tool's annotations.
- **`Result`**: `.ok(text)`, or `.fail(text)` for a failure that the model reads (`isError`). An error from `f` is logged as a warning and becomes `It failed: <name>.`
- **`Info`**: `{ name, version, instructions }`.
- **`routes(path, info, tools, Context) []const type`**: `POST path @mcp` and `GET path @mcpStream` (always 405). `tools` is a tuple of `tool(...)`. What they have injected is added to the POST route's `Dependencies`.

## Behavior

- Answers `initialize` (2025-11-25, 2025-06-18, 2025-03-26; any other version gets the newest), `ping`, `tools/list`, `tools/call`. Anything else is -32601, which is what makes clients of the 2026 protocol fall back to `initialize`.
- No sessions, no SSE. Notifications are answered 202 without a body.
- A request with an `Origin` header is refused with 403: only browsers send one.
- Wrong arguments (`src/args.zig`) are a failed `Result` that says what is right; `f` isn't called.
- **Gotcha:** tools run with a child `DepCtx` whose `core.mem.ScopedAllocator` is the response's arena, not the event's 4-8 KiB block.
- **Gotcha:** no auth of its own. Wrap `routes` in `auth_oidc.WithAuth` and add `auth_oidc.resourceRoutes(path, ...)`, or clients can't find the sign-in.

---

## File Map (`packages/mcp/`)

- `build.zig`, `build.zig.zon` — Module, options, tests
- `src/mcp.zig` — Tools, protocol methods, routes
- `src/args.zig` — JSON Schema of an argument struct, and reading one from JSON

## Related Packages
- [auth-oidc.md](./auth-oidc.md) — Token checks and sign-in metadata
- [http.md](./http.md) — The routes' driver
- [stream.md](./stream.md) — Home of `kw-jsonrpc`
