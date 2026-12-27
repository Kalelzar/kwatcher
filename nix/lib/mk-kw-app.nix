# Builds the flake outputs for a standalone downstream kwatcher application
# (kwatcher-secret and friends): a repo whose build.zig.zon references the
# framework packages at packagesDir/<x> — either a sibling umbrella
# checkout ("../kwatcher/packages") or an in-tree flat vendor dir of
# submodules ("vendor"). The synthetic workspace reproduces that layout
# from the package flake inputs' closures.
{ nixpkgs }:
{ self
, name                     # pname / registry id, e.g. "kwatcher-secret"
, deps                     # the kw package flakes named in the app's zon
, vendorGrafts ? { }       # "vendor/<x>" -> kw flake OR non-flake source input
, depsHash ? null
, packagesDir ? "../kwatcher/packages"     # where the zon expects the kw packages
, buildFlags ? [ "-Dall" ]                 # -Dui defaults to Debug-only upstream
, withUiFlags ? [ "-Dall" "-Dui=true" ]
, optionalBuildFlags ? [ "-Dmetrics=true" ]   # dropped where the app doesn't declare them
, mainProgram ? name
, description ? "kwatcher application ${name}"
, systems ? [ "x86_64-linux" "aarch64-linux" ]
}:
let
  lib = nixpkgs.lib;

  version =
    let
      m = builtins.match ".*\\.version[[:space:]]*=[[:space:]]*\"([^\"]+)\".*"
        (builtins.readFile (self + "/build.zig.zon"));
    in
    if m == null then "0.0.0" else builtins.head m;

  perSys = lib.genAttrs systems (system:
    let
      pkgs = nixpkgs.legacyPackages.${system};
      zb = import ./zig-build.nix { inherit pkgs; };

      srcFlat = zb.mkSrcFlat {
        inherit name;
        src = self;
        vendorGrafts = lib.mapAttrs
          (_: graft: if graft ? kw then graft.kw.srcFlat.${system} else graft)
          vendorGrafts;
      };

      closure = lib.foldl (acc: d: d.kw.closure.${system} // acc) { } deps;

      workspace = zb.mkAppWorkspace { inherit name srcFlat closure packagesDir; };

      relPath = "app";

      zigDeps = zb.mkZigDeps { inherit name workspace relPath depsHash; };

      package = zb.mkZigBuild {
        pname = name;
        inherit version workspace relPath zigDeps buildFlags optionalBuildFlags mainProgram description;
      };

      packageWithUi = zb.mkZigBuild {
        pname = "${name}-with-ui";
        inherit version workspace relPath zigDeps optionalBuildFlags mainProgram;
        buildFlags = withUiFlags;
        description = "${description} (with introspection UI)";
      };

      # Cross builds: zig is a native cross-compiler, so building for the
      # other fleet arches from this host skips binfmt/qemu entirely (an
      # emulated aarch64 compile of an app takes ~30 min where the native
      # cross build takes ~1). musl target → fully static binary, so the
      # result has no interpreter/glibc coupling to the target host. The
      # host's zigDeps/workspace are reused: both are pure content-addressed
      # sources, identical across systems.
      #
      # The host's own arch is included: an explicit -Dtarget pins the CPU
      # baseline, where a native build bakes in the build host's CPU features
      # (`zig build` native = -mcpu=native) — a `default` package built on a
      # modern desktop SIGILLs on older fleet x86 boxes. Deploy the
      # cross-<arch> outputs, not `default`, whenever builder and runtime
      # hosts differ.
      crossPackages = lib.listToAttrs (map
        (targetSystem:
          let arch = builtins.head (lib.splitString "-" targetSystem);
          in {
            name = "cross-${arch}";
            value = zb.mkZigBuild {
              pname = "${name}-cross-${arch}";
              inherit version workspace relPath zigDeps optionalBuildFlags mainProgram;
              buildFlags = buildFlags ++ [ "-Dtarget=${arch}-linux-musl" ];
              description = "${description} (cross-built for ${targetSystem})";
            };
          })
        systems);
    in
    {
      inherit closure workspace zigDeps package packageWithUi crossPackages;
      check = zb.mkZigCheck {
        pname = name;
        inherit version workspace relPath zigDeps;
      };
      devShell = zb.mkDevShell;
    });
in
{
  packages = lib.genAttrs systems (s: {
    default = perSys.${s}.package;
    with-ui = perSys.${s}.packageWithUi;
    zigDeps = perSys.${s}.zigDeps;
    workspace = perSys.${s}.workspace;
  }
  // perSys.${s}.crossPackages);

  devShells = lib.genAttrs systems (s: { default = perSys.${s}.devShell; });

  checks = lib.genAttrs systems (s: {
    build = perSys.${s}.package;
    test = perSys.${s}.check;
  });
}
