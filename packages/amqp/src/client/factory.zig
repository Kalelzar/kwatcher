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

//! How a mount's client pool gets its clients: a `Factory` makes each one,
//! as a `Member` the pool can lease, connect and free without knowing what
//! it is. A mount's factory comes from a `ForMount` constructor:
//! `base_client.forMount` picks the real one (`amqp_client.zig`) or, in a
//! `-Dtest-client` build, KWSPEC's test client (`test_client.zig`).

const std = @import("std");
const BaseConfig = @import("kw-core").config.BaseConfig;
const metric = @import("../driver_metrics.zig");

const Client = @import("client.zig");

/// One client of a pool, as its factory made it.
pub const Member = struct {
    client: Client,
    /// Whether the client holds a live connection. A lease whose client
    /// doesn't is connected before it is used.
    connected: *const fn (ptr: *anyopaque) bool,
    /// Frees the client (`client.ptr`).
    destroy: *const fn (ptr: *anyopaque) void,
    /// Keeps an idle client's connection alive, or notices that it is gone.
    /// Called now and then from the driver's own task, whether the client is
    /// leased or not, so it must not wait for a client in use.
    service: *const fn (ptr: *anyopaque) void = noService,

    fn noService(_: *anyopaque) void {}

    pub fn isConnected(self: Member) bool {
        return self.connected(self.client.ptr);
    }

    pub fn deinit(self: Member) void {
        self.destroy(self.client.ptr);
    }
};

/// Makes the clients of one mount's pool.
pub const Factory = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// A new client named `name` (borrowed), disconnected.
        make: *const fn (ptr: *anyopaque, name: []const u8) anyerror!Member,
        /// Frees the factory. Every client it made is destroyed first.
        deinit: *const fn (ptr: *anyopaque) void,
    };

    pub fn make(self: Factory, name: []const u8) !Member {
        return self.vtable.make(self.ptr, name);
    }

    pub fn deinit(self: Factory) void {
        self.vtable.deinit(self.ptr);
    }
};

/// The mount a factory makes clients for.
pub const Mount = struct {
    /// The mount's driver key.
    key: []const u8,
    /// The mount's config; outlives the factory.
    configuration: *BaseConfig,
    /// The process environment (the test client finds its fds there).
    environ: *const std.process.Environ.Map,
    /// Stamped on every message (`Client.origin_header`), so that its dead
    /// letters find their way back to this mount and to no other process.
    /// Must be unique to the process; borrowed for the call. Null: the
    /// factory makes one up.
    origin: ?[]const u8 = null,
    /// The mount's metrics, which the real client counts into.
    metrics: if (metric.enabled) ?*metric.State else void = if (metric.enabled) null else {},
};

/// A mount's factory constructor. `allocator` must be thread-safe and
/// outlive the factory and every client it makes.
pub const ForMount = fn (io: std.Io, allocator: std.mem.Allocator, mount: Mount) anyerror!Factory;
