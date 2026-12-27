# Low-level builders shared by mkKwFlake and mkKwUmbrella.
#
# The central trick is the "synthetic workspace": instead of letting a
# standalone checkout fall back to its recursive vendor/ submodules, we
# reassemble the umbrella layout (.kw-workspace marker + packages/<dir> for
# the whole transitive closure) inside the sandbox, so kwDependency in every
# build.zig takes the same sibling-resolution path it takes in the umbrella.
# Trees are always deep-copied, never symlinked: `..` through a symlink
# resolves into /nix/store and breaks sibling lookups.
{ pkgs }:
let
  lib = pkgs.lib;
  zig = pkgs.zig_0_17;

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

  unpackWorkspace = workspace: relPath: ''
    cp -r ${workspace} ws
    chmod -R u+w ws
    cd ws/${relPath}
    ${zigEnv}
  '';
in
rec {
  inherit zig;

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

  # closure: attrset dirName -> srcFlat for the full transitive kw closure.
  mkWorkspace = { name, closure }:
    pkgs.runCommandLocal "${name}-workspace" { } ''
      mkdir -p $out/packages
      touch $out/.kw-workspace
      ${lib.concatStrings (lib.mapAttrsToList (dir: src: ''
        cp -r ${src} $out/packages/${dir}
      '') closure)}
    '';

  # Downstream-app variant (kwatcher-secret and friends). packagesDir is the
  # directory the app's zon deps expect the kw packages in:
  # "../kwatcher/packages" for the legacy sit-next-to-an-umbrella-checkout
  # layout, or an in-tree dir like "vendor" when the app vendors the packages
  # as flat submodules. Either way the closure assembled from the flake
  # inputs replaces whatever the checkout carries (submodule stubs included),
  # with app source at app/ and the .kw-workspace marker in packagesDir's
  # parent — where kwDependency's sibling resolution looks for it.
  # Only the closure's own dirs are replaced, never packagesDir wholesale:
  # an in-tree vendor/ can also hold tracked files the app needs
  # (kwatcher-afk-v2's prebuilt vendor/libxcb/*/*.a).
  mkAppWorkspace = { name, srcFlat, closure, packagesDir ? "../kwatcher/packages" }:
    let
      dest =
        if lib.hasPrefix "../" packagesDir
        then "$out/${lib.removePrefix "../" packagesDir}"
        else "$out/app/${packagesDir}";
    in
    pkgs.runCommandLocal "${name}-workspace" { } ''
      mkdir -p $out
      cp -r ${srcFlat} $out/app
      chmod -R u+w $out/app
      mkdir -p ${dest}
      touch "$(dirname ${dest})/.kw-workspace"
      ${lib.concatStrings (lib.mapAttrsToList (dir: src: ''
        rm -rf ${dest}/${dir}
        cp -r ${src} ${dest}/${dir}
      '') closure)}
    '';

  # Umbrella variant: the root repo source sits at the workspace root and its
  # packages/ (empty submodule stubs when fetched without submodules) is
  # replaced wholesale by the closure assembled from the flake inputs.
  mkUmbrellaWorkspace = { name, srcFlat, closure }:
    pkgs.runCommandLocal "${name}-workspace" { } ''
      cp -r ${srcFlat} $out
      chmod -R u+w $out
      rm -rf $out/packages
      mkdir -p $out/packages
      touch $out/.kw-workspace
      ${lib.concatStrings (lib.mapAttrsToList (dir: src: ''
        cp -r ${src} $out/packages/${dir}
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
  mkZigDeps = { name, workspace, relPath, depsHash }:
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
          ${unpackWorkspace workspace relPath}
          zig build --fetch=all
          mkdir -p $out/p
          if [ -d zig-pkg ]; then
            cp -r zig-pkg/. "$out/p/"
          fi
        '';
      };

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

  mkZigBuild =
    { pname
    , version
    , workspace
    , relPath
    , zigDeps
    , buildFlags ? [ ]
      # -D flags passed only when the package declares that option. Zig
      # fails hard on an undeclared -D, and fleet-wide toggles like
      # -Dmetrics aren't declared by every package.
    , optionalBuildFlags ? [ ]
    , mainProgram ? null
    , description ? null
    }:
    pkgs.stdenvNoCC.mkDerivation {
      inherit pname version;
      # llvm-strip rather than binutils' strip: it handles every target the
      # cross-<arch> outputs are built for, where the host strip silently
      # left foreign-arch binaries unstripped.
      nativeBuildInputs = [ zig pkgs.llvmPackages.bintools-unwrapped ];
      buildCommand = ''
        ${unpackWorkspace workspace relPath}
        ${stageZigDeps zigDeps}
        optionalFlags=()
        ${lib.optionalString (optionalBuildFlags != [ ]) ''
          # `zig build -h` lists declared options as "  -D<name>=[<type>]".
          # The compiled build runner is cached, so the real build reuses it.
          help="$(zig build --system zig-pkg -h)"
          for flag in ${lib.escapeShellArgs optionalBuildFlags}; do
            if grep -q -- "^  ''${flag%%=*}=\[" <<<"$help"; then
              optionalFlags+=("$flag")
            else
              echo "note: not passing $flag (option not declared by this package)"
            fi
          done
        ''}
        zig build --system zig-pkg \
          -Doptimize=fast \
          ${lib.escapeShellArgs buildFlags} \
          "''${optionalFlags[@]}" \
          --prefix "$out" -j"$NIX_BUILD_CORES"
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

  mkZigCheck = { pname, version, workspace, relPath, zigDeps }:
    pkgs.stdenvNoCC.mkDerivation {
      pname = "${pname}-test";
      inherit version;
      nativeBuildInputs = [ zig ];
      buildCommand = ''
        ${unpackWorkspace workspace relPath}
        ${stageZigDeps zigDeps}
        zig build test --system zig-pkg -j"$NIX_BUILD_CORES"
        touch $out
      '';
    };

  mkDevShell = pkgs.mkShellNoCC {
    packages = [ zig ];
  };
}
