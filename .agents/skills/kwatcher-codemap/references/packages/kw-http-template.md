# kw-http-template (`packages/kw-http-template`)

- **Module**: `@import("kw-http-template")` (`.zon`: `.kw_http_template`, v0.2.0)
- **Build Helper** (`build.zig`): `pub const build_templates = @import("build_templates.zig");`
- **Layer**: 3 (Core Consumers & Transport)
- **Build Options**: `.metrics` (`bool`, default `false`), `.zmpl_templates_paths` (`?[]const []const u8`, format `prefix=...,path=...`)
- **Internal Dependencies**: `kw-core`, `kw-http` (plus `zmpl`)

Wraps `zmpl` for compile-time-verified HTTP HTML template rendering, `Accept`-header content negotiation, and Zig-to-`zmpl` value conversion across kwatcher HTTP routes and IntrospectUI tabs.

---

## Build Integration (`build_templates.zig`)

Exposes `TemplateSource`, `WireOptions`, `wire`, and `packageSource` (accessed from consumer `build.zig` via `@import("kw_http_template").build_templates`):

- **`TemplateSource`**: `struct { prefix: []const u8, path: []const []const u8 }` — namespaces `.zmpl` files under `prefix` so templates are looked up with `zmpl.findPrefixed(prefix, key)` without collisions across packages.
- **`WireOptions`**: `struct { metrics: bool = false, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, sources: []const TemplateSource }`.
- **`wire(b, opts) *std.Build.Module`**: Resolves `opts.sources` into `zmpl`'s `prefix=<prefix>,path=<abspath>` option strings and returns `b.dependency("kw_http_template", .{ .target, .optimize, .metrics, .zmpl_templates_paths }).module("kw-http-template")`.
  - Relative paths are resolved against `std.Io.Dir.cwd()` via `realPathFileAlloc` and registered with `b.dependOnDirectoryMetadata(b.path(joined))` so adding/removing a template directory invalidates the cached configure step.
  - Missing relative directories map to `_` (which `zmpl` skips with a warning); other resolution errors panic.
  - When `.zmpl_templates_paths` is omitted in standalone builds, `zmpl` falls back to its default `src/templates` scan.
- **`packageSource(dep, prefix, subpath) TemplateSource`**: Joins `subpath` segments onto `dep.builder.root` to yield an already-absolute `TemplateSource` (passed straight through by `wire`) for packages bundling their own `templates/` (e.g. `kw_docgen`, `kw_docgen_http`, `kw_docgen_cron`, `kw_docgen_signal`, `kw_docgen_sqlite`).
- **Consumer wiring**: Override `"kw-http-template"` on each `kw-introspect*` module with the module returned by `wire(...)` so all prefixes share one compiled `zmpl` manifest.

---

## Route Transform & Content Negotiation (`src/root.zig`)

Public module exports are `WithTemplates`, `TemplateHandler`, and `TemplateOnlyHandler` (note: `Template` and `value.toValue` are internal to the package and not re-exported by `src/root.zig`).

- **`WithTemplates(comptime prefix: []const u8, comptime routes: []const type, comptime exclude: []const []const u8) []const type`**:
  - Comptime HTTP route transform. For each route `R`:
    1. Enforces `R.requires(.response)` and reads `OG = R.query(.response)`.
    2. If `OG.ContentType` matches any entry in `exclude` (exact string match, e.g. raw file routes), `R` is passed through untouched.
    3. Looks up `zmpl.findPrefixed(prefix, R.id)` at comptime (`R.id` is the route's `@identifier`); triggers `@compileError` if no template exists.
    4. Extracts `Inner = @FieldType(OG, "value")` (requires `OG` to have a `value` field) and constructs `Tmpl = Template(prefix, Inner, R.id)`.
    5. **HTML-only (`OG.ContentType == "text/html"`, e.g. `http.data.Html`)**: wraps with `TemplateOnlyHandler(Tmpl, OG)` and sets `.response = Tmpl`. (Note: gzip wrapping is commented out in source and not active.)
    6. **All other content types (e.g. JSON)**: builds `M = http.data.Many(Inner, &.{ OG, Tmpl })`, wraps with `TemplateHandler(M, OG)`, and sets `.response = M`.
- **`TemplateOnlyHandler(Tmpl, OG)`**: Calls inner handler, extracts `actual.value`, destroys `actual` on `core.mem.ScopedAllocator`, allocates `Tmpl{ .value = actual.value }` on the same arena, and returns it.
- **`TemplateHandler(M, OG)` & `negotiate`**:
  - Preserves inner `CallContext` and `Dependencies` (relies on `core.mem.ScopedAllocator` already being available in `DepCtx`).
  - Parses `ctx.request.header("accept")` with a deliberately non-RFC `negotiate`: splits on `,`, strips `;...` parameters (ignoring `q`-weights), trims spaces/tabs, and returns the first media type matching `std.meta.stringToEnum(M.AllowedTypes, range)`.
  - **Gotcha (HTML default)**: Wildcards (`*/*`) are not matched and fall back to `"text/html"` (hardcoded so HTMX's default `*/*` receives HTML). A missing `Accept` header, `*/*`, or unknown media type therefore renders HTML rather than the route's original formatter; clients wanting JSON must explicitly send `application/json` ahead of `text/html`.

---

## Template Formatter (`src/template.zig`)

- **`Template(comptime prefix: []const u8, comptime T: type, comptime template_name: []const u8) type`**:
  - Resolves `zmpl.findPrefixed(prefix, template_name)` at comptime (`@compileError` if missing).
  - Exposes `value: T`, `pub const ContentType = "text/html"`, and `write(self, io, writer, res)`:
    - Sets `res.content_type = .HTML`.
    - Initializes `zmpl.Data.init(io, res.arena)` (`defer data.deinit()`), converts `self.value` via `value.toValue`, renders via `template.render(io, &data, null, null, &.{}, .{})`, and writes the output with `writer.writeAll`.

---

## Value Serialization (`src/value.zig`)

`toValue(value: anytype, alloc: std.mem.Allocator) !*zmpl.Data.Value` recursively converts arbitrary Zig response payloads into `zmpl`'s `Value` tree, handling types `zmpl.Data.zmplValue` rejects:

- **Strings (`[]u8`, `[]const u8`, `*[N]u8`, `*const [N]u8`)**: Wrapped directly as `.string` (no copy).
- **Byte arrays by value (`[N]u8`)**: Duped into `alloc` and wrapped as `.string`.
- **Other arrays (`[N]T`) & non-`u8` slices (`[]T`)**: Converted element-wise into a `zmpl` array.
- **Single-item pointers (`*T`, non-`[N]u8`)**: Dereferenced and converted recursively. Multi-item (`[*]T`) and C (`[*c]T`) pointers produce `@compileError`.
- **Structs**: Iterates `core.meta.fieldsOf(s)`, skips fields with `f.type == type`, and inserts each field into a `zmpl` object.
- **Tagged unions** (e.g. `ApiResult`): Converts the active payload (`inner`) and sets `tag = @tagName(tag)` (as a string, since `zmpl` lacks an enum value type):
  - If `inner` is an `.object` (including `void` arms), merges `"tag"` directly into `inner` so template field access stays flat (`{.field}` alongside `{.tag}`). **Gotcha**: a payload struct field literally named `tag` will be overwritten.
  - Otherwise wraps as `{ "tag": @tagName(tag), "value": inner }`.
- **Optionals**: Unwraps and recurses, or produces `zmpl.Data._null(alloc)`.
- **Error unions**: Unwraps payload or propagates the error.
- **Error sets** (e.g. `ProblemDetails.type: anyerror`): Converted to string via `@errorName(value)`.
- **`void`**: Produces an empty `zmpl` object (`zmpl.Data.createObject(alloc)`), so `void` union arms flatten cleanly to `{ "tag": "<arm>" }`.
- **Other scalars/enums/datetime**: Delegated directly to `zmpl.Data.zmplValue(value, alloc)`.

---

## File Map (`packages/kw-http-template/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-http-template` module and `pub const build_templates`, `test`/`fmt`/`check` steps, sibling-or-vendored `kw_core`/`kw_http` resolution, and `zmpl` dependency
- `build_templates.zig` — `TemplateSource`, `WireOptions`, `wire(b, opts)`, `packageSource(dep, prefix, subpath)`, and `resolvePaths`
- `src/root.zig` — Public API: `WithTemplates`, `TemplateHandler`, `TemplateOnlyHandler`, and `Accept`-header `negotiate`
- `src/template.zig` — Internal `Template(prefix, T, template_name)` response formatter
- `src/value.zig` — Internal `toValue` Zig-to-`zmpl.Data.Value` recursive converter

## Related Packages
- [http.md](./http.md) — `http.data.Html`, `http.data.Many`, route `@identifier` tags
- [docgen.md](./docgen.md) — IntrospectUI shell & bundled `.zmpl` templates
- [app-wiring.md](../guides/app-wiring.md) — Wiring `build_templates` in root `build.zig`
