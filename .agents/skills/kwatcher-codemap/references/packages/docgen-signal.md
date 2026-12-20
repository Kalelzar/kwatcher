# docgen-signal (`packages/docgen-signal`)

- **Modules**:
  - `@import("kw-docgen--signal")` (`src/root.zig`) — build-time docgen backend
  - `@import("kw-introspect--signal")` (`src/introspect/root.zig`) — runtime IntrospectUI plugin
- **Package**: `.zon` name `.kw_docgen_signal`, v0.2.0, `minimum_zig_version = "0.17.0"`
- **Layer**: 1 (Leaf Docgen & Drivers)
- **Build Options**: `.metrics` (`bool`, default `false`, forwarded to `kw_core`/`kw_http`/`kw_http_template`), `.all` (`bool`, default `false`), `.lib` (`bool`, default `.all` — installs static lib `kw-docgen--signal`)
- **Build Steps**: `check` (depends on static `lib` + `fmt`; `lib` depends on `run_tests`), `test` (tests `kw-docgen--signal` only, `use_llvm = true`), `fmt` (checks `src/`, `build.zig`, `build.zig.zon`; attached to `check` and install), `docs` (installs `lib` docs to `docs/`)
- **Per-Module Internal Dependencies** (sibling-or-vendored via `kwDependency`, gated on `../../.kw-workspace`):
  - `kw-docgen--signal`: **`kw-docindex` only** (keeps build-time docgen host free of `kw-core`/`kw-http`/`kw-http-template`)
  - `kw-introspect--signal`: `kw-core`, `kw-http`, `kw-http-template` (no `kw-signal` dependency; not compiled/tested standalone — consumers inject wired `kw-http-template` templates and comptime `Docs`)

Build-time signal docgen backend (no-op on disk; emits runtime manifest metadata) and runtime IntrospectUI plugin for viewing registered POSIX signal handlers grouped by signal and sending allowlisted signals to the running process on Linux.

---

## Build-Time Backend (`kw-docgen--signal`: `src/root.zig`, `src/runtime.zig`)

- **`docgen(comptime Driver: type, io, out_dir, allocator, doc_index, name, version) !void`**:
  - No-op for on-disk files (no signal document standard); discards all runtime args and logs `Skipping on-disk docgen for {s} driver: '{s}'.` (`@tagName(Driver.kind)`, `@tagName(Driver.key)`).
- **`emitRuntime(comptime Drivers: []const type, writer: *std.Io.Writer, allocator, doc_index, name, version_str) !void`**:
  - Filters `Drivers` inline by `std.mem.eql(u8, @tagName(Drv.kind), "signal")` and appends self-contained Zig (no imports) to the generated `manifest.zig`:
    ```zig
    pub const SignalHandler = struct { id: []const u8, summary: []const u8, description: []const u8 };
    pub const SignalGroup = struct { name: []const u8, signum: u32, handlers: []const SignalHandler };
    pub const SignalDocument = struct { key: []const u8, title: []const u8, version: []const u8, signals: []const SignalGroup };
    pub const signal_documents: []const SignalDocument = &.{ ... };
    ```
  - **Duck-typing contract**: Expects `Drv.kind`, `Drv.key`, `Drv.Routes`, and per route `R`: `R.signum` (enum tag supporting `@tagName` and `@backingInt`), `R.id`, and `R.meta.raw`.
  - **Grouping**: Deduplicates `R.signum` via `uniqueSignals(Drv.Routes)` in first-seen declaration order (unsorted; `FIXME` in source) and groups all routes with matching `R.signum` under one `SignalGroup` (reflecting fan-out delivery).
  - **Doc comment extraction**: Looks up `doc_index.declDoc(R.meta.raw)` (keyed by full Zig declaration name `"SIG @identifier"`, not parsed `R.id`). `summary = firstSentence(doc)` (stops at first `'\n'` or first `'.'` at EOL / followed by `' '`, right-trimmed of `' '`/`'\t'`); `description = if (doc.len > summary.len) doc else ""`. Both default to `""` when undocumented. All strings are escaped via `std.zig.stringEscape`.

---

## Runtime IntrospectUI Plugin (`kw-introspect--signal`: `src/introspect/`)

### Plugin Contract (`src/introspect/root.zig`)
- `pub const introspected_kind: []const u8 = "signal";`
- `pub const icon: []const u8 = @embedFile("assets/signal.svg");` (consumer `static/icons/signal/<key>.svg` overrides)
- `pub fn generate(comptime Docs: type) struct { http: []const type }`:
  - Returns `.{ .http = http_template.WithTemplates("signal", http.From(Routes(Docs), void), &.{}) }`.
  - Uses `void` HTTP route context (string captures only; stays out of consumer `*Context` DI graphs) and accepts generated `Docs` at comptime.
  - Consumers must register `packages/docgen-signal/templates` under the `"signal"` prefix in `kw-http-template`.

### HTTP Routes (`src/introspect/routes.zig`)

All 3 routes return HTML only (`http.data.Html(..., &.{200})`; `routes` and `send` have `FIXME`s to also return JSON). `routes` and `send` set `Cache-Control: no-cache`.

| Route & Template | Return | Behavior |
|---|---|---|
| `GET _introspect/signal/{key}/view @signalView` | `Html(SignalView(Docs), &.{200})` | Static `<section>` shell with `#signal-pane` that auto-loads `/_introspect/signal/{{$.key}}/routes` via `hx-trigger="load"`. |
| `GET _introspect/signal/{key}/routes @signalRoutes` | `Html(SignalList(Docs), &.{200})` | Uses `core.mem.ScopedAllocator`. Looks up `{key}` in `Docs.signal_documents` (empty `groups`/`blocked` if unknown). Preformats `signum` as decimal string (`GroupVM`) and partitions into sendable `groups` vs. uncatchable `blocked` (`"KILL"` / `"STOP"`). |
| `POST _introspect/signal/{key}/sig/{signame}/send @signalSend` | `Html(SignalSend(Docs), &.{200})` | Comptime-gated to Linux (`builtin.os.tag != .linux` returns error status). Validates `{key}` in `Docs.signal_documents`, uses `doc.signals` as an allowlist for `{signame}`, refuses `"KILL"`/`"STOP"`, converts `g.signum` to `std.posix.SIG` via `@fromBackingInt`, and calls `std.posix.kill(std.os.linux.getpid(), sig)`. Empty `status` triggers a pane reload; non-empty renders an inline error. |

### Templates (`templates/*.zmpl`)
- `signalView.zmpl` — Outer `<section>` + `#signal-pane` (`hx-get="/_introspect/signal/{{$.key}}/routes" hx-trigger="load" hx-swap="innerHTML"`).
- `signalRoutes.zmpl` — Renders `$.groups` (`SIG{{group.name}}`, `{{group.signum}}`, `Send` button posting to `/_introspect/signal/{{$.key}}/sig/{{group.name}}/send` targeting `#signal-pane`, plus each handler's `id`, `summary`, `description`) and `$.blocked` (muted styling, disabled `Send` button with tooltip, plus each handler's `id` and `summary` only — omits `description`).
- `signalSend.zmpl` — `@if ($.status == "")` emits an auto-loading `<div hx-get="/_introspect/signal/{{$.key}}/routes" hx-target="#signal-pane" hx-swap="innerHTML" hx-trigger="load"></div>`; `@else` renders `<div class="p-6 text-sm text-rose-300">{{$.status}}</div>`.

---

## Safety, Security & Gotchas

- **No built-in auth/CSRF on `POST .../send`**: None of the routes attach auth/RBAC middleware or CSRF tokens, yet `POST _introspect/signal/{key}/sig/{signame}/send` delivers live POSIX signals to the current process (`std.os.linux.getpid()`). Consumers **must** guard the introspect mount at the router/middleware layer.
- **Process-wide signal delivery**: `std.posix.kill(std.os.linux.getpid(), sig)` signals the entire process, not a specific driver instance. Although `doc.signals` acts as a manifest allowlist and `"KILL"`/`"STOP"` are explicitly refused, any allowlisted signal (such as `TERM`, `INT`, `HUP`, `USR1`) is delivered process-wide and relies on the signal driver having blocked/handled it across threads.
- **Linux-only signal sending**: `send` checks `comptime builtin.os.tag != .linux` and returns HTTP 200 with `"Signal sending is only supported on Linux."` on other OSes (the package itself builds and serves the view/list on all targets).
- **All error paths return HTTP 200 and replace `#signal-pane`**: Unknown `{key}`, unrouted `{signame}`, `KILL`/`STOP`, non-Linux target, and `kill()` failure all return HTTP `200` with a non-empty `status`. Because the `Send` button swaps `#signal-pane` (`innerHTML`), an error replaces the entire route list with a single red status `<div>` without a retry/back button.
- **Hardcoded `/_introspect/signal/...` prefix**: All 3 `.zmpl` templates hardcode root-relative `/_introspect/signal/{{$.key}}/...` URLs; mounting introspect routes under a custom prefix breaks htmx navigation and actions.
- **Unsorted signal groups**: `uniqueSignals` preserves first-seen route declaration order rather than sorting by signal name or number.
- **No `kw-signal` dependency**: Unlike `docgen-cron`, this package does not import its target driver; `emitRuntime` duck-types `Drv.Routes` and `routes.zig` calls `std.posix.kill` directly.

---

## File Map (`packages/docgen-signal/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-docgen--signal` and `kw-introspect--signal`, optional static lib (`-Dlib`), `check`/`test`/`fmt`/`docs` steps, sibling-or-vendored `kwDependency` resolution
- `src/root.zig` — `kw-docgen--signal` entrypoint: no-op `docgen(...)` + `emitRuntime` re-export
- `src/runtime.zig` — `emitRuntime` manifest projection (`SignalHandler`/`SignalGroup`/`SignalDocument`/`signal_documents`), `uniqueSignals`, `firstSentence` + 2 unit tests
- `src/meta_compat.zig` — Self-contained Zig 0.17 `@typeInfo` struct-of-arrays helper copy (used here only for `refAllDeclsRecursive` in `runtime.zig`, plus 1 unit test)
- `src/introspect/root.zig` — `kw-introspect--signal` plugin entrypoint (`introspected_kind`, `icon`, `generate`)
- `src/introspect/routes.zig` — 3 HTTP introspection routes (`signalView`, `signalRoutes`, `signalSend`), `HandlerVM`/`GroupVM` view models, `KILL`/`STOP` filtering, Linux `std.posix.kill` dispatch
- `src/introspect/assets/signal.svg` — Default embedded SVG icon for signal drivers
- `templates/{signalView,signalRoutes,signalSend}.zmpl` — `zmpl` HTML fragments (`"signal"` template prefix)

## Related Packages
- [signal.md](./signal.md) — Target Linux POSIX signal driver
- [docgen.md](./docgen.md) — Build-time docgen orchestrator (`emitRuntime`) & `kw-introspect` `Assemble`
- [docindex.md](./docindex.md) — Source `///` doc comment index (`declDoc`)
- [kw-http-template.md](./kw-http-template.md) — `WithTemplates("signal", ...)` compilation of `templates/*.zmpl`
- [http.md](./http.md) — `http.From`, `http.data.Html`
