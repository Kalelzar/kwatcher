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
//! // and a cron schedule keeps it warm:
//! try sched.request(.{ .oidcDiscovery = .{} }, .{ .inj = inj });
//! try sched.request(.{ .oidcJwks = .{} }, .{ .inj = inj });
//! ```
//!
//! Introspect-time and docgen-time fetches (token exchanges, host-graph
//! discovery) stay one-shot `std.http.Client` calls: there is no queue, no
//! recorder, and no driver in those contexts.

const std = @import("std");
const client = @import("kw-http-client");
const dep = @import("kw-core").deps;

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
    const scheme_end = if (std.mem.indexOf(u8, url, "://")) |i| i + 3 else 0;
    const path_start = std.mem.indexOfScalarPos(u8, url, scheme_end, '/') orelse return "/";
    return url[path_start..];
}

pub const Routes = struct {
    /// The provider's discovery document. The raw bytes go to the store,
    /// which change-detects and parses them into its own allocator (the
    /// response body here lives in the request's scope arena).
    pub const @"GET /[...oidc.well_known_path] @oidcDiscovery" = struct {
        pub fn request() void {}

        pub fn ok(rctx: struct { body: []const u8 }, store: *DiscoveryStore) !void {
            try store.installWellKnown(rctx.body);
            log.debug("oidc discovery document refreshed", .{});
        }

        pub fn @"error"(rctx: struct { status: std.http.Status }) void {
            log.warn("oidc discovery refresh rejected upstream: {d}", .{@intFromEnum(rctx.status)});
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
            const wk = store.wellKnown() orelse return null;
            return .{ .base_uri = wk.jwks_uri };
        }

        pub fn ok(rctx: struct { body: []const u8 }, store: *DiscoveryStore) !void {
            try store.installKeys(rctx.body);
            log.debug("oidc key set refreshed", .{});
        }

        pub fn @"error"(rctx: struct { status: std.http.Status }) void {
            log.warn("oidc jwks refresh rejected upstream: {d}", .{@intFromEnum(rctx.status)});
        }

        pub fn failed(rctx: struct { err: anyerror }) void {
            log.warn("oidc jwks refresh transport failure: {t}", .{rctx.err});
        }
    };
};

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
