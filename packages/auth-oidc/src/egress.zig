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

//! OIDC discovery + JWKS as egress driver routes, so every runtime IdP
//! fetch goes through the event queue — recorded by kwev, correlation-
//! stamped, pooled and TLS-pinnable like any other egress traffic.
//!
//! The package cannot own a driver (drivers are app-registered), so this is
//! the `protocol.use(...)` shape: the app mounts `Routes` on an egress
//! driver of its own and schedules the refresh. Required app wiring:
//!
//! ```zig
//! // RouteContext gains the fragment, under the field name `oidc`
//! // (the spread segment below resolves `oidc.well_known_path`):
//! const RouteContext = struct {
//!     ...,
//!     oidc: auth_oidc.egress.Context = .{},
//! };
//! // filled at startup from the auth settings:
//! ctx.oidc.well_known_path = auth_oidc.egress.pathOf(config.auth.well_known);
//!
//! const oidc_driver = client.Driver
//!     .new(.oidc)
//!     .config("driver.oidc") // base_uri = the IdP origin
//!     .listen(true).jobs(1)
//!     .routes(client.From(auth_oidc.egress.Routes, RouteContext))
//!     .build();
//!
//! // ONE store at .all serves every enforced scope (audiences differ,
//! // the provider documents do not):
//! .static(.all, &discovery_store_ctx)
//!
//! // the scheduler shim bridge (lets the packaged refresh timer — and any
//! // handler — inject `egress.Scheduler` without knowing the driver key):
//! .with(.oidc, auth_oidc.egress.deps(drivers.drivers), allocator)
//!
//! // and the packaged cron schedule keeps it warm:
//! .routes(... ++ cron.From(auth_oidc.Timers))
//! ```
//!
//! Introspect-time and docgen-time fetches (token exchanges, host-graph
//! discovery) stay one-shot `std.http.Client` calls: there is no queue, no
//! recorder, and no driver in those contexts.

const std = @import("std");
const client = @import("kw-http-client");
const dep = @import("kw-core").deps;
const Drivers = @import("kw-core").driver.Drivers;

const state_mod = @import("state.zig");
const DiscoveryStore = state_mod.DiscoveryStore;

const log = std.log.scoped(.auth);

/// RouteContext fragment; the app embeds it as a field named `oidc`.
pub const Context = struct {
    /// The path portion of the well-known URL (the origin lives in the
    /// driver's `base_uri` config). Spliced verbatim by the spread segment.
    well_known_path: []const u8 = "",
};

/// The path portion (with leading '/') of a full URL — feeds
/// `Context.well_known_path` from `Settings.well_known`.
pub fn pathOf(url: []const u8) []const u8 {
    const scheme_end = if (std.mem.find(u8, url, "://")) |i| i + 3 else 0;
    const path_start = std.mem.findScalarPos(u8, url, scheme_end, '/') orelse return "/";
    return url[path_start..];
}

pub const Routes = struct {
    /// The provider's discovery document. The raw bytes go to the store,
    /// which change-detects and parses them into its own allocator (the
    /// response body here lives in the request's scope arena).
    pub const @"GET /[...oidc.well_known_path] @oidcDiscovery" = struct {
        pub fn request() void {}

        pub fn ok(
            rctx: struct { body: []const u8 },
            store: *DiscoveryStore,
            inj: *dep.DepCtx,
        ) !void {
            try store.installWellKnown(try inj.require(std.Io), rctx.body);
            log.debug("oidc discovery document refreshed", .{});
            // A JWKS fetch scheduled alongside this discovery (cold start)
            // cancelled silently — there was no jwks_uri to aim it at yet.
            // Now there is: chain the fetch instead of leaving bearer
            // verification keyless until the next scheduled tick.
            // Body-required (not a param): `Scheduler` is built from these
            // very routes, so naming it in the signature is a type loop.
            if (store.latestKeys(try inj.require(std.Io)) == null) {
                const sched = try inj.require(Scheduler);
                try sched.request(.{ .oidcJwks = .{} }, .{ .inj = inj });
            }
        }

        pub fn @"error"(rctx: struct { status: std.http.Status }) void {
            log.warn("oidc discovery refresh rejected upstream: {d}", .{@backingInt(rctx.status)});
        }

        pub fn failed(rctx: struct { err: anyerror }) void {
            log.warn("oidc discovery refresh transport failure: {t}", .{rctx.err});
        }
    };

    /// The JWKS. Its URL comes out of the discovery document at runtime, so
    /// the request re-aims itself via the base_uri override; until the first
    /// discovery refresh lands it cancels silently (the next schedule tick
    /// picks it up).
    ///
    /// Raw DepCtx in `request` is deliberate (third documented exception to
    /// the deps-as-args convention): the store dependency is *optionally
    /// available* semantics-wise — a missing value must cancel the request,
    /// not fail dependency resolution.
    pub const @"GET / @oidcJwks" = struct {
        pub fn request(inj: *dep.DepCtx) ?client.Request(struct {}, void) {
            const store = inj.require(*DiscoveryStore) catch return null;
            const io = inj.require(std.Io) catch return null;
            const wk = store.wellKnown(io) orelse return null;
            return .{ .base_uri = wk.jwks_uri };
        }

        pub fn ok(rctx: struct { body: []const u8 }, store: *DiscoveryStore, io: std.Io) !void {
            try store.installKeys(io, rctx.body);
            log.debug("oidc key set refreshed", .{});
        }

        pub fn @"error"(rctx: struct { status: std.http.Status }) void {
            log.warn("oidc jwks refresh rejected upstream: {d}", .{@backingInt(rctx.status)});
        }

        pub fn failed(rctx: struct { err: anyerror }) void {
            log.warn("oidc jwks refresh transport failure: {t}", .{rctx.err});
        }
    };
};

/// Minimal context with just the fields our route templates reference —
/// enough to parse the routes for the shim without the app's full context.
const ShimContext = struct { oidc: Context = .{} };

/// Type-erased scheduler over the egress routes: the packaged refresh timer
/// (and any handler in this package) injects this type via DI, since the
/// app-chosen driver key — and thus the real scheduler type — is unknown
/// here. Apps bind it to the real scheduler with `deps(...)` below.
pub const Scheduler = client.ClientSchedulerShim(client.From(Routes, ShimContext));

/// DepHub extension binding `Scheduler` to the real scheduler of the egress
/// driver the app mounted `Routes` on: apply it in that driver's category —
/// `.with(.oidc, auth_oidc.egress.deps(drivers.drivers), allocator)`. The
/// shim itself registers at `.all` so cron-scope handlers (the refresh
/// timer) can resolve it.
pub fn deps(comptime drv: Drivers) type {
    return struct {
        pub fn apply(
            dephub: anytype,
            comptime category: anytype,
            allocator: @import("kw-core").mem.TaggedAllocator,
            comptime Config: type,
        ) Return(category, Config, @TypeOf(dephub)) {
            _ = allocator;
            const drk: drv.DriverKeys() = category;
            const Shim = client.BridgeShimCtx(
                Scheduler,
                drv.Schedulers()[@backingInt(drk)],
            );
            const H = struct {
                var shim = Shim{};
            };
            return dephub.static(.all, &H.shim);
        }

        pub fn Return(comptime category: anytype, comptime Config: type, comptime DH: type) type {
            _ = Config;
            const drk: drv.DriverKeys() = category;
            const Shim = client.BridgeShimCtx(
                Scheduler,
                drv.Schedulers()[@backingInt(drk)],
            );
            return DH.Static(.all, *Shim);
        }
    };
}

test "pathOf extracts the path portion" {
    try std.testing.expectEqualStrings(
        "/realms/local/.well-known/openid-configuration",
        pathOf("https://auth.example.com/realms/local/.well-known/openid-configuration"),
    );
    try std.testing.expectEqualStrings("/", pathOf("https://auth.example.com"));
    try std.testing.expectEqualStrings("/x", pathOf("auth.example.com/x"));
}

// The container parses against a representative context (self-check: the
// spread path resolves, both route forms validate).
comptime {
    const TestCtx = struct {
        oidc: Context = .{},
    };
    const Rts = client.From(Routes, TestCtx);
    if (Rts.len != 2) @compileError("BUG: expected 2 egress oidc routes");
    if (!Rts[0].meta.provide and !Rts[1].meta.provide) {} else @compileError("BUG: oidc routes are not PROVIDE routes");
}

comptime {
    std.testing.refAllDecls(@This());
}
