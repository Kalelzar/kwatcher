# Nix

The flake builds the example application and `kwev`, checks every package, and
has `lib.mkKwApp` for applications in repos of their own.

## Outputs

| Output | What it is |
| --- | --- |
| `packages.<system>.default`, `with-ui` | the example application, without and with the introspection UI |
| `packages.<system>.kwev` | the tool, for the machine that builds it |
| `packages.<system>.kwev-cross-<arch>` | the tool to deploy: static, for the baseline CPU |
| `packages.<system>.zigDeps` | what Zig downloads, for the whole repo |
| `packages.<system>.dflCache` | the compiler for the packages' schemas, ready built |
| `legacyPackages.<system>.ci.<platform>.<package>` | `zig build check test` of one package for `x86_64`, `aarch64` or `windows` |
| `checks.<system>.<package>` | the same, for the system's own platform |
| `lib.mkKwApp` | an application's outputs |


Any machine can check any platform: the tests of the other architecture run in
QEMU, those for Windows are only compiled. A check that passed has the same
store path on every machine, so the others skip it (`passedAnywhere` in
`nix/lib/zig-build.nix`).

## How a package is built

1. **Dependencies** are read from the package's own files: every `"../<name>"` in
   `build.zig.zon` and `package.dfl` (`lib/sources.nix`). There is no list to
   maintain.
2. **Workspace:** a copy of `packages/` with the package and what it depends on, and
   nothing else. A change in another package leaves the build as it was, and the
   cache has its result.
3. **zigDeps:** Zig's downloads for all packages together, a fixed-output derivation
   whose hash is `depsHash` in `flake.nix`.
4. **dfl:** the one that Zettel pins, with the project compiler for Zettel's extension
   built once and given to every build (`lib/dfl.nix`).

## When something moves

- **A package:** nothing to do. There is one commit, and no other lock.
- **A dependency in a `build.zig.zon`:** `nix/scripts/update-deps-hash.sh --force .`.
  Without `--force` an old hash gives the old downloads, and the build fails later.
- **A submodule:** `nix flake update <input>`; for Zettel also the `rev` of
  `dataflow-lisp` in `flake.nix`, if its `vendor/dataflow-lisp` moved.
  `nix/scripts/check-pins.sh` compares all of them, and CI runs it.
- **A new submodule:** an input in `flake.nix`, its place in `grafts`
  (`lib/sources.nix`), and a line in `.gitattributes`.

## An application

The application has this repo as the submodule `vendor/kwatcher`, for plain
`zig build`, and as one flake input. Both should be at the same commit.

`build.zig.zon` names the packages in the submodule:

```zig
.kw_core = .{ .path = "vendor/kwatcher/packages/core" },
.kwatcher = .{ .path = "vendor/kwatcher/packages/runtime" },
```

`flake.nix`:

```nix
{
  inputs.kwatcher.url = "git+ssh://git@git.kalelzar.xyz/kalelzar/kwatcher.git?exportIgnore=1&ref=v2";

  outputs = { self, kwatcher }: kwatcher.lib.mkKwApp {
    inherit self;
    name = "kw-example";
    # What the application itself downloads; leave it out if that is nothing.
    depsHash = "sha256-...";
  };
}
```

`.gitattributes` has `/vendor export-ignore` (one line for each submodule, if
`vendor/` has files of the application's own).

The outputs are `packages.<system>.{default,with-ui,docs,cross-x86_64,cross-aarch64}`,
with `windows = true` also `cross-windows`, `checks.<system>.{build,test}`,
`legacyPackages.<system>.ci.{x86_64,aarch64}.test`, which any machine can run, and a
`devShells.<system>.default`. `variants.<name> = [ "-Dflag=true" ]` builds and tests the
program once more with other flags: `<name>`, `docs-<name>`, `cross-<arch>-<name>` and
`ci.<arch>.test-<name>`. Programs are built `small` unless the application says
`optimize = "fast"`, and without debug info. Deploy `cross-<arch>`, not `default`, which is built
for the CPU of the machine that builds it. The other arguments are at the top of
`lib/mk-kw-app.nix`.

To move to a new framework:

```sh
git submodule update --remote vendor/kwatcher
nix flake update kwatcher
```

`depsHash` stays as it is: it has only the application's own downloads.

A driver or an extension can live in a repo of its own. The application has it as a
submodule and passes its source in `vendorGrafts`; it has to take the framework from
the application, or the program gets two of them.
