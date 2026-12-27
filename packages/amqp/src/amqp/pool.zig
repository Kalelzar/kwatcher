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

const Client = @import("../client/client.zig");
const factory_mod = @import("../client/factory.zig");
const Factory = factory_mod.Factory;
const Member = factory_mod.Member;

const Pool = @import("kw-core").pool.Pool;

/// A default context for the client pool
/// It's mostly a noop that does comparisons
pub const AmqpClientContext = struct {
    /// Compare clients by their intrinsic id
    pub fn eql(a: Client, b: Client) bool {
        return std.mem.eql(u8, a.id(), b.id());
    }

    /// Cancel a client's ongoing operations
    pub fn cancel(a: Client) !void {
        _ = a;
        // NOOP: The amqp client does not support cancellation as of this time.
    }

    /// Deinitialize a client
    // NOOP: This is just a vtable interface, free the actual underlying client later.
    pub fn deinit(a: Client) void {
        _ = a;
    }
};

/// An object pool of Client vtables.
const AmqpClientPool = Pool(Client, AmqpClientContext);

/// An amqp client pool. Its clients come from a `Factory`
/// (`client/factory.zig`): the pool knows them only as `Client`s.
pub const ClientPool = struct {
    /// The object pool that manages client leases
    pool: AmqpClientPool,
    /// The clients that back the pool's vtables, as their factory made them.
    members: []Member,
    /// What made `members`.
    factory: Factory,
    /// How often the driver calls `service`; null is never.
    service_interval: ?std.Io.Duration = null,

    /// Initialize a new pool of the given size, its clients made by
    /// `factory`. Takes over `factory`: `deinit` frees it, or this does when
    /// it fails.
    pub fn init(io: std.Io, allocator: std.mem.Allocator, factory: Factory, pool_size: u8, timeout_ns: u64) !ClientPool {
        errdefer factory.deinit();
        const members = try allocator.alloc(Member, pool_size);
        errdefer allocator.free(members);
        var made: usize = 0;
        errdefer for (members[0..made]) |m| m.deinit();
        var namebuf: [64]u8 = undefined;
        for (members, 0..) |*member, i| {
            member.* = try factory.make(try std.fmt.bufPrint(&namebuf, "amqp-{d}", .{i}));
            made += 1;
        }
        const pool = try AmqpClientPool.initPreheated(io, allocator, pool_size, timeout_ns);
        for (members, pool.buffer.buffer) |member, *slot| slot.* = member.client;

        return .{
            .members = members,
            .factory = factory,
            .pool = pool,
        };
    }

    /// Keeps the connections of idle clients up (`Member.service`), leased
    /// or not.
    pub fn service(self: *ClientPool) void {
        for (self.members) |m| m.service(m.client.ptr);
    }

    /// Deinitializes the client pool. This must accept the same allocator
    /// used for initialization.
    pub fn deinit(self: *ClientPool, allocator: std.mem.Allocator) void {
        self.pool.deinit(allocator);
        for (self.members) |m| {
            m.deinit();
        }
        allocator.free(self.members);
        self.factory.deinit();
    }

    /// Whether `client`, one of this pool's, holds a live connection.
    pub fn isConnected(self: *const ClientPool, client: Client) bool {
        for (self.members) |m| {
            if (m.client.ptr == client.ptr) return m.isConnected();
        }
        std.debug.panic("client '{s}' is not one of this pool's", .{client.id()});
    }

    /// Lease a new client. This will preconnect the client if it isn't already connected and thus can
    /// fail if a broker is unreachable or refuses connection.
    pub fn lease(self: *ClientPool) !Client {
        const client: Client = try self.leaseNow();
        if (!self.isConnected(client)) {
            try client.connect();
        }

        return client;
    }

    /// Leases a client without pre-faulting the connection.
    pub fn leaseNow(self: *ClientPool) !Client {
        return self.pool.lease();
    }

    /// Release a client lease
    pub fn release(self: *ClientPool, c: Client) !void {
        c.reset();
        try self.pool.release(c);
    }
};

/// A factory of fake clients that only track their connection, for tests.
const FakeFactory = struct {
    allocator: std.mem.Allocator,
    /// `make` fails once this many clients were made.
    fail_after: ?usize = null,
    made: usize = 0,
    connects: usize = 0,
    freed: bool = false,
    vtable: Client.VTable = undefined,
    sink: std.Io.Writer = .failing,

    const Fake = struct {
        factory: *FakeFactory,
        name: []u8,
        connected: bool = false,
    };

    fn factory(self: *FakeFactory) Factory {
        var logging = Client.Logging.init(std.testing.io, &self.sink);
        self.vtable = logging.client().vtable.*;
        self.vtable.connect = connect;
        self.vtable.id = id;
        self.vtable.reset = reset;
        return .{ .ptr = self, .vtable = &.{ .make = make, .deinit = deinit } };
    }

    fn make(ptr: *anyopaque, name: []const u8) anyerror!Member {
        const self: *FakeFactory = @ptrCast(@alignCast(ptr));
        if (self.fail_after) |n| if (self.made == n) return error.FakeRefused;
        const fake = try self.allocator.create(Fake);
        errdefer self.allocator.destroy(fake);
        fake.* = .{ .factory = self, .name = try self.allocator.dupe(u8, name) };
        self.made += 1;
        return .{ .client = .{ .ptr = fake, .vtable = &self.vtable }, .connected = connected, .destroy = destroy };
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *FakeFactory = @ptrCast(@alignCast(ptr));
        self.freed = true;
    }

    fn fakeOf(ptr: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ptr));
    }

    fn connect(ptr: *anyopaque) anyerror!void {
        const fake = fakeOf(ptr);
        fake.connected = true;
        fake.factory.connects += 1;
    }

    fn connected(ptr: *anyopaque) bool {
        return fakeOf(ptr).connected;
    }

    fn id(ptr: *anyopaque) []const u8 {
        return fakeOf(ptr).name;
    }

    fn reset(_: *anyopaque) void {}

    fn destroy(ptr: *anyopaque) void {
        const fake = fakeOf(ptr);
        const allocator = fake.factory.allocator;
        allocator.free(fake.name);
        allocator.destroy(fake);
    }
};

test "the pool leases the clients its factory makes, and connects those that aren't" {
    const a = std.testing.allocator;
    var fakes: FakeFactory = .{ .allocator = a };
    var pool = try ClientPool.init(std.testing.io, a, fakes.factory(), 2, std.time.ns_per_ms);
    try std.testing.expectEqual(2, fakes.made);

    const first = try pool.lease();
    try std.testing.expectEqualStrings("amqp-0", first.id());
    try std.testing.expect(pool.isConnected(first));
    try std.testing.expectEqual(1, fakes.connects);
    // Without pre-faulting: the second client stays as it was made.
    const second = try pool.leaseNow();
    try std.testing.expectEqualStrings("amqp-1", second.id());
    try std.testing.expect(!pool.isConnected(second));

    try pool.release(first);
    try pool.release(second);
    // A connected client is leased as it is; one that isn't is connected.
    for (0..2) |_| {
        const c = try pool.lease();
        try std.testing.expect(pool.isConnected(c));
        try pool.release(c);
    }
    try std.testing.expectEqual(2, fakes.connects);

    pool.deinit(a);
    try std.testing.expect(fakes.freed);
}

test "a factory failing part way: the clients made so far and the factory are freed" {
    const a = std.testing.allocator;
    var fakes: FakeFactory = .{ .allocator = a, .fail_after = 2 };
    try std.testing.expectError(error.FakeRefused, ClientPool.init(std.testing.io, a, fakes.factory(), 4, std.time.ns_per_ms));
    try std.testing.expectEqual(2, fakes.made);
    try std.testing.expect(fakes.freed);
}
