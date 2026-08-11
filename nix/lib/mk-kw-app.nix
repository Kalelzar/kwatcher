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
, depsHash ? null
, packagesDir ? "../kwatcher/packages"     # where the zon expects the kw packages
, buildFlags ? [ "-Dall" ]                 # -Dui defaults to Debug-only upstream
, withUiFlags ? [ "-Dall" "-Dui=true" ]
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

      srcFlat = zb.mkSrcFlat { inherit name; src = self; };

      closure = lib.foldl (acc: d: d.kw.closure.${system} // acc) { } deps;

      workspace = zb.mkAppWorkspace { inherit name srcFlat closure packagesDir; };

      relPath = "app";

      zigDeps = zb.mkZigDeps { inherit name workspace relPath depsHash; };

      package = zb.mkZigBuild {
        pname = name;
        inherit version workspace relPath zigDeps buildFlags mainProgram description;
      };

      packageWithUi = zb.mkZigBuild {
        pname = "${name}-with-ui";
        inherit version workspace relPath zigDeps mainProgram;
        buildFlags = withUiFlags;
        description = "${description} (with introspection UI)";
      };
    in
    {
      inherit closure workspace zigDeps package packageWithUi;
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
  });

  devShells = lib.genAttrs systems (s: { default = perSys.${s}.devShell; });

  checks = lib.genAttrs systems (s: {
    build = perSys.${s}.package;
    test = perSys.${s}.check;
  });
}
