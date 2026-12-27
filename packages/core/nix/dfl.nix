# dfl for the nix builds of kw-core and the packages that build its schemas
# (README.md, "Getting dfl"): the schema code is written by the package's
# project compiler, which `dfl compiler` builds, and kw-nix's builders have
# Zig but not dfl.
#
# `dfl` is built from `src`, flake.nix's dataflow-lisp input: the commit the
# vendor/dataflow-lisp submodule of the pinned Zettel points at, so move the
# two together. `withDfl drv` puts it on the
# PATH of a kw-nix zig derivation (mkZigBuild, mkZigCheck, mkDevShell) and
# gives dfl a global cache in the sandbox: dfl builds the project compiler
# there, with the same Zig.
{ pkgs, src }:
let
  zig = pkgs.zig_0_17; # kw-nix lib/zig-build.nix's
in
rec {
  dfl = pkgs.stdenvNoCC.mkDerivation {
    pname = "dfl";
    version = "zettel-pin";
    nativeBuildInputs = [ zig ];
    buildCommand = ''
      cp -r ${src} src
      chmod -R u+w src
      cd src
      export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global"
      export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
      export TERM=dumb NO_COLOR=1
      # Not for this machine's own CPU, Zig's default: the shared cache hands
      # the result to others, which may lack its instructions. An aarch64 dfl
      # that kalelarch built under qemu died with SIGILL on the Pis.
      zig build install -Dcpu=baseline -p "$out" -j"$NIX_BUILD_CORES"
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
