# http-core (`packages/http-core`)

- **Module**: `@import("kw-http-core")` (`.zon`: `.kw_http_core`, v0.2.0, `minimum_zig_version`: `0.17.0`)
- **Layer**: 5 (Dependency-Free Foundations)
- **Build Options**: `.all` (`bool`, default `false`), `.lib` (`bool`, default `all`) — no `.metrics` option
- **Internal Dependencies**: None

Shared HTTP kernel consumed by both `http` (ingress) and `http-client` (egress) without creating a dependency between them. Currently provides only the comptime HTTP route-string lexer, parser, and AST (`grammar`); contains no canonical route renderer/serializer.

---

## Route Grammar (`src/root.zig` -> `grammar`, `src/grammar.zig`)

`src/root.zig` re-exports a single namespace: `pub const grammar = @import("grammar.zig");`, containing `Lexer` and `Parser`.

```text
[provide ...] VERB[!] /path/{capture}/{*wildcard}/[param]/[...spread]/pre-{id}-suf [@identifier]
```

### `grammar.Lexer`
- **`Lexer.lex(comptime buffer: []const u8) []const Token`** (`@setEvalBranchQuota(10000)`) and **`Lexer.debug(tokens, buffer)`** (`@compileLog` dump). `Token` (`{ kind, lexeme, start, end }`) and `Kind` are private to `Lexer`.
- **Keywords** (case-insensitive): `get`, `post`, `put`, `patch`, `delete`, `options`, `head`, `trace`, `connect`, `provide`. Matched only when `cursor + len < buffer.len` and immediately followed by `' '`, `'\r'`, `'\t'`, or `'!'`; otherwise rolled back and lexed as `.identifier` (so `/path`, `/profile`, `/health`, `/get/x`, etc. lex as identifiers).
- **Identifiers**: Start with `[a-zA-Z0-9_\-$]`, continue with `[a-zA-Z0-9_\-$.]` (embedded/trailing `.` stays inside one `.identifier` token for dotted paths like `a.var0.len` or filenames like `index.html`). A leading `.` is rejected unless it starts `...` (`.spread`) or comes right behind a `/` (`/.well-known`).
- **Punctuation**: `/` (`.route_separator`), `{` / `}` (`.lbrace`/`.rbrace`), `[` / `]` (`.lbracket`/`.rbracket`), `*` (`.wildcard`), `...` (`.spread`), `@` (`.atsign`), `!` (`.norecord`), plus a trailing `.eof`.
- **Whitespace**: Skips `' '`, `'\t'`, `'\r'` only (`'\n'` is an unexpected-character `@compileError`).

### `grammar.Parser`
- **`Parser.parse(comptime buffer: []const u8) Node`** — Lexes and parses at comptime (`@setEvalBranchQuota(tokens.len * 20)`), always returning a `.route` `Node`.
- **`Parser.HttpVerb`**: `enum { get, head, post, put, delete, connect, options, trace, patch }`.
- **`Parser.Mods`**: `packed struct(u8) { provider: bool = false, norecord: bool = false, _: u6 = 0 }`:
  - `provider`: set by one or more leading `provide` tokens (case-insensitive, OR'd idempotently).
  - `norecord`: set by `!` after the verb (grammar-level only: `kw-http-client` stores it in route metadata for KWRC; ingress `kw-http` rejects it).
- **`Parser.Node`**: `union(enum)`:
  - `.route`: `struct { modifiers: Mods, verb: HttpVerb, path: *const Node, identifier: ?[]const u8 = null }`
  - `.root`: `void` — bare root path (`GET /`, `GET / @home`, or empty path after verb)
  - `.static_path_segment`: `struct { segm: []const u8, next: ?*const Node = null }`
  - `.path_capture`: `struct { pattern: []const u8, wildcard: bool = false, next: ?*const Node = null }` (`{id}`, `{*rest}`)
  - `.path_parameter`: `struct { pattern: []const u8, spread: bool = false, next: ?*const Node = null }` (`[id]`, `[...parts]`)
  - `.composite_segment`: `struct { left: *const Node, right: *const Node }` — right-nested tree for adjacent pieces within one path segment (e.g. `/player-{id}-active` -> `composite("player-", composite({id}, "-active"))`; `left` always has `.next = null`, and any subsequent `/` segment hangs off the rightmost leaf's `.next`).

### Compile Errors & Gotchas
- **Wildcard `{*...}` must be terminal**: Following `{*wild}` with `/` or adjacent pieces (anything other than `@identifier` or EOF) fails with `@compileError("TODO")`. By contrast, `[...spread]` has **no** grammar-level terminal check and may appear before `/` or inside a `composite_segment`.
- **Keyword-named path segment before whitespace/`!`**: Because `Lexer` checks keywords globally in `.begin` state, a segment matching a verb or `provide` followed by space/`!` (e.g. `GET /get @tag`) lexes as a keyword token instead of `.identifier` and fails parsing (`GET /get` at EOF or `GET /get/x` works).
- **Trailing single `'p'`/`'P'` bug**: `Lexer.lex` increments `cursor` and calls `peek` unconditionally on `'p'`/`'P'`, so a route ending in a bare `p`/`P` (e.g. `GET /p`) hits `@compileError("http: Buffer overflow during http route compilation.")`.
- **Permissive whitespace & leading `/`**: Since whitespace is discarded by the lexer, `GET ! /api` parses as `norecord = true` and `GET /a b` parses as `composite_segment("a", "b")`. `parsePathSegment` also consumes `/` optionally, so `GET api` parses identically to `GET /api`, while `GET //api` fails (`Bad kind: route_separator`).
- **Error-message quirks**: Several invalid states emit `@compileError("TODO")` / `"Invalid identifier. TODO"`, and `Parser.consume` still has a copy-pasted `"cron: Wrong token type..."` prefix.

---

## File Map (`packages/http-core/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-http-core` module, optional static lib (`-Dlib`/`-Dall`), and `test`/`fmt`/`docs` steps (no `check` step; `use_llvm = true`)
- `src/root.zig` — Re-exports `grammar` and runs `std.testing.refAllDecls(@This())`
- `src/grammar.zig` — Comptime HTTP route-string `Lexer`, `Parser`, `HttpVerb`, `Mods`, `Node` AST, and unit tests
- `src/meta_compat.zig` — Verbatim copy of Zig 0.17 `@typeInfo` struct-of-arrays compat helpers; currently **not imported or re-exported** by `root.zig` or `grammar.zig`

## Related Packages
- [http.md](./http.md) — Ingress HTTP driver (`RouteGen` consumes `grammar.Parser.Node`, rejects `norecord`)
- [http-client.md](./http-client.md) — Egress HTTP client driver (route flattener consumes `grammar.Parser.Node`, stores `norecord`)
