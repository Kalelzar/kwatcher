# kw-stream: the fd stream driver

A kwatcher driver over a pair of file descriptors: stdin and stdout unless
the app gives it others. It is the transport the DFL language server
(`dfl-lsp`) runs on (KWSPEC design §9.5).

Three layers, bottom up:

- **Transport** (`src/transport.zig`): moves bytes over the fds. In the
  production build it reads and writes them as they are. In the test-client
  build (`-Dtest-client`) it speaks KWRC v4 records on the same fds, for a
  test harness that holds their other ends (below).
- **Framing** (`src/framing.zig`), chosen per mount: turns the inbound bytes
  into messages and frames each outbound message.
- **Routes**: inbound messages, the end of the input and framing faults are
  events dispatched to routes; outbound messages are events too. Every
  message in either direction is recorded in KWEV with its correlation id.

JSON-RPC is not part of the driver: it is middleware over messages (KWSPEC
K11), so a WebSocket driver, whose frames are already messages, can use it
too.

## Mounting

```zig
const stream = @import("kw-stream");

const lsp_driver = stream.Driver(.{ .framing = .content_length })
    .new(.lsp)
    .listen(true)
    .jobs(1)
    .routes(stream.From(LspRoutes))
    .build();
```

`stream.Driver(options)` takes the mount's options:

| Option | Default | |
|---|---|---|
| `framing` | (required) | `.content_length`, `.newline` or `.raw` |
| `max_message_len` | 64 MiB | the largest inbound message, at least 1 (0 is a compile error); a bigger one is a `message_too_large` fault and is skipped |

`.listen(true).jobs(1)` starts a reader on the input. A mount that only
writes is `.listen(false).jobs(0)` and may only have `send` routes. There is
at most one reader per mount, so `jobs` is 0 or 1.

### Other fds

The driver reads stdin and writes stdout unless an `EndpointsCtx` is
registered on the mount's key:

```zig
var ends: stream.EndpointsCtx = .{ .endpoints = .{ .input = in_file, .output = out_file } };
var deps = core.deps.DependencyContainer(Config).new(io, drivers, allocator)
    .static(.lsp, &ends);
```

The driver does not own the files, except that `Scheduler.close` closes the
output.

## Framing

| Framing | Inbound | Outbound |
|---|---|---|
| `content_length` | LSP's base protocol: header fields `Name: value\r\n` (names in any case), a blank line, then `Content-Length` bytes. Other header fields are ignored. Blank lines between messages are skipped. | `Content-Length: N\r\n\r\n` and the body |
| `newline` | one message per line; the `\n`, and a `\r` before it, are not part of the message. A last line without `\n` is still a message. | the body and `\n`. A body holding a `\n`, or ending with a `\r` (which the reader would drop as part of the line end), is refused with `error.InvalidMessage` and nothing is written |
| `raw` | every chunk the transport read is a message (cut at `max_message_len`) | the body as is |

Messages may arrive split over any number of reads, and several may arrive
in one read.

### Faults

Malformed framing is never a crash. It is a `fault` event carrying a
`stream.Fault` (`kind` and `offset`, the position in the input of the bytes
it concerns), and reading goes on:

| Kind | When | Then |
|---|---|---|
| `bad_header` | a header line without `:`, or `Content-Length` twice | resync |
| `missing_content_length` | a header block without `Content-Length` | resync |
| `bad_content_length` | a `Content-Length` that is not a decimal count | resync |
| `header_too_long` | no blank line within 8 KiB | resync |
| `message_too_large` | over `max_message_len` | the message is skipped (Content-Length: by its length; newline: to the end of the line) |
| `truncated` | the input ended inside a message (Content-Length) | the input ends |
| `transport` | the read failed, or (test client) the record stream is torn or corrupt | the input ends |

*Resync* drops bytes up to the next `Content-Length:` (in any case) and reads
a header from there. It is best effort: the body of the bad message is not
known, and a body holding that text would be taken for a header.

## Routes

A route's name is `"<kind> @<id>"`:

```zig
const LspRoutes = struct {
    /// An inbound message. `msg.body` is valid for this call only.
    pub fn @"recv @message"(msg: stream.Message, inj: *core.deps.DepCtx) !void { ... }

    /// An outbound message: the bytes it returns are framed and written.
    /// The first parameter, when it is a tuple, is the call's context.
    /// Returning null (from `?[]const u8`) writes nothing.
    pub fn @"send @reply"(ctx: struct { []const u8 }) []const u8 {
        return ctx[0];
    }

    /// The input ended (the peer closed it, or the harness sent `close`).
    pub fn @"eof @done"(inj: *core.deps.DepCtx) !void { ... }

    /// Malformed framing on the input.
    pub fn @"fault @bad"(fault: stream.Fault) void { ... }
};
```

| Kind | First parameter | Returns | Per mount |
|---|---|---|---|
| `recv` | `stream.Message` (`body`, `seq` from 0) | `void`, `!void` | at most one |
| `send` | optional tuple context | `[]const u8`, with `!` and/or `?` | any number |
| `eof` | none | `void`, `!void` | at most one |
| `fault` | `stream.Fault` | `void`, `!void` | at most one |

Every other parameter is resolved by DI. Without a `fault` route, faults are
logged at warn level; without `recv` or `eof` routes, those events are only
recorded.

### The scheduler

`Scheduler(.lsp)`, from DI like any driver's:

- `send(.{ .reply = .{bytes} }, .{ .inj = inj })`: a `send` event that runs
  the named `send` route. The context is deep copied
  (`core.owned.deepDupe`), so it may borrow from the caller.
- `write(bytes, .{ .inj = inj })`: a `write` event that writes `bytes` as
  one message. The bytes are copied.
- `close(.{ .inj = inj })`: a `close` event that closes the output. Writes
  after it fail with `error.StreamClosed`.

Pass `inj` to continue the caller's trace. A full queue is `error.QueueFull`
(the scheduler never blocks a route). With more than one consumer, events
are handled in no fixed order: to keep the output in order, run one
consumer.

## Events

The mount reserves six event ids, `<key>_<name>`:

| Event | From | Recorded data |
|---|---|---|
| `recv` | the reader, per message | `.{.seq=N,.len=N}` (never the body) |
| `send` | `Scheduler.send` | `.{.route="id"}` |
| `write` | `Scheduler.write` | `.{.len=N}` |
| `close` | `Scheduler.close` | `.{}` |
| `eof` | the reader, once | `.{.bytes=N}`, the bytes read in all |
| `fault` | the reader, per fault | the fault |

Every event is stamped at its route like any driver's: an event without a
correlation id roots a new trace, one with an id continues it. In the
production build an inbound message roots a trace; in the test-client build
it continues the harness's (below). An outbound message carries the id of
the event that wrote it.

## Test client (`-Dtest-client`)

KWSPEC's harness (design §8.1, §9.3, §9.5) holds the other ends of the
mount's fds. With `-Dtest-client`, the transport speaks KWRC v4 on them
(`core`'s `KWRC.md`): each direction is one recording whose header names
the driver `stream`, with these ops:

| # | Op | Direction | Fields |
|---|---|---|---|
| 0 | `unknown` | | never written |
| 1 | `read` | harness to SUT | data `str`: bytes for the SUT to read |
| 2 | `write` | SUT to harness | data `str`: one message the SUT wrote, framed |
| 3 | `close` | both | none: the sender's side ended |

- A `read` record's data goes through the mount's framing like bytes read
  from an fd, so the harness frames messages the same way (a message may
  span records, a record may hold several). A message's correlation id is
  the id of the record that completed it, and its `recv` event continues
  that trace.
- A `write` record's correlation id is the id of the `send` or `write`
  event that wrote it, so the harness can pair what it sent with what came
  back (`CorrelationID.sameTrace`).
- `close` from the harness ends the input: the `eof` event continues the
  `close` record's trace (not the last `read`'s), and so does whatever its
  route causes. `Scheduler.close` sends `close` and closes the output.
- The SUT skips records of ops it does not read, also when the stream ends
  right after one. A torn or corrupt record
  stream is a `transport` fault and ends the input, and so is a record over
  `max_message_len` (plus 1 KiB): split bigger inputs over several records.

The build option only selects the transport (`transport.Input` and
`transport.Output`); the framing, the events and the routes are the same in
both builds.

## Building and testing

The build needs `dfl` besides Zig: `vendor/core` compiles its schemas with
it. Use the `dfl` that core's Zettel pins (`vendor/core/README.md`,
"Getting `dfl`"), built from the dataflow-lisp archive in
`vendor/core/vendor/zettel/deps`, once per pinned commit:

```sh
git submodule update --init --recursive
mkdir dfl-src
tar --force-local -xzf vendor/core/vendor/zettel/deps/dataflow-lisp-*.tar.gz -C dfl-src   # --force-local: Windows git-bash only
(cd dfl-src && zig build install -p "$HOME/.local/dfl")
```

Then put `$HOME/.local/dfl/bin` on `PATH`, or pass the prefix to every
build (`--search-prefix "$HOME/.local/dfl"`). Without it the build fails at
`find program dfl`. In the kwatcher umbrella the same `dfl` is built from
`packages/core/vendor/zettel/deps`.

```sh
zig build test            # unit and app tests, in both transports
zig build -Dtest-client   # a library whose transport is the test client
```

The tests run in both transports whatever `-Dtest-client` says. The app
tests (`src/app_test.zig`) run a whole `kwatcher` server over a pipe pair
with the test thread as the peer, and read the KWEV files it wrote; they
are the only code that depends on the runtime package.
