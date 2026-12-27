{
  description = "Shared Nix build logic for the kw-* Zig package fleet";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }: {
    lib = {
      graph = import ./lib/graph.nix;
      mkKwFlake = import ./lib/mk-kw-flake.nix { inherit nixpkgs; };
      mkKwUmbrella = import ./lib/mk-kw-umbrella.nix { inherit nixpkgs; };
      mkKwApp = import ./lib/mk-kw-app.nix { inherit nixpkgs; };
    };
  };
}
