# Single source of truth for the kw-* fleet: the inter-package dependency
# graph, repo names on the forge, and per-package build deviations.
# Consumed by mkKwFlake/mkKwUmbrella indirectly (via the generated per-repo
# flake stubs — see scripts/gen-flakes.sh) and by the dev/bootstrap scripts.
#
# Field semantics per package (keyed by its packages/<dir> name):
#   repo         Forgejo repo name under kalelzar/
#   flake        flake input name / registry id used by consumers
#   deps         direct kw dependencies, as dir names
#   hasExternals whether ANY package in its transitive closure declares
#                external (URL) zon dependencies -> needs a depsHash FOD
#   buildFlags   flags for the install build (default [ "-Dlib" ])
#   mainProgram  meta.mainProgram when the package installs an executable
#   grafts       vendor paths that must physically exist in the repo source:
#                value { dep = "<dir>" } grafts that kw flake input's srcFlat,
#                value { input, url } grafts a non-flake source input
rec {
  forge = "git.kalelzar.xyz/kalelzar";

  # Bootstrap layers: a repo's flake.lock can only be created once every dep
  # flake is pushed, so lock+push proceeds in this order.
  layers = [
    [ "zettel" "docindex" "http-core" "orm-sqlite" ]
    [ "core" ]
    [ "cache" "cron" "action" "signal" "template" "kwev" "sqlite" ]
    [ "amqp" "http" "http-client" "runtime" ]
    [ "protocol" "kw-http-template" "auth-oidc" ]
    [ "docgen" "docgen-http-client" "docgen-none" "config" ]
    [ "asyncapi" "docgen-http" "docgen-cron" "docgen-signal" "docgen-sqlite" ]
    [ "docgen-amqp" ]
  ];

  # Dir names of the packages the umbrella flake takes as direct inputs
  # (the root build.zig.zon path deps; closure-only members arrive
  # transitively).
  umbrellaDeps = [
    "core" "runtime" "amqp" "protocol" "http" "cron" "action" "signal"
    "kwev" "docgen" "docgen-http" "docgen-amqp" "docgen-cron" "docgen-signal"
    "docgen-http-client" "docgen-sqlite" "asyncapi" "kw-http-template"
    "sqlite" "http-client" "auth-oidc" "config"
  ];

  packages = {
    zettel = {
      repo = "zettel"; flake = "kw-zettel"; deps = [ ];
      hasExternals = false; buildFlags = [ ]; mainProgram = "zettel";
    };
    docindex = {
      repo = "kw-docindex"; flake = "kw-docindex"; deps = [ ];
      hasExternals = false;
    };
    http-core = {
      repo = "kw-http-core"; flake = "kw-http-core"; deps = [ ];
      hasExternals = false;
    };
    orm-sqlite = {
      repo = "kw-orm-sqlite"; flake = "kw-orm-sqlite"; deps = [ ];
      hasExternals = true; # zqlite
      grafts."vendor/sqlite3" = {
        input = "sqlite3";
        url = "git+ssh://git@git.kalelzar.xyz/kalelzar/sqlite3.git";
      };
    };
    core = {
      repo = "kw-core"; flake = "kw-core"; deps = [ "zettel" ];
      hasExternals = true; # metrics, klib
      grafts."vendor/zettel" = { dep = "zettel"; };
    };
    cache = {
      repo = "kw-cache"; flake = "kw-cache"; deps = [ "core" ];
      hasExternals = true;
    };
    cron = {
      repo = "kw-cron"; flake = "kw-cron"; deps = [ "core" ];
      hasExternals = true;
    };
    action = {
      repo = "kw-action"; flake = "kw-action"; deps = [ "core" ];
      hasExternals = true;
    };
    signal = {
      repo = "kw-signal"; flake = "kw-signal"; deps = [ "core" ];
      hasExternals = true;
    };
    template = {
      repo = "kw-placeholder"; flake = "kw-template"; deps = [ "core" ];
      hasExternals = true;
    };
    kwev = {
      repo = "kw-kwev"; flake = "kw-kwev"; deps = [ "core" ];
      hasExternals = true; # facebook/zstd via the vendored wrapper
      mainProgram = "kwev";
      grafts."vendor/zstd" = {
        input = "zstd-wrapper";
        url = "git+ssh://git@git.kalelzar.xyz/kalelzar/zstd.git";
      };
    };
    sqlite = {
      repo = "kw-sqlite"; flake = "kw-sqlite"; deps = [ "core" "orm-sqlite" ];
      hasExternals = true;
    };
    amqp = {
      repo = "kw-amqp"; flake = "kw-amqp"; deps = [ "core" "cache" ];
      hasExternals = true; # klib
      # zamqp's own .gitmodules pins rabbitmq-c via PRIVATE-forge https, so a
      # ?submodules=1 fetch prompts for credentials; graft the two sources
      # separately instead (parent path sorts first, so it lands first).
      grafts."vendor/zamqp" = {
        input = "zamqp";
        url = "git+https://github.com/Kalelzar/zamqp";
      };
      grafts."vendor/zamqp/vendor/rabbitmq-c" = {
        input = "rabbitmq-c";
        url = "git+ssh://git@git.kalelzar.xyz/kalelzar/rabbitmq-c.git?ref=zig-build";
      };
    };
    http = {
      repo = "kw-http"; flake = "kw-http";
      deps = [ "core" "http-core" "cache" ];
      hasExternals = true; # klib, httpz's own (metrics, websocket)
      # The fork with the deferred request pipeline, a path dep of kw-http.
      # Keep the flake input in step with kw-http's vendor/httpz submodule.
      grafts."vendor/httpz" = {
        input = "httpz";
        url = "git+ssh://git@git.kalelzar.xyz/forks/http.zig.git?ref=kw-deferred";
      };
    };
    http-client = {
      repo = "kw-http-client"; flake = "kw-http-client";
      deps = [ "core" "cache" "http-core" ];
      hasExternals = true;
    };
    runtime = {
      repo = "kw-runtime"; flake = "kw-runtime"; deps = [ "core" "kwev" ];
      hasExternals = true;
    };
    protocol = {
      repo = "kw-protocol"; flake = "kw-protocol";
      deps = [ "core" "amqp" "cron" "zettel" ];
      hasExternals = true;
      grafts."vendor/zettel" = { dep = "zettel"; };
    };
    config = {
      repo = "kw-config"; flake = "kw-config";
      deps = [ "core" "protocol" ];
      hasExternals = true; # klib etc. via the core/protocol closure
    };
    kw-http-template = {
      repo = "kw-http-template"; flake = "kw-http-template";
      deps = [ "http" "core" ];
      hasExternals = true; # zmpl (+ jetcommon, zmd, zul)
      buildFlags = [ ];
    };
    auth-oidc = {
      repo = "kw-auth-oidc"; flake = "kw-auth-oidc";
      deps = [ "core" "http" "http-client" ];
      hasExternals = true;
    };
    docgen = {
      repo = "kw-docgen"; flake = "kw-docgen";
      deps = [ "core" "runtime" "docindex" "auth-oidc" "http" "kw-http-template" ];
      hasExternals = true;
      buildFlags = [ ]; # has -Dexe, not -Dlib; the exe needs a consumer entrypoint
    };
    docgen-http = {
      repo = "kw-docgen-http"; flake = "kw-docgen-http";
      deps = [ "docindex" "docgen" "core" "http" "kw-http-template" ];
      hasExternals = true;
    };
    asyncapi = {
      repo = "kw-asyncapi"; flake = "kw-asyncapi"; deps = [ "docgen" ];
      hasExternals = true;
    };
    docgen-amqp = {
      repo = "kw-docgen-amqp"; flake = "kw-docgen-amqp";
      deps = [ "docindex" "docgen" "asyncapi" ];
      hasExternals = true;
    };
    docgen-cron = {
      repo = "kw-docgen-cron"; flake = "kw-docgen-cron";
      deps = [ "docindex" "core" "http" "kw-http-template" "cron" ];
      hasExternals = true;
    };
    docgen-signal = {
      repo = "kw-docgen-signal"; flake = "kw-docgen-signal";
      deps = [ "docindex" "core" "http" "kw-http-template" ];
      hasExternals = true;
    };
    docgen-sqlite = {
      repo = "kw-docgen-sqlite"; flake = "kw-docgen-sqlite";
      deps = [ "docindex" "core" "http" "kw-http-template" "sqlite" ];
      hasExternals = true;
      mainProgram = "kw-sqlite-commit";
    };
    docgen-http-client = {
      repo = "kw-docgen-http-client"; flake = "kw-docgen-http-client";
      deps = [ "docindex" ];
      hasExternals = false;
    };
    docgen-none = {
      repo = "kw-docgen-none"; flake = "kw-docgen-none";
      deps = [ "docindex" ];
      hasExternals = false;
    };
  };
}
