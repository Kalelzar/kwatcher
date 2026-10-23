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

//! Ingress route parsing: the shared grammar (kw-http-core) plus the
//! ingress-specific generation stage (`RouteGen`), which types captures out
//! of the handler's first parameter and `[param]` segments out of the
//! driver's RouteContext.

const std = @import("std");
const Resolver = @import("kw-core").resolver.Resolver;

const grammar = @import("kw-http-core").grammar;
pub const Lexer = grammar.Lexer;
pub const Parser = grammar.Parser;

pub const RouteGen = struct {
    pub const Segment = union(enum) {
        static: []const u8,
        capture: struct {
            type: type,
            name: []const u8,
            wildcard: bool,
        },
        parameter: struct {
            type: type,
            name: []const u8,
            spread: bool,
        },
        compound: []const Segment,
    };

    pub const Route = struct {
        method: Parser.HttpVerb,
        modifiers: Parser.Mods,
        identifier: []const u8,
        raw: []const u8 = "",
        path: []const Segment,

        pub fn canonic(comptime self: Route) []const u8 {
            comptime var route: []const u8 = "";
            inline for (self.path) |segm| {
                comptime {
                    switch (segm) {
                        inline .static => |s| route = route ++ "/" ++ s,
                        inline .capture => |c| route = route ++ "/" ++ if (c.wildcard) "*" else "" ++ c.name,
                        inline else => |_, s| @compileError("Not implemented: " ++ @tagName(s)),
                    }
                }
            }

            return route;
        }
    };

    pub fn gen(comptime Context: type, comptime Source: type, comptime field_name: []const u8) Route {
        return genFor(Context, @TypeOf(@field(Source, field_name)), field_name);
    }

    pub fn genFor(comptime Context: type, comptime Fn: type, comptime template: []const u8) Route {
        const Fn_ti = @typeInfo(Fn);
        switch (Fn_ti) {
            .@"fn" => |fn_typeinfo| {
                const parsed = comptime Parser.parse(template);
                if (comptime std.meta.activeTag(parsed) != .route) @compileError("Expected route template to parse into a route: " ++ template);
                const route = parsed.route;
                const method = route.verb;
                const modifiers = route.modifiers;
                const identifier = route.identifier orelse template;
                const path = route.path;
                const Segments = comptime genRoute(Context, fn_typeinfo, path, &.{});
                const R = Route{
                    .method = method,
                    .modifiers = modifiers,
                    .identifier = identifier,
                    .raw = template,
                    .path = Segments,
                };
                return R;
            },
            else => @compileError("Invalid route source. Expected function."),
        }
    }

    fn genRoute(comptime Context: type, comptime Fn: std.lang.Type.Fn, comptime path: *const Parser.Node, comptime segments: []const Segment) []const Segment {
        switch (path.*) {
            .root => return segments,
            .static_path_segment => |s| {
                const next = segments ++ .{Segment{
                    .static = s.segm,
                }};
                if (comptime s.next) |n| {
                    return genRoute(Context, Fn, n, next);
                }
                return next;
            },
            .path_capture => |c| {
                if (comptime Fn.param_types.len < 1) @compileError("Cannot capture without a target.");
                const Head = Fn.param_types[0] orelse @compileError("Invalid capture type");
                const CaptureType = Resolver(Head).resolveType("captures." ++ c.pattern);

                // TODO: We should verify that the type is parsable from a string.

                const next = segments ++ .{Segment{
                    .capture = .{
                        .type = CaptureType,
                        .name = c.pattern,
                        .wildcard = c.wildcard,
                    },
                }};
                if (comptime c.next) |n| {
                    return genRoute(Context, Fn, n, next);
                }

                return next;
            },
            .path_parameter => |c| {
                const ParameterType = Resolver(Context).resolveType(c.pattern);

                if (comptime c.spread) {
                    const ti: std.lang.Type = @typeInfo(ParameterType);
                    switch (ti) {
                        .pointer => |p| {
                            if (p.size != .slice) @compileError("Invalid context spread type: " ++ @typeName(ParameterType));
                        },
                        else => @compileError("Invalid context spread type: " ++ @typeName(ParameterType)),
                    }
                }

                //TODO: We should verify that the type is formattable into a string.

                const next = segments ++ .{Segment{
                    .parameter = .{
                        .type = ParameterType,
                        .name = c.pattern,
                        .spread = c.spread,
                    },
                }};
                if (comptime c.next) |n| {
                    return genRoute(Context, Fn, n, next);
                }
                return next;
            },
            .composite_segment => |c| {
                const s1 = comptime genRoute(Context, Fn, c.left, &.{});
                const s2 = comptime genRoute(Context, Fn, c.right, s1);
                const s: []const Segment = s2[0..2];
                const rest = s2[2..];
                return segments ++ .{Segment{
                    .compound = s,
                }} ++ rest;
            },
            inline else => @compileError("Not Implemented"),
        }
    }

    test "Generate basic Get route" {
        const T = struct {};

        const H = struct {
            pub fn @"GET /api/v1/route"() T {
                return .{};
            }
        };

        const route = comptime gen(struct {}, H, "GET /api/v1/route");
        try std.testing.expectEqual(.get, route.method);
        try std.testing.expectEqual(false, route.modifiers.provider);
        try std.testing.expectEqualStrings("GET /api/v1/route", route.identifier);
        try std.testing.expectEqual(3, route.path.len);
    }

    test "Generate root Get route" {
        const T = struct {};

        const H = struct {
            pub fn @"GET /"() T {
                return .{};
            }
        };

        const route = comptime gen(struct {}, H, "GET /");
        try std.testing.expectEqual(.get, route.method);
        try std.testing.expectEqual(false, route.modifiers.provider);
        try std.testing.expectEqualStrings("GET /", route.identifier);
        try std.testing.expectEqual(0, route.path.len);
    }

    test "Generate Get route with captures" {
        const T = struct {};

        const H = struct {
            pub fn @"GET /api/v1/route/{id}"(target: struct {
                captures: struct {
                    id: u64,
                },
            }) T {
                _ = target;
                return .{};
            }
        };

        const route = comptime gen(struct {}, H, "GET /api/v1/route/{id}");
        try std.testing.expectEqual(.get, route.method);
        try std.testing.expectEqual(false, route.modifiers.provider);
        try std.testing.expectEqualStrings("GET /api/v1/route/{id}", route.identifier);
        try std.testing.expectEqual(4, route.path.len);
        try std.testing.expectEqualStrings("api", route.path[0].static);
        try std.testing.expectEqualStrings("v1", route.path[1].static);
        try std.testing.expectEqualStrings("route", route.path[2].static);
        try std.testing.expectEqualStrings("id", route.path[3].capture.name);
        try std.testing.expectEqual(u64, route.path[3].capture.type);
        try std.testing.expectEqual(false, route.path[3].capture.wildcard);
    }

    test "Generate Get route with composite captures" {
        const T = struct {};

        const H = struct {
            pub fn @"GET /api/v1/route/{id}${*action}"(target: struct {
                captures: struct {
                    id: u64,
                    action: []const u8,
                },
            }) T {
                _ = target;
                return .{};
            }
        };

        const route = comptime gen(struct {}, H, "GET /api/v1/route/{id}${*action}");
        try std.testing.expectEqual(.get, route.method);
        try std.testing.expectEqual(false, route.modifiers.provider);
        try std.testing.expectEqualStrings("GET /api/v1/route/{id}${*action}", route.identifier);
        try std.testing.expectEqual(4, route.path.len);
        try std.testing.expectEqualStrings("api", route.path[0].static);
        try std.testing.expectEqualStrings("v1", route.path[1].static);
        try std.testing.expectEqualStrings("route", route.path[2].static);
        const compound = comptime route.path[3].compound;
        try std.testing.expectEqual(2, compound.len);
        try std.testing.expectEqualStrings("id", compound[0].capture.name);
        try std.testing.expectEqual(u64, compound[0].capture.type);
        try std.testing.expectEqual(false, compound[0].capture.wildcard);
        const inner = compound[1].compound;
        try std.testing.expectEqual(2, inner.len);
        try std.testing.expectEqualStrings("$", inner[0].static);
        try std.testing.expectEqualStrings("action", inner[1].capture.name);
        try std.testing.expectEqual([]const u8, inner[1].capture.type);
        try std.testing.expectEqual(true, inner[1].capture.wildcard);
    }

    test "Generate Get route with params" {
        const T = struct {};
        const Context = struct { id: u64 };

        const H = struct {
            pub fn @"GET /api/v1/route/[id]"() T {
                return .{};
            }
        };

        const route = comptime gen(Context, H, "GET /api/v1/route/[id]");
        try std.testing.expectEqual(.get, route.method);
        try std.testing.expectEqual(false, route.modifiers.provider);
        try std.testing.expectEqualStrings("GET /api/v1/route/[id]", route.identifier);
        try std.testing.expectEqual(4, route.path.len);
        try std.testing.expectEqualStrings("api", route.path[0].static);
        try std.testing.expectEqualStrings("v1", route.path[1].static);
        try std.testing.expectEqualStrings("route", route.path[2].static);
        try std.testing.expectEqualStrings("id", route.path[3].parameter.name);
        try std.testing.expectEqual(u64, route.path[3].parameter.type);
        try std.testing.expectEqual(false, route.path[3].parameter.spread);
    }

    test "Generate Get route with compound parameters" {
        const T = struct {};
        const Context = struct { id: []const u64, user_id: []const u8 };

        const H = struct {
            pub fn @"GET /api/v1/route/[user_id]-[...id]/get"() T {
                return .{};
            }
        };

        const route = comptime gen(Context, H, "GET /api/v1/route/[user_id]-[...id]/get");
        try std.testing.expectEqual(.get, route.method);
        try std.testing.expectEqual(false, route.modifiers.provider);
        try std.testing.expectEqualStrings("GET /api/v1/route/[user_id]-[...id]/get", route.identifier);
        try std.testing.expectEqual(5, route.path.len);
        try std.testing.expectEqualStrings("api", route.path[0].static);
        try std.testing.expectEqualStrings("v1", route.path[1].static);
        try std.testing.expectEqualStrings("route", route.path[2].static);
        const compound = comptime route.path[3].compound;
        try std.testing.expectEqual(2, compound.len);
        try std.testing.expectEqualStrings("user_id", compound[0].parameter.name);
        try std.testing.expectEqual([]const u8, compound[0].parameter.type);
        try std.testing.expectEqual(false, compound[0].parameter.spread);
        const inner = compound[1].compound;
        try std.testing.expectEqual(2, inner.len);
        try std.testing.expectEqualStrings("-", inner[0].static);
        try std.testing.expectEqualStrings("id", inner[1].parameter.name);
        try std.testing.expectEqual([]const u64, inner[1].parameter.type);
        try std.testing.expectEqual(true, inner[1].parameter.spread);
        try std.testing.expectEqualStrings("get", route.path[4].static);
    }

    test "Generate Post route" {
        const T = struct {};

        const H = struct {
            pub fn @"POST /api/v1/resource"() T {
                return .{};
            }
        };

        const route = comptime gen(struct {}, H, "POST /api/v1/resource");
        try std.testing.expectEqual(.post, route.method);
        try std.testing.expectEqual(false, route.modifiers.provider);
        try std.testing.expectEqualStrings("POST /api/v1/resource", route.identifier);
        try std.testing.expectEqual(3, route.path.len);
        try std.testing.expectEqualStrings("api", route.path[0].static);
        try std.testing.expectEqualStrings("v1", route.path[1].static);
        try std.testing.expectEqualStrings("resource", route.path[2].static);
    }

    test "Generate Delete route" {
        const T = struct {};

        const H = struct {
            pub fn @"DELETE /api/v1/resource/{id}"(target: struct {
                captures: struct { id: u64 },
            }) T {
                _ = target;
                return .{};
            }
        };

        const route = comptime gen(struct {}, H, "DELETE /api/v1/resource/{id}");
        try std.testing.expectEqual(.delete, route.method);
        try std.testing.expectEqual(false, route.modifiers.provider);
        try std.testing.expectEqual(4, route.path.len);
        try std.testing.expectEqualStrings("id", route.path[3].capture.name);
    }

    test "Generate Put route" {
        const T = struct {};

        const H = struct {
            pub fn @"PUT /resource"() T {
                return .{};
            }
        };

        const route = comptime gen(struct {}, H, "PUT /resource");
        try std.testing.expectEqual(.put, route.method);
    }

    test "Generate Patch route" {
        const T = struct {};

        const H = struct {
            pub fn @"PATCH /resource"() T {
                return .{};
            }
        };

        const route = comptime gen(struct {}, H, "PATCH /resource");
        try std.testing.expectEqual(.patch, route.method);
    }

    test "Generate route with provide modifier" {
        const T = struct {};

        const H = struct {
            pub fn @"PROVIDE GET /api/v1/config"() T {
                return .{};
            }
        };

        const route = comptime gen(struct {}, H, "PROVIDE GET /api/v1/config");
        try std.testing.expectEqual(.get, route.method);
        try std.testing.expectEqual(true, route.modifiers.provider);
        try std.testing.expectEqualStrings("PROVIDE GET /api/v1/config", route.identifier);
        try std.testing.expectEqual(3, route.path.len);
    }

    test "Generate route with custom identifier" {
        const T = struct {};

        const H = struct {
            pub fn @"GET /api/v1/users @listUsers"() T {
                return .{};
            }
        };

        const route = comptime gen(struct {}, H, "GET /api/v1/users @listUsers");
        try std.testing.expectEqual(.get, route.method);
        try std.testing.expectEqualStrings("listUsers", route.identifier);
        try std.testing.expectEqual(3, route.path.len);
    }

    test "Generate route with wildcard capture" {
        const T = struct {};

        const H = struct {
            pub fn @"GET /files/{*path}"(target: struct {
                captures: struct { path: []const u8 },
            }) T {
                _ = target;
                return .{};
            }
        };

        const route = comptime gen(struct {}, H, "GET /files/{*path}");
        try std.testing.expectEqual(.get, route.method);
        try std.testing.expectEqual(2, route.path.len);
        try std.testing.expectEqualStrings("files", route.path[0].static);
        try std.testing.expectEqualStrings("path", route.path[1].capture.name);
        try std.testing.expectEqual([]const u8, route.path[1].capture.type);
        try std.testing.expectEqual(true, route.path[1].capture.wildcard);
    }

    test "Generate route with spread parameter" {
        const T = struct {};
        const Context = struct { ids: []const u64 };

        const H = struct {
            pub fn @"GET /api/items/[...ids]"() T {
                return .{};
            }
        };

        const route = comptime gen(Context, H, "GET /api/items/[...ids]");
        try std.testing.expectEqual(.get, route.method);
        try std.testing.expectEqual(3, route.path.len);
        try std.testing.expectEqualStrings("api", route.path[0].static);
        try std.testing.expectEqualStrings("items", route.path[1].static);
        try std.testing.expectEqualStrings("ids", route.path[2].parameter.name);
        try std.testing.expectEqual([]const u64, route.path[2].parameter.type);
        try std.testing.expectEqual(true, route.path[2].parameter.spread);
    }

    test "Generate route with mixed captures and parameters" {
        const T = struct {};
        const Context = struct { version: []const u8 };

        const H = struct {
            pub fn @"GET /api/[version]/resource/{id}"(target: struct {
                captures: struct { id: u64 },
            }) T {
                _ = target;
                return .{};
            }
        };

        const route = comptime gen(Context, H, "GET /api/[version]/resource/{id}");
        try std.testing.expectEqual(.get, route.method);
        try std.testing.expectEqual(4, route.path.len);
        try std.testing.expectEqualStrings("api", route.path[0].static);
        try std.testing.expectEqualStrings("version", route.path[1].parameter.name);
        try std.testing.expectEqual([]const u8, route.path[1].parameter.type);
        try std.testing.expectEqual(false, route.path[1].parameter.spread);
        try std.testing.expectEqualStrings("resource", route.path[2].static);
        try std.testing.expectEqualStrings("id", route.path[3].capture.name);
        try std.testing.expectEqual(u64, route.path[3].capture.type);
        try std.testing.expectEqual(false, route.path[3].capture.wildcard);
    }
};

test {
    _ = RouteGen;
}
