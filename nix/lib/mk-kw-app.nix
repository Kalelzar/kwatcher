# The flake outputs of an application in a repo of its own, which has this repo
# as its submodule vendor/kwatcher (for plain `zig build`) and as its flake
# input. In the sandbox the input takes the submodule's place, with only the
# packages that the application's build.zig.zon leads to.
{ lib, perSys, sources }:
{ self
, name                     # pname, e.g. "kw-probe"
, depsHash ? null          # what Zig downloads for the application itself; null if nothing.
                           # The framework's downloads aren't in it.
, kwatcherDir ? "vendor/kwatcher"
, vendorGrafts ? { }       # "vendor/<x>" -> a source, for submodules of the application's own
, buildFlags ? [ "-Dall" ]
, withUiFlags ? [ "-Dall" "-Dui=true" ]
, variants ? { }           # more builds of the program: name -> flags besides buildFlags. Each is there
                           # as <name>, cross-<arch>-<name> and docs-<name>, and is tested too.
, optionalBuildFlags ? [ "-Dmetrics=true" "-Dstrip=true" ]   # dropped if build.zig doesn't declare them
, optimize ? "small"       # of the programs. An application is mostly idle, and `small`
                           # compiles in half the time; "fast" for one that computes.
                           # kw-kwev and the C libraries are fast in either.
, windows ? false          # adds cross-windows, for kalpack
, linuxAbi ? "musl"        # of cross-<arch>; "gnu" for a program that has to use the
                           # system's C library. Those need a loader in /lib64 or /lib.
, testTools ? pkgs: [ ]    # programs that the tests start, e.g. pkgs: [ pkgs.python3 ]
, mainProgram ? name
, description ? "kwatcher application ${name}"
, systems ? [ "x86_64-linux" "aarch64-linux" ]
}:
let
  zon = self + "/build.zig.zon";
  # Without what no build reads: a new lock or workflow would otherwise change
  # every store path, and all of it would be compiled and tested again.
  src = builtins.path {
    path = self.outPath;
    name = "${name}-source";
    filter = path: _: !lib.elem (lib.removePrefix "${self.outPath}/" path)
      [ "flake.nix" "flake.lock" ".forgejo" ".gitattributes" ".gitignore" ".gitmodules" ];
  };
  version = sources.versionOf zon;
  packagesDir = "${kwatcherDir}/packages";
  used = sources.usedBy zon packagesDir;

  outputs = lib.genAttrs systems (system:
    let
      inherit (perSys.${system}) pkgs zb framework;

      root = zb.mkSrcFlat { inherit name vendorGrafts src; };
      workspace = zb.mkWorkspace { inherit name root packagesDir; closure = framework.closure used; };

      # Fetched with the framework's folders empty, so a new framework doesn't
      # change the application's hash.
      ownDeps = zb.mkZigDeps { inherit name depsHash; workspace = root; relPaths = [ "." ]; };

      common = {
        inherit version workspace mainProgram description;
        relPath = ".";
        zigDeps = zb.joinZigDeps name [ framework.zigDeps ownDeps ];
      };
      # One run of the docs generator for `default` and every cross-<arch>.
      docsFor = suffix: flags: zb.mkZigDocs {
        pname = "${name}${suffix}-docs";
        inherit (common) version workspace relPath zigDeps;
        inherit optimize optionalBuildFlags;
        buildFlags = flags;
      };
      docs = docsFor "" buildFlags;
      build = docs: suffix: flags: zb.mkZigBuild (common // {
        pname = name + suffix;
        buildFlags = flags;
        inherit optimize optionalBuildFlags docs;
      });
      # What gets deployed: the target's baseline CPU instead of the builder's
      # own, and musl (`linuxAbi`), so that the program needs nothing else.
      crosses = docs: suffix: flags: lib.mapAttrs'
        (arch: target: lib.nameValuePair "cross-${arch}${suffix}" (build docs "${suffix}-cross-${arch}" (flags ++ [ "-Dtarget=${target}" ])))
        ({ x86_64 = "x86_64-linux-${linuxAbi}"; aarch64 = "aarch64-linux-${linuxAbi}"; }
          // lib.optionalAttrs windows { windows = "x86_64-windows"; });
      variant = key: extra:
        let
          suffix = "-${key}";
          flags = buildFlags ++ extra;
          ownDocs = docsFor suffix flags;
        in
        { ${key} = build ownDocs suffix flags; "docs${suffix}" = ownDocs; } // crosses ownDocs suffix flags;
    in
    rec {
      packages = {
        default = build docs "" buildFlags;
        with-ui = build null "-with-ui" withUiFlags;
        inherit docs;
        zigDeps = ownDeps;
        inherit workspace;
      }
      // crosses docs "" buildFlags
      // lib.concatMapAttrs variant variants;

      # `zig build check test` for a platform, on any machine. Windows is left to
      # cross-windows.
      tests = lib.genAttrs [ "x86_64" "aarch64" ] (platform:
        let
          test = suffix: flags: zb.mkZigCheck { pname = name + suffix; buildFlags = flags; large = true; tools = testTools pkgs; inherit platform; inherit (common) version workspace relPath zigDeps; };
        in
        { test = test "" [ ]; } // lib.mapAttrs' (key: flags: lib.nameValuePair "test-${key}" (test "-${key}" flags)) variants);

      legacyPackages.ci = lib.mapAttrs (platform: lib.mapAttrs (key: check:
        zb.passedAnywhere { inherit check; reference = outputs.x86_64-linux.tests.${platform}.${key}; }
      )) tests;

      checks = {
        build = build docs "" buildFlags;
        inherit (legacyPackages.ci.${lib.removeSuffix "-linux" system}) test;
      };

      devShells.default = zb.mkDevShell;
    });
in
lib.genAttrs [ "packages" "checks" "legacyPackages" "devShells" ] (kind: lib.mapAttrs (_: o: o.${kind}) outputs)
