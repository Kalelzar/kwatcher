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

//! Runtime auth state: cached OIDC discovery + JWKS, and the DI contexts
//! that carry it.
//!
//! The DI hub registers every non-optional field of a context struct and
//! every pub fn decl as a factory, so the registered contexts here are thin
//! field-carriers; behavior lives on the payload types.
const std = @import("std");
const metac = @import("kw-core").meta;
const discovery = @import("discovery.zig");
const jwk = @import("jwk.zig");
const settings_mod = @import("settings.zig");
const Identity = @import("identity.zig").Identity;

/// Process-wide auth state. Thread-safe: the HTTP driver dispatches requests
/// on a worker pool.
///
/// Discovery + JWKS storage moved to `DiscoveryStore` (fed by the egress
/// driver through the event queue, so every IdP fetch is a recorded event);
/// what remains here is the persistent allocator backing the per-request
/// parse arenas.
pub const AuthState = struct {
    /// Persistent allocator, set by `di.extension.apply`.
    alloc: ?std.mem.Allocator = null,

    pub fn deinit(self: *AuthState) void {
        self.* = .{};
    }
};

/// Process-wide OIDC discovery + JWKS storage: written ONLY by the egress
/// routes (`egress.Routes` — every fetch goes through the event queue and
/// lands in kwev), read by the verification middleware and anything else
/// that needs the provider metadata. Registered once, at `.all`, by the app
/// (`.static(.all, &store_ctx)`): one IdP's documents serve every enforced
/// scope regardless of audience.
///
/// The verification path is deliberately network-free: before the first
/// successful refresh (`wellKnown()`/`latestKeys()` return null) requests
/// fail their auth challenge. The middleware may *schedule* a key refresh
/// through the egress queue on a miss (unknown kid / empty key set, gated
/// by `shouldKickRefresh`), but it never fetches inline; the cron schedule
/// bounds the cold window and remains the backstop.
///
/// Refreshes are change-detected: a payload byte-identical to the previous
/// one is discarded, so superseded parses are retained (never freed — a
/// concurrent request may still be verifying against the old set) only on
/// REAL rotations, keeping the historical bounded-leak semantics without
/// growing on every tick.
pub const DiscoveryStore = struct {
    /// Persistent allocator, set by the app before registration.
    alloc: ?std.mem.Allocator = null,
    mutex: std.Io.Mutex = .init,
    well_known: ?std.json.Parsed(discovery.WellKnown) = null,
    well_known_raw: []const u8 = "",
    keysets: std.ArrayList(std.json.Parsed(jwk.KeySet)) = .empty,
    keyset_raw: []const u8 = "",
    retired_well_known: std.ArrayList(std.json.Parsed(discovery.WellKnown)) = .empty,
    /// Wall-clock ms of the last demand-driven refresh kick.
    last_kick_ms: i64 = 0,

    pub fn installWellKnown(self: *DiscoveryStore, io: std.Io, bytes: []const u8) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const alloc = self.alloc orelse return error.NotInitialized;

        if (self.well_known != null and std.mem.eql(u8, self.well_known_raw, bytes)) return;

        const parsed = try std.json.parseFromSlice(discovery.WellKnown, alloc, bytes, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        errdefer parsed.deinit();
        const raw = try alloc.dupe(u8, bytes);

        if (self.well_known) |old| {
            // Retain, don't free: a concurrent request may hold `issuer`.
            self.retired_well_known.append(alloc, old) catch {};
            alloc.free(self.well_known_raw);
        }
        self.well_known = parsed;
        self.well_known_raw = raw;
    }

    pub fn installKeys(self: *DiscoveryStore, io: std.Io, bytes: []const u8) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const alloc = self.alloc orelse return error.NotInitialized;

        if (self.keysets.items.len != 0 and std.mem.eql(u8, self.keyset_raw, bytes)) return;

        const parsed = try std.json.parseFromSlice(jwk.KeySet, alloc, bytes, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        errdefer parsed.deinit();
        const raw = try alloc.dupe(u8, bytes);

        if (self.keyset_raw.len != 0) alloc.free(self.keyset_raw);
        // Superseded sets stay in the list (see the type doc).
        try self.keysets.append(alloc, parsed);
        self.keyset_raw = raw;
    }

    pub fn wellKnown(self: *DiscoveryStore, io: std.Io) ?discovery.WellKnown {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return if (self.well_known) |p| p.value else null;
    }

    /// Demand-driven-refresh gate: returns true at most once per cooldown
    /// window, so a burst of rejected tokens (or a bogus-kid flood) cannot
    /// hammer the IdP through the middleware.
    pub fn shouldKickRefresh(self: *DiscoveryStore, io: std.Io, now_ms: i64, cooldown_ms: i64) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (now_ms - self.last_kick_ms < cooldown_ms) return false;
        self.last_kick_ms = now_ms;
        return true;
    }

    pub fn latestKeys(self: *DiscoveryStore, io: std.Io) ?jwk.KeySet {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.keysets.items.len == 0) return null;
        return self.keysets.items[self.keysets.items.len - 1].value;
    }

    pub fn deinit(self: *DiscoveryStore) void {
        const alloc = self.alloc orelse return;
        if (self.well_known) |p| p.deinit();
        if (self.well_known_raw.len != 0) alloc.free(self.well_known_raw);
        for (self.retired_well_known.items) |p| p.deinit();
        self.retired_well_known.deinit(alloc);
        for (self.keysets.items) |p| p.deinit();
        self.keysets.deinit(alloc);
        if (self.keyset_raw.len != 0) alloc.free(self.keyset_raw);
        self.* = .{};
    }
};

/// Static DI context carrying the process-wide `DiscoveryStore`; the app
/// registers ONE instance at `.all`.
pub const DiscoveryStoreCtx = struct {
    store: DiscoveryStore = .{},

    pub fn deconstruct(self: *DiscoveryStoreCtx) void {
        self.store.deinit();
    }
};

/// Static DI context carrying the process-wide `AuthState`. The field
/// registration makes `*AuthState` requireable.
pub const AuthStateCtx = struct {
    state: AuthState = .{},

    pub fn deconstruct(self: *AuthStateCtx) void {
        self.state.deinit();
    }
};

/// Per-request scoped DI context. The field registration makes `Identity`,
/// `*Identity` and `*const Identity` requireable by downstream handlers and
/// middleware; the auth wrapper fills it before calling inward.
///
/// `identity` is deliberately non-optional — the hub skips optional fields
/// entirely, and a fresh instance is zero-inited to `Identity`'s defaults
/// each request. `arena` is deliberately optional for the same reason (it
/// must NOT be registered): it backs the parsed token, because the request's
/// pooled scoped allocator is a single 4KiB bump block — far too small for
/// JWT parsing. The middleware creates it lazily from `AuthState`'s
/// allocator; the hub tears it down via `deconstruct` after the response is
/// written.
pub const AuthCtx = struct {
    identity: Identity = .{},
    arena: ?std.heap.ArenaAllocator = null,

    pub fn deconstruct(self: *AuthCtx) void {
        if (self.arena) |*a| a.deinit();
        self.arena = null;
    }
};

// Ref all decls
comptime {
    metac.refAllDeclsRecursive(@This());
}
