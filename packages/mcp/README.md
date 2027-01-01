# kw-mcp

Tools for AI agents, over the Model Context Protocol, as HTTP routes of a
kwatcher application. A tool is a function: its first parameter is what the
model fills in, the others are injected, and it answers with text.

```zig
const mcp = @import("kw-mcp");

const Search = struct {
    service: ?[]const u8 = null,
    order: enum { newest, slowest } = .newest,
    limit: u32 = 20,

    // Every argument needs one. It is all that the model knows of it.
    pub const docs = .{
        .service = "Only this service, by its whole name.",
        .order = "What comes first.",
        .limit = "How many at most.",
    };
};

fn search(args: mcp.Args(Search), a: core.mem.ScopedAllocator, db: *Db) !mcp.Result {
    if (args.value.limit > 500) return .fail("500 is the most.");
    return .ok(try db.find(a.value, args.value));
}

const info: mcp.Info = .{ .name = "example", .version = "1.0.0", .instructions = "What a model should know first." };
const tools = .{mcp.tool("search", "Finds requests by service.", .{}, search)};
```

`mcp.tool`'s third argument says what a call does: `.{}` only reads, and
`.{ .read_only = false }` lets a client ask its user first.

- Arguments become a JSON Schema, and what a model sends is checked against it:
  a wrong name or type is answered with what is right, and the tool isn't
  called.
- `.fail(text)` is for a question that can't be answered: the model reads the
  text and can try again. An error is logged, and the model is told its name.
- The injected `core.mem.ScopedAllocator` is the response's arena, so an
  answer may be large.
- What the tools have injected is checked when the application is compiled.

## The driver

An HTTP driver of its own keeps it on a port of its own:

```zig
const mcp_driver = http.Driver.new(.mcp).config("driver.mcp").listen(true).jobs(1)
    .routes(core.meta.flatten(&.{
        auth_oidc.WithAuth(mcp.routes("/example", info, tools, void), .{}),
        auth_oidc.resourceRoutes("/example", void, .{}),
    }))
    .error_handler(http.DefaultErrorHandler)
    .build();
```

`resourceRoutes` is how a client that knows only the address finds out where to
sign in (RFC 9728). It needs the public address in the `resource` of kw-auth-oidc's
`Settings`. Several servers can share a hostname, each below a path of its own; a
proxy has to hand on both `/example` and
`/.well-known/oauth-protected-resource/example`.

## What it is and isn't

The protocol's Streamable HTTP, versions 2025-03-26 to 2025-11-25, without what
is optional: a request is answered at once with one JSON document. There are no
sessions, no event streams, no resources and no prompts. Requests that a web page
sends (with an `Origin`) are refused.

## Building

`zig build test` runs the unit tests; `zig build check` compiles without
artifacts. The build needs `dfl`: "Getting `dfl`" in
[kw-core's README](../core/README.md).
