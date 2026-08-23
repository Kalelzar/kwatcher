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
const core = @import("kw-core");
const mem = core.mem;
const schema = core.schema;
const Resolver = core.resolver.Resolver;
const dep = core.deps;

pub fn Static(comptime Config: type, comptime clinfo: schema.Client.V1) type {
    return struct {
        /// The comptime client identity, exposed so code holding the hub
        /// type can read it without reflecting over the factories.
        pub const client = clinfo;

        persistent: std.mem.Allocator,
        pool: mem.PoolAllocator,
        user_info: ?schema.UserInfo = null,
        base_client_info: schema.Client.V1,
        config: Config,

        pub fn init(persistent: std.mem.Allocator, conf: Config, fba: std.mem.Allocator) @This() {
            return .{
                .persistent = persistent,
                .config = conf,
                .pool = .init(fba),
                .base_client_info = clinfo,
            };
        }

        pub fn userInfoFac(self: *@This(), persistent: std.mem.Allocator) !*schema.UserInfo {
            if (self.user_info) |*u| {
                return u;
            }
            self.user_info = try .init(persistent, null);
            return &self.user_info.?;
        }

        pub fn deconstruct(self: *@This()) void {
            self.pool.deinit();
            if (self.user_info) |*u| {
                u.deinit();
            }
        }
    };
}

const Scoped = struct {
    scoped_alloc: mem.ScopedAllocator = undefined,
    pool_handle: ?*mem.PoolAllocator = null,

    pub fn construct(self: *Scoped, pool: *mem.PoolAllocator) !void {
        // std.log.info("Constructing {x} from {x}.", .{ @intFromPtr(self), @intFromPtr(pool) });
        self.scoped_alloc = .{ .value = try pool.suballocator() };
        self.pool_handle = pool;
    }

    pub fn deconstruct(self: *Scoped) void {
        if (self.pool_handle) |pool| {
            pool.reset(self.scoped_alloc.value) catch {};
        }
    }
};

pub fn default(
    comptime category: anytype,
    dephub: anytype,
    allocator: std.mem.Allocator,
    conf: anytype,
    comptime clinfo: schema.Client.V1,
) @TypeOf(dephub)
    .Static(category, *Static(@TypeOf(conf), clinfo))
    .Scoped(category, Scoped) {
    const H = struct {
        // The pool carves blocks sized off std.heap.page_size_max, which is a
        // comptime worst-case bound (64 KiB on aarch64 vs 4 KiB on x86_64). A
        // fixed buffer sized for one target can't satisfy even a single block on
        // the other, so back the pool with an arena that grows on demand instead.
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        var fixme_move_elsewhere_cache: ?Static(@TypeOf(conf), clinfo) = null;
    };

    if (H.fixme_move_elsewhere_cache == null) {
        H.fixme_move_elsewhere_cache = .init(
            allocator,
            conf,
            H.arena.allocator(),
        );
    }

    return dephub
        .static(category, &H.fixme_move_elsewhere_cache.?)
        .scoped(category, Scoped);
}

// NOTE: This assumes that category is the driver key.
// We should provide an overload for when that is not the case, though the rest of the system does too
pub fn withDefault(
    conf: anytype,
    comptime clinfo: schema.Client.V1,
) type {
    return struct {
        pub fn apply(
            dephub: anytype,
            comptime category: anytype,
            allocator: std.mem.Allocator,
            comptime Config: type,
        ) Return(category, Config, @TypeOf(dephub)) {
            if (@TypeOf(conf) != *Config) {
                @compileError("Config mismatch! Expected " ++ @typeName(*Config) ++ " got " ++ @typeName(@TypeOf(conf)));
            }
            return default(
                category,
                dephub,
                allocator,
                conf.*,
                clinfo,
            );
        }

        pub fn Return(
            comptime category: anytype,
            comptime Config: type,
            comptime DH: type,
        ) type {
            return DH.Static(category, *Static(Config, clinfo)).Scoped(category, Scoped);
        }
    };
}

pub fn PlaceholderClientInfo(comptime clinfo: schema.Client.V1) type {
    return struct {
        /// Placeholder identity for apps that do not wire an id-assigning
        /// protocol. The id matches the zettel v1->v2 migration fallback.
        pub fn clientInfoFac() schema.ClientInfo {
            return .{
                .id = "unknown",
                .name = clinfo.name,
                .version = clinfo.version,
            };
        }
    };
}

pub fn defaultClientInfo(
    comptime category: anytype,
    dephub: anytype,
    comptime clinfo: schema.Client.V1,
) @TypeOf(dephub)
    .Static(category, *PlaceholderClientInfo(clinfo)) {
    const H = struct {
        var fixme_move_elsewhere_cache: PlaceholderClientInfo(clinfo) = .{};
    };

    return dephub
        .static(category, &H.fixme_move_elsewhere_cache);
}

/// Fallback `schema.ClientInfo` provider for apps that do not wire the
/// client-registration protocol (which supplies a registry-aware factory
/// of its own). Last-one-wins: register this before any helper that
/// should override it.
pub fn clientInfo(comptime clinfo: schema.Client.V1) type {
    return struct {
        pub fn apply(
            dephub: anytype,
            comptime category: anytype,
            allocator: std.mem.Allocator,
            comptime Config: type,
        ) Return(category, Config, @TypeOf(dephub)) {
            _ = allocator;
            return defaultClientInfo(category, dephub, clinfo);
        }

        pub fn Return(comptime category: anytype, comptime Config: type, comptime DH: type) type {
            _ = Config;
            return DH.Static(category, *PlaceholderClientInfo(clinfo));
        }
    };
}

pub fn ResolvedConfig(comptime Config: type, comptime config_path: []const u8) type {
    const OurConfig = Resolver(Config).resolveType(config_path);

    return struct {
        pub fn ourConfig(inj: *dep.DepCtx, conf: *Config) !*OurConfig {
            return Resolver(Config).resolveRef(inj, config_path, conf);
        }
    };
}

pub fn ResolvedKeyedConfig(comptime key: anytype, comptime Config: type, comptime config_path: []const u8) type {
    const OurConfig = Resolver(Config).resolveType(config_path);

    return struct {
        pub fn ourConfig(inj: *dep.DepCtx, conf: *Config) !core.mem.Keyed(*OurConfig, key) {
            return .{ .value = try Resolver(Config).resolveRef(inj, config_path, conf) };
        }
    };
}

pub fn defaultConfig(
    comptime category: anytype,
    dephub: anytype,
    allocator: std.mem.Allocator,
    comptime Config: type,
    comptime subpath: []const u8,
) @TypeOf(dephub)
    .Static(category, *ResolvedConfig(Config, subpath)) {
    _ = allocator;
    const H = struct {
        var fixme_move_elsewhere_cache: ResolvedConfig(Config, subpath) = .{};
    };

    return dephub
        .static(category, &H.fixme_move_elsewhere_cache);
}

pub fn defaultKeyedConfig(
    comptime key: anytype,
    comptime category: anytype,
    dephub: anytype,
    allocator: std.mem.Allocator,
    comptime Config: type,
    comptime subpath: []const u8,
) @TypeOf(dephub)
    .Static(category, *ResolvedKeyedConfig(key, Config, subpath)) {
    _ = allocator;
    const H = struct {
        var fixme_move_elsewhere_cache: ResolvedKeyedConfig(key, Config, subpath) = .{};
    };

    return dephub
        .static(category, &H.fixme_move_elsewhere_cache);
}

pub fn config(comptime OurConfig: type, comptime config_path: []const u8) type {
    return struct {
        pub fn apply(
            dephub: anytype,
            comptime category: anytype,
            allocator: std.mem.Allocator,
            comptime Config: type,
        ) Return(category, Config, @TypeOf(dephub)) {
            if (comptime Resolver(Config).resolveType(config_path) != OurConfig) {
                @compileError("Config mismatch");
            }
            return defaultConfig(
                category,
                dephub,
                allocator,
                Config,
                config_path,
            );
        }

        pub fn Return(comptime category: anytype, comptime Config: type, comptime DH: type) type {
            return DH.Static(category, *ResolvedConfig(Config, config_path));
        }
    };
}

pub fn configKeyed(comptime key: anytype, comptime OurConfig: type, comptime config_path: []const u8) type {
    return struct {
        pub fn apply(
            dephub: anytype,
            comptime category: anytype,
            allocator: std.mem.Allocator,
            comptime Config: type,
        ) Return(category, Config, @TypeOf(dephub)) {
            if (comptime Resolver(Config).resolveType(config_path) != OurConfig) {
                @compileError("Config mismatch");
            }
            return defaultKeyedConfig(
                key,
                category,
                dephub,
                allocator,
                Config,
                config_path,
            );
        }

        pub fn Return(comptime category: anytype, comptime Config: type, comptime DH: type) type {
            return DH.Static(category, *ResolvedKeyedConfig(key, Config, config_path));
        }
    };
}
