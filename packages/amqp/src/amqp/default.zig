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
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const TaggedAllocator = @import("kw-core").mem.TaggedAllocator;

const dep = @import("kw-core").deps;
const DriverRegistry = @import("kw-core").driver.Drivers;
const Client = @import("../client/client.zig");
const base_client = @import("../client/base_client.zig");
const DurableCacheClient = @import("../client/durable_cache_client.zig");
const BreakerRegistry = @import("../client/breaker_registry.zig");
const BaseConfig = @import("kw-core").config.BaseConfig;
const Resolver = @import("kw-core").resolver.Resolver;
const InternFmtCache = @import("kw-core").InternFmtCache;
const Origin = @import("kw-core").Origin;

const Pool = @import("pool.zig").ClientPool;
const ReplayShimCtx = @import("../replay/shim.zig").ReplayShimCtx;
const metric = @import("../driver_metrics.zig");

/// The default static dependency context
pub fn Static(comptime Context: type, comptime Config: type, comptime subpath: []const u8, comptime key_name: []const u8) type {
    const OurConfig = Resolver(Config).resolveType(subpath);
    return struct {
        const Lock = struct { mutex: std.Io.Mutex = .init };
        lock: Lock = .{},
        client_pool: ?Pool = null,
        pool_allocator: ?std.mem.Allocator = null,
        fmt: ?InternFmtCache = null,
        breakers: ?BreakerRegistry = null,
        caches: ?DurableCacheClient.Registry = null,
        mount_metrics: if (metric.enabled) struct { state: metric.State = .{} } else void = if (metric.enabled) .{} else {},
        context: Context = .{},

        const Self = @This();

        /// The stable metrics owner for this mount, not a per-lease copy.
        pub const driverMetrics = if (metric.enabled) struct {
            fn get(self: *Self) *metric.State {
                return &self.mount_metrics.state;
            }
        }.get else {};

        /// A factory producing a narrowed view into the config matching just the current AMQP driver's config
        /// @lifetime transient
        pub fn ourConfig(inj: *dep.DepCtx, config: *Config) !*OurConfig {
            return Resolver(Config).resolveRef(inj, subpath, config);
        }

        /// A factory producing a client pool. Its clients come from this
        /// build's client factory (`base_client.zig`): the real client, or
        /// with `-Dtest-client` KWSPEC's test client, which finds its fds in
        /// `environ`. Either way they sit below the breaker and the durable
        /// fallback (`Scoped`). They stamp the application's `core.Origin` on
        /// what they send, if it has one.
        /// @lifetime static
        pub fn clientPool(self: *@This(), inj: *dep.DepCtx, io: std.Io, persistent_owner: *PersistentAllocator, config: *OurConfig, environ: *const std.process.Environ.Map) !*Pool {
            try self.lock.mutex.lock(io);
            defer self.lock.mutex.unlock(io);

            if (self.client_pool) |*p| {
                @branchHint(.cold);
                return p;
            }

            const allocator = try persistent_owner.allocatorFor("amqp:" ++ key_name ++ ":clientPool");
            self.pool_allocator = allocator;
            const factory = try base_client.forMount(io, allocator, .{
                .key = key_name,
                .configuration = config,
                .environ = environ,
                .origin = if (inj.contains(Origin)) (try inj.require(Origin)).id else null,
                .metrics = if (metric.enabled) self.driverMetrics() else {},
            });
            const pool = try Pool.init(
                io,
                allocator,
                factory,
                4, //TODO: Read from config.
                1 * std.time.ns_per_ms, //TODO: Read from config.
            );
            self.client_pool = pool;
            const heartbeat = config.server.heartbeat;
            if (heartbeat > 0) self.client_pool.?.service_interval = .fromMilliseconds(@as(i64, heartbeat) * 500);
            return &self.client_pool.?;
        }

        /// A factory producing the circuit breaker registry.
        /// @lifetime static
        pub fn breakerRegistry(self: *@This(), io: std.Io, persistent_owner: *PersistentAllocator) !*BreakerRegistry {
            if (self.breakers) |*b| {
                @branchHint(.likely);
                return b;
            }

            try self.lock.mutex.lock(io);
            defer self.lock.mutex.unlock(io);

            if (self.breakers) |*b| {
                @branchHint(.cold);
                return b;
            }

            const allocator = try persistent_owner.allocatorFor("amqp:" ++ key_name ++ ":breakerRegistry");
            self.breakers = .init(io, allocator);

            return &self.breakers.?;
        }

        /// A factory producing the durable cache client registry
        /// @lifetime static
        pub fn durableCacheRegistry(self: *@This(), io: std.Io, persistent_owner: *PersistentAllocator) !*DurableCacheClient.Registry {
            try self.lock.mutex.lock(io);
            defer self.lock.mutex.unlock(io);

            if (self.caches) |*c| {
                @branchHint(.cold);
                return c;
            }

            const allocator = try persistent_owner.allocatorFor("amqp:" ++ key_name ++ ":durableCacheRegistry");
            self.caches = .init(io, allocator);
            if (metric.enabled) self.caches.?.metrics = self.driverMetrics();

            return &self.caches.?;
        }

        /// A string intern table.
        /// @lifetime static
        pub fn fmtCache(self: *@This(), io: std.Io, persistent_owner: *PersistentAllocator) !*InternFmtCache {
            if (self.fmt) |*p| {
                @branchHint(.likely);
                return p;
            }
            try self.lock.mutex.lock(io);
            defer self.lock.mutex.unlock(io);

            if (self.fmt) |*p| {
                @branchHint(.cold);
                return p;
            }

            const allocator = try persistent_owner.allocatorFor("amqp:" ++ key_name ++ ":fmtCache");
            self.fmt = .init(
                allocator,
            );

            return &self.fmt.?;
        }

        /// Deconstructs the container when it goes out of "scope".
        pub fn deconstruct(self: *@This(), persistent_owner: *PersistentAllocator) void {
            //self.lock.mutex.lock();
            //defer self.lock.mutex.unlock();
            if (self.caches) |*c| {
                c.deinit();
                self.caches = null;
            }

            if (self.breakers) |*b| {
                b.deinit();
                self.breakers = null;
            }

            if (self.client_pool) |*p| {
                p.deinit(self.pool_allocator.?);
                self.client_pool = null;
            }

            if (self.fmt) |*f| {
                f.deinit();
                self.fmt = null;
            }
            if (metric.enabled) self.mount_metrics.state = .{};

            if (comptime @hasDecl(Context, "deinit")) {
                const allocator = persistent_owner.allocatorFor("amqp:" ++ key_name ++ ":context") catch return;
                self.context.deinit(allocator);
            }
        }
    };
}

/// The default AMQP scoped dependency context.
/// Mostly concerned with leasing a client
const Scoped = struct {
    /// The composite circuit-breaker client.
    client: Client = undefined,
    /// A cache for the leased client.
    lease: ?Client = null,

    /// Constructs a new dependency context
    pub fn construct(
        self: *Scoped,
        pool: *Pool,
        breakers: *BreakerRegistry,
        caches: *DurableCacheClient.Registry,
        conf: *BaseConfig,
    ) !void {
        const lease = try pool.leaseNow();
        errdefer pool.release(lease) catch {};
        self.lease = lease;
        const fallback = try caches.get(lease.id(), conf.*);
        self.client = try breakers.wrap(lease, fallback);
        if (!pool.isConnected(lease)) {
            try self.client.connect();
        }
    }

    /// Returns the lease back to the pool
    pub fn deconstruct(self: *Scoped, pool: *Pool) void {
        if (self.lease) |lease| pool.release(lease) catch {};
    }
};

/// Constructs the default dependency context for AMQP drivers.
/// This should be called once each for each AMQP driver or the same
/// types must be otherwise provided.
pub fn default(
    comptime category: anytype,
    dephub: anytype,
    comptime Context: type,
    comptime Config: type,
    comptime subpath: []const u8,
    allocator: TaggedAllocator,
) @TypeOf(dephub)
    .Static(category, *Static(Context, Config, subpath, @tagName(category)))
    .Scoped(category, Scoped) {
    const H = struct {
        var fixme_move_elsewhere_cache = Static(Context, Config, subpath, @tagName(category)){};
    };

    _ = allocator;
    return dephub
        .static(category, &H.fixme_move_elsewhere_cache)
        .scoped(category, Scoped);
}

/// Constructs the default dependency context for AMQP drivers.
/// This should be called once each for each AMQP driver or the same
/// types must be otherwise provided.
pub fn defaultFor(comptime drv: DriverRegistry, comptime Context: type) type {
    return struct {
        /// Applies the fixture to the DepHub.
        pub fn apply(
            dephub: anytype,
            comptime category: anytype,
            allocator: TaggedAllocator,
            comptime Config: type,
        ) Return(category, Config, @TypeOf(dephub)) {
            const Us = drv.get(category);
            const path = Us.config_path;
            const drk: drv.DriverKeys() = category;
            const Shim = ReplayShimCtx(drv.Schedulers()[@backingInt(drk)]);
            const H = struct {
                var replay_shim = Shim{};
            };
            return default(category, dephub, Context, Config, path, allocator)
                .static(.all, &H.replay_shim);
        }

        /// Aplies the Type fixture to the DepHub
        pub fn Return(comptime category: anytype, comptime Config: type, comptime DH: type) type {
            const Us = drv.get(category);
            const path = Us.config_path;
            const drk: drv.DriverKeys() = category;
            const Shim = ReplayShimCtx(drv.Schedulers()[@backingInt(drk)]);
            return DH.Static(category, *Static(Context, Config, path, @tagName(category))).Scoped(category, Scoped).Static(.all, *Shim);
        }
    };
}

// ---------------------------------------------------------------------------
// The test client below the breaker (KWSPEC design §8.1, §8.5).

const testing = std.testing;
const TestHarness = Client.Test.TestHarness;
const Ops = @import("../recording/ops.zig").Ops;

fn constructScope(s: *Scoped, pool: *Pool, breakers: *BreakerRegistry, caches: *DurableCacheClient.Registry, conf: *BaseConfig) anyerror!void {
    return s.construct(pool, breakers, caches, conf);
}

fn publishBody(c: Client, body: []const u8) anyerror!void {
    return c.publish(.{ .body = body, .options = .{
        .exchange = "amq.topic",
        .routing_key = "client.heartbeat",
        .publisher_key = "heartbeat",
        .norecord = false,
    } }, .{});
}

test "the harness failing publishes opens the breaker, and the publishes go to the durable fallback" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var conf: BaseConfig = .{ .credentials = .{ .username = "", .password = "" }, .config = .{ .recording_dir = path } };

    var h: TestHarness = undefined;
    try h.init(io, a);
    defer h.deinit();
    // The mount's one client is the test client: the pool takes it from
    // the test client's factory, as `clientPool` does in a test build.
    var pool = try Pool.init(io, a, try h.factory(0), 1, std.time.ns_per_ms);
    var pool_live = true;
    defer if (pool_live) pool.deinit(a);
    var breakers = BreakerRegistry.init(io, a);
    defer breakers.deinit();
    var caches = DurableCacheClient.Registry.init(io, a);
    var caches_live = true;
    defer if (caches_live) caches.deinit();

    // The scope connects the lease through the breaker; the harness refuses
    // the connection, so the breaker connects the durable fallback.
    var scope: Scoped = .{};
    var constructing = try io.concurrent(constructScope, .{ &scope, &pool, &breakers, &caches, &conf });
    {
        const req = try h.expect(.open_channel);
        defer req.deinit(a);
        try h.fail(req, .refused);
    }
    try constructing.await(io);
    defer scope.deconstruct(&pool);
    const breaker = breakers.breakerOf(scope.client).?;
    try testing.expectEqual(.closed, breaker.currentState());

    // Each publish reconnects and reaches the harness, which fails it: the
    // breaker retries it on the durable fallback. The second failure in a
    // row after the refused connection opens the breaker.
    for ([_][]const u8{ "first", "second" }, [_]@TypeOf(breaker.state){ .closed, .open }) |body, after| {
        var publishing = try io.concurrent(publishBody, .{ scope.client, body });
        try h.acceptConnect();
        const req = try h.expect(.publish);
        defer req.deinit(a);
        try testing.expectEqualStrings(body, req.entry.record.publish.body);
        try h.fail(req, .refused);
        try publishing.await(io);
        try testing.expectEqual(after, breaker.currentState());
    }

    // Open: the publish goes straight to the durable fallback.
    try publishBody(scope.client, "third");

    // The harness saw no more of the client: its stream ends when the
    // pool closes the mount.
    scope.deconstruct(&pool);
    scope.lease = null;
    pool.deinit(a);
    pool_live = false;
    try testing.expectError(error.EndOfStream, h.next());

    // All three publishes are in the durable fallback's recording.
    caches.deinit();
    caches_live = false;
    var it = tmp.dir.iterate();
    const name = while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".rcd")) break try a.dupe(u8, entry.name);
    } else return error.NoRecording;
    defer a.free(name);
    const full = try std.fs.path.join(a, &.{ path, name });
    defer a.free(full);
    var r = try @import("kw-core").reader.Reader(Ops).init(io, a, full);
    defer r.deinit();
    _ = try r.header();
    for ([_][]const u8{ "first", "second", "third" }) |body| {
        const record = (try r.next()).?;
        try testing.expectEqual(Ops.publish, record.op);
        _ = try r.strOpt(); // channel
        try testing.expectEqualStrings(body, try r.str());
    }
    try testing.expectEqual(null, try r.next());
}
