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

  checks = each ({ framework, ... }: framework.checks);

  devShells = each ({ zb, ... }: { default = zb.mkDevShell; });

  lib.mkKwApp = import ./lib/mk-kw-app.nix { inherit lib perSys sources; };
}
