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

//! `WithAuth` — comptime route-list transform enforcing OIDC bearer auth.
//!
//! Wrapping is declaring: each wrapped route also carries a
//! `http.security.SecurityRequirement` metadata entry (via `wrapWith`), so
//! OpenAPI/introspection see exactly the routes that are actually enforced.
const std = @import("std");
const klib = @import("klib");
const core = @import("kw-core");
const http = @import("kw-http");

const dep = core.deps;
const EventPropertiesEx = core.event.ExtendedProperties;

const egress = @import("egress.zig");
const jwt = @import("jwt.zig");
const state_mod = @import("state.zig");
const resource = @import("resource.zig");
const Settings = @import("settings.zig").Settings;
const identity_mod = @import("identity.zig");
const Identity = identity_mod.Identity;

/// Cooldown between demand-driven refresh kicks.
const kick_cooldown_ms = 30 * std.time.ms_per_s;

/// Schedule a JWKS refresh through the egress queue, debounced by the
/// store. ONLY the key set is requested — the discovery document stays on
/// the cron cadence. The JWKS request needs the discovery document (it
/// cancels silently without one), so the kick only helps once discovery
/// has landed; before that the cron tick remains the sole warm-up path.
/// Best-effort: a missing shim binding (the app registered no
/// `egress.deps`) or a full queue just skips the kick — the cron schedule
/// remains the backstop.
fn kickKeysRefresh(inj: *dep.DepCtx, store: *state_mod.DiscoveryStore) void {
    const io = inj.require(std.Io) catch return;
    if (!store.shouldKickRefresh(io, std.Io.Clock.real.now(io).toMilliseconds(), kick_cooldown_ms)) return;
    const sched = inj.require(egress.Scheduler) catch return;
    sched.request(.{ .oidcJwks = .{} }, .{ .inj = inj }) catch {};
}

pub const Opts = struct {
    /// Scheme name used in OpenAPI `securitySchemes` and matched against the
    /// runtime `AuthSchemes` registry (see `di.extension`).
    scheme: []const u8 = "bearer",
    /// Documentation-only: recorded on the SecurityRequirement metadata,
    /// never enforced at runtime.
    scopes: []const []const u8 = &.{},
    /// Enforced at runtime: the token must carry every listed client role
    /// (`resource_access.<audience>.roles` — see `Identity.roles`) or the
    /// request is rejected with 403. Roles are the deployment's permission
    /// strings; checks the route split can't express go through
    /// `Identity.hasRole` in the handler instead.
    roles: []const []const u8 = &.{},
    /// The cookie a request without an `Authorization` header may carry the
    /// token in, for what a browser asks for by itself: `<img>`, `<audio>`
    /// and `<video>` can't send the header. Null accepts only the header.
    /// GET routes only, anything else doesn't compile: a browser also sends
    /// cookies with requests that another site makes it send. `setCookie`
    /// makes the cookie.
    cookie: ?[]const u8 = null,
};

/// The most a browser keeps of one cookie, with its name (RFC 6265bis). It
/// drops a bigger one without telling anyone.
pub const max_cookie = 4096;

pub const CookieError = error{ TokenExpired, TokenTooBig, OutOfMemory };

/// Hand the token of a verified request back as a cookie, for the routes
/// below `path` whose `Opts.cookie` is `name`. It ends with the token, so a
/// page calls the route that does this again after every refresh. That route
/// itself must be wrapped without `Opts.cookie`.
pub fn setCookie(res: *http.Response, identity: *const Identity, io: std.Io, name: []const u8, path: []const u8) CookieError!void {
    const now = std.Io.Clock.real.now(io).toSeconds();
    const age = try cookieAge(identity, now, name);
    res.setCookie(name, identity.token, .{
        .path = path,
        .max_age = age,
        .secure = true,
        .http_only = true,
        .same_site = .strict,
    }) catch return error.OutOfMemory; // It only writes to memory.
}

/// How many seconds the cookie may live.
fn cookieAge(identity: *const Identity, now: i64, name: []const u8) CookieError!i32 {
    if (name.len + identity.token.len > max_cookie) return error.TokenTooBig;
    const left = @as(i128, identity.claims.exp) - now;
    if (left <= 0) return error.TokenExpired;
    return std.math.lossyCast(i32, left);
}

const Presented = union(enum) {
    token: []const u8,
    nothing,
    /// There is a header, but no bearer token in it.
    malformed,
};

/// The token a request carries. The header wins, also when it is no good:
/// what a client says explicitly is never quietly replaced by a cookie.
fn presented(req: anytype, comptime cookie: ?[]const u8) Presented {
    if (req.header("authorization")) |header|
        return if (stripBearer(header)) |token| .{ .token = token } else .malformed;
    if (cookie) |name| if (req.cookies().get(name)) |token| if (token.len != 0) return .{ .token = token };
    return .nothing;
}

/// Strip a case-insensitive `Bearer ` prefix. Null when the header does not
/// carry a bearer token at all.
pub fn stripBearer(header: []const u8) ?[]const u8 {
    const prefix = "Bearer ";
    if (header.len <= prefix.len) return null;
    if (!std.ascii.startsWithIgnoreCase(header, prefix)) return null;
    return std.mem.trimStart(u8, header[prefix.len..], " ");
}

pub fn WithAuth(comptime routes: []const type, comptime opts: Opts) []const type {
    if (comptime routes.len == 0) return routes;

    comptime var nroutes: [routes.len]type = undefined;
    inline for (routes, 0..) |R, i| {
        if (opts.cookie != null and R.method != .get)
            @compileError("WithAuth: only GET routes can take the token from a cookie, not '" ++ R.id ++ "'");
        nroutes[i] = R.wrapWith(WrapRouteHandlers(opts).create, http.security.SecurityRequirement{
            .scheme = opts.scheme,
            .kind = .http_bearer,
            .scopes = opts.scopes,
        });
    }

    const out = nroutes;
    return &out;
}

fn WrapRouteHandlers(comptime opts: Opts) type {
    return struct {
        pub fn create(comptime HandlerFac: anytype) type {
            return struct {
                pub fn make(comptime Base: type) type {
                    const Handler = HandlerFac(Base);
                    return struct {
                        pub const CallContext = Handler.CallContext;

                        pub const Dependencies = Handler.Dependencies ++ .{
                            *Settings,
                            *state_mod.AuthState,
                            *state_mod.AuthCtx,
                            *state_mod.DiscoveryStore,
                        };

                        pub fn call(
                            inj: *dep.DepCtx,
                            ctx: CallContext,
                            evprop: EventPropertiesEx,
                        ) klib.meta.Return(Handler.call) {
                            const req = ctx.request;
                            const res = ctx.response;

                            const settings = try inj.require(*Settings);
                            const token = switch (presented(req, opts.cookie)) {
                                .token => |t| t,
                                .nothing => return fail(res, settings, null),
                                .malformed => return fail(res, settings, "invalid_request"),
                            };

                            const state = try inj.require(*state_mod.AuthState);
                            const auth_ctx = try inj.require(*state_mod.AuthCtx);
                            const store = try inj.require(*state_mod.DiscoveryStore);

                            // The pooled request allocator is a single 4KiB bump
                            // block — not enough for JWT parsing. Parse into a
                            // dedicated arena on the scoped ctx instead; the hub
                            // deconstructs it after the response is written.
                            const persistent = state.alloc orelse return error.NotInitialized;
                            auth_ctx.arena = std.heap.ArenaAllocator.init(persistent);
                            const arena = auth_ctx.arena.?.allocator();

                            // Verification is deliberately network-free: the
                            // egress driver keeps the store warm through the
                            // event queue (every IdP fetch is a recorded
                            // event). A key-set miss — no keys yet, or a
                            // token signed with an unknown kid (rotation) —
                            // still challenges, but also kicks a debounced
                            // JWKS refresh onto the queue so recovery is
                            // request-driven instead of waiting out the cron
                            // cadence.
                            var keyset = store.latestKeys(try inj.require(std.Io)) orelse {
                                kickKeysRefresh(inj, store);
                                return fail(res, settings, null);
                            };
                            const parsed = jwt.parse(arena, token, &keyset) catch |e| switch (e) {
                                error.OutOfMemory => return error.OutOfMemory,
                                error.InvalidKid => {
                                    kickKeysRefresh(inj, store);
                                    return fail(res, settings, "invalid_token");
                                },
                                else => return fail(res, settings, "invalid_token"),
                            };

                            const wk = store.wellKnown(try inj.require(std.Io)) orelse
                                return fail(res, settings, null);
                            jwt.validate(&parsed.claims, .{
                                .now = std.Io.Clock.real.now(try inj.require(std.Io)).toSeconds(),
                                .issuer = wk.issuer,
                                .audience = settings.audience,
                                .authorized_parties = settings.authorized_parties,
                            }) catch return fail(res, settings, "invalid_token");

                            const roles = try identity_mod.resourceRoles(
                                arena,
                                parsed.additional_claims,
                                settings.audience,
                            );

                            // Authenticated but not permitted is a different
                            // rejection: 403, and no challenge that a retry with
                            // fresh credentials could satisfy mechanically.
                            inline for (opts.roles) |required| {
                                const held = held: for (roles) |r| {
                                    if (std.mem.eql(u8, r, required)) break :held true;
                                } else false;
                                if (!held) {
                                    res.header("WWW-Authenticate", try challenge(res.arena, settings.resource, "insufficient_scope"));
                                    return error.Forbidden;
                                }
                            }

                            auth_ctx.identity = .{
                                .claims = parsed.claims,
                                .header = parsed.header,
                                .additional_claims = parsed.additional_claims,
                                .token = token,
                                .roles = roles,
                            };

                            return @call(.auto, Handler.call, .{ inj, ctx, evprop });
                        }

                        /// RFC 6750 challenge; the response body/status is
                        /// rendered by the error handler's Unauthorized mapping.
                        fn fail(res: anytype, settings: *const Settings, comptime code: ?[]const u8) klib.meta.Return(Handler.call) {
                            res.header("WWW-Authenticate", try challenge(res.arena, settings.resource, code));
                            return error.Unauthorized;
                        }

                        pub inline fn name(inj: *dep.DepCtx) ![]const u8 {
                            return @call(.auto, Handler.name, .{inj});
                        }
                    };
                }
            };
        }
    };
}

/// What a refused client is told: what was wrong with its token, and where to
/// read how to get one (RFC 9728, `resource.zig`).
fn challenge(arena: std.mem.Allocator, address: ?[]const u8, comptime code: ?[]const u8) ![]const u8 {
    const plain = if (code) |c| "Bearer error=\"" ++ c ++ "\"" else "Bearer";
    const at = address orelse return plain;
    return std.fmt.allocPrint(arena, plain ++ (if (code == null) " " else ", ") ++ "resource_metadata=\"{s}\"", .{try resource.metadataUrl(arena, at)});
}

test challenge {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = std.testing;
    try t.expectEqualStrings("Bearer", try challenge(a, null, null));
    try t.expectEqualStrings("Bearer error=\"invalid_token\"", try challenge(a, null, "invalid_token"));
    const where = "resource_metadata=\"https://x/.well-known/oauth-protected-resource/kwev\"";
    try t.expectEqualStrings("Bearer " ++ where, try challenge(a, "https://x/kwev", null));
    try t.expectEqualStrings("Bearer error=\"invalid_token\", " ++ where, try challenge(a, "https://x/kwev", "invalid_token"));
}

// Ref all decls — WithAuth/WrapRouteHandlers are generic; instantiated in
// root.zig's comptime block against a real route.
comptime {
    std.testing.refAllDecls(@This());
}

test "stripBearer" {
    try std.testing.expectEqualStrings("tok", stripBearer("Bearer tok").?);
    try std.testing.expectEqualStrings("tok", stripBearer("bearer tok").?);
    try std.testing.expectEqualStrings("tok", stripBearer("BEARER  tok").?);
    try std.testing.expect(stripBearer("Basic dXNlcjpwdw==") == null);
    try std.testing.expect(stripBearer("Bearer") == null);
    try std.testing.expect(stripBearer("") == null);
    try std.testing.expect(stripBearer("Bearertok") == null);
}

test "the token comes from the header, and from the cookie only where that is allowed" {
    const Fake = struct {
        authorization: ?[]const u8 = null,
        cookie: []const u8 = "",

        fn header(self: @This(), name: []const u8) ?[]const u8 {
            std.debug.assert(std.mem.eql(u8, name, "authorization"));
            return self.authorization;
        }

        fn cookies(self: @This()) http.Request.Cookie {
            return .{ .header = self.cookie };
        }
    };
    const t = std.testing;
    const both: Fake = .{ .authorization = "Bearer h", .cookie = "a=1; kw=c" };
    try t.expectEqualStrings("h", presented(both, "kw").token);
    const only: Fake = .{ .cookie = "a=1; kw=c" };
    try t.expectEqualStrings("c", presented(only, "kw").token);
    try t.expectEqual(.nothing, presented(only, null));
    try t.expectEqual(.nothing, presented(only, "k"));
    try t.expectEqual(.nothing, presented(Fake{ .cookie = "kw=" }, "kw"));
    try t.expectEqual(.nothing, presented(Fake{}, "kw"));
    try t.expectEqual(.malformed, presented(Fake{ .authorization = "Basic x", .cookie = "kw=c" }, "kw"));
}

test "a cookie ends with its token and is never too big to be kept" {
    const t = std.testing;
    const big: [max_cookie]u8 = @splat('x');
    var id: Identity = .{ .token = "a.b.c", .claims = .{ .exp = 1300 } };
    try t.expectEqual(300, try cookieAge(&id, 1000, "kw"));
    try t.expectError(error.TokenExpired, cookieAge(&id, 1300, "kw"));
    id.claims.exp = std.math.maxInt(u64);
    try t.expectEqual(std.math.maxInt(i32), try cookieAge(&id, 1000, "kw"));
    id.token = big[0 .. max_cookie - 2];
    _ = try cookieAge(&id, 1000, "kw");
    id.token = big[0 .. max_cookie - 1];
    try t.expectError(error.TokenTooBig, cookieAge(&id, 1000, "kw"));
}
