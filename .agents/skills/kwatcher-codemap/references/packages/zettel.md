# zettel (`packages/zettel`)

- **Module**: `@import("zettel")` (`.zon`: `.zettel`, v0.1.0, `minimum_zig_version = "0.17.0"`, GPLv3-only)
- **Artifacts**: `zettel` (compiler CLI executable), `zettel-lib` (static library — named distinctly so `zettel_dep.artifact("zettel")` unambiguously resolves to the executable)
- **Named LazyPath**: `"std"` -> `packages/zettel/std` (consumed via `zettel_dep.namedLazyPath("std")`)
- **Build Helpers** (`build.zig`): `schemaModule(...)`, `addLockSteps(...)`, `SchemaImport`, `SchemaModuleOptions`, `LockStepsOptions`
- **Layer**: 5 (Dependency-Free Foundations)
- **Build Options**: Standard target/optimize only on `packages/zettel/build.zig` (no `.metrics`, no package-level `.schema`; `-Dschema=name:version` is registered on the **host** builder by `addLockSteps` when `opts.schema_spec == null`)
- **Build Steps**: `check`, `test` (unit tests on `src/root.zig` + 3 end-to-end Zig compilation/runtime suites: multi-package `--import`, ZPack runtime, Advisory protocol). Note: `exe.step` depends on `run_tests`, so building the `zettel` executable runs unit tests.
- **Internal Dependencies**: None (`.dependencies = .{}`)

First-party Lisp-syntax `.ztl` wire schema compiler, interval-refinement typechecker, Zig code generator, ZPack bit-packed binary codec + JSON interop, compile-time migration property tester, and `zettel.lock` wire-layout lockfile verifier.

---

## Build Integration (`packages/zettel/build.zig`)

- **`SchemaImport`**: `{ name: []const u8, dir: std.Build.LazyPath, module: *std.Build.Module }` — `name` is both the `--import <name>=<dir>` Zig module name baked into generated code and the Zig import attached to the returned module.
- **`zettel.schemaModule(b, zettel_dep, SchemaModuleOptions) *std.Build.Module`**:
  - Required fields: `.source_dir`, `.root_module` (e.g. `"kwatcher:core"`), `.target`, `.optimize`.
  - Optional fields (defaults): `.out_basename = "zettel_schema.zig"`, `.imports = &.{}`, `.check_step = null` (attaches a separate `zettel --check` run), `.expose_as = null` (calls `b.addModule(name, ...)` when set, else `b.createModule(...)`).
  - Automatically passes `--std <zettel_dep.namedLazyPath("std")>` and wires each `imp.module` onto the generated module.
  - **Import ordering rule**: Pass `.imports` in dependency order — the first import's prelude (`Context`, `ZettelError`, `Zpack*`, `ZettelAlist`, etc.) is re-exported so the entire dependency tree shares one `Context` type transitively.
- **`zettel.addLockSteps(b, zettel_dep, LockStepsOptions) void`**:
  - Required fields: `.source_dir`, `.root_module`.
  - Optional fields (defaults): `.imports = &.{}`, `.lockfile = "zettel.lock"` (joined against host `b.root`), `.step_prefix = "ztl"`, `.schema_spec = null`, `.verify_migrations = true` (`false` passes `--no-migration-tests`).
  - Sets `run.has_side_effects = true` on all runs so lock steps are never cached away.
  - Adds three steps prefixed by `step_prefix`:
    - `zig build <prefix>-lock-all` — runs `--check --lock-all` to lock every unlocked local schema version.
    - `zig build <prefix>-lock -Dschema=name:version` — runs `--check --lock <spec>` (add-only; fails if `-Dschema` is omitted; if wiring multiple schema packages in one `build.zig`, declare `-Dschema` once and pass it via `.schema_spec`). Republishing a changed locked layout requires invoking the `zettel` CLI directly with `--relock schema:version`.
    - `zig build <prefix>-verify` — runs `--check --check-locks` (CI / pre-push gate: fails on layout drift, unlocked versions, or deleted locked versions).

---

## Compiler CLI (`src/main.zig`)

```text
zettel [dir] [root-module] [--check] [--no-migration-tests] [--std dir] [--import name=dir]
       [-o out.zig] [--lockfile path] [--lock schema:version] [--relock schema:version]
       [--lock-all] [--check-locks]
```

- **Defaults**: `dir = "test"`, `root-module = "kwatcher:client"`, `--std = "std"`, `--lockfile = "zettel.lock"`.
- **Module loading & shadowing**: Loads `--std` first (silently skipped if absent), then each `--import <zig-name>=<dir>`, then program `dir`; later loads shadow earlier ones by module name. The root-most package (no `--import`) auto-requires and emits all unshadowed `std` modules; dependents resolve `std` through their first `--import`.
- **Execution modes & exit codes**:
  - Default (no `-o`, no `--check`): runs full analysis + lock pass and dumps resolved IR (`resolver.dump()`).
  - `--check`: skips codegen; exits `1` on any parse/resolve/typecheck/migration/lock error, `0` otherwise.
  - `-o out.zig`: refuses to emit (exits `1`) on any error; otherwise writes Zig code and prints backend warnings to stderr.
  - Missing/malformed flag arguments return Zig errors (`MissingOutputPath`, `InvalidImportSpec`, `InvalidLockSpec`, etc.); missing `--import` dir, unknown root module, missing `require` dependency, or compiler errors call `std.process.exit(1)`.
- **Lock pass behavior**: Always runs against `--lockfile` (missing file is treated as empty). Foreign (`--import`) schemas are excluded. Existing lock entries present in the program are verified unless exempted by `--relock`; entries absent from the program only error under `--check-locks`. Lockfile mutations (`--lock`, `--relock`, `--lock-all`) are written only when `error_count == 0`.

---

## Library Exports & Compiler Pipeline (`src/root.zig`)

All 11 public modules exported by `@import("zettel")`:

1. **`Tokenizer`** (`src/tokenizer.zig`) — Byte lexer for S-expression `.ztl` syntax (`defstruct`, `defschema`, `defenum`, `defunion`, `deftrait`, `defmigration`, `defskip`, `defalias`, `defun`, `defvar`, `defconstant`, `let`, `cond`, `if`/`when`/`unless`, `typecase`, `#'fn`, `$` lambdas, `:keywords`, `&rest`/`&keyword`/`&optional`, `#t`/`#f`/`nil`). Note: string literals do **not** decode escape sequences (`\"` keeps raw bytes).
2. **`Parser`** (`src/parser.zig`) — Builds AST (`Node`, `SrcLoc`, `LossPolicy` = `discard | within(f64) | any(*Node)`), powered by `error_or_token.zig` (`ErrorOr`, `ErrorOrToken`) and `intern_table.zig` (`InternTable`, separate symbol & function namespaces).
3. **`Resolver`** (`src/resolver.zig`) — `prepare()`, `merge()`, `Resolver.init()` / `.resolve()`, `Diagnostic` (`Severity`: `err | warning | info`, 32 `Diagnostic.Kind` variants). Performs module qualification, transitive merging, and whole-program IR linking (`Environment`, `EnvType`, `EnvObject`, `IrNode`, `VersionSlot` = `mirror | rename | computed`). Uses `builtins.zig` (`PrimitiveType` supporting `i1`..`i128`, `u1`..`u128`, `f32`, `f64`, `string`, `bool`, `nil`; `TypeConstructor` = `list | alist | pair`; 42 `Intrinsic` ops with `Effect = pure | alloc | impure`).
4. **`IntervalSet`** (`src/interval_set.zig`) — `IntervalSetOf(Scalar)` + exact `Num` (`int: i129 | float: f64 | neg_inf | pos_inf`) so full `i128`/`u128` ranges never lose precision to `f64`.
5. **`Regex`** (`src/regex.zig`) — Restricted full-string byte regex parser (`Node`, `Class = [4]u64`), NFA compiler (`Inst`, `compile`), allocation-free Thompson bitset matcher (`matchBuf`, `match`), and AST sampler (`sample`) for `string:match`. No backreferences, `{n,m}`, lookaround, or captures.
6. **`Typecheck`** (`src/typecheck.zig`) — `Checker.init()` / `.check()`. Symbolically abstracts numeric traits into `IntervalSet` acceptance sets, derives `StringModel` (`src/string_model.zig`) for string traits, derives computed-slot inverses, runs weakest-precondition refinement inference (unconditional `refinementFor` and conditional `guardedRefinementsFor`) to fixpoint, narrows integer returns, and folds pure singleton returns.
7. **`ComptimeEval`** (`src/comptime_eval.zig`) — Fuel-bounded (`default_fuel = 4096`) pure IR interpreter (`Evaluator`, `Value`, `Failure = division_by_zero | cond_fell_through | invalid_argument | out_of_fuel | unsupported`). Evaluates traits/guards at compile time and serves as reference semantics for migration testing.
8. **`MigrationTest`** (`src/migration_test.zig`) — Compile-time property tester (`Tester`, `Options`: `cases = 32`, `fuel = 65536`, `seed = 0x7a65_7474_656c`, `max_paths_per_schema = 128`). Runs post-typecheck when error count is 0 (unless `--no-migration-tests` or `:impure`): verifies **P0** purity, **P1** totality (`migration_untestable` on undecidable cases), **P2** output type/trait constraints, **P3** round-tripping modulo `:up`/`:down` loss policies, multi-hop chain survival/agreement (`defskip` acknowledgments), and derived computed-slot inverse round-trips.
9. **`ZPack`** (`src/zpack.zig`) — Pure wire-layout math (`classify`, `Layout`, `intRankPlan`, `IntRankPlan`, `IntEncoding`, `ceilLog2`, `tagBits`, `slotInfo`) and canonical layout hashing (`layoutDescriptor`, `layoutHash`, `layoutHashHex`).
10. **`Lockfile`** (`src/lockfile.zig`) — S-expression `zettel.lock` parser/renderer (`format_version = 1`, `Lockfile`, `Entry`, `parse`, `ParseError = error{ MalformedLockfile, UnsupportedLockfileVersion, OutOfMemory }`). Format: `(zettel-lock 1 (schema "<canonical>" (v <n> "<sha256-hex>")))`, sorted by name then version.
11. **`CodegenZig`** (`src/codegen_zig.zig`) — `ZigBackend.emit(allocator, resolver, checker, EmitOptions) !EmitResult`. Reachability-pruned from exports; emits a single Zig file with nested namespace structs mirroring the module tree.

---

## ZPack Wire Format & Generated Zig API (`src/zpack.zig`, `src/codegen_zig.zig`)

### Wire Format (Version 1, `ZPACK.md`)

- **Header (byte-aligned, top-level only; nested records are body-only)**:
  `magic` (`"ZPCK"`, 4B) | `format_version` (`1`, 1B) | `schema_len` (`u8`, max 255) | `schema_name` (`schema_len`B) | `schema_version` (`u32` LE, 4B).
- **Payload**: Single **LSB-first** bit stream (not realigned between fields), zero-padded to the final byte boundary (nonzero trailing bits -> `ZpackMalformed`).
- **Slot encodings**:
  - **Integers**: Rank-encoded over the trait-refined acceptance set intersected with declared `iN`/`uN` bounds in `ceil(log2(cardinality))` bits (`0` bits for singletons; out-of-range rank -> `ZpackMalformed`; full signed ranges use offset binary, not two's complement; fallback to raw two's complement if unbounded/poisoned/empty/`>128` bits).
  - **Floats**: Raw IEEE-754 `f32`/`f64` bits (refinements re-checked on decode).
  - **`bool` / `nil`**: 1 bit / 0 bits.
  - **`string` / `(list T)`**: Canonical minimal LEB128 `u32` count (non-minimal rejected as `ZpackMalformed`) followed by raw bytes / elements.
  - **`(or T nil)`**: 1-bit presence flag + payload.
  - **`defenum` / `defunion`**: `ceil(log2(n))` declaration-index tag bits (+ selected variant payload for unions).
  - **`(alist K V)`**: Canonical LEB128 count + entries strictly sorted ascending by key (keys must be int, bool, string, or enum; unsorted/duplicate keys rejected).
- **Layout identity (`zettel.lock`)**: `layoutDescriptor` serializes `"zpl1"` + canonical name + `u32` version + recursive `desc_tag` (`0x01`..`0x10`) bytes for slot names, rank tables, enum member order, and nested record/union shapes (docstrings and module moves are excluded) and hashes with SHA-256.

### Generated Zig Surface

- **Prelude** (emitted once in root package, re-exported via `prelude_import` in dependents):
  - `ZettelError = error{ RefinementViolated, OutOfMemory }`, `Context = struct { allocator: std.mem.Allocator }`, `Closure0`..`Closure3`
  - `ZreInst`, `zreMatch` (burned-in NFA programs + allocation-free matcher)
  - `ZettelPair(K, V)`, `ZettelAlist(K, V)` (`zaGet`, `zaHas`, `zaPut`, `zaRemove`, `zaMerge`, `zaSortedKeys`, `zaSortedValues`, `zaSortedEntries`, `zaAssoc`, `zaRassoc`, `zaEql`, `jsonStringify`, `jsonParse`, `jsonParseFromValue`), `zettelPairlis`, `zettelDeepEql`, `zaKeyLess`
  - `ZpackError = ZettelError || error{ WriteFailed, ReadFailed, ZpackBadMagic, ZpackUnsupportedFormatVersion, ZpackTruncated, ZpackMalformed, ZpackWrongSchema, ZpackUnknownVersion, ZpackNoRoute }`
  - `ZpackWriter`, `ZpackReader` (over `*std.Io.Writer` / `*std.Io.Reader`), `ZpackHeader`, `zpackReadHeader`, `zpackPeekHeader`
- **Naming**: Types `PascalCase`, functions `camelCase`, fields/values/module segments `snake_case`, enum members preserve declared casing for JSON wire fidelity (Zig keywords suffixed with `_`). Schemas nest by canonical dot segments (`"client.announce"` -> `Client.Announce.V1`).
- **Backing `defstruct`**: Emits `vN([ctx])` / `fromVN([ctx,] sch, missing...)` (disambiguated as `<schema>VN` / `from<Schema>VN` when backing multiple schemas) plus `packTo`/`unpackFrom`.
- **Schema Version `V<n>`**: Carries `pub const kinds` (when `:kinds` declared), `schema_version: u32`, `schema_name: []const u8`, plus `from`, `toModel`, `toVn`/`fromVn` migration helpers, `pack`/`packStream`/`packTo`, `unpack`/`unpackBytes`/`unpackFrom`, `unpackCompat`/`unpackCompatBytes`, and `toJson`/`toJsonStream`/`fromJson`/`fromJsonStream`.
- **Schema Namespace Registry**: Emits `Any` tagged union (with `toVn(ctx)` / `toModel(ctx)` routing through emit-time-computed migration paths), `unpackAny`, `unpackAnyBytes`, `unpackToVn`, `unpackModel`, `fromJsonAnyStream`, `fromJsonAny`.

### Gotchas & Implementation Status

- **Total emitter degradation**: Unsupported IR lowers to `@compileError("zettel: unsupported: ...")` stubs + stderr warnings, so unreferenced stubs do not break compilation.
- **v1 Zig backend exclusions** (`codegen_zig.zig`): `apply`/`map`/bare `mapcar`/`concat`; lambdas outside `mapcar`; non-integral enum backings; slot defaults on schema version structs; keyword-formal defaults; `cond` without a catch-all lowers to `unreachable`; **only checker-inferred refinements emit function-entry runtime checks** (declared parameter traits are assumed at the Zig API boundary, though ZPack/JSON codecs validate slot refinements on both encode and decode).
- **Roadmap (`ROADMAP.md`)**: Phase 1 (multi-package emission, `toModel`/`fromVn`, build integration) and Phase 2 (ZPack, JSON interop, schema registry, `zettel.lock`) are shipped. Self-describing runtime value model, Phase 3 (WASM portable execution), Phase 4 (schema registry service), and Phase 5 (runtime interop) are unimplemented roadmap phases.

---

## Standard Library (`std/`)

- `std/traits/string.ztl` (`std:traits:string`) — exports `empty`, `blank` (internal: `whitespacep`, `blank-2`; parameterized traits are TODO).
- `std/traits/url.ztl` (`std:traits:url`) — exports `https-p`, `http-p` (`string:match` URL predicates).
- `std/units/time.ztl` (`std:units:time`) — exports `milliseconds`, `seconds` (`defalias` over `u64`).

---

## File Map (`packages/zettel/`)

- `build.zig`, `build.zig.zon` — `schemaModule`, `addLockSteps`, `zettel` module/CLI, `zettel-lib`, `"std"` LazyPath, integration test wiring
- `SPEC.md`, `ZPACK.md`, `ROADMAP.md` — Language spec (v0.1), ZPack v1 binary wire format spec, roadmap
- `src/root.zig`, `src/main.zig` — Public library barrel (11 modules) and `zettel` CLI entrypoint
- `src/{tokenizer,parser,error_or_token,intern_table}.zig` — S-expression lexer, AST parser, `ErrorOr` combinator, interning tables
- `src/{resolver,builtins,typecheck,interval_set,string_model,regex,comptime_eval}.zig` — Whole-program IR linking, builtins registry, interval/string refinement typechecker, NFA regex engine, comptime evaluator
- `src/{codegen_zig,list_writer,zpack,lockfile,migration_test,meta_compat}.zig` — Zig codegen backend, `ArrayList` writer facade, ZPack layout/hash math, `zettel.lock` codec, migration property tester, Zig 0.17 `@typeInfo` compat helpers
- `std/traits/{string,url}.ztl`, `std/units/time.ztl` — Built-in Zettel traits & time units
- `test/` — `.ztl` fixtures (`pkg-core/`, `pkg-client/`, `pkg-zpack/`, `pkg-advisory/`, standalone `.ztl` files) and Zig runtime suites (`zpack_test.zig`, `advisory_test.zig`)
- `editor/zettel-mode.el` — Emacs major mode (font-lock, indentation, imenu, flymake)

## Related Packages
- [core.md](./core.md) — Compiles `packages/core/schema/core.ztl` via `schemaModule` and `addLockSteps`
- [protocol.md](./protocol.md) — Compiles `packages/protocol/schema/*.ztl` against `kw-core`'s schema via `--import` (`SchemaImport`) and `addLockSteps`
