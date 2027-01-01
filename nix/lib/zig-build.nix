# Low-level builders shared by framework.nix and mk-kw-app.nix.
#
# Each build gets a workspace of its own: packages/ with the packages that it
# depends on and no others, side by side as in the repo.
# Trees are always deep-copied, never symlinked: `..` through a symlink
# resolves into /nix/store and breaks sibling lookups.
{ pkgs, dataflow-lisp, zettel }:
let
  lib = pkgs.lib;
  zig = pkgs.zig_0_17;

  # The packages' schemas are compiled with it.
  dflPin = import ./dfl.nix { inherit pkgs zig dataflow-lisp zettel; };
  inherit (dflPin) dfl;

  # zig compiles its build driver (the "maker") into the global cache the
  # first time `zig build` runs — about a minute of CPU — and every
  # derivation here starts from an empty $TMPDIR cache, so each fetch, build
  # and check paid that again. Warm a cache once, in a throwaway project,
  # and seed every sandbox from it. The cache is relocatable: entries key on
  # the zig lib path (a stable /nix/store path) and file contents, never on
  # the cache directory itself. Both optimize modes the builders use are
  # exercised so compiler_rt and friends for the native target land in the
  # seed as well. The maker is compiled for the build host's CPU; on a host
  # with different features zig's manifest misses and recompiles, so sharing
  # this through a binary cache is safe, merely slower there.
  zigMakerCache = pkgs.runCommand "zig-${zig.version}-maker-cache"
    { nativeBuildInputs = [ zig ]; }
    ''
      mkdir -p proj/src && cd proj
      cat > build.zig.zon <<'ZON'
      .{
          .name = .probe,
          .version = "0.0.0",
          .fingerprint = 0xd75e6f2ab9e31185,
          .minimum_zig_version = "${zig.version}",
          .dependencies = .{},
          .paths = .{ "build.zig", "build.zig.zon", "src" },
      }
      ZON
      cat > build.zig <<'ZIG'
      const std = @import("std");
      pub fn build(b: *std.Build) void {
          const target = b.standardTargetOptions(.{});
          const optimize = b.standardOptimizeOption(.{});
          const mod = b.createModule(.{
              .root_source_file = b.path("src/main.zig"),
              .target = target,
              .optimize = optimize,
          });
          b.installArtifact(b.addExecutable(.{ .name = "probe", .root_module = mod }));
          b.step("test", "").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
      }
      ZIG
      cat > src/main.zig <<'ZIG'
      const std = @import("std");
      pub fn main() void {}
      test "probe" {
          try std.testing.expect(true);
      }
      ZIG
      export ZIG_GLOBAL_CACHE_DIR="$out"
      export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
      export TERM=dumb NO_COLOR=1
      zig build -Doptimize=fast --prefix "$TMPDIR/probe-out"
      zig build test
      rm -rf "$out/tmp"
    '';

  zigEnv = ''
    cp -r ${zigMakerCache} "$TMPDIR/zig-global"
    chmod -R u+w "$TMPDIR/zig-global"
    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global"
    export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
    # Nix runs builders under a pty, so zig thinks it has an interactive
    # terminal and animates its progress tree — which turns build logs into
    # walls of blank/escape-code lines. A dumb terminal disables the
    # animation; NO_COLOR keeps error trees to plain ASCII.
    export TERM=dumb
    export NO_COLOR=1
  '';

  # For what compiles, not for the downloads: dfl's cache with the project
  # compiler ready in it.
  dflEnv = ''
    cp -r ${dflPin.cache} "$TMPDIR/dfl-global"
    chmod -R u+w "$TMPDIR/dfl-global"
    export DFL_GLOBAL_CACHE_DIR="$TMPDIR/dfl-global"
  '';

  unpackWorkspace = workspace: relPath: ''
    cp -r ${workspace} ws
    chmod -R u+w ws
    cd ws/${relPath}
    ${zigEnv}
  '';
in
rec {
  inherit zig dfl;
  dflCache = dflPin.cache;

  # Copy a repo source, graft vendored sources into it, and make sure every
  # non-sibling zon path-dep target at least exists: zig tolerates an empty
  # directory for a dependency that is never b.dependency()'d, but the entry
  # must not point at nothing. Sibling (../) entries resolve against the
  # workspace, not this tree, and are left alone.
  mkSrcFlat = { name, src, vendorGrafts ? { } }:
    pkgs.runCommandLocal "${name}-src" { } ''
      cp -r ${src} $out
      chmod -R u+w $out
      # Flake files are irrelevant to the zig build; stripping them keeps
      # lock-bump churn in a repo from invalidating its dependents' builds.
      rm -f $out/flake.nix $out/flake.lock
      # Local build artifacts only reach us through path: sources (dev-build
      # fleets); zig-pkg/ in particular is 0.17's package store and would
      # pre-seed the zig-deps fetch, making its hash depend on the host.
      rm -rf $out/zig-pkg $out/.zig-cache $out/zig-out
      ${lib.concatStrings (lib.mapAttrsToList (path: graft: ''
        rm -rf "$out"/${lib.escapeShellArg path}
        mkdir -p "$(dirname "$out"/${lib.escapeShellArg path})"
        cp -r ${graft} "$out"/${lib.escapeShellArg path}
        chmod -R u+w "$out"/${lib.escapeShellArg path}
      '') vendorGrafts)}
      if [ -f "$out/build.zig.zon" ]; then
        paths="$(grep -o '\.path *= *"[^"]*"' "$out/build.zig.zon" | sed 's/^[^"]*"//; s/"$//' || true)"
        for p in $paths; do
          case "$p" in
            ..*|/*) ;;
            *) mkdir -p "$out/$p" ;;
          esac
        done
      fi
    '';

  # closure: package name -> its source, for everything the build depends on.
  # root: what lies around the packages (an application), if anything. Only the
  # closure's own folders are replaced in it, never packagesDir wholesale.
  mkWorkspace = { name, closure, root ? null, packagesDir ? "packages" }:
    pkgs.runCommandLocal "${name}-workspace" { } ''
      ${if root == null then "mkdir $out" else "cp -r ${root} $out; chmod -R u+w $out"}
      mkdir -p $out/${packagesDir}
      ${lib.concatStrings (lib.mapAttrsToList (dir: src: ''
        rm -rf $out/${packagesDir}/${dir}
        cp -r ${src} $out/${packagesDir}/${dir}
      '') closure)}
    '';

  # Prefetched external zig dependencies for the whole workspace, as a
  # fixed-output derivation: `zig build --fetch=all` resolves the entire tree
  # (including externals of transitive sibling packages, lazy ones too — in
  # --system mode a missing lazy dep is a hard error) into the package store,
  # and only that content-addressed store is kept as $out/p.
  # Since 0.17 the store is no longer $ZIG_GLOBAL_CACHE_DIR/p but
  # <build root>/zig-pkg (overridable with --pkg-dir / ZIG_LOCAL_PKG_DIR).
  # Consumed with `zig build --system <out>/p`, which forbids any fetching.
  emptyZigDeps = pkgs.runCommandLocal "zig-deps-empty" { } "mkdir -p $out/p";

  # The zig version is part of the derivation name on purpose: a FOD's store
  # path is a function of (name, hash) only, so after a toolchain bump an
  # unchanged depsHash would silently resolve to the previous toolchain's
  # already-built output instead of re-running the fetch.
  mkZigDeps = { name, workspace, relPaths, depsHash }:
    if depsHash == null then emptyZigDeps
    else
      pkgs.stdenvNoCC.mkDerivation {
        name = "${name}-zig-deps-${zig.version}";
        nativeBuildInputs = [ zig ];
        outputHashAlgo = "sha256";
        outputHashMode = "recursive";
        outputHash = depsHash;
        dontFixup = true;
        SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
        buildCommand = ''
          ${unpackWorkspace workspace "."}
          top="$PWD"
          mkdir -p $out/p
          for dir in ${lib.escapeShellArgs relPaths}; do
            cd "$top/$dir"
            zig build --fetch=all
            if [ -d zig-pkg ]; then
              cp -rn zig-pkg/. "$out/p/"
            fi
          done
        '';
      };

  # Several of them as one. Zig names a download by its hash, so the same name
  # in two is the same package.
  joinZigDeps = name: all: pkgs.runCommandLocal "${name}-zig-deps-all" { } ''
    mkdir -p $out/p
    for deps in ${toString all}; do
      cp -rn "$deps/p/." $out/p/
      chmod u+w $out/p
    done
  '';

  # --system must be given a RELATIVE directory: 0.17 resolves a fetched
  # package's own path dependencies (zmpl's ./vendor/zmd, ./vendor/zul) by
  # joining them onto the package store path and then rejects the result if
  # it is absolute ("expected path relative to build root; found absolute
  # path"). So the prefetched store is staged into the build root as
  # zig-pkg/ — 0.17's default store location — and referenced relatively.
  # Copied, not symlinked: `..` through a symlink would resolve into the
  # store.
  stageZigDeps = zigDeps: ''
    rm -rf zig-pkg
    cp -r ${zigDeps}/p zig-pkg
    chmod -R u+w zig-pkg
  '';

  # -D flags that are passed only when the package declares the option. Zig
  # fails hard on an undeclared -D, and fleet-wide toggles like -Dmetrics
  # aren't declared by every package.
  declaredFlags = flags: ''
    optionalFlags=()
    ${lib.optionalString (flags != [ ]) ''
      # `zig build -h` lists declared options as "  -D<name>=[<type>]".
      # The compiled build runner is cached, so the real build reuses it.
      help="$(zig build --system zig-pkg -h)"
      for flag in ${lib.escapeShellArgs flags}; do
        if grep -q -- "^  ''${flag%%=*}=\[" <<<"$help"; then
          optionalFlags+=("$flag")
        else
          echo "note: not passing $flag (option not declared by this package)"
        fi
      done
    ''}
  '';

  # What the docs generator writes for an application, in $out/docgen: the
  # documents, and the manifest that is compiled into the program. It is the same
  # for every target, so the builds of all of them can take it from here (`docs`
  # of mkZigBuild). Empty for an application without a generator.
  mkZigDocs = { pname, version, workspace, relPath, zigDeps, optimize ? "fast", buildFlags ? [ ], optionalBuildFlags ? [ ] }:
    pkgs.stdenvNoCC.mkDerivation {
      inherit pname version;
      nativeBuildInputs = [ zig dfl ];
      # With the flags of the builds, the mode too, since options can default to
      # what goes with it. The generator is always built in debug.
      buildCommand = ''
        ${unpackWorkspace workspace relPath}
        ${dflEnv}
        ${stageZigDeps zigDeps}
        mkdir -p $out
        steps="$(zig build --system zig-pkg -l)"
        if grep -qE "^  docgen( |$)" <<<"$steps"; then
          ${declaredFlags optionalBuildFlags}
          zig build docgen --system zig-pkg \
            -Doptimize=${optimize} \
            ${lib.escapeShellArgs buildFlags} \
            "''${optionalFlags[@]}" \
            --prefix "$out" --summary all -j"$NIX_BUILD_CORES"
          test -s "$out/docgen/manifest.zig"
        fi
      '';
    };

  mkZigBuild =
    { pname
    , version
    , workspace
    , relPath
    , zigDeps
    , buildFlags ? [ ]
    , optionalBuildFlags ? [ ]   # see declaredFlags
    , optimize ? "fast"
    , docs ? null                # mkZigDocs with the same flags; null to generate them here
    , mainProgram ? null
    , description ? null
    }:
    pkgs.stdenvNoCC.mkDerivation {
      inherit pname version;
      # llvm-strip rather than binutils' strip: it handles every target the
      # cross-<arch> outputs are built for, where the host strip silently
      # left foreign-arch binaries unstripped.
      nativeBuildInputs = [ zig dfl pkgs.llvmPackages.bintools-unwrapped ];
      buildCommand = ''
        ${unpackWorkspace workspace relPath}
        ${dflEnv}
        ${stageZigDeps zigDeps}
        ${declaredFlags optionalBuildFlags}
        ${lib.optionalString (docs != null) ''
          if [ -d ${docs}/docgen ]; then optionalFlags+=("-Dgenerated-docs=${docs}/docgen"); fi
        ''}
        zig build --system zig-pkg \
          -Doptimize=${optimize} \
          ${lib.escapeShellArgs buildFlags} \
          "''${optionalFlags[@]}" \
          --prefix "$out" --summary all -j"$NIX_BUILD_CORES"
        mkdir -p $out
        # buildCommand bypasses the stdenv fixup phase, so nothing strips
        # for us — and zig keeps full debug info in ReleaseFast (the
        # umbrella even forces dwarf64). Strip installed executables only;
        # static libs in $out/lib keep their symbol tables for linking.
        if [ -d "$out/bin" ]; then
          for f in "$out"/bin/*; do
            [ -f "$f" ] && [ ! -L "$f" ] && llvm-strip "$f" || true
          done
        fi
      '';
      meta = lib.optionalAttrs (description != null) { inherit description; }
        // lib.optionalAttrs (mainProgram != null) { inherit mainProgram; };
    };

  # `check` (which includes the formatting) and `test`, those that it has.
  # platform: null for this machine as it is, or one of x86_64, aarch64 (both
  # Linux) and windows. Any machine can check each of them: the tests of the
  # other architecture run in QEMU, those for Windows are only compiled.
  # large: compiling one of its programs takes over 2 GB. Several at once get a
  # Pi's nix-daemon to its memory limit, where they crawl for hours instead of
  # failing. One for every 6 GB of the machine then.
  mkZigCheck = { pname, version, workspace, relPath, zigDeps, buildFlags ? [ ], platform ? null, large ? false, tools ? [ ] }:
    let
      windows = platform == "windows";
      foreign = platform != null && !windows && platform != pkgs.stdenv.hostPlatform.parsed.cpu.name;
      flags = lib.optionalString (platform != null)
        (if windows then " -Dtarget=x86_64-windows" else " -Dtarget=${platform}-linux-musl")
      + lib.optionalString foreign " -fqemu"
      + lib.concatMapStrings (flag: " ${lib.escapeShellArg flag}") buildFlags;
    in
    pkgs.stdenvNoCC.mkDerivation {
      pname = "${pname}-test" + lib.optionalString (platform != null) "-${platform}";
      inherit version;
      nativeBuildInputs = [ zig dfl ] ++ lib.optional foreign pkgs.qemu-user ++ tools;
      buildCommand = ''
        ${unpackWorkspace workspace relPath}
        ${dflEnv}
        ${stageZigDeps zigDeps}
        ${lib.optionalString large ''
          jobs="$(awk -v max="$NIX_BUILD_CORES" '/^MemTotal/ { n = int($2 / 6000000); if (n > max) n = max; if (n < 1) n = 1; print n }' /proc/meminfo)"
        ''}steps=()
        declared="$(zig build --system zig-pkg -l)"
        for step in check test; do
          if grep -qE "^  $step( |$)" <<<"$declared"; then steps+=("$step"); fi
        done
        [ ''${#steps[@]} -gt 0 ] || { echo "no check and no test step"; exit 1; }
        zig build "''${steps[@]}"${flags} --system zig-pkg --summary all -j${if large then "\"$jobs\"" else "\"$NIX_BUILD_CORES\""}
        touch $out
      '';
    };

  # One store path for a check that passed, whichever system ran it. Nix names
  # an output after its derivation, and that differs per system. A fixed output
  # is named after its name and content instead. The content is empty here, so
  # everything that the check depends on has to be in the name: `reference` is
  # the same check as one particular system would run it, and Nix has put it all
  # into that one's path.
  passedAnywhere = { reference, check }:
    pkgs.runCommand
      "${check.pname}-passed-${lib.substring 0 32 (builtins.hashString "sha256" (builtins.unsafeDiscardStringContext reference.outPath))}"
      {
        outputHashMode = "flat";
        outputHashAlgo = "sha256";
        outputHash = "sha256-47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=";
      } "test -e ${check}; touch $out";

  mkDevShell = pkgs.mkShellNoCC {
    packages = [ zig dflPin.stock ];
  };
}
