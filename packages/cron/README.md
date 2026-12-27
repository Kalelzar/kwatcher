# kw-cron

kwatcher's cron driver: routes on cron schedules, and `once`/`after` jobs
an app schedules at run time.

## Building

`zig build test` runs the unit tests (in both builds: production and
`-Dtest-client`, the KWSPEC test client of `src/harness.zig`), and, when
this checkout is the root package, the test-client app tests
(`src/app_test.zig`); `zig build check` compiles without artifacts.

kw-core (`vendor/core`) is a DFL package: its build runs `dfl`, the one
kw-core's Zettel pins, and without it the step `find program dfl` fails.
Build it once from Zettel's `vendor/dataflow-lisp` submodule and pass its
prefix to every build:

```sh
git submodule update --init --recursive
git -C vendor/core/vendor/zettel submodule update --init vendor/dataflow-lisp
(cd vendor/core/vendor/zettel/vendor/dataflow-lisp && zig build install -p "$HOME/.local/dfl")
zig build test --search-prefix "$HOME/.local/dfl"
```

In the kwatcher workspace the same `dfl` is built from
`packages/zettel/vendor/dataflow-lisp` (`git -C packages/zettel submodule
update --init vendor/dataflow-lisp`, then `zig build install` in it).

kw-core's README ("Getting `dfl`") says more. When `vendor/core` moves to a
Zettel whose `vendor/dataflow-lisp` points at another commit, update that
submodule and rebuild `dfl`. The
CI workflow (`.forgejo/workflows/build.yml`) does the same.
