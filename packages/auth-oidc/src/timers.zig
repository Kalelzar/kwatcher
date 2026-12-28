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

//! The packaged refresh schedule for the egress routes: stitch
//! `cron.From(auth_oidc.Timers)` into the cron driver's routes and register
//! the scheduler shim bridge (`egress.deps`) in the egress driver's category.
//! For the cold start, stitch `auth_oidc.Lifecycle` into the driver
//! registry's lifecycle routes as well.

const dep = @import("kw-core").deps;

/// Keep the OIDC discovery + key material warm: every IdP fetch goes
/// through the queue (recorded, correlation-stamped). Identical payloads
/// are change-detected by the store, so steady-state cost is two
/// keep-alive GETs every half hour. On any tick the JWKS request may
/// cancel silently (its URL comes from the discovery document); a fresh
/// discovery document chains the JWKS fetch when keys are missing, so a
/// cancelled fetch self-heals without waiting for the next tick.
pub fn @"oidc_refresh 0 */30 * * * *"(inj: *dep.DepCtx) !void {
    const scheduler = try inj.require(@import("egress.zig").Scheduler);
    try scheduler.request(.{ .oidcDiscovery = .{} }, .{ .inj = inj });
    try scheduler.request(.{ .oidcJwks = .{} }, .{ .inj = inj });
}

/// The startup half of the refresh schedule: warm discovery + JWKS the
/// moment the drivers are up instead of eating the timer's cold window
/// (`.lifecycle(core.lifecycle.From(auth_oidc.Lifecycle))`). The JWKS
/// request cancels on a true cold start (no discovery document yet); the
/// discovery response chains it, so the keys land right behind the
/// document.
pub const Lifecycle = struct {
    pub fn @"START @oidc-warm"(inj: *dep.DepCtx) !void {
        const scheduler = try inj.require(@import("egress.zig").Scheduler);
        try scheduler.request(.{ .oidcDiscovery = .{} }, .{ .inj = inj });
        try scheduler.request(.{ .oidcJwks = .{} }, .{ .inj = inj });
    }
};
