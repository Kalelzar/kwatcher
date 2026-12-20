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

        pool: mem.PoolAllocator,
        user_info: ?schema.UserInfo = null,
        base_client_info: schema.Client.V1,
        config: Config,

        pub fn init(io: std.Io, conf: Config, fba: std.mem.Allocator) @This() {
            return .{
                .config = conf,
                .pool = .init(io, fba),
                .base_client_info = clinfo,
            };
        }

        pub fn userInfoFac(self: *@This(), persistent: *mem.PersistentAllocator) !*schema.UserInfo {
            if (self.user_info) |*u| {
                return u;
            }
            self.user_info = try .init(try persistent.allocatorFor("kwatcher:static:default"), null);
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
    properties: core.event.Properties = .{},

    pub fn construct(self: *Scoped, pool: *mem.PoolAllocator) !void {
        // std.log.info("Constructing {x} from {x}.", .{ @intFromPtr(self), @intFromPtr(pool) });
        self.scoped_alloc = .{ .value = try pool.suballocator() };
        self.pool_handle = pool;
    }

    /// Route-owned persistent allocations: `<kind>:<key>:<route>`.
    pub fn routeAllocator(inj: *dep.DepCtx, persistent: *mem.PersistentAllocator) !mem.TaggedAllocator {
        if (!@import("build_config").enable_metrics) return persistent.suballocator("");
        const operation = inj.operation orelse return error.RouteNotAttributed;
        var buffer: [32]u8 = undefined;
        return persistent.suballocator(operation.allocationTag(&buffer));
    }

    pub fn deconstruct(self: *Scoped) void {
        if (self.pool_handle) |pool| {
            pool.reset(self.scoped_alloc.value) catch {};
        }
    }
};

/// Bind a caller-owned default context. Its pool can also be named in the
/// metrics source list; DI still runs the context's deconstruct hook.
pub fn bindDefault(dephub: anytype, comptime category: anytype, context: anytype) @TypeOf(dephub)
    .Static(category, @TypeOf(context))
    .Scoped(category, Scoped) {
    return dephub.static(category, context).scoped(category, Scoped);
}

pub fn default(
    comptime category: anytype,
    io: std.Io,
    dephub: anytype,
    allocator: mem.TaggedAllocator,
    conf: anytype,
    comptime clinfo: schema.Client.V1,
) @TypeOf(dephub)
    .Static(category, *Static(@TypeOf(conf), clinfo))
    .Scoped(category, Scoped) {
    const H = struct {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        var fixme_move_elsewhere_cache: ?Static(@TypeOf(conf), clinfo) = null;
    };

    _ = allocator;
    if (H.fixme_move_elsewhere_cache == null) {
        H.fixme_move_elsewhere_cache = .init(
            io,
            conf,
            H.arena.allocator(),
        );
    }

    return bindDefault(dephub, category, &H.fixme_move_elsewhere_cache.?);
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
            allocator: mem.TaggedAllocator,
            comptime Config: type,
        ) Return(category, Config, @TypeOf(dephub)) {
            if (@TypeOf(conf) != *Config) {
                @compileError("Config mismatch! Expected " ++ @typeName(*Config) ++ " got " ++ @typeName(@TypeOf(conf)));
            }
            return default(
                category,
                dephub.io,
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
            allocator: mem.TaggedAllocator,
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
    allocator: mem.TaggedAllocator,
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
    allocator: mem.TaggedAllocator,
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
            allocator: mem.TaggedAllocator,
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
            allocator: mem.TaggedAllocator,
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

test "failed scoped work returns its lease and records usage" {
    var pool = mem.PoolAllocator.init(std.testing.io, std.testing.allocator);
    defer pool.deinit();
    const Work = struct {
        fn run(p: *mem.PoolAllocator) !void {
            var scoped: Scoped = .{};
            try scoped.construct(p);
            defer scoped.deconstruct();
            try p.identify(scoped.scoped_alloc.value, .{ .id = 71, .name = "failed-route" });
            _ = try scoped.scoped_alloc.value.alloc(u8, 17);
            return error.RouteFailed;
        }
    };
    try std.testing.expectError(error.RouteFailed, Work.run(&pool));
    try std.testing.expectEqual(0, pool.leasedCount());
    if (@import("build_config").enable_metrics) {
        const usage = pool.metrics.routes.get("kwatcher:runtime:47").?;
        try std.testing.expectEqual(17, usage.total_bytes);
        try std.testing.expectEqual(1, usage.count);
    }
}

test "default DI exposes the persistent owner and route-tagged handles" {
    var persistent = mem.PersistentAllocator.init(std.testing.io, std.testing.allocator);
    defer persistent.deinit();
    const allocator = try persistent.allocatorFor("test:di");
    const tagged_di = try persistent.suballocator("test:di");
    var providers = struct { persistent: *mem.PersistentAllocator, io: std.Io }{ .persistent = &persistent, .io = std.testing.io };
    const client = schema.Client.V1{ .name = "persistent-di", .version = "test" };
    const registry = comptime core.driver.Drivers.new().client(client);
    var hub = default(
        .internal,
        std.testing.io,
        dep.DependencyContainer(struct {}).newBlank(std.testing.io, registry, tagged_di).static(.all, &providers),
        tagged_di,
        .{},
        client,
    );
    defer hub.deinit(tagged_di);
    var ctx = try hub.compile(.internal, .scoped, allocator);
    try hub.prepare(&ctx, .internal, .scoped, allocator);
    defer @TypeOf(hub).reset(&ctx, .internal, .scoped, allocator);
    try hub.actualize(.internal, .scoped, &ctx);
    defer @TypeOf(hub).deactualize(&ctx, .internal, .scoped);
    try std.testing.expectEqual(&persistent, try ctx.require(*mem.PersistentAllocator));
    const tagged = try (try ctx.require(*mem.PersistentAllocator)).suballocator("test:consumer");
    tagged.free(try tagged.alloc(u8, 24));
    try std.testing.expect(ctx.contains(mem.TaggedAllocator));
    if (@import("build_config").enable_metrics) {
        try std.testing.expectError(error.RouteNotAttributed, ctx.require(mem.TaggedAllocator));
    }
    _ = try core.event.stampRoute(&ctx, "test", "http", "http", "a");
    const a = try ctx.require(mem.TaggedAllocator);
    const a_child = try a.suballocator("consumer");
    const external = try persistent.allocatorFor("http:http:a:consumer");
    try std.testing.expectEqual(external.ptr, a_child.allocator().ptr);
    _ = try core.event.stampRoute(&ctx, "test", "http", "http", "b");
    const b = try ctx.require(mem.TaggedAllocator);
    try std.testing.expectEqual((try persistent.allocatorFor("http:http:b")).ptr, b.allocator().ptr);
    // Existing handles retain their identity after the context switches routes.
    try std.testing.expectEqual(external.ptr, (try a.allocatorFor("consumer")).ptr);
    external.free(try a_child.alloc(u8, 9));
    ctx.clearOperation();
    _ = try core.event.stampOp(&ctx, 0x1234);
    const dynamic = try ctx.require(mem.TaggedAllocator);
    try std.testing.expectEqual((try persistent.allocatorFor("kwatcher:runtime:1234")).ptr, dynamic.allocator().ptr);
}
