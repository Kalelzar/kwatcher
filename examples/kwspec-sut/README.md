# kwspec-sut

The system under test of KWSPEC's phase 2a spike: a kwatcher app that exists
to be specified. It has one HTTP route, one upstream, one broker, on which it
publishes and consumes, and two cron jobs.

```sh
zig build install -Dkwspec-sut                  # zig-out/bin/kwspec-sut
zig build install -Dkwspec-sut -Dtest-client    # the same app, driven by a harness
zig build kwspec-sut-test                       # its app tests (also in `zig build test`)
```

## Behaviour

`POST /orders` with `{"item": string, "qty": u32}` calls
`GET <upstream>/price?item=ITEM`, which answers `{"price": u64}` in cents.
`total` is exact, so it can be larger than a `u64`. A field of another JSON
type (`"qty": "3"`) is not converted, and a number with a fraction or an
exponent (`3.0`, `3e0`) is not an integer: the body is not an order, the price
not usable.

| Case | Answer | Publish |
|---|---|---|
| the upstream answers 2xx | `201` `{"item", "qty", "total"}`, `total = qty * price` | one, the same JSON, to `amq.direct` / `orders.priced` |
| the upstream answers anything else (a redirect too), fails, or sends no usable price | `502` `{"error": "upstream"}` | none |
| the body is not an order | `400` `{"error": "body"}`, no upstream call | none |

The publish is queued before the answer goes out, and reaches the broker on
its own: `201` does not mean the broker has it.

The cron job `heartbeat` (every minute, on the minute) publishes
`{"n": COUNT}` to `amq.direct` / `sut.heartbeat`; `COUNT` is 1 for the first
one after a start.

Over the broker, all on the exchange `amq.direct`:

- A message to `orders.quote`, `{"item": string, "qty": u32}`, is priced as an
  order is, and answered with the same JSON, `{"item", "qty", "total"}`, on its
  `reply_to`. Without a usable price it is rejected, and gets no answer.
- The cron job `stock_check` (every hour, on the hour) publishes
  `{"item": "mug"}` to `stock.ask` with the `reply_to` `sut.stock`. When the
  answer there, `{"item": string, "left": u32}`, says that fewer than 5 are
  left, the app publishes it to `stock.low`.

## Correlation

Everything an order causes stays in the trace of its request. The framework
hops the id at each step: the trace is the same, the span is new
(`CorrelationID.sameTrace`).

| Where | Field |
|---|---|
| inbound request, and its answer | `x-correlation-id` header (a request without a valid one starts a new trace) |
| upstream request | `x-correlation-id` header; test client: the `request` record's correlation id too |
| AMQP message | `correlation_id` property; test client: the `publish` record's correlation id too |

A job's publish is in the trace of its tick: the injected id, or a new trace when
cron fires by itself. What a message causes is in the trace of the message: with
the test client, that of its `deliver` record.

## Config

`kwspec-sut.json`, in the working directory (or kwatcher's other config
directories). Without one the app prints
[`kwspec-sut.example.json`](kwspec-sut.example.json), which starts it, and
exits. `driver.upstream.base_uri` and `driver.amqp.credentials` have no
default. The KWEV log goes to `server.kwev.base_dir`.

Without a broker the publishes are recorded in
`driver.amqp.config.recording_dir`. The app has no replay route, so they stay
there.

## Driving the test-client build

The app takes one fd pair per variable (`packages/core/src/utils/KWRC.md`,
"Test clients") and does not start when one is missing. The exception is
AMQP's, which the app's consumers open once it runs: the harness has to
acknowledge their calls, or the app waits for that when it is to shut down.

| Variable | Speaks |
|---|---|
| `KW_TEST_CLIENT_UPSTREAM` | http-client records: the harness is the upstream |
| `KW_TEST_CLIENT_AMQP` | amqp records: the harness is the broker, acknowledges every call and delivers the messages |
| `KW_TEST_CLIENT_CRON` | cron's announcements (this app makes none) |
| `KW_TEST_CONTROL` | the control channel: `inject cron tick:heartbeat`, `tick:stock_check` |

`POST /orders` is real HTTP on `driver.public`. The app has no shutdown
route or signal handler: a harness ends it by killing the process, or by
ending its control stream, on which the app shuts down (so a harness that is
killed leaves none running).
