// This file is part of the kwatcher project.
//
// Copyright (C) 2025-2026 Borislav Atanasov
//
// This program is free software: you can redistribute it and/or modify it
// under the terms of the GNU General Public License as published by the Free
// Software Foundation, version 3 of the License only.
//
// This program is distributed in the hope that it will be useful, but WITHOUT
// ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
// FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
// more details.
//
// You should have received a copy of the GNU General Public License along
// with this program. If not, see <https://www.gnu.org/licenses/>.

//! kw-mcp: tools for AI agents (the Model Context Protocol) as HTTP routes.
//!
//! A tool is a function. Its first parameter is what the model fills in
//! (`Args`), the others are injected as in any route, and it answers with
//! text:
//!
//! ```zig
//! const tools = .{
//!     mcp.tool("search", "Finds requests by service.", .{}, search),
//! };
//!
//! fn search(args: mcp.Args(Search), a: core.mem.ScopedAllocator, db: *Db) !mcp.Result {
//!     if (args.value.limit > 500) return .fail("500 is the most.");
//!     return .ok(try db.find(a.value, args.value.service));
//! }
//!
//! const driver = http.Driver.new(.mcp).config("driver.mcp").listen(true).jobs(1)
//!     .routes(auth.WithAuth(mcp.routes("/kwev", info, tools, void), .{}) ++ auth.resourceRoutes("/kwev", void, .{}))
//!     .error_handler(http.DefaultErrorHandler).build();
//! ```
//!
//! This is the protocol's "Streamable HTTP" without what is optional in it:
//! every request is answered at once with one JSON document. There are no
//! sessions, so a restart is nothing a client notices, and nothing is sent
//! unasked. Signing in is not this package's: kw-auth-oidc has both halves.

const std = @import("std");
const core = @import("kw-core");
const http = @import("kw-http");
const jsonrpc = @import("kw-jsonrpc");
const klib = @import("klib");

const args_mod = @import("args.zig");
const json = std.json;
const meta = core.meta;
const DepCtx = core.deps.DepCtx;
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.mcp);

/// The protocol's versions that begin with `initialize`, newest first. A
/// client of a later kind asks for `server/discover` first, learns that there
/// is none, and goes on with `initialize`.
const versions: []const []const u8 = &.{ "2025-11-25", "2025-06-18", "2025-03-26" };

pub const Info = struct {
    name: []const u8,
    version: []const u8,
    /// What a model should know before it uses any of the tools.
    instructions: []const u8 = "",
};

pub const Hints = struct {
    /// It changes nothing. Clients may ask before they call one that does.
    read_only: bool = true,
    /// Calling it again with the same arguments changes nothing more.
    idempotent: bool = true,
};

pub const Result = struct {
    text: []const u8,
    /// For a call that can't be answered. The model reads the text and can try again.
    failed: bool = false,

    pub fn ok(text: []const u8) Result {
        return .{ .text = text };
    }

    pub fn fail(text: []const u8) Result {
        return .{ .text = text, .failed = true };
    }

    pub fn jsonStringify(self: Result, s: anytype) !void {
        try s.write(.{ .content = .{.{ .type = "text", .text = self.text }}, .isError = self.failed });
    }
};

/// The first parameter of a tool. `args.zig` says what `T` can be.
pub fn Args(comptime T: type) type {
    return struct {
        value: T,

        pub const mcp_args = T;
    };
}

/// `f` as a tool. Make the name and the description count: a model chooses by them alone.
pub fn tool(comptime name: []const u8, comptime description: []const u8, comptime hints: Hints, comptime f: anytype) type {
    const params = comptime meta.params(@TypeOf(f));
    if (params.len == 0 or params[0].type == null or @typeInfo(params[0].type.?) != .@"struct" or !@hasDecl(params[0].type.?, "mcp_args"))
        @compileError("The first parameter of the tool '" ++ name ++ "' has to be its mcp.Args(...)");
    return struct {
        pub const tool_name = name;
        pub const Arguments = params[0].type.?.mcp_args;
        pub const Dependencies = deps: {
            var types: [params.len - 1]type = undefined;
            for (params[1..], &types) |p, *T| T.* = p.type orelse @compileError("The tool '" ++ name ++ "' takes anytype, which can't be injected");
            const frozen = types;
            break :deps frozen;
        };

        fn write(s: *json.Stringify) !void {
            try s.beginObject();
            try s.objectField("name");
            try s.write(name);
            try s.objectField("description");
            try s.write(description);
            try s.objectField("inputSchema");
            try args_mod.writeSchema(Arguments, s);
            try s.objectField("annotations");
            try s.write(.{ .readOnlyHint = hints.read_only, .destructiveHint = false, .idempotentHint = hints.idempotent, .openWorldHint = false });
            try s.endObject();
        }

        fn call(arena: Allocator, given: ?json.Value, inj: *DepCtx) !Result {
            return switch (try args_mod.parse(Arguments, arena, given)) {
                .wrong => |why| .fail(why),
                .value => |v| try inj.call_first(f, .{Args(Arguments){ .value = v }}),
            };
        }
    };
}

/// The methods of a server with these tools.
fn Methods(comptime info: Info, comptime tools: anytype) type {
    return struct {
        pub fn initialize(params: jsonrpc.Params(struct { protocolVersion: []const u8 = "" })) Greeting {
            const version = for (versions) |v| {
                if (std.mem.eql(u8, v, params.value.protocolVersion)) break v;
            } else versions[0];
            return .{ .protocolVersion = version, .serverInfo = .{ .name = info.name, .version = info.version }, .instructions = info.instructions };
        }

        pub fn @"notifications/initialized"() void {}

        /// Every call is answered before it could come.
        pub fn @"notifications/cancelled"() void {}

        pub fn ping() struct {} {
            return .{};
        }

        pub fn @"tools/list"() List {
            return .{};
        }

        pub fn @"tools/call"(
            params: jsonrpc.Params(struct { name: []const u8, arguments: ?json.Value = null }),
            arena: core.mem.ScopedAllocator,
            inj: *DepCtx,
        ) !jsonrpc.Response(Result) {
            inline for (tools) |T| {
                if (std.mem.eql(u8, T.tool_name, params.value.name)) {
                    return .{ .result = T.call(arena.value, params.value.arguments, inj) catch |e| failed: {
                        log.warn("{s} failed: {t}", .{ T.tool_name, e });
                        break :failed .fail(try arena.value.print("It failed: {t}.", .{e}));
                    } };
                }
            }
            return .{ .@"error" = .{ .code = jsonrpc.codes.invalid_params, .message = "Unknown tool" } };
        }

        const Greeting = struct {
            protocolVersion: []const u8,
            capabilities: struct { tools: struct {} = .{} } = .{},
            serverInfo: struct { name: []const u8, version: []const u8 },
            instructions: []const u8,
        };

        const List = struct {
            pub fn jsonStringify(_: List, s: *json.Stringify) !void {
                try s.beginObject();
                try s.objectField("tools");
                try s.beginArray();
                inline for (tools) |T| try T.write(s);
                try s.endArray();
                try s.endObject();
            }
        };
    };
}

/// Answers one message. Null when it asks for nothing. The tools' scoped
/// allocator is `arena`: an event's own one is a small block, which an answer
/// outgrows.
fn answer(comptime M: type, arena: Allocator, io: std.Io, message: []const u8, inj: *DepCtx) !?[]const u8 {
    const Outbox = struct {
        arena: Allocator,
        text: ?[]const u8 = null,

        pub fn send(self: *@This(), text: []const u8) !void {
            self.text = try self.arena.dupe(u8, text);
        }
    };
    var outbox: Outbox = .{ .arena = arena };
    var peer: jsonrpc.Peer = .init(io, arena);
    defer peer.deinit();
    var scoped: core.mem.ScopedAllocator = .{ .value = arena };
    var binders = [_]core.deps.StaticBinder{.{ .ptr = &scoped, .tag = "mcp" }};
    var own: DepCtx = .{ .parent = inj, .cache = .empty, .static = &binders, .value = &.{} };
    defer own.cache.deinit(arena);
    try own.cache.put(arena, klib.meta.typeId(core.mem.ScopedAllocator), .{ .static_ctx = 0 });
    try peer.receive(M, message, .of(&outbox), &own);
    return outbox.text;
}

const Reply = struct {
    pub const ContentType = "application/json";

    status: u16,
    body: []const u8 = "",

    pub fn write(self: *const Reply, _: std.Io, w: *std.Io.Writer, res: *http.Response) !void {
        res.status = self.status;
        res.header("Cache-Control", "no-store");
        if (self.status == 405) res.header("Allow", "POST");
        if (self.body.len > 0) res.content_type = .JSON;
        try w.writeAll(self.body);
    }
};

const Ctx = struct { request: *http.Request, response: *http.Response };

/// The routes of a server at `path`: `POST` takes a message, `GET` says that
/// nothing is sent unasked. What the tools have injected is checked when the
/// application is compiled, as for any route.
pub fn routes(comptime path: []const u8, comptime info: Info, comptime tools: anytype, comptime Context: type) []const type {
    const M = Methods(info, tools);
    const Handlers = struct {
        fn post(ctx: Ctx, io: std.Io, inj: *DepCtx) !Reply {
            // Only browsers say where they come from, and no page has any
            // business here: one could reach a server at home through the
            // browser of somebody who lives there.
            if (ctx.request.header("origin") != null) return .{ .status = 403 };
            const message = ctx.request.body() orelse "";
            const text = try answer(M, ctx.response.arena, io, message, inj) orelse return .{ .status = 202 };
            return .{ .status = 200, .body = text };
        }

        fn get(_: Ctx) Reply {
            return .{ .status = 405 };
        }
    };
    const parser: http.RouteParser(Context) = .{ .routes = &.{} };
    const post = parser.parseAs("POST " ++ path ++ " @mcp", Handlers.post).routes[0];
    const get = parser.parseAs("GET " ++ path ++ " @mcpStream", Handlers.get).routes[0];
    return &.{ post.wrap(Needing(tools).create), get };
}

/// Adds what the tools have injected to what their route needs.
fn Needing(comptime tools: anytype) type {
    return struct {
        pub fn create(comptime HandlerFac: anytype) type {
            return struct {
                pub fn make(comptime Base: type) type {
                    const Handler = HandlerFac(Base);
                    return struct {
                        pub const CallContext = Handler.CallContext;
                        pub const Dependencies = Handler.Dependencies ++ needed(tools);
                        pub const call = Handler.call;
                        pub const name = Handler.name;
                    };
                }
            };
        }
    };
}

fn needed(comptime tools: anytype) [count(tools)]type {
    comptime {
        var out: [count(tools)]type = undefined;
        var n: usize = 0;
        for (tools) |T| for (T.Dependencies) |D| {
            out[n] = D;
            n += 1;
        };
        return out;
    }
}

fn count(comptime tools: anytype) usize {
    comptime {
        var n: usize = 0;
        for (tools) |T| n += T.Dependencies.len;
        return n;
    }
}

comptime {
    std.testing.refAllDecls(@This());
}

// ---------------------------------------------------------------------- tests

const testing = std.testing;

const Store = struct { rows: u32 };

const test_tools = .{
    tool("count", "Counts rows.", .{}, countRows),
    tool("drop", "Drops them.", .{ .read_only = false, .idempotent = false }, dropRows),
};

fn countRows(args: Args(struct {
    at_least: u32 = 0,

    pub const docs = .{ .at_least = "The least." };
}), store: *Store, a: core.mem.ScopedAllocator) !Result {
    if (store.rows < args.value.at_least) return .fail("Too few.");
    return .ok(try a.value.print("{d} rows", .{store.rows}));
}

fn dropRows(_: Args(struct {
    pub const docs = .{};
}), store: *Store) !Result {
    store.rows = 0;
    return error.DiskFull;
}

fn expectAnswer(message: []const u8, expected: ?[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var store: Store = .{ .rows = 3 };
    var binders = [_]core.deps.StaticBinder{.{ .ptr = &store, .tag = "all" }};
    var inj: DepCtx = .{ .cache = .empty, .static = &binders, .value = &.{} };
    defer inj.cache.deinit(testing.allocator);
    try inj.cache.put(testing.allocator, klib.meta.typeId(*Store), .{ .static_ctx = 0 });
    const M = Methods(.{ .name = "test", .version = "1.2.3", .instructions = "Count first." }, test_tools);
    const got = try answer(M, arena.allocator(), testing.io, message, &inj);
    if (expected) |e| try testing.expectEqualStrings(e, got orelse return error.NoAnswer) else try testing.expectEqual(null, got);
}

test "the handshake: a version both know, or the newest one here" {
    inline for (.{ .{ "2025-06-18", "2025-06-18" }, .{ "2024-11-05", "2025-11-25" }, .{ "2026-07-28", "2025-11-25" } }) |v| try expectAnswer(
        \\{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"
    ++ v[0] ++
        \\","capabilities":{"roots":{}},"clientInfo":{"name":"c","version":"1"}}}
    ,
        \\{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":"
    ++ v[1] ++
        \\","capabilities":{"tools":{}},"serverInfo":{"name":"test","version":"1.2.3"},"instructions":"Count first."}}
    );
    try expectAnswer("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", null);
    try expectAnswer("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}");
    // What a client of the next protocol tries first.
    try expectAnswer("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\",\"params\":{}}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}");
}

test "the list of tools" {
    try expectAnswer("{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"tools/list\",\"params\":{}}",
        \\{"jsonrpc":"2.0","id":"a","result":{"tools":[{"name":"count","description":"Counts rows.","inputSchema":{"type":"object","properties":{"at_least":{"type":"integer","minimum":0,"description":"The least.","default":0}},"required":[],"additionalProperties":false},"annotations":{"readOnlyHint":true,"destructiveHint":false,"idempotentHint":true,"openWorldHint":false}},
    ++
        \\{"name":"drop","description":"Drops them.","inputSchema":{"type":"object","properties":{},"required":[],"additionalProperties":false},"annotations":{"readOnlyHint":false,"destructiveHint":false,"idempotentHint":false,"openWorldHint":false}}]}}
    );
}

test "calls: an answer, and failures that the model can read" {
    const call = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":";
    const said = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":";
    try expectAnswer(call ++ "{\"name\":\"count\"}}", said ++ "\"3 rows\"}],\"isError\":false}}");
    try expectAnswer(call ++ "{\"name\":\"count\",\"arguments\":{\"at_least\":9}}}", said ++ "\"Too few.\"}],\"isError\":true}}");
    try expectAnswer(call ++ "{\"name\":\"count\",\"arguments\":{\"least\":9}}}", said ++ "\"There is no argument least, only at_least.\"}],\"isError\":true}}");
    try expectAnswer(call ++ "{\"name\":\"drop\",\"arguments\":{}}}", said ++ "\"It failed: DiskFull.\"}],\"isError\":true}}");
    try expectAnswer(call ++ "{\"name\":\"none\"}}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"Unknown tool\"}}");
}

test "a route needs what its tools need" {
    const found = comptime routes("/x", .{ .name = "test", .version = "1" }, test_tools, void);
    try testing.expectEqual(2, found.len);
    comptime var has = false;
    inline for (found[0].Dependencies) |D| has = has or D == *Store;
    try testing.expect(has);
    _ = &found[0].call;
    _ = &found[1].call;
}
