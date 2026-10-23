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

const Client = @import("client.zig");
const CircuitBreakingClient = @import("circuit_breaker_client.zig");

/// Ties a primary Client to a fallback Client through a persistent
/// CircuitBreakingClient, tracked by the primary's id.
const BreakerRegistry = @This();

io: std.Io,
allocator: std.mem.Allocator,
mutex: std.Io.Mutex = .init,
breakers: std.StringHashMapUnmanaged(*CircuitBreakingClient) = .{},

pub fn init(io: std.Io, allocator: std.mem.Allocator) BreakerRegistry {
    return .{ .io = io, .allocator = allocator };
}

pub fn deinit(self: *BreakerRegistry) void {
    var it = self.breakers.valueIterator();
    while (it.next()) |breaker| {
        breaker.*.deinit();
        self.allocator.destroy(breaker.*);
    }
    self.breakers.deinit(self.allocator);
}

/// Returns a Client routing through the persistent breaker for `primary`,
/// keyed by `primary.id()`.
pub fn wrap(self: *BreakerRegistry, primary: Client, fallback: Client) !Client {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    const gop = try self.breakers.getOrPut(self.allocator, primary.id());
    if (!gop.found_existing) {
        errdefer _ = self.breakers.remove(primary.id());
        const breaker = try self.allocator.create(CircuitBreakingClient);
        errdefer self.allocator.destroy(breaker);
        breaker.* = try CircuitBreakingClient.init(self.io, self.allocator, primary, fallback, .{});
        gop.value_ptr.* = breaker;
    } else {
        const breaker = gop.value_ptr.*;
        breaker.mutex.lockUncancelable(breaker.io);
        defer breaker.mutex.unlock(breaker.io);
        breaker.main_client = primary;
        breaker.fallback_client = fallback;
    }

    return gop.value_ptr.*.client();
}

/// Resolves a Client previously returned by `wrap` back to its breaker.
/// Returns null when `wrapped` is not a breaker-wrapped client.
pub fn breakerOf(self: *BreakerRegistry, wrapped: Client) ?*CircuitBreakingClient {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    var it = self.breakers.valueIterator();
    while (it.next()) |breaker| {
        if (@as(*anyopaque, breaker.*) == wrapped.ptr) return breaker.*;
    }
    return null;
}
