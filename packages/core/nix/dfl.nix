# dfl for the nix builds of kw-core and the packages that build its schemas
# (README.md, "Getting dfl"): the schema code is written by the package's
# project compiler, which `dfl compiler` builds, and kw-nix's builders have
# Zig but not dfl.
#
# `dfl` is built from the dataflow-lisp archive vendor/zettel pins
# (vendor/zettel/deps/dataflow-lisp-*.tar.gz), as README.md says to, so it
# moves with the Zettel that srcFlat grafts. `withDfl drv` puts it on the
# PATH of a kw-nix zig derivation (mkZigBuild, mkZigCheck, mkDevShell) and
# gives dfl a global cache in the sandbox: dfl builds the project compiler
# there, with the same Zig.
{ pkgs, srcFlat }:
let
  zig = pkgs.zig_0_17; # kw-nix lib/zig-build.nix's
in
rec {
  dfl = pkgs.stdenvNoCC.mkDerivation {
    pname = "dfl";
    version = "zettel-pin";
    nativeBuildInputs = [ zig ];
    buildCommand = ''
      archives=(${srcFlat}/vendor/zettel/deps/dataflow-lisp-*.tar.gz)
      if [ "''${#archives[@]}" -ne 1 ] || [ ! -f "''${archives[0]}" ]; then
        echo "expected one dataflow-lisp archive in vendor/zettel/deps, found: ''${archives[*]}" >&2
        exit 1
      fi
      mkdir src
      tar -xzf "''${archives[0]}" -C src
      cd src
      export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global"
      export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
      export TERM=dumb NO_COLOR=1
      zig build install -p "$out" -j"$NIX_BUILD_CORES"
    '';
  };

  withDfl = drv: drv.overrideAttrs (old: {
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ dfl ];
  } // pkgs.lib.optionalAttrs (old ? buildCommand) {
    buildCommand = ''
      export DFL_GLOBAL_CACHE_DIR="$TMPDIR/dfl-global"
    '' + old.buildCommand;
  });
}
