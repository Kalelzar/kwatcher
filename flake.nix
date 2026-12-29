{
  description = "kwatcher: the framework's packages, its example application and kwev";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # The submodules, one input each: a flake source leaves submodules out.
    # nix/scripts/check-pins.sh compares these with the submodules, and CI runs it.
    zettel = {
      url = "git+ssh://git@git.kalelzar.xyz/kalelzar/zettel.git?exportIgnore=1";
      flake = false;
    };
    # The dfl that Zettel pins (its submodule vendor/dataflow-lisp).
    dataflow-lisp = {
      url = "git+ssh://git@git.kalelzar.xyz/kalelzar/dataflow-lisp.git?exportIgnore=1&rev=f316ee7bae887c9a4910d08af5549d8c29ad1466";
      flake = false;
    };
    zamqp = {
      url = "git+https://github.com/Kalelzar/zamqp";
      flake = false;
    };
    rabbitmq-c = {
      url = "git+ssh://git@git.kalelzar.xyz/kalelzar/rabbitmq-c.git?ref=zig-build";
      flake = false;
    };
    httpz = {
      url = "git+ssh://git@git.kalelzar.xyz/forks/http.zig.git?ref=kw-deferred";
      flake = false;
    };
    zstd = {
      url = "git+ssh://git@git.kalelzar.xyz/kalelzar/zstd.git";
      flake = false;
    };
    sqlite3 = {
      url = "git+ssh://git@git.kalelzar.xyz/kalelzar/sqlite3.git";
      flake = false;
    };
  };

  outputs = inputs: import ./nix {
    inherit inputs;
    # What Zig downloads for the root and all packages together
    # (nix/scripts/update-deps-hash.sh).
    depsHash = "sha256-rQh0yJSuV43IT1sbbOPsW8MExIl94GsGj4bN+fTMopw=";
  };
}
