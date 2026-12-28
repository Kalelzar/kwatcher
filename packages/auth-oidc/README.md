# kw-auth-oidc

kwatcher's OIDC bearer-token authentication for HTTP routes: a resource
server that verifies tokens against the provider's JWKS and hands the
verified identity to handlers through DI.

## Building

`zig build test` runs the unit tests; `zig build check` compiles without
artifacts.

The build needs `dfl` for kw-core's schemas: "Getting `dfl`" in
[kw-core's README](../core/README.md). Without it the step `find program dfl`
fails.

`-Dtest-client` builds the KWSPEC test clients: kw-http-client's mounts talk
to a test harness instead of the network (kw-core's `src/utils/KWRC.md`,
"Test clients").
