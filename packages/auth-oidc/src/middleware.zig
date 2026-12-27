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
};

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

                            const raw_header = req.header("authorization") orelse
                                return fail(res, null);
                            const token = stripBearer(raw_header) orelse
                                return fail(res, "invalid_request");

                            const settings = try inj.require(*Settings);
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
                                return fail(res, null);
                            };
                            const parsed = jwt.parse(arena, token, &keyset) catch |e| switch (e) {
                                error.OutOfMemory => return error.OutOfMemory,
                                error.InvalidKid => {
                                    kickKeysRefresh(inj, store);
                                    return fail(res, "invalid_token");
                                },
                                else => return fail(res, "invalid_token"),
                            };

                            const wk = store.wellKnown(try inj.require(std.Io)) orelse
                                return fail(res, null);
                            jwt.validate(&parsed.claims, .{
                                .now = std.Io.Clock.real.now(try inj.require(std.Io)).toSeconds(),
                                .issuer = wk.issuer,
                                .audience = settings.audience,
                                .authorized_parties = settings.authorized_parties,
                            }) catch return fail(res, "invalid_token");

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
                                    res.header("WWW-Authenticate", "Bearer error=\"insufficient_scope\"");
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
                        fn fail(res: anytype, comptime code: ?[]const u8) klib.meta.Return(Handler.call) {
                            const challenge = if (code) |c|
                                "Bearer error=\"" ++ c ++ "\""
                            else
                                "Bearer";
                            res.header("WWW-Authenticate", challenge);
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
