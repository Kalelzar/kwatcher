# kw-protocol

kwatcher's protocol: client registration, secrets and advisories, the
messages of the kw-ggx programs and offers to kw-asset-hub, with their wire schemas (`schema/`), which
Zettel compiles into one module per domain (`kw-cr-schema`,
`kw-secret-schema`, `kw-advisory-schema`, `kw-ggx-schema`,
`kw-asset-schema`) against kw-core's
`kw-core-schema`.

## Building

`zig build test` runs the unit tests; `zig build check` compiles without
artifacts. The schemas are compiled by `dfl`, so the build needs it: "Getting
`dfl`" in [kw-core's README](../core/README.md).

`-Dtest-client` builds kw-amqp's and kw-cron's KWSPEC test clients
(both declare the option; the build fails if one doesn't).

### Locks

`zettel.lock` holds each schema version's wire layout hash, its semantic
closure and acceptance vectors, for this package's versions and kw-core's
(the program holds both); `pkgdfl.lock` pins the std packages and names kw-core
and Zettel, lazy dependencies, without their contents. Commit both.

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
which also fails on an unlocked version. After locking a new version in kw-core,
run `zig build ztl-lock` here too: this package's lock has kw-core's as well.
`.dfl-cache/` is `dfl`'s build cache.

`dfl lock` resolves no lazy dependency, so it has no Zettel and leaves
`zettel.lock` alone (hence `ztl-lock`). `dfl check` and `dfl compiler`, which
an editor asks for its language server, take the packages beside this one. They need the `dfl` above: an older
one uses the stock compiler, which has no schema forms.
