# Builds the complete flake outputs for one kw-* package repo.
# Called from each repo's ~20-line flake.nix stub.
{ nixpkgs }:
{ self
, name                     # pname / registry id, e.g. "kw-amqp"
, dirName                  # workspace dir name, e.g. "amqp" (packages/<dirName>)
, deps ? [ ]               # direct kw dependency FLAKES, e.g. [ inputs.kw-core ]
, vendorGrafts ? { }       # "vendor/<x>" -> kw flake OR non-flake source input
, depsHash ? null          # sha256 of the zig-fetch FOD; null = no externals anywhere in the closure
, buildFlags ? [ "-Dlib" ]
, optionalBuildFlags ? [ "-Dmetrics=true" ]   # dropped where the package doesn't declare them
, mainProgram ? null
, description ? "kwatcher package ${name}"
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

      # dirName -> srcFlat over the transitive closure. Earlier deps win on
      # transitive conflicts; the package's own srcFlat always wins for itself.
      closure =
        (lib.foldl (acc: d: d.kw.closure.${system} // acc) { } deps)
        // { ${dirName} = srcFlat; };

      workspace = zb.mkWorkspace { inherit name closure; };

      relPath = "packages/${dirName}";

      zigDeps = zb.mkZigDeps { inherit name workspace relPath depsHash; };

      package = zb.mkZigBuild {
        pname = name;
        inherit version workspace relPath zigDeps buildFlags optionalBuildFlags mainProgram;
        description =
          if buildFlags == [ "-Dlib" ]
          then "${description} (static lib is a build proof; Zig consumers use the flake's kw.closure sources)"
          else description;
      };

      # Same cross story as mk-kw-app.nix: -Dtarget pins the CPU baseline
      # (native builds bake in the build host's features and SIGILL on older
      # fleet machines) and musl gives a static binary. Emitted for every
      # listed system, the host's own included — deploy cross-<arch>, not
      # `default`, whenever builder and runtime hosts differ. Mostly useful
      # for repos whose package is a real CLI (kw-kwev's `kwev`).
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
      inherit srcFlat closure workspace zigDeps package crossPackages;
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
    zigDeps = perSys.${s}.zigDeps;
    workspace = perSys.${s}.workspace;
  }
  // perSys.${s}.crossPackages);

  devShells = lib.genAttrs systems (s: { default = perSys.${s}.devShell; });

  checks = lib.genAttrs systems (s: {
    build = perSys.${s}.package;
    test = perSys.${s}.check;
  });

  # Consumed by dependent kw flakes; not a standard flake output.
  kw = {
    inherit name dirName;
    srcFlat = lib.genAttrs systems (s: perSys.${s}.srcFlat);
    closure = lib.genAttrs systems (s: perSys.${s}.closure);
  };
}
