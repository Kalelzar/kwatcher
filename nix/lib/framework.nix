# The framework's own builds on one system.
{ lib, zb, sources, depsHash }:
let
  inherit (sources) version;

  srcFlat = lib.mapAttrs
    (name: p: zb.mkSrcFlat { name = "kw-${name}"; inherit (p) src; vendorGrafts = sources.grafts.${name} or { }; })
    sources.packages;

  # What a set of packages needs, as folders side by side.
  closure = names: lib.genAttrs (sources.closureOf names) (name: srcFlat.${name});

  zigPackages = lib.attrNames (lib.filterAttrs (_: p: p.zig) sources.packages);

  exampleSrc = zb.mkSrcFlat { name = "kwatcher-example"; inherit (sources.example) src; };

  mkRoot = names: zb.mkWorkspace {
    name = "kwatcher-example";
    root = exampleSrc;
    closure = closure names;
  };
  workspace = mkRoot sources.example.deps;

  # One download for all: the root's, then those of the packages that the root
  # doesn't reach. Zig looks a package up by its hash, so a build doesn't mind
  # what else is there.
  zigDeps = zb.mkZigDeps {
    name = "kwatcher";
    workspace = mkRoot zigPackages;
    relPaths = [ "." ] ++ map (name: "packages/${name}")
      (lib.subtractLists (sources.closureOf sources.example.deps) zigPackages);
    inherit depsHash;
  };

  example = { pname, buildFlags, description }: zb.mkZigBuild {
    inherit pname version workspace zigDeps buildFlags description;
    relPath = ".";
    mainProgram = "kwatcher-example";
  };

  # A package sees only what it depends on, so a change elsewhere leaves its
  # build as it is and the cache has the result.
  package = name: {
    pname = if lib.hasPrefix "kw-" name then name else "kw-${name}";
    inherit version zigDeps;
    workspace = zb.mkWorkspace { name = "kw-${name}"; closure = closure [ name ]; };
    relPath = "packages/${name}";
  };

  # Without -Dlib: the static library holds the compiler's store path, which
  # would bring all of Zig to every machine.
  kwev = { pname ? "kwev", buildFlags ? [ ] }: zb.mkZigBuild (package "kwev" // {
    inherit pname buildFlags;
    optionalBuildFlags = [ "-Dstrip=true" ];
    mainProgram = "kwev";
    description = "The tool for kwev recordings";
  });
in
{
  inherit srcFlat closure zigDeps workspace;

  example = example {
    pname = "kwatcher-example";
    buildFlags = [ "-Dall" "-Dui=false" ];
    description = "kwatcher's example application";
  };
  exampleWithUi = example {
    pname = "kwatcher-example-with-ui";
    buildFlags = [ "-Dall" "-Dui=true" ];
    description = "kwatcher's example application, with the introspection UI";
  };

  kwev = kwev { };
  kwevCross = lib.genAttrs [ "x86_64" "aarch64" ] (arch: kwev {
    pname = "kwev-cross-${arch}";
    buildFlags = [ "-Dtarget=${arch}-linux-musl" ];
  });

  # platform -> package -> its check.
  checks = lib.genAttrs [ "x86_64" "aarch64" "windows" ] (platform:
    lib.mapAttrs (_: subject: zb.mkZigCheck (subject // { inherit platform; }))
      (lib.genAttrs zigPackages package
        // { example = { pname = "kwatcher-example"; inherit version workspace zigDeps; relPath = "."; large = true; }; }));
}
