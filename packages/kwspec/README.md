# kwspec

Specifications of kwatcher applications, run against the application itself:
KWSPEC's phase 2b (the KWSPEC design, `design.md` v0.5, §15.1). Phase 2a, the
spike, found out whether the design's semantics hold
([docs/spike-findings.md](docs/spike-findings.md)); phase 2b replaced its
hand-written parts with a compiler extension, card by card. Where the design
must say something else is in [docs/delta/](docs/delta/). Hold-out and
integration suites are spec packages of their own ([below](#hidden-suites)),
`--report` writes what each audience is shown of one ([below](#reports)), and
`dfl test` runs one ([below](#running-a-suite-with-dfl-test)).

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

`none`, `exactly-once` and `(count N)`, in an `await` or an `await-all`, and the
end of a spec wait until nothing more came for 500 ms. One rule says what
restarts these: a record or a KWEV event of the spec's traces, and nothing
uncorrelated. Before its first `send` a spec has no trace yet, and every record
and event does. Of AMQP's calls only a publish ever does
([docs/delta/2C-Q1.md](docs/delta/2C-Q1.md)). So does a message of the harness's
when it is delivered, and nothing settles while one waits for a consumer.

On an `amqp` channel `send` publishes a message to the SUT's consumers, and
`(reply PAYLOAD)` answers what the SUT publishes, on its `reply_to`:

```lisp
(send amqp (amqp:message "amq.direct" "orders.quote" (make-quote-request :item "mug" :qty 3) :reply-to "quotes.back"))
(await (exactly-once amqp priced-order (amqp:publish-p raw "amq.direct" "quotes.back")))

(on amqp (amqp:publish-p raw "amq.direct" "stock.ask")
  (reply (make-stock :item "mug" :left 4)))
```

A PAYLOAD is written as JSON, a string as it is. A message that no consumer is
bound for waits for one, and is in the report of the form that times out. The
harness does not know the type of an application's own exchange: a message to one
waits too while a consumer is bound there to anything but the message's key, as it
might get it or not ([docs/delta/2D-A1.md](docs/delta/2D-A1.md)).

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
string, an enum, a struct, a union, a version of a Zettel schema, a list, a
refinement of one of these, or an `(or T nil)`. Which variant a union has is
random in every case. The report gives the inputs of the case that failed, and
the seed: `--seed` with it makes the same inputs again. It does not name the
variant of a union.

Before the report the harness looks for smaller inputs of their types that
fail the same way, at most 256 of them, each with a SUT of its own; for a
union, first of the variants declared before that of the case. The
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

An `:integration` suite spares the real providers it reaches: it looks for no
smaller input, so a report has the inputs of the case that failed and says so,
and a spec that failed runs again twice, not ten times:

```
  case 2 of 5
    qty = 4294967295
  not shrunk (integration suite)
  failed 2 of 2 re-runs
```

The ratio is over both re-runs there, also over one that came to no verdict:
`failed 1 of 2 re-runs, and 1 came to no verdict`.

An argument of a spec of an `:integration` suite may be a credential, which is
made for it and not generated:

```lisp
(defspec refresh-against-keycloak
    ((rt (kwspec:live live-refresh-token "kw-secret-test-user"))) ()
  "A refresh token is exchanged for a new one."
  ...)
```

`live-refresh-token` is a function in scope. It is given a `kwspec:live-context`,
then what follows its name, which must be literals, and returns a string:

```lisp
(defun live-refresh-token ((context kwspec:live-context) (user string))
  "A refresh token of USER."
  (let ((file (or string nil) (.secret-config context)))
    ...))
```

`(.secret-config context)` is the FILE of the harness's `--secret-config`, nil when
it was given none. kwspec does not read that file. The function runs once for each
case, before the case's SUT starts, and the re-runs of a case have its value too.
When it raises, or returns nil, the spec ends in `environment`, without a verdict.
In another suite a live argument does not compile.

The package [kw-spec-secret](../kw-spec-secret/README.md) has that
`live-refresh-token`, which asks a secret store.

Nothing that the harness writes has the value: there is `<redacted rt>` instead,
in the inputs of a report, a record, the values of a `check`, what the SUT wrote to
its standard error, and both files of `--report`. It is found as it is, and as a
string, JSON or a URL writes it. What is made of it is not, such as a part, a hash or
its Base64, nor what the spec's own code or that function writes itself
([docs/delta/2D-S1.md](docs/delta/2D-S1.md)).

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
failed: `priced`"; a run of the whole suite says `blocked` when `priced` fails by
itself too.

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

A `defcontract` is what two sides of a protocol agree on: a request, and what
answers it.

```lisp
(defcontract prices-an-order ((o order))
  "An order is answered with what it costs."
  (request http (http:post "/orders" :body o))
  (response http (http:status 201) priced-order (> (.qty it) 0)))
```

The request is a call of `http:get`, `http:post` or `http:request`, of literals
and of the contract's parameters alone, so that it can be read backwards too:
whether it could have made a request, and of which parameters. A value is
generated for each parameter and for the response, so a type that has no
generator does not compile ([docs/delta/2D-K1.md](docs/delta/2D-K1.md)).

The suite of the side that answers holds its application to the contract with
`verify`:

```lisp
(defcontract prices-an-order ((o order) (price small-price))
  "An order is answered with its total, when the upstream has a price."
  (given upstream-has-a-price price)
  (request http (http:post "/orders" :body o))
  (response http (http:status 201) priced-order (> (.qty it) 0)))

(defstate (upstream-has-a-price (price u32))
  "The upstream asks PRICE for whatever it is asked."
  (on http-client (price-p raw)
    (respond 200 (format "{\"price\":~D}" price))))

(defspec keeps-the-price-contract () ()
  "Any order is priced at any price."
  (verify prices-an-order))
```

It runs the state that the contract is given, sends the request, waits for the
response as `send` does, and holds its status, its type and the contract's
predicate to it. `(verify prices-an-order :price 5)` gives a parameter; one that
is not given is generated, and is in the report as `prices-an-order.o`. The
request goes out on the suite's one `:real` channel of the driver `http`; with
several, `(verify NAME :channel CHANNEL)` says which. A response that is not the
contract's is a `check` that names the contract and shows the response, and no
response an `await-timeout`.

A `defstate` has the body of a spec, runs only in a `verify`, and is one of the
program that has the `verify`; the contract may be in a library that both sides
depend on. What fails in it is a precondition of the spec, as in a used spec
([docs/delta/2D-K2.md](docs/delta/2D-K2.md)).
With `--record` a run that passes writes down which contracts it verified, for
the side that asks ([below](#verification-records)).

The suite of the side that asks has the contract answer its application, on an
`http-client` channel:

```lisp
(defcontract quotes-any-item ((target string))
  "The upstream has a price for whatever it is asked for."
  (request http (http:get target))
  (response http (http:status 200) quoted-price (> (.price it) 0)))

(on http-client (contract quotes-any-item))
(on http-client (contract quotes-any-item :respond (make-quoted-price :price (if (= target "/price?item=cup") 100 7))))
```

The handler takes each request that the contract's could have been, and no other.
The first answers each with a response of its own that is generated of the
contract's type, until one of 100 satisfies its predicate: the same for the same
seed. The second answers with the value of an expression, in which the contract's
parameters are what the request has. Either is held to the contract as the
response to a `verify` is. When it has no such response, the spec is wrong, not
the application: a harness error that names the contract, exit status 3. A
`(contract NAME)` may also stand after a matcher and among `respond`s, as any
response ([docs/delta/2D-K3.md](docs/delta/2D-K3.md)).

A contract may be over `amqp` too, of a message and what is published to its
`reply_to`:

```lisp
(deftrait queue-name (it string) "Names a queue." (and (>= (length it) 1) (<= (length it) 40)))

(defcontract tells-the-stock ((ask stock-ask) (back queue-name))
  "Who keeps the stock says how many of an item are left."
  (request amqp (amqp:message "amq.direct" "stock.ask" ask :reply-to back))
  (response amqp stock (<= (.left it) 1000)))

(verify tells-the-stock)                  ; in the suite of who keeps the stock
(on amqp (contract tells-the-stock))      ; in that of who asks for it
```

The request is a call of `amqp:message`, which must have a `:reply-to`, and the
response has no envelope. A message that nothing answers has no contract: one
without `(response amqp TYPE [PREDICATE])` does not compile. `verify` delivers the
message to the SUT's consumers on the suite's `amqp` channel, and waits for what the
SUT publishes to the `reply_to`, on the message's exchange and in its trace. `on`
takes a publish that the contract's could have been and that has a `reply_to`, and
replies there; among `reply`s it may stand as among `respond`s. A `reply_to` that is
a parameter is generated, so give it a type that says what names a queue
([docs/delta/2D-K4.md](docs/delta/2D-K4.md)).

A provider that is not the SUT comes with a later card of phase 2d.

The body of a spec may have the effects `io`, `time` and `alloc`, and `net` only
by waiting: in `send`, `await`, `await-all` and the end of the spec. A call that
reaches `net` otherwise, itself or in a function it calls, does not compile, and
the error says by what way. So does the call of a function value whose type is
written with `net`, even if the value only waits, unless it is a `let`'s and the
program shows which function it is
([docs/delta/2D-N1.md](docs/delta/2D-N1.md)).

In an integration suite an http-client channel may have an upstream, and a spec
then passes requests on to it:

```lisp
(defsuite kw-login
    ((public :real :driver http)
     (idp :inverted :driver http-client :upstream "https://auth.example"))
  "The app against a real identity provider."
  :integration
  :config ((driver.idp.base_uri "http://idp.test")))

(defspec asks-the-provider () ()
  "Discovery is the provider's own; the token is not."
  (on idp (http-client:get-p raw "/.well-known/openid-configuration") (passthrough))
  (on idp #t (respond 200 "{}"))
  ...
  (await (some idp (http-client:get-p raw "/.well-known/openid-configuration"))
    (check (= (http:status (http:response raw)) 200))))
```

`(passthrough)` sends the SUT's request to that origin as the SUT made it, with
only the scheme, the host, the port and the `Host` header changed, and gives the
SUT what comes back, a redirect or a 503 too. Headers that are of one connection
(`Connection`, `Transfer-Encoding`, ...) are not passed on, and nothing is added:
no `User-Agent`, no `Accept-Encoding`. It may stand among `respond`s in a
sequence. `(http:response raw)` is the upstream's response, for `http:status`,
`http:header` and `http:body`; of a request that was not passed on it has the
status 0. An `await` looks at a request that is passed on once the upstream has
responded; meanwhile the handlers answer the SUT's other requests. An upstream
that is not reached or breaks off is `environment`: no verdict, exit status 3.
One that is only slower than the form that waits is that form's timeout, whose
report has the request, `waited 9950 ms for the upstream`: give the `await` a
longer `:timeout`. The report of a spec that failed names each upstream,
`passthrough of idp to https://auth.example`.

`(passthrough (delay D))` holds what the upstream responds for D milliseconds,
`(ms 300)` or `(seconds 2)`, before the SUT has it. The handlers answer the SUT's
other requests meanwhile, and a SUT that waits less long than D takes the path of
its own timeout. Nothing settles while a response is held: a D longer than the
form that waits, or than the 10 seconds that the end of a spec does, is that
wait's timeout. `delay` is the one fault there is: every other, and `(fault ...)`
as a response, is the compile error `:unassigned-fault`. The report of a spec
that failed names each delay it injected, `fault on idp: delay 300 ms`.

`(passthrough :capture "idp/discovery")`, after a `(delay D)` if there is one,
names the exchange. A harness that is given `--capture DIR` writes it to
`DIR/idp/discovery.kwrc` ([below](#captures)); without the option the name does
nothing. When the request carries a credential the response may have others, so
the author says which of its fields are:

```lisp
  (on idp (http-client:post-p raw "/token")
    (passthrough :capture "idp/token" :redact ("access_token" "refresh_token")))
```

A FIELD is a top-level member of a JSON body or a field of a form; `:redact ()`
says that no field is one.

A suite without an upstream answers with what was captured, in place of a
document written by hand:

```lisp
  (on idp (http-client:get-p raw "/.well-known/openid-configuration")
    (respond-recorded "idp/discovery"))
```

`(respond-recorded NAME)` gives the SUT the status, the headers and the body of
`fixtures/NAME.kwrc` in the spec package ([below](#fixtures)). It may stand among
`respond`s in a sequence, on a channel of the driver http-client. A NAME that is
not captured there does not compile.

What phase 2b brought, the card that did ([docs/delta/](docs/delta/)), and a
spec of `test/sut-specs/` that shows it:

| Item | Where it is | Card | Spec |
|---|---|---|---|
| `defspec`, `defsuite`, the generated `main`, CONFIG as DFL values | `ext/kwspec/{extension,form,registry}.zig`, `src/kwspec/main.dfl` | 2B-B1, 2B-B2 | `order-is-priced`, `specs/suite.dfl` |
| generated arguments, shrinking and the failure ratio | `ext/kwspec/gen.zig`, `src/kwspec/gen.dfl`, `host/kwspec/search.zig` | 2B-G1, 2B-G2 | `any-order-is-priced`, `qty-below-100` |
| `await-all` | `src/kwspec.dfl`, `host/kwspec/run.zig` | 2B-A2 | `order-effects-in-any-order`, `one-clause-unmet` |
| `use` | `ext/kwspec/use.zig` | 2B-B5 | `uses-priced`, `precondition-fails` |
| a `check` shows the values of its subexpressions (power-assert) | `src/kwspec/check.dfl`, `ext/kwspec/check.zig` | 2B-R2 | `wrong-total` |
| `diff`, also of the two sides of a `check`'s `=` | `src/kwspec/diff.dfl`, `ext/kwspec/diff.zig` | 2B-R1, 2B-R2 | `wrong-order` |
| `definvariant` | `ext/kwspec/invariant.zig` | 2B-I1 | `specs/invariants.dfl`, `breaks-an-invariant` |
| a payload that does not decode is in the report | `src/kwspec.dfl`, `host/kwspec/run.zig` | 2B-A1 | `undecodable` |
| channels checked against the suite; an `on` that comes too late is named | `ext/kwspec/channels.zig` | 2B-B3 | `late-handler` |
| a handler ends with every enclosing body | `ext/kwspec/handlers.zig` | 2B-B4 | `a-handler-ends-with-its-let` |

| Where | What |
|---|---|
| `src/kwspec.dfl` | the body forms, as dfull macros, and the handlers in force |
| `src/kwspec/{http,http-client,amqp,cron}.dfl` | the driver modules |
| `src/kwspec/check.dfl` | `check`, whose report has the values of the subexpressions |
| `src/kwspec/diff.dfl` | `kwspec:diff`, the places where two values differ, and `kwspec:cut`, for values in a report |
| `src/kwspec/host.dfl`, `host/kwspec/` | the executor: the SUT, its channels, the window, the report, what no output may have (`redact.zig`), what `--capture` writes (`capture.zig`), what a `respond-recorded` answers with (`fixtures.zig`) and the verification records (`verified.zig`) |
| `src/kwspec/main.dfl` | the harness's `main`: the registry of the specs, the command line and the cases |
| `src/kwspec/gen.dfl` | what the generators and the shrinkers of the specs' arguments are made of |
| `src/kwspec/contract.dfl` | what the functions of a `defcontract` are made of |
| `ext/kwspec/` | the compiler extension: `defspec`, `defsuite`, `definvariant`, `defcontract`, `defstate` and the generated `main`, the fixtures that a `respond-recorded` names, the generators and the shrinkers of the specs' arguments, what `kwspec:diff` compares each struct, enum and union by, what a `check` shows of a value, and what a contract's types are (`identity.zig`) |
| `test/sut-specs/` | the visible suite of `examples/kwspec-sut`: its specs, and those that must fail (`failing.dfl`) |
| `test/holdout-specs/` | its hold-out suite, a package of its own |
| `test/integration-specs/` | its integration suite, a package of its own, which needs no upstream |
| `test/passthrough-specs/` | one more, whose specs pass requests on to an upstream that only `zig/specs_test.zig` starts, so `zig build test` there runs them |
| `test/capture-specs/` | one more, whose specs name exchanges for `--capture`; `zig/specs_test.zig` is its SUT and its upstream |
| `test/replay-specs/` | a suite of `examples/kwspec-sut` whose upstream answers with what `--capture` wrote of the one of `test/passthrough-specs/` |
| `test/discovery-specs/` | one more, whose upstream is `https://auth.kalelzar.xyz` |
| `test/spec-library/` | what the three suites share: structs, a trait, predicates and contracts |
| `test/ext-fixtures/` | the extension's fixtures: a package that uses it, one with invariants, one that verifies contracts, one that records them, one whose reports are not for everybody, one with a second suite, and programs it must refuse |
| `test/schema-fixtures/` | a package compiled with Zettel's extension too, whose specs take versions of schemas |
| `zig/` | the tests that run the specs and the fixtures |

## Hidden suites

A program is one suite, so a suite that the implementer is not to see is a spec
package of its own: in a directory of its own, or a repository of its own.
What it shares with the visible suite (predicates, structs, traits) is in a
spec library, a package with no `defsuite`. Here:

```
test/spec-library/       no defsuite, no defspec
test/sut-specs/          (defsuite kwspec-sut ...)
test/holdout-specs/      (defsuite kwspec-sut-holdout ... :holdout)
test/integration-specs/  (defsuite kwspec-sut-integration ... :integration)
```

Each suite has a `package.dfl` that depends on kwspec and on the library by
path, both `:lazy` as the paths leave its directory, and builds a harness of
its own. It names kw-core and kw-kwev too, and everything the library depends
on: a dependency's `:lazy` dependencies are not resolved.

- **Hiding is by not having the files.** The implementer's checkout does not
  hold the hidden package; no code of kwspec's enforces that.
- **A hidden spec can `use` only specs of its own package or of the library**,
  as `use` names a spec of the same program.
- **A spec in the library is in every suite that compiles it**, the visible one
  too: every module of a dependency is compiled, whatever is required of it.
  So a `defspec` shared through the library hides nothing, and the library has
  none. A `definvariant` there is one of every such suite.
- **A hidden package cannot depend on the visible spec package** to share with
  it: that compiles the visible `defsuite` too, and a second suite in a program
  does not compile (`test/ext-fixtures/second-suite/`).
- `:holdout` and `:integration` say what the implementer is shown of the suite's
  reports ([below](#reports)). `:integration` also changes the number of cases,
  the search for smaller inputs and the number of re-runs, and lets a channel
  have an `:upstream`.

## Building and running

`dfl` is the one kw-core uses ("Getting `dfl`" in kw-core's README). From
the top of the repo, with `dfl` on `PATH`:

```sh
zig build install -Dkwspec-sut -Dtest-client      # the SUT: zig-out/bin/kwspec-sut
cd packages/kwspec
dfl build                                         # the library
dfl test                                          # the executor's unit tests
(cd test/sut-specs && dfl run --step harness -- --spec order-is-priced --sut ../../../../zig-out/bin/kwspec-sut)
(cd test/sut-specs && dfl run --step harness -- --all --sut ../../../../zig-out/bin/kwspec-sut)   # the whole suite, with those that must fail
(cd test/holdout-specs && dfl run --step harness -- --all --sut ../../../../zig-out/bin/kwspec-sut)      # one of it must fail
(cd test/integration-specs && dfl run --step harness -- --all --sut ../../../../zig-out/bin/kwspec-sut)  # six of it must fail
(cd test/discovery-specs && dfl run -- --all --sut ../../../../zig-out/bin/kwspec-sut)    # needs the internet
(cd zig && zig build test -Dsut=../../../zig-out/bin/kwspec-sut)   # every spec, and the extension's fixtures
```

On Windows the SUT is `kwspec-sut.exe`. A harness is called as

```
harness (--spec NAME | --all | --list | [--all] (--must-fail NAME)...)
        [--sut PATH] [--seed S] [--cases N] [--report DIR] [--capture DIR]
        [--record] [--secret-config FILE]
```

`--spec` runs one spec, `--all` runs them all and `--list` runs none: it writes
`NAME<TAB>FILE:LINE<TAB>DOCSTRING` for each to the standard output, and needs no
SUT. What became of a spec is said on the standard error. `--all` runs the specs
in the order of `--list`, one after the other and to the last whatever fails,
all with one seed. On the standard output it writes a line for each as it ends,
and then how many there were:

```
order-is-priced	passed
wrong-total	failed check
uses-below-20	blocked by below-20
sends-nowhere	harness error
below-20	failed check
5 specs: 1 passed, 2 failed, 1 blocked, 1 harness error, 0 environment; seed 7
```

A tab is between the name and `passed`, `failed KIND`, `blocked by NAME`,
`harness error` or `environment`; the last line has none. `--all --seed` with
that seed makes the same inputs again.

A spec that failed is `blocked` when one that it uses, itself or through others,
failed too as the run ran it by itself: mend that one first. There may be
several, `blocked by NAME, NAME`; one that is blocked itself is not named, but
what blocks it. A blocked spec has run, and its report on the standard error is
the one it has alone. When it comes before a spec it uses, its line, and so
those after it, are written once that spec has ended. `--spec` never says
`blocked`.

`--must-fail` is the gate for new specs, before anything is implemented: run
against the application as it is, each new spec must fail, or it asks for
nothing new. It is given once for each NAME. Alone it runs only those specs; with
`--all` it runs all, and those it does not name must pass. After the line of each
spec it names is a line of its own, with no tab:

```
order-is-priced	passed
must-fail order-is-priced: does not fail on the unmodified app (passed)
wrong-total	failed check
must-fail wrong-total: ok
2 specs: 1 passed, 1 failed, 0 blocked, 0 harness error, 0 environment; seed 7
```

A failure of any KIND is `ok`, and so is a spec that is `blocked`: it failed too.
Without `--all` a spec that is used but not named does not run by itself, and so
blocks none. In place of `passed` there may be `environment` or `harness error`:
the spec came to no verdict, which is no failure. The last line counts how the
specs ended, whatever the gate wants of them. Which specs are new is for the
caller to know: those that `--list` has and did not have before, for example.

### Running a suite with `dfl test`

In the package of each of these suites, `dfl test` runs the whole suite as a
test:

```sh
cd packages/kwspec
(cd test/sut-specs && dfl test)
(cd test/holdout-specs && dfl test)
(cd test/integration-specs && dfl test)
(cd test/replay-specs && dfl test)
```

It passes only when the harness exits with 0, and then the Zig tests of the host
files pass too. There `dfl build` and `dfl run` need the step named, `dfl build
harness` and `dfl run --step harness -- ...`: alone they are refused, as pkgdfl
lets only `dfl test` run a test.

`test/passthrough-specs/`, `test/capture-specs/` and `test/discovery-specs/` run
no test, as their specs need an upstream that `dfl test` does not give them. `zig
build test` in `zig/` runs them.

- **The SUT is not built.** Build it first, with `zig build install -Dkwspec-sut
  -Dtest-client` at the top of the repo. The step takes `zig-out/bin/kwspec-sut.exe`
  there when that file is there, else `zig-out/bin/kwspec-sut`. Without it every
  spec is `environment` and the harness exits with 3, so `dfl test` fails.
- **The arguments are in `package.dfl`**, as `dfl test` takes none for the
  harness: `--all`, the SUT, `--report .dfl-cache/report` (in the spec
  package's directory) and a `--must-fail` for each spec that fails on purpose.
  Every spec that is not named has to pass. So a spec that is to fail gets its
  line there; `zig/specs_test.zig` fails while one is missing.
- A spec package of your own does the same: a `:lazy` `local` dependency on the
  directory of the SUT's executable, so that it may look there with
  `std:fs:exists-p`, and a `contents` that gives its `pkgdfl:executable` to
  `pkgdfl:test-binary`, itself or through a function (a `defun`, not a step).

### Reports

`--report DIR` writes two files in DIR, which it makes when there is none; the
standard output and the standard error stay as they are:

- `gate.txt`, for the gate and the reviewers: all that the harness wrote to
  both, in its order;
- `implementer.txt`, for who writes the SUT: what the suite's options let him see
  of it. Forward this file and nothing else.

| Suite | `implementer.txt` |
|---|---|
| visible | the same as `gate.txt` |
| `:holdout`, or `:holdout :report-holdout count` | one line, `1 of 3 hold-out specs failed` |
| `:holdout :report-holdout none` | nothing |
| `:integration`, or `:integration :report-integration full` | the report of each spec that failed, with its docstring |
| `:integration :report-integration count` | one line, `1 of 3 integration specs failed` |
| `:integration :report-integration none` | nothing |

A suite that is both `:holdout` and `:integration` is reported as a hold-out
suite. `:report-holdout` without `:holdout`, and `:report-integration` without
`:integration`, do not compile.

A spec that ended in `environment` or in a `harness error` is never in
`implementer.txt`, as no change of the SUT mends it: of a visible suite with one,
the file has neither what was said of it nor its line, and the totals leave it
out. A count has it among all the specs, not among those that failed.

**The standard error of a hold-out suite is for the gate only**, with `--report`
and without, and so is its standard output: they have the names, the docstrings,
the seed, the inputs and the forms of its specs.

Both files are emptied before the first spec runs and written after the last, so
those of a run that was cut short are empty. After the exit status 2 they are as
they were: nothing ran. Give each of two runs at the same time a DIR of its own.
What a spec's own code writes, with `std:io` for example, is in neither.

### Verification records

`--record` writes a line for each contract that the run verified to the file
`kwspec.verified` in the directory of the spec package, which is to be checked
in:

```
orders-specs:contracts:prices-an-order<TAB>CONTRACT-ID<TAB>PROVIDER-ID<TAB>passed<TAB>2026-12-30
```

It does so only at the end of a run that exits with 0, of `--spec`, `--all` or
`--must-fail`; any other leaves the file as it is. Run the harness in the
directory of its package, as `dfl run` and `dfl test` do: it reads the
`pkgdfl.lock` there, and refuses that of another package.

- **A contract is verified** when a spec that passed held the SUT to it with a
  `verify`, its own or one of a state or a used spec, and no `verify` of it failed
  in the run, in a spec that `--must-fail` names either.
- **CONTRACT-ID** is a hash of the contract's form; of the definitions of the
  types and functions it names, and of those that they name; and of the tree
  hash that `pkgdfl.lock` has of each package these are in. A package at a path
  has none there, so of it the definitions alone count. Spaces, comments and
  line ends count nowhere, docstrings do.
- **PROVIDER-ID** is a hash of the SUT's executable, of the spec package's name and
  of its `pkgdfl.lock`. So each build of the SUT that is recorded has lines of its
  own; delete those of the builds that are gone.
- **A line stays** as long as both are the same, with the day (UTC) it was new. A
  line of the same contract by the same provider with another CONTRACT-ID is
  replaced. The lines are sorted.

The harness exits with 3 and records nothing when the SUT or `pkgdfl.lock` is
changed while the specs run, and when the file has a line that is no record, as
that of a merge conflict. Two runs that record at the same time may lose a line of
one of them: run it again. `host/kwspec/verified.zig` says what exactly is hashed.
Nothing reads the file yet: that a consumer's build does comes with a later card
([docs/delta/2D-V1.md](docs/delta/2D-V1.md)).

### Captures

`--capture DIR`, for an `:integration` suite, writes each exchange that a
`(passthrough :capture NAME)` names, the last one of a NAME, to `DIR/NAME.kwrc`:
a KWRC v4 recording of the driver `http-client` (kw-core's `KWRC.md`) with the
`request` and the `response`. Then it writes `DIR/kwspec.fixtures`, a line
`NAME<TAB>BLAKE3` for every `.kwrc` file under DIR, sorted. The same exchange
makes the same file, whenever it is captured: the time and the correlation id
are not those of the run, and the response's `Date` is left out.

The files are made to be committed, so a credential is there only as KWRC's
fingerprint, its length and BLAKE3:

- the secret headers of the request (`Header.secret` of kw-http-client), and
  `Authorization`, `Cookie` and `Set-Cookie` of both;
- in the request, the user in its URL and the fields `password`, `refresh_token`,
  `client_secret` and `access_token` of its URL, form or JSON body;
- each FIELD of a `:redact`, in the request too;
- each value of a `kwspec:live` argument, wherever it is.

A request with one of these carried a credential. Its exchange is refused when
the `passthrough` has no `:redact`, and one with a `:redact` when the body of the
response is neither JSON nor a form; and any with a live value where no
fingerprint can be: in the name of a header, the method, or the scheme or the
port of the URL. No file is written, the SUT has its response, and the run is a
`harness error` that names the exchange, the header or the field, never its value,
and the place of the `on`, not its text or the case's inputs. **No other
credential is noticed**: one in a field of another name is captured as it is.
Read what a new capture has before you commit it
([docs/delta/2D-F1.md](docs/delta/2D-F1.md)).

### Fixtures

The fixtures of a spec package are in its `fixtures/`, as `--capture` writes
them: `fixtures/NAME.kwrc` and the index `fixtures/kwspec.fixtures`. Commit both.
To capture for a component suite, give its `fixtures/` to the harness of the
integration suite whose `passthrough` has the NAME:

```sh
(cd login-integration-specs && dfl run -- --all --sut ../zig-out/bin/login --capture ../login-specs/fixtures)
```

A `(respond-recorded NAME)` with no line in the index is a compile error at the
response, in a spec, a state or a function:

```
login.dfl:12: error: there is no fixture 'fixtures/idp/discovery.kwrc' — fixtures/kwspec.fixtures has no line for it: ...
```

The index is that of the package that `dfl` builds, whichever package the
response is written in, and `dfl build` compiles the suite again when it changes.
Before the harness starts a SUT it reads the index as it is then, and every
fixture of the program, also those of specs that it is not to run. One that is not
there, has no line, or is not the file of its line, is a harness error, exit
status 3, and no spec runs: capture it again, or put the file or the index back.
So is one that is no recording of the driver http-client as `--capture` writes it.

**Run the harness in the spec package's directory**, as `dfl run` and `dfl test`
do: that is where it looks for `fixtures/`.

What was a credential is a fingerprint in the file. A header that is one is left
out of the response, and a FIELD of a `:redact` has the fingerprint in place of
its value, so a SUT that reads the token gets a string that is none
([docs/delta/2D-F2.md](docs/delta/2D-F2.md)).

### Exit status

The harness exits with

| Status | When | Who can fix it |
|---|---|---|
| 0 | the spec passed, or failed when `--must-fail` names it | |
| 1 | it failed: `spec NAME: failed: KIND` and a report; `blocked` counts as this | who writes the SUT |
| 1 | it passed, and `--must-fail` names it | who writes the spec |
| 2 | the arguments are wrong: none or more than one of `--spec`, `--all` and `--list`, `--must-fail` with `--spec` or `--list`, no SUT for a run, no such spec or option, or S or N is no such number | who runs the harness |
| 2 | `--secret-config` is given to a suite with no `kwspec:live` argument, or `--capture` to one that is not `:integration` | who runs the harness |
| 3 | `environment: ...`: PATH is missing or does not start, a `kwspec:live` argument has no value, or an upstream is not reached or breaks off | who runs the harness |
| 3 | `harness error: the reports cannot be written to DIR: ...`, or the captures; no spec ran, unless it was at the end that they could not | who runs the harness |
| 3 | `harness error: the fixture fixtures/NAME.kwrc ...`: it is gone, has no line in the index or is not the file of it, or is none that a `respond-recorded` can answer with; no spec ran | who writes the spec |
| 3 | `harness error: --record: ...`: no record can be written; no spec ran, unless it was at the end that it could not | who runs the harness |
| 3 | `harness error: ...`: an exchange that `--capture` is to write is refused | who writes the spec |
| 3 | `harness error: ...`: a CONFIG raised, no value was found for an argument, or a form in a `defun` names a channel the suite has not, or one that does not take what it does | who writes the spec |

Of several specs it is the greatest of what each alone would give. With 3 there
is no verdict: nothing is said of the SUT. What the SUT does wrong once it has
started is a failure: it exits (`crash`), or refuses or resets a connection,
tears a record, takes no answer or closes the channel it was to answer on
(`transport`).

A spec added to `test/sut-specs/specs/` is in the harness with no further line,
and `zig/specs_test.zig` fails until one of its lists says how it ends. So it
does for one added to a hidden suite, until `beside` there has its line. A spec
that fails there needs its `--must-fail` in the suite's `package.dfl` too.
