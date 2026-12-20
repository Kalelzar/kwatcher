# stream (`packages/stream`)

- **Module**: `@import("kw-stream")` (`.zon`: `.kw_stream`, v0.2.0, Zig 0.17.0+)
- **Layer**: 1 (Leaf Docgen & Drivers)
- **Build Options**: `.metrics` (`bool`, default `false`; `metrics_package = "stream"`), `.test-client` (`bool`, default `false`; selects the KWRC v4 test-client transport, exposed as `build_config.test_client`), `.lib` (`bool`, default `all`), `.all` (`bool`, default `false`)
- **Build Steps**: `check` (static lib, its unit tests, `fmt`), `test` (unit tests + app tests, each in **both** transports whatever `-Dtest-client` says), `fmt`, `docs`
- **Internal Dependencies**: `kw-core`, `klib`. Test-only: `kwatcher` (runtime) and `kw-kwev`, imported by `src/app_test.zig` alone (sibling-or-vendored via `kwDependency`)
- **Driver Kind**: `.stream` (`shared.DriverBuilder(..., false)` — no config path)

Generic driver over an fd pair (stdin/stdout by default): a transport moves bytes, a per-mount framing turns them into messages, and inbound/outbound messages are route events recorded in KWEV with correlation ids (KWSPEC design §9.5). JSON-RPC is meant to be middleware over its messages, not part of it. User-facing docs: `packages/stream/README.md`.

---

## Mounting & Options (`src/stream.zig`)

- **`stream.Driver(options)`** is a *function* returning the builder (unlike other drivers' `pkg.Driver`): `stream.Driver(.{ .framing = .content_length }).new(.lsp).listen(true).jobs(1).routes(stream.From(R)).build()`.
- **`Options`**: `framing: Framing` (required: `.content_length`, `.newline`, `.raw`), `max_message_len: usize = 64 MiB` (inbound only).
- `jobs` is 0 or 1 (one reader per input; `>1` is a compile error). `recv`/`eof`/`fault` routes require `.listen(true)` (compile error otherwise); a write-only mount is `.listen(false).jobs(0)` with `send` routes.
- **Fds**: `stream.Endpoints { input, output: std.Io.File }`, `Endpoints.standard()` = stdin/stdout. Override per mount by registering `stream.EndpointsCtx{ .endpoints = ... }` with `.static(.<key>, &ctx)`; resolved at runtime with `inj.contains(Endpoints)` (input in `watch` through `dep.scope`, output lazily on first write in `handle`). The driver never owns the files, except `Scheduler.close` closes the output.

## Route Syntax (`From`, `RouteParser`)

Names are `"<kind> @<id>"` (`RouteKind = enum { recv, send, eof, fault }`; bad kind/missing `@`/extra tokens are compile errors). `R.route_kind`, `R.id`, `R.meta.raw`; `CapabilityType = enum { name }`.

| Kind | First param | Return | Per mount |
|---|---|---|---|
| `recv` | `stream.Message { body, seq }` (body valid for the call only) | `void`/`!void` | ≤ 1 |
| `send` | optional tuple context (deep-copied by the scheduler, must satisfy `core.owned.isOwnable`) | `[]const u8`/`[]u8`, with `!`/`?`; `null` → `error.Canceled` (nothing written) | any |
| `eof` | — | `void`/`!void` | ≤ 1 |
| `fault` | `stream.Fault { kind: FaultKind, offset: u64 }` | `void`/`!void` | ≤ 1 |

Remaining params are DI. No `fault` route → faults are logged at warn; no `recv`/`eof` route → events are only stamped and recorded.

## Events, Scheduler & Threading

- **6 event ids**: `recv`, `send`, `write`, `close`, `eof`, `fault` → global `<key>_<name>`. Payloads `Inbound`/`Outbound`/`Bytes` own heap copies and implement `release()` (runtime frees after recording) and `write()` (KWEV data: `.{.seq,.len}`, `.{.route="id"}`, `.{.len}` — never bodies). `Outbound` is `struct {}` and `SendContext` is `void` for a mount without `send` routes.
- **`Scheduler(.<key>)`**: `send(ctx_union, .{ .inj })`, `write(bytes, .{ .inj })`, `close(.{ .inj })`. Copies, `tryPush` 1 ms → **`error.QueueFull`** (never blocks or panics). Pass `inj` to continue the caller's trace.
- **Reader**: `watch` spawns its own `io.concurrent` task (not the server's watch group) because a read blocks until the peer writes; `stop()`/`deinit()` cancel it (`Future.cancel`; works on Windows pipes via `NtCancelSynchronousIoFile`, tested). The reader blocks on a full queue (`push`, cancelable).
- **Output**: one `output_mutex`; each message is framed and written whole. With >1 consumer the outbound order follows event handling, not enqueue order. Writes after `close` → `error.StreamClosed`.
- **Correlation**: every handled event is stamped with `core.event.stampRoute` at its route id (or the event name when no route). Production: inbound events start unset → new root. Test client: an inbound message carries the id of the `read` record that completed it.

## Framing (`src/framing.zig`, std-only)

- `Decoder.init(alloc, framing, max)`, `feed(bytes)`, `next() ?Item` (`.message` slice valid until next `feed`, or `.fault`), `finish() ?Item` at EOF, `fed()`. `encode(framing, body, writer)`.
- Content-Length: header names case-insensitive, other fields ignored, blank lines between messages skipped, header block ≤ 8 KiB (a block without its blank line yet is refused only once it can't end within 8 KiB, so splits don't matter). Bad header / missing or non-decimal length → fault, then **resync** to the next `Content-Length:` (best effort). Oversized body → `message_too_large`, skipped by length. EOF mid-message → `truncated`.
- Newline: strips `\n` and a preceding `\r`; a final unterminated line is still a message; oversized lines are skipped. Encoding a body containing `\n` or ending with `\r` → `error.InvalidMessage`, nothing written.
- Raw: each read chunk is one message (cut at `max`; `max == 0` makes every chunk a `message_too_large` fault, and a mount refuses 0 at compile time).

## Transport & Test Client (`src/transport.zig`)

- The **only** place `build_config.test_client` is read: `Input = if (test_client) RecordInput else FdInput`, `Output = if (test_client) RecordOutput else FdOutput`.
- KWRC v4 `Ops = enum(u16) { unknown, read, write, close }`, header driver name `"stream"` (also tabled in core's `KWRC.md`). `RecordInput` parses incrementally with `core.reader.Reader` over a growing buffer (`TruncatedRecording` = wait for more), skips `write`/unknown ops (also right before the end of the stream), ends on `close` and keeps its id in `closed_by` (the driver's `eof` continues it; `FdInput.closed_by` is always unset); errors: `InvalidRecording`, `UnexpectedDriver`, `RecordTooLong` (> `max_message_len + 1024`), `TruncatedRecording` at EOF → a `transport` fault, then `eof`. `RecordOutput` writes one `write` record per framed message and a `close` record, each with the event's `CorrelationID.toBytes()`.
- `correlationOf(bytes)`: a `CorrelationID` only when the bytes have this build's id width, else `.unset`.
- Test helpers (test builds only): `testPipe()` (blocking pipe pair; Windows via `std.testing.io_instance.windowsCreatePipe`), `testReadAll(file)`.

## Gotchas

- App tests need `packages/core/vendor/zettel` and `packages/kwev/vendor/zstd` initialised in an umbrella worktree.
- In tests, a new trace root looks up `*schema.UserInfo`; register a fixed one (`UserInfo.init` hits klib's Windows hostname bug). Without one, every root logs a `Dependency not found` error, and a logged error fails a Zig test.
- `tmpDir` must be opened with `.iterate = true` to list the KWEV files on Windows.

---

## File Map (`packages/stream/`)

- `build.zig`, `build.zig.zon` — `kw-stream` module + static lib, `-Dtest-client`, unit/app test artifacts per transport, sibling-or-vendored `kw_core`/`kwatcher`/`kw_kwev`
- `src/stream.zig` — `Driver`, `DriverBuilder`, `Options`, `Message`, `Endpoints(Ctx)`, `RouteKind`, `OfKind`, `From`, `RouteBase`, `RouteParser`, handler/scheduler, unit tests
- `src/framing.zig` — `Framing`, `Fault(Kind)`, `Decoder`, `encode`, tests
- `src/transport.zig` — `Ops`, `Input`/`Output` swap point, `FdInput`/`FdOutput`, `RecordInput`/`RecordOutput`, test pipe helpers, tests
- `src/app_test.zig` — whole-server app tests over pipe pairs in both transports (echo with KWEV correlation checks, Content-Length faults, transport fault, reader cancelation)
- `README.md` — user docs: mounting, framing, routes, events, test-client protocol

## Related Packages
- [core.md](./core.md) — `shared.DriverBuilder`, `event.stampRoute`, `owned.deepDupe`, KWRC `recorder`/`reader`
- [runtime.md](./runtime.md) — `Server`, used by the app tests
- [kwev.md](./kwev.md) — reads the app tests' recordings
