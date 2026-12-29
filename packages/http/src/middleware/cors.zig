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

pub const std = @import("std");
pub const klib = @import("klib");
pub const dep = @import("kw-core").deps;
pub const response = @import("../http/response.zig");
pub const http = @import("../template.zig");
pub const driver = @import("../http.zig");
pub const mem = @import("kw-core").mem;

const EventPropertiesEx = @import("kw-core").event.ExtendedProperties;
const Statuses = packed struct(u9) {
    get: u1 = 0,
    head: u1 = 0,
    post: u1 = 0,
    put: u1 = 0,
    delete: u1 = 0,
    connect: u1 = 0,
    options: u1 = 0,
    trace: u1 = 0,
    patch: u1 = 0,
};

pub const Config = struct {
    /// `https://app.example.org`, or `https://*.example.org` for every
    /// subdomain at any depth (not `example.org` itself). The scheme always
    /// has to match, and so does the port, which a pattern can name:
    /// `http://*.example.org:8080`.
    allowed_origins: []const []const u8,
    /// Response headers that scripts of another origin may read. Without
    /// being listed here, `X-Correlation-Id` for one is hidden from them.
    exposed_headers: []const []const u8 = &.{},
    /// Whether pages of the allowed origins may send and be given cookies
    /// (`fetch` with `credentials: "include"`). Browsers then take `*` in the
    /// other headers for a name, so of the request headers only
    /// `Authorization`, `Content-Type` and `X-Correlation-Id`, which keeps a
    /// request in the page's trace, are allowed.
    allow_credentials: bool = false,

    /// Whether `origin` (the request's `Origin`) is allowed. The middleware
    /// only leaves out the headers for one that isn't: the request still runs.
    /// A route that must not serve other origins has to ask here itself.
    pub fn allows(self: *const Config, origin: []const u8) bool {
        // FIXME: This should build a StringMap once instead of linear searching.
        // Config doesn't change atm.
        for (self.allowed_origins) |allowed| {
            if (matches(allowed, origin)) return true;
        }
        return false;
    }
};

fn matches(allowed: []const u8, origin: []const u8) bool {
    const star = std.mem.indexOf(u8, allowed, "://*.") orelse return std.mem.eql(u8, allowed, origin);
    const scheme = allowed[0 .. star + "://".len];
    // With its dot, so that `evilexample.org` isn't one of `*.example.org`.
    const domain = allowed[star + "://*".len ..];
    if (!std.mem.startsWith(u8, origin, scheme) or !std.mem.endsWith(u8, origin, domain)) return false;
    if (origin.len <= scheme.len + domain.len) return false;
    for (origin[scheme.len .. origin.len - domain.len]) |c| switch (c) {
        'a'...'z', '0'...'9', '-', '.', '_' => {},
        else => return false,
    };
    return true;
}

const RType = response.Json(struct {}, &.{
    .no_content,
    .bad_request,
});

const PreflightRouteHandlers = struct {
    pub fn create(comptime cache: Statuses) type {
        comptime var method_payload: []const u8 = "";
        for (0..@bitSizeOf(Statuses)) |i| {
            const tag: http.Parser.HttpVerb = @fromBackingInt(@intCast(i));
            const name = @tagName(tag);
            const v = @field(cache, name);
            if (v == 1) {
                var buf: [name.len]u8 = undefined;
                method_payload = method_payload ++ "," ++ std.ascii.upperString(&buf, name);
            }
        }
        method_payload = method_payload[1..];
        return struct {
            pub fn make(comptime Base: type) type {
                _ = Base;
                return struct {
                    pub const CallContext = struct {
                        request: *driver.Request,
                        response: *driver.Response,
                    };

                    pub const Dependencies: []const type = &.{
                        mem.ScopedAllocator,
                        *Config,
                    };

                    pub fn call(
                        inj: *dep.DepCtx,
                        ctx: CallContext,
                        evprop: EventPropertiesEx,
                    ) !*anyopaque {
                        _ = evprop;
                        const arena = try inj.require(mem.ScopedAllocator);
                        const alloc = arena.value;
                        const r = try alloc.create(RType);
                        errdefer alloc.destroy(r);
                        const req = ctx.request;
                        const res = ctx.response;
                        const origin = req.header("origin");

                        if (origin == null) {
                            res.status = 400;
                            const rtype: RType = .{
                                .value = .{
                                    .bad_request = .{
                                        .type = error.MalformedRequest,
                                        .title = "Malformed Request",
                                        .details = "Received a CORS pre-flight with no Origin",
                                        .instance = "TODO",
                                    },
                                },
                            };
                            r.* = rtype;
                            return @ptrCast(@alignCast(r));
                        }

                        // NOTE: Maybe we should cache this
                        const conf = try inj.require(*Config);
                        const is_allowed = conf.allows(origin.?);
                        if (is_allowed) {
                            res.header("Access-Control-Allow-Origin", origin.?);
                            res.header("Access-Control-Allow-Methods", method_payload);
                            // The wildcard leaves out Authorization.
                            res.header("Access-Control-Allow-Headers", if (conf.allow_credentials) "Authorization, Content-Type, X-Correlation-Id" else "*, Authorization");
                            if (conf.allow_credentials) res.header("Access-Control-Allow-Credentials", "true");
                            res.header("Vary", "Origin");
                        }

                        const rtype: RType = .{
                            .value = .{
                                .no_content = {},
                            },
                        };
                        r.* = rtype;
                        return @ptrCast(@alignCast(r));
                    }
                };
            }
        };
    }
};

fn upcaseMethod(comptime method: []const u8) []const u8 {
    const method_payload = comptime blk: {
        var buf: [method.len]u8 = undefined;
        _ = std.ascii.upperString(
            &buf,
            method,
        );
        break :blk buf;
    };

    return &method_payload;
}

const WrapRouteHandlers = struct {
    pub fn create(comptime HandlerFac: anytype) type {
        return struct {
            pub fn make(comptime Base: type) type {
                const Handler = HandlerFac(Base);
                return struct {
                    pub const CallContext = Handler.CallContext;

                    pub const Dependencies: []const type = &Handler.Dependencies ++ .{*Config};

                    pub fn call(
                        inj: *dep.DepCtx,
                        ctx: CallContext,
                        evprop: EventPropertiesEx,
                    ) !*anyopaque {
                        const req = ctx.request;
                        const res = ctx.response;
                        const origin = req.header("origin");

                        if (origin) |o| {
                            // NOTE: Maybe we should cache this
                            const conf = try inj.require(*Config);
                            const is_allowed = conf.allows(o);

                            if (is_allowed) {
                                res.header("Access-Control-Allow-Origin", origin.?);
                                if (conf.allow_credentials) res.header("Access-Control-Allow-Credentials", "true");
                                if (conf.exposed_headers.len > 0) {
                                    res.header("Access-Control-Expose-Headers", try std.mem.join(res.arena, ", ", conf.exposed_headers));
                                }
                            }
                            res.header("Vary", "Origin");
                        }

                        return @call(.auto, Handler.call, .{ inj, ctx, evprop });
                    }

                    pub inline fn name(inj: *dep.DepCtx) ![]const u8 {
                        return @call(.auto, Handler.name, .{inj});
                    }
                };
            }
        };
    }
};

pub fn WithCors(comptime routes: []const type) []const type {
    if (comptime routes.len == 0) return routes;
    comptime var nroutes: [routes.len]type = undefined;
    comptime var mroutes: [routes.len]type = undefined;
    comptime var count = 0;

    const map = comptime blk: {
        @setEvalBranchQuota(routes.len * 600 + 1000);
        const P = struct { []const u8, u32 };
        const E = struct { []const u8, Statuses };
        var pre_entries: []const P = &.{};
        for (routes, 0..) |R, i| {
            R.requires(.route);
            pre_entries = pre_entries ++ .{P{ R.query(.route).canonic(), i }};
        }
        const pre = std.StaticStringMap(u32).initComptime(pre_entries);
        var entries: [pre_entries.len]E = @splat(E{ "__none__", .{} });

        for (routes) |R| {
            {
                R.requires(.method);
                R.requires(.route);
                @setEvalBranchQuota(routes.len * 300);
                const c = R.query(.route).canonic();
                const i = pre.get(c) orelse @compileError("Bug: Route not registered in pre-map");
                entries[i].@"0" = c;
                var new = entries[i].@"1";
                switch (R.query(.method)) {
                    inline else => |m| {
                        @field(new, @tagName(m)) = 1;
                    },
                }
                entries[i].@"1" = new;
            }
        }
        {
            @setEvalBranchQuota(routes.len * 300);
            break :blk std.StaticStringMap(Statuses).initComptime(entries);
        }
    };

    inline for (routes, 0..) |R, i| {
        comptime {
            R.requires(.method);
            R.requires(.route);
            R.requires(.response);
            const cur = R.query(.method);
            const route = R.query(.route);
            const cache = map.get(route.canonic()) orelse @compileError("Bug: Route not registered in map");
            const flags: u9 = @bitCast(cache);
            const earliest = @ctz(flags);
            const tag: http.Parser.HttpVerb = @fromBackingInt(@intCast(earliest));
            if (cache.options == 0 and cur == tag) {
                var new_route = route;
                new_route.method = .options;
                new_route.identifier = "[CORS] " ++ route.identifier;
                new_route.raw = "";

                // Preflight is a synthetic anonymous-access route: shed any
                // metadata (e.g. auth requirements) inherited from the
                // original via swap.
                nroutes[count] = R.swap(PreflightRouteHandlers.create(cache).make)
                    .mod(.{ .method = .options })
                    .mod(.{ .route = new_route })
                    .mod(.{ .response = RType })
                    .withMeta(.{});
                count += 1;
            }
            mroutes[i] = R.wrap(WrapRouteHandlers.create);
        }
    }

    return mroutes ++ nroutes[0..count];
}

test "allowed origins: exact and by subdomain" {
    const conf: Config = .{ .allowed_origins = &.{ "https://one.example.net", "https://*.example.org", "http://*.example.org:8080" } };
    for ([_][]const u8{
        "https://one.example.net",
        "https://a.example.org",
        "https://a-1.b.example.org",
        "http://a.example.org:8080",
    }) |origin| {
        errdefer std.debug.print("{s}\n", .{origin});
        try std.testing.expect(conf.allows(origin));
    }
    for ([_][]const u8{
        "",
        "null",
        "https://",
        "https://example.org",
        "https://.example.org",
        "https://evilexample.org",
        "https://a.example.org.evil.net",
        "https://evil.net/.example.org",
        "https://evil.net#.example.org",
        "https://evil.net:1.example.org",
        "http://a.example.org",
        "https://a.example.org:8080",
        "https://two.example.net",
        "https://a.one.example.net",
        "https://*.example.org",
    }) |origin| {
        errdefer std.debug.print("{s}\n", .{origin});
        try std.testing.expect(!conf.allows(origin));
    }
}
