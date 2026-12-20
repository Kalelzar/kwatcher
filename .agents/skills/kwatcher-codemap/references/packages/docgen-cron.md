# docgen-cron (`packages/docgen-cron`)

- **Modules**:
  - `@import("kw-docgen--cron")` (`src/root.zig`) — build-time docgen backend
  - `@import("kw-introspect--cron")` (`src/introspect/root.zig`) — runtime IntrospectUI plugin
- **Package**: `.zon` name `.kw_docgen_cron`, v0.2.0, `minimum_zig_version = "0.17.0"`
- **Layer**: 1 (Leaf Docgen & Drivers)
- **Build Options**: `.metrics` (`bool`, default `false`, forwarded to `kw_core`/`kw_http`/`kw_http_template`/`kw_cron`), `.all` (`bool`, default `false`), `.lib` (`bool`, default `.all` — installs static lib `kw-docgen--cron`)
- **Build Steps**: `check` (depends on static `lib` + `fmt`; `lib` depends on `run_tests`), `test` (tests `kw-docgen--cron` only, `use_llvm = true`), `fmt` (checks `src/`, `build.zig`, `build.zig.zon`; attached to `check` and install), `docs` (installs `lib` docs to `docs/`)
- **Per-Module Internal Dependencies** (sibling-or-vendored via `kwDependency`, gated on `../../.kw-workspace`):
  - `kw-docgen--cron`: **`kw-docindex` only** (keeps build-time docgen host free of `kw-core`/`kw-http`/`kw-cron`/`zmpl`)
  - `kw-introspect--cron`: `kw-core`, `kw-http`, `kw-http-template`, `kw-cron` (not compiled/tested standalone; consumers inject wired `kw-http-template` templates and comptime `Docs`)

Build-time cron docgen backend (no-op on disk; emits runtime manifest metadata) and runtime IntrospectUI plugin for inspecting static cron schedules, monitoring live dynamic timers, and triggering/cancelling/restoring jobs via `cron.SchedulerShim`.

---

## Build-Time Backend (`kw-docgen--cron`: `src/root.zig`, `src/runtime.zig`)

- **`docgen(comptime Driver: type, io, out_dir, allocator, doc_index, name, version) !void`**:
  - No-op for on-disk files (no cron document standard); logs `Skipping on-disk docgen for {s} driver: '{s}'.` (`@tagName(Driver.kind)`, `@tagName(Driver.key)`).
- **`emitRuntime(comptime Drivers: []const type, writer: *std.Io.Writer, allocator, doc_index, name, version_str) !void`**:
  - Filters `Drivers` inline by `std.mem.eql(u8, @tagName(Drv.kind), "cron")` and appends self-contained Zig (no imports) to the generated `manifest.zig`:
    ```zig
    pub const CronSchedule = struct { seconds: u60, minutes: u60, hours: u24, days_of_month: u31, months: u12, days_of_week: u8 };
    pub const CronJob = struct { name: []const u8, expression: []const u8, summary: []const u8, description: []const u8, schedule: CronSchedule };
    pub const CronDocument = struct { key: []const u8, title: []const u8, version: []const u8, jobs: []const CronJob };
    pub const cron_documents: []const CronDocument = &.{ ... };
    ```
  - **Duck-typing contract**: Expects `Drv.kind`, `Drv.key`, `Drv.Routes`, and per route `R`: `R.id` (-> `name`), `R.meta.expression`, `R.meta.raw`, and `R.schedule` (`seconds`, `minutes`, `hours`, `daysOfMonth` -> `days_of_month`, `months`, `daysOfWeek` -> `days_of_week`). Pre-evaluated schedule bitmasks allow runtime `cron.calcNext` calls without a runtime DSL parser.
  - **Doc comment extraction**: Looks up `doc_index.declDoc(R.meta.raw)` (keyed by full Zig declaration name, not parsed job ID). `summary = firstSentence(doc)` (stops at first `'\n'` or first `'.'` at EOL / followed by `' '`, right-trimmed of `' '`/`'\t'`); `description = if (doc.len > summary.len) doc else ""`. Both are `""` when undocumented. All strings are escaped with `std.zig.stringEscape`.

---

## Runtime IntrospectUI Plugin (`kw-introspect--cron`: `src/introspect/`)

### Plugin Contract (`src/introspect/root.zig`)
- `pub const introspected_kind: []const u8 = "cron";`
- `pub const icon: []const u8 = @embedFile("assets/cron.svg");` (consumer `static/icons/cron/<key>.svg` overrides)
- `pub fn generate(comptime Docs: type) struct { http: []const type }`:
  - Returns `.{ .http = http_template.WithTemplates("cron", http.From(Routes(Docs), void), &.{}) }`.
  - Passes `void` as the HTTP route context (string captures only; stays out of consumer `*Context` DI graphs) and accepts generated `Docs` as a comptime parameter (avoids a build cycle with `kw-gen--docs`).
  - Consumers must register `packages/docgen-cron/templates` under the `"cron"` prefix in `kw-http-template`.

### HTTP Routes (`src/introspect/routes.zig`)

All routes except `view` set `Cache-Control: no-cache`. Next-fire timestamps format as `YYYY-MM-DD HH:MM:SS UTC` (`formatUtc`, negative timestamps clamped to `0`) with relative `{d}s` (`@max(0, next - now)`). Poll buffer constant: `poll_buffer_s = 2`.

| Route & Template | Return | Behavior & `cron.SchedulerShim` Interaction |
|---|---|---|
| `GET _introspect/cron/{key}/view @cronView` | `Html(Chrome, &.{200})` | Alpine.js (`x-data="{ tab: 'routes' }"`) `Routes`/`Timers` tab bar + `#cron-pane` auto-loading `.../routes` via `hx-trigger="load"`. |
| `GET _introspect/cron/{key}/routes @cronRoutes` | `Html(CronView, &.{200})` | Reads static jobs from `Docs.cron_documents` for `{key}` (empty lists if unknown). Optionally fetches `cron.SchedulerShim` (`catch null`) and calls `shim.list(a) catch &.{}` solely to partition active (`ji.kind == "route" and ji.id == job.name`) vs. `cancelled` jobs (if `shim == null`, all manifest jobs render active). Computes next fire via `cron.calcNext` from manifest bitmasks; each active row embeds self-polling `_cronNextFire` (`delay = in_s + 2s`) + `Run`/`Cancel` buttons; cancelled rows show `Restore`. |
| `GET _introspect/cron/{key}/timers @cronTimers` | `Html(CronTimers, &.{200})` | Requires `cron.SchedulerShim` (if unwired, 200 with status message and `refresh_delay = "10"`). Calls `try shim.list(a)`, sorts ascending by `scheduled_for`, filters `ji.kind == "anonymous"`, projects `JobVM` (`kind = "dynamic"`, `expression = "+{d}s"` for `.delay` or `"(dynamic schedule)"` for `.schedule`, `summary = ji.on_invoke_action`). Self-refreshes whole pane with `delay = @min(@max(earliest - now, 0) + 2, 10)` (`10` when empty). |
| `GET _introspect/cron/{key}/job/{name}/next @cronJobNext` | `Html(CronNext, &.{200, 404})` | Per-job next-fire fragment. Looks up manifest `(key, name)` first; if absent, queries optional `try shim.query(.{ .anonymous = name }, a)`. Returns 404 `ProblemDetails` (`type = error.NotFound`, `instance = correlation_id` from `depctx.require(core.event.Properties)`) when neither matches. |
| `POST _introspect/cron/{key}/job/{kind}/{name}/run @cronJobRun` | `Html(CronAction, &.{200})` | Fire-and-keep extra run via optional `shim.trigger(id, depctx) catch null` (`depctx` links the triggered job into the HTTP request's correlation trace; schedule untouched). `kind == "static"` maps to `.{ .route = name }` + reloads `"routes"`; any other `kind` maps to `.{ .anonymous = name }` + reloads `"timers"`. |
| `POST _introspect/cron/{key}/job/{kind}/{name}/cancel @cronJobCancel` | `Html(CronAction, &.{200})` | Calls `_ = shim.cancel(id)` on optional shim (`kind == "static"` -> `.route`, else `.anonymous`). Reloads `"routes"` or `"timers"`. |
| `POST _introspect/cron/{key}/job/{name}/resurrect @cronJobResurrect` | `Html(CronAction, &.{200})` | Calls `shim.resurrect(name) catch {}` on optional shim (swallows `UnknownRoute` / stale-button errors). Reloads `"routes"`. |

### Templates (`templates/*.zmpl`)
- `cronView.zmpl` — Tab bar (`Routes`/`Timers`) + `#cron-pane` shell
- `cronRoutes.zmpl` — Active static jobs (`@partial cronNextFire`, `Run`/`Cancel`) + cancelled static jobs (`Restore`)
- `cronTimers.zmpl` — Whole-pane auto-refreshing dynamic timers list (`Run`/`Cancel`) or status message
- `cronJobNext.zmpl` — `@if ($.tag == "ok")` -> `@partial cronNextFire(...)`, else inline `"Job not found."`
- `cronJobRun.zmpl`, `cronJobCancel.zmpl`, `cronJobResurrect.zmpl` — Identical 1-line htmx triggers (`hx-get="/_introspect/cron/{{$.key}}/{{$.pane}}" hx-target="#cron-pane" hx-swap="innerHTML" hx-trigger="load"`)
- `_cronNextFire.zmpl` — `@args key, name, at, in, delay` self-scheduling fragment (`hx-trigger="load delay:{{delay}}s" hx-swap="outerHTML"`)

---

## Security, Error Handling & Gotchas

- **No built-in auth/CSRF on control endpoints**: None of the 7 routes—including mutating `POST .../run`, `.../cancel`, and `.../resurrect`—attach auth/RBAC middleware or CSRF tokens. Consumers must guard the introspect mount at the router/middleware layer.
- **Single `cron.SchedulerShim` ignores `{key}`**: All shim lookups call `depctx.require(cron.SchedulerShim)` without keying by `captures.key`. In multi-cron-driver apps, static manifest views isolate by `{key}`, but live status/timers/actions all hit whichever single `SchedulerShim` is registered in DI.
- **Asymmetric error & missing-shim behavior**:
  - `cronRoutes` swallows `shim.list` errors (`catch &.{}`): if a shim *is* wired and `list` fails, `live` is empty so **all static jobs render as cancelled** (whereas if `shim == null`, all render as active).
  - `cronTimers` propagates `try shim.list(a)` errors (HTTP 500) when wired, but returns a 200 status notice when unwired.
  - `run` / `cancel` / `resurrect` silently return 200 (pane reload) even when the shim is missing, the job is gone, or `trigger`/`resurrect` errors.
  - `cronJobNext` propagates `try shim.query(...)` errors and requires `core.event.Properties` in `depctx` on 404 (to format `ProblemDetails.instance`).
- **`cronJobNext` ignores static cancellation**: Manifest lookup runs before shim lookup and does not check whether the static job was cancelled; a static job also shadows any dynamic job sharing the same name.
- **Hardcoded URL prefix**: All `.zmpl` templates hardcode root-relative `/_introspect/cron/...` paths; mounting introspect routes under a custom prefix breaks htmx links/actions.

---

## File Map (`packages/docgen-cron/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-docgen--cron` and `kw-introspect--cron`, optional static lib (`-Dlib`), `check`/`test`/`fmt`/`docs` steps, sibling-or-vendored `kwDependency` resolution
- `src/root.zig` — `kw-docgen--cron` entrypoint: no-op `docgen(...)` + `emitRuntime` re-export
- `src/runtime.zig` — `emitRuntime` manifest projection (`CronSchedule`/`CronJob`/`CronDocument`/`cron_documents`), `firstSentence` + 2 unit tests
- `src/meta_compat.zig` — Self-contained Zig 0.17 `@typeInfo` struct-of-arrays helper copy (used here only for `refAllDeclsRecursive` in `runtime.zig`)
- `src/introspect/root.zig` — `kw-introspect--cron` plugin entrypoint (`introspected_kind`, `icon`, `generate`)
- `src/introspect/routes.zig` — 7 HTTP introspection routes, `JobVM` snapshots, `cron.calcNext` UTC formatting, `SchedulerShim` actions
- `src/introspect/assets/cron.svg` — Default embedded SVG icon for cron drivers
- `templates/{cronView,cronRoutes,cronTimers,cronJobNext,cronJobRun,cronJobCancel,cronJobResurrect,_cronNextFire}.zmpl` — `zmpl` HTML fragments (`"cron"` template prefix)

## Related Packages
- [cron.md](./cron.md) — Target cron driver (`VMSchedule`, `calcNext`, `SchedulerShim`, `JobInfo`, `ShimId`)
- [docgen.md](./docgen.md) — Build-time docgen orchestrator (`emitRuntime`) & `kw-introspect` `Assemble`
- [docindex.md](./docindex.md) — Source `///` doc comment index (`declDoc`)
- [kw-http-template.md](./kw-http-template.md) — `WithTemplates("cron", ...)` compilation of `templates/*.zmpl`
- [http.md](./http.md) — `http.From`, `http.data.Html`, `http.data.ProblemDetails`
