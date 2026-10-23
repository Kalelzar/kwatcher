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
const AmqpClient = @import("../client/amqp_client.zig");

const BaseConfig = @import("kw-core").config.BaseConfig;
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

/// An amqp client pool.
pub const ClientPool = struct {
    /// The object pool that manages client leases
    pool: AmqpClientPool,
    /// A list of the concrete clients that back the pool's vtables.
    clients: []AmqpClient,

    /// Initialize a new pool of the given size.
    pub fn init(io: std.Io, allocator: std.mem.Allocator, configuration: *BaseConfig, pool_size: u8, timeout_ns: u64) !ClientPool {
        const buf = try allocator.alloc(AmqpClient, pool_size);
        var namebuf: [64]u8 = undefined;
        const pool = try AmqpClientPool.initPreheated(io, allocator, pool_size, timeout_ns);
        for (buf, 0..) |*amqp, i| {
            amqp.* = try .init(io, allocator, configuration, try std.fmt.bufPrint(&namebuf, "amqp-{d}", .{i}));
            pool.buffer.buffer[i] = amqp.client();
        }

        return .{
            .clients = buf,
            .pool = pool,
        };
    }

    /// Deinitializes the client pool. This must accept the same allocator
    /// used for initialization.
    pub fn deinit(self: *ClientPool, allocator: std.mem.Allocator) void {
        self.pool.deinit(allocator);
        for (self.clients) |*c| {
            c.deinit();
        }
        allocator.free(self.clients);
    }

    /// Lease a new client. This will preconnect the client if it isn't already connected and thus can
    /// fail if a broker is unreachable or refuses connection.
    pub fn lease(self: *ClientPool) !Client {
        const client: Client = try self.leaseNow();
        const internal: *AmqpClient = @ptrCast(@alignCast(client.ptr));
        if (internal.state != .connected) {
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
