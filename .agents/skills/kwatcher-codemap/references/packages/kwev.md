# kwev (`packages/kwev`)

- **Module**: `@import("kw-kwev")` (`.zon`: `.kw_kwev`, v0.2.0)
- **Executable**: `kwev` (unconditionally installed so consumers can resolve `dependency.artifact("kwev")`)
- **Layer**: 3 (Core Consumers & Transport)
- **Build Options**: `.metrics` (`bool`, default `false` -> `build_config.enable_metrics`), `.lib`, `.all`
- **Internal Dependencies**: `kw-core` (sibling-or-vendored)
- **Third-Party Dependencies**: `zstd` (`vendor/zstd`, always built `ReleaseFast` with `legacy-support = 0`, `multi-thread = false`)

Binary/ZON event trace format (`*-static.kwev` definitions linked to rolling `SEVT` event logs), runtime mmap recorder library, streaming/in-memory codecs, headless analysis APIs (`kwev.tools`), and the `kwev` CLI.

> **Build note**: When built in `Debug`, the `kwev` executable automatically upgrades itself and its own `kw-core`/`kw-kwev` module graph to `ReleaseSafe` (`use_llvm = true`), while the `kw-kwev` library and unit tests stay `Debug`. `lib` is gated on `-Dlib=true` / `-Dall=true`, and `lib.step` depends on `test`.

---

## Format & Codecs (`structure.zig`, `writer.zig`, `reader.zig`, `stream_writer.zig`, `stream_reader.zig`, `compress.zig`)

- **Wire framing**: Magic `"KWEV"` (4B); all multi-byte integers are big-endian; checksums are **CRC-32C** (`std.hash.crc.@"CRC-32/ISCSI"`). Framed chunks are `name(4B) || size(u64) || payload(size) || crc32c(u32)` over `name || size || payload`.
- **Implemented `ChunkType` (10 variants in `structure.zig`)**:
  - `header_a` (`"HDRA"`): `version`, `min_version`, `conf_by: [4]u8`, `client_name`, `client_version`, `min_client_version`. Version 1 = 64-char hex correlation IDs in properties.
  - `drivers` (`"DRVS"`): `[]const Driver { name, type }` (0-based positional driver IDs; `Reader.readDrivers` discards the 2B wire ID).
  - `event_type` (`"ETYP"`): `driver_id: u16`, `[]const Mapping { value: u16, identifier }`.
  - `route_op_hash` (`"ROPH"`): `driver_id: u16`, `[]const Mapping { hash: u32, identifier }` (FNV-1a-32 of `{client}:{driver}:{route}`).
  - `dict` (`"DICT"`): `id: u16`, `version: u16`, `algorithm: DictAlgorithm (.zstd = 0, .lz4 = 1)`, `dictionary: []const u8`.
  - `link` (`"LINK"`): `union(LinkType) { rel, abs, http, jump: struct { offset: u64, name: [4]u8 } }`.
  - `event` (`"EVNT"`): `[]const EventData { event_id: u16, data, properties }` (counts and field lengths are `u16`).
  - `evnc` (`"EVNC"`): `compression: CompressionType (.none=0, .zstd=1, .xz=2, .lz4=3)`, `dictionary_id: u16`, `dictionary_version: u16`, `uncompressed_size: u64`, `compressed_data: []const u8` (13B envelope; expands to framed `EVNT` chunks only).
  - `streamed_event` (`"SEVT"`): Terminal chunk (mutually exclusive with `EOF!`; only further `SEVT` chunks may follow). Custom framing: `"SEVT"` + 32B non-zero random salt + records (`u32 size` + EVNT body + `u32 CRC32C(salt || size || body)`) + 44B end marker (`u32 0` + 32B salt + `"SEVT"` + `u32 CRC32C`). Exposes `sealed: bool = true` and `StreamedEvent.parseRecord(body) error{Malformed}!EventData`. Torn chunks preserve the valid record prefix with `sealed = false`; trailing zero-filled mmap slack after a sealed `SEVT` is tolerated.
  - `eof` (`"EOF!"`): Terminal 16B chunk (`"EOF!"` + `u64 total_file_size` + `u32 0xAAAAAAAA` sentinel).
- **`Writer` vs. `StreamingWriter`**:
  - `Writer`: patch-in-place over a single contiguous `std.Io.Writer` buffer (used by the mmap recorder).
  - `StreamingWriter`: streams to any `std.Io.Writer`, tracks `pos: u64`, precomputes sizes (`payloadSize`, `encodedLen`), hashes on the fly via `std.Io.Writer.Hashed`. Byte-for-byte equivalent to `Writer` (pinned by `stream_equivalence.zig`).
- **`Reader` vs. `StreamingReader`**:
  - `Reader`: borrows slices from `reader.buffer` (whole file in memory). Errors: `std.Io.Reader.Error || error{ NotKWEV, UnknownChunk, CRCMismatch, FileCorrupt }` (+ `OutOfMemory`).
  - `StreamingReader`: incremental `next(allocator) Error!?ChunkData` / `readAll(allocator)`; copies slices into caller's allocator (supports per-chunk arena reset), validates CRC *before* parsing (rejecting trailing unaccounted payload bytes as `error.FileCorrupt`), grows buffers incrementally in `readOwned` against huge bogus sizes, and supports `skip_events: bool = false` (drops `EVNT`/`EVNC`/`SEVT` payloads while still verifying CRCs).
- **`Tail` (`src/tail.zig`)**: follows a SEV2/SEVT file another process is still appending to. `init(gpa, io, file)`, `next(allocator, .live | .final) Error!?Item` with `Item = chunk | stream | record`; null = nothing complete yet (never sleeps; the caller polls). Yields a record once its CRC verifies and its end-marker slot lies inside the file (`kwev.append` rolls back only records whose marker does not fit); trusts a SEV2 header only after a record/marker verifies its salt. `.final` (writer known gone) reads the rest as a finished file and sets `end` (`eof`/`sealed`/`torn`). On Windows it reads around the recorder's byte-0 lock.
- **`compress` (`src/compress.zig`)**: Direct `extern fn` bindings to vendored `libzstd` (no `@cImport`). `default_level = 3`. Exports `trainDict`, `zstdCompress`, `zstdDecompress`, `compressChunks`, `compressRaw`, `expandEvnc`.
  - `compress.Error`: `OutOfMemory`, `CompressionFailed`, `DecompressionFailed`, `DictionaryTrainingFailed`, `LengthMismatch`, `UnsupportedCompression`, `FileCorrupt`.

---

## Core Recording API (`src/kwev.zig`, `recorder.zig`, `mapped_file.zig`)

- **Top-level exports (`src/kwev.zig`)**: `Writer`, `Reader`, `StreamingWriter`, `StreamingReader`, `Tail`, `MappedFile`, `structures`, `recorder`, `compress`, `tools`, `KWEV`, `stream_marker_len` (`44`), `next`, `append`, `inscribe`.
- **`KWEV`**: Wraps `MappedFile` with `init(io, rel, max_len)`, `finalize(io, final_size)` (truncates), `deinit(io)` (syncs + unmaps + closes).
- **`inscribe(kwev: *KWEV, comptime driver: drivers.Drivers) !usize`**: Comptime-generates and writes the static definitions file (`HDRA` v1 with `client_name`, per-driver `ETYP`, per-driver `ROPH` for drivers declaring non-empty `RouteKeys`, `DRVS`, and `EOF!`). Compile-errors if `.client(...)` was not set on `Drivers` or if any `EventType` is not an exhaustive enum.
- **`next(w, header, salt)` & `append(w, salt, evt)`**:
  - `next` writes `"KWEV"` + `LINK(.rel = header)` + `"SEVT"` + salt + 44B end marker (sealed from byte 0).
  - `append` reclaims the 44B marker (`w.undo(44)`), writes one record + fresh marker; on buffer overflow it rolls back, restores the marker, and returns `error.Full`.
  - Payload serialization calls `payload.write(w)` if declared; otherwise uses `core.redact.serialize` (compact ZON, default optionals omitted, `core.Redacted` fields hashed as `{.len=N,.blake3="<64 hex>"}`).
  - Properties emit compact ZON omitting `attempts` when 0, omitting `correlation_id` when unset, formatting `correlation_id` as 64 lowercase hex chars, and adding `.redacted=true` when `comptime redact.containsRedacted(@TypeOf(payload))`.
- **`recorder.Recorder` (`src/recorder.zig`)**:
  - Per-thread rolling `SEVT` writer staging `{dir}/{stamp}-thread-{id}.{index}.kwev.part`.
  - `initPinned(self, io, id, max_len, stamp, dir, link_target)` copies strings into fixed internal buffers (`header_buf[64]`, `dir_buf[128]`, `name_buf[256]`).
  - `append(event)` rotates (`deinit()` -> `index += 1` -> `open()`) on `kwev.append` failure and retries once.
  - `deinit()` flushes, truncates, closes `KWEV`, and renames `.part` to the final `.kwev` path.
- **`MappedFile` (`mapped_file.zig`, `mapped_file/{linux,windows}.zig`)**:
  - Supported on Linux (`fallocate` + `mmap(SHARED | POPULATE)` + `madvise(SEQUENTIAL)` + `msync(ASYNC)`) and Windows (`CreateFileMappingW` + `MapViewOfFile` + `FlushViewOfFile`). Compile error on other OSes.
  - Exposes `init`, `truncate`, `deinit(io, should_sync)`, `writer()`, `reader()`, `limitReader(offset, length)`.

---

## Headless Tooling (`kwev.tools` -> `src/tools.zig`)

Exports: `Ctx`, `Diagnostics`, `parallel`, `archive`, `inspection`, `Inspection`, `dump`, `consolidate`, `train`, `query`, `graph`, `render`.

- **`tools.Ctx`**: `{ arena, gpa, io, dir, diag: *Diagnostics }`.
  - **Allocator contract**: `arena` is single-threaded and must never cross into worker tasks; `gpa` must be thread-safe. Most tools do not free worker allocations (callers back `gpa` with a thread-safe arena wrapper or process lifetime). **Exception**: `consolidate.run` frees all `gpa` allocations before returning (success or error) and bounds memory via streaming.
- **`Diagnostics`**: Single-threaded message collector (`Severity = enum { note, warning, err }`; `init`, `add`, `note`, `warn`, `err`).
- **`parallel.forEach(io, T, tasks, func)`**: Runs 1 task inline; fans out multiple tasks via `std.Io.Group.async` + `await`.
- **`archive`**: `readChunks`, `readChunksStreaming(skip_events)`, `ArchiveWriter` (`create`/`finish`/`abort` via `.part` staging), `resolveRelative`, `writeAtomic`, `writeArchive`, `collectInputs` (non-recursively scans dirs for sorted `.kwev`/`.kwev.part`; errors `error.NoInputs` if empty).
- **`inspection` & `Inspection`**:
  - Follows `.rel`/`.abs` `LINK`s up to depth 4 (`error.TooManyLinks`); skips `.jump`/`.http` into `insp.skipped`. Expands `EVNC` chunks in parallel.
  - Entrypoints: `inspect` (file order), `loadValidated` (sorts `etyps`/`rophs`/`dicts`), `loadDefs` (streaming, `defs_only = true`, skips event payloads), `load`, `validateRefs` (`MissingHeader`, `UnknownDriver`, `UnknownEventType`; `load` also raises `UnknownDictionary`).
  - Lookups: `findDriver`, `findDict(id, version)` (`version == 0` -> highest), `resolveOp(hash)`, `resolveEvent(event_id)`.
  - `recordCid(scratch, props) !?CorrelationID`: fast-path scan for canonical `.correlation_id="<64 hex>"`, falling back to `std.zon.parse.fromSlice`; returns `null` if unset or unparseable.
- **`dump.run(allocator, io, dir, file) !Result`**: Takes explicit args (not `tools.Ctx`). Lenient chunk dump; best-effort loads `DICT`s from `.rel`/`.abs` links to expand `EVNC`s, recording expansion failures in `Entry.expansion = .{ .failed = err }`.
- **`consolidate.run(ctx, output, inputs, opts) !Result`** (+ `expectSameDefs`):
  - `Options`: `{ compression: ?CompressionType = null, dict_path: ?[]const u8 = null, parallel_groups: ?usize = null, failed_input: ?*FailedInput = null }`.
  - Pass 1 (`loadDefs` + `expectSameDefs`) verifies identical `HDRA`/`DRVS`/`ETYP`/`ROPH`/`DICT` across all inputs (`error.DefinitionMismatch`).
  - Pass 2 streams events into `ArchiveWriter`, checks event IDs, salvages torn `SEVT` chunks with warnings, splits `EVNT` chunks at 65535 records, and optionally compresses 4 MiB `EVNC` groups in parallel (`width = parallel_groups orelse @min(8, cpu_count)`).
  - External dictionary (`dict_path`): loaded via `loadDictFile` (`AmbiguousDictionary` / `MissingDictionary`), referenced via `LINK` (never embedded; supersedes carried `DICT` of same `id`), requires compression (`DictionaryRequiresCompression`). Rejects `xz`/`lz4` (`UnsupportedCompression`).
- **`train.run(ctx, output, inputs, opts) !Result`**:
  - `Options`: `{ dict_id: u16 = 1, dict_version: u16 = 1, max_size: usize = 112640 }`.
  - Trains zstd dictionary over per-event wire bytes and writes standalone `HDRA` + `DICT` + `EOF!`. Errors: `ReservedDictionaryId` (`id == 0` or `version == 0`), `NoSamples`, `DictionaryTrainingFailed`.
- **`query.run(ctx, target, inputs) !Result`** & **`query.writeArchive(ctx, result, output) !usize`**:
  - Matches every record sharing `target`'s 22-byte trace identity (`CorrelationID.sameTrace`) across heterogeneous multi-service inputs.
  - `writeArchive` emits uncompressed `EVNT` chunks (no `DICT`) and requires contributing files to agree on definitions (`expectSameDefs`).
- **`graph.run(ctx, inputs) !Result`**:
  - Parallel pipeline: extract CIDs -> scatter into 64 trace-identity shards -> sort & trace-scoped `parent_span_id` match per shard -> merge -> deterministic Graphviz DOT (`Result.dot`). One cluster per `root_op_id`, nested per-client clusters (`HDRA.client_name`), plus dashed `"unknown client"` / `"?"` node for orphaned spans.
- **`render`**: `diagnostics`, `dump`, `inspection`, `consolidateSummary`, `trainSummary`, `queryListing`, `queryWriteSummary`, `graphSummary`.

---

## CLI (`kwev` binary -> `src/main.zig`)

```text
kwev dump <filepath>
kwev inspect <filepath>
kwev consolidate [--compress[=zstd|none]] [--dict=<dict.kwev>] <output> <input...>
kwev train [--dict-id=N] [--dict-version=N] [--max-size=N] <output.kwev> <input...>
kwev graph <output.dot> <input...>
kwev query [--out=<file.kwev>] <correlation-id> <input...>
```

- `consolidate`: bare `--compress` selects `zstd`; `--dict=<path>` implies `--compress=zstd` if `--compress` is omitted (explicit `--compress=none` + `--dict` errors `DictionaryRequiresCompression`).
- `query`: `<correlation-id>` must be 64 hex chars (`CorrelationID.parse`). If 0 records match, prints the no-records summary to stdout and does **not** write `--out`.
- `graph`: writes `Result.dot` atomically via `archive.writeAtomic`.
- Diagnostics collected in `tools.Diagnostics` are always rendered to `stderr`, even when a command fails; errors exit with code 1.

---

## Gotchas & Spec Divergences

- **Spec vs. wire `LINK` type width**: `KWEV.md` §4.6 documents `LinkType` as `u8`, but `Writer.writeLink` and `Reader.readLink` encode/decode it as **`u16` big-endian**.
- **Unimplemented spec features**: `HDRB`, `EMTA`, `EDAT`, `ECPT`, `CRPT`, and `"NONE"` deferred CRC bypass exist in `KWEV.md` only; `Reader`/`StreamingReader` strictly verify CRC-32C on every framed chunk. `xz`/`lz4` return `error.UnsupportedCompression`; `.jump`/`.http` links are skipped.
- **Windows `MappedFile.truncate` is deferred**: Windows forbids resizing a mapped file (`STATUS_USER_MAPPED_FILE` -> `error.AccessDenied`), so `truncate()` records `final_size` and applies `setLength()` inside `deinit()` after `UnmapViewOfFile` + `CloseHandle(section)`.
- **`collectInputs` picks up `.kwev.part`**: `writeAtomic` and `ArchiveWriter` stage `<output>.part`; daemons consolidating a watched directory should write outputs into a separate directory so transient `.part` files aren't ingested.

---

## File Map (`packages/kwev/`)

- `build.zig`, `build.zig.zon` — `kw-kwev` module, static `lib` (`-Dlib`/`-Dall`), unconditional `kwev` exe (auto-`ReleaseSafe` in Debug), vendored `ReleaseFast` `zstd`, `check`/`test`/`fmt`/`docs` steps
- `KWEV.md` — Binary/ZON format specification
- `src/kwev.zig` — Library exports, `KWEV`, `inscribe`, `next`, `append`, `stream_marker_len`, redaction & property serialization tests
- `src/main.zig` — `kwev` CLI argv parsing & `tools` dispatch
- `src/structure.zig` — `ChunkType`, `ChunkData`, `ChunkNames`, `ChunkTypes`, `CompressionType`, `DictAlgorithm`, `LinkType`, `StreamedEvent.parseRecord`
- `src/writer.zig`, `src/reader.zig` — In-memory buffer-backed encoder/decoder + golden & SEVT recovery tests
- `src/stream_writer.zig`, `src/stream_reader.zig` — Arbitrary `std.Io` streaming encoder/decoder (`skip_events`, CRC-before-parse)
- `src/stream_equivalence.zig` — Fuzz/corpus/truncation/bit-flip equivalence suite pinning streaming vs. in-memory codecs
- `src/compress.zig` — Direct `extern fn` `libzstd`/`ZDICT` bindings & `EVNC` compress/expand helpers
- `src/recorder.zig` — Rolling per-thread `.part`-staged `SEVT` `Recorder`
- `src/mapped_file.zig`, `src/mapped_file/{linux,windows}.zig` — Platform memory-mapped file abstraction
- `src/tools.zig` — `tools.Ctx` & headless tooling module exports
- `src/tools/{archive,consolidate,diagnostics,dump,graph,inspection,parallel,query,render,train}.zig` — Headless analysis, consolidation, dictionary training, trace query/graphing, and formatting

## Related Packages
- [runtime.md](./runtime.md) — `Server` writes static definitions (`inscribe`) and runs per-thread `kwev.recorder.Recorder`
- [core.md](./core.md) — `CorrelationID`, `core.redact.Redacted`, `core.driver.Drivers`
