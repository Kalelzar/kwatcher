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
Build it once from the dataflow-lisp archive in
`vendor/core/vendor/zettel/deps` and pass its prefix to every build:

```sh
git submodule update --init --recursive
mkdir dfl-src
tar --force-local -xzf vendor/core/vendor/zettel/deps/dataflow-lisp-*.tar.gz -C dfl-src   # --force-local: Windows git-bash only
(cd dfl-src && zig build install -p "$HOME/.local/dfl")
zig build test --search-prefix "$HOME/.local/dfl"
```

kw-core's README ("Getting `dfl`") says more. When `vendor/core` moves to a
Zettel that pins another dataflow-lisp, rebuild `dfl` from its archive. The
CI workflow (`.forgejo/workflows/build.yml`) does the same.
