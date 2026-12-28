# kw-cron

kwatcher's cron driver: routes on cron schedules, and `once`/`after` jobs
an app schedules at run time.

## Building

`zig build test` runs the unit tests (in both builds: production and
`-Dtest-client`, the KWSPEC test client of `src/harness.zig`), and, when
this checkout is the root package, the test-client app tests
(`src/app_test.zig`); `zig build check` compiles without artifacts.

The build needs `dfl` for kw-core's schemas: "Getting `dfl`" in
[kw-core's README](../core/README.md). Without it the step `find program dfl`
fails.
