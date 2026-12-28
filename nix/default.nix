# The flake's outputs: the example application, kwev, a check per package, and
# `lib.mkKwApp` for the applications in repos of their own.
{ inputs, depsHash }:
let
  inherit (inputs) nixpkgs;
  lib = nixpkgs.lib;
  systems = [ "x86_64-linux" "aarch64-linux" ];

  sources = import ./lib/sources.nix { inherit lib inputs; root = ../.; };

  perSys = lib.genAttrs systems (system:
    let
      pkgs = nixpkgs.legacyPackages.${system};
      zb = import ./lib/zig-build.nix { inherit pkgs; inherit (inputs) dataflow-lisp zettel; };
      framework = import ./lib/framework.nix { inherit lib zb sources depsHash; };
    in
    { inherit pkgs zb framework; });

  each = f: lib.genAttrs systems (system: f perSys.${system});

  # platform -> package -> check. Which system stands for them all in
  # passedAnywhere doesn't matter, as long as it is the same one everywhere.
  platforms = each ({ zb, framework, ... }: lib.mapAttrs
    (platform: lib.mapAttrs (name: check: zb.passedAnywhere {
      inherit check;
      reference = perSys.x86_64-linux.framework.checks.${platform}.${name};
    }))
    framework.checks);
in
{
  packages = each ({ zb, framework, ... }:
    {
      default = framework.example;
      with-ui = framework.exampleWithUi;
      inherit (framework) kwev zigDeps workspace;
      inherit (zb) dflCache;
    }
    # For the machines: the target's baseline CPU instead of the builder's own,
    # and musl, so that the program refers to nothing else in the store.
    // lib.mapAttrs' (arch: lib.nameValuePair "kwev-cross-${arch}") framework.kwevCross);

  # This machine's platform. CI has a job for each: legacyPackages.<system>.ci.<platform>.
  checks = lib.mapAttrs (system: all: all.${lib.removeSuffix "-linux" system}) platforms;
  legacyPackages = lib.mapAttrs (_: ci: { inherit ci; }) platforms;

  devShells = each ({ zb, ... }: { default = zb.mkDevShell; });

  lib.mkKwApp = import ./lib/mk-kw-app.nix { inherit lib perSys sources; };
}
