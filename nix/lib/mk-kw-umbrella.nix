# Builds the flake outputs for the kwatcher umbrella repo: the root app
# sources with packages/ reassembled from the package flake inputs' closures.
{ nixpkgs }:
{ self
, name ? "kwatcher-example"
, deps                     # ALL root-zon package flakes, e.g. [ inputs.kw-core ... ]
, depsHash ? null          # covers httpz + zmpl + all transitive externals
, buildFlags ? [ "-Dall" "-Dui=false" ]   # lean default: no introspection UI
, withUiFlags ? [ "-Dall" ]               # -Dui defaults to true upstream
, optionalBuildFlags ? [ "-Dmetrics=true" ]   # dropped where the build doesn't declare them
, mainProgram ? "kwatcher-example"
, description ? "kwatcher example application"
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

      workspace = zb.mkUmbrellaWorkspace { inherit name srcFlat closure; };

      relPath = ".";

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
