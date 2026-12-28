# The packages' sources and what each depends on, read from their own files:
# "../<package>" in build.zig.zon (Zig) and in package.dfl (dfl). Nothing here
# has to be kept in step when a package gets a dependency or is added.
{ lib, inputs, root }:
let
  directories = lib.filterAttrs (_: type: type == "directory") (builtins.readDir (root + "/packages"));

  # Every "<prefix><name>" between quotes in a file.
  quoted = prefix: file:
    if !builtins.pathExists file then [ ]
    else
      lib.concatMap (part: if builtins.isList part then part else [ ])
        (builtins.split "\"${lib.escapeRegex prefix}([a-zA-Z0-9_-]+)\"" (builtins.readFile file));

  # A folder without what no build reads, so that a changed readme rebuilds
  # nothing. By content: the store path is the same in every commit that has
  # the same files.
  clean = name: path:
    let top = toString path + "/"; in
    builtins.path {
      inherit name path;
      filter = file: _: !(builtins.elem (lib.removePrefix top (toString file)) [
        "README.md" "docs" ".gitattributes" "zig-pkg" ".zig-cache" "zig-out" ".dfl-cache"
      ]);
    };
in
rec {
  # Third-party folders in a package, by package and path.
  grafts = {
    amqp = { "vendor/zamqp" = inputs.zamqp; "vendor/zamqp/vendor/rabbitmq-c" = inputs.rabbitmq-c; };
    http."vendor/httpz" = inputs.httpz;
    kwev."vendor/zstd" = inputs.zstd;
    orm-sqlite."vendor/sqlite3" = inputs.sqlite3;
  };

  packages = lib.mapAttrs
    (name: _:
      if name == "zettel" then { src = inputs.zettel; deps = [ ]; zig = false; }
      else
        let path = root + "/packages/${name}"; in {
          src = clean "kw-${name}-src" path;
          deps = lib.unique (quoted "../" (path + "/build.zig.zon") ++ quoted "../" (path + "/package.dfl"));
          zig = builtins.pathExists (path + "/build.zig");
        })
    (directories // { zettel = "directory"; });

  # The names of the packages and of everything they need.
  closureOf = names: map (x: x.key) (builtins.genericClosure {
    startSet = map (key: { inherit key; }) names;
    operator = { key }: map (key: { inherit key; })
      (packages.${key} or (throw "there is no package packages/${key}")).deps;
  });

  # The packages that a build.zig.zon names below `directory`.
  usedBy = file: directory: lib.unique (quoted "${directory}/" file);

  # The example application, without packages/ and what isn't built.
  example = {
    src = builtins.path {
      name = "kwatcher-example-src";
      path = root;
      filter = file: _: builtins.elem
        (builtins.head (lib.splitString "/" (lib.removePrefix (toString root + "/") (toString file))))
        [ "build.zig" "build.zig.zon" "LICENSE" "src" "examples" "migrations" "static" ];
    };
    deps = usedBy (root + "/build.zig.zon") "packages";
  };

  versionOf = file:
    let m = builtins.match ".*\\.version[[:space:]]*=[[:space:]]*\"([^\"]+)\".*" (builtins.readFile file); in
    if m == null then "0.0.0" else builtins.head m;
  version = versionOf (root + "/build.zig.zon");
}
