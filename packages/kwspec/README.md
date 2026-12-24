# kwspec

Specifications of kwatcher applications, run against the application itself:
KWSPEC's phase 2a, **the spike** (the KWSPEC design, `design.md` v0.4, §15.1).
It exists to find out whether the design's semantics hold. What it found is in
[docs/spike-findings.md](docs/spike-findings.md); phase 2b replaces the
hand-written parts with a compiler extension, card by card
([docs/delta/](docs/delta/)).

A spec starts the application (the SUT) as a subprocess, talks to it over
loopback HTTP, plays its upstream, its broker and its timers, and checks what
it does:

```lisp
(defun order-is-priced ((ex kwspec:executor))
  "An order is answered with its total, and published once with the same."
  (kwspec:body
    (kwspec:closed http-client amqp)
    (kwspec:on http-client (price-p raw)
      (respond 200 "{\"price\":1250}"))
    (kwspec:send public (order "mug" 3)
      (kwspec:check (= (kwspec:http:status raw) 201)))
    (kwspec:await (exactly-once amqp priced-order (priced-p raw))
      (kwspec:check (= (.total it) 3750)))))
```

With the extension, in a package whose `defpackage` lists
`(extensions dfull kwspec)`, the same spec is a `defspec`, in a program with
one `defsuite`:

```lisp
(defsuite kwspec-sut
    ((public :real :driver http)
     (http-client :inverted :mount "upstream")
     (amqp :inverted))
  "The mounts of examples/kwspec-sut.")

(defspec order-is-priced () ()
  "An order is answered with its total, and published once with the same."
  (kwspec:closed http-client amqp)
  ...)
```

Each stands for a function a `main` written by hand still has to call:
`(kwspec-sut)` returns the channels, and `(order-is-priced ex)` runs the spec.
`test/ext-fixtures/` is such a package. A CONFIG is parsed and not used yet.

| Where | What |
|---|---|
| `src/kwspec.dfl` | the body forms, as dfull macros, and the handlers in force |
| `src/kwspec/{http,http-client,amqp,cron}.dfl` | the driver modules |
| `src/kwspec/diff.dfl` | `kwspec:diff`, the places where two values differ, and `kwspec:cut`, for values in a report |
| `src/kwspec/host.dfl`, `host/kwspec/` | the executor: the SUT, its channels, the window, the report |
| `ext/kwspec/` | the compiler extension: `defspec` and `defsuite`, and what `kwspec:diff` compares each struct, enum and union by |
| `specs/` | the specs of the umbrella's `examples/kwspec-sut`, those that must fail (`failing.dfl`), and the harness's `main` |
| `test/ext-fixtures/` | the extension's fixtures: a package that uses it, and programs it must refuse |
| `zig/` | the tests that run the specs and the fixtures |

## Building and running

`dfl` is the one kw-core uses ("Getting `dfl`" in kw-core's README). In the
kwatcher workspace, from the umbrella's top, with `dfl` on `PATH`:

```sh
zig build install -Dkwspec-sut -Dtest-client      # the SUT: zig-out/bin/kwspec-sut
cd packages/kwspec
dfl build                                         # the harness
dfl test                                          # the executor's unit tests
dfl run -- --spec order-is-priced --sut ../../zig-out/bin/kwspec-sut
(cd zig && zig build test -Dsut=../../../zig-out/bin/kwspec-sut)   # every spec, and the extension's fixtures
```

On Windows the SUT is `kwspec-sut.exe`. `harness --spec NAME [--seed S] --sut
PATH` exits with 0 when the spec passed, 1 when it failed, with a report on
the standard error, and 2 when there is no such spec.

A standalone checkout takes kw-core, kw-kwev and Zettel from `vendor/`:

```sh
git submodule update --init
git -C vendor/kwev submodule update --init vendor/zstd
dfl build
```

A spec added to `specs/` needs its lines in `specs/main.dfl`.
