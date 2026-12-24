# kw-protocol

kwatcher's protocol: client registration, secrets and advisories, and the
messages of the kw-ggx programs, with their wire schemas (`schema/`), which
Zettel compiles into one module per domain (`kw-cr-schema`,
`kw-secret-schema`, `kw-advisory-schema`, `kw-ggx-schema`) against kw-core's
`kw-core-schema`.

## Building

`zig build test` runs the unit tests; `zig build check` compiles without
artifacts. The schemas are compiled by `dfl`, so the build needs it (below),
and kw-core and Zettel. In the kwatcher workspace those are the sibling
checkouts `../core` and `../zettel`, and no kw submodule of this package need
be initialised; a standalone checkout needs its submodules, for the schemas
`vendor/core` and `vendor/core/vendor/zettel`:

```sh
git submodule update --init vendor/core
git -C vendor/core submodule update --init vendor/zettel
```

`-Dtest-client` builds kw-amqp's and kw-cron's KWSPEC test clients
(`vendor/amqp` and `vendor/cron` declare the option); the build fails when
a kw-amqp or kw-cron it resolves doesn't declare it.

### Getting `dfl`

Zettel is a DFL package used through `dfl` only (`docs/package.md` and
`docs/migration-notes.md` of Zettel): `package.dfl` makes this checkout a DFL
package that depends on kw-core (`../core` when it has a `package.dfl`, else
`vendor/core`) and on Zettel (`../zettel`, else `vendor/core/vendor/zettel`;
a program has one package of each name), and `build.zig` runs that package's
*project compiler* (`dfl` with Zettel's extension, which `dfl compiler`
builds and names) to write the domain modules, with kw-core's schemas as a
foreign import, and to verify `zettel.lock`.

The `dfl` to use is the one Zettel pins: Zettel's submodule
`vendor/dataflow-lisp`, at the commit the Zettel in use points at. Build and
install it from there, in a standalone checkout (with the submodules above):

```sh
git -C vendor/core/vendor/zettel submodule update --init vendor/dataflow-lisp
(cd vendor/core/vendor/zettel/vendor/dataflow-lisp && zig build install -p "$HOME/.local/dfl")
```

In the kwatcher workspace the Zettel in use is `packages/zettel`; from the
umbrella's top:

```sh
git -C packages/zettel submodule update --init vendor/dataflow-lisp
(cd packages/zettel/vendor/dataflow-lisp && zig build install -p "$HOME/.local/dfl")
```

That gives `bin/dfl` beside `lib/std/` and `lib/dfl/` (the compiler's Zig
package, which project compilers are built from): keep that layout, do not
copy `dfl` out of it. Then either put `$HOME/.local/dfl/bin` on `PATH` or
pass the prefix to every build, `zig build test --search-prefix "$HOME/.local/dfl"`.
The build finds `dfl` when it runs; without it the step
`find program dfl` fails and lists where it looked. When the Zettel moves to
one whose `vendor/dataflow-lisp` points at another commit, update that
submodule and rebuild `dfl`.

The first build (or `dfl lock`) builds the project compiler, about half a
minute, and keeps it in dfl's global cache; later builds reuse it.

The nix builds (`flake.nix`) get this same `dfl` from kw-core's flake, which
builds it from its `dataflow-lisp` input, and put it on the build's `PATH`;
`nix develop` has it too.

### Locks

`zettel.lock` holds each schema version's wire layout hash, its semantic
closure and acceptance vectors, for this package's versions and kw-core's
(the program holds both); `pkgdfl.lock` pins the std packages and lists the
sibling and the vendored kw-core and Zettel as lazy dependencies, the same in
either layout. Commit both.

| Task | Command |
| --- | --- |
| lock new schema versions | `zig build ztl-lock` |
| update `pkgdfl.lock` after a change to `package.dfl` or of the `dfl` | `dfl lock` |
| verify the locks (pre-push gate): no unlocked version, no drifted layout or closure | `zig build ztl-verify` |
| compile and verify as a DFL package | `dfl build`, `dfl check` |
| republish one locked version on purpose | `zig build ztl-lock -- --zettel:relock NAME:V` |

Every build verifies `zettel.lock` (a locked version whose layout changed
fails the build), and runs `dfl compiler` (a few seconds) to check
`pkgdfl.lock` against the package files and to compile the schemas again
when Zettel's extension sources changed; `ztl-verify` is the strict check,
which also fails on an unlocked version. After moving `vendor/core`, run
`zig build ztl-lock`: it locks kw-core's new versions here too.
`.dfl-cache/` is `dfl`'s build cache.

`dfl lock` resolves no lazy dependency, so it has no Zettel and leaves
`zettel.lock` alone (hence `ztl-lock`). `dfl check` and `dfl compiler`, which
an editor asks for its language server, take the kw-core and Zettel that
`package.dfl` selects in this checkout. They need the `dfl` above: an older
one uses the stock compiler, which has no schema forms.
