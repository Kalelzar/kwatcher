# Findings of the phase 2a spike

Against the KWSPEC design (`design.md`) v0.4. Section numbers are the design's.
"Tested" names what shows it: a spec in `specs/`, or a unit test in
`host/kwspec/run.zig`. All of it ran on Windows 11 and on Linux (x86-64).

**In short.** The model holds: with the readings below, specs written against a
real application are short, pass repeatedly, and fail with a report that says
where and why. The design has to change in four places before 2b:

1. §6.2: say when a step completes. For a `send` it must be when the message is
   out, not when the response is in.
2. §6.3: `exactly-once` and `(count N)` must settle too.
3. §6.2: the order of effects on different channels is not the SUT's promise,
   but two `await`s in a row demand one. A form that awaits several at once is
   missing.
4. §12.1: a failure kind is missing, for more matches than wanted.

One rule the macros do not meet: a handler installed in an ordinary `let`
outlives it, unless the `let` binds `ex` again (§6.4 below).

## The semantics, item by item

### §6.2 The window rule: holds, once "completed" is defined

- **A `send` completes when its message is out.** The SUT queues its publish
  before it answers, on another connection, so the publish can arrive first.
  With the window opening at the response, `order-is-priced` failed 1 run in 20
  (`await-timeout`, the publish out of reach); opening at the send, 0 in 20.
  The spec has no way to defend itself against the first reading.
- **An `await` completes at the record that made it hold.** What came after
  that record is the next `await`'s, even if it was already buffered.
  Otherwise the result depends on how fast the harness reads. For
  `exactly-once` and `(count N)` it is the last match, not the end of the
  settling. For `none` it is the moment it settled.
- **The next `on` also reaches the record the `await` matched.** §6.2 wants
  this ("a later `on` may still handle a record an `await` matched") but the
  rule alone forbids it, as that record came before the step completed.
- **`check`, `on` and `closed` are not steps.** They move no window. The design
  says "every body form"; read literally, a `check` between a `send` and an
  `await` would lose the publish.
- **Unsolved: effects on two channels.** `(await A) (await B)` fails when B
  arrives before A, though the SUT promises no order. None of the spike's specs
  needs both, but any order that publishes and calls would. Nesting does not
  help. 2b should add `(await-all (QUANTIFIER ...) ...)`, or keep a window per
  channel; the first keeps the rule simple.

Tested: `each-await-has-its-window`; unit tests "an await sees what came
after…", "an on reaches…".

### §6.3 Settling: quiet periods work, and more forms need them

- `none` and the end of a spec settle after 500 ms with no record in the
  spec's traces, on the test clients or in the KWEV log. No flakes seen: every
  positive spec ran at least 3 times on each system, and 15 at a time in
  parallel on Windows.
- **`exactly-once` and `(count N)` settle too.** Decided at the first match,
  `exactly-once` is `some`: a duplicate that comes 1 ms later goes unnoticed.
- **Cost:** 500 ms for each such `await` and for the end of the spec. A spec
  takes 1 to 2.5 s here, about 1 s of it the SUT's start. Exact settling (Q2,
  in-flight counts) would pay for itself with generated cases (§7.4).
- **A `:timeout` shorter than the quiet period shortens it**, or `none` could
  never hold under one. The design does not say.
- A window that never settles is an `await-timeout` which says so.

Tested: `upstream-failure-is-502` (`none`), `tick-publishes-one-heartbeat`;
unit tests "exactly-once and count refuse one more…", "none holds once…".

### §6.4 Handlers: hold, but not in the body of an ordinary `let`

- First installed, first tried; a sequence advances per match, and its last
  response repeats (`upstream-recovers`).
- **A handler ends with the innermost `kwspec:body`, `send` or `await` around
  it** (`a-handler-ends-with-its-body`). The macros give each of these bodies
  its own `ex`, with the handlers in force; `on` sets the nearest `ex`.
- **DFL's own forms do not end a handler.** An `on` in the body of a plain
  `let` stays active after it, until the kwspec body around the `let` ends:
  the next order is still answered. `when` and `foreach` do the same (all
  three tried). §6.4 says "enclosing body" and §4.4 lists `let` as a body
  form, so this falls short of the design. The macros cannot fix it: `let` is
  DFL's, and `on` does not see what is around it.
- **Workaround:** bind `ex` again in the `let`,
  `(let ((ex kwspec:executor ex) ...) ...)`
  (`a-handler-ends-with-its-let`). A `(kwspec:body ...)` around the forms
  works too (tried).
- An `on` reaches what is already buffered in its window (unit test
  "handlers: the first installed…").
- **An `on` sees records of every trace**, unlike `await` and `closed`. A
  request the SUT makes at startup belongs to no trace of the spec, and would
  otherwise hang the SUT.
- **Handlers run only while a form waits** (`send`, `await`, the end). Between
  forms the SUT's request waits; as a `check` takes no time, nothing noticed.
- §14.2's "handlers outlive the `use`" is not covered. With lexical scoping the
  used spec would have to return its handlers; the extension can do that.

### §6.5 Synchronous channels: hold

- `send` blocks, handlers answer meanwhile, and an unanswered request stays
  buffered and is named in the report with the time it waited (`blocked`):

  ```
  spec blocked: failed: blocked-send
  at specs/failing.dfl:46: (send public (kwspec:specs:orders:order "mug" 3))
    no response in 10000 ms
    http-client request GET http://upstream.test/price?item=mug waited 9502 ms with no handler
  ```
- **"A matching `on` appears after this `send`" is not possible with macros**:
  a form does not see its siblings. The extension does.
- A SUT whose own timeout is shorter than the harness's 10 s gives up first
  (kw-http-client's default is 30 s, the example config of `kwspec-sut` has
  5 s). A forgotten `on` then shows as a wrong status, not as `blocked-send`.
  A failing `check` should name the unanswered requests as well; the spike's
  does not.
- AMQP is asynchronous to a spec: the harness confirms each call as it reads
  it. Only publishes are records of the channel; opening a channel or
  declaring a queue is the driver's own talk, and `closed amqp` would always
  fail with it.

### §6.6 Trace scoping: holds

- Each `send` and each tick starts its own synthetic root
  (`CorrelationID.newSyntheticRoot`), known before it is sent. The trace
  survived every hop of the SUT: request, upstream call, publish, tick.
- `await` and `closed` see the spec's traces and records with no correlation.
  A spec that has sent nothing sees everything (§6.7).
- `closed` works as designed (`unmatched-request`; `order-is-priced` closes two
  channels). The run-time error for a channel whose records carry no
  correlation is not implemented: no driver of the spike has one.
- §6.9's invariant 2, "no record in a synthetic trace is uncorrelated", cannot
  be checked as written: an uncorrelated record is in no trace. It should say
  that no record *in the window* is uncorrelated.
- Sharing one SUT between cases (§7.4) is not tried.

Tested also: unit test "once the spec has a trace…".

### The rest of what the spike covers

- **§5.4 `inject`** and **§5.5 the live KWEV tail** work as they are. The
  spike uses the tail for settling and for a crash's last record.
- **§8.4 backpressure:** the harness keeps every record for the report, up to
  64 MiB, then fails with `harness-backpressure`. Unit-tested only.
- **§12.1 kinds:** `none` with a match, or `exactly-once` with two, is neither
  a timeout nor any other kind listed. The spike calls it `await-violation`.
- **§12.3 closest candidate** needs power-assert. The spike lists the other
  records of the channel instead, which was enough to find every mistake made
  while writing it.
- **§12.5 crash:** works, at startup too. The last KWEV record is only as good
  as the SUT's flushing: a SUT killed at once has an empty log.
- **A killed harness leaves its SUT running**, and its directory. The SUT does
  not end when the control channel closes. Best fixed in kw-runtime, for the
  test-client build: end of the control stream means exit.

## Friction with DFL and pkgdfl

None blocked the spike. DFL has closed most of them since; the card named is
dataflow-lisp's, and the workaround is gone from this package.

| Gap | The spike's workaround | Now |
|---|---|---|
| A macro cannot ask where its call is | a step wrote `"FILE:LINE"` into a copy of the specs, which was compiled | resolved (t_b0a26c5c): `(dfull:location FORM)`. The macros are `(declare (transparent))`, or a form in the body of another would be placed at the outer one |
| pkgdfl asks a `zig` dependency for its module with `b.dependency(NAME, .{})`. kw-kwev asks for kw-core with arguments, so naming both gives kw-core twice: `file exists in modules 'kw-core' and 'kw-core0'` | the package `zig/` asked for both with the same arguments, chose between sibling and `vendor/`, and gave their modules on | resolved (t_027072e2): `:args` on a `zig` dependency, and the build's target and optimize always. `package.dfl` has the lazy pairs. A step may look only at paths of artifacts and lazy dependencies, so the marker `../../.kw-workspace`, which kw-kwev's own choice also asks for, is declared as a lazy dependency that nothing compiles |
| A step may open only paths that are literals in it: not through a function, nor from a directory's listing | the same six lines for each spec file | resolved (t_85e1957e): `(std:fs:within ROOT string)`. No step here needs it any more |
| On Windows a step may compile a directory that is no artifact; on Linux, sandboxed, it is refused | the step's output was declared an artifact | resolved (t_def42268): refused on both |
| `concat` of strings has no run-time code: a function using it is a warning at its definition and a `@compileError` where it is called | `format` | resolved (t_eef95c2e): `concat` has run-time code |
| No `ignorable`. §4.7 wants an unused `raw` or `it` to be no error, and a macro cannot tell use from a nested form's own binding | the expansion passed each to a function that does nothing | resolved (t_3fa4e25d): `(declare (ignorable x))` |
| A `cond` with no `#t` clause traps when none is taken, with only a warning | `(#t nil)` | resolved (t_8e76e716): it is nil |
| An extern keeps nothing it is given, so the host cannot hold a handler | handlers live in DFL; each call that waits is given a function that runs them | still applies, and is fine as it is; the design should say so |
| A docstring cannot be read by the program | `specs/main.dfl` repeats each | still applies: the extension's registry (2b) replaces it |
| The host file's structs and closures come as `anytype` | conversions in `host.zig` | still applies: no card |

What worked without friction: host files with several Zig files, `json:decode`
of plain structs, generic functions, purity. A predicate that reaches `io` is
refused with its witness (`test/ext-fixtures/refused/impure-predicate-defun.dfl`); besides
`effect_outside_bound` the checker reports the same mistake twice more, as the
lambda's effect and as its error.

## What 2b should change

Each item, and where it landed in 2b. The specs named are in
`test/sut-specs/specs/`, the cards' deltas in [delta/](delta/).

1. **Settle the four points at the top in the design** first; they change what
   specs mean.
   - Landed: design v0.5 has all four ("Changes from 0.4"). `await-all` is
     2B-A2 (`order-effects-in-any-order`).
2. **The extension sees the whole spec.** Use it for: places, the note about a
   later `on`, `raw` and `it` bound only where used, handlers that end with
   every enclosing body, `let` included (§6.4 should say which forms count),
   and that outlive a `use`, the registry and `main` (half of
   `specs/main.dfl` is bookkeeping).
   - Places: a form's needed no extension, `(dfull:location FORM)` gives it
     (before 2b, see the friction table); the `defspec`'s own line is 2B-B2's.
   - A later `on`: 2B-B3 (`late-handler`), narrowed by 2B-B4.
   - `raw` and `it`: no extension either, `(declare (ignorable ...))` (before
     2b).
   - Handlers that end with every enclosing body: 2B-B4
     (`a-handler-ends-with-its-let`, without the workaround of §6.4).
   - Handlers that outlive a `use`: 2B-B5 (`used-handlers-last-to-the-end`).
   - The registry and `main`: 2B-B2. `specs/main.dfl` is gone.
3. **Keep the split between DFL and host.** Matching, handlers and `check` in
   DFL, everything with a clock or a file descriptor in Zig: 13 unit tests
   cover the semantics with no SUT, in under a second.
   - Kept. What 2b added at compile time is the extension, `ext/kwspec/`; the
     host Zig has 48 `test` blocks, which `dfl test` runs with no SUT.
4. **`check` computes its operands a second time** to show them. That is sound,
   as they are pure, but power-assert should bind them once.
   - Landed: 2B-R2, on 2B-R1's `diff` (`wrong-total`, `wrong-order`).
5. **Payload types for `await` in the predicate's position** (`(exactly-once
   amqp priced-order PRED)`) read well. A record that does not decode counts
   as no match; the report should say so.
   - Landed: 2B-A1 (`undecodable`).
6. **CONFIG values are JSON text** here. The extension should take DFL values.
   - Landed: 2B-B2, with `std:json:encode` (2B-K0's `dfl`):
     `specs/suite.dfl`, `unmatched-request`.

## Not covered

Everything the card leaves out (`acked`, `reply`, faults, passthrough,
contracts, generators), macOS, cross builds, §6.9's invariants other than
"did not crash", and the trace tree (§12.4). `--seed` is only reported.
