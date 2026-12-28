# dfl, the compiler that the packages' builds run on their schemas: the one that
# Zettel pins, from the flake input `dataflow-lisp`.
#
# For a package with schemas dfl first builds a project compiler, itself with
# Zettel's extension linked in. That takes minutes on one core, and every build
# here starts with an empty cache, so `cache` has it ready.
{ pkgs, zig, dataflow-lisp, zettel }:
let
  # The Zig that dfl is told to use. A project compiler is kept under a key that
  # holds what `zig env` says, among it the version of the machine's kernel and a
  # path relative to the current folder, and it is built for the machine's CPU: one
  # from the cache would be found nowhere else, or would crash there. So `env` says
  # the same everywhere here, and the CPU is the baseline.
  zigForDfl = pkgs.writeShellScriptBin "zig" ''
    if [ "''${1:-}" = env ]; then
      ${zig}/bin/zig env | ${pkgs.gnused}/bin/sed -E \
        -e "s|(\.zig_exe = )\"[^\"]*\"|\1\"$0\"|" \
        -e 's|(\.lib_dir = )"[^"]*"|\1"${zig}/lib"|' \
        -e 's|(\.target = )"[^"]*"|\1"${pkgs.stdenv.hostPlatform.system}-baseline"|'
      exit
    fi
    if [ "''${1:-}" = build ]; then
      previous=
      for arg in "$@"; do
        if [ "$previous" = --build-file ] && ${pkgs.gnugrep}/bin/grep -qs addProjectCompiler "$arg"; then
          exec ${zig}/bin/zig "$@" -Dcpu=baseline
        fi
        previous="$arg"
      done
    fi
    exec ${zig}/bin/zig "$@"
  '';
in
rec {
  stock = pkgs.stdenvNoCC.mkDerivation {
    pname = "dfl";
    version = "zettel-pin";
    nativeBuildInputs = [ zig ];
    # The baseline CPU here too, for the same reason.
    buildCommand = ''
      cp -r ${dataflow-lisp} src
      chmod -R u+w src
      cd src
      export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global"
      export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
      export TERM=dumb NO_COLOR=1
      zig build install -Dcpu=baseline -p "$out" -j"$NIX_BUILD_CORES"
    '';
  };

  # The builds' dfl: stock, with zigForDfl for whatever Zig it is given.
  dfl = pkgs.writeShellScriptBin "dfl" ''
    args=()
    while [ $# -gt 0 ]; do
      if [ "$1" = --zig ] && [ $# -gt 1 ]; then
        args+=(--zig ${zigForDfl}/bin/zig)
        shift 2
      else
        args+=("$1")
        shift
      fi
    done
    exec ${stock}/bin/dfl "''${args[@]}"
  '';

  # A global cache of dfl's with the project compiler for Zettel's extension,
  # got by locking a package that depends on Zettel and has nothing else.
  cache = pkgs.runCommand "dfl-zettel-cache" { nativeBuildInputs = [ zig ]; } ''
    mkdir -p ws/seed/schema
    cp -r ${zettel} ws/zettel
    cp ${./dfl-seed.dfl} ws/seed/package.dfl
    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global" DFL_GLOBAL_CACHE_DIR="$out"
    export TERM=dumb NO_COLOR=1
    cd ws/seed
    ${dfl}/bin/dfl lock --zig zig
    rm -rf "$out/zig" "$out/tmp"
    ls "$out"/compiler/*/bin/dfl
  '';
}
