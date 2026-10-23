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

const std = @import("std");
const metac = @import("kw-core").meta;
const schema = @import("kw-advisory-schema").kwatcher.protocol.advisory;

/// Assert at comptime that MODULE's DECL_NAME is a valid advisory render
/// route: an HTTP POST whose call context declares a typed `body` of the
/// advisory.data schema — the aggregated advisory-entry list the hub
/// delivers when it fetches URL content from this advisor.
///
/// Checks method + body only; response shape and middleware are between
/// the advisor and its http driver. The method check is a prefix match on
/// the decl name rather than the kw-http-core grammar, so AMQP-only
/// consumers of kw-protocol don't pull in an http package for one assert;
/// anything the prefix check lets through that isn't a real route fails
/// in the http driver's own parser.
pub fn assertRenderRoute(comptime Module: type, comptime decl_name: []const u8) void {
    comptime {
        if (!@hasDecl(Module, decl_name))
            @compileError("advisory: no declaration named '" ++ decl_name ++
                "' in " ++ @typeName(Module) ++ ".");
        const info = @typeInfo(@TypeOf(@field(Module, decl_name)));
        if (info != .@"fn")
            @compileError("advisory: '" ++ decl_name ++ "' is not a route function.");

        // Route ::= [ "provide" " " ]* Verb " " Path [ " @" Identifier ]
        var rest = decl_name;
        while (std.mem.startsWith(u8, rest, "provide ")) rest = rest["provide ".len..];
        if (!std.mem.startsWith(u8, rest, "POST "))
            @compileError("advisory: render route '" ++ decl_name ++
                "' must be a POST — the hub delivers the advisory.data body as a POST.");

        const params = metac.paramsOf(info.@"fn");
        if (params.len == 0 or params[0].type == null)
            @compileError("advisory: render route '" ++ decl_name ++
                "' has no call context parameter.");
        const Ctx = params[0].type.?;
        if (!@hasField(Ctx, "body"))
            @compileError("advisory: render route '" ++ decl_name ++
                "' does not declare a typed body. Declare `body: T` on the call " ++
                "context (or use http.data.Request(T)); reading the payload " ++
                "imperatively via request.body() is invisible to this contract.");
        const Body = @FieldType(Ctx, "body");
        if (Body != schema.Advisory.Data.V1)
            @compileError("advisory: render route '" ++ decl_name ++ "' body type " ++
                @typeName(Body) ++ " does not match the advisory.data contract (" ++
                @typeName(schema.Advisory.Data.V1) ++ ").");
    }
}

// The failure paths are compile errors and cannot be unit-tested: a wrong
// verb, a missing/imperative body, and a mismatched body type each trip
// their own @compileError above.
test "assertRenderRoute accepts a conforming render route" {
    const Fixture = struct {
        pub fn @"POST _advisory/render @advisoryRender"(ctx: struct {
            body: schema.Advisory.Data.V1,
        }) void {
            _ = ctx;
        }
    };
    comptime assertRenderRoute(Fixture, "POST _advisory/render @advisoryRender");
}
