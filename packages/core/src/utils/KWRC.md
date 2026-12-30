# KWRC: kwatcher recordings

KWRC is the binary format drivers record their client calls in: AMQP's
durable cache writes one file per recording (`<recording_dir>/*.rcd`) and
replays it once the broker is back. KWSPEC's test clients will stream the
same records over fds (KWSPEC design §8.2, §9.3).

- Writer: `Recorder(Ops)` (`recorder.zig`). Writes only **v4**.
- Reader: `Reader(Ops)` (`reader.zig`). Reads **v1 to v4**; the header's
  version byte picks the encoding.

`Ops` is the driver's op enum. An op's number is its value in that enum, so
ops are only ever appended.

## v4

Every integer is little-endian and fixed-width.

### Header

| Field | Type | Notes |
|---|---|---|
| magic | 4 bytes | `"KWRC"` |
| version | `u8` | 4 |
| timestamp | `i64` | seconds since the Unix epoch, when the recording started |
| driver length | `u16` | |
| driver | driver-length bytes | the driver whose ops follow, e.g. `amqp` |

### Record

| Field | Type | Notes |
|---|---|---|
| length | `u32` | bytes of op + correlation length + correlation + fields; 0 is invalid |
| op | `u16` | the driver's op |
| correlation length | `u8` | 0 is invalid |
| correlation | correlation-length bytes | the correlation id of the event that caused the record |
| fields | | the op's fields, encoded as below |
| crc | `u32` | CRC-32C (Castagnoli) over length, op, correlation length, correlation and fields |

The correlation id is opaque bytes of any width from 1 to 255: today a
`CorrelationID` in its 32-byte binary form (`CorrelationID.toBytes`), and a
wider one later without a new KWRC version. Readers compare it as bytes and
leave parsing to `CorrelationID`.

### Field encodings

| Type | Encoding |
|---|---|
| `str` | `u32` length, then the bytes |
| `str?` | `u8` present (0 or 1), then a `str` when present: `null` and `""` differ |
| `uN`/`iN` | the integer, `N/8` bytes |
| `uN?` | `u8` present (0 or 1), then the integer when present |

A present byte other than 0 or 1 is invalid.

### Reading

- A record whose length runs past the end of the bytes is a **torn tail**
  (the writer died mid-record): `error.TruncatedRecording`. Every record
  before it is whole; after the error, `Reader.checkpoint()` is where the
  torn one starts (the end of the last whole record, skipped ones included).
- A CRC mismatch, a zero length, a zero correlation length, or a field read
  past its record's length: `error.InvalidRecording`.
- A record whose op the reader's `Ops` doesn't have is **skipped by its
  length**. Fields an op gains at its end are skipped the same way by a
  reader that doesn't read them.
- An unknown version (0, or above 4) is `error.InvalidRecording`.

### Writing

`begin(op, correlation)`, the fields (`str`, `strOpt`, `int`, `intOpt`),
then `end()`, which frames the record and writes it in one `writeAll`.
Nothing of a record reaches the writer before `end`, so a failed field
leaves no partial record. A string over `u32` bytes is `error.FieldTooLong`,
a record over `u32` bytes `error.RecordTooLong`, an empty or over-255-byte
correlation id `error.InvalidCorrelation`.

## v1 to v3 (read only)

Unframed op streams in the writer's native byte order:

- header: `"KWRC"`, `u8` version, `i64` timestamp; no driver name;
- record: the op enum's tag in its native size (1 byte for amqp), then the
  fields; no length, correlation id or CRC, so an unknown op cannot be
  skipped (`error.InvalidRecording`);
- `str`: native `usize` length + bytes; `str?`: the same, with `null`
  written as `""` (an empty string reads back as `null`);
- integers: native; `uN?`: one byte that is 1 when present, then the
  integer.

The versions differ only in amqp's `publish` fields (below).

## Test clients

KWSPEC's test clients (design §8; built with `-Dtest-client`) stream KWRC v4
over one fd pair per inverted channel, so the harness can play the far side
of a driver:

- Each direction is one recording: a header, then records as they happen.
  The harness writes one to the SUT, the SUT writes one to the harness.
  Both name the same driver.
- The harness passes each mount's fds in the SUT's environment:
  `KW_TEST_CLIENT_<KEY>=<read>,<write>`. `<KEY>` is the mount's driver key,
  upper-cased (mount `.github`: `KW_TEST_CLIENT_GITHUB`); `<read>` is the fd
  the SUT reads the harness's records from, `<write>` the fd it writes its
  own to, both decimal (on Windows, the values of inheritable handles). The
  SUT owns both. A test-client mount without the variable fails to start.
- A record answering another names the span of the record it answers (an
  `answering span` field) and carries the same correlation id.
- A reader skips records of ops it doesn't know, as anywhere (above).
- The runtime's **control channel** (KWSPEC design §5.4: RPCs from the
  harness to the SUT's runtime) is one more fd pair, named the same way by
  `KW_TEST_CONTROL=<read>,<write>`: `<read>` carries the harness's calls,
  `<write>` the SUT's replies. A test-client build without it fails to
  start. Its framing is under "control", below.
- kw-core's `test_client` module (`src/utils/test_client.zig`) has the
  shared parts: `envName`, `fromEnviron`/`parseFds`, `FrameStream` (a
  recording read off an fd a record at a time) and `testPipe`.

http-client's test client uses this convention (below), and so does
amqp's (below). `kw-stream`'s test client (below) uses the fds the app
gives the mount. cron's (below) writes only: it never reads `<read>`.

## Ops per driver

### amqp (driver name `amqp`)

The durable cache client (`kw-amqp` `src/client/durable_cache_client.zig`)
writes these; `src/recording/replay.zig` plays them back. Each record's
correlation id is the id of the event the call belongs to (a publish's
route event), passed in `ChannelOpts.correlation`/`BindOpts.correlation`. A
call made outside any event (topology the driver sets up itself) gets the
id of a new trace rooted at the op (`amqp:durable_cache:<op>`). Replay hands
the recorded id of `bind`, `unbind` and `publish` back to the client it
replays into (the client's other calls take no id).

| # | Op | Fields |
|---|---|---|
| 0 | `unknown` | never written; replay refuses it |
| 1 | `open_channel` | name `str` |
| 2 | `close_channel` | name `str` |
| 3 | `declare_ephemeral_queue` | anchor `str` (a placeholder for the broker-assigned name; the test client's: the name it gives the queue) |
| 4 | `declare_durable_queue` | queue `str` |
| 5 | `bind` | queue `str?` (an anchor or a name), routing key `str`, exchange `str`, channel `str?`, consumer tag anchor `str` (the test client's: the consumer tag). A `rejected` route's, to `kw.grave` with its publisher key for the routing key, is only in the test client's: the broker matches it by headers that the record doesn't have |
| 6 | `unbind` | consumer tag `str` (an anchor), channel `str?` |
| 7 | `publish` | channel `str?`, body `str`, routing key `str`, exchange `str`, reply-to `str?`, correlation-id property `str?`, expiration `u64?`, publisher key `str`, content type `str`; the test client's adds replay `u8` (0/1: the `x-kw-replay` mark) |
| 8 | `ack` | tag `u64`, channel `str?` (test client only; see below) |
| 9 | `nack` | delivery tag `u64`, requeue `u8` (0/1), channel `str?` (test client only) |
| 10 | `deliver` | consumer tag `str`, delivery tag `u64`, redelivered `u8` (0/1), exchange `str`, routing key `str`, body `str`, properties (test client only) |
| 11 | `return` | answering span `u64`, exchange `str`, routing key `str`, body `str`, properties (test client only) |
| 12 | `error` | answering span `u64`, kind `u8` (0 refused, 1 timeout, 2 other) (test client only) |

`publish`'s correlation-id field is the message's own AMQP `correlation_id`
property, kept apart from the record's correlation id: an application may
set a value there that is not a kwatcher correlation id.

**properties**: reply-to `str?`, correlation-id property `str?`, content
type `str?`, then the headers: a `u32` count, then each header's name `str`
and value `str`.

In v1 a `publish` ends at the expiration; v2 adds the publisher key, v3 the
content type. v4 has both.

**Test client.** With `-Dtest-client`, every mount's pool makes its clients
with `kw-amqp`'s test client factory (`src/client/test_client.zig`) instead
of connecting to a broker. They sit below the circuit breaker and the
durable fallback, which run as in production. A mount's clients share the
fds named by `KW_TEST_CLIENT_<KEY>` (see Test clients, above):

- The SUT writes `open_channel` to `publish` (as above), `ack` and `nack`.
  Connecting writes an `open_channel` for each channel the real client
  opens as it connects (`__rpc`, `__publish`, `__consume`); disconnecting
  writes nothing.
- Every SUT record except `ack` and `nack` (a consumer's `basic.ack` and
  `basic.reject`) waits for the harness's answer, which names the record's
  span and carries its correlation id: `ack` with the span as its tag (done;
  for a `publish`, a publisher confirm), `error` (failed), or for a
  `publish`, `return` (it went out but was unroutable). A call takes the
  first answer with its correlation id and span; an answer for no waiting
  call is logged and dropped.
- `error` fails the call as the real client fails: `refused` and `timeout`
  with `Disconnected`, leaving the client disconnected (its next call
  reconnects), which the circuit breaker counts; `other` (the broker closed
  the channel) with `ChannelClosed`. No answer within the mount's
  `config.timeout` is `Disconnected` too.
- A `return` comes back to the SUT as `basic.return`, to the client that
  made the publish it answers (as a broker returns it on the publisher's
  connection); one that answers no waiting publish is logged and dropped.
  The driver's `unrouted` routes find their publish by its
  `x-publisher-key` header, so the harness returns the publish's
  properties with its publisher key in that header.
- The harness's `deliver` records go to a client that has bound their
  consumer tag; one for a tag nobody bound waits until a client binds it.
  The SUT's `ack` (tag: the delivery tag) or `nack` settling a delivery
  carries the `deliver`'s correlation id.
- The event a `deliver` or `return` becomes enters the SUT under the
  record's correlation id, whatever the message's own `correlation_id`
  property holds (none, or an application's value).
- A record's correlation id is the one of the event behind the call; a call
  made outside any event gets the id of a new trace rooted at the op
  (`amqp:test_client:<op>`).
- When the harness's stream ends, every waiting and later call fails with
  `TestHarnessClosed`.

### http-client (driver name `http-client`)

A mount whose config sets `recording_dir` records its outbound calls
(`kw-http-client` `src/recording_transport.zig`, ops in
`src/recording.zig`) to `<recording_dir>/<driver key>_<unix seconds>_<nonce>.kwrc`.
Each call is a `request`, then the `response` or `error` answering it; calls
of different requests may interleave. Every record's correlation id is the
one of the event behind the call (the request's `x-correlation-id`); a call
made outside any event gets the id of a new trace rooted at the route.
Routes declared `norecord` (`!` after the verb) are not recorded. Nothing
replays these recordings yet.

| # | Op | Fields |
|---|---|---|
| 0 | `unknown` | never written; readers refuse it |
| 1 | `request` | method `str` (`GET`, `POST`, ...), URL `str` (query included), headers, body `str?` (null: no body), route `str` (its `@name`, or its declaration); the test client's adds secrets `str` (a byte for each header: 1 for one the route marks secret, else 0) |
| 2 | `response` | answering span `u64`, status `u16`, headers, body `str` |
| 3 | `error` | answering span `u64`, kind `u8` (0 refused, 1 timeout, 2 other) |

- **headers**: `u32` count, then each header: name `str`, redacted `u8`
  (0/1), value `str`. A request header the route marks secret
  (`Header.secret`) is redacted: its value is KWEV's fingerprint of the
  value, `.{.len=N,.blake3="<hex>"}` (kw-core `redact`), never the value.
  A request with a body also carries its `content-type`.
- **answering span**: the `span_id` of the request's correlation id; the
  `response` or `error` record carries the same correlation id as the
  `request` it answers.
- Bodies are whole: a streamed request body as the transport read it (its
  `request` record follows the call; the body still goes out streamed), a
  response body as received after decompression, read to its end when the
  exchange is released. A response whose body could not be read whole is
  answered by `error` (`other`), whatever the route made of its status.

**Test client.** With `-Dtest-client`, every mount's transport is
`kw-http-client`'s `TestTransport` (`src/test_transport.zig`) on the fds named
by `KW_TEST_CLIENT_<KEY>` (see Test clients, above). Each call is a `request`
record to the harness, which answers it with a `response` or `error` record:

- The `request` carries the headers as they go on the wire, secret ones
  unredacted (the harness plays the upstream), plus the body's
  `content-type`; a streamed body is read whole first. Its secrets field
  says which of them the route marks secret (`Header.secret`): a harness
  that writes the request to a file writes their fingerprints there.
- A call takes the first answer with its correlation id and span (spans of
  different traces can be equal; calls of one event share its id and are
  answered in order). An answer for no waiting call is logged and dropped.
- `error` fails the call with `ConnectionRefused` (refused), `Timeout`
  (timeout) or `ConnectionResetByPeer` (other). No answer within the call's
  timeout fails it with `Timeout`, as a real upstream's silence would.
- The response reaches the route as sent: redirects are not followed.
- When the harness's stream ends, every waiting and later call fails with
  `TestHarnessClosed`.

### fd stream (driver name `stream`)

The test-client transport of `kw-stream` (`-Dtest-client`, KWSPEC design
§9.5) streams these over the mount's fd pair instead of raw bytes: the
harness writes one recording to the SUT's input, the SUT writes one to its
output. A `read` record's id is the harness's; a `write` or `close` record
from the SUT carries the id of the event that wrote it. The SUT skips
records of ops it does not read. `kw-stream`'s `README.md` has the rest.

| # | Op | Direction | Fields |
|---|---|---|---|
| 0 | `unknown` | | never written |
| 1 | `read` | harness to SUT | data `str`: bytes for the SUT to read, framed by the mount's framing |
| 2 | `write` | SUT to harness | data `str`: one message the SUT wrote, framed |
| 3 | `close` | both | none: the sender's side of the stream ended |

### cron (driver name `cron`)

Written by `kw-cron`'s test client only (`-Dtest-client`, `src/harness.zig`;
KWSPEC design §5.3), to the mount's `KW_TEST_CLIENT_<KEY>` fds, SUT to
harness. In that build cron never fires a job by itself: the harness fires
route jobs and dynamic jobs through the control channel's `inject` (below),
and learns of each dynamic job (`after`, `once`) from these records.

| # | Op | Fields |
|---|---|---|
| 0 | `unknown` | never written |
| 1 | `scheduled` | job id `str` (`inject` fires it as `fire:ID`), route `str` (the cron route the job triggers when its event is the mount's `trigger_job`, else the event's type), delay `i64?` (seconds: `after`; null for `once`), deadline `i64` (Unix seconds by the wall clock, when it would fire) |
| 2 | `cancelled` | job id `str`: the job was cancelled or detached before it fired |

A record's correlation id is the one the job's event carries when the app
set it (so a job scheduled by a route on the harness's trace is announced
on it), else a new trace rooted at the mount's dynamic jobs; `cancelled`
carries its job's `scheduled` id. A job fired by `inject` is gone without a
`cancelled`.

### control (driver name `control`)

The runtime's control channel (`kwatcher` `src/control.zig`, KWSPEC design
§5.4), test-client builds only, on the `KW_TEST_CONTROL` fds. The harness
writes `call` records; the SUT answers each with one `reply`, in order.

| # | Op | Direction | Fields |
|---|---|---|---|
| 0 | `unknown` | | never written |
| 1 | `call` | harness to SUT | RPC name `str`, argument count `u32`, the arguments (`str` each) |
| 2 | `reply` | SUT to harness | answering span `u64`, outcome `str`, value count `u32`, the values (`str` each) |

- A call's correlation id is its RPC's (for `inject`, the id the injected
  event carries: the harness's synthetic trace). Its reply carries the same
  id and names its span (0 when the id is not a `CorrelationID` of the
  SUT's width).
- Outcomes: `ok`, or an error: `unknown-rpc` (value: the name),
  `bad-arguments` (a wrong argument count, more than 16 arguments, or a
  correlation id that is unset or not a `CorrelationID`), and the RPC's own.
- **More RPCs need no format change**: an RPC is a name and string
  arguments, a reply an outcome and string values. Clock mocks
  (`advance-clock SECONDS`), in-flight counts (a count as a value) and the
  like are new names; a SUT that doesn't know one answers `unknown-rpc`.
  Records of ops a side doesn't know are skipped by their length.

| RPC | Arguments | Effect | Outcomes |
|---|---|---|---|
| `inject` | DRIVER, EVENT | puts the event on the queue as the mount DRIVER would, carrying the call's correlation id (cron: EVENT is `tick:NAME` for the route job NAME or `fire:ID` for the dynamic job ID of a `scheduled` record; the job fires now. Route names and dynamic ids are separate namespaces, so a bare name is `unknown-event`) | `ok`, `unknown-event` (no such mount or event, or the mount takes no injection), `backpressure` (the queue stayed full), `failed` (another error; value: its name) |
