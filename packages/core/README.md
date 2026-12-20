# kw-core

kwatcher's core library: the dependency container, drivers, events and the
core wire schemas (`schema/`), which Zettel compiles into the
`kw-core-schema` module.

## Building

`zig build test` runs the unit tests; `zig build check` compiles without
artifacts. The schemas are compiled by `dfl`, so the build needs it (below).

### Getting `dfl`

Zettel is a DFL package used through `dfl` only (`vendor/zettel`,
`docs/package.md` and `docs/migration-notes.md` there): `package.dfl` makes
this checkout a DFL package that depends on it, and `build.zig` runs that
package's *project compiler* (`dfl` with Zettel's extension, which
`dfl compiler` builds and names) to write `kw-core-schema` and to verify
`zettel.lock`.

The `dfl` to use is the one Zettel pins: `vendor/zettel/build.zig.zon` pins
dataflow-lisp as an archive of one commit, `vendor/zettel/deps/dataflow-lisp-<commit>.tar.gz`
(the comment above `.dataflow_lisp` names the full commit; for the Zettel this
checkout pins, `b6cc432ec79adccc80e2813aa6ae1a97c9588b46`). Build and install it
from that archive:

```sh
git submodule update --init vendor/zettel
mkdir dfl-src
tar --force-local -xzf vendor/zettel/deps/dataflow-lisp-*.tar.gz -C dfl-src   # --force-local: Windows git-bash only
cd dfl-src && zig build install -p "$HOME/.local/dfl"
```

That gives `bin/dfl` beside `lib/std/` and `lib/dfl/` (the compiler's Zig
package, which project compilers are built from): keep that layout, do not
copy `dfl` out of it. Then either put `$HOME/.local/dfl/bin` on `PATH` or
pass the prefix to every build, `zig build test --search-prefix "$HOME/.local/dfl"`.
The build finds `dfl` when it runs; without it the step
`find program dfl` fails and lists where it looked. When `vendor/zettel` moves
to a Zettel that pins another dataflow-lisp, rebuild `dfl` from its archive.

The first build (or `dfl lock`) builds the project compiler, about half a
minute, and keeps it in dfl's global cache; later builds reuse it.

The nix builds (`flake.nix`) build this same `dfl` from the archive of the
Zettel they graft into `vendor/zettel` (`nix/dfl.nix`) and put it on the
build's `PATH`; `nix develop` has it too.

### Locks

`zettel.lock` holds each schema version's wire layout hash, its semantic
closure and acceptance vectors; `pkgdfl.lock` pins the packages and the
extension (`dfl lock` writes both; commit them).

| Task | Command |
| --- | --- |
| lock new schema versions | `dfl lock` |
| verify the locks (pre-push gate): no unlocked version, no drifted layout or closure | `zig build ztl-verify` |
| compile and verify as a DFL package | `dfl build`, `dfl check` |
| republish one locked version on purpose | `$(dfl compiler) --check --root kwatcher:core schema --zettel:lockfile zettel.lock --zettel:relock NAME:V` |

Every build verifies `zettel.lock` (a locked version whose layout changed
fails the build), and runs `dfl compiler` (a second or a few) to check
`pkgdfl.lock` against the package files, Zettel's extension sources included,
as `dfl build` does; `ztl-verify` is the strict check, which also fails on an
unlocked version. `.dfl-cache/` is `dfl`'s build cache.
