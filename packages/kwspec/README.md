# kwspec

Specifications of kwatcher applications, run against the application itself:
KWSPEC's phase 2a, **the spike** (the KWSPEC design, `design.md` v0.4, §15.1).
It exists to find out whether the design's semantics hold. What it found is in
[docs/spike-findings.md](docs/spike-findings.md); phase 2b replaces the
hand-written parts with a compiler extension, card by card
([docs/delta/](docs/delta/)).

A spec starts the application (the SUT) as a subprocess, talks to it over
loopback HTTP, plays its upstream, its broker and its timers, and checks what
it does. It is a `defspec`, in a package whose `defpackage` lists
`(extensions dfull kwspec)`, in a program with one `defsuite`:

```lisp
(defsuite kwspec-sut
    ((public :real :driver http)
     (http-client :inverted :mount "upstream")
     (amqp :inverted))
  "The mounts of examples/kwspec-sut."
  :config ((driver.upstream.base_uri "http://upstream.test")))

(defspec order-is-priced () ((driver.upstream.timeout_ms (* 3 100)))
  "An order is answered with its total, and published once with the same."
  (closed http-client amqp)
  (on http-client (price-p raw)
    (respond 200 "{\"price\":1250}"))
  (send public (order "mug" 3)
    (check (= (http:status raw) 201)))
  (await (exactly-once amqp priced-order (priced-p raw))
    (check (= (.total it) 3750))))
```

The program's `main` is made in the `defsuite`'s module, which
`pkgdfl:executable :main` names. A CONFIG is `(PATH VALUE)...`: the SUT's
config takes the suite's `:config`, then the spec's, each VALUE as
`std:json:encode` writes it. The body forms are bare with
`(require kwspec :use)`. `test/sut-specs/` is such a package.

A spec may take arguments, whose values are generated from their types:

```lisp
(deftrait small-qty (it u32) "1 to 50." (and (>= it 1) (<= it 50)))

(defspec any-order-is-priced ((qty small-qty)) ()
  "An order of any quantity is priced."
  ...)
```

It runs for 10 cases, 5 in an `:integration` suite, or as many as the
defsuite's `:cases` or `--cases` says, each with a SUT of its own, until one
fails. The first cases have the ends of what a type accepts (1 and 50), the
later ones random values. An argument is an integer, a float, a bool, a
string, an enum, a struct, a version of a Zettel schema, a list, a refinement
of one of these, or an `(or T nil)`. The report gives the inputs of the case
that failed, and the seed: `--seed` with it makes the same inputs again.

Before the report the harness looks for smaller inputs of their types that
fail the same way, at most 256 of them, each with a SUT of its own. The
report has the smallest, and those of the case:

```
  case 2 of 10
    qty = 100
  shrunk from
    qty = 4294967295
  fully minimal
  failed 10 of 10 re-runs
```

Where a body raised an error of its own only a debug build knows, which
`dfl build` makes by default: another tries no smaller input for one, and does
not say that a re-run failed the same way. Of an error that came through
thousands of calls no build knows: when a smaller input or a re-run raises one,
the report says that it could not be told.

Any spec that failed, with arguments or without, then runs again ten times:
one that does not fail each time is called a likely race.

A spec may use another of the program, whose body then runs in its place:

```lisp
(defspec priced ((qty small-qty)) ()
  "An order of mugs is priced: how many."
  ...
  qty)

(defspec uses-priced () ()
  "A second order is priced too."
  (let ((q u32 (use priced :qty 3)))
    ...))
```

`use` returns the used spec's value. The handlers at the top of its body answer
until the end of the spec that uses it, also after the form the `use` is in has
ended. An argument that is not given is generated, and is in the report as
`priced.qty`. Its CONFIG joins that of the spec that uses it: two that set one
path do not compile. When the used spec fails, the report says "precondition
failed: `priced`".

A `definvariant` is about every run of every spec of the program. It is looked
at once the spec has ended, over all its records, and waits for nothing: the
body of its `await` runs for each record that matches, none too. Each case of a
spec with arguments is a run.

```lisp
(definvariant an-order-is-priced-or-refused
  "Every order is answered 201 or 502."
  (await (some public (http:post-p raw "/orders"))
    (check (or (= (http:status raw) 201) (= (http:status raw) 502)))))
```

| Where | What |
|---|---|
| `src/kwspec.dfl` | the body forms, as dfull macros, and the handlers in force |
| `src/kwspec/{http,http-client,amqp,cron}.dfl` | the driver modules |
| `src/kwspec/check.dfl` | `check`, whose report has the values of the subexpressions |
| `src/kwspec/diff.dfl` | `kwspec:diff`, the places where two values differ, and `kwspec:cut`, for values in a report |
| `src/kwspec/host.dfl`, `host/kwspec/` | the executor: the SUT, its channels, the window, the report |
| `src/kwspec/main.dfl` | the harness's `main`: the registry of the specs, the command line and the cases |
| `src/kwspec/gen.dfl` | what the generators and the shrinkers of the specs' arguments are made of |
| `ext/kwspec/` | the compiler extension: `defspec`, `defsuite`, `definvariant` and the generated `main`, the generators and the shrinkers of the specs' arguments, what `kwspec:diff` compares each struct, enum and union by, and what a `check` shows of a value |
| `test/sut-specs/` | the suite of the umbrella's `examples/kwspec-sut`: its specs, and those that must fail (`failing.dfl`) |
| `test/ext-fixtures/` | the extension's fixtures: a package that uses it, one with invariants, and programs it must refuse |
| `test/schema-fixtures/` | a package compiled with Zettel's extension too, whose specs take versions of schemas |
| `zig/` | the tests that run the specs and the fixtures |

## Building and running

`dfl` is the one kw-core uses ("Getting `dfl`" in kw-core's README). In the
kwatcher workspace, from the umbrella's top, with `dfl` on `PATH`:

```sh
zig build install -Dkwspec-sut -Dtest-client      # the SUT: zig-out/bin/kwspec-sut
cd packages/kwspec
dfl build                                         # the library
dfl test                                          # the executor's unit tests
(cd test/sut-specs && dfl run -- --spec order-is-priced --sut ../../../../zig-out/bin/kwspec-sut)
(cd zig && zig build test -Dsut=../../../zig-out/bin/kwspec-sut)   # every spec, and the extension's fixtures
```

On Windows the SUT is `kwspec-sut.exe`. `harness --spec NAME [--seed S]
[--cases N] --sut PATH` exits with 0 when the spec passed, 1 when it failed,
with a report on the standard error, or when no value was found for one of its
arguments, and 2 when no spec is named, there is none of that name, or S or N
is no such number.

A standalone checkout takes kw-core, kw-kwev and Zettel from `vendor/`:

```sh
git submodule update --init
git -C vendor/kwev submodule update --init vendor/zstd
dfl build
```

A spec added to `test/sut-specs/specs/` is in the harness with no further line.
