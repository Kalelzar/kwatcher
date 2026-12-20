# docgen-none (`packages/docgen-none`)

- **Module**: `@import("kw-docgen--none")` (`.zon`: `.kw_docgen_none`, v0.2.0)
- **Layer**: 1 (Leaf Docgen & Drivers)
- **Build Options**: `.metrics` (`bool`, default `false`), `.lib` (`bool`, default `all`), `.all` (`bool`, default `false`)
- **Internal Dependencies**: `kw-docindex` (`../docindex` sibling or `vendor/docindex`)

Explicit no-op docgen backend for `build_docgen.wire` backend maps on driver kinds that do not produce documentation artifacts or an IntrospectUI tab (such as `action`, or any driver skipped in headless builds). Note that `kw-docgen` also skips driver kinds omitted from the backend map altogether, so `docgen-none` is used when an explicit backend mapping is desired.

---

## Exported API & Behavior (`src/root.zig`)

Exports a single public function:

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

- **Behavior**:
  - Discards `io`, `out_dir`, `allocator`, `doc_index`, `name`, and `version`.
  - Logs `std.log.info("Skipping docgen for {s} driver: '{s}'.", .{ @tagName(Driver.kind), @tagName(Driver.key) })` and returns without writing files or failing.
  - Requires `Driver.kind` and `Driver.key` to be enum tags accepted by `@tagName`.
- **Intentional Omissions**:
  - Does **not** export `emitRuntime`, so `kw-docgen` appends no runtime manifest data for drivers mapped to this backend.
  - Does **not** expose an IntrospectUI module in `build.zig`.
  - `build.zig` attaches `build_config` (`enable_metrics`, `metrics_package = "docgen-none"`), though `src/root.zig` does not import it.

---

## File Map (`packages/docgen-none/`)

- `build.zig`, `build.zig.zon` — Exposes `kw-docgen--none` module and optional static library (`-Dlib`/`-Dall`), `check`/`test`/`fmt`/`docs` steps, sibling-or-vendored `kw_docindex` resolution (v0.2.0, `minimum_zig_version = "0.17.0"`)
- `src/root.zig` — Sole module root; exports `docgen(...)`
- `src/meta_compat.zig` — Verbatim Zig 0.17 `@typeInfo` reflection compatibility helpers (`Field`, `fields`, `enumFields`, `params`, `declNames`, `repeat`, `fieldsOf`, `enumFieldsOf`, `paramsOf`, `refAllDeclsRecursive`); **not imported or re-exported** by `src/root.zig` (unused in module graph and tests)

## Related Packages
- [docgen.md](./docgen.md) — `build_docgen.wire` backend registration and `docgen` / optional `emitRuntime` dispatch contract
- [docindex.md](./docindex.md) — Supplies `docindex.DocIndex` used in the `docgen(...)` signature
