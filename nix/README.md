# kw-nix

Shared Nix build logic for the kw-* Zig package fleet. Every package repo
(and the kwatcher umbrella) carries only a ~20-line generated `flake.nix`
stub; everything real lives here.

## How a package builds

1. **srcFlat** — the repo source with its physically-required vendor pieces
   grafted in (C vendors: sqlite3/zamqp/zstd wrapper; the `httpz` fork for
   http; `vendor/zettel` for core/protocol whose `build.zig` imports it), and every other zon
   `.path` target ensured to exist as an (empty, never-resolved) directory.
2. **workspace** — a synthetic umbrella: `.kw-workspace` marker +
   `packages/<dir>` deep-copied for the whole transitive closure (assembled
   from the dep flakes' `kw.closure` outputs). Every build therefore takes
   the same sibling-resolution path through `kwDependency` as the real
   umbrella — the recursive vendor fallback is never used.
3. **zigDeps** — a fixed-output derivation running `zig build --fetch=all`
   for the workspace; only zig's content-addressed package store (0.17:
   `<build root>/zig-pkg`) is kept, as `p/`.
   One `depsHash` per repo, maintained by TOFU
   (`scripts/update-deps-hash.sh`).
4. **build** — `zig build --system <zigDeps>/p -Doptimize=fast
   [-Dlib|-Dall|...] --prefix $out` from a writable copy of the workspace.
   Libraries install a static lib as a build proof — Zig consumers consume
   *source* via the flake `kw` output, not the .a.

Flake outputs per repo: `packages.{default,zigDeps,workspace}`,
`devShells.default` (zig 0.17.0), `checks.{build,test}`, and the non-standard
`kw = { name, dirName, srcFlat.<sys>, closure.<sys> }` consumed by dependents.

## Files

- `lib/graph.nix` — THE source of truth: dep graph, repo names, bootstrap
  layers, per-package deviations (buildFlags, grafts, mainProgram).
- `lib/zig-build.nix` — the derivation builders described above.
- `lib/mk-kw-flake.nix`, `lib/mk-kw-umbrella.nix` — flake-output assembly.
- `scripts/gen-flakes.sh <umbrella-root>` — (re)generate all stubs from
  graph.nix (preserves TOFU'd depsHash values). `--local <fleet>` variant
  emits `path:` URLs for offline pre-push testing.
- `scripts/update-deps-hash.sh [--force] [flake-ref]` — TOFU the zigDeps hash.
  Pass `--force` after bumping external zon deps: an unchanged hash would
  otherwise silently reuse the previously fetched (stale) store output.

In the umbrella repo: `nix/dev-build.sh <dir|umbrella>` (build from the local
working tree, no pushes needed), `nix/bootstrap.sh`
(one-shot idempotent lock+build+commit+push in dependency order),
`nix/update-all.sh` (fleet-wide lock refresh in dependency order).

## Conventions

- All inter-repo references are `git+ssh://git@git.kalelzar.xyz/kalelzar/...`
  (repos are private; ssh matches the submodule remotes).
- Every generated input URL carries `?exportIgnore=1`, and every repo
  carries a `.gitattributes` export-ignoring its submodule dir (`vendor`
  for packages/apps, `packages` for the umbrella). Submodule gitlinks are
  what made Nix's git fetcher produce two different narHashes for one rev
  (empty dir vs absent, depending on fetch path / cache state), breaking
  evals on any machine whose cache state differed from the locking one.
  Filtering them out of Nix's view fixes that for good; the synthetic
  workspace never needed the vendored copies. Hand-written apps ignore
  each submodule path (`vendor/core export-ignore`, ...) rather than all
  of `vendor/`, since some keep tracked prebuilt static libs there
  (kwatcher-afk-v2, kwatcher-window). Generated repos get both
  from `gen-flakes.sh`; hand-written app repos are converted once with
  `scripts/migrate-export-ignore.sh` (see its header for the rollout
  order).
- Package flakes pin no nixpkgs — this repo's flake.lock owns the only pin;
  stubs declare `inputs.<dep>.inputs.kw-nix.follows = "kw-nix"` per direct
  dep so any single evaluation uses one kw-nix/nixpkgs.
- `nixpkgs#zig_0_17` (0.17.0) everywhere; the default `zig` attr is 0.16.
- Lock skew between independently-updated repos is expected; run the
  umbrella's `nix/update-all.sh` to converge.

## Consuming (see infra repo `common/kw-registry.nix`)

The system registry maps short names to the forge, so `nix run kw-example`,
`nix shell kw-example`, `nix build kw-core#default` work anywhere the module
is enabled. In the infra flake:

```nix
inputs.kwatcher.url = "git+ssh://git@git.kalelzar.xyz/kalelzar/kwatcher.git";
# machines/<host>/apps.nix
{ inputs, pkgs, ... }: {
  environment.systemPackages = [ inputs.kwatcher.packages.${pkgs.system}.default ];
}
```
