# kw-auth-oidc

kwatcher's OIDC bearer-token authentication for HTTP routes: a resource
server that verifies tokens against the provider's JWKS and hands the
verified identity to handlers through DI.

## Building

`zig build test` runs the unit tests; `zig build check` compiles without
artifacts. A standalone checkout builds its vendored dependencies
(`git submodule update --init --recursive`), and kw-core's build among them
compiles kw-core's schemas with `dfl`, so the build needs it: the `dfl` that
kw-core's Zettel pins, built from Zettel's `vendor/dataflow-lisp` submodule as
`vendor/core/README.md` ("Getting `dfl`") describes.

```sh
git -C vendor/core/vendor/zettel submodule update --init vendor/dataflow-lisp
(cd vendor/core/vendor/zettel/vendor/dataflow-lisp && zig build install -p "$HOME/.local/dfl")
zig build test --search-prefix "$HOME/.local/dfl"
```

In the kwatcher workspace the same `dfl` is built from
`packages/zettel/vendor/dataflow-lisp` (`git -C packages/zettel submodule
update --init vendor/dataflow-lisp`, then `zig build install` in it).

Without it the build stops at the step `find program dfl`. CI
(`.forgejo/workflows/build.yml`) does the same.

`-Dtest-client` builds the KWSPEC test clients: kw-http-client's mounts talk
to a test harness instead of the network (kw-core's `src/utils/KWRC.md`,
"Test clients").
