# kw-protocol

kwatcher's protocol: client registration, secrets and advisories, with
their wire schemas (`schema/`), which Zettel compiles into one module per
domain (`kw-cr-schema`, `kw-secret-schema`, `kw-advisory-schema`) against
kw-core's `kw-core-schema`.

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

The `dfl` to use is the one Zettel pins (below for the vendored Zettel; in
the workspace, read `../zettel`): `vendor/core/vendor/zettel/build.zig.zon`
pins dataflow-lisp as an archive of one commit,
`vendor/core/vendor/zettel/deps/dataflow-lisp-<commit>.tar.gz` (the comment
above `.dataflow_lisp` names the full commit; for the Zettel this checkout
pins, `0a46cfa8ef95c9c20ba1ca10872344ae82539788`). Build and install it from
that archive:

```sh
mkdir dfl-src
tar --force-local -xzf vendor/core/vendor/zettel/deps/dataflow-lisp-*.tar.gz -C dfl-src   # --force-local: Windows git-bash only
cd dfl-src && zig build install -p "$HOME/.local/dfl"
```

That gives `bin/dfl` beside `lib/std/` and `lib/dfl/` (the compiler's Zig
package, which project compilers are built from): keep that layout, do not
copy `dfl` out of it. Then either put `$HOME/.local/dfl/bin` on `PATH` or
pass the prefix to every build, `zig build test --search-prefix "$HOME/.local/dfl"`.
The build finds `dfl` when it runs; without it the step
`find program dfl` fails and lists where it looked. When the Zettel moves to
one that pins another dataflow-lisp, rebuild `dfl` from its archive.

The first build (or `dfl lock`) builds the project compiler, about half a
minute, and keeps it in dfl's global cache; later builds reuse it.

The nix builds (`flake.nix`) get this same `dfl` from kw-core's flake, which
builds it from the archive of the Zettel in the `vendor/core` graft, and put
it on the build's `PATH`; `nix develop` has it too.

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
| compile and verify as a DFL package | `dfl build` |
| republish one locked version on purpose | `zig build ztl-lock -- --zettel:relock NAME:V` |

Every build verifies `zettel.lock` (a locked version whose layout changed
fails the build), and runs `dfl compiler` (a few seconds) to check
`pkgdfl.lock` against the package files and to compile the schemas again
when Zettel's extension sources changed; `ztl-verify` is the strict check,
which also fails on an unlocked version. After moving `vendor/core`, run
`zig build ztl-lock`: it locks kw-core's new versions here too.
`.dfl-cache/` is `dfl`'s build cache.

`dfl lock`, `dfl check` and `dfl compiler` run no step, so with this `dfl`
they don't see which Zettel `package.dfl` selects and use the stock compiler,
which has no schema forms: `dfl lock` leaves `zettel.lock` alone (hence
`ztl-lock`), `dfl check` reports errors in the schemas, and an editor that
asks `dfl compiler` for its language server does too. `build.zig` names the
selected dependency to `dfl compiler` itself (kw-core's `tools/zettel_compile.zig`).

`dfl build` reads every `.dfl` file of a dependency's directory: in the
workspace it reports duplicate definitions when `../core` has a `.zig-cache`
of its own, which holds copies of kw-core's schemas. `zig build` doesn't.
